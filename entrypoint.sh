#!/bin/bash
set -e

# ── Fix home directory ownership on first volume mount ─────────────────────────
if [ ! -w "$HOME" ]; then
    sudo chown -R "$USER:$USER" "$HOME"
fi

# ── claude-sync (build from source on every start) ───────────────────────────
# The published npm package lags the source repo, so build the tracked
# branch straight from GitHub here instead -- this is what keeps a container
# *recreate* (not just an image rebuild, since $HOME isn't persisted by
# default) on the current version rather than a stale baseline. Non-fatal:
# a failed build shouldn't block the desktop session from coming up.
(
    set -e
    CLAUDE_SYNC_REPO="$HOME/workspace/claude-sync"
    CLAUDE_SYNC_REF="${CLAUDE_SYNC_REF:-feat/desktop-sync-and-restart}"

    mkdir -p "$HOME/workspace"
    if [ -d "$CLAUDE_SYNC_REPO/.git" ]; then
        git -C "$CLAUDE_SYNC_REPO" fetch origin
    else
        git clone https://github.com/dynacylabs/claude-sync.git "$CLAUDE_SYNC_REPO"
    fi

    if git -C "$CLAUDE_SYNC_REPO" rev-parse --verify "origin/${CLAUDE_SYNC_REF}" >/dev/null 2>&1; then
        git -C "$CLAUDE_SYNC_REPO" checkout "$CLAUDE_SYNC_REF"
        git -C "$CLAUDE_SYNC_REPO" pull --ff-only origin "$CLAUDE_SYNC_REF"
    else
        echo "claude-sync: branch '${CLAUDE_SYNC_REF}' no longer exists upstream -- building 'main' instead." >&2
        git -C "$CLAUDE_SYNC_REPO" checkout main
        git -C "$CLAUDE_SYNC_REPO" pull --ff-only origin main
    fi

    go build -C "$CLAUDE_SYNC_REPO" \
        -ldflags "-X main.version=$(git -C "$CLAUDE_SYNC_REPO" describe --tags --always --dirty)" \
        -o /tmp/claude-sync ./cmd/claude-sync
    sudo mv /tmp/claude-sync /usr/local/bin/claude-sync
    sudo chmod +x /usr/local/bin/claude-sync
    echo "claude-sync: installed $(claude-sync --version)"
) || echo "claude-sync: build failed, continuing without updating it" >&2

# ── Tailscale ──────────────────────────────────────────────────────────────────
# tailscaled needs root (to manage /dev/net/tun and routes), but this
# container's entrypoint runs as the non-root "user" (see Dockerfile's
# `USER $USER`) — so every tailscale command below goes through the
# passwordless sudo already set up for that user, rather than re-running
# the whole container as root.
sudo mkdir -p /var/lib/tailscale /var/run/tailscale

sudo tailscaled --state=/var/lib/tailscale/tailscaled.state \
                 --socket=/var/run/tailscale/tailscaled.sock &

for i in $(seq 1 20); do
  sudo tailscale --socket=/var/run/tailscale/tailscaled.sock status >/dev/null 2>&1 && break
  sleep 0.5
done

if [ -n "${TS_AUTHKEY}" ]; then
  sudo tailscale --socket=/var/run/tailscale/tailscaled.sock up \
    --authkey="${TS_AUTHKEY}" \
    --hostname="${TS_HOSTNAME:-jumpbox}" \
    --ssh=false
else
  sudo tailscale --socket=/var/run/tailscale/tailscaled.sock up \
    --hostname="${TS_HOSTNAME:-jumpbox}" \
    --ssh=false
fi

# ── SSH ──────────────────────────────────────────────────────────────────────
sudo mkdir -p /var/run/sshd
sudo ssh-keygen -A >/dev/null

sudo sed -i \
    -e 's/^#\?PermitRootLogin.*/PermitRootLogin no/' \
    -e 's/^#\?PubkeyAuthentication.*/PubkeyAuthentication yes/' \
    /etc/ssh/sshd_config

