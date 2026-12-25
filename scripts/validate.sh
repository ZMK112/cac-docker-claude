#!/usr/bin/env bash
set -euo pipefail

suite="fast"
keep_workdir=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --suite)
      if [[ $# -lt 2 ]]; then
        printf 'error: --suite requires a value (fast|full)\n' >&2
        printf 'Usage: bash scripts/validate.sh [--suite fast|full]\n' >&2
        exit 1
      fi
      suite="$2"
      shift 2
      ;;
    --suite=*)
      suite="${1#--suite=}"
      shift
      ;;
    --keep-workdir)
      keep_workdir=1
      shift
      ;;
    -h|--help)
      printf 'Usage: bash scripts/validate.sh [--suite fast|full]\n'
      exit 0
      ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      exit 1
      ;;
  esac
done

case "$suite" in
  fast|full) ;;
  *)
    printf 'error: invalid --suite value: %s (expected fast or full)\n' "$suite" >&2
    printf 'Usage: bash scripts/validate.sh [--suite fast|full]\n' >&2
    exit 1
    ;;
esac

pass() { printf '[PASS] %s\n' "$1"; }

bash_syntax_files=(
  cac
  install.sh
  scripts/install-stable.sh
  scripts/install-lan.sh
  scripts/package-source.sh
  scripts/build-go-common.sh
  scripts/validate.sh
  scripts/lint.sh
  scripts/audit-image.sh
  scripts/release.sh
  scripts/integration-docker.sh
  scripts/setup-agy-permissions.sh
  cac-clip/scripts/build.sh
  cac-ebpf/scripts/build.sh
  cac-ebpf/scripts/gen-bpf.sh
  src/utils.sh
  src/cmd_self.sh
  src/cmd_docker_common.sh
  src/cmd_docker_env.sh
  src/cmd_docker_runtime_images.sh
  src/cmd_docker_runtime_compose.sh
  src/cmd_docker_runtime_ready.sh
  src/cmd_docker_runtime.sh
  src/cmd_docker_ports.sh
  src/cmd_docker_clip_install.sh
  src/cmd_docker_clip_daemon.sh
  src/cmd_docker_clip.sh
  src/cmd_docker_dind.sh
  src/cmd_docker_cpp.sh
  src/cmd_docker_migrate.sh
  src/cmd_docker_setup.sh
  src/cmd_docker_lifecycle.sh
  src/cmd_docker_net.sh
  src/cmd_docker_diag.sh
  src/cmd_docker.sh
  src/cmd_version.sh
  src/cmd_help.sh
  src/main.sh
  docker/entrypoint.sh
  docker/entrypoint.d/10_user_init.sh
  docker/entrypoint.d/20_runtime_env.sh
  docker/entrypoint.d/30_desktop_supervise.sh
  docker/net-entrypoint.sh
  docker/cac-check
  docker/cac-cpp-check
  tests/test_shell_modules.sh
  tests/shell/_common.sh
  tests/shell/01_config.sh
  tests/shell/02_lifecycle.sh
  tests/shell/03_mounts_runtime.sh
  tests/shell/04_migrate_install.sh
  tests/shell/05_clipboard.sh
)
for syntax_file in "${bash_syntax_files[@]}"; do
  if ! bash -n "$syntax_file"; then
    printf 'shell syntax check failed: %s\n' "$syntax_file" >&2
    exit 1
  fi
done
if ! sh -n docker/dind-entrypoint.sh; then
  printf 'shell syntax check failed: %s\n' "docker/dind-entrypoint.sh" >&2
  exit 1
fi
pass "shell-syntax"

python3 scripts/check-shell-vars.py --optional

python3 -m unittest discover -s tests -p 'test_*.py'
bash tests/test_shell_modules.sh
pass "modular-tests"

awk '
  /apt-get install -y --no-install-recommends/ { in_install=1 }
  in_install && /(^|[[:space:]])&&/ && !/apt-get install/ { in_install=0 }
  in_install && /(^|[[:space:]])bubblewrap([[:space:]\\]|$)/ { found=1 }
  in_install && !/\\[[:space:]]*$/ { in_install=0 }
  END { exit(found ? 0 : 1) }
' docker/Dockerfile
pass "dockerfile-bubblewrap"

for pkg in xvfb openbox xclip xsel dbus-x11 fonts-noto-cjk libnss3 libgbm1; do
  grep -Eq "(^|[[:space:]])${pkg}([[:space:]\\\\]|$)" docker/Dockerfile || {
    printf 'missing desktop/browser package in docker/Dockerfile: %s\n' "$pkg" >&2
    exit 1
  }
done
grep -q 'PLAYWRIGHT_BROWSERS_PATH=/ms-playwright' docker/Dockerfile
grep -q 'npm install -g playwright' docker/Dockerfile
grep -q 'playwright install chromium' docker/Dockerfile
grep -q 'npm install -g @openai/codex' docker/Dockerfile
grep -q 'https://antigravity.google/cli/install.sh' docker/Dockerfile
grep -q 'ARG GH_CLI_VERSION=' docker/Dockerfile
grep -q '/usr/local/bin/gh' docker/Dockerfile
pass "dockerfile-desktop"

