ARG UBUNTU_TAG=24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
ARG NODE_TAG=22.24.0-bookworm@sha256:a9d1a8d55c021ed343f07bf360b214da01a663c00e1ea1ab925e64b296611a31
ARG DOCKER_CLI_TAG=27.5.1-cli@sha256:851f91d241214e7c6db86513b270d58776379aacc5eb9c4a87e5b47115e3065c

ARG PLAYWRIGHT_VERSION=1.65.2
ARG CAC_FAKE_USER=cherny
ARG CAC_FAKE_UID=1001
ARG CAC_FAKE_GID=1001

# Empty default build context so standalone `docker build` and CI work without
# extra flags, while local rebuilds pass `--build-context seed-cache=<dir>` to
# reuse pre-downloaded Claude Code / Agy binaries with zero external traffic.
FROM scratch AS seed-cache
FROM scratch AS browser-cache

FROM node:${NODE_TAG} AS node-dist
ARG TARGETARCH
RUN set -eu; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "$arch" in \
      amd64) keep_arch="linux-x86_64" ;; \
      arm64) keep_arch="linux-aarch64" ;; \
      *) keep_arch="" ;; \
    esac; \
    if [ -n "$keep_arch" ] && [ -d /usr/local/include/node/openssl/archs ]; then \
      find /usr/local/include/node/openssl/archs -mindepth 1 -maxdepth 1 -type d ! -name "$keep_arch" -exec rm -rf {} +; \
    fi
FROM docker:${DOCKER_CLI_TAG} AS docker-cli

# Minimal isolated downloader stage for coding-agent seeds.
# Completely decoupled from base-system / Playwright / C++ / volatile scripts so
# OS or script changes never invalidate Claude Code (320 MB) or Agy (317 MB).
FROM ubuntu:${UBUNTU_TAG} AS agent-downloader
ARG TARGETARCH
ARG DEBIAN_FRONTEND=noninteractive
RUN rm -f /etc/apt/apt.conf.d/docker-clean \
    && printf 'Binary::apt::APT::Keep-Downloaded-Packages "true";\n' > /etc/apt/apt.conf.d/keep-cache
RUN --mount=type=cache,id=apt-cache-agent-${TARGETARCH},target=/var/cache/apt,sharing=locked \
    --mount=type=cache,id=apt-lists-agent-${TARGETARCH},target=/var/lib/apt/lists,sharing=locked \
    set -eu; \
    apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl

# ── Isolated Claude Code seed stage ──────────────────────────────────
FROM agent-downloader AS claude-seed
ARG TARGETARCH
ARG CAC_AGENT_CACHE_BUST=0
ARG CAC_CLAUDE_CACHE_BUST=0
RUN --mount=type=bind,from=seed-cache,source=/,target=/seed-cache \
    set -eu; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    check_elf_arch() { \
      f="$1"; a="$2"; \
      [ -f "$f" ] && [ -s "$f" ] || return 1; \
      hdr="$(od -An -tx1 -j0 -N20 "$f" 2>/dev/null | tr -s ' \n' ' ' | sed 's/^ //; s/ $//')"; \
      case "$hdr" in "7f 45 4c 46 "*) ;; *) return 1 ;; esac; \
      mach="$(printf '%s\n' "$hdr" | awk '{print $19 $20}')"; \
      case "$a:$mach" in amd64:3e00|arm64:b700) return 0 ;; *) return 1 ;; esac; \
    }; \
    mkdir -p /out/cac-claude-seed/versions; \
    if [ "${CAC_AGENT_CACHE_BUST}" = "0" ] && [ "${CAC_CLAUDE_CACHE_BUST}" = "0" ] && [ -d /seed-cache/claude/versions ]; then \
      cached_ver=""; \
      if [ -f /seed-cache/claude/version ]; then \
        cached_ver="$(tr -d ' \t\r\n' < /seed-cache/claude/version 2>/dev/null || true)"; \
      fi; \
      cached_bin=""; \
      if [ -n "$cached_ver" ] && [ -f "/seed-cache/claude/versions/${cached_ver}" ]; then \
        cached_bin="/seed-cache/claude/versions/${cached_ver}"; \
      else \
        cached_bin="$(find /seed-cache/claude/versions -maxdepth 1 -type f 2>/dev/null | sort -V | tail -n1 || true)"; \
        [ -n "$cached_bin" ] && cached_ver="$(basename "$cached_bin")"; \
      fi; \
      if [ -n "$cached_bin" ] && check_elf_arch "$cached_bin" "$arch"; then \
        cached_ver="${cached_ver:-bundled}"; \
        cp "$cached_bin" "/out/cac-claude-seed/versions/${cached_ver}"; \
        chmod 0755 "/out/cac-claude-seed/versions/${cached_ver}"; \
        echo "Claude Code: reusing local seed cache (${cached_ver}, ${arch}) — 0 MB downloaded"; \
        printf '%s\n' "$cached_ver" > /out/cac-claude-seed/version; \
        chmod -R a+rX /out/cac-claude-seed; \
        exit 0; \
      fi; \
    fi; \
    : "${CAC_AGENT_CACHE_BUST}:${CAC_CLAUDE_CACHE_BUST}"; \
    TMP_CLAUDE_HOME="$(mktemp -d /tmp/claude-install.XXXXXX)"; \
    trap 'rm -rf "$TMP_CLAUDE_HOME"' EXIT; \
    echo "Downloading Claude Code installer from claude.ai"; \
    curl --http1.1 --connect-timeout 15 --max-time 60 --retry 2 --retry-all-errors --retry-delay 2 \
      -fsSL https://claude.ai/install.sh -o "$TMP_CLAUDE_HOME/install.sh"; \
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
    cp "$CLAUDE_REAL" "/out/cac-claude-seed/versions/${CLAUDE_VER}"; \
    chmod 0755 "/out/cac-claude-seed/versions/${CLAUDE_VER}"; \
    printf '%s\n' "$CLAUDE_VER" > /out/cac-claude-seed/version; \
    chmod -R a+rX /out/cac-claude-seed

