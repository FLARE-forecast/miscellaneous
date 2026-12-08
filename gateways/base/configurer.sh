#!/bin/bash
# FLARE Gateway Setup, Part 2: run on the gateway after the Nebula handoff.
# Reference: https://github.com/FLARE-forecast/flare-forecast.github.io/wiki/Gateway-Setup-Ubuntu-22.04-Server#part-2-remote-configuration-completed-via-nebula

set -euo pipefail
umask 077

usage() {
  cat <<'HELP'
Usage:
  sudo bash configurer.sh --check
  sudo bash configurer.sh --apply [options]

For Ubuntu 22.04 amd64 gateways after Part 1.

  --check                     Report current state without making changes.
  --apply                     Configure the gateway. Requires the /data volume.
  --data-device DEVICE        Existing, separate ext4 device, e.g. /dev/sda1.
                              May be omitted when /data is mounted or in fstab.
  --hostname NAME             Set the gateway hostname. Default: current name.
  --git-name NAME             Git commit author name for ubuntu and root.
  --git-email EMAIL           Git commit author email, supplied with --git-name.
  --set-passwords             Prompt locally for the root and ftpuser passwords.
  --prepare-github-key        Generate a public key if the selected key is absent.
                              Registration on GitHub is a separate manual step.
  --logger-interface IFACE    Fitlet logger port, typically eno1 or eno2.
  --activate-network          Apply Netplan now with interactive timed rollback.
                              Otherwise install the validated file for next boot.
  --configure-radio DEVICE    Apply the Wiki's LoRa settings, e.g. /dev/ttyUSB0.
  --pin-lora-hosts            Verify and install the Wiki's fixed host addresses.
  --edgevpn-config FILE       Launch legacy EdgeVPN using the site's JSON file.
                              EdgeVPN is omitted by default.
  --help                      Show these options.

Existing disks are never formatted. Existing data and Git working trees stay
in place. FTP restores a matching unused UID/GID for existing logger storage
where possible. Existing account passwords are preserved unless prompted.
HELP
}

fail() {
  printf 'Gateway Part 2: %s\n' "$*" >&2
  exit 1
}

mode=check
data_device=
gateway_name=
git_name=
git_email=
git_identity=false
set_passwords=false
prepare_key=false
logger_interface=
activate_network=false
radio_device=
pin_hosts=false
edgevpn_config=

while (( $# )); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --check) mode=check ;;
    --apply) mode=apply ;;
    --set-passwords) set_passwords=true ;;
    --prepare-github-key) prepare_key=true ;;
    --activate-network) activate_network=true ;;
    --pin-lora-hosts) pin_hosts=true ;;
    --data-device|--hostname|--git-name|--git-email|--logger-interface|--configure-radio|--edgevpn-config)
      [[ $# -gt 1 && -n $2 && $2 != --* ]] || fail "$1 requires a value."
      case "$1" in
        --data-device) data_device=$2 ;;
        --hostname) gateway_name=$2 ;;
        --git-name) git_name=$2 ;;
        --git-email) git_email=$2 ;;
        --logger-interface) logger_interface=$2 ;;
        --configure-radio) radio_device=$2 ;;
        --edgevpn-config) edgevpn_config=$2 ;;
      esac
      shift
      ;;
    *) fail "Unknown option: $1. See --help." ;;
  esac
  shift
done

if [[ -n $git_name || -n $git_email ]]; then
  [[ -n $git_name && -n $git_email ]] || fail 'Supply both Git identity options.'
  git_identity=true
fi
[[ $(uname -m) = x86_64 ]] && (
  . /etc/os-release
  [[ $ID = ubuntu && $VERSION_ID = 22.04 ]]
) || fail 'Run this on the Ubuntu 22.04 amd64 gateway.'
[[ $EUID -eq 0 ]] || fail 'Run this script with sudo.'
admin_home=$(getent passwd ubuntu | cut -d: -f6)
[[ -d $admin_home ]] || fail 'The ubuntu account from Part 1 is required.'

