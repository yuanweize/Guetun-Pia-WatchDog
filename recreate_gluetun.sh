#!/usr/bin/env bash
# Recreate Gluetun after a WireGuard renewal and keep containers that share
# Gluetun's network namespace attached to the replacement container.
set -euo pipefail

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO]  $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN]  $*" >&2; }
die()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [FATAL] $*" >&2; exit 1; }

: "${GLUETUN_CONTAINER:=gluetun}"
: "${WG_HOSTNAME:?WG_HOSTNAME must be set}"
: "${WG_SERVER_IP:?WG_SERVER_IP must be set}"
: "${WG_SERVER_PORT:?WG_SERVER_PORT must be set}"
: "${WG_SERVER_KEY:?WG_SERVER_KEY must be set}"
: "${WG_PRIVATE_KEY:?WG_PRIVATE_KEY must be set}"
: "${WG_PEER_ADDRESS:?WG_PEER_ADDRESS must be set}"

DOCKER_SOCKET="${DOCKER_SOCKET:-/var/run/docker.sock}"
[[ -S "$DOCKER_SOCKET" ]] || die "Docker socket not available at $DOCKER_SOCKET."

work_dir=$(mktemp -d)
chmod 700 "$work_dir"
cleanup() {
  if [[ -n "${work_dir:-}" && -d "$work_dir" ]]; then
    rm -rf "$work_dir"
  fi
}
trap cleanup EXIT
umask 077

API_STATUS=""
API_BODY=""

docker_request() {
  local method="$1" url="$2" payload="${3:-}" response
  local curl_args=(-sS --max-time 30 --unix-socket "$DOCKER_SOCKET" -w $'\n%{http_code}' -X "$method")
  if [[ -n "$payload" ]]; then
    curl_args+=(-H 'Content-Type: application/json' --data-binary "$payload")
  fi
  response=$(curl "${curl_args[@]}" "$url") || return 1
  API_STATUS=${response##*$'\n'}
  API_BODY=${response%$'\n'*}
}

inspect_container() {
  docker_request GET "http://localhost/containers/$1/json"
}

container_create_payload() {
  jq '.Config + {
    HostConfig: .HostConfig,
    NetworkingConfig: {EndpointsConfig: ((.NetworkSettings.Networks // {}) | with_entries(
      .value |= {IPAMConfig, Links, Aliases, MacAddress, DriverOpts}
    ))}
  }'
}

stop_container() {
  docker_request POST "http://localhost/containers/$1/stop?t=10" || return 1
  [[ "$API_STATUS" == "204" || "$API_STATUS" == "304" ]]
}

remove_container() {
  docker_request DELETE "http://localhost/containers/$1" || return 1
  [[ "$API_STATUS" == "204" ]]
}

create_container() {
  local name="$1" payload="$2" encoded_name
  encoded_name=$(jq -rn --arg value "$name" '$value | @uri')
  docker_request POST "http://localhost/containers/create?name=${encoded_name}" "$payload" || return 1
  [[ "$API_STATUS" == "201" ]]
}

start_container() {
  docker_request POST "http://localhost/containers/$1/start" || return 1
  [[ "$API_STATUS" == "204" || "$API_STATUS" == "304" ]]
}

remove_named_container_if_present() {
  local name="$1" id
  inspect_container "$name" || return 1
  if [[ "$API_STATUS" == "404" ]]; then
    return 0
  fi
  [[ "$API_STATUS" == "200" ]] || return 1
  id=$(jq -r '.Id // empty' <<< "$API_BODY")
  [[ -n "$id" ]] || return 1
  stop_container "$id" || return 1
  remove_container "$id"
}

dependent_payload() {
  local source_file="$1" target_id="$2"
  jq --arg network_mode "container:${target_id}" '
    .Hostname = "" |
    .Domainname = "" |
    .MacAddress = "" |
    del(.ExposedPorts) |
    .HostConfig.NetworkMode = $network_mode |
    .HostConfig.PortBindings = null |
    .HostConfig.PublishAllPorts = false |
    .HostConfig.Dns = [] |
    .HostConfig.DnsOptions = [] |
    .HostConfig.DnsSearch = [] |
    .HostConfig.ExtraHosts = [] |
    .NetworkingConfig = {EndpointsConfig: {}}
  ' "$source_file"
}

