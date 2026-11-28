#!/bin/sh
# 9RouterX on Render free tier — with optional state that survives resets.
#
# Free Render wipes the filesystem on every restart / spin-down / redeploy. With
# GH_STATE_REPO + GH_TOKEN set, this script restores the gateway's DATA_DIR from
# a (private) GitHub repo at boot and pushes snapshots back, so provider
# connections, settings and the client API key survive. Without them it runs
# exactly like the ephemeral version (seed everything from env on every boot).
#
# Boot sequence:
#   1. restore DATA_DIR from GitHub (if persistence is on)
#   2. start the gateway once on an internal port so it creates/migrates its DB
#   3. seed what is missing (upstream connection) and enforce the client key row
#   4. push a snapshot, stop the seed instance, flip the key to the plaintext
#      verifier path (argon2id costs ~8 s/request at 0.1 CPU), serve on $PORT
#   5. snapshot + push every $STATE_BACKUP_INTERVAL seconds and on SIGTERM
set -eu

PORT="${PORT:-10000}"
HOST=0.0.0.0
DATA_DIR="${DATA_DIR:-/tmp/9routerx}"
DB="$DATA_DIR/db/data.sqlite"
BOOT_PORT=20128
API="http://127.0.0.1:$BOOT_PORT"

JAR=/tmp/.9rx-cookies
TMP_TGZ=/tmp/9rx-state.tgz
TMP_STAGE=/tmp/9rx-state-stage
HASH_FILE=/tmp/.9rx-state-hash

STATE_REPO="${GH_STATE_REPO:-}"
STATE_TOKEN="${GH_TOKEN:-}"
STATE_PATH="${STATE_PATH:-data.tar.gz}"
INTERVAL="${STATE_BACKUP_INTERVAL:-180}"
ALLOW_PUBLIC="${ALLOW_PUBLIC_STATE:-false}"
STATE_SHA=""
STATE_URL=""

log() { echo "[bootstrap] $*"; }

# ---- config ----------------------------------------------------------------
[ -n "${GATEWAY_KEY:-}" ] || { echo "[bootstrap] GATEWAY_KEY is required" >&2; exit 1; }
case "$GATEWAY_KEY" in
  *[!A-Za-z0-9._-]*) echo "[bootstrap] GATEWAY_KEY may only contain A-Z a-z 0-9 . _ -" >&2; exit 1 ;;
esac
[ "${#GATEWAY_KEY}" -ge 16 ] || { echo "[bootstrap] GATEWAY_KEY must be >= 16 chars" >&2; exit 1; }
case "$INTERVAL" in *[!0-9]*) INTERVAL=180 ;; esac
[ "$INTERVAL" -ge 30 ] || INTERVAL=30

JWT_SECRET="${JWT_SECRET:-$(head -c 48 /dev/urandom | base64 | tr -d '\n')}"
INITIAL_PASSWORD="${INITIAL_PASSWORD:-$(head -c 24 /dev/urandom | base64 | tr -d '\n')}"
export DATA_DIR JWT_SECRET INITIAL_PASSWORD
export NO_INSTALL_CA=1 AUTO_UPDATE=false LOG_LEVEL="${LOG_LEVEL:-warn}"
export ALLOW_PRIVATE_PROVIDER_URLS="${ALLOW_PRIVATE_PROVIDER_URLS:-false}"

PERSIST=0
if [ -n "$STATE_REPO" ] && [ -n "$STATE_TOKEN" ]; then PERSIST=1; fi

# ---- GitHub state helpers --------------------------------------------------
gh_api() { # gh_api <curl args...>
  curl -sS -m 30 -H "Authorization: Bearer $STATE_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

json_field() { # json_field <field> ; reads stdin, first occurrence
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -1
}

state_meta() { # sets STATE_SHA / STATE_URL; returns 1 when the file is absent
  STATE_SHA=""
  STATE_URL=""
  resp=$(gh_api "https://api.github.com/repos/$STATE_REPO/contents/$STATE_PATH?ref=main" 2>/dev/null) || return 1
  case "$resp" in
    *'"sha"'*) : ;;
    *) return 1 ;;
  esac
  STATE_SHA=$(printf '%s' "$resp" | json_field sha)
  STATE_URL=$(printf '%s' "$resp" | json_field download_url)
  [ -n "$STATE_SHA" ] || return 1
}