as_ubuntu() {
  sudo -n -H -u ubuntu -- "$@"
}

passwordless_sudo() {
  # Ignore the cached approval from the sudo command that started Part 2.
  as_ubuntu sudo -n -k /usr/bin/true >/dev/null 2>&1
}

github_key_path() {
  local effective
  effective=$(as_ubuntu ssh -G github.com 2>/dev/null | awk '$1=="identityfile" {print $2}')
  if [[ -n $effective && $effective != *$'\n'* ]]; then
    case "$effective" in
      '~/'*) printf '%s/%s\n' "$admin_home" "${effective#\~/}" ;;
      /*) printf '%s\n' "$effective" ;;
      *) printf '%s/.ssh/id_ed25519\n' "$admin_home" ;;
    esac
  else
    printf '%s/.ssh/id_ed25519\n' "$admin_home"
  fi
}

report() {
  local key
  printf '\nGateway: %s\n' "$(hostname -s)"
  ip -br -4 addr show dev nebula1 2>/dev/null || true
  if ! findmnt -rn -M /data -o SOURCE,TARGET,FSTYPE,OPTIONS,UUID; then
    printf '/data is not mounted.\n'
  fi
  findmnt --fstab -rn -M /data -o SOURCE,TARGET,FSTYPE,OPTIONS || true
  if passwordless_sudo; then
    printf '\nPasswordless sudo for ubuntu: verified\n'
  else
    printf '\nPasswordless sudo for ubuntu: not verified\n'
  fi
  printf '\nFTP account and service\n'
  for account in root ftpuser; do
    if getent passwd "$account" >/dev/null; then passwd -S "$account"; fi
  done
  getent passwd ftpuser | cut -d: -f1,3,4,6 || true
  systemctl is-active vsftpd || true
  printf '\nGit and tools\n'
  as_ubuntu git config --global --get user.name || true
  as_ubuntu git config --global --get user.email || true
  key=$(github_key_path)
  [[ ! -f $key.pub ]] || as_ubuntu ssh-keygen -lf "$key.pub"
  systemctl is-active docker || true
  command -v tncattach rnodeconf || true
  printf '\nNetwork devices\n'
  ip -br -4 addr
  find /dev -maxdepth 1 \( -name 'ttyUSB*' -o -name 'ttyACM*' \) -printf '%f\n'
}

if [[ $mode = check ]]; then
  report
  exit 0
fi
if [[ $set_passwords = true || $activate_network = true ]]; then
  [[ -t 0 && -t 1 ]] || fail 'Password entry and live Netplan confirmation require an interactive SSH terminal.'
fi
[[ -z $gateway_name || $gateway_name =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || fail 'Use a valid lowercase hostname.'
if [[ -n $radio_device ]]; then
  [[ $radio_device =~ ^/dev/tty(USB|ACM)[0-9]+$ && -c $radio_device ]] || fail 'Attach the selected radio before applying its settings.'
fi
if [[ -n $edgevpn_config ]]; then
  [[ -f $edgevpn_config && -r $edgevpn_config ]] || fail 'The EdgeVPN configuration file must exist and be readable.'
  python3 -c 'import json,sys; assert isinstance(json.load(open(sys.argv[1])),dict)' "$edgevpn_config" ||
    fail 'EdgeVPN configuration must be a JSON object.'
fi

exec 9>/run/lock/flare-gateway-part2.lock
flock -n 9 || fail 'Another Part 2 run is active.'
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
install -d -m 700 /var/backups/flare-gateway-part2
backup=$(mktemp -d /var/backups/flare-gateway-part2/run.XXXXXX)
printf 'Configuration backups: %s\n' "$backup"

install_config() {
  local source=$1 target=$2 permissions=$3 stage
  [[ ! -L $target && ( ! -e $target || -f $target ) ]] || fail "Unexpected file type at $target."
  if [[ -f $target ]] && cmp -s "$source" "$target"; then return; fi
  if [[ -f $target && ! -e $backup/${target##*/} ]]; then cp -a -- "$target" "$backup/"; fi
  stage=$(mktemp "$target.flare.XXXXXX")
  install -m "$permissions" "$source" "$stage"
  mv -fT -- "$stage" "$target"
}