rollback_stack() {
  local failed=0 dep_id dep_name dep_running payload rollback_id
  warn "Recreation failed; restoring Gluetun and all shared-network containers …"
  set +e

  while IFS=$'\t' read -r dep_id dep_name dep_running; do
    remove_named_container_if_present "$dep_name" || failed=1
  done < "$work_dir/dependents.tsv"
  remove_named_container_if_present "$GLUETUN_CONTAINER" || failed=1

  payload=$(<"$work_dir/gluetun.create.json")
  if create_container "$GLUETUN_CONTAINER" "$payload"; then
    rollback_id=$(jq -r '.Id // empty' <<< "$API_BODY")
    if [[ -z "$rollback_id" ]] || ! start_container "$rollback_id"; then
      failed=1
    fi
  else
    failed=1
    rollback_id=""
  fi

  if [[ -n "$rollback_id" ]]; then
    while IFS=$'\t' read -r dep_id dep_name dep_running; do
      payload=$(dependent_payload "$work_dir/${dep_id}.create.json" "$rollback_id") || {
        failed=1
        continue
      }
      if ! create_container "$dep_name" "$payload"; then
        failed=1
        continue
      fi
      if [[ "$dep_running" == "true" ]]; then
        local restored_id
        restored_id=$(jq -r '.Id // empty' <<< "$API_BODY")
        [[ -n "$restored_id" ]] && start_container "$restored_id" || failed=1
      fi
    done < "$work_dir/dependents.tsv"
  fi

  set -e
  if (( failed != 0 )); then
    warn "Rollback was incomplete; manual Docker recovery is required."
    return 1
  fi
  warn "Previous Gluetun stack configuration restored successfully."
  return 0
}

transaction_failed() {
  local reason="$1"
  rollback_stack || die "$reason Rollback also failed."
  die "$reason The previous stack configuration was restored."
}

inspect_container "$GLUETUN_CONTAINER" || die "Could not inspect container '$GLUETUN_CONTAINER'."
[[ "$API_STATUS" == "200" ]] || die "Container '$GLUETUN_CONTAINER' was not found (HTTP $API_STATUS)."
target_inspect="$API_BODY"
old_id=$(jq -r '.Id // empty' <<< "$target_inspect")
[[ -n "$old_id" ]] || die "Container '$GLUETUN_CONTAINER' has no Docker ID."

printf '%s\n' "$target_inspect" | container_create_payload > "$work_dir/gluetun.create.json"
: > "$work_dir/dependents.tsv"

docker_request GET 'http://localhost/containers/json?all=true' || die "Could not list Docker containers."
[[ "$API_STATUS" == "200" ]] || die "Could not list Docker containers (HTTP $API_STATUS)."
all_containers="$API_BODY"

while IFS= read -r dep_id; do
  [[ -n "$dep_id" ]] || continue
  inspect_container "$dep_id" || die "Could not inspect shared-network container '$dep_id'."
  [[ "$API_STATUS" == "200" ]] || die "Could not inspect shared-network container '$dep_id' (HTTP $API_STATUS)."
  dep_inspect="$API_BODY"
  dep_name=$(jq -r '.Name | ltrimstr("/")' <<< "$dep_inspect")
  dep_running=$(jq -r '.State.Running // false' <<< "$dep_inspect")
  [[ -n "$dep_name" ]] || die "Shared-network container '$dep_id' has no name."

  self_id=$(hostname)
  if [[ "$dep_id" == "$self_id"* ]]; then
    die "Watchdog itself shares '$GLUETUN_CONTAINER' network mode and cannot recreate its own namespace."
  fi

  printf '%s\n' "$dep_inspect" | container_create_payload > "$work_dir/${dep_id}.create.json"
  printf '%s\t%s\t%s\n' "$dep_id" "$dep_name" "$dep_running" >> "$work_dir/dependents.tsv"
