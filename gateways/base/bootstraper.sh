#!/bin/bash

set -euo pipefail
umask 077

usage() {
  echo 'Usage: sudo bash bootstraper.sh CERTIFICATE_ARCHIVE'
  echo 'CERTIFICATE_ARCHIVE must be the .zip or .tar.gz file for this gateway.'
}

fail() {
  printf 'Gateway bootstrap: %s\n' "$*" >&2
  exit 1
}

run_apt() (
  umask 022
  # List services that need restarting and let package configuration run unattended.
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l UCF_FORCE_CONFFOLD=1 \
    apt-get -y -o DPkg::Lock::Timeout=120 \
      -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@" 9>&-
)

extract_certificates() {
  # Read only the expected files, including when the archive contains a top-level folder.
  python3 - "$1" "$2" <<'PY'
import shutil
import stat
import sys
import tarfile
import zipfile
from pathlib import Path, PurePosixPath

archive, work_dir = map(Path, sys.argv[1:])
expected = {"ca.crt", "host.crt", "host.key"}

try:
    if archive.suffix == ".zip":
        source = zipfile.ZipFile(archive)
        members = (
            (
                entry.filename,
                entry,
                not entry.is_dir() and stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFREG),
            )
            for entry in source.infolist()
        )
        open_member = source.open
    else:
        source = tarfile.open(archive, "r:gz")
        members = ((entry.name, entry, entry.isfile()) for entry in source)
        open_member = source.extractfile

    found = set()
    with source:
        for path, entry, is_file in members:
            name = PurePosixPath(path).name
            if name not in expected:
                continue
            if not is_file or name in found:
                raise ValueError(f"Expected exactly one regular file named {name}")
            with open_member(entry) as contents, (work_dir / name).open("xb") as output:
                shutil.copyfileobj(contents, output)
            found.add(name)
    if missing := expected - found:
        raise ValueError(f"Missing: {', '.join(sorted(missing))}")
except (OSError, ValueError, RuntimeError, EOFError, tarfile.TarError, zipfile.BadZipFile) as error:
    sys.exit(f"Nebula setup: {error}")
PY
}

install_nebula() {
  local work_dir=$1 repo_dir=$2
  local config="$repo_dir/nebula/config.yaml"
  local restart_script="$repo_dir/nebula/restart_nebula.sh"
  local nebula_dir=/etc/nebula
  local restart_command=/usr/local/bin/restart_nebula.sh
  local release_url=https://github.com/slackhq/nebula/releases/download/v1.9.5/nebula-linux-amd64.tar.gz
  local files=(nebula config.yaml ca.crt host.crt host.key)
  local file destination attempt ipv4

  curl -fsSL --retry 3 -o "$work_dir/nebula.tar.gz" "$release_url"
  tar -xzf "$work_dir/nebula.tar.gz" -C "$work_dir" nebula
  chmod 755 "$work_dir/nebula"

  # Validate the new files together before installing them.
  sed "s|/etc/nebula/|$work_dir/|g" "$config" > "$work_dir/test-config.yaml"
  if ! "$work_dir/nebula" -test -config "$work_dir/test-config.yaml" > "$work_dir/config-test.log" 2>&1; then
    cat "$work_dir/config-test.log" >&2
    fail "Nebula rejected the configuration or certificates."
  fi
  install -m 644 "$config" "$work_dir/config.yaml"

  [[ ! -L $nebula_dir ]] || fail "$nebula_dir is a symbolic link."
  install -d -o root -g root -m 700 "$nebula_dir"
  for file in "${files[@]}"; do
    destination="$nebula_dir/$file"
    if [[ -L $destination || ( -e $destination && ! -f $destination ) ]]; then
      fail "Unexpected file type at $destination."
    fi
    if [[ -f $destination ]] && ! cmp -s -- "$work_dir/$file" "$destination"; then
      fail "Existing file differs: $destination. Use this installer for initial setup."
    fi
  done

  for file in "${files[@]}"; do
    mv -fT -- "$work_dir/$file" "$nebula_dir/$file"
  done
  install -m 755 "$restart_script" "$restart_command"

  if ! pgrep -x nebula >/dev/null; then
    "$restart_command" </dev/null >/dev/null 2>&1 9>&-
  fi

  for ((attempt = 0; attempt < 15; attempt++)); do
    ipv4=$(ip -4 -o addr show dev nebula1 2>/dev/null || true)
    if [[ -n $ipv4 ]]; then
      echo "Nebula IPv4 address: $(awk '{split($4, cidr, "/"); print cidr[1]}' <<< "$ipv4")"
      echo "Ask the remote maintainer to confirm SSH access over Nebula."
      return
    fi
    sleep 1
  done
  fail "nebula1 did not get an IPv4 address. Check /var/log/nebula.log."
}

main() {
  if [[ ${1:-} == --help ]]; then
    usage
    return
  fi
  if [[ $# -ne 1 ]]; then
    usage >&2
    exit 2
  fi
  if [[ $(uname -m) != x86_64 ]] || ! (source /etc/os-release && [[ $ID == ubuntu && $VERSION_ID == 22.04 ]]); then
    fail "Run this on the Ubuntu 22.04 amd64 gateway."
  fi
  [[ $EUID -eq 0 ]] || fail "Run this script with sudo."

  local archive=$1 repo_dir= work_dir
  case "$archive" in
    *.zip|*.tar.gz) ;;
    *) fail "Use the gateway's .zip or .tar.gz certificate archive." ;;
  esac
  [[ -f $archive && -r $archive ]] || fail "Cannot read the certificate archive: $archive"

  exec 9>/run/lock/flare-nebula-install.lock
  flock -n 9 || fail "Another gateway bootstrap is already running."
  work_dir=$(mktemp -d /etc/.flare-bootstrap.XXXXXX)
  trap "rm -rf -- '$work_dir'" EXIT

  run_apt update
  if ! command -v python3 >/dev/null; then
    run_apt install python3
  fi
  extract_certificates "$archive" "$work_dir"
  run_apt --with-new-pkgs upgrade
  run_apt dist-upgrade
  run_apt autoremove
  run_apt install vim iputils-ping psmisc cron tcpdump curl vsftpd ftp git wget autossh \
    bash-completion apparmor-utils iptables ca-certificates python3 iproute2 procps

  local yq_url=https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64
  curl -fsSL --retry 3 -o "$work_dir/yq" "$yq_url"
  chmod 755 "$work_dir/yq"
  "$work_dir/yq" --version
  install -m 755 "$work_dir/yq" /usr/bin/yq

  # A direct checkout can supply local configuration. A streamed script has no source path.
  if [[ -n ${BASH_SOURCE[0]:-} ]]; then
    repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
  fi
  if [[ -z $repo_dir || ! -r $repo_dir/nebula/config.yaml || ! -r $repo_dir/nebula/restart_nebula.sh ]]; then
    getent passwd ubuntu >/dev/null || fail "The gateway's ubuntu account is required."
    repo_dir=~ubuntu/miscellaneous
    if [[ ! -e $repo_dir ]]; then
      runuser -u ubuntu -- git clone https://github.com/FLARE-forecast/miscellaneous.git "$repo_dir"
    fi
  fi
  [[ -r $repo_dir/nebula/config.yaml && -r $repo_dir/nebula/restart_nebula.sh ]] ||
    fail "Cannot find the project's Nebula configuration and restart script in $repo_dir."

  if [[ -f /var/run/reboot-required ]]; then
    echo 'Ubuntu reports that a reboot is required to finish applying updates.'
  fi
  install_nebula "$work_dir" "$repo_dir"
}

main "$@" </dev/null
