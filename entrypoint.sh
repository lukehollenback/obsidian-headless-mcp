#!/bin/bash
# obsidian-headless-mcp entrypoint (runs as root, briefly)
#
# Picks the non-root user everything runs as, makes sure that user owns and can write
# /config and /vault, then drops to it and hands over to run.sh. Nothing else runs as root.
#
# Which user:
#   1. PUID/PGID, if set in .env.
#   2. Otherwise whoever owns /config, if that isn't root.
#   3. Otherwise the built-in uid/gid 10001.
# On Synology, set PUID/PGID to a non-admin user and a group that has its own Read & Write
# entry on the folder (see the README): folder ACLs, not Linux ownership, decide access.
set -euo pipefail

APP_UID=10001
APP_GID=10001
CONFIG_DIR=/config
VAULT_DIR="${VAULT_PATH:-/vault}"

# tini starts after the switch to the non-root user. As root it couldn't pass on Docker's
# stop signal: the compose file drops the capability to signal another user's processes.
RUN=(/usr/bin/tini -- /usr/local/bin/run.sh)

log() { echo "[obsidian-headless-mcp] $*"; }

if [ "$(id -u)" != "0" ]; then
  # Already non-root (for example `user:` in compose). /config and /vault must be writable.
  exec "${RUN[@]}" "$@"
fi

if [ -n "${PUID:-}" ]; then
  RUN_UID="$PUID"; RUN_GID="${PGID:-$PUID}"; how="PUID/PGID"
elif [ "$(stat -c %u "$CONFIG_DIR")" != "0" ]; then
  RUN_UID="$(stat -c %u "$CONFIG_DIR")"; RUN_GID="$(stat -c %g "$CONFIG_DIR")"; how="owner of $CONFIG_DIR"
else
  RUN_UID="$APP_UID"; RUN_GID="$APP_GID"; how="built-in app user"
fi

if [ "$RUN_UID" = "0" ]; then
  log "ERROR: refusing to run as root. Set PUID/PGID in .env to a non-root user and group."
  exit 1
fi

# A vault whose folder has no permission bits at all is almost certainly a Synology share
# managed by ACLs (Synology reports mode 000 there). obsidian-remote-mcp copies a note's mode
# onto the new file when it saves an edit, so every edited note would end up at 000 with its
# ACL stripped: unreadable to everyone but root. Refuse writes on such a vault.
if [ "$(stat -c %a "$VAULT_DIR")" = "0" ]; then
  if [ "${VAULT_READ_ONLY:-true}" = "false" ]; then
    cat >&2 <<EOF
ERROR: $VAULT_DIR has no permission bits (mode 000), which on Synology means ACL-managed.
obsidian-remote-mcp would make every note it edits unreadable there. Switch the vault folder
to plain Linux permissions first (see "give the vault plain Linux permissions" in the README):
  sudo chown -R ${PUID:-1029}:${PGID:-65536} vault
  sudo find vault -type d -exec chmod 770 {} +
  sudo find vault -type f -exec chmod 660 {} +
Or set VAULT_READ_ONLY=true.
EOF
    exit 1
  fi
  log "WARNING: $VAULT_DIR is ACL-managed (mode 000). Fine while read-only; see the README before enabling writes."
fi

# Hand over anything not yet owned by the run-as user. Covers upgrades from v0.1.x, which
# ran as root, and files created as root (for example `ob login` run in a root shell).
for dir in "$CONFIG_DIR" "$VAULT_DIR"; do
  if [ -n "$(find "$dir" \( ! -user "$RUN_UID" -o ! -group "$RUN_GID" \) -print -quit 2>/dev/null)" ]; then
    log "giving $dir to uid $RUN_UID, gid $RUN_GID (one-time after an upgrade, or after files were created as root)"
    chown -R "$RUN_UID:$RUN_GID" "$dir"
  fi
done

drop() { setpriv --reuid="$RUN_UID" --regid="$RUN_GID" --clear-groups --inh-caps=-all -- "$@"; }

for dir in "$CONFIG_DIR" "$VAULT_DIR"; do
  # shellcheck disable=SC2016 # $1 is expanded by the inner shell
  if ! drop sh -c 'f="$1/.write-test"; : > "$f" && rm -f "$f"' _ "$dir" 2>/dev/null; then
    cat >&2 <<EOF
ERROR: uid $RUN_UID (gid $RUN_GID, from $how) can't write to $dir.
On Synology, folder ACLs decide who can write, not Linux ownership. An account that writes
only through a group (for example administrators) loses that group here, because the
container runs with just one group.
Fix one of these, then restart:
  - Set PUID and PGID in .env to a user and a group that the folder's ACL allows to write.
    Run 'id <user>' over SSH for the numbers. A non-admin user plus a group with its own
    Read & Write entry is the safest choice.
  - Or give that account its own Read & Write entry on the folder
    (File Station > Properties > Permission > Create).
EOF
    exit 1
  fi
done

# Record who we run as, so the `ob` wrapper (used from `docker exec` shells) matches.
echo "$RUN_UID:$RUN_GID" > /tmp/run-as

log "running as uid $RUN_UID, gid $RUN_GID ($how)"
exec setpriv --reuid="$RUN_UID" --regid="$RUN_GID" --clear-groups --inh-caps=-all -- "${RUN[@]}" "$@"
