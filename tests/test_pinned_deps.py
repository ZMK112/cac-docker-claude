from __future__ import annotations

import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class PinnedDependencyTests(unittest.TestCase):
    def test_base_images_are_pinned_with_exact_version_and_digest(self) -> None:
        checks = {
            "docker/Dockerfile": r"^ARG NODE_TAG=\d+\.\d+\.\d+-bookworm@sha256:[0-9a-f]{64}$",
            "docker/Dockerfile.net": r"^ARG PYTHON_TAG=\d+\.\d+\.\d+-slim-bookworm@sha256:[0-9a-f]{64}$",
            "docker/Dockerfile.dind": r"^ARG DOCKER_DIND_TAG=\d+\.\d+\.\d+-dind@sha256:[0-9a-f]{64}$",
            "cac-ebpf/Dockerfile": r"^ARG GO_TAG=\d+\.\d+\.\d+-bookworm@sha256:[0-9a-f]{64}$",
        }
        for rel, pattern in checks.items():
            text = (ROOT / rel).read_text(encoding="utf-8")
            self.assertRegex(text, re.compile(pattern, re.MULTILINE), f"unpinned base image in {rel}")

        main_df = (ROOT / "docker/Dockerfile").read_text(encoding="utf-8")
        self.assertRegex(
            main_df,
            re.compile(r"^ARG UBUNTU_TAG=24\.04@sha256:[0-9a-f]{64}$", re.MULTILINE),
        )
        self.assertRegex(
            main_df,
            re.compile(r"^ARG DOCKER_CLI_TAG=\d+\.\d+\.\d+-cli@sha256:[0-9a-f]{64}$", re.MULTILINE),
        )

        dind_df = (ROOT / "docker/Dockerfile.dind").read_text(encoding="utf-8")
        self.assertRegex(
            dind_df,
            re.compile(r"^ARG DOCKER_DIND_ROOTLESS_TAG=\d+\.\d+\.\d+-dind-rootless@sha256:[0-9a-f]{64}$", re.MULTILINE),
        )
        ebpf_df = (ROOT / "cac-ebpf/Dockerfile").read_text(encoding="utf-8")
        self.assertRegex(
            ebpf_df,
            re.compile(r"^ARG DEBIAN_TAG=bookworm-slim@sha256:[0-9a-f]{64}$", re.MULTILINE),
        )

    def test_workstation_dockerfile_pins_base_env_and_keeps_agents_latest(self) -> None:
        df = (ROOT / "docker/Dockerfile").read_text(encoding="utf-8")
        self.assertNotIn("refs/heads/master", df)
        self.assertNotIn("https://astral.sh/uv/install.sh", df)
        self.assertNotRegex(df, r"npm install -g playwright\s*;")

        for arg in (
            r"^ARG UV_VERSION=\d+\.\d+\.\d+$",
            r"^ARG UV_SHA256_AMD64=[0-9a-f]{64}$",
            r"^ARG UV_SHA256_ARM64=[0-9a-f]{64}$",
            r"^ARG GH_CLI_VERSION=\d+\.\d+\.\d+$",
            r"^ARG OHMYZSH_COMMIT=[0-9a-f]{40}$",
            r"^ARG OHMYZSH_SHA256=[0-9a-f]{64}$",
            r"^ARG ZSH_AUTOSUGGESTIONS_VERSION=v?\d+\.\d+\.\d+$",
            r"^ARG ZSH_AUTOSUGGESTIONS_SHA256=[0-9a-f]{64}$",
            r"^ARG ZSH_SYNTAX_HIGHLIGHTING_VERSION=v?\d+\.\d+\.\d+$",
            r"^ARG ZSH_SYNTAX_HIGHLIGHTING_SHA256=[0-9a-f]{64}$",
            r"^ARG PLAYWRIGHT_VERSION=\d+\.\d+\.\d+$",
            r"^ARG CAC_AGENT_CACHE_BUST=0$",
        ):
            self.assertRegex(df, re.compile(arg, re.MULTILINE), f"missing pinned arg: {arg}")

        self.assertIn('https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/${uv_tgz}', df)
        self.assertGreaterEqual(df.count("sha256sum -c -"), 5)
        self.assertIn('npm install -g playwright@"${PLAYWRIGHT_VERSION}"', df)
        # Isolated multi-stage agent seeds & local seed-cache support (decoupled from base-system & cpp-base).
        self.assertIn("FROM scratch AS seed-cache", df)
        self.assertIn("AS claude-seed", df)
        self.assertIn("AS agy-seed", df)
        self.assertIn("AS codex-seed", df)
        self.assertIn("AS base-system", df)
        self.assertIn("AS cpp-base", df)
        self.assertIn("AS workstation-cpp", df)
        self.assertIn("AS workstation", df)
        self.assertIn("ARG CAC_CLAUDE_CACHE_BUST=0", df)
        self.assertIn("ARG CAC_CODEX_CACHE_BUST=0", df)
        self.assertIn("ARG CAC_AGY_CACHE_BUST=0", df)
        self.assertIn("--mount=type=bind,from=seed-cache,source=/,target=/seed-cache", df)
        self.assertIn("--mount=type=cache,", df)
        # Never declare custom ARG BUILD_PROXY (standard BuildKit HTTP_PROXY/HTTPS_PROXY exempts cache keys).
        self.assertNotIn("ARG BUILD_PROXY", df)
        self.assertLess(df.index("ARG CAC_AGENT_CACHE_BUST="), df.index("https://claude.ai/install.sh"))

        # Coding agents (Claude Code, Codex, agy) intentionally install latest.
        self.assertNotIn("ARG CLAUDE_CODE_VERSION=", df)
        self.assertNotIn("ARG CODEX_VERSION=", df)
        self.assertIn("npm install -g @openai/codex;", df)
        # Never single-file COPY --from=codex-seed /usr/local/bin/codex (dereferences symlink and breaks codex ESM layout).
        self.assertNotIn("COPY --from=codex-seed /usr/local/bin/codex", df)
        self.assertEqual(df.count("ln -sf ../lib/node_modules/@openai/codex/bin/codex.js /usr/local/bin/codex"), 2)
        self.assertGreaterEqual(df.count("codex --version"), 3)
        self.assertIn('https://claude.ai/install.sh -o "$TMP_CLAUDE_HOME/install.sh"', df)
        self.assertIn('CURL_HOME="$TMP_CLAUDE_HOME" timeout -k 10s 20m', df)
        self.assertIn('speed-time = 90', df)
        self.assertIn("'retry-all-errors'", df)
        self.assertIn('wait "$installer" ||', df)

        # Locale & font hygiene: keep zh_TW and fonts-noto-cjk, omit zh_CN and purge Playwright's fonts-wqy-zenhei.
        self.assertNotIn("zh_CN", df)
        self.assertIn("zh_TW", df)
        self.assertIn("apt-get purge -y fonts-wqy-zenhei;", df)
        self.assertIn("fc-cache -f;", df)
        ep = "\n".join(
            p.read_text(encoding="utf-8")
            for p in [ROOT / "docker/entrypoint.sh", *sorted((ROOT / "docker/entrypoint.d").glob("*.sh"))]
        )
        self.assertNotIn('"CN": "zh_CN.UTF-8"', ep)
        self.assertIn('"TW": "zh_TW.UTF-8"', ep)

        # Explicit image version metadata should come after heavy build layers and cac-check COPY so version bumps preserve cache.
        self.assertIn("ARG CAC_IMAGE_VERSION=dev", df)
        self.assertIn('LABEL org.opencontainers.image.version="${CAC_IMAGE_VERSION}"', df)
        self.assertIn("/etc/cac/image-version", df)
        self.assertLess(df.index("COPY docker/cac-check /usr/local/bin/cac-check"), df.index("ARG CAC_IMAGE_VERSION=dev"))

    def test_gateway_dockerfile_pins_and_verifies_singbox_checksums(self) -> None:
        df = (ROOT / "docker/Dockerfile.net").read_text(encoding="utf-8")
        self.assertRegex(df, re.compile(r"^ARG SINGBOX_VERSION=\d+\.\d+\.\d+$", re.MULTILINE))
        self.assertRegex(df, re.compile(r"^ARG SINGBOX_SHA256_AMD64=[0-9a-f]{64}$", re.MULTILINE))
        self.assertRegex(df, re.compile(r"^ARG SINGBOX_SHA256_ARM64=[0-9a-f]{64}$", re.MULTILINE))
        self.assertIn("sha256sum -c -", df)

    def test_cpp_dockerfile_pins_and_verifies_official_archives(self) -> None:
        df = (ROOT / "docker/Dockerfile").read_text(encoding="utf-8")
        cpp_section = df[df.index("AS cpp-base"):]
        for arg in (
            r"^ARG CMAKE_VERSION=4\.3\.5$",
            r"^ARG CMAKE_SHA256_AMD64=[0-9a-f]{64}$",
            r"^ARG CMAKE_SHA256_ARM64=[0-9a-f]{64}$",
            r"^ARG CONAN_VERSION=2\.32\.0$",
            r"^ARG CONAN_SHA256_AMD64=[0-9a-f]{64}$",
            r"^ARG CONAN_SHA256_ARM64=[0-9a-f]{64}$",
            r"^ARG NVIM_VERSION=0\.12\.7$",
            r"^ARG NVIM_SHA256_AMD64=[0-9a-f]{64}$",
            r"^ARG NVIM_SHA256_ARM64=[0-9a-f]{64}$",
        ):
            self.assertRegex(cpp_section, re.compile(arg, re.MULTILINE), f"missing pinned C++ arg: {arg}")
        self.assertGreaterEqual(cpp_section.count("sha256sum -c -"), 2)
        self.assertIn("/usr/local/bin/cac-cpp-check", cpp_section)
        # /usr/bin/perf wrapper from linux-tools-common fails inside containers (uname -r mismatch);
        # divert it to the installed 6.8.x perf binary alongside /usr/local/bin/perf.
        self.assertIn("dpkg-divert --local --rename --divert /usr/bin/perf.ubuntu-wrapper /usr/bin/perf", cpp_section)
        self.assertIn('ln -sf "$perf_bin" /usr/bin/perf', cpp_section)

    def test_dockerfile_curl_retries_and_ubuntu_persona_defaults(self) -> None:
        # All Dockerfile download helpers must use --retry-all-errors and --http1.1
        # so transient HTTP/2 SETTINGS frame errors (curl exit 16) do not abort CI releases.
        for rel in ("docker/Dockerfile", "docker/Dockerfile.net"):
            text = (ROOT / rel).read_text(encoding="utf-8")
            self.assertNotIn("curl --retry 3 --retry-delay 2", text, f"unhardened curl retry in {rel}")
            self.assertIn("--retry-all-errors", text, f"missing --retry-all-errors in {rel}")
            self.assertIn("--http1.1", text, f"missing --http1.1 in {rel}")
            self.assertNotIn("ARG BUILD_PROXY", text, f"custom ARG BUILD_PROXY poisons BuildKit cache in {rel}")

        # Base workstation image is Ubuntu 24.04; default persona must align to avoid
        # shell/Node vs native binary OS fingerprint divergence.
        df = (ROOT / "docker/Dockerfile").read_text(encoding="utf-8")
        compose = (ROOT / "docker/docker-compose.yml").read_text(encoding="utf-8")
        ep = "\n".join(
            p.read_text(encoding="utf-8")
            for p in [ROOT / "docker/entrypoint.sh", *sorted((ROOT / "docker/entrypoint.d").glob("*.sh"))]
        )
        self.assertIn('CAC_FAKE_DISTRO_ID="ubuntu"', df)
        self.assertIn('CAC_FAKE_DISTRO_VERSION="24.04"', df)
        self.assertIn("CAC_FAKE_DISTRO_ID: ${CAC_FAKE_DISTRO_ID:-ubuntu}", compose)
        self.assertIn("CAC_FAKE_DISTRO_VERSION: ${CAC_FAKE_DISTRO_VERSION:-24.04}", compose)
        self.assertIn('CAC_FAKE_DISTRO_ID="${CAC_FAKE_DISTRO_ID:-ubuntu}"', ep)
        self.assertIn('CAC_FAKE_DISTRO_VERSION="${CAC_FAKE_DISTRO_VERSION:-24.04}"', ep)

        # Entrypoint must export CAC_ENABLE_CPP and CMake/ccache defaults into runtime.env,
        # unset leaking host terminal env vars, and must not inject BUN_OPTIONS.
        self.assertIn("append_runtime_export CAC_ENABLE_CPP", ep)
        self.assertIn('export CMAKE_EXPORT_COMPILE_COMMANDS="${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}"', ep)
        self.assertIn('export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER:-ccache}"', ep)
        self.assertIn('export CMAKE_CXX_COMPILER_LAUNCHER="${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}"', ep)
        for leak_var in (
            "TERM_PROGRAM_VERSION",
            "LC_TERMINAL",
            "LC_TERMINAL_VERSION",
            "LC_CTYPE",
            "LC_NUMERIC",
            "LC_TIME",
            "LC_COLLATE",
            "LC_MONETARY",
            "LC_MESSAGES",
            "LC_PAPER",
            "LC_NAME",
            "LC_ADDRESS",
            "LC_TELEPHONE",
            "LC_MEASUREMENT",
            "LC_IDENTIFICATION",
            "ITERM_SESSION_ID",
            "ITERM_PROFILE",
            "GHOSTTY_RESOURCES_DIR",
            "WEZTERM_EXECUTABLE",
            "WEZTERM_PANE",
        ):
            self.assertIn(leak_var, ep, f"missing terminal/locale env unset: {leak_var}")
        # Both Dockerfile and runtime write_sshd_config must disable sshd AcceptEnv LANG LC_*
        # so SSH clients cannot leak host locale vars into the container.
        self.assertIn("AcceptEnv", df)
        self.assertIn("AcceptEnv", ep)
        self.assertNotIn("export BUN_OPTIONS=", ep)
        self.assertNotIn("append_runtime_export BUN_OPTIONS", ep)


if __name__ == "__main__":
    unittest.main()