# ── Isolated Antigravity CLI (agy) seed stage ────────────────────────
FROM agent-downloader AS agy-seed
ARG TARGETARCH
ARG CAC_AGENT_CACHE_BUST=0
ARG CAC_AGY_CACHE_BUST=0
RUN --mount=type=bind,from=seed-cache,source=/,target=/seed-cache \
    set -eu; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    check_elf_arch() { \
      f="$1"; a="$2"; \
      [ -f "$f" ] && [ -s "$f" ] || return 1; \
      hdr="$(od -An -tx1 -j0 -N20 "$f" 2>/dev/null | tr -s ' \n' ' ' | sed 's/^ //; s/ $//')"; \
      case "$hdr" in "7f 45 4c 46 "*) ;; *) return 1 ;; esac; \
      mach="$(printf '%s\n' "$hdr" | awk '{print $19 $20}')"; \
      case "$a:$mach" in amd64:3e00|arm64:b700) return 0 ;; *) return 1 ;; esac; \
    }; \
    mkdir -p /out/cac-agy-seed; \
    if [ "${CAC_AGENT_CACHE_BUST}" = "0" ] && [ "${CAC_AGY_CACHE_BUST}" = "0" ] && [ -f /seed-cache/agy/agy ]; then \
      if check_elf_arch /seed-cache/agy/agy "$arch"; then \
        cached_ver=""; \
        if [ -f /seed-cache/agy/version ]; then \
          cached_ver="$(tr -d ' \t\r\n' < /seed-cache/agy/version 2>/dev/null || true)"; \
        fi; \
        cp /seed-cache/agy/agy /out/cac-agy-seed/agy; \
        chmod 0755 /out/cac-agy-seed/agy; \
        cached_ver="${cached_ver:-bundled}"; \
        echo "Antigravity CLI: reusing local seed cache (${cached_ver}, ${arch}) — 0 MB downloaded"; \
        printf '%s\n' "$cached_ver" > /out/cac-agy-seed/version; \
        chmod -R a+rX /out/cac-agy-seed; \
        exit 0; \
      fi; \
    fi; \
    : "${CAC_AGENT_CACHE_BUST}:${CAC_AGY_CACHE_BUST}"; \
    TMP_AGY_HOME="$(mktemp -d /tmp/agy-install.XXXXXX)"; \
    trap 'rm -rf "$TMP_AGY_HOME"' EXIT; \
    ok=0; \
    for attempt in 1 2 3; do \
      rm -rf "$TMP_AGY_HOME/.local/bin/agy" "$TMP_AGY_HOME/.cache/antigravity"; \
      if HOME="$TMP_AGY_HOME" curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 120 -fsSL https://antigravity.google/cli/install.sh \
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
    cp "$AGY_BIN" /out/cac-agy-seed/agy; \
    chmod 0755 /out/cac-agy-seed/agy; \
    printf '%s\n' "$AGY_VER" > /out/cac-agy-seed/version; \
    chmod -R a+rX /out/cac-agy-seed

# ── Isolated OpenAI Codex CLI seed stage ─────────────────────────────
FROM node:${NODE_TAG} AS codex-seed
ARG CAC_AGENT_CACHE_BUST=0
ARG CAC_CODEX_CACHE_BUST=0
RUN --mount=type=cache,id=npm-cache-codex,target=/root/.npm,sharing=locked \
    set -eu; \
    : "${CAC_AGENT_CACHE_BUST}:${CAC_CODEX_CACHE_BUST}"; \
    npm install -g @openai/codex; \
    codex --version