./cac --help >/dev/null
./cac --version >/dev/null
./cac docker help >/dev/null
./cac docker help | grep -q "start      Start the container; no-op if already running"
./cac docker help | grep -q "restart    Restart and remount the current directory as /workspace"
./cac docker help | grep -q "net        Hot-restart, switch proxy, inspect, or view logs for the network gateway only"
./cac docker help | grep -q "dind       Manage optional isolated Docker-in-Docker sidecar"
./cac docker help | grep -q "cpp        Manage optional C++ development toolchain workstation image"
./cac docker help | grep -q "direct     Manage domain keywords that use direct DNS and direct route"
./cac docker help | grep -q "clip       Manage host/remote image & file clipboard sync"
./cac docker help | grep -q "update     Update from GitHub Release or internal Gitea (--lan) with rollback"
./cac docker help | grep -q "migrate    Migrate legacy/older config, layout, secrets, and containers"
./cac update --help >/dev/null
./cac migrate --help >/dev/null
./cac docker migrate --help >/dev/null
./cac clip help >/dev/null
./cac docker clip help >/dev/null
./cac docker direct help >/dev/null
./cac docker net help >/dev/null
./cac docker network help >/dev/null
./cac docker dind help >/dev/null
./cac docker cpp help >/dev/null
if ./cac env ls >/dev/null 2>&1; then
  printf 'local env command unexpectedly succeeded\n' >&2
  exit 1
fi
pass "docker-only-cli"

tmp_work="$(mktemp -d "${TMPDIR:-/tmp}/cac-validate.XXXXXX")"
cleanup_tmp_work() {
  if [[ "$keep_workdir" -eq 1 ]]; then
    printf '[INFO] Keeping validation workdir: %s\n' "$tmp_work" >&2
    return 0
  fi
  chmod -R u+rwX "$tmp_work" 2>/dev/null || true
  rm -rf "$tmp_work"
}
trap cleanup_tmp_work EXIT

# Direct CLI end-to-end
mkdir -p "${tmp_work}/direct/docker/lib"
cp docker/docker-compose.yml docker/docker-compose.no-ipv6-sysctls.yml "${tmp_work}/direct/docker/"
cp docker/lib/dotenv.py "${tmp_work}/direct/docker/lib/dotenv.py"
cat > "${tmp_work}/direct/docker/.env" <<'EOF'
PROXY_URI=socks5h://host.docker.internal:17890
CAC_PROXY_CONFIG_KIND=uri
CAC_CONTAINER_NAME=cac-direct-test-missing
CAC_DIRECT_DOMAIN_KEYWORDS=akamai-access.com,timeresearch
EOF
CAC_DOCKER_DIR="${tmp_work}/direct/docker" CAC_DOCKER_BUILD_LOCAL=0 ./cac docker direct add rockbund timeresearch >/dev/null
[[ "$(python3 docker/lib/dotenv.py "${tmp_work}/direct/docker/.env" get CAC_DIRECT_DOMAIN_KEYWORDS)" == "akamai-access.com,timeresearch,rockbund" ]]
CAC_DOCKER_DIR="${tmp_work}/direct/docker" CAC_DOCKER_BUILD_LOCAL=0 ./cac docker direct rm timeresearch >/dev/null
[[ "$(python3 docker/lib/dotenv.py "${tmp_work}/direct/docker/.env" get CAC_DIRECT_DOMAIN_KEYWORDS)" == "akamai-access.com,rockbund" ]]
CAC_DOCKER_DIR="${tmp_work}/direct/docker" CAC_DOCKER_BUILD_LOCAL=0 ./cac docker direct ls >"${tmp_work}/direct.out"
grep -q 'Direct DNS: .*127.0.0.11' "${tmp_work}/direct.out"
grep -q 'akamai-access.com' "${tmp_work}/direct.out"
grep -q 'rockbund' "${tmp_work}/direct.out"
pass "docker-direct-cli"

# SSH password migration
mkdir -p "${tmp_work}/ssh/lib"
cp docker/lib/dotenv.py "${tmp_work}/ssh/lib/dotenv.py"
(
  source src/utils.sh
  source src/cmd_docker_common.sh
  source src/cmd_docker_env.sh
  source src/cmd_docker_runtime.sh
  _dk_env_file="${tmp_work}/ssh/.env"
  printf 'CAC_ENABLE_SSH=1\nCAC_SSH_PASSWORD=cherny\n' > "$_dk_env_file"
  unset CAC_ENABLE_SSH CAC_SSH_PASSWORD
  _dk_prepare_ssh_password_env >/dev/null
  migrated="$(_dk_read_env CAC_SSH_PASSWORD)"
  [[ -n "$migrated" && "$migrated" != "cherny" ]]
  [[ "$CAC_SSH_PASSWORD" == "$migrated" ]]
)
pass "ssh-password-migration"

