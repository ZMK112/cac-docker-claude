# Optional C++ development workstation image variant layered on top of the base
# Ubuntu 24.04 workstation image. Base `docker/Dockerfile` stays lean when C++ mode is off.
ARG CAC_BASE_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.30
FROM ${CAC_BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive

ARG TARGETARCH
ARG BUILD_PROXY

ARG CMAKE_VERSION=4.3.5
ARG CMAKE_SHA256_AMD64=ecb787a0439cf4324a3554b08bf0bb4894fb8c497763a43c6895d2a1bfd6a9fa
ARG CMAKE_SHA256_ARM64=0ccecc2ba6b5ed4a97fbfd1f52136a9120262908185d8419c1ed2abb09199245

ARG CONAN_VERSION=2.32.0
ARG CONAN_SHA256_AMD64=b99431cb9bea48b5a1b5b5415f003ef509e92f4d0dd62f4ca21f2209f4e85eb6
ARG CONAN_SHA256_ARM64=a5f829b5aef4e750edba6b25871d0a7eac3c0f446797e915227fbe145b3d4eed

ARG NVIM_VERSION=0.12.7
ARG NVIM_SHA256_AMD64=bb488a65a18b75c4bf35f128ac91b962eab845ba0e89685f33609b70f6090a12
ARG NVIM_SHA256_ARM64=30a7b798b35426f6d3197c6b780f6f3860125c14f8cc12d10df1d43e60aee4eb

LABEL com.cac-docker-claude.project="true" \
      org.opencontainers.image.title="cac-docker-claude-cpp" \
      org.opencontainers.image.source="https://github.com/ZMK112/cac-docker-claude"

# C++ toolchain, LLVM 19 language/lint tools, debuggers, and profilers
RUN set -eu; \
    if [ -n "${BUILD_PROXY:-}" ]; then \
      export ALL_PROXY="$BUILD_PROXY" all_proxy="$BUILD_PROXY" \
             HTTP_PROXY="$BUILD_PROXY" HTTPS_PROXY="$BUILD_PROXY" \
             http_proxy="$BUILD_PROXY" https_proxy="$BUILD_PROXY"; \
    fi; \
    apt-get update && apt-get install -y --no-install-recommends \
      ninja-build ccache \
      clangd-19 clang-format-19 clang-tidy-19 \
      gdb valgrind hyperfine heaptrack strace \
      linux-tools-generic linux-tools-common \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/bin/clangd-19 /usr/local/bin/clangd \
    && ln -sf /usr/bin/clang-format-19 /usr/local/bin/clang-format \
    && ln -sf /usr/bin/clang-tidy-19 /usr/local/bin/clang-tidy \
    && perf_bin="$(find /usr/lib/linux-tools* -type f -name perf 2>/dev/null | sort -V | tail -n1)" \
    && test -x "$perf_bin" \
    && dpkg-divert --local --rename --divert /usr/bin/perf.ubuntu-wrapper /usr/bin/perf \
    && ln -sf "$perf_bin" /usr/bin/perf \
    && ln -sf "$perf_bin" /usr/local/bin/perf

# Official multi-arch releases with strict SHA-256 verification: CMake, Conan, Neovim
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
    tmp_dir="$(mktemp -d /tmp/cac-cpp-install.XXXXXX)"; \
    trap 'rm -rf "$tmp_dir"' EXIT; \
    \
    cmake_tgz="cmake-${CMAKE_VERSION}-linux-${cmake_arch}.tar.gz"; \
    do_curl -fsSL -o "${tmp_dir}/${cmake_tgz}" \
      "https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/${cmake_tgz}"; \
    printf '%s  %s\n' "$cmake_sha256" "${tmp_dir}/${cmake_tgz}" | sha256sum -c -; \
    mkdir -p /opt/cmake; \
    tar -xzf "${tmp_dir}/${cmake_tgz}" --strip-components=1 -C /opt/cmake; \
    for b in cmake ctest cpack ccmake; do \
      if [ -x "/opt/cmake/bin/${b}" ]; then \
        ln -sf "/opt/cmake/bin/${b}" "/usr/local/bin/${b}"; \
      fi; \
    done; \
    \
    conan_tgz="conan-${CONAN_VERSION}-linux-${conan_arch}.tgz"; \
    do_curl -fsSL -o "${tmp_dir}/${conan_tgz}" \
      "https://github.com/conan-io/conan/releases/download/${CONAN_VERSION}/${conan_tgz}"; \
    printf '%s  %s\n' "$conan_sha256" "${tmp_dir}/${conan_tgz}" | sha256sum -c -; \
    mkdir -p /opt/conan; \
    tar -xzf "${tmp_dir}/${conan_tgz}" -C /opt/conan; \
    test -x /opt/conan/bin/conan; \
    ln -sf /opt/conan/bin/conan /usr/local/bin/conan; \
    \
    nvim_tgz="nvim-linux-${nvim_arch}.tar.gz"; \
    do_curl -fsSL -o "${tmp_dir}/${nvim_tgz}" \
      "https://github.com/neovim/neovim/releases/download/v${NVIM_VERSION}/${nvim_tgz}"; \
    printf '%s  %s\n' "$nvim_sha256" "${tmp_dir}/${nvim_tgz}" | sha256sum -c -; \
    mkdir -p /opt/nvim; \
    tar -xzf "${tmp_dir}/${nvim_tgz}" --strip-components=1 -C /opt/nvim; \
    test -x /opt/nvim/bin/nvim; \
    ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim; \
    \
    chown -R root:root /opt/cmake /opt/conan /opt/nvim; \
    chmod -R a+rX,go-w /opt/cmake /opt/conan /opt/nvim

COPY docker/cac-cpp-check /usr/local/bin/cac-cpp-check
RUN chmod 0755 /usr/local/bin/cac-cpp-check \
    && /usr/local/bin/cac-cpp-check \
    && find / -xdev \( -perm -4000 -o -perm -2000 \) -type f \
      ! -path '/usr/bin/sudo' \
      ! -path '/usr/bin/bwrap' \
      ! -path '/usr/local/libexec/chrome-sandbox' \
      ! -path '/usr/sbin/unix_chkpwd' \
      -exec chmod a-s {} +
