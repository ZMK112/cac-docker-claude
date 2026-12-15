ARG UBUNTU_TAG=24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
ARG NODE_TAG=22.24.0-bookworm@sha256:a9d1a8d55c021ed343f07bf360b214da01a663c00e1ea1ab925e64b296611a31
ARG DOCKER_CLI_TAG=27.5.1-cli@sha256:851f91d241214e7c6db86513b270d58776379aacc5eb9c4a87e5b47115e3065c
FROM node:${NODE_TAG} AS node-dist
FROM docker:${DOCKER_CLI_TAG} AS docker-cli

FROM ubuntu:${UBUNTU_TAG}

COPY --from=node-dist /usr/local/bin/node /usr/local/bin/node
COPY --from=node-dist /usr/local/include/node /usr/local/include/node
COPY --from=node-dist /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
    && ln -sf ../lib/node_modules/corepack/dist/corepack.js /usr/local/bin/corepack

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
ARG UV_SHA256_AMD64=f5721ccf97321af0b405ca7d615a830a332848e3dfb293bcd93e95c829ab37a9
ARG UV_SHA256_ARM64=0fde2c32458c8679c6abfd391a99a3c313527d777859ac2331aa9882bff0aa9e
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    do_curl() { \
      if [ -n "${BUILD_PROXY:-}" ]; then \
        curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 -x "$BUILD_PROXY" "$@"; \
      else \
        curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 "$@"; \
      fi; \
    }; \
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential bubblewrap ca-certificates curl git iproute2 \
      jq fd-find locales procps python3 python3-venv \
      openssh-server openssl ripgrep sqlite3 sudo tree unzip util-linux uuid-runtime zip tzdata \
      vim tmux less bat zsh fonts-powerline \
    && rm -rf /var/lib/apt/lists/* \
    && sed -i -E 's/^[[:space:]]*AcceptEnv[[:space:]]+/# AcceptEnv /' /etc/ssh/sshd_config \
    && sed -i 's/^# *\(en_US\|en_GB\|en_AU\|ja_JP\|ko_KR\|zh_TW\|de_DE\|fr_FR\)\.UTF-8/\1.UTF-8/' /etc/locale.gen \
    && locale-gen \
    && corepack enable \
    && node --version \
    && npm --version \
    && arch="${TARGETARCH:-$(dpkg --print-architecture)}" \
    && case "$arch" in \
         amd64) uv_arch="x86_64"; uv_sha256="$UV_SHA256_AMD64" ;; \
         arm64) uv_arch="aarch64"; uv_sha256="$UV_SHA256_ARM64" ;; \
         *) echo "Unsupported architecture for uv: ${arch}" >&2; exit 1 ;; \
       esac \
    && tmp_uv="$(mktemp -d /tmp/uv-install.XXXXXX)" \
    && uv_tgz="uv-${uv_arch}-unknown-linux-gnu.tar.gz" \
    && do_curl -fsSL -o "${tmp_uv}/${uv_tgz}" \
         "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/${uv_tgz}" \
    && printf '%s  %s\n' "$uv_sha256" "${tmp_uv}/${uv_tgz}" | sha256sum -c - \
    && tar -xzf "${tmp_uv}/${uv_tgz}" -C "$tmp_uv" \
    && install -m 0755 "${tmp_uv}/uv-${uv_arch}-unknown-linux-gnu/uv" /usr/local/bin/uv \
    && install -m 0755 "${tmp_uv}/uv-${uv_arch}-unknown-linux-gnu/uvx" /usr/local/bin/uvx \
    && rm -rf "$tmp_uv" \
    && uv --version \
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
        curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 -x "$BUILD_PROXY" "$@"; \
      else \
        curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 "$@"; \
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

# Virtual desktop (Xvfb + Openbox + D-Bus + X11 clipboard) & Japanese CJK / Emoji fonts
# Chromium shared libraries are installed in a single pass via `playwright install-deps chromium` below.
RUN set -eux; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    apt-get update && apt-get install -y --no-install-recommends \
      xvfb openbox x11-xserver-utils x11-utils xauth xclip xsel xdotool \
      dbus-x11 xdg-utils at-spi2-core libnss3 libgbm1 libvulkan1 libgl1-mesa-dri \
      fontconfig fonts-liberation fonts-dejavu-core fonts-noto-cjk fonts-noto-color-emoji \
    && rm -rf /var/lib/apt/lists/* \
    && fc-cache -f

ARG OHMYZSH_COMMIT=8e3f188f0163b652e8c899bc47aae5ba66cfce45
ARG OHMYZSH_SHA256=b0c8b5981b27e0295e3018f20a48e545df5ca17d551eb617a66d06daaefd69d9
ARG ZSH_AUTOSUGGESTIONS_VERSION=v0.7.1
ARG ZSH_AUTOSUGGESTIONS_SHA256=0df7affff21cd87ed298e6a3970ed08a1dd66a6efa676454ee5b091ad503badf
ARG ZSH_SYNTAX_HIGHLIGHTING_VERSION=0.8.0
ARG ZSH_SYNTAX_HIGHLIGHTING_SHA256=5981c19ebaab027e356fe1ee5284f7a021b89d4405cc53dc84b476c3aee9cc32
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    do_curl() { \
      if [ -n "${BUILD_PROXY:-}" ]; then \
        curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 -x "$BUILD_PROXY" "$@"; \
      else \
        curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 "$@"; \
      fi; \
    }; \
    tmp_zsh="$(mktemp -d /tmp/zsh-install.XXXXXX)"; \
    mkdir -p /usr/local/share/oh-my-zsh /usr/local/share/zsh-plugins/plugins/zsh-autosuggestions /usr/local/share/zsh-plugins/plugins/zsh-syntax-highlighting; \
    do_curl -fsSL -o "${tmp_zsh}/ohmyzsh.tar.gz" "https://github.com/ohmyzsh/ohmyzsh/archive/${OHMYZSH_COMMIT}.tar.gz"; \
    printf '%s  %s\n' "$OHMYZSH_SHA256" "${tmp_zsh}/ohmyzsh.tar.gz" | sha256sum -c -; \
    tar -xzf "${tmp_zsh}/ohmyzsh.tar.gz" --strip-components=1 -C /usr/local/share/oh-my-zsh; \
    do_curl -fsSL -o "${tmp_zsh}/autosug.tar.gz" "https://github.com/zsh-users/zsh-autosuggestions/archive/refs/tags/${ZSH_AUTOSUGGESTIONS_VERSION}.tar.gz"; \
    printf '%s  %s\n' "$ZSH_AUTOSUGGESTIONS_SHA256" "${tmp_zsh}/autosug.tar.gz" | sha256sum -c -; \
    tar -xzf "${tmp_zsh}/autosug.tar.gz" --strip-components=1 -C /usr/local/share/zsh-plugins/plugins/zsh-autosuggestions; \
    do_curl -fsSL -o "${tmp_zsh}/syntax.tar.gz" "https://github.com/zsh-users/zsh-syntax-highlighting/archive/refs/tags/${ZSH_SYNTAX_HIGHLIGHTING_VERSION}.tar.gz"; \
    printf '%s  %s\n' "$ZSH_SYNTAX_HIGHLIGHTING_SHA256" "${tmp_zsh}/syntax.tar.gz" | sha256sum -c -; \
    tar -xzf "${tmp_zsh}/syntax.tar.gz" --strip-components=1 -C /usr/local/share/zsh-plugins/plugins/zsh-syntax-highlighting; \
    rm -rf "$tmp_zsh"

RUN set -eux; \
    getent group "${CAC_FAKE_GID}" >/dev/null || groupadd -g "${CAC_FAKE_GID}" "${CAC_FAKE_USER}"; \
    id -u "${CAC_FAKE_USER}" >/dev/null 2>&1 || useradd -m -u "${CAC_FAKE_UID}" -g "${CAC_FAKE_GID}" -s /bin/bash "${CAC_FAKE_USER}"; \
    usermod -aG sudo "${CAC_FAKE_USER}"; \
    mkdir -p /home/"${CAC_FAKE_USER}"/.local/bin /run/sshd /etc/ssh/sshd_config.d; \
    printf 'Defaults !fqdn\nDefaults rootpw\nDefaults timestamp_timeout=0\n%s ALL=(ALL:ALL) ALL\n' "${CAC_FAKE_USER}" > /etc/sudoers.d/90-cac-runtime-user; \
    chmod 0440 /etc/sudoers.d/90-cac-runtime-user; \
    visudo -cf /etc/sudoers.d/90-cac-runtime-user; \
    passwd -l root >/dev/null 2>&1 || true

# Playwright CLI + Chromium browser in shared path outside /home (pinned version — kept above agent layers for cache reuse)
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
    if dpkg-query -W -f='${Status}' fonts-wqy-zenhei 2>/dev/null | grep -q 'install ok installed'; then \
      apt-get purge -y fonts-wqy-zenhei; \
      fc-cache -f; \
    fi; \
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

# Cache-bust knob used by `cac docker rebuild` to refresh latest coding agents without rebuilding base/Playwright layers.
ARG CAC_AGENT_CACHE_BUST=0

# Claude Code CLI — stage seed outside PATH so runtime keeps a single canonical ~/.local/bin/claude (always latest agent)
RUN set -eu; \
    : "${CAC_AGENT_CACHE_BUST}"; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    TMP_CLAUDE_HOME="$(mktemp -d /tmp/claude-install.XXXXXX)"; \
    echo "Downloading Claude Code installer from claude.ai"; \
    curl --connect-timeout 15 --max-time 60 --retry 2 --retry-all-errors --retry-delay 2 \
      ${BUILD_PROXY:+-x "$BUILD_PROXY"} -fsSL https://claude.ai/install.sh -o "$TMP_CLAUDE_HOME/install.sh"; \
    printf '%s\n' 'connect-timeout = 15' 'speed-limit = 16384' 'speed-time = 90' 'max-time = 900' \
      'retry = 1' 'retry-all-errors' 'retry-delay = 2' > "$TMP_CLAUDE_HOME/.curlrc"; \
    echo "Installing Claude Code (downloads.claude.ai, 20 minute limit)"; \
    HOME="$TMP_CLAUDE_HOME" CURL_HOME="$TMP_CLAUDE_HOME" timeout -k 10s 20m bash "$TMP_CLAUDE_HOME/install.sh" & \
    installer=$!; \
    elapsed=0; \
    while kill -0 "$installer" 2>/dev/null; do \
      sleep 2; \
      elapsed=$((elapsed + 2)); \
      if [ $((elapsed % 30)) -eq 0 ]; then \
        echo "Claude Code: ${elapsed}s elapsed, $(du -sh "$TMP_CLAUDE_HOME" | cut -f1) in temporary directory"; \
      fi; \
    done; \
    wait "$installer" || { status=$?; echo "Claude Code installer failed ($status). Check downloads.claude.ai connectivity and BUILD_PROXY." >&2; exit "$status"; }; \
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
      if HOME="$TMP_AGY_HOME" curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 120 ${BUILD_PROXY:+-x "$BUILD_PROXY"} -fsSL https://antigravity.google/cli/install.sh \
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
    CAC_FAKE_OS_VERSION="Ubuntu 24.04 LTS" \
    CAC_FAKE_OS_PRETTY_NAME="Ubuntu 24.04 LTS" \
    CAC_FAKE_DISTRO_ID="ubuntu" \
    CAC_FAKE_DISTRO_VERSION="24.04" \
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

# Immutable official Docker CLI + Compose/Buildx plugins (client only; no daemon or socket when DinD is off)
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/ /usr/local/libexec/docker/cli-plugins/
RUN chmod 0755 /usr/local/bin/docker \
    && chmod -R a+rX,go-w /usr/local/libexec/docker/cli-plugins

COPY src/fingerprint-hook.js /usr/local/bin/fingerprint-hook.js
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/cac-check /usr/local/bin/cac-check
ARG CAC_IMAGE_VERSION=dev
LABEL org.opencontainers.image.version="${CAC_IMAGE_VERSION}"
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/cac-check \
    && mkdir -p /etc/cac \
    && printf '%s\n' "${CAC_IMAGE_VERSION}" > /etc/cac/image-version \
    && chmod 0644 /etc/cac/image-version \
    && chmod -R go-w /usr/local/share/oh-my-zsh /usr/local/share/zsh-plugins \
    && find / -xdev \( -perm -4000 -o -perm -2000 \) -type f \
      ! -path '/usr/bin/sudo' \
      ! -path '/usr/bin/bwrap' \
      ! -path '/usr/local/libexec/chrome-sandbox' \
      ! -path '/usr/sbin/unix_chkpwd' \
      -exec chmod a-s {} +

EXPOSE 22

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