mkdir -p ~/.ssh
chmod 700 ~/.ssh
if [ -n "${SSH_AUTHORIZED_KEYS}" ]; then
    printf '%s\n' "${SSH_AUTHORIZED_KEYS}" > ~/.ssh/authorized_keys
    chmod 600 ~/.ssh/authorized_keys
fi

echo "${USER}:${SSH_PASSWORD:-changeme}" | sudo chpasswd
sudo sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config

sudo /usr/sbin/sshd

# ── VNC password ───────────────────────────────────────────────────────────────
mkdir -p ~/.vnc
printf '%s' "${VNC_PASSWORD:-changeme}" | vncpasswd -f > ~/.vnc/passwd
chmod 600 ~/.vnc/passwd

# ── VNC xstartup ──────────────────────────────────────────────────────────────
cat > ~/.vnc/xstartup << 'EOF'
#!/bin/bash
exec startxfce4
EOF
chmod +x ~/.vnc/xstartup

# ── Compute screen dimensions from VNC_GEOMETRY ────────────────────────────────
VNC_GEO="${VNC_GEOMETRY:-1920x1080}"
SCREEN_W="${VNC_GEO%%x*}"
SCREEN_H="${VNC_GEO##*x}"
PANEL_H=40
# Panel position: bottom-snapped, centered horizontally
PANEL_X="$((SCREEN_W / 2))"
PANEL_Y="$((SCREEN_H - PANEL_H))"

# ── XFCE4 config ───────────────────────────────────────────────────────────────
# CONFIG_VERSION: bump this to force a re-init on all existing containers.
CONFIG_VERSION=7
XFCE4_CONF="$HOME/.config/xfce4"
XFCONF="$XFCE4_CONF/xfconf/xfce-perchannel-xml"
STORED_VER=$(cat "$XFCE4_CONF/.jumpbox-version" 2>/dev/null || echo 0)

mkdir -p "$XFCONF"

# ── Always write: core WM + theme config ───────────────────────────────────────
# xfwm4 theme detection
XFWM4_THEME="Arc-Dark"
if [ ! -d "/usr/share/themes/Arc-Dark/xfwm4" ] && \
   [ ! -d "$HOME/.themes/Arc-Dark/xfwm4" ]; then
    XFWM4_THEME="Default"
fi

cat > "$XFCONF/xfwm4.xml" << XMLEOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="theme"             type="string" value="${XFWM4_THEME}"/>
    <property name="title_font"        type="string" value="Sans Bold 10"/>
    <property name="button_layout"     type="string" value="O|HMC"/>
    <property name="use_compositing"   type="bool"   value="false"/>
    <property name="show_app_icon"     type="bool"   value="true"/>
    <property name="workspace_count"   type="int"    value="1"/>
  </property>
</channel>
XMLEOF

cat > "$XFCONF/xsettings.xml" << 'XMLEOF'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xsettings" version="1.0">
  <property name="Net" type="empty">
    <property name="ThemeName"      type="string" value="Arc-Dark"/>
    <property name="IconThemeName"  type="string" value="Papirus-Dark"/>
  </property>
  <property name="Gtk" type="empty">
    <property name="FontName"            type="string" value="Sans 10"/>
    <property name="MonospaceFontName"   type="string" value="Monospace 11"/>
    <property name="CursorThemeName"     type="string" value="default"/>
    <property name="DecorationLayout"    type="string" value="menu:minimize,maximize,close"/>
  </property>
  <property name="Xft" type="empty">
    <property name="Antialias" type="int"    value="1"/>
    <property name="Hinting"   type="int"    value="1"/>
    <property name="HintStyle" type="string" value="hintfull"/>
    <property name="RGBA"      type="string" value="rgb"/>
  </property>
</channel>
XMLEOF

cat > "$XFCONF/xfce4-desktop.xml" << 'XMLEOF'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-desktop" version="1.0">
  <property name="backdrop" type="empty">
    <property name="screen0" type="empty">
      <property name="monitorVNC-0" type="empty">
        <property name="workspace0" type="empty">
          <property name="color-style" type="int"   value="0"/>
          <property name="image-style" type="int"   value="0"/>
          <property name="rgba1" type="array">
            <value type="double" value="0.082353"/>
            <value type="double" value="0.082353"/>
            <value type="double" value="0.082353"/>
            <value type="double" value="1.000000"/>
          </property>
        </property>
      </property>
    </property>
  </property>