# Browser downloads do not depend on desktop packages, user IDs or toolchains.
FROM agent-downloader AS playwright-seed
ARG TARGETARCH
ARG PLAYWRIGHT_VERSION
COPY --from=node-dist /usr/local/bin/node /usr/local/bin/node
COPY --from=node-dist /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN --mount=type=cache,id=npm-cache-pw-${TARGETARCH},target=/root/.npm,sharing=locked \
    set -eu; \
    ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm; \
    npm install -g playwright@"${PLAYWRIGHT_VERSION}"
RUN --mount=type=bind,from=browser-cache,target=/browser-cache \
    --mount=type=cache,id=cac-pw-${TARGETARCH}-${PLAYWRIGHT_VERSION},target=/ms-playwright,sharing=locked \
    set -eu; \
    export PLAYWRIGHT_BROWSERS_PATH=/ms-playwright; \
    if [ -d "/browser-cache/$PLAYWRIGHT_VERSION" ] && [ ! -d /ms-playwright/.links ]; then \
        cp -a "/browser-cache/$PLAYWRIGHT_VERSION/." /ms-playwright/; \
    fi; \
    playwright install chromium; \
    cp -a /ms-playwright /browsers; \
    chmod -R a+rX,go-w /browsers; \
    find /browsers -type f -perm /6000 -exec chmod a-s {} +

# ── Shared immutable base system (OS + Node + Docker CLI + Desktop + Playwright) ──
FROM ubuntu:${UBUNTU_TAG} AS base-system

ARG TARGETARCH
ARG DEBIAN_FRONTEND=noninteractive
ARG CAC_FAKE_USER
ARG CAC_FAKE_UID
ARG CAC_FAKE_GID

COPY --from=node-dist /usr/local/bin/node /usr/local/bin/node
COPY --from=node-dist /usr/local/include/node /usr/local/include/node
COPY --from=node-dist /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
    && ln -sf ../lib/node_modules/corepack/dist/corepack.js /usr/local/bin/corepack \
    && rm -f /etc/apt/apt.conf.d/docker-clean \
    && printf 'Binary::apt::APT::Keep-Downloaded-Packages "true";\n' > /etc/apt/apt.conf.d/keep-cache

# Immutable official Docker CLI + Compose/Buildx plugins (client only; no daemon or socket when DinD is off)
COPY --chmod=0755 --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --chmod=0755 --from=docker-cli /usr/local/libexec/docker/cli-plugins/ /usr/local/libexec/docker/cli-plugins/

# Clean Linux workstation packages + uv (no sing-box, no nftables, no proxy binaries)
ARG UV_VERSION=0.13.13
ARG UV_SHA256_AMD64=f5721ccf97321af0b405ca7d615a830a332848e3dfb293bcd93e95c829ab37a9
ARG UV_SHA256_ARM64=0fde2c32458c8679c6abfd391a99a3c313527d777859ac2331aa9882bff0aa9e
RUN --mount=type=cache,id=apt-cache-${TARGETARCH},target=/var/cache/apt,sharing=locked \
    --mount=type=cache,id=apt-lists-${TARGETARCH},target=/var/lib/apt/lists,sharing=locked \
    --mount=type=cache,id=cac-dl-cache,target=/tmp/cac-dl-cache,sharing=locked \
    set -eu; \
    do_curl() { \
      curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 "$@"; \
    }; \
    fetch_verified() { \
      url="$1"; sha="$2"; dest="/tmp/cac-dl-cache/$3"; \
      if [ -f "$dest" ] && printf '%s  %s\n' "$sha" "$dest" | sha256sum -c - >/dev/null 2>&1; then \
        return 0; \
      fi; \
      do_curl -fsSL -o "${dest}.tmp.$$" "$url"; \
      printf '%s  %s\n' "$sha" "${dest}.tmp.$$" | sha256sum -c -; \
      mv -f "${dest}.tmp.$$" "$dest"; \
    }; \
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential bubblewrap ca-certificates curl git iproute2 \
      jq fd-find locales procps python3 python3-dev python3-venv \
      openssh-server openssl ripgrep sqlite3 sudo tree unzip util-linux uuid-runtime zip tzdata \
      vim tmux less bat zsh fonts-powerline \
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
    && uv_tgz="uv-${uv_arch}-unknown-linux-gnu.tar.gz" \
    && fetch_verified "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/${uv_tgz}" "$uv_sha256" "uv-${UV_VERSION}-${uv_tgz}" \
    && tmp_uv="$(mktemp -d /tmp/uv-install.XXXXXX)" \
    && tar -xzf "/tmp/cac-dl-cache/uv-${UV_VERSION}-${uv_tgz}" -C "$tmp_uv" \
    && install -m 0755 "${tmp_uv}/uv-${uv_arch}-unknown-linux-gnu/uv" /usr/local/bin/uv \
    && install -m 0755 "${tmp_uv}/uv-${uv_arch}-unknown-linux-gnu/uvx" /usr/local/bin/uvx \
    && rm -rf "$tmp_uv" \
    && uv --version \
    && rm -rf /tmp/node-compile-cache \
    && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
    && ln -sf /usr/bin/batcat /usr/local/bin/bat

