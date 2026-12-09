FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV USER=user
ENV HOME=/home/user

# ── System deps ────────────────────────────────────────────────────────────────
RUN apt-get update && apt-get install -y \
    wget \
    curl \
    ca-certificates \
    gnupg \
    sudo \
    dbus-x11 \
    xdg-utils \
    xfce4 \
    xfce4-terminal \
    xfce4-goodies \
    fonts-liberation \
    software-properties-common \
    tigervnc-standalone-server \
    novnc \
    python3-websockify \
    x11-xserver-utils \
    arc-theme \
    papirus-icon-theme \
    picom \
    plank \
    ssh \
    git \
    nano \
    golang-go \
    && rm -rf /var/lib/apt/lists/*

# ── Firefox (Mozilla Team PPA – native .deb, supports amd64 + arm64) ──────────
# Pin PPA above Ubuntu's snap redirect so apt installs the real .deb package.
RUN add-apt-repository -y ppa:mozillateam/ppa \
    && printf 'Package: *\nPin: release o=LP-PPA-mozillateam\nPin-Priority: 1001\n' \
         > /etc/apt/preferences.d/mozilla-firefox \
    && apt-get update \
    && apt-get install -y firefox \
    && rm -rf /var/lib/apt/lists/*

# ── VS Code (amd64 + arm64) ────────────────────────────────────────────────────
RUN wget -qO- https://packages.microsoft.com/keys/microsoft.asc \
        | gpg --dearmor > /usr/share/keyrings/microsoft.gpg \
    && ARCH=$(dpkg --print-architecture) \
    && echo "deb [arch=${ARCH} signed-by=/usr/share/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/code stable main" \
         > /etc/apt/sources.list.d/vscode.list \
    && apt-get update \
    && apt-get install -y code \
    && rm -rf /var/lib/apt/lists/*

# ── code wrapper: Chromium's sandbox needs namespace privileges this
# container doesn't grant (same class of problem the Claude Desktop wrapper
# below works around), so the zygote fails with "Failed to move to new
# namespace" and the window never appears -- confirmed by launching under a
# real Xvnc session: it's silent (exits 0, no process survives) without
# --no-sandbox, and starts normally with it. /usr/local/bin is ahead of
# /usr/bin on PATH, so this wrapper is what `code` resolves to from a
# terminal; the .desktop sed below points the taskbar/Whisker-menu launcher
# at the same wrapper.
RUN printf '%s\n' \
        '#!/bin/bash' \
        'exec /usr/bin/code --no-sandbox --disable-gpu --disable-dev-shm-usage "$@"' \
        > /usr/local/bin/code \
    && chmod +x /usr/local/bin/code \
    && sed -i 's#/usr/share/code/code#/usr/local/bin/code#g' \
        /usr/share/applications/com.microsoft.VSCode.desktop

# ── Claude Desktop (amd64 + arm64) ────────────────────────────────────────────
# Official Anthropic Linux packages were removed; use aaddrick/claude-desktop-debian
# (community repackage, updated automatically on each Claude Desktop release).
# Fetched with ADD (not a RUN+wget) so Docker revalidates this URL against its
# HTTP headers on every build and busts the cache the moment a new release is
# published -- a RUN step's cache key is just its command text, so it would
# otherwise stay pinned to whatever was "latest" the first time it was built,
# even on a plain `docker compose build` with no --no-cache.
ADD https://api.github.com/repos/aaddrick/claude-desktop-debian/releases/latest /tmp/gh-release.json
RUN ARCH=$(dpkg --print-architecture) \
    && apt-get update \
    && DEB_URL=$(python3 -c "import json,sys;arch=sys.argv[1];data=json.load(open('/tmp/gh-release.json'));print(next(a['browser_download_url'] for a in data['assets'] if a['name'].endswith('_'+arch+'.deb')))" "$ARCH") \
    && wget -qO /tmp/claude-desktop.deb "$DEB_URL" \
    && apt-get install -y /tmp/claude-desktop.deb \
    && rm -f /tmp/claude-desktop.deb /tmp/gh-release.json \
    && rm -rf /var/lib/apt/lists/*

# ── claude-sync (encrypted WebDAV/S3 sync for Claude Code sessions) ──────────
# Not installed here: the published npm package lags the source repo, so
# entrypoint.sh builds it from github.com/dynacylabs/claude-sync at container
# start instead, which keeps it current on every recreate, not just image
# build. golang-go above is what entrypoint.sh builds it with.

# ── Tailscale ──────────────────────────────────────────────────────────────────
RUN curl -fsSL https://tailscale.com/install.sh | sh

# ── noVNC: default to remote resizing instead of native 1:1 ──────────────────
# The session is a fixed 1920x1080 canvas; without scaling, any browser
# viewport shorter than that clips the bottom of the screen -- exactly where
# the XFCE panel lives. 'scale' (client-side letterboxing) was tried first but
# leaves visible gaps whenever the browser's aspect ratio isn't ~16:9, since it
# never changes the actual session resolution. 'remote' asks TigerVNC to
# actually resize the session to match the browser viewport (it snaps to the
# nearest of its built-in preset resolutions -- confirmed via `xrandr` growing
# a request for an unlisted 1600x900 with "cannot find mode" -- so expect a
# close match, not always pixel-perfect) and empirically filled the window far
# better. XFCE's panel correctly follows a live resolution change (RandR-aware
# positioning, not just the static value baked in at container start) so this
# doesn't reintroduce Gotcha #117. noVNC's own default ('off') only bites new
# browser profiles with no stored preference; sed leaves an existing user's
# manually-chosen setting alone (it's an app-side default, not a forced
# override).
RUN sed -i "s/UI.initSetting('resize', 'off')/UI.initSetting('resize', 'remote')/" \
    /usr/share/novnc/app/ui.js

# ── Non-root user ──────────────────────────────────────────────────────────────
RUN useradd -m -s /bin/bash "$USER" \
    && usermod -aG sudo "$USER" \
    && echo "$USER ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/user \
    && chmod 440 /etc/sudoers.d/user

# ── Container script ───────────────────────────────────────────────────────────
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

USER $USER
WORKDIR $HOME
ENTRYPOINT ["/entrypoint.sh"]