</channel>
XMLEOF

# ── Always write: xfce4-panel.xml ─────────────────────────────────────────────
# Position is computed from VNC_GEOMETRY so the panel is always at the bottom.
# Plugin layout: [Apps] [Firefox] [Claude] [Terminal] [VSCode] [Tasklist] [Tray] [Clock]
# IMPORTANT: panel-1 sub-properties must be NESTED INSIDE the panels array element,
# not in a separate <panels type="empty"> sibling — xfconf cannot merge the two.
cat > "$XFCONF/xfce4-panel.xml" << XMLEOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-panel" version="1.0">
  <property name="configver" type="int" value="2"/>
  <property name="panels" type="array">
    <value type="int" value="1"/>
    <property name="panel-1" type="empty">
      <property name="position"          type="string" value="p=8;x=${PANEL_X};y=${PANEL_Y}"/>
      <property name="length"            type="uint"   value="100"/>
      <property name="position-locked"   type="bool"   value="true"/>
      <property name="autohide-behavior" type="uint"   value="0"/>
      <property name="size"              type="uint"   value="${PANEL_H}"/>
      <property name="nrows"             type="uint"   value="1"/>
      <property name="background-style"  type="uint"   value="1"/>
      <property name="background-rgba"   type="array">
        <value type="double" value="0.118"/>
        <value type="double" value="0.118"/>
        <value type="double" value="0.118"/>
        <value type="double" value="1.0"/>
      </property>
      <property name="plugin-ids" type="array">
        <value type="int" value="1"/>
        <value type="int" value="5"/>
        <value type="int" value="6"/>
        <value type="int" value="7"/>
        <value type="int" value="8"/>
        <value type="int" value="2"/>
        <value type="int" value="3"/>
      </property>
    </property>
  </property>
  <property name="plugins" type="empty">
    <property name="plugin-1" type="string" value="whiskermenu">
      <property name="show-button-title" type="bool"   value="true"/>
      <property name="button-title"      type="string" value="Apps"/>
      <property name="show-button-icon"  type="bool"   value="true"/>
    </property>
    <property name="plugin-5" type="string" value="launcher">
      <property name="show-label" type="bool" value="false"/>
      <property name="items" type="array">
        <value type="string" value="firefox.desktop"/>
      </property>
    </property>
    <property name="plugin-6" type="string" value="launcher">
      <property name="show-label" type="bool" value="false"/>
      <property name="items" type="array">
        <value type="string" value="claude-desktop-safe.desktop"/>
      </property>
    </property>
    <property name="plugin-7" type="string" value="launcher">
      <property name="show-label" type="bool" value="false"/>
      <property name="items" type="array">
        <value type="string" value="xfce4-terminal.desktop"/>
      </property>
    </property>
    <property name="plugin-8" type="string" value="launcher">
      <property name="show-label" type="bool" value="false"/>
      <property name="items" type="array">
        <value type="string" value="code.desktop"/>
      </property>
    </property>
    <property name="plugin-2" type="string" value="tasklist">
      <property name="show-labels"            type="bool"   value="true"/>
      <property name="grouping"               type="bool"   value="false"/>
      <property name="expand"                 type="bool"   value="true"/>
      <property name="include-all-workspaces" type="bool"   value="true"/>
      <property name="flat-buttons"           type="bool"   value="true"/>
      <property name="show-handle"            type="bool"   value="false"/>
      <property name="show-tooltips"          type="bool"   value="true"/>
      <property name="show-wireframes"        type="bool"   value="false"/>
      <property name="middle-click"           type="uint"   value="0"/>
      <property name="window-scrolling"       type="bool"   value="true"/>
    </property>
    <property name="plugin-3" type="string" value="systray">
      <property name="size-max"   type="uint"  value="22"/>
      <property name="show-frame" type="bool"  value="false"/>
    </property>
  </property>
</channel>
XMLEOF