resolve_data_volume() {
  local mounted configured root source
  mounted=$(findmnt -rn -M /data -o SOURCE || true)
  configured=$(findmnt --fstab --evaluate -rn -M /data -o SOURCE || true)
  [[ $mounted != *$'\n'* && $configured != *$'\n'* ]] || fail 'Multiple entries for /data require review.'
  if [[ -z $data_device ]]; then data_device=${mounted:-$configured}; fi
  [[ -n $data_device ]] || fail 'Specify the existing ext4 volume with --data-device.'
  data_device=$(realpath -e -- "$data_device") || fail 'Cannot resolve the selected device.'
  [[ -b $data_device && $(blkid -p -s TYPE -o value "$data_device") = ext4 ]] ||
    fail 'The selected device must already contain an ext4 filesystem.'
  root=$(findmnt -rn -M / -o SOURCE)
  lsblk -s -nrpo NAME "$root" >"$work/root-disks"
  lsblk -s -nrpo NAME "$data_device" >"$work/data-disks"
  if grep -Fxf "$work/root-disks" "$work/data-disks" >/dev/null; then
    fail 'The data volume shares a device with the root filesystem.'
  fi
  for source in "$mounted" "$configured"; do
    [[ -z $source || $(realpath -e -- "$source") = "$data_device" ]] ||
      fail 'The selected device conflicts with the current /data mount or fstab entry.'
  done
  if findmnt -rn -S "$data_device" -o TARGET | grep -vx /data >/dev/null; then
    fail 'The selected data volume is already mounted elsewhere.'
  fi
  data_uuid=$(blkid -p -s UUID -o value "$data_device")
  [[ $data_uuid =~ ^[a-fA-F0-9-]+$ && $(realpath -e "/dev/disk/by-uuid/$data_uuid") = "$data_device" ]] ||
    fail 'The data volume needs a unique, resolvable filesystem UUID.'
  fstab_present=$configured
}

mount_data() {
  local entry
  [[ ! -L /data && ( ! -e /data || -d /data ) ]] || fail 'Unexpected /data path.'
  if ! mountpoint -q /data; then
    install -d -m 755 /data
    [[ -z $(find /data -mindepth 1 -maxdepth 1 -print -quit) ]] ||
      fail 'Unmounted /data contains files. Mounting would hide them.'
  fi
  if [[ -z $fstab_present ]]; then
    entry=$work/fstab
    cp /etc/fstab "$entry"
    printf '\nUUID=%s /data ext4 defaults 0 0\n' "$data_uuid" >>"$entry"
    findmnt --verify --tab-file "$entry"
    if ! mountpoint -q /data; then mount -T "$entry" /data; fi
    test "$(findmnt -rn -M /data -o UUID)" = "$data_uuid"
    install_config "$entry" /etc/fstab 644
    systemctl daemon-reload
  elif ! mountpoint -q /data; then
    mount /data
  fi
  findmnt -rn -M /data -o OPTIONS | grep -Eq '(^|,)rw(,|$)' ||
    fail '/data needs to be mounted read/write.'
  if [[ -z $(find /data -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit) ]]; then
    chown ubuntu:ubuntu /data
  fi
}

