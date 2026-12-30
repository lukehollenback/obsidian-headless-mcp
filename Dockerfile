# obsidian-headless-mcp
#
# Runs, in one container:
#   - Obsidian Headless: Obsidian Sync without the desktop app
#   - obsidian-remote-mcp: a remote MCP server for the vault, bound to localhost only
#   - mcp-auth-proxy: the OAuth sign-in gate in front of it, the only thing exposed
#
# What's bundled and what isn't:
#   - mcp-auth-proxy (MIT) is built from source and bundled.
#   - Obsidian Headless is proprietary and obsidian-remote-mcp has no license, so neither
#     can be redistributed. The container installs them on first start, into /config/app,
#     from pinned sources: Obsidian Headless and its whole dependency tree from the
#     lockfile in obsidian-headless/ (every package checked against its integrity hash),
#     and obsidian-remote-mcp from a pinned commit with its own frozen lockfile.
#
# Supply chain: base images are pinned by digest, and each source is pinned to an exact
# version or commit. To upgrade, run scripts/upgrade.sh (see the README).

ARG PROXY_VERSION=v2.11.5
ARG PROXY_COMMIT=54220d9811390a37f65104d2372a228cdb7b3fe2

FROM --platform=$BUILDPLATFORM golang:1.27.5-trixie@sha256:9e90ede802d84ae4c908cea5ebd9751386bd5c925d94e51c45b38844341e4e50 AS proxy

ARG PROXY_VERSION
ARG PROXY_COMMIT
ARG TARGETOS
ARG TARGETARCH

ENV CGO_ENABLED=0 \
    GOTOOLCHAIN=local \
    GOFLAGS=-mod=readonly

WORKDIR /src
RUN set -eu; \
    git clone -q --depth 1 --branch "$PROXY_VERSION" https://github.com/sigbit/mcp-auth-proxy.git .; \
    actual="$(git rev-parse HEAD)"; \
    if [ "$actual" != "$PROXY_COMMIT" ]; then \
      echo "ERROR: mcp-auth-proxy tag $PROXY_VERSION is at $actual, expected $PROXY_COMMIT" >&2; exit 1; \
    fi; \
    GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -buildvcs=false -ldflags="-s -w" \
      -o /out/mcp-auth-proxy .; \
    mkdir -p /out/licenses/mcp-auth-proxy && cp LICENSE /out/licenses/mcp-auth-proxy/

FROM oven/bun:1.3.11@sha256:0733e50325078969732ebe3b15ce4c4be5082f18c4ac1a0f0ca4839c2e4e42a7 AS bun

FROM node:26.15.1-bookworm-slim@sha256:91800df00693b328158b9ed5ed77eb28d63afdba500fed37789eed57dc17e214

ARG PROXY_VERSION

LABEL org.opencontainers.image.title="obsidian-headless-mcp" \
      org.opencontainers.image.description="Obsidian Headless sync + obsidian-remote-mcp behind an OAuth sign-in gate, for Claude custom connectors" \
      org.opencontainers.image.source="https://github.com/lukehollenback/obsidian-headless-mcp" \
      org.opencontainers.image.licenses="MIT" \
      io.github.lukehollenback.mcp-auth-proxy.version="$PROXY_VERSION"

# git: fetches obsidian-remote-mcp by commit. tini: PID 1, started by entrypoint.sh.
# setpriv (util-linux, in the base image) drops from root to the run-as user.
RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates tini \
 && rm -rf /var/lib/apt/lists/*

COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun
COPY --from=proxy /out/mcp-auth-proxy /usr/local/bin/mcp-auth-proxy
COPY --from=proxy /out/licenses/ /usr/share/licenses/
COPY obsidian-headless/package.json obsidian-headless/package-lock.json /opt/obsidian-headless/
COPY --chmod=755 entrypoint.sh run.sh ob /usr/local/bin/

# What gets installed on first start (bump with scripts/upgrade.sh)
ENV MCP_REPO=https://github.com/nweii/obsidian-remote-mcp.git \
    MCP_REF=cf38178a4d3fa1b96d0abfd688ae45b4f2e2fff9

# Runtime defaults. Everything here can be overridden in .env.
ENV HOME=/config/headless \
    VAULT_PATH=/vault \
    PORT=3456 \
    BACKEND_PORT=3457 \
    DATA_PATH=/config/auth \
    LOG_DIR=/config/mcp/logs \
    TOKEN_STORE_PATH=/config/mcp/tokens.json \
    VAULT_READ_ONLY=true

VOLUME ["/vault", "/config"]
EXPOSE 3456

# Healthy once the sign-in gate answers OAuth discovery. The long start period covers the
# first-start install. If any of the three processes exits, the container exits and Docker
# restarts it.
HEALTHCHECK --interval=60s --timeout=10s --start-period=300s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||3456)+'/.well-known/oauth-authorization-server').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