# GitHub CLI (gh) — official multi-arch binary with SHA-256 verification
ARG GH_CLI_VERSION=2.107.0
RUN --mount=type=cache,id=cac-dl-cache,target=/tmp/cac-dl-cache,sharing=locked \
    set -eu; \
    do_curl() { \
      curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 "$@"; \
    }; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "$arch" in \
      amd64) gh_sha256="3ff57ee1d323cf8ccb836f8fa4e59b9490aec0ebf596478e90f2ddd796bbb270" ;; \
      arm64) gh_sha256="2aa49071b5cc4665ae6f3af7d513f874fa9a648daf0aa4107f0630444ffbca1f" ;; \
      *) echo "Unsupported architecture for gh CLI: ${arch}" >&2; exit 1 ;; \
    esac; \
    tarball="gh_${GH_CLI_VERSION}_linux_${arch}.tar.gz"; \
    cached="/tmp/cac-dl-cache/${tarball}"; \
    if ! { [ -f "$cached" ] && printf '%s  %s\n' "$gh_sha256" "$cached" | sha256sum -c - >/dev/null 2>&1; }; then \
      do_curl -fsSL -o "${cached}.tmp.$$" "https://github.com/cli/cli/releases/download/v${GH_CLI_VERSION}/${tarball}"; \
      printf '%s  %s\n' "$gh_sha256" "${cached}.tmp.$$" | sha256sum -c -; \
      mv -f "${cached}.tmp.$$" "$cached"; \
    fi; \
    tmp_dir="$(mktemp -d /tmp/gh-install.XXXXXX)"; \
    tar -xzf "$cached" -C "$tmp_dir"; \
    install -m 0755 "${tmp_dir}/gh_${GH_CLI_VERSION}_linux_${arch}/bin/gh" /usr/local/bin/gh; \
    rm -rf "$tmp_dir"; \
    gh --version

# Virtual desktop (Xvfb + Openbox + D-Bus + X11 clipboard) & Japanese CJK / Emoji fonts
# Chromium shared libraries are installed in a single pass via `playwright install-deps chromium` below.
RUN --mount=type=cache,id=apt-cache-${TARGETARCH},target=/var/cache/apt,sharing=locked \
    --mount=type=cache,id=apt-lists-${TARGETARCH},target=/var/lib/apt/lists,sharing=locked \
    set -eux; \
    apt-get update && apt-get install -y --no-install-recommends \
      xvfb openbox x11-xserver-utils x11-utils xauth xclip xsel xdotool \
      dbus-x11 xdg-utils at-spi2-core libnss3 libgbm1 libvulkan1 libgl1-mesa-dri \
      fontconfig fonts-liberation fonts-dejavu-core fonts-noto-cjk fonts-noto-color-emoji \
    && mkdir -p /var/lib/openbox \
    && printf '<?xml version="1.0" encoding="UTF-8"?>\n<openbox_menu/>\n' > /var/lib/openbox/debian-menu.xml \
    && chmod 0644 /var/lib/openbox/debian-menu.xml \
    && fc-cache -f