done < <(jq -r --arg target_id "$old_id" --arg target_name "$GLUETUN_CONTAINER" '
  .[] |
  select(.Id != $target_id) |
  (.HostConfig.NetworkMode // "") as $mode |
  select($mode | startswith("container:")) |
  ($mode | ltrimstr("container:")) as $reference |
  select($reference == $target_name or ($target_id | startswith($reference))) |
  .Id
' <<< "$all_containers")

dependent_count=$(wc -l < "$work_dir/dependents.tsv" | tr -d '[:space:]')
log "Found $dependent_count container(s) sharing '$GLUETUN_CONTAINER' network namespace."

renewed_payload=$(jq \
  --arg server_name "$WG_HOSTNAME" \
  --arg endpoint_ip "$WG_SERVER_IP" \
  --arg endpoint_port "$WG_SERVER_PORT" \
  --arg public_key "$WG_SERVER_KEY" \
  --arg private_key "$WG_PRIVATE_KEY" \
  --arg addresses "$WG_PEER_ADDRESS" '
    def setenv($key; $value):
      .Env = ([.Env[]? | select(startswith($key + "=") | not)] + [$key + "=" + $value]);
    setenv("SERVER_NAMES"; $server_name) |
    setenv("WIREGUARD_ENDPOINT_IP"; $endpoint_ip) |
    setenv("WIREGUARD_ENDPOINT_PORT"; $endpoint_port) |
    setenv("WIREGUARD_PUBLIC_KEY"; $public_key) |
    setenv("WIREGUARD_PRIVATE_KEY"; $private_key) |
    setenv("WIREGUARD_ADDRESSES"; $addresses)
  ' "$work_dir/gluetun.create.json")

while IFS=$'\t' read -r dep_id dep_name dep_running; do
  log "Stopping and removing shared-network container '$dep_name' …"
  stop_container "$dep_id" || transaction_failed "Could not stop '$dep_name' (HTTP ${API_STATUS:-unknown})."
  remove_container "$dep_id" || transaction_failed "Could not remove '$dep_name' (HTTP ${API_STATUS:-unknown})."
done < "$work_dir/dependents.tsv"

log "Stopping and removing '$GLUETUN_CONTAINER' …"
stop_container "$old_id" || transaction_failed "Could not stop '$GLUETUN_CONTAINER' (HTTP ${API_STATUS:-unknown})."
remove_container "$old_id" || transaction_failed "Could not remove '$GLUETUN_CONTAINER' (HTTP ${API_STATUS:-unknown})."

if ! create_container "$GLUETUN_CONTAINER" "$renewed_payload"; then
  transaction_failed "Could not create renewed '$GLUETUN_CONTAINER' (HTTP ${API_STATUS:-unknown}: ${API_BODY:-no response})."
fi
new_id=$(jq -r '.Id // empty' <<< "$API_BODY")
[[ -n "$new_id" ]] || transaction_failed "Docker created '$GLUETUN_CONTAINER' but returned no container ID."
start_container "$new_id" || transaction_failed "Renewed '$GLUETUN_CONTAINER' failed to start (HTTP ${API_STATUS:-unknown})."
log "Recreated and started '$GLUETUN_CONTAINER'."

while IFS=$'\t' read -r dep_id dep_name dep_running; do
  payload=$(dependent_payload "$work_dir/${dep_id}.create.json" "$new_id") ||
    transaction_failed "Could not build the create request for '$dep_name'."
  if ! create_container "$dep_name" "$payload"; then
    transaction_failed "Could not recreate '$dep_name' (HTTP ${API_STATUS:-unknown}: ${API_BODY:-no response})."
  fi
  recreated_id=$(jq -r '.Id // empty' <<< "$API_BODY")
  [[ -n "$recreated_id" ]] || transaction_failed "Docker recreated '$dep_name' but returned no container ID."
  if [[ "$dep_running" == "true" ]]; then
    start_container "$recreated_id" || transaction_failed "Recreated '$dep_name' failed to start (HTTP ${API_STATUS:-unknown})."
    log "Recreated and started shared-network container '$dep_name'."
  else
    log "Recreated shared-network container '$dep_name' and preserved its stopped state."
  fi
done < "$work_dir/dependents.tsv"

log "Gluetun and all shared-network containers were recreated successfully."
