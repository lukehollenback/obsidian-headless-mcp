#!/bin/bash
# obsidian-headless-mcp: everything after the drop from root
#
# 1. Installs Obsidian Headless and obsidian-remote-mcp into /config/app from pinned sources
#    (first start, or when the pinned versions or the image's Node major version change).
# 2. With arguments (for example `ob login`), runs that command and exits.
# 3. Without arguments, runs three processes side by side and exits if any of them stops,
#    so Docker restarts the container:
#      - Obsidian Headless sync (if Sync is set up)
#      - obsidian-remote-mcp on 127.0.0.1:$BACKEND_PORT, reachable only inside the container
#      - mcp-auth-proxy on :$PORT, the sign-in gate and the only thing exposed
set -uo pipefail

APP_DIR=/config/app
OB_DIR="$APP_DIR/obsidian-headless"
MCP_DIR="$APP_DIR/obsidian-remote-mcp"
OB_LOCK=/opt/obsidian-headless/package-lock.json

log() { echo "[obsidian-headless-mcp] $*"; }

# The lockfile, plus the ABI of the Node that runs it: better-sqlite3's native module only
# loads in the Node major version it was installed for.
headless_stamp() {
  echo "$(sha256sum "$OB_LOCK" | cut -d' ' -f1) node-abi-$(node -p process.versions.modules)"
}

install_headless() {
  local want; want="$(headless_stamp)"
  if [ "$(cat "$OB_DIR/.installed" 2>/dev/null)" = "$want" ]; then
    return 0
  fi
  log "installing Obsidian Headless from the pinned lockfile (first start or version change)..."
  local tmp="$OB_DIR.tmp"
  rm -rf "$tmp" && mkdir -p "$tmp" || return 1
  cp /opt/obsidian-headless/package.json "$OB_LOCK" "$tmp/" || return 1
  # Every package is checked against its integrity hash in the lockfile. Install scripts are
  # off except for better-sqlite3, which fetches its prebuilt native module.
  (cd "$tmp" \
    && npm ci --ignore-scripts --no-audit --no-fund --cache /tmp/npm-cache \
    && npm rebuild better-sqlite3 --cache /tmp/npm-cache) || return 1
  echo "$want" > "$tmp/.installed"
  rm -rf "$OB_DIR" && mv "$tmp" "$OB_DIR"
  log "Obsidian Headless $(node -p "require('$OB_DIR/node_modules/obsidian-headless/package.json').version") installed"
}

install_mcp() {
  if [ "$(cat "$MCP_DIR/.installed" 2>/dev/null)" = "$MCP_REPO@$MCP_REF" ]; then
    return 0
  fi
  log "installing obsidian-remote-mcp at $MCP_REF (first start or version change)..."
  local tmp="$MCP_DIR.tmp"
  rm -rf "$tmp" && mkdir -p "$tmp" || return 1
  git -C "$tmp" init -q \
    && git -C "$tmp" remote add origin "$MCP_REPO" \
    && git -C "$tmp" fetch -q --depth 1 origin "$MCP_REF" \
    && git -C "$tmp" checkout -q --detach FETCH_HEAD \
    || return 1
  if [ "$(git -C "$tmp" rev-parse HEAD)" != "$MCP_REF" ]; then
    log "ERROR: fetched commit doesn't match MCP_REF (MCP_REF must be a full commit SHA)"
    return 1
  fi
  rm -rf "$tmp/.git"
  (cd "$tmp" && BUN_INSTALL_CACHE_DIR=/tmp/bun-cache \
    bun install --frozen-lockfile --production --omit=optional) || return 1
  echo "$MCP_REPO@$MCP_REF" > "$tmp/.installed"
  rm -rf "$MCP_DIR" && mv "$tmp" "$MCP_DIR"
  log "obsidian-remote-mcp installed"
}

export NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_FUND=false

mkdir -p "$HOME" "$APP_DIR" "$DATA_PATH" "$(dirname "$TOKEN_STORE_PATH")" "$LOG_DIR"

if ! install_headless; then
  log "ERROR: could not install Obsidian Headless. Check internet access (npm registry and GitHub)."
  exit 1
fi
if ! install_mcp; then
  log "ERROR: could not install obsidian-remote-mcp at $MCP_REF. Check MCP_REF and internet access."
  exit 1
fi