check_repo() {
  resp=$(gh_api "https://api.github.com/repos/$STATE_REPO" 2>/dev/null) || {
    log "cannot read $STATE_REPO — check GH_TOKEN (Contents: read) and repo name"; return 1; }
  flat=$(printf '%s' "$resp" | tr -d '[:space:]')
  case "$flat" in
    *'"private":true'*) return 0 ;;
    *'"private":false'*)
      if [ "$ALLOW_PUBLIC" = "true" ]; then
        log "WARNING: $STATE_REPO is PUBLIC and will hold your keys and password hash"
        return 0
      fi
      log "refusing to persist to PUBLIC repo $STATE_REPO (set ALLOW_PUBLIC_STATE=true to override)"
      return 1 ;;
  esac
  log "unexpected response from GitHub for $STATE_REPO"; return 1
}

gh_put_file() { # gh_put_file <repo-path> <local-file> [sha]
  _path="$1"; _file="$2"; _sha="${3:-}"
  {
    printf '{"message":"%s","content":"' "$(date -u +%Y-%m-%dT%H:%M:%SZ) $_path"
    base64 -w0 < "$_file"
    printf '"'
    [ -n "$_sha" ] && printf ',"sha":"%s"' "$_sha"
    printf ',"branch":"main"}'
  } > /tmp/9rx-put.json
  gh_api -o /tmp/9rx-put.out -w '%{http_code}' -X PUT \
    -H "Content-Type: application/json" --data-binary @/tmp/9rx-put.json \
    "https://api.github.com/repos/$STATE_REPO/contents/$_path"
}

preserve_corrupt() { # keep the unusable snapshot next to it, never lose it silently
  [ -f "$TMP_TGZ" ] || return 0
  _name="data.corrupt-$(date -u +%Y%m%d-%H%M%S).tar.gz"
  _code=$(gh_put_file "$_name" "$TMP_TGZ" "" 2>/dev/null || echo 000)
  case "$_code" in
    200|201) log "corrupt snapshot saved as $_name" ;;
    *)       log "WARN: could not preserve the corrupt snapshot (HTTP $_code) — it is still in the repo history" ;;
  esac
}

restore_state() {
  [ "$PERSIST" = 1 ] || { log "persistence off (no GH_STATE_REPO/GH_TOKEN)"; return 0; }
  if ! check_repo; then
    log "continuing WITHOUT persistence"; PERSIST=0; return 0
  fi

  if ! state_meta; then
    log "no snapshot in $STATE_REPO yet — starting fresh"
    return 0
  fi
  log "restoring state from $STATE_REPO ($STATE_PATH)"
  if ! curl -fsSL -m 60 -H "Authorization: Bearer $STATE_TOKEN" -o "$TMP_TGZ" "$STATE_URL"; then
    log "download failed — starting fresh"; return 0
  fi
  if ! gzip -t "$TMP_TGZ" 2>/dev/null; then
    log "snapshot is not a valid gzip — starting fresh"; return 0
  fi
  rm -rf "$DATA_DIR"; mkdir -p "$DATA_DIR"
  if ! tar -xzf "$TMP_TGZ" -C "$DATA_DIR" 2>/dev/null; then
    log "extract failed — starting fresh"; rm -rf "$DATA_DIR"; mkdir -p "$DATA_DIR"; return 0
  fi
  if [ -f "$DB" ]; then
    # Fail closed: anything but a clean "ok" means we cannot trust the snapshot.
    ok=$(sqlite3 "$DB" "PRAGMA quick_check;" 2>/dev/null | head -1 || echo "check-failed")
    case "$ok" in
      ok|OK) : ;;
      *)
        log "restored database FAILED integrity check (${ok:-no output}) — keeping a copy in the repo and starting fresh"
        preserve_corrupt
        rm -rf "$DATA_DIR"; mkdir -p "$DATA_DIR"
        return 0
        ;;
    esac
    KP=$(sqlite3 "$DB" "SELECT COUNT(*) FROM apiKeys;" 2>/dev/null || echo 0)
    CP=$(sqlite3 "$DB" "SELECT COUNT(*) FROM providerConnections;" 2>/dev/null || echo 0)
    log "state restored: ${KP} key row(s), ${CP} connection(s)"
  else
    log "state restored (no database in snapshot yet)"
  fi
}

