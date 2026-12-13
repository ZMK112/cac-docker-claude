ARG NODE_TAG=22.24.0-bookworm@sha256:a9d1a8d55c021ed343f07bf360b214da01a663c00e1ea1ab925e64b296611a31
FROM node:${NODE_TAG}

ENV DEBIAN_FRONTEND=noninteractive

ARG TARGETARCH
ARG BUILD_PROXY
ARG CAC_FAKE_USER=cherny
ARG CAC_FAKE_UID=1001
ARG CAC_FAKE_GID=1001

LABEL com.cac-docker-claude.project="true" \
      org.opencontainers.image.title="cac-docker-claude" \
      org.opencontainers.image.source="https://github.com/ZMK112/cac-docker-claude"

# Clean Linux workstation packages + uv (no sing-box, no nftables, no proxy binaries)
ARG UV_VERSION=0.13.13
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    do_curl() { \
      if [ -n "${BUILD_PROXY:-}" ]; then \
        curl --retry 3 --retry-delay 2 -x "$BUILD_PROXY" "$@"; \
      else \
        curl --retry 3 --retry-delay 2 "$@"; \
      fi; \
    }; \
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential bubblewrap ca-certificates curl git iproute2 \
      jq fd-find locales procps python3 python3-venv \
      openssh-server openssl ripgrep sqlite3 sudo tree unzip util-linux uuid-runtime zip tzdata \
      vim tmux less bat zsh fonts-powerline \
    && rm -rf /var/lib/apt/lists/* \
    && sed -i 's/^# *\(en_US\|en_GB\|en_AU\|ja_JP\|ko_KR\|zh_CN\|zh_TW\|de_DE\|fr_FR\)\.UTF-8/\1.UTF-8/' /etc/locale.gen \
    && locale-gen \
    && corepack enable \
    && do_curl -LsSf "https://astral.sh/uv/${UV_VERSION}/install.sh" | UV_INSTALL_DIR=/usr/local sh \
    && ln -sf /usr/local/uv /usr/local/bin/uv \
    && ln -sf /usr/local/uvx /usr/local/bin/uvx \
    && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
    && ln -sf /usr/bin/batcat /usr/local/bin/bat

# GitHub CLI (gh) — official multi-arch binary with SHA-256 verification
ARG GH_CLI_VERSION=2.107.0
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    do_curl() { \
      if [ -n "${BUILD_PROXY:-}" ]; then \
        curl --retry 3 --retry-delay 2 -x "$BUILD_PROXY" "$@"; \
      else \
        curl --retry 3 --retry-delay 2 "$@"; \
      fi; \
    }; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "$arch" in \
      amd64) gh_sha256="3ff57ee1d323cf8ccb836f8fa4e59b9490aec0ebf596478e90f2ddd796bbb270" ;; \
      arm64) gh_sha256="2aa49071b5cc4665ae6f3af7d513f874fa9a648daf0aa4107f0630444ffbca1f" ;; \
      *) echo "Unsupported architecture for gh CLI: ${arch}" >&2; exit 1 ;; \
    esac; \
    tmp_dir="$(mktemp -d /tmp/gh-install.XXXXXX)"; \
    tarball="gh_${GH_CLI_VERSION}_linux_${arch}.tar.gz"; \
    do_curl -fsSL -o "${tmp_dir}/${tarball}" \
      "https://github.com/cli/cli/releases/download/v${GH_CLI_VERSION}/${tarball}"; \
    printf '%s  %s\n' "$gh_sha256" "${tmp_dir}/${tarball}" | sha256sum -c -; \
    tar -xzf "${tmp_dir}/${tarball}" -C "$tmp_dir"; \
    install -m 0755 "${tmp_dir}/gh_${GH_CLI_VERSION}_linux_${arch}/bin/gh" /usr/local/bin/gh; \
    rm -rf "$tmp_dir"; \
    gh --version

# Virtual desktop (Xvfb + Openbox + D-Bus + X11 clipboard) & headed browser runtime deps + Japanese CJK fonts
RUN set -eux; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    apt-get update && apt-get install -y --no-install-recommends \
      xvfb openbox x11-xserver-utils x11-utils xauth xclip xsel xdotool \
      dbus-x11 xdg-utils at-spi2-core \
      libasound2 libatk-bridge2.0-0 libatk1.0-0 libatspi2.0-0 \
      libcairo2 libcups2 libdbus-1-3 libdrm2 libegl1 libgbm1 libgl1 libgl1-mesa-dri \
      libglib2.0-0 libgtk-3-0 libnspr4 libnss3 libpango-1.0-0 libvulkan1 \
      libx11-6 libx11-xcb1 libxcb1 libxcomposite1 libxdamage1 libxext6 \
      libxfixes3 libxkbcommon0 libxrandr2 libxshmfence1 libxss1 libxtst6 \
      fontconfig fonts-liberation fonts-dejavu-core fonts-noto-cjk fonts-noto-color-emoji \
    && rm -rf /var/lib/apt/lists/* \
    && fc-cache -f

ARG OHMYZSH_COMMIT=8e3f188f0163b652e8c899bc47aae5ba66cfce45
ARG ZSH_AUTOSUGGESTIONS_VERSION=v0.7.1
ARG ZSH_SYNTAX_HIGHLIGHTING_VERSION=0.8.0
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    do_curl() { \
      if [ -n "${BUILD_PROXY:-}" ]; then \
        curl --retry 3 --retry-delay 2 -x "$BUILD_PROXY" "$@"; \
      else \
        curl --retry 3 --retry-delay 2 "$@"; \
      fi; \
    }; \
    mkdir -p /usr/local/share/oh-my-zsh /usr/local/share/zsh-plugins/plugins; \
    do_curl -fsSL "https://github.com/ohmyzsh/ohmyzsh/archive/${OHMYZSH_COMMIT}.tar.gz" \
      | tar xz --strip-components=1 -C /usr/local/share/oh-my-zsh; \
    mkdir -p /usr/local/share/zsh-plugins/plugins/zsh-autosuggestions; \
    do_curl -fsSL "https://github.com/zsh-users/zsh-autosuggestions/archive/refs/tags/${ZSH_AUTOSUGGESTIONS_VERSION}.tar.gz" \
      | tar xz --strip-components=1 -C /usr/local/share/zsh-plugins/plugins/zsh-autosuggestions; \
    mkdir -p /usr/local/share/zsh-plugins/plugins/zsh-syntax-highlighting; \
    do_curl -fsSL "https://github.com/zsh-users/zsh-syntax-highlighting/archive/refs/tags/${ZSH_SYNTAX_HIGHLIGHTING_VERSION}.tar.gz" \
      | tar xz --strip-components=1 -C /usr/local/share/zsh-plugins/plugins/zsh-syntax-highlighting

RUN set -eux; \
    getent group "${CAC_FAKE_GID}" >/dev/null || groupadd -g "${CAC_FAKE_GID}" "${CAC_FAKE_USER}"; \
    id -u "${CAC_FAKE_USER}" >/dev/null 2>&1 || useradd -m -u "${CAC_FAKE_UID}" -g "${CAC_FAKE_GID}" -s /bin/bash "${CAC_FAKE_USER}"; \
    usermod -aG sudo "${CAC_FAKE_USER}"; \
    mkdir -p /home/"${CAC_FAKE_USER}"/.local/bin /run/sshd /etc/ssh/sshd_config.d; \
    printf 'Defaults !fqdn\nDefaults rootpw\nDefaults timestamp_timeout=0\n%s ALL=(ALL:ALL) ALL\n' "${CAC_FAKE_USER}" > /etc/sudoers.d/90-cac-runtime-user; \
    chmod 0440 /etc/sudoers.d/90-cac-runtime-user; \
    visudo -cf /etc/sudoers.d/90-cac-runtime-user; \
    passwd -l root >/dev/null 2>&1 || true

# Claude Code CLI — stage seed outside PATH so runtime keeps a single canonical ~/.local/bin/claude (always latest agent)
RUN set -eu; \
    export ALL_PROXY="${BUILD_PROXY:-}" all_proxy="${BUILD_PROXY:-}"; \
    TMP_CLAUDE_HOME="$(mktemp -d /tmp/claude-install.XXXXXX)"; \
    HOME="$TMP_CLAUDE_HOME" curl --retry 3 --retry-delay 2 ${BUILD_PROXY:+-x "$BUILD_PROXY"} -fsSL https://claude.ai/install.sh | HOME="$TMP_CLAUDE_HOME" bash; \
    CLAUDE_LINK="$TMP_CLAUDE_HOME/.local/bin/claude"; \
    test -x "$CLAUDE_LINK"; \
    CLAUDE_REAL="$(readlink -f "$CLAUDE_LINK")"; \
    test -x "$CLAUDE_REAL"; \
    CLAUDE_VER="$(basename "$CLAUDE_REAL")"; \
    if [ "$CLAUDE_VER" = "claude" ]; then \
      CLAUDE_VER="$("$CLAUDE_REAL" --version 2>/dev/null | awk '{print $1}' | tr -cd '0-9A-Za-z._-')"; \
    fi; \
    CLAUDE_VER="${CLAUDE_VER:-bundled}"; \
    mkdir -p /usr/local/share/cac-claude-seed/versions; \
    cp "$CLAUDE_REAL" "/usr/local/share/cac-claude-seed/versions/${CLAUDE_VER}"; \
    chmod 0755 "/usr/local/share/cac-claude-seed/versions/${CLAUDE_VER}"; \
    printf '%s\n' "$CLAUDE_VER" > /usr/local/share/cac-claude-seed/version; \
    chmod -R a+rX /usr/local/share/cac-claude-seed; \
    rm -rf "$TMP_CLAUDE_HOME" /root/.local/bin/claude /root/.local/share/claude /usr/local/bin/claude

# Playwright CLI + Chromium browser in shared path outside /home so host volume mounts never shadow it
ARG PLAYWRIGHT_VERSION=1.65.2
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    NODE_PATH=/usr/local/lib/node_modules \
    CHROME_DEVEL_SANDBOX=/usr/local/libexec/chrome-sandbox
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    mkdir -p /ms-playwright /usr/local/libexec; \
    npm install -g playwright@"${PLAYWRIGHT_VERSION}"; \
    playwright install chromium; \
    playwright install-deps chromium; \
    rm -rf /var/lib/apt/lists/* /root/.npm; \
    chown -R "${CAC_FAKE_UID}:${CAC_FAKE_GID}" /ms-playwright; \
    chmod -R a+rX /ms-playwright; \
    chmod 4755 /usr/bin/bwrap; \
    SB_BIN="$(find /ms-playwright -maxdepth 4 -type f -name chrome_sandbox | head -n1)"; \
    if [ -n "$SB_BIN" ]; then \
      cp "$SB_BIN" /usr/local/libexec/chrome-sandbox; \
      chown root:root /usr/local/libexec/chrome-sandbox; \
      chmod 4755 /usr/local/libexec/chrome-sandbox; \
    fi

# OpenAI Codex CLI (always latest agent)
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    npm install -g @openai/codex; \
    rm -rf /root/.npm; \
    codex --version

# Antigravity CLI (agy) — stage seed outside PATH so runtime keeps a single writable ~/.local/bin/agy (always latest agent)
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    TMP_AGY_HOME="$(mktemp -d /tmp/agy-install.XXXXXX)"; \
    ok=0; \
    for attempt in 1 2 3; do \
      rm -rf "$TMP_AGY_HOME/.local/bin/agy" "$TMP_AGY_HOME/.cache/antigravity"; \
      if HOME="$TMP_AGY_HOME" curl --retry 3 --retry-delay 2 ${BUILD_PROXY:+-x "$BUILD_PROXY"} -fsSL https://antigravity.google/cli/install.sh \
        | HOME="$TMP_AGY_HOME" bash -s -- --dir "$TMP_AGY_HOME/.local/bin"; then \
        ok=1; break; \
      fi; \
      sleep 2; \
    done; \
    test "$ok" = "1"; \
    AGY_BIN="$TMP_AGY_HOME/.local/bin/agy"; \
    test -x "$AGY_BIN"; \
    AGY_VER="$("$AGY_BIN" --version 2>/dev/null | head -n1 | tr -cd '0-9A-Za-z._-')"; \
    AGY_VER="${AGY_VER:-bundled}"; \
    mkdir -p /usr/local/share/cac-agy-seed; \
    cp "$AGY_BIN" /usr/local/share/cac-agy-seed/agy; \
    chmod 0755 /usr/local/share/cac-agy-seed/agy; \
    printf '%s\n' "$AGY_VER" > /usr/local/share/cac-agy-seed/version; \
    chmod -R a+rX /usr/local/share/cac-agy-seed; \
    rm -rf "$TMP_AGY_HOME" /usr/local/bin/agy

ENV CAC_FAKE_USER="${CAC_FAKE_USER}" \
    CAC_FAKE_UID="${CAC_FAKE_UID}" \
    CAC_FAKE_GID="${CAC_FAKE_GID}" \
    CAC_FAKE_HOME="/home/${CAC_FAKE_USER}" \
    CAC_FAKE_SHELL="/bin/bash" \
    CAC_FAKE_OS_TYPE="Linux" \
    CAC_FAKE_OS_RELEASE="6.6.31-boris" \
    CAC_FAKE_OS_VERSION="Debian GNU/Linux 12" \
    CAC_FAKE_OS_PRETTY_NAME="Debian GNU/Linux 12 (bookworm)" \
    CAC_FAKE_DISTRO_ID="debian" \
    CAC_FAKE_DISTRO_VERSION="12" \
    CAC_FAKE_PROC_VERSION="Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC" \
    CAC_ENABLE_DESKTOP="1" \
    CAC_DISPLAY=":99" \
    CAC_SCREEN_RESOLUTION="1920x1080x24" \
    DISPLAY=":99" \
    TZ=Asia/Tokyo \
    LANG=ja_JP.UTF-8 \
    LC_ALL=ja_JP.UTF-8 \
    LANGUAGE=ja_JP:ja \
    TERM="xterm-256color"

RUN printf 'export PATH="%s/.local/bin:$PATH"\n' "/home/${CAC_FAKE_USER}" >> /home/"${CAC_FAKE_USER}"/.bashrc \
    && chown "${CAC_FAKE_UID}:${CAC_FAKE_GID}" /home/"${CAC_FAKE_USER}"/.bashrc

COPY src/fingerprint-hook.js /usr/local/bin/fingerprint-hook.js
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/cac-check /usr/local/bin/cac-check
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/cac-check \
    && chmod -R go-w /usr/local/share/oh-my-zsh /usr/local/share/zsh-plugins \
    && find / -xdev \( -perm -4000 -o -perm -2000 \) -type f \
      ! -path '/usr/bin/sudo' \
      ! -path '/usr/bin/bwrap' \
      ! -path '/usr/local/libexec/chrome-sandbox' \
      ! -path '/usr/sbin/unix_chkpwd' \
      -exec chmod a-s {} +

EXPOSE 22

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