# Setup mode: run the given command (for example `ob login`) and exit
if [ "$#" -gt 0 ]; then
  exec "$@"
fi

# --- Settings carried over from v0.1.x ------------------------------------------------
if [ -z "${EXTERNAL_URL:-}" ] && [ -n "${MCP_BASE_URL:-}" ]; then
  log "WARNING: MCP_BASE_URL is deprecated; rename it to EXTERNAL_URL in .env"
  export EXTERNAL_URL="$MCP_BASE_URL"
fi
if [ -z "${PASSWORD:-}" ] && [ -z "${PASSWORD_HASH:-}" ] && [ -n "${APPROVAL_PASSWORD:-}" ]; then
  log "WARNING: APPROVAL_PASSWORD is deprecated; replace it with PASSWORD_HASH in .env (see the README)"
  export PASSWORD="$APPROVAL_PASSWORD"
fi
if [ -z "${EXTERNAL_URL:-}" ]; then
  log "ERROR: set EXTERNAL_URL in .env to the server's public HTTPS address, without /mcp"
  exit 1
fi
if [ -z "${PASSWORD:-}" ] && [ -z "${PASSWORD_HASH:-}" ]; then
  log "ERROR: set PASSWORD_HASH (or PASSWORD) in .env; see the README"
  exit 1
fi

# --- Internal credentials between the gate and the backend ----------------------------
# A fresh random key on every start. Only mcp-auth-proxy knows it and adds it to the
# requests it forwards; obsidian-remote-mcp accepts nothing else. Its own OAuth sign-in is
# also given random values, and stays unreachable: the backend listens on localhost only,
# and the gate answers every outside request itself or requires its own token.
rand() { node -e "process.stdout.write(require('crypto').randomBytes(32).toString('base64url'))"; }
INTERNAL_KEY="$(rand)"

pids=()

if ob sync-status --path "$VAULT_PATH" >/dev/null 2>&1; then
  log "starting Obsidian Headless sync for $VAULT_PATH"
  ob sync --continuous --path "$VAULT_PATH" &
  pids+=($!)
else
  log "WARNING: Obsidian Sync is not set up for $VAULT_PATH yet."
  log "Run the one-time setup from the README (ob login, ob sync-setup), then restart."
  log "Starting the MCP server only."
fi

# Writes are on only when VAULT_READ_ONLY=false. vault:cli (controlling a desktop Obsidian
# app) is never granted: there's no app here.
if [ "${VAULT_READ_ONLY:-true}" = "false" ]; then scopes="vault:write"; else scopes="none"; fi

log "starting obsidian-remote-mcp on 127.0.0.1:$BACKEND_PORT (read-only: ${VAULT_READ_ONLY:-true})"
(
  cd "$MCP_DIR" || exit 1
  exec env -u PASSWORD -u PASSWORD_HASH -u CLOUDFLARE_TUNNEL_TOKEN -u APPROVAL_PASSWORD \
    HOST=127.0.0.1 PORT="$BACKEND_PORT" \
    MCP_BASE_URL="http://127.0.0.1:$BACKEND_PORT" \
    MCP_CLIENT_ID="internal-$(rand)" \
    APPROVAL_PASSWORD="$(rand)" \
    MCP_STATIC_BEARER_TOKEN="$INTERNAL_KEY" \
    MCP_STATIC_BEARER_SCOPES="$scopes" \
    bun run src/server.ts
) &
pids+=($!)

log "starting the sign-in gate (mcp-auth-proxy) on :$PORT"
env -u APPROVAL_PASSWORD -u CLOUDFLARE_TUNNEL_TOKEN \
  LISTEN=":$PORT" NO_AUTO_TLS=true HTTP_STREAMING_ONLY=true \
  PROXY_BEARER_TOKEN="$INTERNAL_KEY" \
  mcp-auth-proxy -- "http://127.0.0.1:$BACKEND_PORT" &
pids+=($!)
unset INTERNAL_KEY

# shellcheck disable=SC2329 # invoked by the trap below
stop() {
  log "stopping..."
  kill -TERM "${pids[@]}" 2>/dev/null
  wait "${pids[@]}" 2>/dev/null
  exit 0
}
trap stop TERM INT

wait -n "${pids[@]}"
status=$?
log "a process exited with status $status; stopping so Docker restarts the container"
kill -TERM "${pids[@]}" 2>/dev/null
wait "${pids[@]}" 2>/dev/null
exit 1