# ── Always write: GTK settings ────────────────────────────────────────────────
mkdir -p ~/.config/gtk-3.0
cat > ~/.config/gtk-3.0/settings.ini << 'EOF'
[Settings]
gtk-theme-name=Arc-Dark
gtk-application-prefer-dark-theme=1
gtk-icon-theme-name=Papirus-Dark
gtk-font-name=Sans 10
EOF

cat > ~/.gtkrc-2.0 << 'EOF'
gtk-theme-name="Arc-Dark"
gtk-icon-theme-name="Papirus-Dark"
gtk-font-name="Sans 10"
EOF

# ── Always write: autostart entries ───────────────────────────────────────────
# Written every start so config changes take effect on existing containers.
mkdir -p "$HOME/.config/autostart"

# Claude Desktop wrapper: safer Electron flags for containerized X11/VNC sessions.
mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
cat > "$HOME/.local/bin/claude-desktop" << 'EOF'
#!/bin/bash
set -e

if [ -x /usr/bin/claude-desktop-unofficial ]; then
  BIN=/usr/bin/claude-desktop-unofficial
elif [ -x /usr/local/bin/claude-desktop-unofficial ]; then
  BIN=/usr/local/bin/claude-desktop-unofficial
elif [ -x /usr/bin/claude-desktop ]; then
  BIN=/usr/bin/claude-desktop
elif [ -x /usr/local/bin/claude-desktop ]; then
  BIN=/usr/local/bin/claude-desktop
else
  echo "claude-desktop binary not found (checked claude-desktop-unofficial and claude-desktop under /usr/bin, /usr/local/bin)" >&2
  exit 127
fi

exec "$BIN" \
  --no-sandbox \
  --disable-gpu \
  --disable-dev-shm-usage \
  --password-store=basic \
  "$@"
EOF
chmod +x "$HOME/.local/bin/claude-desktop"
ln -sf "$HOME/.local/bin/claude-desktop" "$HOME/.local/bin/clause-desktop"