configure_os() {
  local sudo_dropin=/etc/sudoers.d/90-flare-gateway
  if ! passwordless_sudo; then
    printf 'ubuntu ALL=(ALL) NOPASSWD:ALL\n' >"$work/90-flare-gateway"
    visudo -cf "$work/90-flare-gateway"
    install_config "$work/90-flare-gateway" "$sudo_dropin" 440
    if ! visudo -c || ! passwordless_sudo; then
      if [[ -f $backup/90-flare-gateway ]]; then
        install -m 440 "$backup/90-flare-gateway" "$sudo_dropin"
      else
        rm -f -- "$sudo_dropin"
      fi
      fail 'The passwordless sudo rule could not be verified. The previous policy was restored.'
    fi
  fi
  if [[ -n $gateway_name ]]; then
    awk -v name="$gateway_name" '
      $1=="127.0.1.1" { if (!found++) print $1 "\t" name; next }
      { print }
      END { if (!found) print "127.0.1.1\t" name }
    ' /etc/hosts >"$work/hosts"
    install_config "$work/hosts" /etc/hosts 644
    hostnamectl set-hostname "$gateway_name"
  fi

  if ! grep -Eq '/etc/bash_completion|/usr/share/bash-completion/bash_completion' "$admin_home/.bashrc"; then
    as_ubuntu bash -c 'printf "\nif [ -r /etc/bash_completion ]; then . /etc/bash_completion; fi\n" >> ~/.bashrc'
  fi
  cat >"$work/20auto-upgrades" <<'APT'
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
APT
  install_config "$work/20auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades 644
  cat >"$work/99-flare-recovery.conf" <<'SYSCTL'
kernel.panic = 20
kernel.panic_on_io_nmi = 1
kernel.hung_task_panic = 1
kernel.hung_task_timeout_secs = 300
vm.panic_on_oom = 2
kernel.panic_on_unrecovered_nmi = 1
kernel.dmesg_restrict = 0
SYSCTL
  install_config "$work/99-flare-recovery.conf" /etc/sysctl.d/99-flare-recovery.conf 644
  sysctl -p /etc/sysctl.d/99-flare-recovery.conf
  if grep -Eq '^[[:space:]]*kernel\.dmesg_restrict[[:space:]]*=' /etc/sysctl.conf; then
    sed -E 's/^[[:space:]]*kernel\.dmesg_restrict[[:space:]]*=.*/kernel.dmesg_restrict = 0/' \
      /etc/sysctl.conf >"$work/sysctl.conf"
    install_config "$work/sysctl.conf" /etc/sysctl.conf 644
  fi
  timedatectl set-timezone EST
  if aa-status | awk '$1 == "tcpdump" || $1 == "/usr/bin/tcpdump" {found=1} END {exit !found}'; then
    aa-disable /usr/bin/tcpdump
  fi
}