backup_state() {
  [ "$PERSIST" = 1 ] || return 0
  [ -f "$DB" ] || return 0

  rm -rf "$TMP_STAGE"; mkdir -p "$TMP_STAGE"
  # Copy the data dir, then drop the live sqlite files from the copy.
  ( cd "$DATA_DIR" && tar -cf - . 2>/dev/null | ( cd "$TMP_STAGE" && tar -xf - ) ) 2>/dev/null || true
  rm -f "$TMP_STAGE"/db/data.sqlite "$TMP_STAGE"/db/data.sqlite-wal "$TMP_STAGE"/db/data.sqlite-shm
  # Consistent copy of the live DB (safe while the gateway is running).
  if ! sqlite3 "$DB" "VACUUM INTO '$TMP_STAGE/db/data.sqlite';" 2>/dev/null; then
    log "snapshot failed (VACUUM INTO) — keeping the previous snapshot"
    return 0
  fi
  # Deterministic archive: identical state => identical hash => no commit.
  if ! tar -czf "$TMP_TGZ" -C "$TMP_STAGE" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner . 2>/dev/null; then
    log "archive failed — skipping this backup"; return 0
  fi

  HASH=$(sha256sum "$TMP_TGZ" | cut -c1-64)
  if [ -f "$HASH_FILE" ] && [ "$(cat "$HASH_FILE")" = "$HASH" ]; then
    return 0
  fi

  state_meta || true   # refresh sha; empty on first push
  code=$(gh_put_file "$STATE_PATH" "$TMP_TGZ" "${STATE_SHA:-}")
  if [ "$code" = "200" ] || [ "$code" = "201" ]; then
    printf '%s\n' "$HASH" > "$HASH_FILE"
    log "state pushed ($(wc -c < "$TMP_TGZ") bytes)"
    return 0
  fi
  if [ "$code" = "409" ] || [ "$code" = "422" ]; then
    # Stale sha (another instance or a manual edit): refresh and retry once.
    state_meta || true
    code=$(gh_put_file "$STATE_PATH" "$TMP_TGZ" "${STATE_SHA:-}")
    if [ "$code" = "200" ] || [ "$code" = "201" ]; then
      printf '%s\n' "$HASH" > "$HASH_FILE"
      log "state pushed after sha refresh"
      return 0
    fi
  fi
  log "state push failed (HTTP $code): $(head -c 200 /tmp/9rx-put.out 2>/dev/null)"
  return 0
}

# ---- boot ------------------------------------------------------------------
restore_state

log "starting seed instance on 127.0.0.1:$BOOT_PORT"
HOST=127.0.0.1 PORT=$BOOT_PORT 9routerx --service-process &
GPID=$!

shutdown_seed() {
  [ -n "${GPID:-}" ] || return 0
  kill "$GPID" 2>/dev/null || true
  wait "$GPID" 2>/dev/null || true
  GPID=
}

i=0
while [ "$i" -lt 200 ]; do
  curl -fsS -m 2 "$API/health" >/dev/null 2>&1 && break
  sleep 0.25; i=$((i + 1))
done
if [ "$i" -ge 200 ]; then log "gateway did not become healthy"; shutdown_seed; exit 1; fi
log "seed instance healthy"

curl -fsS -m 10 -c "$JAR" -H 'Content-Type: application/json' \
  -d "{\"password\":\"$INITIAL_PASSWORD\"}" "$API/api/auth/login" >/dev/null \
  || log "WARN: dashboard login failed — seeding may be incomplete"

