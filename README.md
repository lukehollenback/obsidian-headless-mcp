<div align="center">
  <img src="assets/icon.svg" alt="obsidian-headless-mcp logo" width="64" height="64">
  <h1>obsidian-headless-mcp<br><sub>Your Obsidian Vault for Claude, From Your NAS</sub></h1>
  <a href="https://github.com/lukehollenback/obsidian-headless-mcp/actions/workflows/publish.yml"><img src="https://img.shields.io/github/actions/workflow/status/lukehollenback/obsidian-headless-mcp/publish.yml?label=build%20and%20test" alt="Build and test"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/lukehollenback/obsidian-headless-mcp" alt="License"></a>
</div>

Gives Claude (web, mobile, scheduled tasks) and other MCP clients access to your Obsidian vault, from a container on your own NAS or server. No desktop app has to be running. Obsidian's own [command-line Sync client](https://obsidian.md/help/headless) keeps the vault current, [obsidian-remote-mcp](https://github.com/nweii/obsidian-remote-mcp) provides the tools, and an OAuth sign-in and a Cloudflare Tunnel make them reachable from anywhere, by you only. It's the same pattern as [icloud-remote-mcp](https://github.com/lukehollenback/icloud-remote-mcp) and [web-remote-mcp](https://github.com/lukehollenback/web-remote-mcp), and isn't affiliated with Obsidian.

## How It Fits Together

```
Claude ──HTTPS──► Cloudflare ──tunnel──► cloudflared ──HTTP──► mcp-auth-proxy ──► obsidian-remote-mcp ──► /vault ◄──► Obsidian Sync ◄──► your devices
                                         └────────────── Docker network on your server ──────────────┘
```

| Piece | Container | What it does |
|---|---|---|
| [Obsidian Headless](https://obsidian.md/help/headless) | `obsidian-headless-mcp` | Obsidian's official command-line Sync client. It keeps a copy of your vault current through Obsidian Sync. |
| [obsidian-remote-mcp](https://github.com/nweii/obsidian-remote-mcp) | `obsidian-headless-mcp` | The MCP server for that vault, with read-only mode and `.mcpignore`. It listens on localhost only, inside the container. |
| [mcp-auth-proxy](https://github.com/sigbit/mcp-auth-proxy) | `obsidian-headless-mcp` | The OAuth 2.1 sign-in gate, and the only thing the container exposes. It serves `/mcp` and forwards only requests that carry a token it issued. |
| [cloudflared](https://github.com/cloudflare/cloudflared) | `obsidian-cloudflared` | Connects the tunnel, which gives the server a public HTTPS address without opening ports on your router. |

Claude's cloud calls the server, so a VPN or LAN address won't work. To use Tailscale Funnel or a reverse proxy instead of Cloudflare, delete the `cloudflared` service and point yours at `obsidian:3456`. cloudflared stays in its own container so it updates on its own schedule, straight from Cloudflare.

You need:

- An [Obsidian Sync](https://obsidian.md/sync) subscription
- Docker with Compose, on an always-on machine (Synology Plus models, other NAS boxes, a home server or a VPS). Images are built for `amd64` and `arm64`.
- A domain on Cloudflare (free plan) for the tunnel. Tailscale Funnel or a reverse proxy also work.

### How Sign-In Works

The tunnel secures the connection, not who can use it. Your server's address is public, and anyone can reach it. mcp-auth-proxy decides who gets in:

1. Claude finds the sign-in endpoints at `/.well-known/oauth-authorization-server` and registers itself as a client. There's no client ID to set up.
2. You're sent to the sign-in page in your browser. You enter your [sign-in password](#sign-in-password) and approve the connection.
3. Claude gets an access token (valid 24 hours) and a refresh token (valid 30 days, replaced on each use). As long as the connector is used at least once a month, it stays signed in.
4. Every request to `/mcp` without a valid token gets 401 Unauthorized.

Behind the gate, obsidian-remote-mcp accepts only one credential: a random key that mcp-auth-proxy adds to the requests it forwards. A new key is made at every start and never leaves the container. obsidian-remote-mcp's own OAuth sign-in isn't used and can't be reached from outside.

Tokens, registered clients and the signing keys live in `config/auth/`. To sign out every client, stop the container, delete that folder and start it again. New signing keys are created, so every existing token stops working at once. Disconnecting a connector in Claude doesn't do this on the server: an access token it already holds stays valid until it expires (up to 24 hours).

## The Image

- **What's bundled.** mcp-auth-proxy (MIT) is built from source and bundled, with its license in `/usr/share/licenses`. Obsidian Headless is proprietary and obsidian-remote-mcp has no license, so neither can be redistributed, and both stay under their owners' terms. On first start, the container installs them into `config/app` from pinned sources. Later starts reuse that copy. The first start takes 1–2 minutes and needs internet access.
- **Pinned supply chain.**
  - Obsidian Headless and its whole dependency tree come from the lockfile in [`obsidian-headless/`](obsidian-headless/). npm checks every package against its integrity hash.
  - Install scripts are turned off, except for better-sqlite3, which downloads its prebuilt native module.
  - obsidian-remote-mcp is fetched by exact commit (`MCP_REF`), and its own frozen lockfile pins its dependencies.
  - mcp-auth-proxy is pinned to a tag and that tag's commit, so the build fails if the tag is moved.
  - Base images (Node, Bun, Go) are pinned by digest.
- **Runs unprivileged.** The container starts as root only long enough to pick a user, give it `config/` and `vault/`, and check it can write there. Then everything runs as that user. By default that's whoever owns `config/`; you can choose with `PUID`/`PGID`. The compose file also makes the filesystem read-only, drops every Linux capability except the three that startup step needs, and blocks privilege escalation.
- **Tested on every build.** CI starts the image with the compose file's hardening and runs [an end-to-end test](tests/smoke_test.py). It walks through Claude's full sign-in flow, checks that bad passwords, tokens, redirect addresses and missing PKCE are refused, and reads a note through the gate. It also checks that read-only mode refuses writes, that nothing runs as root, that stopping the container shuts everything down cleanly, that the backend can't be reached from outside, and that secrets stay out of the logs.
- **Build records.** Published images carry SBOM and provenance attestations.

## Setup

### Step 1: Create the folders and settings.

Create a folder (for example `/volume1/docker/obsidian` on Synology) containing:

```
docker-compose.yml   (from this repo)
.env                 (copy of .env.example, filled in)
vault/               (empty)
config/              (empty)
```

Create the folders yourself, as your own NAS user (in File Station on Synology). Back up your vault before you start.

#### On Synology: pick the user the container runs as.

Synology shared folders decide who can write with their own ACLs (File Station → Properties → **Permission**), not with Linux file ownership. An account that isn't on that list, directly or through a group, gets "permission denied" even on a folder it owns.

The catch: an admin account usually writes only through the `administrators` group. The container switches to one user and one group, so that membership is lost, and even your own admin account can't write. The container then stops with an error explaining this.

The clean fix is a non-admin user plus a group that has its own **Read & Write** entry on the folder. Synology's `docker` share often already has a `docker` group like that.

1. In File Station, check the project folder's **Permission** tab for a group with Read & Write other than `administrators`. If there isn't one, create a group (Control Panel → User & Group), give it Read & Write on the folder, and create a user with no app access in that group.
2. Make sure that user isn't in `administrators`.
3. Over SSH, get the numbers:

   ```bash
   id docker
   # uid=1029(docker) gid=100(users) groups=100(users),65536(docker)
   ```

4. Add the user's uid and that group's number (not `users`) to `.env`:

   ```
   PUID=1029
   PGID=65536
   ```

Also check that tab for `Everyone` with Read. It's often inherited from the share, and it lets every NAS account read `.env`. Remove it from the share or the project folder.

#### On Synology: give the vault plain Linux permissions.

On a Synology share, a file whose access comes from ACLs reports its permission bits as `000`. obsidian-remote-mcp copies a note's permission bits onto the new file when it saves an edit, so on an ACL-managed vault every note Claude edits ends up at `000`, with its ACL gone. Nobody can read it afterward, not even Obsidian Sync. (Running as root hides this, because root can read anything.)

So keep `config/` on the share's ACLs, but switch `vault/` to plain Linux permissions owned by the container's user. Over SSH, in the project folder, with the container stopped, and with your own `PUID:PGID` in the first command:

```bash
sudo chown -R 1029:65536 vault
```

```bash
sudo find vault -type d -exec chmod 770 {} +
```

```bash
sudo find vault -type f -exec chmod 660 {} +
```

Edited notes then keep `660`. The vault becomes reachable only by that user and group (and by admins with `sudo`), which is fine: your devices get it through Obsidian Sync. With `VAULT_READ_ONLY=false`, the container refuses to start on a vault folder whose permission bits are `000`, and says how to fix it.

### Step 2: Create the tunnel.

In the Cloudflare dashboard, go to **Networking → Tunnels → Create tunnel → Docker**. Copy the token into `.env` as `CLOUDFLARE_TUNNEL_TOKEN`.

Add a public hostname such as `vault.example.com` with service **HTTP** and URL **`obsidian:3456`** (the compose service name, not localhost). Set `EXTERNAL_URL` in `.env` to `https://vault.example.com`.

> [!NOTE]
> Cloudflare might not let you add a public hostname until the container has connected to the tunnel once. If so, fill in `EXTERNAL_URL` with the hostname you plan to use, start the project, then add the hostname.

### Step 3: Start it.

**Command line:**

```bash
docker compose up -d
```

```bash
docker compose logs -f obsidian
```

**Synology Container Manager:** go to **Project → Create**, set the path to your folder, use the existing `docker-compose.yml`, then click through to **Done**.

Wait for `running as uid …` and then `starting the sign-in gate`. It will warn that Sync isn't set up yet. That's expected.

### Step 4: Connect Obsidian Sync (once).

Open a shell in the container. On the command line, use `docker exec -it obsidian-headless-mcp bash`. In Synology Container Manager, use **Container → obsidian-headless-mcp → Terminal → Create**. Then run:

```bash
ob login
```

```bash
ob sync-list-remote
```

```bash
ob sync-setup --vault "Your Vault Name" --path /vault --device-name NAS
```

```bash
ob sync --path /vault
```

`ob` runs as the container's user even from a root shell, so the files it creates belong to the right user. The last command downloads the vault. Then restart the container. The logs should show `starting Obsidian Headless sync`. Your login is stored in `config/` and survives restarts and upgrades.

### Step 5: Connect Claude.

claude.ai → **Customize → Connectors → + → Add custom connector**

- URL: `https://vault.example.com/mcp`
- Leave the OAuth Client ID and secret blank. Claude registers itself.
- Sign in with your [sign-in password](#sign-in-password) and approve.

The connector then works in claude.ai, the mobile apps and scheduled tasks. For scheduled tasks, set the vault tools to "Always allow" so unattended runs don't stall.

**Claude Code:**

```bash
claude mcp add --transport http obsidian https://vault.example.com/mcp
```

Claude Code opens the same sign-in page in your browser.

## Configuration

Set these in `.env`. obsidian-remote-mcp's vault options are in its [server reference](https://github.com/nweii/obsidian-remote-mcp/blob/main/docs/server.md), and mcp-auth-proxy's in its [configuration reference](https://github.com/sigbit/mcp-auth-proxy/blob/main/docs/docs/configuration.md). Sign-in, port and auth settings for obsidian-remote-mcp are set by the container and can't be overridden.

| Variable | Default | Description |
|---|---|---|
| `EXTERNAL_URL` | (required) | Public HTTPS address, without `/mcp` |
| `PASSWORD_HASH` | (required, or `PASSWORD`) | bcrypt hash of the sign-in password. See [Sign-in password](#sign-in-password). |
| `PASSWORD` | unset | The sign-in password in plain text, instead of `PASSWORD_HASH` |
| `CLOUDFLARE_TUNNEL_TOKEN` | (required for the tunnel) | Cloudflare Tunnel token |
| `VAULT_READ_ONLY` | `true` | Set to `false` to allow edits |
| `VAULT_CONTEXT_PATH` | `AGENTS.md`, then `CLAUDE.md` | Vault-relative path of the guidance note agents read at the start of a session. Case-sensitive. |
| `DAILY_NOTE_PATH_TEMPLATE` | unset | Where daily notes live, e.g. `Daily/{YYYY}-{MM}-{DD}.md` |
| `PUID`, `PGID` | owner of `config/` | User and group everything runs as. See [On Synology](#on-synology-pick-the-user-the-container-runs-as). |
| `CONSENT_TITLE`, `CONSENT_DESCRIPTION` | empty | Text on the sign-in approval page |

### Sign-In Password

This is the password you type on the sign-in page when you connect a client. The page has no lockout after failed attempts, so make it long and random.

**Generate a password and its hash** on a Mac (`htpasswd` and `openssl` are built in):

```bash
pw=$(openssl rand -hex 32); echo "Password: $pw"; printf '%s' "$pw" | htpasswd -niBC 12 "" | tr -d ':\n'; echo; unset pw
```

- Save the **password** in your password manager. You paste it on the sign-in page each time you connect a client.
- Put the **hash** in `.env`, in single quotes. Without them, Docker Compose reads parts of the hash as variables (`$abc…`) and quietly corrupts it, which leaves you with a hash no password matches:

  ```
  PASSWORD_HASH='$2y$12$…'
  ```

**To use a password you already have**, hash it on its own; `htpasswd` asks for it twice: `htpasswd -nBC 12 "" | tr -d ':\n'; echo`. **Without `htpasswd`**, run it from Docker: `docker run --rm -it httpd:alpine htpasswd -nBC 12 ""`, then remove the leading `:` yourself.

Set `PASSWORD_HASH` or `PASSWORD`, never both. With both set, either password signs in.

### Applying Changes

After changing `.env`, recreate the container with `docker compose up -d`. In Container Manager, use **Project → Action → Build**. Then start a new chat, because Claude fixes its tool list when a chat starts.

## Security

- **Start read-only.** With write access, a prompt injection in something an AI reads could edit or delete notes. Leave `VAULT_READ_ONLY=true` until you trust your setup.
- **Hide folders** by adding a `.mcpignore` file to the vault root, for example `Private/` or `**/Journal`.
- **The sign-in page has no lockout.** Use a long random [sign-in password](#sign-in-password). Each guess also costs a bcrypt check. For more protection, add a Cloudflare rate-limiting rule (the free plan includes one) on `/.auth/login` and `/.idp/register`. You can also put Cloudflare Access in front of the browser sign-in paths only, `/.auth/*` and `/.idp/auth*`. Leave `/mcp`, `/.well-known/*`, `/.idp/register` and `/.idp/token` open, because Claude's servers call them without a browser.
- **Only approve connections you started.** For 10 minutes after you sign in, a new connection request needs only a click on **Authorize**. Before clicking, check that the page says the result goes to `https://claude.ai/...`.
- **Anyone can register a client.** That's how Claude connects without a client ID, and a registered client still can't do anything until you sign in and approve it.
- **On Synology, the vault must use plain Linux permissions** before you allow edits. See [above](#on-synology-give-the-vault-plain-linux-permissions).
- **Your Obsidian login lives in `config/`.** Anyone who can read that folder can use your Sync account. Keep `config/` and `.env` readable only by the container's user and admins.
- **Cloudflare sees the traffic.** The tunnel ends TLS at Cloudflare, so note contents pass through Cloudflare's network in the clear on the way to the container.
- **Remaining download.** better-sqlite3 fetches its prebuilt native module from its GitHub releases on first start, without a pinned checksum. Everything else is checked against a pinned hash or commit.
- **Upstream trust.** You're trusting obsidian-remote-mcp (one maintainer, no releases), Obsidian Headless (beta) and mcp-auth-proxy with your vault. Each build pins them, so nothing changes until a pull request here changes a pin. If your server updates on a schedule, whatever is merged to `main` reaches it, so review Dependabot's pull requests before merging them.

## Upkeep

### Updating Your Server

Every change merged to `main` is tested, then published as `ghcr.io/lukehollenback/obsidian-headless-mcp:latest`, which `docker-compose.yml` uses. To update, run this in the project folder, then start a new Claude chat:

```bash
docker compose pull && docker compose up -d
```

The `pull` matters. **Build** in Container Manager often won't download a newer image under a tag it already has.

**To update on a schedule on Synology,** go to **Control Panel → Task Scheduler → Create → Scheduled Task → User-defined script**, choose the user `root` and a weekly time, and enter this with your own folder:

```bash
cd /volume1/docker/obsidian-headless-mcp && docker compose -p obsidian-headless-mcp pull && docker compose -p obsidian-headless-mcp up -d
```

The name after `-p` must match the project's name in Container Manager. Otherwise the job starts a second project, whose container names clash with the first. The same command updates cloudflared, which also follows `:latest`. Containers restart only when an image or the configuration changed.

**To go back to an earlier build,** replace `latest` in `docker-compose.yml` with `sha-` and the first seven characters of that commit, such as `sha-1a2b3c4`, and run the same command. Every build is listed on the [package page](https://github.com/lukehollenback/obsidian-headless-mcp/pkgs/container/obsidian-headless-mcp). This also pins it, so nothing updates until you change it back.

Versions before this used release lines such as `:0.1` and `:0.2`. Those tags no longer move, so a `docker-compose.yml` that still names one gets no more updates. Change it to `:latest`.

A new release with newer versions of Obsidian Headless, obsidian-remote-mcp or Node installs the tools again on its first start, which needs internet access. Your vault, Sync login and sign-ins are kept.

### Upgrading What's in the Image

This is for changing what the image contains. Your server doesn't need it: it picks up each new build as described in [Updating your server](#updating-your-server).

The bundled tools and base images are pinned to exact versions, so a new one only arrives through a pull request. Only the base system's few OS packages are taken fresh at each build. cloudflared isn't part of the image, and `docker-compose.yml` follows its `:latest`.

**1. Find upgrades.** Each week, Dependabot opens pull requests for the base images, the workflow's actions and Obsidian Headless. It doesn't watch obsidian-remote-mcp or mcp-auth-proxy, so run the script for those, from a clone of this repo on a machine with Docker and npm. It covers everything in the table:

```bash
scripts/upgrade.sh
```

That only reports what's out of date. To write the new versions into the files:

```bash
scripts/upgrade.sh --apply
```

| What | Where it's pinned | How the script finds the newest |
|---|---|---|
| mcp-auth-proxy | `PROXY_VERSION` and `PROXY_COMMIT` in the Dockerfile | Newest release tag, and that tag's commit |
| obsidian-remote-mcp | `MCP_REF` in the Dockerfile | Latest commit on `main` (it has no releases) |
| Bun | `oven/bun:` tag and digest in the Dockerfile | The version obsidian-remote-mcp declares, then its digest |
| Obsidian Headless | [`obsidian-headless/`](obsidian-headless/) | Newest npm version; regenerates the whole lockfile |
| Node, Go | tags and digests in the Dockerfile | Fresh digests for the current tags; newest Go release |

The script warns, and changes nothing, if a tag now points to a different commit than the one pinned.

**2. Review.** Check `git diff`, and read the upstream changes at the compare links the script prints. obsidian-remote-mcp has no releases, so read its commits, and its [server reference](https://github.com/nweii/obsidian-remote-mcp/blob/main/docs/server.md) for new settings.

**3. Test.** Open a pull request, unless Dependabot already did. CI builds the image, installs everything from the new pins and runs the end-to-end test. If a new version renames a tool the test expects, update [tests/smoke_test.py](tests/smoke_test.py).

**4. Merge.** That publishes `:latest` for amd64 and arm64 if the tests pass, and servers on a schedule install it by themselves. If the change needs a new setting or an edit to `docker-compose.yml`, update your server's files before you merge. See [Updating your server](#updating-your-server).

### Building It Yourself

```bash
docker build -t obsidian-headless-mcp:dev .
```

Pull requests build the image and run the end-to-end test. Pushing to `main` also publishes `:latest` and `:sha-<commit>` for amd64 and arm64.

### Upgrading From v0.1.x

v0.2.0 replaces obsidian-remote-mcp's own sign-in with mcp-auth-proxy and stops running as root. Your vault, Sync login and settings carry over.

1. **Update `.env`:**
   - Rename `MCP_BASE_URL` to `EXTERNAL_URL`.
   - Replace `APPROVAL_PASSWORD` with `PASSWORD_HASH` (see [Sign-in password](#sign-in-password)).
   - Remove `MCP_CLIENT_ID`, `VAULT_DISPLAY_NAME`, `MCP_STATIC_BEARER_TOKEN`, `OB_VERSION` and `MCP_REF`.
   - On Synology, add `PUID` and `PGID`, and switch the vault to [plain Linux permissions](#on-synology-give-the-vault-plain-linux-permissions). The same commands also fix notes that earlier edits left unreadable.

   v0.2.0 still reads `MCP_BASE_URL` and `APPROVAL_PASSWORD` if you leave them, and logs a warning.
2. **Update `docker-compose.yml`** from this repo, for the new image version and the hardening settings.
3. **Rebuild the project.** On first start the container hands `config/` and `vault/` over to the new user (logged as `giving /config to uid …`) and installs the pinned tools again.
4. **In Claude, remove the connector and add it again** with just the URL, no client ID. The old connection was signed in to a sign-in server that no longer answers.

The Cloudflare tunnel and its `obsidian:3456` target don't change. The old `config/mcp/tokens.json` is no longer used, and you can delete it.

**Edits are now controlled by one switch, `VAULT_READ_ONLY`.** The old approval page's **Edit notes** checkbox is gone.

## Good to Know

- **Use one sync method per device.** Don't also run the Obsidian desktop app's Sync on the same machine.
- **Obsidian Headless is in open beta.** If its login stops persisting after an upgrade, check its [docs](https://obsidian.md/help/headless) for changes.
- **No `vault_cli`.** obsidian-remote-mcp can drive a desktop Obsidian app through its CLI. There's no app here, so that permission is never granted.
- **`vault_move` stays listed in read-only mode.** It can still preview a move, but refuses to make one. CI checks this.
- **Server instructions aren't passed on.** obsidian-remote-mcp may send usage instructions when a client connects, and mcp-auth-proxy (v2.11.5) doesn't relay them. Its `vault_context` tool and your `VAULT_CONTEXT_PATH` note cover the same ground.

## Troubleshooting

| What you see | What to do |
|---|---|
| `can't write to /config` or `/vault` | The user the container runs as can't write there. On Synology, see [pick the user the container runs as](#on-synology-pick-the-user-the-container-runs-as). |
| Notes that can't be read (`EACCES: permission denied`), while others can | On Synology, these are notes edited while the vault was on ACLs. See [give the vault plain Linux permissions](#on-synology-give-the-vault-plain-linux-permissions); the same commands fix them. |
| `The "abc…" variable is not set` warnings from Compose | Something in `.env` contains a `$` and isn't in single quotes, usually `PASSWORD_HASH`. Quote it as shown in [Sign-in password](#sign-in-password). |
| Every password fails at sign-in | Usually the same unquoted-hash problem. Also check that `PASSWORD` and `PASSWORD_HASH` aren't both set to different things. |
| A Synology Container Manager project won't stop (a blank terminal that never finishes) | Refresh the page, or restart Container Manager in Package Center. Or, over SSH in the project folder, run `sudo docker compose down` and remove any leftover network shown by `sudo docker network ls`. |
| The connector stops working after a while | If it went unused for 30 days, its refresh token expired: reconnect it in Claude's connector settings. Otherwise check the container logs and that the tunnel is connected in Cloudflare. |
