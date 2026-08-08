#!/usr/bin/env bash
# ============================================================================
# pia_renew.sh — Headless PIA WireGuard Key Registration & .env Writer
# Part of gluetun-pia-watchdog
# ============================================================================
# This script:
#   1. Authenticates with PIA to get a 24h token.
#   2. Queries PIA server list and picks the best (lowest latency) region.
#   3. Generates a fresh WireGuard keypair.
#   4. Registers the public key with PIA's WireGuard API.
#   5. Writes the resulting config to GLUETUN_ENV_FILE (default: /config/.env).
#   6. Recreates the gluetun container via Docker socket so it loads the new values.
# ============================================================================
set -euo pipefail

# ── Helpers ──────────────────────────────────────────────────────────────────
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO]  $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN]  $*" >&2; }
die()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [FATAL] $*" >&2; exit 1; }

# ── Configuration (from environment) ─────────────────────────────────────────
: "${PIA_USER:?PIA_USER must be set}"
: "${PIA_PASS:?PIA_PASS must be set}"
: "${PREFERRED_REGION:=none}"          # "none" = auto-select lowest latency
: "${MAX_LATENCY:=0.1}"               # seconds; servers slower than this are skipped
: "${PIA_PF:=true}"                   # enable port-forwarding filter
: "${GLUETUN_ENV_FILE:=/config/.env}" # where to write the .env
: "${GLUETUN_CONTAINER:=gluetun}"     # container name to recreate
: "${CA_CERT:=/app/manual-connections/ca.rsa.4096.crt}"
: "${DIP_TOKEN:=}"                    # dedicated IP token (usually empty)

SERVERLIST_URL="https://serverlist.piaservers.net/vpninfo/servers/v6"

# ── Step 1: Get authentication token ────────────────────────────────────────
log "Authenticating with PIA as $PIA_USER …"
tokenResponse=$(curl -s --max-time 15 --location --request POST \
  'https://www.privateinternetaccess.com/api/client/v2/token' \
  --form "username=$PIA_USER" \
  --form "password=$PIA_PASS")

PIA_TOKEN=$(echo "$tokenResponse" | jq -r '.token // empty')
[[ -z "$PIA_TOKEN" ]] && die "Authentication failed! Check PIA_USER / PIA_PASS."
log "Token acquired (expires in 24 h)."

