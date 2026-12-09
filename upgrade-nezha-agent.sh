#!/usr/bin/env bash
# Panel-safe Nezha Agent upgrade launcher.
# It downloads and syntax-checks the upstream upgrader, then runs it in a
# separate systemd service so stopping nezha-agent cannot kill this task.
set -Eeuo pipefail

readonly UPSTREAM_URL='https://raw.githubusercontent.com/luiaye/nezha/refs/heads/main/upgrade-nezha-agent.sh'
readonly SCRIPT='/root/upgrade-nezha-agent.sh'

usage() {
  printf 'Usage: %s [--check|--force|vX.Y.Z]\n' "$0"
  printf '\nThe arguments are passed unchanged to the upstream upgrader.\n'
}

if [[ ${1:-} == '--help' || ${1:-} == '-h' ]]; then
  usage
  exit 0
fi

if [[ $(id -u) -ne 0 ]]; then
  printf '[x] Please run as root.\n' >&2
  exit 1
fi

for cmd in bash curl date install systemd-run systemctl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf '[x] Required command not found: %s\n' "$cmd" >&2
    exit 1
  fi
done

if [[ ! -d /run/systemd/system ]]; then
  printf '[x] systemd is not running; cannot detach the upgrade safely.\n' >&2
  exit 1
fi

# Avoid colliding with a previous run while retaining an easy-to-find unit name.
readonly UNIT="nezha-agent-upgrade-$(date -u +%Y%m%d%H%M%S)-$$"
readonly TMP_SCRIPT="$(mktemp /run/nezha-agent-upgrade.XXXXXX.sh)"
cleanup() { rm -f -- "$TMP_SCRIPT"; }
trap cleanup EXIT

umask 077
printf '[+] Downloading upstream upgrader...\n'
curl -fL --retry 3 --retry-all-errors --connect-timeout 10 --max-time 120 \
  "$UPSTREAM_URL" -o "$TMP_SCRIPT"

printf '[+] Checking shell syntax...\n'
bash -n "$TMP_SCRIPT"
install -m 0700 "$TMP_SCRIPT" "$SCRIPT"

printf '[+] Starting detached systemd unit: %s\n' "$UNIT"
systemd-run --no-block --unit="$UNIT" --property=Type=exec \
  /bin/bash "$SCRIPT" "$@"

printf '[+] Upgrade submitted.\n'
printf '[+] Follow output: journalctl -fu %s\n' "$UNIT"
printf '[+] Verify after completion:\n'
printf '    systemctl is-active nezha-agent\n'
printf '    /opt/nezha/agent/nezha-agent --version\n'
