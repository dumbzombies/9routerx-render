#!/bin/sh
# 9RouterX on Render free tier.
#
# The free plan gives 512 MB RAM, 0.1 CPU and a throwaway filesystem, so this
# script does three things on every boot:
#   1. starts the gateway once on an internal port so it creates its SQLite DB,
#   2. seeds the upstream connection(s) + your client API key from env vars,
#   3. rewrites that key row to the plaintext path and hands $PORT to the gateway.
# Step 3 matters: the default argon2id verifier costs ~0.8 s of full-core CPU per
# request, which becomes ~8 s on 0.1 CPU. Plaintext rows are the project's own
# legacy/import format, and with a long random key the practical risk is nil.
set -eu

PORT="${PORT:-10000}"
HOST=0.0.0.0
DATA_DIR="${DATA_DIR:-/tmp/9routerx}"
DB="$DATA_DIR/db/data.sqlite"
BOOT_PORT=20128
API="http://127.0.0.1:$BOOT_PORT"

log() { echo "[bootstrap] $*"; }

# ---- required config -------------------------------------------------------
if [ -z "${GATEWAY_KEY:-}" ]; then
  echo "[bootstrap] GATEWAY_KEY is required: the API key your clients send to this gateway" >&2
  exit 1
fi
case "$GATEWAY_KEY" in
  *[!A-Za-z0-9._-]*) echo "[bootstrap] GATEWAY_KEY may only contain A-Z a-z 0-9 . _ -" >&2; exit 1 ;;
esac
if [ "${#GATEWAY_KEY}" -lt 16 ]; then
  echo "[bootstrap] GATEWAY_KEY must be at least 16 characters" >&2
  exit 1
fi

# Ephemeral FS => the DB is new on every boot, so a fresh random secret is fine;
# set these in Render if you want stable dashboard access across restarts.
JWT_SECRET="${JWT_SECRET:-$(head -c 48 /dev/urandom | base64 | tr -d '\n')}"
INITIAL_PASSWORD="${INITIAL_PASSWORD:-$(head -c 24 /dev/urandom | base64 | tr -d '\n')}"

export DATA_DIR JWT_SECRET INITIAL_PASSWORD
export NO_INSTALL_CA=1 AUTO_UPDATE=false LOG_LEVEL="${LOG_LEVEL:-warn}"
export ALLOW_PRIVATE_PROVIDER_URLS="${ALLOW_PRIVATE_PROVIDER_URLS:-false}"

# ---- 1. boot instance for schema + seeding ---------------------------------
log "starting seed instance on 127.0.0.1:$BOOT_PORT"
HOST=127.0.0.1 PORT=$BOOT_PORT 9routerx --service-process &
GPID=$!

shutdown_seed() {
  [ -n "${GPID:-}" ] || return 0
  kill "$GPID" 2>/dev/null || true
  wait "$GPID" 2>/dev/null || true
  GPID=
}
trap 'shutdown_seed' EXIT INT TERM

i=0
while [ "$i" -lt 160 ]; do
  if curl -fsS -m 2 "$API/health" >/dev/null 2>&1; then break; fi
  sleep 0.25
  i=$((i + 1))
done
if [ "$i" -ge 160 ]; then
  log "gateway did not become healthy on the seed port"
  exit 1
fi
log "seed instance healthy after $(awk "BEGIN{printf \"%.2f\", $i * 0.25}")s"

JAR=/tmp/.9rx-cookies
curl -fsS -m 10 -c "$JAR" -H 'Content-Type: application/json' \
  -d "{\"password\":\"$INITIAL_PASSWORD\"}" "$API/api/auth/login" >/dev/null \
  || log "WARN: dashboard login failed; set INITIAL_PASSWORD explicitly"

# ---- 2. seed an upstream ---------------------------------------------------
if [ -n "${UPSTREAM_BASE_URL:-}" ]; then
  case "${UPSTREAM_KIND:-openai}" in
    anthropic) PROV="anthropic-compatible" ;;
    *)         PROV="openai-compatible" ;;
  esac
  log "seeding upstream: $PROV -> ${UPSTREAM_BASE_URL}"
  curl -fsS -m 25 -b "$JAR" -H 'Content-Type: application/json' \
    -d "{\"provider\":\"$PROV\",\"authType\":\"apikey\",\"name\":\"${UPSTREAM_NAME:-seed}\",\"apiKey\":\"${UPSTREAM_API_KEY:-none}\",\"providerSpecificData\":{\"baseUrl\":\"${UPSTREAM_BASE_URL}\"},\"isActive\":true}" \
    "$API/api/connections" >/dev/null \
    || log "WARN: upstream seed failed (check UPSTREAM_BASE_URL / UPSTREAM_API_KEY)"
fi

# ---- 3. client key, then flip it to the plaintext path ---------------------
log "creating client key"
curl -fsS -m 20 -b "$JAR" -H 'Content-Type: application/json' \
  -d "{\"key\":\"$GATEWAY_KEY\",\"name\":\"client\"}" "$API/api/keys" >/dev/null \
  || log "WARN: key creation failed"

log "stopping seed instance"
shutdown_seed
trap - EXIT INT TERM

# SQLite has to be quiescent for this: the seed instance is already gone.
sqlite3 "$DB" "UPDATE apiKeys SET key='$GATEWAY_KEY', keyHash='', lookupHash='', keyDisplay='render';" \
  || { log "ERROR: could not rewrite the api key row"; exit 1; }

ROWS=$(sqlite3 "$DB" "SELECT COUNT(*) FROM apiKeys WHERE key='$GATEWAY_KEY' AND keyHash='';")
if [ "$ROWS" -lt 1 ]; then
  log "ERROR: plaintext key row not present after rewrite"
  exit 1
fi
log "seed complete (plaintext key row active)"

# ---- 4. serve ---------------------------------------------------------------
log "serving on 0.0.0.0:$PORT"
exec env HOST=$HOST PORT=$PORT 9routerx --service-process