ARG OHMYZSH_COMMIT=8e3f188f0163b652e8c899bc47aae5ba66cfce45
ARG OHMYZSH_SHA256=b0c8b5981b27e0295e3018f20a48e545df5ca17d551eb617a66d06daaefd69d9
ARG ZSH_AUTOSUGGESTIONS_VERSION=v0.7.1
ARG ZSH_AUTOSUGGESTIONS_SHA256=0df7affff21cd87ed298e6a3970ed08a1dd66a6efa676454ee5b091ad503badf
ARG ZSH_SYNTAX_HIGHLIGHTING_VERSION=0.8.0
ARG ZSH_SYNTAX_HIGHLIGHTING_SHA256=5981c19ebaab027e356fe1ee5284f7a021b89d4405cc53dc84b476c3aee9cc32
RUN --mount=type=cache,id=cac-dl-cache,target=/tmp/cac-dl-cache,sharing=locked \
    set -eu; \
    do_curl() { \
      curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 "$@"; \
    }; \
    fetch_verified() { \
      url="$1"; sha="$2"; dest="/tmp/cac-dl-cache/$3"; \
      if [ -f "$dest" ] && printf '%s  %s\n' "$sha" "$dest" | sha256sum -c - >/dev/null 2>&1; then \
        return 0; \
      fi; \
      do_curl -fsSL -o "${dest}.tmp.$$" "$url"; \
      printf '%s  %s\n' "$sha" "${dest}.tmp.$$" | sha256sum -c -; \
      mv -f "${dest}.tmp.$$" "$dest"; \
    }; \
    mkdir -p /usr/local/share/oh-my-zsh /usr/local/share/zsh-plugins/plugins/zsh-autosuggestions /usr/local/share/zsh-plugins/plugins/zsh-syntax-highlighting; \
    fetch_verified "https://github.com/ohmyzsh/ohmyzsh/archive/${OHMYZSH_COMMIT}.tar.gz" "$OHMYZSH_SHA256" "ohmyzsh-${OHMYZSH_COMMIT}.tar.gz"; \
    tar -xzf "/tmp/cac-dl-cache/ohmyzsh-${OHMYZSH_COMMIT}.tar.gz" --strip-components=1 -C /usr/local/share/oh-my-zsh; \
    fetch_verified "https://github.com/zsh-users/zsh-autosuggestions/archive/refs/tags/${ZSH_AUTOSUGGESTIONS_VERSION}.tar.gz" "$ZSH_AUTOSUGGESTIONS_SHA256" "zsh-autosug-${ZSH_AUTOSUGGESTIONS_VERSION}.tar.gz"; \
    tar -xzf "/tmp/cac-dl-cache/zsh-autosug-${ZSH_AUTOSUGGESTIONS_VERSION}.tar.gz" --strip-components=1 -C /usr/local/share/zsh-plugins/plugins/zsh-autosuggestions; \
    fetch_verified "https://github.com/zsh-users/zsh-syntax-highlighting/archive/refs/tags/${ZSH_SYNTAX_HIGHLIGHTING_VERSION}.tar.gz" "$ZSH_SYNTAX_HIGHLIGHTING_SHA256" "zsh-syntax-${ZSH_SYNTAX_HIGHLIGHTING_VERSION}.tar.gz"; \
    tar -xzf "/tmp/cac-dl-cache/zsh-syntax-${ZSH_SYNTAX_HIGHLIGHTING_VERSION}.tar.gz" --strip-components=1 -C /usr/local/share/zsh-plugins/plugins/zsh-syntax-highlighting; \
    chmod -R go-w /usr/local/share/oh-my-zsh /usr/local/share/zsh-plugins

RUN set -eux; \
    existing_gid_grp="$(getent group "${CAC_FAKE_GID}" | cut -d: -f1 || true)"; \
    if [ -n "$existing_gid_grp" ] && [ "$existing_gid_grp" != "${CAC_FAKE_USER}" ]; then \
      groupmod -g 29999 "$existing_gid_grp" || true; \
    fi; \
    existing_uid_usr="$(getent passwd "${CAC_FAKE_UID}" | cut -d: -f1 || true)"; \
    if [ -n "$existing_uid_usr" ] && [ "$existing_uid_usr" != "${CAC_FAKE_USER}" ]; then \
      usermod -u 29999 "$existing_uid_usr" || true; \
    fi; \
    getent group "${CAC_FAKE_GID}" >/dev/null || groupadd -g "${CAC_FAKE_GID}" "${CAC_FAKE_USER}"; \
    id -u "${CAC_FAKE_USER}" >/dev/null 2>&1 || useradd -m -u "${CAC_FAKE_UID}" -g "${CAC_FAKE_GID}" -s /bin/bash "${CAC_FAKE_USER}"; \
    usermod -aG sudo "${CAC_FAKE_USER}"; \
    mkdir -p /home/"${CAC_FAKE_USER}"/.local/bin /run/sshd /etc/ssh/sshd_config.d; \
    printf 'Defaults !fqdn\nDefaults rootpw\nDefaults timestamp_timeout=0\n%s ALL=(ALL:ALL) ALL\n' "${CAC_FAKE_USER}" > /etc/sudoers.d/90-cac-runtime-user; \
    chmod 0440 /etc/sudoers.d/90-cac-runtime-user; \
    visudo -cf /etc/sudoers.d/90-cac-runtime-user; \
    passwd -l root >/dev/null 2>&1 || true

# Playwright CLI + Chromium browser in shared path outside /home (pinned version)
ARG PLAYWRIGHT_VERSION
LABEL com.cac-docker-claude.playwright="${PLAYWRIGHT_VERSION}"
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    NODE_PATH=/usr/local/lib/node_modules \
    CHROME_DEVEL_SANDBOX=/usr/local/libexec/chrome-sandbox
COPY --from=playwright-seed /usr/local/lib/node_modules/playwright /usr/local/lib/node_modules/playwright
RUN --mount=type=cache,id=apt-cache-${TARGETARCH},target=/var/cache/apt,sharing=locked \
    --mount=type=cache,id=apt-lists-${TARGETARCH},target=/var/lib/apt/lists,sharing=locked \
    set -eu; \
    mkdir -p /usr/local/libexec; \
    ln -s ../lib/node_modules/playwright/cli.js /usr/local/bin/playwright; \
    playwright install-deps chromium; \
    if dpkg-query -W -f='${Status}' fonts-wqy-zenhei 2>/dev/null | grep -q 'install ok installed'; then \
      apt-get purge -y fonts-wqy-zenhei; \
      fc-cache -f; \
    fi; \
    # Purging shared packages such as libgs10 also removes Openbox.
    for cmd in Xvfb xauth dbus-daemon openbox; do \
      command -v "$cmd" >/dev/null || { echo "Missing desktop dependency: $cmd" >&2; exit 1; }; \
    done; \
    openbox --version
