#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
export TMPDIR="$root"
PORT_FORWARDED="$root/port"
QBITTORRENT_USER='test user'
QBITTORRENT_PASS='test&password=example'
# Source definitions only; never start the daemon or access Docker.
sed '/^# MAIN$/,$d' "$repo_dir/start.sh" > "$root/definitions.sh"
source "$root/definitions.sh"
rm "$root/definitions.sh"
set -euo pipefail
declare -F update_qb_port >/dev/null
calls="$root/calls"
curl() {
  local url="${@: -1}" arg
  echo "${url##*/}" >> "$calls"
  case "$url" in
    */auth/login)
      local user_ok=0 pass_ok=0 referer_ok=0
      for arg in "$@"; do
        [[ "$arg" != "username=$QBITTORRENT_USER" ]] || user_ok=1
        [[ "$arg" != "password=$QBITTORRENT_PASS" ]] || pass_ok=1
        [[ "$arg" != "Referer: http://gluetun:8080" ]] || referer_ok=1
      done
      [[ "$user_ok$pass_ok$referer_ok" == 111 ]] || return 7
      [[ "$scenario" != auth_http ]] || return 22
      case "$scenario" in
        auth_body) printf 'Fails.\n200' ;;
        auth_empty) printf '\n200' ;;
        auth_redirect) printf 'Ok.\n302' ;;
        success_204) printf '\n204' ;;
        *) printf 'Ok.\n200' ;;
      esac
      ;;
    */app/setPreferences)
      [[ " $* " == *' --data-urlencode json={"listen_port":12345} '* ]] || return 7
      [[ "$scenario" != set_http ]] || return 22
      ;;
    */app/preferences)
      [[ "$scenario" != read_http ]] || return 22
      case "$scenario" in
        read_wrong) echo '{"listen_port":12346}' ;;
        read_invalid) echo 'not json' ;;
        *) echo '{"listen_port":12345}' ;;
      esac
      ;;
    *) return 7 ;;
  esac
}
assert_calls() {
  [[ "$(paste -sd ',' "$calls")" == "$1" ]]
  # mktemp cookie file must have been cleaned up, even on failure.
  [[ "$(find "$root" -maxdepth 1 -type f | wc -l | tr -d '[:space:]')" == 2 ]]
}
for invalid in 0 65536 -1 123abc 00001 99999999999; do
  : > "$calls"
  echo "$invalid" > "$PORT_FORWARDED"
  if update_qb_port; then echo "Invalid port accepted"; exit 1; fi
  assert_calls ''
done
echo 12345 > "$PORT_FORWARDED"
for scenario in auth_http auth_body auth_empty auth_redirect set_http read_http read_wrong read_invalid success success_204; do
  : > "$calls"
  if update_qb_port; then
    [[ "$scenario" == success || "$scenario" == success_204 ]]
  else
    [[ "$scenario" != success && "$scenario" != success_204 ]]
  fi
  case "$scenario" in
    auth_*) assert_calls 'login' ;;
    set_*) assert_calls 'login,setPreferences' ;;
    *) assert_calls 'login,setPreferences,preferences' ;;
  esac
done
echo "16 port-injection cases passed (mocked qBittorrent, no network)."

