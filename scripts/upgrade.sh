#!/usr/bin/env bash
# Finds the newest versions of everything this image is built from or installs, and with
# --apply writes them into the repo.
#
#   scripts/upgrade.sh           # report only
#   scripts/upgrade.sh --apply   # update the files, then review `git diff`
#
# Covers:
#   - mcp-auth-proxy            tag + commit                 (Dockerfile)
#   - obsidian-remote-mcp       latest commit on main        (Dockerfile MCP_REF)
#   - bun                       version obsidian-remote-mcp declares, + digest (Dockerfile)
#   - Obsidian Headless         version + full lockfile      (obsidian-headless/)
#   - Node and Go base images   tag + digest                 (Dockerfile)
#   - cloudflared               tag                          (docker-compose.yml)
# Needs: git, curl, perl, npm. Docker with buildx for image digests; without it, digests
# are skipped and reported. Works with the macOS system bash (3.2) and BSD tools.
set -euo pipefail

cd "$(dirname "$0")/.."

APPLY=false
[ "${1:-}" = "--apply" ] && APPLY=true

DOCKERFILE=Dockerfile
COMPOSE=docker-compose.yml
OB_DIR=obsidian-headless
CHANGES=0
WARNINGS=0

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*" >&2; WARNINGS=$((WARNINGS + 1)); }

replace() { # file regex replacement
  FROM="$2" TO="$3" perl -pi -e 's/$ENV{FROM}/$ENV{TO}/g' "$1"
}

arg_value() { sed -n "s/^ARG $1=//p" "$DOCKERFILE" | head -1; }
env_value() { sed -n "s/.*$1=\([^ \\\\]*\).*/\1/p" "$DOCKERFILE" | head -1; }

latest_tag() { # repo url, extended regex for stable tags
  git ls-remote --tags --refs --sort=-v:refname "$1" 2>/dev/null \
    | awk '{print $2}' | sed 's#^refs/tags/##' | grep -E "$2" | head -1
}

tag_commit() { # repo url, tag
  local c
  c="$(git ls-remote "$1" "refs/tags/$2^{}" | cut -f1)"
  [ -n "$c" ] || c="$(git ls-remote "$1" "refs/tags/$2" | cut -f1)"
  printf '%s' "$c"
}

image_digest() { # image:tag
  docker buildx version >/dev/null 2>&1 || return 1
  docker buildx imagetools inspect "$1" 2>/dev/null | awk '/^Digest:/ {print $2; exit}'
}

upgrade_image() { # label, image name, new tag
  local label="$1" name="$2" new_tag="$3" cur cur_tag cur_digest new_digest
  cur="$(grep -Eo "$name:[^@ ]+(@sha256:[0-9a-f]+)?" "$DOCKERFILE" | head -1)"
  cur_tag="${cur%%@*}"; cur_tag="${cur_tag#*:}"
  cur_digest=""; [ "$cur" != "${cur#*@}" ] && cur_digest="${cur#*@}"
  if ! new_digest="$(image_digest "$name:$new_tag")" || [ -z "$new_digest" ]; then
    warn "$label: can't look up the digest for $name:$new_tag (Docker with buildx needed). Current: $name:$cur_tag"
    return
  fi
  if [ "$new_tag" = "$cur_tag" ] && [ "$new_digest" = "$cur_digest" ]; then
    say "OK    $label $name:$cur_tag is current"; return
  fi
  if [ "$new_tag" = "$cur_tag" ]; then
    say "NEW   $label $name:$cur_tag was rebuilt (security and package updates)"
  else
    say "NEW   $label $name:$cur_tag -> $name:$new_tag"
  fi
  CHANGES=$((CHANGES + 1))
  if $APPLY; then
    replace "$DOCKERFILE" "$name:[^@ ]+(\@sha256:[0-9a-f]+)?( AS )" "$name:$new_tag@$new_digest\$2"
    replace "$DOCKERFILE" "^(FROM [^ ]*)$name:[^@ ]+(\@sha256:[0-9a-f]+)?\$" "\$1$name:$new_tag@$new_digest"
  fi
}

say "Checking for upgrades..."
say

# 1. mcp-auth-proxy (tag + commit)
url=https://github.com/sigbit/mcp-auth-proxy
cur_tag="$(arg_value PROXY_VERSION)"; cur_commit="$(arg_value PROXY_COMMIT)"
new_tag="$(latest_tag "$url" '^v[0-9]+\.[0-9]+\.[0-9]+$')"
if [ -z "$new_tag" ]; then
  warn "mcp-auth-proxy: could not list tags"
else
  new_commit="$(tag_commit "$url" "$new_tag")"
  if [ "$new_tag" = "$cur_tag" ] && [ "$new_commit" = "$cur_commit" ]; then
    say "OK    mcp-auth-proxy $cur_tag is the latest"
  elif [ "$new_tag" = "$cur_tag" ]; then
    warn "mcp-auth-proxy: tag $cur_tag now points to $new_commit, not $cur_commit. Someone moved the tag; find out why first."
  else
    say "NEW   mcp-auth-proxy $cur_tag -> $new_tag"
    say "      Review: $url/compare/$cur_tag...$new_tag"
    CHANGES=$((CHANGES + 1))
    if $APPLY; then
      replace "$DOCKERFILE" '^ARG PROXY_VERSION=.*' "ARG PROXY_VERSION=$new_tag"
      replace "$DOCKERFILE" '^ARG PROXY_COMMIT=.*' "ARG PROXY_COMMIT=$new_commit"
    fi
  fi