# ── Step 2: Get server list & pick best region ──────────────────────────────
log "Fetching PIA server list …"
all_region_data=$(curl -s --max-time 15 "$SERVERLIST_URL" | head -1)
[[ ${#all_region_data} -lt 1000 ]] && die "Server list too short — network error?"

if [[ "$PREFERRED_REGION" == "none" ]]; then
  log "Auto-selecting region (MAX_LATENCY=${MAX_LATENCY}s, PIA_PF=$PIA_PF) …"

  # Build candidate list (filter by port-forwarding if needed)
  if [[ "$PIA_PF" == "true" ]]; then
    candidates=$(echo "$all_region_data" | jq -r \
      '.regions[] | select(.port_forward==true) |
       .servers.meta[0].ip+" "+.id+" "+.name+" "+(.geo|tostring)')
  else
    candidates=$(echo "$all_region_data" | jq -r \
      '.regions[] |
       .servers.meta[0].ip+" "+.id+" "+.name+" "+(.geo|tostring)')
  fi

  # Measure latency to each candidate (parallel, capped)
  best=""
  best_latency="999"
  while IFS= read -r line; do
    ip=$(echo "$line" | awk '{print $1}')
    region_id=$(echo "$line" | awk '{print $2}')
    t=$(LC_NUMERIC=en_US.utf8 curl -o /dev/null -s \
        --connect-timeout "$MAX_LATENCY" \
        --write-out "%{time_connect}" \
        "http://${ip}:443" 2>/dev/null) || continue
    if (( $(echo "$t < $best_latency" | bc -l) )); then
      best_latency="$t"
      best="$region_id"
    fi
  done <<< "$candidates"

  [[ -z "$best" ]] && die "No region responded within ${MAX_LATENCY}s. Try increasing MAX_LATENCY."
  PREFERRED_REGION="$best"
  log "Selected region: $PREFERRED_REGION (latency: ${best_latency}s)"
else
  log "Using specified region: $PREFERRED_REGION"
fi

# Extract WireGuard server details for the chosen region
regionData=$(echo "$all_region_data" | jq --arg R "$PREFERRED_REGION" -r \
  '.regions[] | select(.id==$R)')
[[ -z "$regionData" ]] && die "Region '$PREFERRED_REGION' not found in server list."

WG_SERVER_IP=$(echo "$regionData"  | jq -r '.servers.wg[0].ip')
WG_HOSTNAME=$(echo "$regionData"   | jq -r '.servers.wg[0].cn')
META_IP=$(echo "$regionData"       | jq -r '.servers.meta[0].ip')
REGION_NAME=$(echo "$regionData"   | jq -r '.name')

log "Best WireGuard server: $WG_HOSTNAME ($WG_SERVER_IP) in $REGION_NAME"

# ── Step 3: Generate WireGuard keypair ──────────────────────────────────────
privKey=$(wg genkey)
pubKey=$(echo "$privKey" | wg pubkey)
log "Generated fresh WireGuard keypair."

# ── Step 4: Register public key with PIA API ────────────────────────────────
log "Registering public key with PIA WireGuard API on $WG_SERVER_IP …"
if [[ -z "$DIP_TOKEN" ]]; then
  wg_json=$(curl -s --max-time 15 -G \
    --connect-to "$WG_HOSTNAME::$WG_SERVER_IP:" \
    --cacert "$CA_CERT" \
    --data-urlencode "pt=${PIA_TOKEN}" \
    --data-urlencode "pubkey=$pubKey" \
    "https://${WG_HOSTNAME}:1337/addKey")
else
  wg_json=$(curl -s --max-time 15 -G \
    --connect-to "$WG_HOSTNAME::$WG_SERVER_IP:" \
    --cacert "$CA_CERT" \
    --user "dedicated_ip_${DIP_TOKEN}:${WG_SERVER_IP}" \
    --data-urlencode "pubkey=$pubKey" \
    "https://${WG_HOSTNAME}:1337/addKey")
fi

status=$(echo "$wg_json" | jq -r '.status // empty')
[[ "$status" != "OK" ]] && die "PIA addKey API returned: $(echo "$wg_json" | jq -c .)"

peer_ip=$(echo "$wg_json"     | jq -r '.peer_ip')
server_key=$(echo "$wg_json"  | jq -r '.server_key')
server_port=$(echo "$wg_json" | jq -r '.server_port')

log "✅ Key registered! peer_ip=$peer_ip server_port=$server_port"

# ── Step 5: Update .env file for Gluetun ────────────────────────────────────
log "Updating WireGuard variables in $GLUETUN_ENV_FILE …"

# Helper: update or append a key=value in the .env file (safe for Docker bind-mounts)
update_env_var() {
  local key="$1" val="$2" file="$3"
  if grep -q "^${key}=" "$file" 2>/dev/null; then
    local tmp; tmp=$(mktemp)
    sed "s|^${key}=.*|${key}=${val}|" "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
  else
    echo "${key}=${val}" >> "$file"
  fi
}

# Create file if it doesn't exist
touch "$GLUETUN_ENV_FILE"

# Update the auto-renewal timestamp comment
if grep -q "^# WATCHDOG_LAST_RENEWAL=" "$GLUETUN_ENV_FILE" 2>/dev/null; then
  tmp_ts=$(mktemp)
  sed "s|^# WATCHDOG_LAST_RENEWAL=.*|# WATCHDOG_LAST_RENEWAL=$(date -Iseconds)|" "$GLUETUN_ENV_FILE" > "$tmp_ts"
  cat "$tmp_ts" > "$GLUETUN_ENV_FILE"
  rm -f "$tmp_ts"
else
  echo "# WATCHDOG_LAST_RENEWAL=$(date -Iseconds)" >> "$GLUETUN_ENV_FILE"
fi

# Update only the 6 dynamic WireGuard variables (preserves all other entries)
update_env_var "SERVER_NAMES"              "$WG_HOSTNAME"  "$GLUETUN_ENV_FILE"
update_env_var "WIREGUARD_ENDPOINT_IP"     "$WG_SERVER_IP" "$GLUETUN_ENV_FILE"
update_env_var "WIREGUARD_ENDPOINT_PORT"   "$server_port"  "$GLUETUN_ENV_FILE"
update_env_var "WIREGUARD_PUBLIC_KEY"      "$server_key"   "$GLUETUN_ENV_FILE"
update_env_var "WIREGUARD_PRIVATE_KEY"     "$privKey"      "$GLUETUN_ENV_FILE"
update_env_var "WIREGUARD_ADDRESSES"       "${peer_ip}/32" "$GLUETUN_ENV_FILE"

log "✅ .env updated (other variables preserved)."

# ── Step 6: Recreate Gluetun container ──────────────────────────────────────
if [[ -S /var/run/docker.sock ]]; then
  log "Recreating container '$GLUETUN_CONTAINER' with the renewed WireGuard values …"

  docker_api() {
    curl -sS --max-time 30 --unix-socket /var/run/docker.sock "$@"
  }

  inspect_json=$(docker_api "http://localhost/containers/${GLUETUN_CONTAINER}/json") ||
    die "Could not inspect container '$GLUETUN_CONTAINER'."
  old_id=$(echo "$inspect_json" | jq -r '.Id // empty')
  [[ -z "$old_id" ]] && die "Container '$GLUETUN_CONTAINER' was not found."

  # Docker has no `recreate` endpoint. Build a create request from the current
  # container, retaining mounts, capabilities, networks, labels and restart policy.
  original_create=$(echo "$inspect_json" | jq '{
    Config: .Config,
    HostConfig: .HostConfig,
    NetworkingConfig: {EndpointsConfig: (.NetworkSettings.Networks | with_entries(
      .value |= {IPAMConfig, Links, Aliases, MacAddress, DriverOpts}
    ))}
  }')
  renewed_create=$(echo "$original_create" | jq \
    --arg server_name "$WG_HOSTNAME" \
    --arg endpoint_ip "$WG_SERVER_IP" \
    --arg endpoint_port "$server_port" \
    --arg public_key "$server_key" \
    --arg private_key "$privKey" \
    --arg addresses "${peer_ip}/32" '
      def setenv($key; $value):
        .Config.Env = ([.Config.Env[]? | select(startswith($key + "=") | not)] + [$key + "=" + $value]);
      setenv("SERVER_NAMES"; $server_name) |
      setenv("WIREGUARD_ENDPOINT_IP"; $endpoint_ip) |
      setenv("WIREGUARD_ENDPOINT_PORT"; $endpoint_port) |
      setenv("WIREGUARD_PUBLIC_KEY"; $public_key) |
      setenv("WIREGUARD_PRIVATE_KEY"; $private_key) |
      setenv("WIREGUARD_ADDRESSES"; $addresses)
    ')

  stop_status=$(docker_api -o /dev/null -w "%{http_code}" -X POST \
    "http://localhost/containers/${old_id}/stop?t=10")
  [[ "$stop_status" == "204" || "$stop_status" == "304" ]] ||
    die "Could not stop '$GLUETUN_CONTAINER' (HTTP $stop_status)."

  remove_status=$(docker_api -o /dev/null -w "%{http_code}" -X DELETE \
    "http://localhost/containers/${old_id}")
  [[ "$remove_status" == "204" ]] || die "Could not remove old container (HTTP $remove_status)."

  create_response=$(docker_api -w $'\n%{http_code}' -H 'Content-Type: application/json' \
    -X POST --data-binary "$renewed_create" \
    "http://localhost/containers/create?name=${GLUETUN_CONTAINER}")
  create_status=${create_response##*$'\n'}
  create_body=${create_response%$'\n'*}

  if [[ "$create_status" != "201" ]]; then
    warn "Renewed container creation failed (HTTP $create_status): $(echo "$create_body" | jq -r '.message // .')"
    warn "Attempting to restore the previous container configuration …"
    rollback_response=$(docker_api -w $'\n%{http_code}' -H 'Content-Type: application/json' \
      -X POST --data-binary "$original_create" \
      "http://localhost/containers/create?name=${GLUETUN_CONTAINER}")
    rollback_status=${rollback_response##*$'\n'}
    [[ "$rollback_status" == "201" ]] || die "Rollback failed (HTTP $rollback_status); manual recovery is required."
    rollback_body=${rollback_response%$'\n'*}
    rollback_id=$(echo "$rollback_body" | jq -r '.Id // empty')
    docker_api -o /dev/null -X POST "http://localhost/containers/${rollback_id}/start" || true
    die "Renewed container creation failed; the previous container was restored."
  fi

  new_id=$(echo "$create_body" | jq -r '.Id // empty')
  [[ -z "$new_id" ]] && die "Docker created a container but returned no container ID."
  start_status=$(docker_api -o /dev/null -w "%{http_code}" -X POST \
    "http://localhost/containers/${new_id}/start")
  [[ "$start_status" == "204" || "$start_status" == "304" ]] ||
    die "Container was recreated but failed to start (HTTP $start_status)."
  log "✅ Container '$GLUETUN_CONTAINER' recreated and started successfully."
else
  warn "Docker socket not available at /var/run/docker.sock — skipping recreation."
  warn "Recreate '$GLUETUN_CONTAINER' manually so it loads the renewed .env values."
fi

log "🎉 PIA WireGuard renewal complete."