CLAUDE_ICON="claude-desktop"
for CFILE in "$HOME/.local/share/applications"/*.desktop /usr/share/applications/*.desktop /usr/local/share/applications/*.desktop; do
  [ -f "$CFILE" ] || continue
  case "$(basename "$CFILE" | tr '[:upper:]' '[:lower:]')" in
    *claude*.desktop)
      CANDIDATE_ICON=$(grep -m1 '^Icon=' "$CFILE" | cut -d= -f2-)
      if [ -n "$CANDIDATE_ICON" ]; then
        CLAUDE_ICON="$CANDIDATE_ICON"
        break
      fi
      ;;
  esac
done

cat > "$HOME/.local/share/applications/claude-desktop-safe.desktop" << EOF
[Desktop Entry]
Name=Claude Desktop
Comment=Claude Desktop (container-safe launcher)
Exec=$HOME/.local/bin/claude-desktop %U
Icon=$CLAUDE_ICON
Terminal=false
Type=Application
Categories=Utility;
StartupNotify=true
EOF

# ── Panel launcher directories ────────────────────────────────────────────────
# XFCE4 launcher plugin resolves bare filenames against ~/.config/xfce4/panel/launcher-N/
# Populate each launcher directory so the panel icons appear on startup.
PANEL_CONF="$HOME/.config/xfce4/panel"
mkdir -p "$PANEL_CONF/launcher-5" "$PANEL_CONF/launcher-6" "$PANEL_CONF/launcher-7" "$PANEL_CONF/launcher-8"
[ -f /usr/share/applications/firefox.desktop ] && \
    cp -f /usr/share/applications/firefox.desktop "$PANEL_CONF/launcher-5/firefox.desktop"
cp -f "$HOME/.local/share/applications/claude-desktop-safe.desktop" \
    "$PANEL_CONF/launcher-6/claude-desktop-safe.desktop" 2>/dev/null || true
[ -f /usr/share/applications/xfce4-terminal.desktop ] && \
    cp -f /usr/share/applications/xfce4-terminal.desktop "$PANEL_CONF/launcher-7/xfce4-terminal.desktop"
# The Microsoft .deb ships its launcher as com.microsoft.VSCode.desktop, not
# code.desktop -- copy it in under the "code.desktop" name the panel config
# above references, so the launcher plugin's bare-filename lookup resolves.
[ -f /usr/share/applications/com.microsoft.VSCode.desktop ] && \
    cp -f /usr/share/applications/com.microsoft.VSCode.desktop "$PANEL_CONF/launcher-8/code.desktop"

# ── Dock behavior: disable Plank, use fixed XFCE panel only ──────────────────
# Plank has continued to reposition in fullscreen; disable it for deterministic
# layout. The XFCE bottom panel above remains position-locked.
mkdir -p "$HOME/.config/autostart"
rm -f "$HOME/.config/autostart/plank.desktop"
pkill -x plank 2>/dev/null || true

cat > "$HOME/.config/autostart/picom.desktop" << 'EOF'
[Desktop Entry]
Name=picom
Comment=Compositor — rounded corners, no shadows
Exec=picom --backend xrender --corner-radius 8 --no-fading-openclose --no-shadow
Type=Application
X-GNOME-Autostart-enabled=true
EOF

# ── First-run / version-upgrade: write config that persists across restarts ───
if [ "$STORED_VER" -lt "$CONFIG_VERSION" ]; then
    echo "Jumpbox: initialising config (v${CONFIG_VERSION})..."

    # xfce4-terminal dark palette
    mkdir -p "$HOME/.config/xfce4/terminal"
    cat > "$HOME/.config/xfce4/terminal/terminalrc" << 'EOF'
[Configuration]
FontName=Monospace 11
ColorBackground=#1e1e1e
ColorForeground=#d4d4d4
ColorCursor=#5294e2
ColorPalette=#1e1e1e;#f44747;#608b4e;#dcdcaa;#569cd6;#c678dd;#56b6c2;#d4d4d4;#808080;#f44747;#608b4e;#dcdcaa;#569cd6;#c678dd;#56b6c2;#ffffff
MiscShowUnsafePasteDialog=FALSE
ScrollingUnlimited=TRUE
EOF

    echo "$CONFIG_VERSION" > "$XFCE4_CONF/.jumpbox-version"
    echo "Done."
fi

# ── Kill any stale VNC lock ────────────────────────────────────────────────────
tigervncserver -kill :1 2>/dev/null || true
rm -f /tmp/.X1-lock /tmp/.X11-unix/X1

# ── Start TigerVNC ────────────────────────────────────────────────────────────
tigervncserver :1 \
    -geometry "${VNC_GEOMETRY:-1920x1080}" \
    -depth 24 \
    -localhost no

echo ""
echo "┌────────────────────────────────────────────────────────────┐"
echo "│  Jumpbox is running!                                       │"
echo "│  Open in your browser:                                     │"
echo "│  http://localhost:6080/vnc.html                            │"
echo "└────────────────────────────────────────────────────────────┘"
echo ""

# ── Tailscale Serve ────────────────────────────────────────────────────────────
# Same pattern as dynacylabs/claude-remote: publish noVNC over the tailnet via
# `tailscale serve` (Tailscale-provisioned HTTPS, tailnet-only — never
# `tailscale funnel`) instead of a host-published Docker port, which binds
# 0.0.0.0 and is reachable from the whole LAN, not just the tailnet, and
# bypasses Authelia entirely. Only runs when Tailscale is actually configured.
if [ -n "${TS_AUTHKEY}" ]; then
  sudo tailscale --socket=/var/run/tailscale/tailscaled.sock serve reset >/dev/null 2>&1 || true
  sudo tailscale --socket=/var/run/tailscale/tailscaled.sock serve --bg http://127.0.0.1:6080 \
    || echo "[entrypoint] warning: 'tailscale serve' failed to publish noVNC — run 'sudo tailscale --socket=/var/run/tailscale/tailscaled.sock serve --bg http://127.0.0.1:6080' by hand inside the container to see why (likely: Serve isn't enabled for this tailnet yet, or HTTPS Certificates isn't turned on — both are one-time steps in the admin console, and the command itself will print a setup link the first time)" >&2
fi

exec websockify --web /usr/share/novnc/ 6080 localhost:5901