# Version normalization + upgrade zip unpacking
[[ "$(bash -c 'source ./cac; _normalize_release_version v0.1.30')" == "0.1.30" ]]
[[ "$(bash -c 'source ./cac; _normalize_release_version 0.1.30')" == "0.1.30" ]]
mkdir -p "${tmp_work}/zip/release-root"
printf '#!/usr/bin/env bash\nexit 0\n' > "${tmp_work}/zip/release-root/install.sh"
chmod +x "${tmp_work}/zip/release-root/install.sh"
(cd "${tmp_work}/zip" && zip -qr release.zip release-root)
upgrade_stdout="$(
  bash -c 'source ./src/utils.sh; source ./src/cmd_self.sh; _self_find_install_dir "$1" "$2"' \
    _ "${tmp_work}/zip/release.zip" "${tmp_work}/zip/unpacked" \
    2>"${tmp_work}/zip/stderr"
)"
[[ "$upgrade_stdout" == "${tmp_work}/zip/unpacked/release-root" ]]
grep -q "Unpacking release archive" "${tmp_work}/zip/stderr"
pass "upgrade-helpers"

# Installer self-contained ~/.cac layout, lossless rc update, and restricted-permission state migration
mkdir -p "${tmp_work}/home-path"
cat > "${tmp_work}/home-path/.zshrc" <<'EOF'
export KEEP_TOP=1


# >>> cac — Claude Code Cloak >>>
export PATH="$HOME/bin:$HOME/.cac/bin:$PATH"
alias claude="$HOME/.cac/bin/claude"
# <<< cac — Claude Code Cloak <<<

export KEEP_ME=1
EOF
HOME="${tmp_work}/home-path" SHELL="/bin/zsh" bash install.sh --yes >/dev/null
[[ ! -e "${tmp_work}/home-path/bin" ]]
[[ ! -e "${tmp_work}/home-path/.cac-dist" ]]
[[ -L "${tmp_work}/home-path/.cac/bin/cac" ]]
[[ -x "${tmp_work}/home-path/.cac/bin/cac" ]]
[[ ! -e "${tmp_work}/home-path/.cac/source/.github" ]]
[[ ! -e "${tmp_work}/home-path/.cac/source/tests" ]]
[[ -f "${tmp_work}/home-path/.cac/source/.dockerignore" ]]
if ! bash -lc "HOME='${tmp_work}/home-path'; source '${tmp_work}/home-path/.zshrc'; printf '%s\n' \"\$PATH\"" | tr ':' '\n' | grep -Fxq "${tmp_work}/home-path/.cac/bin"; then
  printf 'installer did not add ~/.cac/bin to shell PATH\n' >&2
  exit 1
fi
grep -q 'export PATH="$HOME/.cac/bin:$PATH"' "${tmp_work}/home-path/.zshrc"
grep -q 'export KEEP_TOP=1' "${tmp_work}/home-path/.zshrc"
grep -q 'export KEEP_ME=1' "${tmp_work}/home-path/.zshrc"
! grep -q 'alias claude=' "${tmp_work}/home-path/.zshrc"
# Preserve user's double blank lines outside the managed block and verify idempotency across reinstall.
python3 - "${tmp_work}/home-path/.zshrc" <<'PY'
import sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
assert "export KEEP_TOP=1\n\n\n" in text, "user blank lines were unexpectedly modified"
PY
cp "${tmp_work}/home-path/.zshrc" "${tmp_work}/home-path/.zshrc.first"
HOME="${tmp_work}/home-path" SHELL="/bin/zsh" bash install.sh --yes >/dev/null
cmp -s "${tmp_work}/home-path/.zshrc.first" "${tmp_work}/home-path/.zshrc"

mkdir -p "${tmp_work}/home-perms/.cac/docker/data/home/cherny/.claude/agents"
printf 'legacy agent data\n' > "${tmp_work}/home-perms/.cac/docker/data/home/cherny/.claude/agents/example.txt"
chmod 500 "${tmp_work}/home-perms/.cac/docker/data/home/cherny/.claude/agents"
chmod 500 "${tmp_work}/home-perms/.cac/docker/data/home/cherny/.claude"
HOME="${tmp_work}/home-perms" bash install.sh --yes >/dev/null
[[ -e "${tmp_work}/home-perms/.cac/docker/data/home/cherny/.claude/agents/example.txt" ]]
if find "${tmp_work}/home-perms/.cac" -maxdepth 1 -name '.docker-state.*' -print | grep -q .; then
  printf 'installer left temporary Docker state backups behind\n' >&2
  exit 1
fi
pass "installer"

if [[ "$suite" == "full" ]]; then
  command -v docker >/dev/null 2>&1 || { printf 'docker is required for --suite full\n' >&2; exit 1; }
  command -v ssh >/dev/null 2>&1 || { printf 'ssh is required for --suite full\n' >&2; exit 1; }
  command -v ssh-keygen >/dev/null 2>&1 || { printf 'ssh-keygen is required for --suite full\n' >&2; exit 1; }
  docker compose version >/dev/null
  pass "docker-client"
  bash scripts/integration-docker.sh
fi

printf '\nValidation summary\n'
printf '  suite:    %s\n' "$suite"
printf '  failures: 0\n'