fi

# 2. obsidian-remote-mcp (no releases: latest commit on main)
url=https://github.com/nweii/obsidian-remote-mcp
cur_ref="$(env_value MCP_REF)"
new_ref="$(git ls-remote "$url" refs/heads/main | cut -f1)"
if [ -z "$new_ref" ]; then
  warn "obsidian-remote-mcp: could not read main"
elif [ "$new_ref" = "$cur_ref" ]; then
  say "OK    obsidian-remote-mcp ${cur_ref:0:7} is the latest commit on main"
else
  say "NEW   obsidian-remote-mcp ${cur_ref:0:7} -> ${new_ref:0:7}"
  say "      Review: $url/compare/$cur_ref...$new_ref"
  CHANGES=$((CHANGES + 1))
  $APPLY && replace "$DOCKERFILE" "MCP_REF=[0-9a-f]{40}" "MCP_REF=$new_ref"
fi

# 3. bun: the version obsidian-remote-mcp declares at the (new) pinned commit
ref="$new_ref"; [ -n "$ref" ] || ref="$cur_ref"
want_bun="$(curl -fsS "https://raw.githubusercontent.com/nweii/obsidian-remote-mcp/$ref/package.json" 2>/dev/null \
  | sed -n 's/.*"packageManager": *"bun@\([0-9.]*\)".*/\1/p')"
if [ -z "$want_bun" ]; then
  warn "bun: could not read obsidian-remote-mcp's packageManager version"
else
  upgrade_image "bun" "oven/bun" "$want_bun"
fi

# 4. Obsidian Headless (version + whole dependency tree)
cur_ob="$(sed -n 's/.*"obsidian-headless": *"\([^"]*\)".*/\1/p' "$OB_DIR/package.json")"
new_ob="$(npm view obsidian-headless version 2>/dev/null || true)"
if [ -z "$new_ob" ]; then
  warn "Obsidian Headless: could not reach the npm registry"
else
  if [ "$new_ob" = "$cur_ob" ]; then
    say "OK    Obsidian Headless $cur_ob is the latest"
  else
    say "NEW   Obsidian Headless $cur_ob -> $new_ob"
    say "      Notes: https://obsidian.md/help/headless"
    CHANGES=$((CHANGES + 1))
  fi
  if $APPLY; then
    replace "$OB_DIR/package.json" '"obsidian-headless": *"[^"]*"' "\"obsidian-headless\": \"$new_ob\""
    # Re-resolve the dependency tree too, so dependency fixes come along.
    (cd "$OB_DIR" && rm -f package-lock.json && npm install --package-lock-only --no-audit --no-fund >/dev/null)
  fi
fi

# 5. Base images: refresh digests for the current Node and Go lines
upgrade_image "Node" "node" "$(grep -Eo 'node:[^@ ]+' "$DOCKERFILE" | head -1 | cut -d: -f2)"
cur_go="$(grep -Eo 'golang:[^@ ]+' "$DOCKERFILE" | head -1)"
go_suffix="$(printf '%s' "${cur_go#golang:}" | sed -E 's/^[0-9.]+//')"
if new_go="$(curl -fsS 'https://go.dev/VERSION?m=text' 2>/dev/null | head -1 | sed 's/^go//')" && [ -n "$new_go" ]; then
  upgrade_image "Go" "golang" "$new_go$go_suffix"
else
  warn "Go: could not reach go.dev"
fi
say "      Node major version is not changed automatically. Check https://nodejs.org for a newer LTS."

# 6. cloudflared
cur_cf="$(grep -Eo 'cloudflare/cloudflared:[^[:space:]]+' "$COMPOSE" | head -1)"; cur_cf="${cur_cf#*:}"
new_cf="$(latest_tag https://github.com/cloudflare/cloudflared '^[0-9]{4}\.[0-9]+\.[0-9]+$')"
if [ -z "$new_cf" ]; then
  warn "cloudflared: could not list tags"
elif [ "$new_cf" = "$cur_cf" ]; then
  say "OK    cloudflared $cur_cf is the latest"
else
  say "NEW   cloudflared $cur_cf -> $new_cf"
  CHANGES=$((CHANGES + 1))
  $APPLY && replace "$COMPOSE" 'cloudflare/cloudflared:[^\s]+' "cloudflare/cloudflared:$new_cf"
fi

say
if [ "$CHANGES" -eq 0 ]; then
  say "Everything is up to date."
elif $APPLY; then
  say "Updated $CHANGES item(s). Next: review \`git diff\` and the upstream changes linked above,"
  say "then open a pull request so CI builds and tests the image."
else
  say "$CHANGES upgrade(s) available. Run again with --apply to write them."
fi
[ "$WARNINGS" -eq 0 ] || say "$WARNINGS warning(s) above."