COPY --link --from=playwright-seed --chown=${CAC_FAKE_UID}:${CAC_FAKE_GID} /browsers/ /ms-playwright/
RUN set -eu; \
    node -e "require('fs').accessSync(require('playwright').chromium.executablePath(), 1)"; \
    chmod 4755 /usr/bin/bwrap; \
    SB_BIN="$(find /ms-playwright -maxdepth 4 -type f -name chrome_sandbox | head -n1)"; \
    if [ -n "$SB_BIN" ]; then \
      cp "$SB_BIN" /usr/local/libexec/chrome-sandbox; \
      chown root:root /usr/local/libexec/chrome-sandbox; \
      chmod 4755 /usr/local/libexec/chrome-sandbox; \
    fi; \
    find / -xdev \( -perm -4000 -o -perm -2000 \) -type f \
      ! -path '/usr/bin/sudo' \
      ! -path '/usr/bin/bwrap' \
      ! -path '/usr/local/libexec/chrome-sandbox' \
      ! -path '/usr/sbin/unix_chkpwd' \
      -exec chmod a-s {} +; \
    rm -rf /tmp/node-compile-cache

# ── Optional C++ toolchain base stage (decoupled from volatile scripts & version) ──
FROM base-system AS cpp-base

ARG TARGETARCH
ARG DEBIAN_FRONTEND=noninteractive

ARG CMAKE_VERSION=4.3.5
ARG CMAKE_SHA256_AMD64=ecb787a0439cf4324a3554b08bf0bb4894fb8c497763a43c6895d2a1bfd6a9fa
ARG CMAKE_SHA256_ARM64=0ccecc2ba6b5ed4a97fbfd1f52136a9120262908185d8419c1ed2abb09199245

ARG CONAN_VERSION=2.32.0
ARG CONAN_SHA256_AMD64=b99431cb9bea48b5a1b5b5415f003ef509e92f4d0dd62f4ca21f2209f4e85eb6
ARG CONAN_SHA256_ARM64=a5f829b5aef4e750edba6b25871d0a7eac3c0f446797e915227fbe145b3d4eed

ARG NVIM_VERSION=0.12.7
ARG NVIM_SHA256_AMD64=bb488a65a18b75c4bf35f128ac91b962eab845ba0e89685f33609b70f6090a12
ARG NVIM_SHA256_ARM64=30a7b798b35426f6d3197c6b780f6f3860125c14f8cc12d10df1d43e60aee4eb

# C++ toolchain, LLVM 19 language/lint tools, debuggers, and profilers
RUN --mount=type=cache,id=apt-cache-${TARGETARCH},target=/var/cache/apt,sharing=locked \
    --mount=type=cache,id=apt-lists-${TARGETARCH},target=/var/lib/apt/lists,sharing=locked \
    set -eu; \
    apt-get update && apt-get install -y --no-install-recommends \
      ninja-build ccache \
      clangd-19 clang-format-19 clang-tidy-19 \
      gdb valgrind hyperfine heaptrack strace \
      linux-tools-generic linux-tools-common \
    && ln -sf /usr/bin/clangd-19 /usr/local/bin/clangd \
    && ln -sf /usr/bin/clang-format-19 /usr/local/bin/clang-format \
    && ln -sf /usr/bin/clang-tidy-19 /usr/local/bin/clang-tidy \
    && perf_bin="$(find /usr/lib/linux-tools* -type f -name perf 2>/dev/null | sort -V | tail -n1)" \
    && test -x "$perf_bin" \
    && dpkg-divert --local --rename --divert /usr/bin/perf.ubuntu-wrapper /usr/bin/perf \
    && ln -sf "$perf_bin" /usr/bin/perf \
    && ln -sf "$perf_bin" /usr/local/bin/perf \
    && find / -xdev \( -perm -4000 -o -perm -2000 \) -type f \
      ! -path '/usr/bin/sudo' \
      ! -path '/usr/bin/bwrap' \
      ! -path '/usr/local/libexec/chrome-sandbox' \
      ! -path '/usr/sbin/unix_chkpwd' \
      -exec chmod a-s {} +

