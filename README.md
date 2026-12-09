# jumpbox

A browser-accessible desktop in a Docker container. Runs Firefox, VS Code, Claude Desktop, and a terminal — accessible from any browser via noVNC.

Works on both **amd64** (Linux/Windows) and **arm64** (Apple Silicon).

## What's inside

| Component | Purpose |
|---|---|
| Ubuntu 24.04 | Base OS |
| XFCE4 | Desktop environment (panel, window manager, compositor) |
| xfce4-terminal | Terminal emulator |
| Plank | Application dock |
| Firefox | Web browser (native `.deb` via mozillateam PPA) |
| VS Code | Editor |
| Claude Desktop | AI assistant |
| TigerVNC | X11 VNC server |
| noVNC + websockify | Browser-based VNC client, no plugin needed |
| Tailscale | Reach the container over your tailnet without exposing a port publicly |
| OpenSSH server | SSH access to the container as `user` |
| claude-sync | Encrypted WebDAV/S3 sync for Claude Code sessions, built from source on every start |

## Requirements

- Docker & Docker Compose

## Setup

Create a `.env` file with your password:

```bash
cat > .env << 'EOF'
VNC_PASSWORD=yourpassword
VNC_GEOMETRY=1920x1080
NOVNC_PORT=6080
EOF
```

### Tailscale (optional)

To also reach the container over your tailnet instead of (or in addition
to) a published port:

1. Get a reusable, non-ephemeral auth key from the
   [Tailscale admin console](https://login.tailscale.com/admin/settings/keys)
   (reusable/non-ephemeral so the container keeps a stable identity across
   restarts).
2. Add it to `.env`:

   ```bash
   cat >> .env << 'EOF'
   TS_AUTHKEY=tskey-auth-xxxxxxxxxxxx
   TS_HOSTNAME=jumpbox
   EOF
   ```

3. Start the container as usual. It registers on your tailnet under
   `TS_HOSTNAME`, and its Tailscale identity persists across restarts in
   `./data/tailscale` on the host.

Leave `TS_AUTHKEY` blank and the container will instead print an
interactive login URL to its logs (`docker compose logs -f jumpbox`) on
first start.

Whenever `TS_AUTHKEY` is set, the entrypoint also runs `tailscale serve`
to publish noVNC over the tailnet at `https://<TS_HOSTNAME>.<your-tailnet>.ts.net`,
with Tailscale's own auto-provisioned HTTPS certificate — **not**
`tailscale funnel`, so it's never reachable from the public internet. This
is the real "instead of a published port" path: unlike the host-published
`NOVNC_PORT` above (which binds `0.0.0.0` and is reachable from your whole
LAN, not just the tailnet), `tailscale serve` only accepts connections
from other devices on your own tailnet. If you want Tailscale-only access,
drop the `ports:` entry for `NOVNC_PORT` from your compose file entirely
and rely on the `https://...ts.net` URL instead.

If `tailscale serve` fails on first start, check the container logs for a
warning with a one-time setup link — **Serve** and **HTTPS Certificates**
both need enabling once per tailnet in the
[admin console](https://login.tailscale.com/admin/dns) before `tailscale
serve` will work.

## Usage

```bash
docker compose up --build -d
```

Open in your browser:

```
http://localhost:6080/vnc.html
```

Enter the VNC password when prompted. Firefox, VS Code, and a terminal will launch automatically inside the session.

### SSH

SSH is enabled by default:

```bash
ssh user@localhost -p 2222
```

Password login works out of the box with `SSH_PASSWORD` (default `changeme`
— change this in `.env`). For key-based login instead, set
`SSH_AUTHORIZED_KEYS` in `.env` to one or more public keys.

To stop:

```bash
docker compose down
```

## Persistence

The container runs with an internal home directory. Data inside the container does not persist across image rebuilds or container recreation unless you add your own bind mounts.

The Tailscale state under `./data/tailscale` is bind-mounted by default, so the container's tailnet identity (and `TS_HOSTNAME`) survives a `docker compose down`/`up` or `--force-recreate` without needing a fresh auth key each time.

## Configuration

| Variable | Default | Description |
|---|---|---|
| `VNC_PASSWORD` | `changeme` | Password required to connect via noVNC (max 8 characters) |
| `VNC_GEOMETRY` | `1920x1080` | Desktop resolution |
| `NOVNC_PORT` | `6080` | Host port the web interface is exposed on |
| `TS_AUTHKEY` | _(empty)_ | Reusable Tailscale auth key; leave blank to log in interactively via the URL printed to the container logs |
| `TS_HOSTNAME` | `jumpbox` | Hostname the container shows up as on your tailnet (MagicDNS) |
| `SSH_PORT` | `2222` | Host port the SSH server is exposed on |
| `SSH_PASSWORD` | `changeme` | Password for SSH login as `user` |
| `SSH_AUTHORIZED_KEYS` | _(empty)_ | Public key(s) to install into `user`'s `~/.ssh/authorized_keys` for key-based login |
| `CLAUDE_SYNC_REF` | `feat/desktop-sync-and-restart` | Branch of [dynacylabs/claude-sync](https://github.com/dynacylabs/claude-sync) built and installed on every container start |

Note: VNC authentication uses only the first 8 characters of `VNC_PASSWORD`.

## Extra packages

Add extra apt packages directly in the main `apt-get install -y` list in `Dockerfile`.

After editing `Dockerfile`, rebuild and recreate:

```bash
docker compose build --no-cache
docker compose up -d --force-recreate
```

## Deploying with Portainer

Portainer cannot build images from source — build and tag the image on the Docker host first:

```bash
git clone https://github.com/dynacylabs/jumpbox.git
cd jumpbox
docker build -t jumpbox:latest .
```

In Portainer → **Stacks → Add stack**, paste the following and set the environment variables in the panel below the editor:

```yaml
services:
  jumpbox:
    image: jumpbox:latest
    container_name: jumpbox
    restart: unless-stopped
    shm_size: '2gb'
    cap_add:
      - NET_ADMIN
      - NET_RAW
    devices:
      - /dev/net/tun:/dev/net/tun
    ports:
      - "${NOVNC_PORT:-6080}:6080"
      - "${SSH_PORT:-2222}:22"
    environment:
      - VNC_PASSWORD=${VNC_PASSWORD:-changeme}
      - VNC_GEOMETRY=${VNC_GEOMETRY:-1920x1080}
      - TS_AUTHKEY=${TS_AUTHKEY:-}
      - TS_HOSTNAME=${TS_HOSTNAME:-jumpbox}
      - SSH_PASSWORD=${SSH_PASSWORD:-changeme}
      - SSH_AUTHORIZED_KEYS=${SSH_AUTHORIZED_KEYS:-}
      - CLAUDE_SYNC_REF=${CLAUDE_SYNC_REF:-feat/desktop-sync-and-restart}
    volumes:
      - ./data/tailscale:/var/lib/tailscale
```

## Adding apps to the dock

To pin a custom program (e.g. one you launch with `./program`) to the Plank dock:

**1. Create a `.desktop` file** — use the full absolute path to the binary:

```bash
mkdir -p ~/.local/share/applications
cat > ~/.local/share/applications/myapp.desktop << 'EOF'
[Desktop Entry]
Name=My App
Comment=Short description
Exec=/full/path/to/program
Icon=application-x-executable
Type=Application
Categories=Utility;
EOF
```

**2. Create a dockitem** pointing to that file:

```bash
cat > ~/.config/plank/dock1/launchers/myapp.dockitem << 'EOF'
[PlankDockItemPreferences]
Launcher=file:///home/user/.local/share/applications/myapp.desktop
EOF
```

**3. Reload Plank:**

```bash
pkill plank && plank &
```

> **Tip:** If the app is already running, right-click its dock icon and choose **Keep in Dock** — no files needed.