# ---- seed one upstream, only when none is configured -----------------------
if [ -n "${UPSTREAM_BASE_URL:-}" ]; then
  HAVE=$(curl -fsS -m 10 -b "$JAR" "$API/api/connections" 2>/dev/null | grep -o '"provider"' | wc -l | tr -d ' ')
  if [ "${HAVE:-0}" -gt 0 ]; then
    log "upstream already configured ($HAVE) — not re-seeding"
  else
    case "${UPSTREAM_KIND:-openai}" in
      anthropic) PROV="anthropic-compatible" ;;
      *)         PROV="openai-compatible" ;;
    esac
    log "seeding upstream: $PROV -> $UPSTREAM_BASE_URL"
    curl -fsS -m 25 -b "$JAR" -H 'Content-Type: application/json' \
      -d "{\"provider\":\"$PROV\",\"authType\":\"apikey\",\"name\":\"${UPSTREAM_NAME:-seed}\",\"apiKey\":\"${UPSTREAM_API_KEY:-none}\",\"providerSpecificData\":{\"baseUrl\":\"$UPSTREAM_BASE_URL\"},\"isActive\":true}" \
      "$API/api/connections" >/dev/null \
      || log "WARN: upstream seed failed (check UPSTREAM_BASE_URL / UPSTREAM_API_KEY)"
  fi
elif [ "$PERSIST" = 1 ]; then
  log "no UPSTREAM_BASE_URL — using providers already inside the snapshot"
fi

shutdown_seed

# ---- enforce the client key row (idempotent) -------------------------------
# One row named 'client' carries GATEWAY_KEY with an empty hash on every boot:
#   restored snapshot already has it -> re-assert key + plaintext
#   snapshot has other keys          -> left untouched
#   fresh DB                         -> insert one
OUT=$(sqlite3 "$DB" <<SQL
UPDATE apiKeys SET keyHash='', lookupHash='', keyDisplay='render', isActive=1
  WHERE key='$GATEWAY_KEY';
UPDATE apiKeys SET key='$GATEWAY_KEY', keyHash='', lookupHash='', keyDisplay='render', isActive=1
  WHERE name='client' AND NOT EXISTS (SELECT 1 FROM apiKeys WHERE key='$GATEWAY_KEY');
INSERT INTO apiKeys (id, key, name, isActive, createdAt, keyHash, lookupHash, keyDisplay)
  SELECT 'render-client', '$GATEWAY_KEY', 'client', 1, '2026-01-01T00:00:00Z', '', '', 'render'
  WHERE NOT EXISTS (SELECT 1 FROM apiKeys WHERE key='$GATEWAY_KEY' OR id='render-client');
SELECT COUNT(*) FROM apiKeys WHERE key='$GATEWAY_KEY' AND keyHash='';
SQL
) || { log "ERROR: could not seed the API key row"; exit 1; }

ROWS=$(printf '%s' "$OUT" | tail -1 | tr -d '[:space:]')
[ "${ROWS:-0}" -ge 1 ] || { log "ERROR: plaintext key row missing after seed"; exit 1; }
log "key row ready (plaintext verifier)"

backup_state

# ---- serve -----------------------------------------------------------------
log "serving on 0.0.0.0:$PORT (persistence=$([ "$PERSIST" = 1 ] && echo on || echo off))"
env HOST="$HOST" PORT="$PORT" 9routerx --service-process &
SPID=$!

LOOP=""
on_term() {
  log "shutdown signal — final snapshot"
  [ -n "$LOOP" ] && kill "$LOOP" 2>/dev/null || true
  backup_state || true
  kill -TERM "$SPID" 2>/dev/null || true
  wait "$SPID" 2>/dev/null || true
  exit 0
}
trap on_term TERM INT

if [ "$PERSIST" = 1 ]; then
  ( while sleep "$INTERVAL"; do backup_state; done ) &
  LOOP=$!
fi

wait "$SPID" 2>/dev/null || true