# Official multi-arch releases with strict SHA-256 verification: CMake, Conan, Neovim
RUN --mount=type=cache,id=cac-dl-cache,target=/tmp/cac-dl-cache,sharing=locked \
    set -eu; \
    do_curl() { \
      curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 300 "$@"; \
    }; \
    fetch_verified() { \
      url="$1"; sha="$2"; dest="/tmp/cac-dl-cache/$3"; \
      if [ -f "$dest" ] && printf '%s  %s\n' "$sha" "$dest" | sha256sum -c - >/dev/null 2>&1; then \
        return 0; \
      fi; \
      do_curl -fsSL -o "${dest}.tmp.$$" "$url"; \
      printf '%s  %s\n' "$sha" "${dest}.tmp.$$" | sha256sum -c -; \
      mv -f "${dest}.tmp.$$" "$dest"; \
    }; \
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "$arch" in \
      amd64) \
        cmake_arch="x86_64"; cmake_sha256="$CMAKE_SHA256_AMD64"; \
        conan_arch="x86_64"; conan_sha256="$CONAN_SHA256_AMD64"; \
        nvim_arch="x86_64";  nvim_sha256="$NVIM_SHA256_AMD64"; \
        ;; \
      arm64) \
        cmake_arch="aarch64"; cmake_sha256="$CMAKE_SHA256_ARM64"; \
        conan_arch="aarch64"; conan_sha256="$CONAN_SHA256_ARM64"; \
        nvim_arch="arm64";    nvim_sha256="$NVIM_SHA256_ARM64"; \
        ;; \
      *) \
        echo "Unsupported architecture for C++ toolchain: ${arch}" >&2; \
        exit 1; \
        ;; \
    esac; \
    cmake_tgz="cmake-${CMAKE_VERSION}-linux-${cmake_arch}.tar.gz"; \
    fetch_verified "https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/${cmake_tgz}" "$cmake_sha256" "$cmake_tgz"; \
    mkdir -p /opt/cmake; \
    tar -xzf "/tmp/cac-dl-cache/${cmake_tgz}" --strip-components=1 -C /opt/cmake; \
    for b in cmake ctest cpack ccmake; do \
      if [ -x "/opt/cmake/bin/${b}" ]; then \
        ln -sf "/opt/cmake/bin/${b}" "/usr/local/bin/${b}"; \
      fi; \
    done; \
    conan_tgz="conan-${CONAN_VERSION}-linux-${conan_arch}.tgz"; \
    fetch_verified "https://github.com/conan-io/conan/releases/download/${CONAN_VERSION}/${conan_tgz}" "$conan_sha256" "$conan_tgz"; \
    mkdir -p /opt/conan; \
    tar -xzf "/tmp/cac-dl-cache/${conan_tgz}" -C /opt/conan; \
    test -x /opt/conan/bin/conan; \
    ln -sf /opt/conan/bin/conan /usr/local/bin/conan; \
    nvim_tgz="nvim-linux-${nvim_arch}.tar.gz"; \
    fetch_verified "https://github.com/neovim/neovim/releases/download/v${NVIM_VERSION}/${nvim_tgz}" "$nvim_sha256" "nvim-${NVIM_VERSION}-${nvim_tgz}"; \
    mkdir -p /opt/nvim; \
    tar -xzf "/tmp/cac-dl-cache/nvim-${NVIM_VERSION}-${nvim_tgz}" --strip-components=1 -C /opt/nvim; \
    test -x /opt/nvim/bin/nvim; \
    ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim; \
    chown -R root:root /opt/cmake /opt/conan /opt/nvim; \
    chmod -R a+rX,go-w /opt/cmake /opt/conan /opt/nvim

# ── Target: workstation-cpp (C++ variant, tiny volatile final layer) ─
FROM cpp-base AS workstation-cpp

ARG CAC_FAKE_USER
ARG CAC_FAKE_UID
ARG CAC_FAKE_GID

LABEL com.cac-docker-claude.project="true" \
      org.opencontainers.image.title="cac-docker-claude-cpp" \
      org.opencontainers.image.source="https://github.com/ZMK112/cac-docker-claude"

COPY --from=claude-seed /out/cac-claude-seed /usr/local/share/cac-claude-seed
COPY --from=codex-seed /usr/local/lib/node_modules/@openai /usr/local/lib/node_modules/@openai
COPY --from=agy-seed /out/cac-agy-seed /usr/local/share/cac-agy-seed
# Recreate symlink instead of single-file COPY --from (which dereferences symlinks and breaks codex ESM package resolution).
RUN ln -sf ../lib/node_modules/@openai/codex/bin/codex.js /usr/local/bin/codex \
    && codex --version \
    && rm -rf /tmp/node-compile-cache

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
    CAC_FAKE_PROC_VERSION="" \
    CAC_ENABLE_DESKTOP="1" \
    CAC_DISPLAY=":99" \
    CAC_SCREEN_RESOLUTION="1920x1080x24" \
    DISPLAY=":99" \
    TZ=Asia/Tokyo \
    LANG=ja_JP.UTF-8 \
    LC_ALL=ja_JP.UTF-8 \
    LANGUAGE=ja_JP:ja \
    TERM="xterm-256color" \
    BASH_ENV="/etc/cac/bash-env.sh" \
    COREPACK_ENABLE_DOWNLOAD_PROMPT="0" \
    UV_LINK_MODE="copy"