configure_ftp() {
  local logger=/data/datalogger-data raw=/data/datalogger-raw-data
  local path resolved uid gid previous_uid= previous_gid= group
  local ubuntu_uid
  ubuntu_uid=$(id -u ubuntu)
  for path in "$logger" "$raw"; do
    if [[ ! -e $path && ! -L $path ]]; then continue; fi
    resolved=$(realpath -e -- "$path")
    [[ -d $resolved && $resolved = /data/* && ! -L $raw ]] ||
      fail "Unexpected destination at $path."
    [[ $(findmnt -rn -T "$resolved" -o TARGET) = /data ]] ||
      fail "An existing logger directory is on a different mount: $path."
    read -r uid gid < <(stat -Lc '%u %g' "$path")
    if (( uid < 1000 || uid == ubuntu_uid )); then continue; fi
    [[ -z $previous_uid || ( $previous_uid = "$uid" && $previous_gid = "$gid" ) ]] ||
      fail 'Existing logger directories disagree about FTP ownership.'
    previous_uid=$uid
    previous_gid=$gid
  done

  if ! id ftpuser >/dev/null 2>&1; then
    if [[ -n $previous_uid ]]; then
      ! getent passwd "$previous_uid" >/dev/null || fail "Existing logger UID $previous_uid belongs to another account."
      group=$(getent group "$previous_gid" | cut -d: -f1 || true)
      [[ -z $group || $group = ftpuser ]] || fail "Existing logger GID $previous_gid belongs to another group."
      if getent group ftpuser >/dev/null; then
        [[ $group = ftpuser ]] || fail 'Existing ftpuser group has a different GID.'
      else
        groupadd -g "$previous_gid" ftpuser
      fi
      useradd -M -u "$previous_uid" -g ftpuser -d "$logger" -s /bin/bash ftpuser
    else
      if ! getent group ftpuser >/dev/null; then groupadd ftpuser; fi
      useradd -M -g ftpuser -d "$logger" -s /bin/bash ftpuser
    fi
  fi
  [[ $(getent passwd ftpuser | cut -d: -f6) = "$logger" ]] || fail 'Existing ftpuser home differs from the Wiki setup.'
  if [[ -n $previous_uid ]]; then
    [[ $(id -u ftpuser) = "$previous_uid" && $(id -g ftpuser) = "$previous_gid" ]] ||
      fail 'Existing ftpuser identity does not match the data. Resolve ownership before enabling FTP.'
  fi
  [[ $(id -gn ftpuser) = ftpuser ]] || fail 'The primary group for ftpuser must be ftpuser.'
  usermod -aG ftpuser ubuntu
  for path in "$logger" "$raw"; do
    if [[ ! -e $path ]]; then install -d -o ftpuser -g ftpuser -m 775 "$path"; fi
    sudo -n -u ftpuser test -w "$path" || fail "ftpuser cannot write to $path. Existing permissions were preserved."
  done

  awk '!/^[[:space:]#]*(local_enable|anonymous_enable|write_enable|chmod_enable|local_umask)[[:space:]]*=/' \
    /etc/vsftpd.conf >"$work/vsftpd.conf"
  printf '\nlocal_enable=YES\nanonymous_enable=NO\nwrite_enable=YES\nchmod_enable=YES\nlocal_umask=002\n' >>"$work/vsftpd.conf"
  install_config "$work/vsftpd.conf" /etc/vsftpd.conf 644
  if ! systemctl restart vsftpd; then
    if [[ -f $backup/vsftpd.conf ]]; then
      cp -a "$backup/vsftpd.conf" /etc/vsftpd.conf
      systemctl restart vsftpd || true
    fi
    fail 'vsftpd did not start.'
  fi
  systemctl enable vsftpd
  if [[ $set_passwords = true ]]; then
    passwd root
    passwd ftpuser
  fi
}

configure_git() {
  local config
  # Git's low-speed timer is the supported limit for a stalled HTTP transfer.
  for config in ubuntu root; do
    sudo -n -H -u "$config" git config --global http.postBuffer 524288000
    sudo -n -H -u "$config" git config --global http.lowSpeedLimit 1
    sudo -n -H -u "$config" git config --global http.lowSpeedTime 600
    if [[ $git_identity = true ]]; then
      sudo -n -H -u "$config" git config --global user.name "$git_name"
      sudo -n -H -u "$config" git config --global user.email "$git_email"
    fi
  done
  if [[ $prepare_key = true ]]; then
    as_ubuntu install -d -m 700 "$admin_home/.ssh"
    local key
    key=$(github_key_path)
    [[ $key = "$admin_home/.ssh/"* ]] || fail 'Manage the configured GitHub key outside the SSH directory manually.'
    if [[ ! -e $key && ! -e $key.pub ]]; then
      as_ubuntu ssh-keygen -q -t ed25519 -N '' -C "$(hostname -s)-flare-github" -f "$key"
    fi
    [[ -f $key && -f $key.pub ]] || fail 'An incomplete default key pair needs manual review.'
    printf 'GitHub public key for manual registration: %s.pub\n' "$key"
  fi
}

configure_netplan() {
  local target=/etc/netplan/90-flare-part2.yaml stage_root=$work/netplan iface baseline dir effective
  local -a logger_candidates=()

  for dir in /lib/netplan /etc/netplan /run/netplan; do
    [[ -d $dir ]] || continue
    install -d -m 755 "$stage_root$dir"
    cp -a "$dir/." "$stage_root$dir/"
  done
  local yaml=$stage_root/etc/netplan/${target##*/}
  [[ ! -L $yaml ]] || fail "Unexpected symlink: $target."
  # Determine which addresses the installer supplied without our old overlay.
  rm -f -- "$yaml"
  baseline=$(netplan get --root-dir "$stage_root" ethernets)
  mapfile -t logger_candidates < <(
    yq -r 'to_entries | .[] | select(.value.addresses[] == "10.10.1.2/24") | .key' <<<"$baseline" | sort -u
  )
  local -a configured_logger_ports=("${logger_candidates[@]}")
  if [[ -z $logger_interface && ${#logger_candidates[@]} -eq 1 ]]; then
    logger_interface=${logger_candidates[0]}
  fi
  if [[ -z $logger_interface ]]; then
    for iface in eno1 eno2; do
      if [[ -d /sys/class/net/$iface ]]; then logger_candidates+=("$iface"); fi
    done
    [[ ${#logger_candidates[@]} -eq 1 ]] || fail 'Select the data logger port with --logger-interface.'
    logger_interface=${logger_candidates[0]}
  fi
  [[ $logger_interface =~ ^[a-zA-Z0-9_-]+$ && -d /sys/class/net/$logger_interface ]] ||
    fail 'The logger interface does not exist.'
  if ip -4 route show default dev "$logger_interface" | grep -q .; then
    fail 'The logger interface carries a default route. Choose the separate data logger port.'
  fi

  {
    printf 'network:\n  version: 2\n  ethernets:\n'
    printf '    %s:\n      dhcp4: false\n      optional: true\n' "$logger_interface"
    if ! printf '%s\n' "${configured_logger_ports[@]}" | grep -Fxq "$logger_interface"; then
      printf '      addresses: [10.10.1.2/24]\n'
    fi
    printf '      nameservers:\n        addresses: [8.8.8.8, 8.8.4.4]\n'
    for iface in enp1s0 enp2s0; do
      [[ $iface != "$logger_interface" ]] || continue
      if [[ $(yq -r ".\"$iface\".dhcp4" <<<"$baseline") = true ]]; then
        printf '    %s:\n      optional: true\n' "$iface"
      fi
    done
    for iface in enx0015ff030033 enx0015ff080733 enx0015ff025968 enx0015ff357651; do
      [[ $iface != "$logger_interface" ]] || continue
      printf '    %s:\n      optional: true\n' "$iface"
      if [[ $(yq -r ".\"$iface\"" <<<"$baseline") = null ]]; then
        printf '      dhcp4: true\n'
      fi
    done
  } >"$yaml"
  chmod 600 "$yaml"
  netplan generate --root-dir "$stage_root"
  effective=$(netplan get --root-dir "$stage_root" "ethernets.$logger_interface")
  [[ $(yq -r '.dhcp4' <<<"$effective") = false &&
     $(yq -r '.optional' <<<"$effective") = true ]] ||
    fail 'Another Netplan file overrides the expected logger port settings.'
  yq -r '.addresses[]' <<<"$effective" | grep -Fx '10.10.1.2/24' >/dev/null ||
    fail 'The effective Netplan configuration is missing the logger address.'
  if [[ $activate_network = true ]]; then
    activate_netplan "$yaml" "$target"
  else
    install_config "$yaml" "$target" 600
    printf 'Netplan validated and saved. Live application is deferred until reboot or --activate-network.\n'
  fi
  find /etc/netplan -maxdepth 1 -type f -name '*.yaml' -exec chmod 600 {} +
}

activate_netplan() {
  local source=$1 target=$2 timer=flare-netplan-rollback-$BASHPID answer=
  local previous=$backup/netplan.before
  if [[ -f $target ]]; then cp -a "$target" "$previous"; fi
  systemd-run --quiet --unit="$timer" --on-active=150s /bin/bash -c '
    if [[ -f $1 ]]; then install -m 600 "$1" "$2"; else rm -f -- "$2"; fi
    exec /usr/sbin/netplan apply
  ' rollback "$previous" "$target" 9>&-
  install_config "$source" "$target" 600
  systemd-run --quiet --no-block --remain-after-exit --unit="flare-netplan-apply-$BASHPID" /usr/sbin/netplan apply 9>&-
  printf 'Open a fresh Nebula SSH session to verify access, then type KEEP within 100 seconds: '
  read -r -t 100 answer || true
  if [[ $answer = KEEP && $(systemctl show "flare-netplan-apply-$BASHPID.service" -p Result --value) = success ]]; then
    systemctl stop "$timer.timer"
    systemctl stop "flare-netplan-apply-$BASHPID.service"
  else
    printf '\nThe timed rollback remains armed. Resume after it finishes.\n' >&2
    exit 2
  fi
}

apt_run() (
  umask 022
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l \
    apt-get -y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confold "$@" 9>&-
)

install_tools() {
  local install_docker=false install_tnc=false install_rns=false
  command -v docker >/dev/null || install_docker=true
  command -v tncattach >/dev/null || install_tnc=true
  command -v rnodeconf >/dev/null || install_rns=true
  if [[ $install_docker = true ]]; then
    if ! command -v gpg >/dev/null; then apt_run update; apt_run install gnupg; fi
    if awk '/^[^#]/ && /download\.docker\.com\/linux\/ubuntu/{found=1} END{exit !found}' \
         /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null; then
      fail 'A legacy Docker APT source already exists. Resolve it before adding the official source.'
    fi
    install -d -m 755 /etc/apt/keyrings
    curl -fsSL --retry 3 https://download.docker.com/linux/ubuntu/gpg -o "$work/docker.asc"
    local fingerprint
    install -d -m 700 "$work/keyring"
    fingerprint=$(gpg --homedir "$work/keyring" --batch --show-keys --with-colons "$work/docker.asc" | awk -F: '$1=="fpr" && !found++ {print $10}')
    [[ $fingerprint = 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ]] || fail 'Unexpected Docker signing key.'
    install_config "$work/docker.asc" /etc/apt/keyrings/docker.asc 644
    cat >"$work/docker.sources" <<'DOCKER'
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: jammy
Components: stable
Architectures: amd64
Signed-By: /etc/apt/keyrings/docker.asc
DOCKER
    install_config "$work/docker.sources" /etc/apt/sources.list.d/docker.sources 644
  fi
  if [[ $install_docker = true || $install_tnc = true || $install_rns = true ]]; then apt_run update; fi
  if [[ $install_docker = true ]]; then
    apt-cache policy docker-ce | grep 'https://download.docker.com/linux/ubuntu' >/dev/null ||
      fail 'The official repository did not offer docker-ce.'
    apt_run install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
  systemctl enable --now docker
  usermod -aG docker ubuntu
  if [[ $install_tnc = true ]]; then
    apt_run install build-essential
    local build_dir
    build_dir=$(as_ubuntu mktemp -d)
    (
      trap 'rm -rf -- "$build_dir"' EXIT
      as_ubuntu git init -q "$build_dir"
      as_ubuntu git -C "$build_dir" fetch -q --depth 1 https://github.com/markqvist/tncattach.git c9104217968bebf95dd50e17e5596b3671efd608
      as_ubuntu git -C "$build_dir" checkout -q --detach FETCH_HEAD
      as_ubuntu make -C "$build_dir"
      install -o root -g root -m 755 "$build_dir/tncattach" /usr/local/bin/tncattach
    )
  fi
  if [[ $install_rns = true ]]; then
    apt_run install python3-venv
    [[ ! -L /opt/flare-rnode ]] || fail '/opt/flare-rnode is a symbolic link.'
    (umask 022; python3 -m venv /opt/flare-rnode)
    (umask 022; /opt/flare-rnode/bin/python -m pip install --disable-pip-version-check 'rns==1.6.2')
    if [[ ! -e /usr/local/bin/rnodeconf && ! -L /usr/local/bin/rnodeconf ]]; then
      ln -s /opt/flare-rnode/bin/rnodeconf /usr/local/bin/rnodeconf
    fi
  fi
  rnodeconf --help >/dev/null
}

configure_optional_services() {
  if [[ -n $radio_device ]]; then
    rnodeconf "$radio_device" -i
    rnodeconf "$radio_device" -T --freq 903000000 --bw 62500 --txp 17 --sf 7 --cr 5
  fi
  if [[ -n $edgevpn_config ]]; then
    local destination=$admin_home/.evio/config.json
    [[ ! -L $admin_home/.evio && ! -L $destination ]] || fail 'Unexpected EdgeVPN configuration path.'
    install -d -o ubuntu -g ubuntu -m 700 "$admin_home/.evio"
    if [[ -e $destination ]]; then
      cmp -s "$destination" "$edgevpn_config" || fail 'Existing EdgeVPN configuration differs.'
    else
      install -o ubuntu -g ubuntu -m 600 "$edgevpn_config" "$destination"
    fi
    printf 'openvswitch\n' >"$work/flare-edgevpn.conf"
    install_config "$work/flare-edgevpn.conf" /etc/modules-load.d/flare-edgevpn.conf 644
    modprobe openvswitch
    install -d -m 755 /var/log/evio
    if [[ -z $(docker ps -aq --filter 'name=^/evio-node$') ]]; then
      docker run -d --name evio-node --restart always --privileged --network host \
        -v "$destination:/etc/opt/evio/config.json:ro" -v /var/log/evio:/var/log/evio \
        edgevpnio/evio-node:latest
    else
      [[ $(docker inspect -f '{{.Config.Image}} {{.HostConfig.NetworkMode}} {{.HostConfig.RestartPolicy.Name}}' evio-node) \
        = 'edgevpnio/evio-node:latest host always' ]] ||
        fail 'Existing evio-node container differs. Review it before making changes.'
      docker inspect -f '{{range .Mounts}}{{println .Source .Destination .RW}}{{end}}' evio-node |
        grep -Fx "$destination /etc/opt/evio/config.json false" >/dev/null ||
        fail 'Existing evio-node container uses a different configuration mount.'
      if [[ $(docker inspect -f '{{.State.Running}}' evio-node) != true ]]; then docker start evio-node; fi
    fi
  fi
  if [[ $pin_hosts = true ]]; then pin_lora_hosts; fi
}

pin_lora_hosts() {
  local name address
  while read -r name address; do
    curl --fail --silent --show-error --max-time 8 --resolve "$name:443:$address" "https://$name/" -o /dev/null ||
      fail "Could not verify the Wiki HTTPS endpoint for $name."
  done <<'ENDPOINTS'
github.com 140.82.114.3
www.github.com 140.82.114.3
hc-ping.com 178.63.26.145
ENDPOINTS
  python3 - <<'PY' || fail 'Could not verify the Wiki NTP endpoint.'
import socket
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
    client.settimeout(5)
    client.connect(("185.125.190.56", 123))
    client.send(b"\x23" + bytes(47))
    reply = client.recv(512)
    assert len(reply) >= 48 and reply[0] & 7 == 4 and 0 < reply[1] < 16
PY
  awk '$0=="# FLARE LoRa DNS overrides" {managed=1; next}
       managed && /^140\.82\.114\.3[[:space:]]+github\.com/ {next}
       managed && /^178\.63\.26\.145[[:space:]]+hc-ping\.com/ {next}
       managed && /^185\.125\.190\.56[[:space:]]+ntp\.ubuntu\.com/ {managed=0; next}
       {managed=0; print}' /etc/hosts >"$work/hosts"
  if awk '!/^#/ {for (i=2;i<=NF;i++) if ($i ~ /^(github\.com|www\.github\.com|hc-ping\.com|ntp\.ubuntu\.com)$/) found=1} END {exit !found}' "$work/hosts"; then
    fail 'An existing non-managed hosts entry conflicts with the Wiki pins.'
  fi
  cat >>"$work/hosts" <<'HOSTS'
# FLARE LoRa DNS overrides
140.82.114.3 github.com www.github.com
178.63.26.145 hc-ping.com
185.125.190.56 ntp.ubuntu.com
HOSTS
  install_config "$work/hosts" /etc/hosts 644
}

resolve_data_volume
mount_data
configure_os
configure_ftp
configure_git
configure_netplan
install_tools
configure_optional_services
report
printf '\nVerify a real FTP upload after the logger is connected. Register the intended GitHub public key separately.\n'
