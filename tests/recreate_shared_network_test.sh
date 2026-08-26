#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "$0")/.." && pwd)
suffix="${RANDOM}${RANDOM}"
target="watchdog-test-gluetun-${suffix}"
running_dep="watchdog-test-running-${suffix}"
stopped_dep="watchdog-test-stopped-${suffix}"
seed_container="watchdog-test-seed-${suffix}"
dependent_image="watchdog-test-dependent:${suffix}"
bind_root=""

cleanup() {
  docker rm -f "$running_dep" "$stopped_dep" "$target" "$seed_container" >/dev/null 2>&1 || true
  docker image rm -f "$dependent_image" >/dev/null 2>&1 || true
  if [[ -n "$bind_root" && -d "$bind_root" ]]; then
    rm -rf "$bind_root"
  fi
}
trap cleanup EXIT

# Model images such as LinuxServer qBittorrent that declare EXPOSE metadata.
# Docker accepts them with container network mode initially, but replaying the
# inspect response requires removing the populated ExposedPorts field.
docker create --name "$seed_container" alpine:3.22 true >/dev/null
docker commit --change 'EXPOSE 8080' "$seed_container" "$dependent_image" >/dev/null
docker rm "$seed_container" >/dev/null

run_recreate() {
  local renew_values=(
    "GLUETUN_CONTAINER=$target"
    "WG_HOSTNAME=renewed.example"
    "WG_SERVER_IP=198.51.100.8"
    "WG_SERVER_PORT=1337"
    "WG_SERVER_KEY=renewed-public-key"
    "WG_PRIVATE_KEY=renewed-private-key"
    "WG_PEER_ADDRESS=10.0.0.2/32"
  )

  if [[ -n "${WATCHDOG_TEST_IMAGE:-}" ]]; then
    local docker_env=() value
    for value in "${renew_values[@]}"; do
      docker_env+=(-e "$value")
    done
    docker run --rm --name "watchdog-test-runner-${suffix}" \
      -v /var/run/docker.sock:/var/run/docker.sock \
      "${docker_env[@]}" \
      --entrypoint /app/recreate_gluetun.sh \
      "$WATCHDOG_TEST_IMAGE"
  else
    env "${renew_values[@]}" bash "$repo_dir/recreate_gluetun.sh"
  fi
}

docker run -d --name "$target" \
  --label watchdog.test=target \
  --restart unless-stopped \
  -e SERVER_NAMES=old \
  -e WIREGUARD_ENDPOINT_IP=192.0.2.1 \
  "$dependent_image" sleep infinity >/dev/null

docker run -d --name "$running_dep" \
  --network "container:${target}" \
  --label watchdog.test=running \
  --restart unless-stopped \
  "$dependent_image" sleep infinity >/dev/null

docker create --name "$stopped_dep" \
  --network "container:${target}" \
  --label watchdog.test=stopped \
  alpine:3.22 sleep infinity >/dev/null

old_target_id=$(docker inspect -f '{{.Id}}' "$target")
old_running_id=$(docker inspect -f '{{.Id}}' "$running_dep")
old_stopped_id=$(docker inspect -f '{{.Id}}' "$stopped_dep")

run_recreate

new_target_id=$(docker inspect -f '{{.Id}}' "$target")
new_running_id=$(docker inspect -f '{{.Id}}' "$running_dep")
new_stopped_id=$(docker inspect -f '{{.Id}}' "$stopped_dep")

[[ "$new_target_id" != "$old_target_id" ]]
[[ "$new_running_id" != "$old_running_id" ]]
[[ "$new_stopped_id" != "$old_stopped_id" ]]
[[ "$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$running_dep")" == "container:${new_target_id}" ]]
[[ "$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$stopped_dep")" == "container:${new_target_id}" ]]
[[ "$(docker inspect -f '{{.State.Running}}' "$running_dep")" == "true" ]]
[[ "$(docker inspect -f '{{.State.Running}}' "$stopped_dep")" == "false" ]]
[[ "$(docker inspect -f '{{index .Config.Labels "watchdog.test"}}' "$running_dep")" == "running" ]]
[[ "$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$running_dep")" == "unless-stopped" ]]
[[ "$(docker inspect -f '{{json .Config.ExposedPorts}}' "$running_dep")" == '{"8080/tcp":{}}' ]]

target_env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$target")
grep -qx 'SERVER_NAMES=renewed.example' <<< "$target_env"
grep -qx 'WIREGUARD_ENDPOINT_IP=198.51.100.8' <<< "$target_env"
grep -qx 'WIREGUARD_ENDPOINT_PORT=1337' <<< "$target_env"
grep -qx 'WIREGUARD_PUBLIC_KEY=renewed-public-key' <<< "$target_env"
grep -qx 'WIREGUARD_PRIVATE_KEY=renewed-private-key' <<< "$target_env"
grep -qx 'WIREGUARD_ADDRESSES=10.0.0.2/32' <<< "$target_env"

echo "Shared-network recreation integration test passed."

# Force one dependent recreation to fail, then verify the complete stack is
# restored from the captured configuration.
cleanup
suffix="${RANDOM}${RANDOM}"
target="watchdog-test-rollback-gluetun-${suffix}"
running_dep="watchdog-test-rollback-dep-${suffix}"
stopped_dep="watchdog-test-rollback-unused-${suffix}"
bind_root=$(mktemp -d)
bind_source="$bind_root/source"
hidden_source="$bind_root/source.hidden"
mkdir "$bind_source"

docker run -d --name "$target" \
  -e SERVER_NAMES=old \
  -e WIREGUARD_ENDPOINT_IP=192.0.2.1 \
  alpine:3.22 sleep infinity >/dev/null

docker run -d --name "$running_dep" \
  --network "container:${target}" \
  --mount "type=bind,source=${bind_source},target=/data" \
  alpine:3.22 sleep infinity >/dev/null

old_target_id=$(docker inspect -f '{{.Id}}' "$target")
old_running_id=$(docker inspect -f '{{.Id}}' "$running_dep")

(
  sleep 3
  mv "$bind_source" "$hidden_source"
  sleep 22
  mv "$hidden_source" "$bind_source"
) &
source_mover_pid=$!

if run_recreate; then
  echo "Expected dependent recreation to fail, but it succeeded." >&2
  exit 1
fi
wait "$source_mover_pid"

rollback_target_id=$(docker inspect -f '{{.Id}}' "$target")
rollback_running_id=$(docker inspect -f '{{.Id}}' "$running_dep")
[[ "$rollback_target_id" != "$old_target_id" ]]
[[ "$rollback_running_id" != "$old_running_id" ]]
[[ "$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$running_dep")" == "container:${rollback_target_id}" ]]
[[ "$(docker inspect -f '{{.State.Running}}' "$running_dep")" == "true" ]]

rollback_env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$target")
grep -qx 'SERVER_NAMES=old' <<< "$rollback_env"
grep -qx 'WIREGUARD_ENDPOINT_IP=192.0.2.1' <<< "$rollback_env"

echo "Transactional rollback integration test passed."