COPY docker/cac-cpp-check /usr/local/bin/cac-cpp-check
RUN chmod 0755 /usr/local/bin/cac-cpp-check && /usr/local/bin/cac-cpp-check

COPY src/fingerprint-hook.js /usr/local/bin/fingerprint-hook.js
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/entrypoint.d /usr/local/bin/entrypoint.d
COPY docker/cac-check /usr/local/bin/cac-check
ARG CAC_IMAGE_VERSION=dev
LABEL org.opencontainers.image.version="${CAC_IMAGE_VERSION}"
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/entrypoint.d /usr/local/bin/cac-check \
    && chmod 0644 /usr/local/bin/entrypoint.d/*.sh /usr/local/bin/fingerprint-hook.js \
    && sed -i -E 's/^[[:space:]]*AcceptEnv[[:space:]]+/# AcceptEnv /' /etc/ssh/sshd_config \
    && if [ -f /etc/pam.d/sshd ]; then \
         sed -i -E 's/^[[:space:]]*(session[[:space:]]+.*pam_motd\.so)/# \1/' /etc/pam.d/sshd; \
         sed -i -E 's/(pam_env\.so[^#]*)user_readenv=1/\1user_readenv=0/' /etc/pam.d/sshd; \
       fi \
    && mkdir -p /etc/cac /run/cac-secrets /var/lib/cac-root \
    && chown 0:0 /root /run/cac-secrets /var/lib/cac-root \
    && chmod 0700 /root /run/cac-secrets /var/lib/cac-root \
    && printf '%s\n' "${CAC_IMAGE_VERSION}" > /etc/cac/image-version \
    && chmod 0644 /etc/cac/image-version

EXPOSE 22
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

# ── Target: workstation (default final stage, tiny volatile layer) ───
FROM base-system AS workstation

ARG CAC_FAKE_USER
ARG CAC_FAKE_UID
ARG CAC_FAKE_GID

LABEL com.cac-docker-claude.project="true" \
      org.opencontainers.image.title="cac-docker-claude" \
      org.opencontainers.image.source="https://github.com/ZMK112/cac-docker-claude"

COPY --from=claude-seed /out/cac-claude-seed /usr/local/share/cac-claude-seed
COPY --from=codex-seed /usr/local/lib/node_modules/@openai /usr/local/lib/node_modules/@openai
COPY --from=agy-seed /out/cac-agy-seed /usr/local/share/cac-agy-seed
# Recreate symlink instead of single-file COPY --from (which dereferences symlinks and breaks codex ESM package resolution).
RUN ln -sf ../lib/node_modules/@openai/codex/bin/codex.js /usr/local/bin/codex \
    && codex --version \
    && rm -rf /tmp/node-compile-cache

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
    CAC_FAKE_PROC_VERSION="" \
    CAC_ENABLE_DESKTOP="1" \
    CAC_DISPLAY=":99" \
    CAC_SCREEN_RESOLUTION="1920x1080x24" \
    DISPLAY=":99" \
    TZ=Asia/Tokyo \
    LANG=ja_JP.UTF-8 \
    LC_ALL=ja_JP.UTF-8 \
    LANGUAGE=ja_JP:ja \
    TERM="xterm-256color" \
    BASH_ENV="/etc/cac/bash-env.sh" \
    COREPACK_ENABLE_DOWNLOAD_PROMPT="0" \
    UV_LINK_MODE="copy"

COPY src/fingerprint-hook.js /usr/local/bin/fingerprint-hook.js
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/entrypoint.d /usr/local/bin/entrypoint.d
COPY docker/cac-check /usr/local/bin/cac-check
ARG CAC_IMAGE_VERSION=dev
LABEL org.opencontainers.image.version="${CAC_IMAGE_VERSION}"
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/entrypoint.d /usr/local/bin/cac-check \
    && chmod 0644 /usr/local/bin/entrypoint.d/*.sh /usr/local/bin/fingerprint-hook.js \
    && sed -i -E 's/^[[:space:]]*AcceptEnv[[:space:]]+/# AcceptEnv /' /etc/ssh/sshd_config \
    && if [ -f /etc/pam.d/sshd ]; then \
         sed -i -E 's/^[[:space:]]*(session[[:space:]]+.*pam_motd\.so)/# \1/' /etc/pam.d/sshd; \
         sed -i -E 's/(pam_env\.so[^#]*)user_readenv=1/\1user_readenv=0/' /etc/pam.d/sshd; \
       fi \
    && mkdir -p /etc/cac /run/cac-secrets /var/lib/cac-root \
    && chown 0:0 /root /run/cac-secrets /var/lib/cac-root \
    && chmod 0700 /root /run/cac-secrets /var/lib/cac-root \
    && printf '%s\n' "${CAC_IMAGE_VERSION}" > /etc/cac/image-version \
    && chmod 0644 /etc/cac/image-version

EXPOSE 22
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
