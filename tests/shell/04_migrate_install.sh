#!/usr/bin/env bash
# Installer, LAN installer, update/rollback fault injection, and cac migrate tests
# shellcheck disable=SC2034,SC2154  # shared fixtures & sourced src globals live in _common.sh
set -euo pipefail
_cac_test_suite_name="04_migrate_install"
# shellcheck source=./_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_common.sh"

# 11. install.sh keeps everything self-contained under ~/.cac, preserves docker/data inode, and keeps pre-existing legacy links working.
reinstall_home="$tmp_dir/reinstall-home"
mkdir -p "$reinstall_home"
HOME="$reinstall_home" bash "$repo_root/install.sh" --local --yes >/dev/null
[[ -L "$reinstall_home/.cac/bin/cac" ]]
[[ -x "$reinstall_home/.cac/bin/cac" ]]
[[ ! -e "$reinstall_home/bin" ]]
[[ ! -e "$reinstall_home/.cac-dist" ]]
HOME="$reinstall_home" "$reinstall_home/.cac/bin/cac" --version >/dev/null
mkdir -p "$reinstall_home/.cac/docker/data/home/cherny/.claude"
printf '{"ok":true}\n' > "$reinstall_home/.cac/docker/data/home/cherny/.claude.json"
python3 "$repo_root/docker/lib/dotenv.py" "$reinstall_home/.cac/docker/.env" set CAC_DATA "./data"
python3 "$repo_root/docker/lib/dotenv.py" "$reinstall_home/.cac/docker/.env" set CAC_FAKE_USER "cherny"
inode_before="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$reinstall_home/.cac/docker/data")"
HOME="$reinstall_home" bash "$repo_root/install.sh" --local --yes >"$tmp_dir/reinstall.out"
inode_after="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$reinstall_home/.cac/docker/data")"
[[ "$inode_before" == "$inode_after" ]]
grep -q "Existing Claude files will be preserved. Login status has not been checked." "$tmp_dir/reinstall.out"

# Pre-existing legacy ~/bin/cac and ~/.cac-dist stay updated when already present, and symlinked .zshrc is preserved.
legacy_home="$tmp_dir/legacy-home"
mkdir -p "$legacy_home/bin" "$legacy_home/.cac-dist" "$legacy_home/dotfiles"
printf 'export CUSTOM_DOTFILE=1\n' > "$legacy_home/dotfiles/.zshrc"
ln -s "$legacy_home/dotfiles/.zshrc" "$legacy_home/.zshrc"
ln -s /nonexistent/old-cac "$legacy_home/bin/cac"
HOME="$legacy_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --local --yes >/dev/null
[[ -L "$legacy_home/.zshrc" ]]
[[ -x "$legacy_home/.cac/bin/cac" ]]
[[ -x "$legacy_home/bin/cac" ]]
[[ -x "$legacy_home/.cac-dist/cac" ]]
grep -q 'export CUSTOM_DOTFILE=1' "$legacy_home/dotfiles/.zshrc"

# 17. install.sh respects $SHELL when both .bashrc and .zshrc exist (Linux bash vs macOS zsh).
rc_test_home="$tmp_dir/rc-shell-test"
mkdir -p "$rc_test_home"
touch "$rc_test_home/.bashrc" "$rc_test_home/.zshrc"
HOME="$rc_test_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
grep -q 'cac-docker-claude' "$rc_test_home/.bashrc"
! grep -q 'cac-docker-claude' "$rc_test_home/.zshrc"

# 20. scripts/install-lan.sh & cac update --lan enforce verified SSH/HTTPS sources, token origin isolation, and checksum/signature checks (G2).
bash "$repo_root/scripts/install-lan.sh" --help >/dev/null
lan_repo="$tmp_dir/lan-worktree-repo"
mkdir -p "$lan_repo"
copy_tree_for_test "$repo_root" "$lan_repo" --exclude '.git/' --exclude 'docker/.env' --exclude 'docker/data/' --exclude 'dist/' --exclude 'cac-clip/dist/' --exclude 'cac-ebpf/dist/'
git -C "$lan_repo" init -q
git -C "$lan_repo" config user.name test
git -C "$lan_repo" config user.email test@example.com
git -C "$lan_repo" add -A
git -C "$lan_repo" commit -q -m "snapshot"
lan_home="$tmp_dir/lan-install-home"
mkdir -p "$lan_home"
touch "$lan_home/.bashrc"
HOME="$lan_home" SHELL="/bin/bash" bash "$repo_root/scripts/install-lan.sh" --repo "$lan_repo" --ref HEAD --yes >/dev/null
[[ -x "$lan_home/.cac/bin/cac" ]]
[[ ! -e "$lan_home/bin" && ! -e "$lan_home/.cac-dist" ]]
HOME="$lan_home" "$lan_home/.cac/bin/cac" --version >/dev/null
# Verify git archive | tar -xO works cleanly across macOS bsdtar and Linux GNU tar.
# Drain tar output fully before taking the first line to avoid pipefail SIGPIPE flakes.
lan_pipe_body="$(git -C "$lan_repo" archive HEAD scripts/install-lan.sh | tar -xO)"
lan_pipe_head="${lan_pipe_body%%$'\n'*}"
[[ "$lan_pipe_head" == "#!/usr/bin/env bash" ]]

# Plaintext HTTP must be refused by both install-lan.sh and cac update --lan (with or without GITEA_TOKEN).
if HOME="$lan_home" GITEA_TOKEN="secret-tok" bash "$repo_root/scripts/install-lan.sh" --repo "http://192.0.2.173:3300/team/project" --yes >/dev/null 2>&1; then
  echo "expected install-lan.sh to reject plaintext http:// source" >&2
  exit 1
fi
if HOME="$lan_home" GITEA_TOKEN="secret-tok" "$lan_home/.cac/bin/cac" update --lan --repo "http://192.0.2.173:3300/team/project" --force >/dev/null 2>&1; then
  echo "expected cac update --lan to reject plaintext http:// source" >&2
  exit 1
fi

# Signed Git tag verification via --verify-pubkey: unsigned tag fails, signed tag succeeds.
lan_sign_dir="$tmp_dir/lan-signing"
mkdir -p "$lan_sign_dir"
ssh-keygen -q -t ed25519 -N '' -f "$lan_sign_dir/release_ed25519"
git -C "$lan_repo" tag v0.2.3-unsigned
if HOME="$lan_home" bash "$repo_root/scripts/install-lan.sh" --repo "$lan_repo" --ref v0.2.3-unsigned --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --yes >/dev/null 2>&1; then
  echo "expected unsigned git tag to fail --verify-pubkey" >&2
  exit 1
fi
git -C "$lan_repo" -c gpg.format=ssh -c "user.signingkey=$lan_sign_dir/release_ed25519.pub" \
  -c "gpg.ssh.program=ssh-keygen" tag -s -m "signed release" v0.2.3-signed
HOME="$lan_home" SHELL="/bin/bash" bash "$repo_root/scripts/install-lan.sh" \
  --repo "$lan_repo" --ref v0.2.3-signed --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --yes >/dev/null

# Package a signed fixed-version release artifact and test verified HTTPS (TLS cert check, cross-origin redirect block, signature tamper check, and valid HTTPS install/update).
lan_pkg_dir="$tmp_dir/lan-pkg"
OUT_DIR="$lan_pkg_dir" PKG_VERSION="v9.9.9" CAC_SIGNING_KEY="$lan_sign_dir/release_ed25519" \
  bash "$repo_root/scripts/package-source.sh" >/dev/null
[[ -s "$lan_pkg_dir/cac-docker-claude-source-v9.9.9.zip" ]]
[[ -s "$lan_pkg_dir/cac-docker-claude-source-v9.9.9.sha256" ]]
[[ -s "$lan_pkg_dir/cac-docker-claude-source-v9.9.9.zip.sig" ]]

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$lan_sign_dir/tls.key" -out "$lan_sign_dir/tls.crt" \
  -days 1 -subj "/CN=127.0.0.1" \
  -addext "subjectAltName=IP:127.0.0.1" >/dev/null 2>&1

https_port_file="$tmp_dir/https-ports.txt"
token_leak_file="$tmp_dir/token-leaked.txt"
python3 - "$lan_pkg_dir" "$lan_sign_dir/tls.crt" "$lan_sign_dir/tls.key" "$https_port_file" "$token_leak_file" <<'PY' &
import http.server, json, os, ssl, sys, threading

pkg_dir, cert_file, key_file, port_file, leak_file = sys.argv[1:6]
zip_name = "cac-docker-claude-source-v9.9.9.zip"
sha_name = "cac-docker-claude-source-v9.9.9.sha256"
sig_name = "cac-docker-claude-source-v9.9.9.zip.sig"

class EvilHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        if self.headers.get("Authorization"):
            open(leak_file, "w", encoding="utf-8").write(self.headers["Authorization"])
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"evil")

evil_srv = http.server.HTTPServer(("127.0.0.1", 0), EvilHandler)
evil_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
evil_ctx.load_cert_chain(cert_file, key_file)
evil_srv.socket = evil_ctx.wrap_socket(evil_srv.socket, server_side=True)
evil_port = evil_srv.server_address[1]
threading.Thread(target=evil_srv.serve_forever, daemon=True).start()

class GiteaHTTPSHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        if auth != "token gitea-https-secret":
            self.send_response(401)
            self.end_headers()
            return
        host_hdr = self.headers.get("Host", "")
        if self.path.startswith("/api/v1/repos/team/redirect-evil/"):
            self.send_response(302)
            self.send_header("Location", f"https://127.0.0.1:{evil_port}/steal")
            self.end_headers()
            return
        if self.path == "/api/v1/repos/team/project/releases/tags/v9.9.9":
            base = f"https://{host_hdr}/downloads"
            payload = {
                "tag_name": "v9.9.9",
                "assets": [
                    {"name": zip_name, "browser_download_url": f"{base}/{zip_name}"},
                    {"name": sha_name, "browser_download_url": f"{base}/{sha_name}"},
                    {"name": sig_name, "browser_download_url": f"{base}/{sig_name}"},
                ],
            }
            body = json.dumps(payload).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/downloads/"):
            fname = os.path.basename(self.path)
            fpath = os.path.join(pkg_dir, fname)
            if os.path.isfile(fpath):
                self.send_response(200)
                self.end_headers()
                with open(fpath, "rb") as fh:
                    self.wfile.write(fh.read())
                return
        self.send_response(404)
        self.end_headers()

srv = http.server.HTTPServer(("127.0.0.1", 0), GiteaHTTPSHandler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert_file, key_file)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(f"{srv.server_address[1]}\n")
srv.serve_forever()
PY
https_srv_pid=$!
trap 'kill "$https_srv_pid" 2>/dev/null || true; rm -rf "$tmp_dir"' EXIT
for _ in $(seq 1 30); do
  [[ -s "$https_port_file" ]] && break
  sleep 0.1
done
https_port="$(tr -d '[:space:]' < "$https_port_file")"
[[ -n "$https_port" ]]

https_home="$tmp_dir/lan-https-home"
mkdir -p "$https_home"
touch "$https_home/.bashrc"

# 20a. Untrusted TLS certificate (missing --ca-cert) stops installation.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 --yes >/dev/null 2>&1; then
  echo "expected untrusted TLS cert to stop install-lan.sh" >&2
  exit 1
fi

# 20b. Wrong token (401 auth failure) stops installation.
if HOME="$https_home" GITEA_TOKEN="wrong-token" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 --ca-cert "$lan_sign_dir/tls.crt" --yes >/dev/null 2>&1; then
  echo "expected 401 auth failure to stop install-lan.sh" >&2
  exit 1
fi

# 20c. Cross-origin redirect on authenticated request is blocked and NEVER leaks GITEA_TOKEN.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/redirect-evil" --ref v9.9.9 --ca-cert "$lan_sign_dir/tls.crt" --yes >/dev/null 2>&1; then
  echo "expected cross-origin redirect to stop install-lan.sh" >&2
  exit 1
fi
[[ ! -e "$token_leak_file" ]]

# 20d. Wrong signing public key (--verify-pubkey mismatch) stops installation.
ssh-keygen -q -t ed25519 -N '' -f "$lan_sign_dir/wrong_ed25519"
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/wrong_ed25519.pub" --yes >/dev/null 2>&1; then
  echo "expected mismatched --verify-pubkey to stop install-lan.sh" >&2
  exit 1
fi

# 20e. Wrong --sha256 stops installation.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --sha256 "0000000000000000000000000000000000000000000000000000000000000000" --yes >/dev/null 2>&1; then
  echo "expected mismatched --sha256 to stop install-lan.sh" >&2
  exit 1
fi

# 20f. Valid verified HTTPS + .sha256 + .sig signature succeeds for both install-lan.sh and cac update --lan!
HOME="$https_home" SHELL="/bin/bash" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --yes >/dev/null
[[ -x "$https_home/.cac/bin/cac" ]]
HOME="$https_home" SHELL="/bin/bash" GITEA_TOKEN="gitea-https-secret" "$https_home/.cac/bin/cac" update --lan \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --force >/dev/null

kill "$https_srv_pid" 2>/dev/null || true
wait "$https_srv_pid" 2>/dev/null || true

# 23. Top-level `cac update --lan` upgrades installed ~/.cac atomically, preserves docker state, and skips matching version tags.
update_home="$tmp_dir/update-lan-home"
mkdir -p "$update_home"
touch "$update_home/.bashrc"
HOME="$update_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
mkdir -p "$update_home/.cac/docker/data/home/cherny/.claude"
printf '{"keep":true}\n' > "$update_home/.cac/docker/data/home/cherny/.claude.json"
printf 'PROXY_URI=socks5h://host.docker.internal:7890\n' > "$update_home/.cac/docker/.env"
HOME="$update_home" "$update_home/.cac/bin/cac" update --help >/dev/null
# Matching version ref skips without network access when --force is not set.
skip_out="$(HOME="$update_home" "$update_home/.cac/bin/cac" update --lan --ref "v${CAC_VERSION}" 2>&1)"
grep -q "Already up to date" <<<"$skip_out"
# Updating from local git repo via --lan replaces source cleanly and preserves .env & data.
update_out="$(HOME="$update_home" SHELL="/bin/bash" "$update_home/.cac/bin/cac" update --lan --repo "$lan_repo" --ref HEAD 2>&1)"
grep -q "Upgraded" <<<"$update_out"
grep -q "cac docker restart" <<<"$update_out"
[[ -f "$update_home/.cac/docker/.env" ]]
[[ -f "$update_home/.cac/docker/data/home/cherny/.claude.json" ]]
[[ ! -e "$update_home/bin" && ! -e "$update_home/.cac-dist" ]]

# 26. Upgrade & rollback fault-injection tests: backup failure, mid-install failure with cac-clip rollback, and restore failure preservation (G3).
(
  g3_home="$tmp_dir/g3-home"
  mkdir -p "$g3_home"
  touch "$g3_home/.bashrc"
  HOME="$g3_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
  mkdir -p "$g3_home/.cac/docker/data/home/cherny"
  printf 'KEEP_ENV=1\n' > "$g3_home/.cac/docker/.env"
  printf '{"session":"ok"}\n' > "$g3_home/.cac/docker/data/home/cherny/.claude.json"
  cat > "$g3_home/.cac/bin/cac-clip" <<'CLIP_OLD'
#!/usr/bin/env bash
if [[ "${1:-}" == "version" && "${2:-}" == "--short" ]]; then
  echo "0.2.2-old"
  exit 0
fi
exit 0
CLIP_OLD
  chmod 0755 "$g3_home/.cac/bin/cac-clip"
  printf '# sentinel-old-source\n' >> "$g3_home/.cac/source/src/main.sh"

  # 26a. Backup failure must abort BEFORE running install.sh.
  if HOME="$g3_home" SHELL="/bin/bash" CAC_TEST_FAIL_BACKUP=1 \
    "$g3_home/.cac/bin/cac" update --lan --repo "$lan_repo" --ref HEAD --force >/dev/null 2>&1; then
    echo "expected backup failure to abort upgrade" >&2
    exit 1
  fi
  grep -q '# sentinel-old-source' "$g3_home/.cac/source/src/main.sh"
  [[ "$("$g3_home/.cac/bin/cac-clip" version --short)" == "0.2.2-old" ]]

  # 26b. Mid-install failure (after modifying ~/.cac/source and replacing cac-clip) rolls back cac, cac-clip, source, .env, and data cleanly.
  bad_repo="$tmp_dir/g3-bad-repo"
  mkdir -p "$bad_repo"
  copy_tree_for_test "$lan_repo" "$bad_repo" --exclude '.git/'
  cat > "$bad_repo/install.sh" <<'BAD_INSTALL'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$HOME/.cac/source/src" "$HOME/.cac/bin"
printf '# partially-corrupted-source\n' > "$HOME/.cac/source/src/main.sh"
cat > "$HOME/.cac/bin/cac-clip" <<'NEW_CLIP'
#!/usr/bin/env bash
echo "9.9.9-mixed"
NEW_CLIP
chmod 0755 "$HOME/.cac/bin/cac-clip"
exit 1
BAD_INSTALL
  chmod +x "$bad_repo/install.sh"
  git -C "$bad_repo" init -q
  git -C "$bad_repo" config user.name test
  git -C "$bad_repo" config user.email test@example.com
  git -C "$bad_repo" add -A
  git -C "$bad_repo" commit -q -m "broken install midway"

  if HOME="$g3_home" SHELL="/bin/bash" \
    "$g3_home/.cac/bin/cac" update --lan --repo "$bad_repo" --ref HEAD --force >/dev/null 2>&1; then
    echo "expected mid-install failure to return non-zero" >&2
    exit 1
  fi
  grep -q '# sentinel-old-source' "$g3_home/.cac/source/src/main.sh"
  [[ "$("$g3_home/.cac/bin/cac-clip" version --short)" == "0.2.2-old" ]]
  [[ "$(cat "$g3_home/.cac/docker/.env")" == "KEEP_ENV=1" ]]
  [[ -f "$g3_home/.cac/docker/data/home/cherny/.claude.json" ]]
  HOME="$g3_home" "$g3_home/.cac/bin/cac" docker help >/dev/null

  # 26c. Restore failure must NOT delete backup_dir and must report its exact path.
  restore_fail_out="$tmp_dir/g3-restore-fail.err"
  if HOME="$g3_home" SHELL="/bin/bash" CAC_TEST_FAIL_RESTORE=1 \
    "$g3_home/.cac/bin/cac" update --lan --repo "$bad_repo" --ref HEAD --force >"$restore_fail_out" 2>&1; then
    echo "expected restore failure to return non-zero" >&2
    exit 1
  fi
  ! grep -q "previous install was restored" "$restore_fail_out"
  preserved_path="$(sed -n 's/.*backup preserved at: //p' "$restore_fail_out" | tail -n1 | tr -d '\r')"
  [[ -n "$preserved_path" && -d "$preserved_path" && -f "$preserved_path/backup-complete" ]]
  rm -rf "$preserved_path"
)

# 31. cac migrate — legacy v0.1.x / v0.2.x audit, dry-run immutability, backup, migration, idempotency, safety & stack inspect.
(
  unset CAC_DATA CAC_SSH_PASSWORD CAC_DOCKER_BUILD_LOCAL CAC_SINGBOX_CONFIG_B64 CAC_DIND_MODE CAC_ENABLE_DIND CAC_DOCKER_DIR
  _dk_is_legacy_default_dind_image_ref "ghcr.io/zmk112/cac-docker-claude-dind:v0.2.15" "privileged"
  ! _dk_is_legacy_default_dind_image_ref "${CAC_DIND_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" "privileged"
  _dk_is_legacy_default_dind_image_ref "ghcr.io/ZMK112/cac-docker-claude-dind-rootless:v0.2.15" "rootless"
  ! _dk_is_legacy_default_dind_image_ref "${CAC_DIND_ROOTLESS_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" "rootless"

  # 31a. Full v0.1.x legacy host layout + .env + mounts + /root/.cac-env migration (dry-run -> apply -> idempotent re-run).
  m_home="$tmp_dir/migrate-home"
  m_extra="$tmp_dir/migrate-extra-mount"
  mkdir -p "$m_home/bin" "$m_extra"
  cat > "$m_home/.zshrc" <<'EOF'
export USER_LINE=1
# >>> cac — Claude Code Cloak >>>
export PATH="$HOME/bin:$HOME/.cac/bin:$PATH"
alias claude="$HOME/.cac/bin/claude"
# <<< cac — Claude Code Cloak <<<
export USER_TAIL=1
EOF
  HOME="$m_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --yes >/dev/null
  # Re-inject legacy artifacts to simulate an old v0.1.x machine upgraded in-place.
  cat > "$m_home/.zshrc" <<'EOF'
export USER_LINE=1
# >>> cac — Claude Code Cloak >>>
export PATH="$HOME/bin:$HOME/.cac/bin:$PATH"
alias claude="$HOME/.cac/bin/claude"
# <<< cac — Claude Code Cloak <<<
export USER_TAIL=1
EOF
  mkdir -p "$m_home/.cac-dist/docker/data/home/cherny/.claude" "$m_home/.cac-dist/docker/data/root/.claude"
  printf 'preserve-me\n' > "$m_home/.cac-dist/docker/data/home/cherny/.claude/session.txt"
  printf 'legacy-root-claude\n' > "$m_home/.cac-dist/docker/data/root/.claude/old.txt"
  printf 'export STALE=1\n' > "$m_home/.cac-dist/docker/data/root/.cac-env"
  ln -s /home/cherny/.claude "$m_home/.cac-dist/docker/data/root/.cac"
  cat > "$m_home/.cac-dist/docker/.env" <<EOF
PROXY_URI=socks5h://host.docker.internal:7890
CAC_DOCKER_IMAGE=ghcr.io/zmk112/claude-docker:v0.1.28
CAC_NET_IMAGE=ghcr.io/zmk112/claude-docker-net:v0.1.30
CAC_DIND_IMAGE=ghcr.io/zmk112/cac-docker-claude-dind:v0.2.15
CAC_DIND_CLIENT_IMAGE=ghcr.io/zmk112/cac-docker-claude-dind-client:v0.2.15
CAC_SSH_PASSWORD=cherny
CAC_DIND_MODE=privileged
DEPLOY_MODE=macvlan
MACVLAN_SUBNET=10.0.0.0/24
CAC_DOCKER_PROXY_NAME=boris-docker-proxy
CAC_WORKSPACE_HOST=/old/workspace
EOF
  chmod 0644 "$m_home/.cac-dist/docker/.env"
  printf '[{"host_path":"%s","container_path":"/mnt/extra","mode":"rw"}]\n' "$m_extra" > "$m_home/.cac/source/docker/mounts.json"
  ln -s "$m_home/.cac-dist/cac" "$m_home/bin/cac"

  # Dry-run must list planned actions and make ZERO changes.
  env_hash_before="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.cac-dist/docker/.env")"
  rc_hash_before="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.zshrc")"
  dry_out="$(HOME="$m_home" SHELL="/bin/zsh" "$m_home/.cac/bin/cac" migrate --dry-run --no-restart --lan 2>&1)"
  grep -q '\[update\]' <<<"$dry_out"
  grep -q '\[layout\]' <<<"$dry_out"
  grep -q '\[shell\]' <<<"$dry_out"
  grep -q '\[env\]' <<<"$dry_out"
  grep -q '\[security\]' <<<"$dry_out"
  grep -q '\[secrets\]' <<<"$dry_out"
  grep -q '\[mounts\]' <<<"$dry_out"
  grep -q 'Dry run complete' <<<"$dry_out"
  [[ "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.cac-dist/docker/.env")" == "$env_hash_before" ]]
  [[ "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.zshrc")" == "$rc_hash_before" ]]
  [[ -d "$m_home/.cac-dist" ]]
  [[ -L "$m_home/bin/cac" ]]
  [[ ! -e "$m_home/.cac/source/docker/.env" ]]
  [[ ! -e "$m_home/.cac/source/docker/.secrets" ]]
  [[ ! -e "$m_home/.cac/source/docker/docker-compose.mounts.yml" ]]
  [[ ! -e "$m_home/.cac/backups" ]]

  # Real migration (--no-restart --yes) applies all host/config/secrets/mounts/data migrations with backup.
  mig_out="$(HOME="$m_home" SHELL="/bin/zsh" "$m_home/.cac/bin/cac" migrate --yes --no-restart --no-cleanup 2>&1)"
  grep -q 'Migration complete' <<<"$mig_out"
  [[ ! -e "$m_home/.cac-dist" ]]
  [[ ! -e "$m_home/bin/cac" ]]
  [[ -f "$m_home/.cac/docker/.env" ]]
  [[ "$(python3 -c 'import os,stat,sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):04o}")' "$m_home/.cac/docker/.env")" == "0600" ]]
  [[ -f "$m_home/.cac/docker/data/home/cherny/.claude/session.txt" ]]
  [[ "$(cat "$m_home/.cac/docker/data/home/cherny/.claude/session.txt")" == "preserve-me" ]]
  [[ -f "$m_home/.cac/docker/data/root/.claude/old.txt" ]]
  [[ ! -e "$m_home/.cac/docker/data/root/.cac-env" ]]
  [[ ! -L "$m_home/.cac/docker/data/root/.cac" ]]
  grep -q '# >>> cac-docker-claude >>>' "$m_home/.zshrc"
  ! grep -q 'alias claude=' "$m_home/.zshrc"
  grep -q 'USER_LINE=1' "$m_home/.zshrc"
  grep -q 'USER_TAIL=1' "$m_home/.zshrc"

  dotenv_py="$m_home/.cac/docker/lib/dotenv.py"
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DOCKER_IMAGE)" == "${CAC_DOCKER_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_NET_IMAGE)" == "${CAC_NET_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIND_IMAGE)" == "${CAC_DIND_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_DIND_CLIENT_IMAGE
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_CPP_DIND_CLIENT_IMAGE
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_NET_CONTAINER_NAME)" == "boris-net" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_LAN_SUBNET)" == "192.168.188.0/24" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_PROXY_CONFIG_KIND)" == "uri" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIRECT_DOMAIN_KEYWORDS)" == "" ]]
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has DEPLOY_MODE
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has MACVLAN_SUBNET
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_DOCKER_PROXY_NAME
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_WORKSPACE_HOST
  migrated_pw="$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_SSH_PASSWORD)"
  [[ -n "$migrated_pw" && "$migrated_pw" != "cherny" ]]
  if [[ "$(uname -s)" == "Linux" ]]; then
    [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIND_MODE)" == "rootless" ]]
  fi
  [[ -f "$m_home/.cac/docker/.secrets/net.env" && -f "$m_home/.cac/docker/.secrets/cac.env" ]]
  [[ "$(python3 -c 'import os,stat,sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):04o}")' "$m_home/.cac/docker/.secrets/cac.env")" == "0600" ]]
  [[ -f "$m_home/.cac/docker/docker-compose.mounts.yml" ]]
  grep -q '/mnt/extra' "$m_home/.cac/docker/docker-compose.mounts.yml"

  # Backup directory exists with 0700 and preserves original pre-migration .env.
  backup_dirs=("$m_home/.cac/backups"/migrate-*)
  [[ "${#backup_dirs[@]}" -eq 1 && -d "${backup_dirs[0]}" ]]
  [[ "$(python3 -c 'import os,stat,sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):04o}")' "${backup_dirs[0]}")" == "0700" ]]
  grep -q 'claude-docker:v0.1.28' "${backup_dirs[0]}/.env"

  # Re-running migrate is strictly idempotent and creates no extra backup.
  second_out="$(HOME="$m_home" SHELL="/bin/zsh" "$m_home/.cac/bin/cac" migrate --yes --no-restart --no-cleanup 2>&1)"
  grep -q 'Everything is already up to date' <<<"$second_out"
  backup_dirs_after=("$m_home/.cac/backups"/migrate-*)
  [[ "${#backup_dirs_after[@]}" -eq 1 ]]

  # 31b. Custom pinned image preserved, ~/.cac-dist data collision preserved, non-symlink ~/bin/cac untouched.
  c_home="$tmp_dir/migrate-safety"
  mkdir -p "$c_home/bin"
  HOME="$c_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --yes >/dev/null
  mkdir -p "$c_home/.cac/docker/data" "$c_home/.cac-dist/docker/data"
  printf 'custom-script\n' > "$c_home/bin/cac"
  cat > "$c_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5h://host.docker.internal:7890
CAC_DOCKER_IMAGE=registry.corp.internal/my-cac:2026.01
CAC_SSH_PASSWORD=already-strong-secret
EOF
  chmod 0600 "$c_home/.cac/docker/.env"
  safe_out="$(HOME="$c_home" SHELL="/bin/zsh" "$c_home/.cac/bin/cac" migrate --yes --no-restart --no-cleanup 2>&1)"
  [[ "$(python3 "$c_home/.cac/docker/lib/dotenv.py" "$c_home/.cac/docker/.env" get CAC_DOCKER_IMAGE)" == "registry.corp.internal/my-cac:2026.01" ]]
  [[ -d "$c_home/.cac-dist/docker/data" ]]
  [[ -f "$c_home/bin/cac" ]]
  grep -q 'preserved to prevent data loss' <<<"$safe_out"
  grep -q 'non-symlink ~/bin/cac' <<<"$safe_out"

  # 31c. _dk_migrate_inspect_stack handles Docker's empty '[]' inspect output, legacy single-container, and clean modern stack.
  (
    _dk_host_docker() {
      if [[ "$1" == "inspect" ]]; then
        printf '[]\n'
        return 1
      fi
      return 1
    }
    _dk_image_platform() { printf '\n'; }
    ins_none="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/amd64)"
    grep -q '^EXISTS=0$' <<<"$ins_none"

    _dk_host_docker() {
      if [[ "$1" == "inspect" && "$2" == "boris-main" ]]; then
        cat <<'JSON'
[{"Image":"sha256:oldmain","State":{"Status":"running"},"HostConfig":{"Devices":[{"PathOnHost":"/dev/net/tun"}],"SecurityOpt":["seccomp:unconfined"],"CapAdd":["NET_ADMIN"]},"Config":{"Env":[]},"Mounts":[{"Destination":"/workspace","Source":"/tmp/ws1"}],"NetworkSettings":{"Networks":{"bridge":{}}}}]
JSON
      elif [[ "$1" == "inspect" ]]; then
        printf '[]\n'
        return 1
      elif [[ "$1" == "image" && "$2" == "inspect" ]]; then
        printf 'sha256:newimg\n'
      else
        return 1
      fi
    }
    _dk_image_platform() { printf 'linux/arm64\n'; }
    ins_legacy="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 privileged main:v2 net:v2 dind:v2 linux/arm64)"
    grep -q '^EXISTS=1$' <<<"$ins_legacy"
    grep -q '^MAIN_WORKSPACE=/tmp/ws1$' <<<"$ins_legacy"
    grep -q 'legacy single-container v0.1.x' <<<"$ins_legacy"
    grep -q 'systempaths=unconfined' <<<"$ins_legacy"
    grep -q 'SYS_PTRACE' <<<"$ins_legacy"
    grep -q 'gateway container missing' <<<"$ins_legacy"
    grep -q 'isolated DinD sidecar' <<<"$ins_legacy"

    _clean_docker_fixture() {
      if [[ "$1" == "inspect" && "$2" == "boris-main" ]]; then
        cat <<'JSON'
[{"Image":"sha256:maincur","State":{"Status":"running"},"HostConfig":{"Devices":[],"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"CapAdd":["NET_ADMIN","SYS_ADMIN","SYS_PTRACE"]},"Config":{"Env":["DOCKER_HOST=unix:///run/cac-dind/docker.sock"]},"Mounts":[{"Destination":"/workspace","Source":"/tmp/ws1"},{"Destination":"/var/lib/cac-root/data","Source":"/s/root"},{"Destination":"/run/cac-secrets/cac.env","Source":"/s/cac.env"},{"Destination":"/run/cac-dind","Source":"v"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{}}}}]
JSON
      elif [[ "$1" == "inspect" && "$2" == "boris-net" ]]; then
        cat <<'JSON'
[{"Image":"sha256:netcur","State":{"Status":"running"},"Config":{"Env":["CAC_ENABLE_DIND=1"]},"Mounts":[{"Destination":"/run/cac-secrets/net.env","Source":"/s/net.env"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{},"docker_cac_wan":{},"docker_cac_dind_lan":{}}}}]
JSON
      elif [[ "$1" == "inspect" && "$2" == "boris-dind" ]]; then
        cat <<'JSON'
[{"Image":"sha256:dindcur","State":{"Status":"running"},"HostConfig":{"Privileged":false,"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"Devices":[{"PathOnHost":"/dev/fuse"},{"PathOnHost":"/dev/net/tun"}]}}]
JSON
      elif [[ "$1" == "image" && "$2" == "inspect" ]]; then
        case "$5" in
          main:v2) printf 'sha256:maincur\n' ;;
          net:v2)  printf 'sha256:netcur\n' ;;
          dind:v2) printf 'sha256:dindcur\n' ;;
        esac
      else
        return 1
      fi
    }
    _dk_host_docker() { _clean_docker_fixture "$@"; }
    ins_clean="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/arm64)"
    grep -q '^EXISTS=1$' <<<"$ins_clean"
    ! grep -q '^REASON=' <<<"$ins_clean"

    # Engines may consume the option and return only the effective path lists.
    _dk_host_docker() {
      _clean_docker_fixture "$@" | sed 's/,"systempaths=unconfined"\]/],"MaskedPaths":[],"ReadonlyPaths":'"$readonly_paths"'/'
    }
    readonly_paths='[]'
    ins_clean="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/arm64)"
    [[ "$ins_clean" == *"EXISTS=1"* && "$ins_clean" != *"REASON="* ]]
    for readonly_paths in 'null' '["restricted"]'; do
      ins_restricted="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/arm64)"
      [[ "$ins_restricted" == *"workstation missing security_opt"* ]]
      [[ "$ins_restricted" == *"rootless DinD sidecar missing security_opt"* ]]
    done

    # Legacy /root or /root/.cac-auth.secret mount on boris-main must trigger recreate (Item 1).
    _dk_host_docker() {
      if [[ "$1" == "inspect" && "$2" == "boris-main" ]]; then
        cat <<'JSON'
[{"Image":"sha256:maincur","State":{"Status":"running"},"HostConfig":{"Devices":[],"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"CapAdd":["NET_ADMIN","SYS_ADMIN","SYS_PTRACE"]},"Config":{"Env":["DOCKER_HOST=unix:///run/cac-dind/docker.sock"]},"Mounts":[{"Destination":"/workspace","Source":"/tmp/ws1"},{"Destination":"/root","Source":"/s/root"},{"Destination":"/root/.cac-auth.secret","Source":"/s/cac.env"},{"Destination":"/run/cac-dind","Source":"v"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{}}}}]
JSON
      elif [[ "$1" == "inspect" && "$2" == "boris-net" ]]; then
        cat <<'JSON'
[{"Image":"sha256:netcur","State":{"Status":"running"},"Config":{"Env":["CAC_ENABLE_DIND=1"]},"Mounts":[{"Destination":"/run/cac-secrets/net.env","Source":"/s/net.env"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{},"docker_cac_wan":{},"docker_cac_dind_lan":{}}}}]
JSON
      elif [[ "$1" == "inspect" && "$2" == "boris-dind" ]]; then
        cat <<'JSON'
[{"Image":"sha256:dindcur","State":{"Status":"running"},"HostConfig":{"Privileged":false,"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"Devices":[{"PathOnHost":"/dev/fuse"},{"PathOnHost":"/dev/net/tun"}]}}]
JSON
      elif [[ "$1" == "image" && "$2" == "inspect" ]]; then
        case "$5" in
          main:v2) printf 'sha256:maincur\n' ;;
          net:v2)  printf 'sha256:netcur\n' ;;
          dind:v2) printf 'sha256:dindcur\n' ;;
        esac
      else
        return 1
      fi
    }
    ins_old_root="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/arm64)"
    grep -q '/run/cac-secrets/cac.env' <<<"$ins_old_root"
    grep -q 'legacy /root' <<<"$ins_old_root"
  )

  # 31d. _dk_migrate_cleanup_conflicting_networks removes only orphaned foreign subnet-colliding networks.
  (
    rm_log="$tmp_dir/net-rm.log"
    : > "$rm_log"
    _dk_host_docker() {
      if [[ "$1" == "network" && "$2" == "ls" ]]; then
        printf 'claude-docker_cac_lan\ndocker_cac_lan\nbusy_cac_lan\nother_bridge\n'
      elif [[ "$1" == "network" && "$2" == "inspect" ]]; then
        case "$3" in
          claude-docker_cac_lan)
            printf '[{"Labels":{"com.docker.compose.project":"claude-docker"},"Containers":{},"IPAM":{"Config":[{"Subnet":"192.168.188.0/24"}]}}]\n' ;;
          docker_cac_lan)
            printf '[{"Labels":{"com.docker.compose.project":"docker"},"Containers":{},"IPAM":{"Config":[{"Subnet":"192.168.188.0/24"}]}}]\n' ;;
          busy_cac_lan)
            printf '[{"Labels":{"com.docker.compose.project":"old"},"Containers":{"cid1":{}},"IPAM":{"Config":[{"Subnet":"192.168.188.0/24"}]}}]\n' ;;
        esac
      elif [[ "$1" == "network" && "$2" == "rm" ]]; then
        printf '%s\n' "$3" >> "$rm_log"
      fi
    }
    _dk_migrate_cleanup_conflicting_networks "192.168.188.0/24" "192.168.189.0/24" "/tmp/src/docker" >/dev/null
    [[ "$(cat "$rm_log")" == "claude-docker_cac_lan" ]]
  )

  # 31e. Ubuntu 24.04+ AppArmor userns restriction detection in install.sh & cac migrate --dry-run.
  (
    aa_one="$tmp_dir/aa_userns_1"
    aa_zero="$tmp_dir/aa_userns_0"
    printf '1\n' > "$aa_one"
    printf '0\n' > "$aa_zero"

    aa_home="$tmp_dir/aa-install-home"
    mkdir -p "$aa_home"
    inst_warn="$(HOME="$aa_home" SHELL="/bin/bash" CAC_INSTALL_HOST_OS=Linux CAC_APPARMOR_USERNS_SYSCTL_PATH="$aa_one" bash "$repo_root/install.sh" --yes 2>&1)"
    grep -q 'kernel.apparmor_restrict_unprivileged_userns = 1' <<<"$inst_warn"
    grep -q '/etc/sysctl.d/99-cac-userns.conf' <<<"$inst_warn"
    grep -q 'sudo sysctl -p' <<<"$inst_warn"

    inst_clean="$(HOME="$aa_home" SHELL="/bin/bash" CAC_INSTALL_HOST_OS=Linux CAC_APPARMOR_USERNS_SYSCTL_PATH="$aa_zero" bash "$repo_root/install.sh" --yes 2>&1)"
    ! grep -q 'kernel.apparmor_restrict_unprivileged_userns = 1' <<<"$inst_clean"

    if [[ "$(uname -s)" == "Linux" ]]; then
      mig_aa="$(HOME="$m_home" SHELL="/bin/zsh" CAC_APPARMOR_USERNS_SYSCTL_PATH="$aa_one" "$m_home/.cac/bin/cac" migrate --dry-run --no-restart 2>&1)"
      grep -q 'rootless DinD' <<<"$mig_aa"
      grep -q 'agy auto mode' <<<"$mig_aa"
      grep -q '99-cac-userns.conf' <<<"$mig_aa"
    fi
  )
)

# 37. v0.2.26 Audit #01: Reinstall, legacy migration, upgrade, and rollback preserve custom CAC_DATA (both sync_tree.py and rsync paths).
(
  set -euo pipefail
  audit01_root="$tmp_dir/audit01"
  mkdir -p "$audit01_root"

  # Build a lightweight rsync shim when host lacks rsync so BOTH branches in install.sh & cmd_self.sh are exercised.
  rsync_shim_bin="$audit01_root/rsync-bin"
  rsync_args_log="$audit01_root/rsync-args.log"
  mkdir -p "$rsync_shim_bin"
  if command -v rsync >/dev/null 2>&1; then
    cat > "$rsync_shim_bin/rsync" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$rsync_args_log"
exec "$(command -v rsync)" "\$@"
EOF
  else
    cat > "$rsync_shim_bin/rsync" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "$rsync_args_log"
py_args=()
src=""
dst=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -a) shift ;;
    --delete) py_args+=(--delete); shift ;;
    --exclude=*)
      val="\${1#--exclude=}"
      val="\${val#/}"
      val="\${val%/}"
      if [[ "\$val" == *"*"* || "\$val" == ".DS_Store" || "\$val" == "__pycache__" ]]; then
        py_args+=(--exclude-name "\$val")
      else
        py_args+=(--exclude-path "\$val")
      fi
      shift
      ;;
    --exclude)
      val="\${2#/}"
      val="\${val%/}"
      if [[ "\$val" == *"*"* || "\$val" == ".DS_Store" || "\$val" == "__pycache__" ]]; then
        py_args+=(--exclude-name "\$val")
      else
        py_args+=(--exclude-path "\$val")
      fi
      shift 2
      ;;
    --filter=*) shift ;;
    --filter) shift 2 ;;
    *)
      if [[ -z "\$src" ]]; then
        src="\${1%/}"
      else
        dst="\${1%/}"
      fi
      shift
      ;;
  esac
done
exec python3 "$repo_root/docker/lib/sync_tree.py" "\${py_args[@]}" "\$src" "\$dst"
EOF
  fi
  chmod +x "$rsync_shim_bin/rsync"

  # Prepare a PATH without rsync so we also explicitly test the Python sync_tree.py branch even on hosts with rsync.
  py_only_bin="$audit01_root/py-only-bin"
  mkdir -p "$py_only_bin"
  for tool_name in bash sh python3 mkdir cp mv rm ln chmod cat grep sed awk tr head tail find mktemp dirname basename uname id readlink touch sleep date cmp; do
    tool_path="$(command -v "$tool_name" 2>/dev/null || true)"
    [[ -n "$tool_path" ]] && ln -sfn "$tool_path" "$py_only_bin/$tool_name"
  done

  stat_ino() {
    python3 -c 'import os,sys; print(os.lstat(sys.argv[1]).st_ino)' "$1"
  }

  for sync_mode in py rsync; do
    run_path="$PATH"
    if [[ "$sync_mode" == "py" ]]; then
      run_path="$py_only_bin"
    else
      : > "$rsync_args_log"
      run_path="$rsync_shim_bin:$PATH"
    fi

    # 37a. Custom relative CAC_DATA + default data: reinstall, upgrade success, and upgrade rollback keep files and inodes intact.
    h_rel="$audit01_root/home-rel-${sync_mode}"
    mkdir -p "$h_rel"
    PATH="$run_path" HOME="$h_rel" bash "$repo_root/install.sh" --yes >/dev/null
    mkdir -p "$h_rel/.cac/docker/state-local/home" "$h_rel/.cac/docker/data/home"
    printf 'rel-custom-%s\n' "$sync_mode" > "$h_rel/.cac/docker/state-local/home/marker.txt"
    printf 'rel-default-%s\n' "$sync_mode" > "$h_rel/.cac/docker/data/home/marker.txt"
    python3 "$repo_root/docker/lib/dotenv.py" "$h_rel/.cac/docker/.env" set CAC_DATA "./state-local"
    ino_custom_0="$(stat_ino "$h_rel/.cac/docker/state-local")"
    ino_default_0="$(stat_ino "$h_rel/.cac/docker/data")"

    PATH="$run_path" HOME="$h_rel" bash "$repo_root/install.sh" --yes >/dev/null
    [[ "$(stat_ino "$h_rel/.cac/docker/state-local")" == "$ino_custom_0" ]]
    [[ "$(stat_ino "$h_rel/.cac/docker/data")" == "$ino_default_0" ]]
    [[ "$(cat "$h_rel/.cac/docker/state-local/home/marker.txt")" == "rel-custom-${sync_mode}" ]]
    [[ "$(cat "$h_rel/.cac/docker/data/home/marker.txt")" == "rel-default-${sync_mode}" ]]
    if [[ "$sync_mode" == "rsync" ]]; then
      grep -q -- '--exclude=/docker/state-local' "$rsync_args_log"
    fi

    # Upgrade success preserves custom directory and inode.
    PATH="$run_path" HOME="$h_rel" bash -euo pipefail -c "
      export CAC_ROOT=\"$h_rel/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      _self_cmd_upgrade \"$repo_root\" >/dev/null
    "
    [[ "$(stat_ino "$h_rel/.cac/docker/state-local")" == "$ino_custom_0" ]]
    [[ "$(cat "$h_rel/.cac/docker/state-local/home/marker.txt")" == "rel-custom-${sync_mode}" ]]

    # Upgrade rollback (broken incoming install.sh) restores previous install and keeps custom CAC_DATA & inode intact.
    bad_src="$audit01_root/bad-src-${sync_mode}"
    python3 "$repo_root/docker/lib/sync_tree.py" --exclude-path .git --exclude-path tests "$repo_root" "$bad_src"
    printf '\nexit 42\n' >> "$bad_src/install.sh"
    if PATH="$run_path" HOME="$h_rel" bash -euo pipefail -c "
      export CAC_ROOT=\"$h_rel/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      _self_cmd_upgrade \"$bad_src\" >/dev/null 2>&1
    "; then
      exit 1
    fi
    [[ "$(stat_ino "$h_rel/.cac/docker/state-local")" == "$ino_custom_0" ]]
    [[ "$(cat "$h_rel/.cac/docker/state-local/home/marker.txt")" == "rel-custom-${sync_mode}" ]]
    [[ "$(cat "$h_rel/.cac/docker/data/home/marker.txt")" == "rel-default-${sync_mode}" ]]

    # 37b. Absolute in-tree CAC_DATA, in-tree symlink to external target, and external CAC_DATA.
    h_abs="$audit01_root/home-abs-${sync_mode}"
    ext_target="$audit01_root/ext-target-${sync_mode}"
    ext_only="$audit01_root/ext-only-${sync_mode}"
    mkdir -p "$h_abs" "$ext_target/home" "$ext_only/home"
    printf 'ext-link-data\n' > "$ext_target/home/link.txt"
    printf 'ext-only-data\n' > "$ext_only/home/only.txt"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null

    abs_custom="$h_abs/.cac/source/docker/abs-state"
    mkdir -p "$abs_custom/home"
    printf 'abs-ok\n' > "$abs_custom/home/a.txt"
    python3 "$repo_root/docker/lib/dotenv.py" "$h_abs/.cac/docker/.env" set CAC_DATA "$abs_custom"
    ino_abs="$(stat_ino "$abs_custom")"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null
    [[ "$(stat_ino "$abs_custom")" == "$ino_abs" ]]
    [[ "$(cat "$abs_custom/home/a.txt")" == "abs-ok" ]]

    # In-tree symlink preserved as symlink, external target intact.
    ln -s "$ext_target" "$h_abs/.cac/docker/link-state"
    python3 "$repo_root/docker/lib/dotenv.py" "$h_abs/.cac/docker/.env" set CAC_DATA "./link-state"
    ino_link="$(stat_ino "$h_abs/.cac/docker/link-state")"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null
    [[ -L "$h_abs/.cac/docker/link-state" ]]
    [[ "$(stat_ino "$h_abs/.cac/docker/link-state")" == "$ino_link" ]]
    [[ "$(cat "$ext_target/home/link.txt")" == "ext-link-data" ]]

    # External path stays untouched in place.
    python3 "$repo_root/docker/lib/dotenv.py" "$h_abs/.cac/docker/.env" set CAC_DATA "$ext_only"
    ino_ext="$(stat_ino "$ext_only")"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null
    [[ "$(stat_ino "$ext_only")" == "$ino_ext" ]]
    [[ "$(cat "$ext_only/home/only.txt")" == "ext-only-data" ]]
  done

  # 37c. Legacy non-symlink ~/.cac/docker with custom CAC_DATA migrates custom directory cleanly into ~/.cac/source/docker.
  h_mig="$audit01_root/home-legacy-mig"
  mkdir -p "$h_mig/.cac/docker/custom-mig/home" "$h_mig/.cac/docker/data/home"
  printf 'mig-custom\n' > "$h_mig/.cac/docker/custom-mig/home/m.txt"
  printf 'mig-default\n' > "$h_mig/.cac/docker/data/home/d.txt"
  python3 "$repo_root/docker/lib/dotenv.py" "$h_mig/.cac/docker/.env" set CAC_DATA "./custom-mig"
  HOME="$h_mig" bash "$repo_root/install.sh" --yes >/dev/null
  [[ -L "$h_mig/.cac/docker" ]]
  [[ "$(cat "$h_mig/.cac/docker/custom-mig/home/m.txt")" == "mig-custom" ]]
  [[ "$(cat "$h_mig/.cac/docker/data/home/d.txt")" == "mig-default" ]]

  # 37d. Conflicting CAC_DATA (managed source path ./lib) aborts reinstall before deleting anything.
  h_bad="$audit01_root/home-conflict"
  mkdir -p "$h_bad"
  HOME="$h_bad" bash "$repo_root/install.sh" --yes >/dev/null
  printf 'keep-extra\n' > "$h_bad/.cac/source/unmanaged-sentinel.txt"
  python3 "$repo_root/docker/lib/dotenv.py" "$h_bad/.cac/docker/.env" set CAC_DATA "./lib"
  if HOME="$h_bad" bash "$repo_root/install.sh" --yes >/dev/null 2>&1; then
    exit 1
  fi
  [[ -f "$h_bad/.cac/source/unmanaged-sentinel.txt" ]]
)

# 38. v0.2.26 Audit #02: cac migrate works when config is already complete, detects standalone CAC_CPP_IMAGE update, and plans recreate for running C++ container.
(
  set -euo pipefail
  m02_home="$tmp_dir/audit02-home"
  m02_bin="$tmp_dir/audit02-bin"
  m02_ws="$tmp_dir/audit02-ws"
  mkdir -p "$m02_home" "$m02_bin" "$m02_ws"
  HOME="$m02_home" bash "$repo_root/install.sh" --yes >/dev/null

  cat > "$m02_bin/docker" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  info) exit 0 ;;
  ps) exit 0 ;;
  image)
    if [[ "${2:-}" == "inspect" ]]; then
      echo "Error response from daemon: No such image: ${4:-}" >&2
      exit 1
    fi
    exit 0
    ;;
  inspect)
    if [[ "${MIGRATE_MOCK_RUNNING:-0}" == "1" ]]; then
      target="${2:-}"
      case "$target" in
        boris-main)
          printf '[{"State":{"Status":"running","Running":true},"Image":"sha256:cppold","Config":{"Image":"ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.25","Env":["CAC_PROXY_GATEWAY=192.168.188.2"]},"HostConfig":{"NetworkMode":"cac_lan","SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"]},"Mounts":[{"Destination":"/workspace","Source":"%s"}]}]\n' "${MIGRATE_MOCK_WS:-/tmp}"
          exit 0
          ;;
        boris-net)
          printf '[{"State":{"Status":"running","Running":true},"Image":"sha256:netcur","Config":{"Image":"ghcr.io/zmk112/cac-docker-claude-net:%s"},"HostConfig":{"NetworkMode":"cac_wan"}}]\n' "${MIGRATE_MOCK_TAG:-v0.2.27}"
          exit 0
          ;;
      esac
    fi
    echo "Error: No such object" >&2
    exit 1
    ;;
  compose)
    if [[ "${2:-}" == "version" ]]; then echo "Docker Compose version v2.33.0"; exit 0; fi
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$m02_bin/docker"

  cat > "$m02_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
CAC_ENABLE_DIND=0
EOF

  # Populate all current defaults first.
  PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --yes --no-restart >/dev/null

  # Now config is fully up to date (no obsolete keys, no missing defaults): all three commands must exit 0.
  out_dry="$(PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run 2>&1)"
  printf '%s\n' "$out_dry" | grep -q "no migration needed"
  PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run --no-restart >/dev/null
  PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --yes --no-restart >/dev/null

  # Setting only CAC_CPP_IMAGE to previous release must list only that single update.
  python3 "$repo_root/docker/lib/dotenv.py" "$m02_home/.cac/docker/.env" set CAC_CPP_IMAGE "ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.25"
  out_cpp_only="$(PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run 2>&1)"
  printf '%s\n' "$out_cpp_only" | grep -q "Migration Plan (1 item)"
  printf '%s\n' "$out_cpp_only" | grep -q "Migrate CAC_CPP_IMAGE: ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.25"

  # With CAC_ENABLE_CPP=1 and a running container on old C++ image, dry-run must plan container recreation.
  python3 "$repo_root/docker/lib/dotenv.py" "$m02_home/.cac/docker/.env" set CAC_ENABLE_CPP "1"
  out_cpp_run="$(MIGRATE_MOCK_RUNNING=1 MIGRATE_MOCK_WS="$m02_ws" MIGRATE_MOCK_TAG="$CAC_DOCKER_IMAGE_TAG" PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run --workspace "$m02_ws" 2>&1)"
  printf '%s\n' "$out_cpp_run" | grep -q "Migrate CAC_CPP_IMAGE:"
  printf '%s\n' "$out_cpp_run" | grep -qE "Container upgrade needed|Recreate running/existing stack"
)

# 45. cac migrate regression: assume_yes (no unbound yes_all), custom CAC_DATA in ~/.cac-dist,
#     ambient CAC_ENABLE_CPP isolation, and resilient post-migration cleanup query.
(
  set -euo pipefail
  m45_home="$tmp_dir/migrate45-home"
  m45_ws="$tmp_dir/migrate45-ws"
  mkdir -p "$m45_home" "$m45_ws"
  HOME="$m45_home" bash "$repo_root/install.sh" --yes >/dev/null

  # (a) Legacy ~/.cac-dist/docker with custom CAC_DATA is detected in audit and migrated cleanly.
  mkdir -p "$m45_home/.cac-dist/docker/custom-dist-state/home/cherny/.claude"
  printf 'dist-login-token\n' > "$m45_home/.cac-dist/docker/custom-dist-state/home/cherny/.claude/token"
  cat > "$m45_home/.cac-dist/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./custom-dist-state
CAC_ENABLE_DIND=1
CAC_ENABLE_CPP=0
EOF
  # Even if target docker dir already has a .env (e.g. from partial reinstall), audit must still
  # detect the missing custom-dist-state directory instead of deleting ~/.cac-dist blindly.
  cat > "$m45_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./custom-dist-state
CAC_ENABLE_DIND=1
CAC_DIND_MODE=rootless
CAC_ENABLE_CPP=0
CAC_DOCKER_BUILD_LOCAL=0
EOF
  chmod 0600 "$m45_home/.cac/docker/.env"

  dry_dist_out="$(
    unset CAC_DATA CAC_SSH_PASSWORD CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE
    HOME="$m45_home" CAC_ENABLE_CPP=1 CAC_DOCKER_DIR="" bash -euo pipefail -c "
      export CAC_ROOT=\"$m45_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_ports.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_migrate.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_migrate_docker_available() { return 1; }
      _dk_cmd_migrate --dry-run --no-restart
    "
  )"
  grep -q "Migrate legacy ~/.cac-dist/docker/custom-dist-state into " <<<"$dry_dist_out"

  # (b) Full non-interactive migrate with DinD recreate: must pass CAC_NONINTERACTIVE=1 (no unbound yes_all),
  #     ignore ambient CAC_ENABLE_CPP=1 / CAC_DIND_MODE=privileged, migrate custom-dist-state, and survive failing post-migrate cleanup query.
  preflight_log="$tmp_dir/migrate45-preflight.log"
  ws_img_log="$tmp_dir/migrate45-ws-img.log"
  : > "$preflight_log"
  : > "$ws_img_log"

  run_m45_out="$(
    unset CAC_DATA CAC_SSH_PASSWORD CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE
    HOME="$m45_home" CAC_ENABLE_CPP=1 CAC_DIND_MODE=privileged CAC_DOCKER_DIR="" CAC_WORKSPACE_HOST="$m45_ws" bash -euo pipefail -c "
      export CAC_ROOT=\"$m45_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_ports.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_migrate.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_migrate_docker_available() { return 0; }
      _dk_migrate_inspect_stack() {
        printf '%s\n' \"\$6\" > \"$ws_img_log\"
        printf 'EXISTS=1\nMAIN_STATE=running\nNET_STATE=running\nDIND_STATE=running\nMAIN_WORKSPACE=%s\nREASON=workstation container is running an older image\n' \"$m45_ws\"
      }
      _dk_migrate_find_legacy_sidecars() { return 0; }
      _dk_prepare_pinned_runtime_image() { return 0; }
      _dk_dind_preflight_rootless_host() {
        printf 'NONINTERACTIVE=%s MODE=%s\n' \"\${CAC_NONINTERACTIVE:-unset}\" \"\${1:-}\" > \"$preflight_log\"
        return 0
      }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      _dk_clip_autostart_if_supported() { return 0; }
      _dk_compose() { return 0; }
      _dk_wait_runtime_ready() { return 0; }
      _dk_prepare_host_ports() { return 0; }
      _dk_migrate_cleanup_conflicting_networks() { return 0; }
      _dk_host_docker() { return 1; }
      _dk_project_image_cleanup_candidates() { return 1; }
      _dk_cmd_migrate --yes --no-check --workspace \"$m45_ws\"
    "
  )"
  grep -q "Migration complete" <<<"$run_m45_out"
  grep -q "Could not query local Docker images for post-migration cleanup summary" <<<"$run_m45_out"
  [[ "$(cat "$preflight_log")" == "NONINTERACTIVE=1 MODE=rootless" ]]
  # Ambient CAC_ENABLE_CPP=1 must NOT override .env CAC_ENABLE_CPP=0 during migration inspection.
  grep -q "cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" "$ws_img_log"
  if grep -q "cac-docker-claude-cpp" "$ws_img_log"; then exit 1; fi
  # Custom CAC_DATA from ~/.cac-dist/docker was migrated and legacy dir cleaned up.
  [[ "$(cat "$m45_home/.cac/docker/custom-dist-state/home/cherny/.claude/token")" == "dist-login-token" ]]
  [[ ! -e "$m45_home/.cac-dist" ]]
)

# 51. Deep audit regressions: wait_with_progress exit codes, seed-cache Dockerfile safety,
#     install-stable reuse sig check, mount blocklist/rollback/rm, localhost SSH bind,
#     registry/tag propagation, custom SSH container port, secrets dir fallback,
#     net-entrypoint /etc/hosts, harden_workspace_mount :ro, cac-check hostname, setup-agy bare path, install.sh interactive default.
(
  d51="$tmp_dir/audit51"
  mkdir -p "$d51/docker/lib" "$d51/mockbin" "$d51/bare"
  cp "$repo_root/docker/lib/dotenv.py" "$d51/docker/lib/dotenv.py"
  cp "$repo_root/docker/lib/mounts.py" "$d51/docker/lib/mounts.py"

  # 51a (#1). _wait_with_progress / wait_with_progress propagate non-zero child exit codes.
  rc_utils=0
  bash -euo pipefail -c "
    source '$repo_root/src/utils.sh'
    (exit 42) &
    _wait_with_progress 'failing-job' \"\$!\"
  " >/dev/null 2>&1 || rc_utils=$?
  [[ "$rc_utils" -eq 42 ]]

  rc_inst=0
  bash -euo pipefail -c "
    eval \"\$(awk '/^green\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^yellow\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^red\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^cyan\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^wait_with_progress\\(\\)/,/^}/' '$repo_root/install.sh')\"
    (exit 19) &
    wait_with_progress 'inst-job' \"\$!\"
  " >/dev/null 2>&1 || rc_inst=$?
  [[ "$rc_inst" -eq 19 ]]

  rc_stab=0
  bash -euo pipefail -c "
    log() { :; }
    eval \"\$(awk '/^wait_with_progress\\(\\)/,/^}/' '$repo_root/scripts/install-stable.sh')\"
    (exit 23) &
    wait_with_progress 'stab-job' \"\$!\"
  " >/dev/null 2>&1 || rc_stab=$?
  [[ "$rc_stab" -eq 23 ]]

  # 51b (#2). Dockerfile seed reuse stages never execute untrusted cached binaries.
  ! grep -Eq 'timeout 5 .*/cac-(claude|agy)-seed/' "$repo_root/docker/Dockerfile"

  # 51c (#3). install-stable.sh verifies SSH signature before reusing existing cac-clip.
  awk '/Reusing existing/,/return 0/' "$repo_root/scripts/install-stable.sh" | grep -q 'existing'
  grep -B6 'Reusing existing' "$repo_root/scripts/install-stable.sh" | grep -q 'verify_ssh_signature "\$existing_clip"'

  # 51d (#4). Host mount blocklist blocks /root, /var, /var/lib/docker; // targets rejected; mount rm uses readonly init.
  bash -euo pipefail -c "
    export CAC_ROOT='$repo_root'
    source '$repo_root/src/utils.sh'
    source '$repo_root/src/cmd_docker_common.sh'
    ! _dk_validate_host_path mount /root CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /var CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /var/lib/docker CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /root/subdir CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /var/lib/docker/volumes CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_mount_target_normalize '//etc' >/dev/null 2>&1
    ! _dk_mount_target_normalize '//mnt/data' >/dev/null 2>&1
    [[ \"\$(_dk_mount_target_normalize '/mnt/data/')\" == '/mnt/data' ]]
  "
  # mount rm must work even when mounts.json contains a rejected entry (no self-lockout).
  printf '[{"host_path": "/var/lib/docker", "container_path": "//etc", "mode": "rw"}]\n' > "$d51/docker/mounts.json"
  touch "$d51/docker/.env" "$d51/docker/docker-compose.yml"
  CAC_DOCKER_DIR="$d51/docker" CAC_NONINTERACTIVE=1 bash -euo pipefail -c "
    export CAC_ROOT='$repo_root'
    source '$repo_root/src/utils.sh'
    source '$repo_root/src/cmd_docker_common.sh'
    source '$repo_root/src/cmd_docker_env.sh'
    source '$repo_root/src/cmd_docker_runtime.sh'
    source '$repo_root/src/cmd_docker.sh'
    _dk_container_state() { echo missing; }
    _dk_prompt_yes_no() { return 0; }
    _dk_cmd_mount rm '//etc' >/dev/null
    [[ ! -f '$d51/docker/mounts.json' ]]
  "

  # 51e (#5, #12, #13, #14). Registry/tag propagation to cpp/dind, custom SSH container port, secrets dir from .env, localhost SSH bind.
  cat > "$d51/docker/.env" <<EOF
CAC_IMAGE_REGISTRY=gitea.lan/org
CAC_DOCKER_IMAGE_TAG=v9.8.7
CAC_DOCKER_SECRETS_DIR=$d51/custom-secrets
CAC_SSH_CONTAINER_PORT=2200
CAC_HOST_SSH_BIND=localhost
CAC_HOST_SSH_PORT=2229
EOF
  cat > "$d51/mockbin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == "inspect" ]]; then
  cat <<'JSON'
[{"State":{"Running":true,"Status":"running"},"NetworkSettings":{"Ports":{"2200/tcp":[{"HostIp":"127.0.0.1","HostPort":"2229"}]}}}]
JSON
  exit 0
fi
if [[ "$1" == "compose" ]]; then
  printf 'BIND=%s\n' "${CAC_HOST_SSH_BIND:-unset}"
  exit 0
fi
exit 0
MOCK
  chmod 0755 "$d51/mockbin/docker"
  PATH="$d51/mockbin:$PATH" CAC_DOCKER_DIR="$d51/docker" bash -euo pipefail -c "
    unset CAC_IMAGE_REGISTRY CAC_DOCKER_IMAGE_TAG CAC_DOCKER_SECRETS_DIR CAC_SSH_CONTAINER_PORT CAC_HOST_SSH_BIND CAC_HOST_SSH_PORT CAC_NET_CONTAINER_NAME CAC_ENABLE_CPP CAC_ENABLE_DIND
    export CAC_ROOT='$repo_root'
    source '$repo_root/src/utils.sh'
    source '$repo_root/src/cmd_docker_common.sh'
    source '$repo_root/src/cmd_docker_env.sh'
    source '$repo_root/src/cmd_docker_runtime.sh'
    source '$repo_root/src/cmd_docker_dind.sh'
    source '$repo_root/src/cmd_docker_cpp.sh'
    _dk_init_readonly >/dev/null 2>&1
    [[ \"\$(_dk_default_cpp_image_ref)\" == 'gitea.lan/org/cac-docker-claude-cpp:v9.8.7' ]]
    [[ \"\$(_dk_default_dind_image_ref privileged)\" == 'gitea.lan/org/cac-docker-claude-dind:v9.8.7' ]]
    [[ \"\$(_dk_default_dind_image_ref rootless)\" == 'gitea.lan/org/cac-docker-claude-dind-rootless:v9.8.7' ]]
    [[ \"\$(_dk_resolved_cpp_image_ref)\" == 'gitea.lan/org/cac-docker-claude-cpp:v9.8.7' ]]
    [[ \"\$(_dk_resolved_dind_image_ref rootless)\" == 'gitea.lan/org/cac-docker-claude-dind-rootless:v9.8.7' ]]
    [[ \"\$(_dk_secrets_dir)\" == '$d51/custom-secrets' ]]
    _dk_gateway_publishes_ssh_port localhost 2229
    out=\"\$(_dk_compose config 2>/dev/null)\"
    [[ \"\$out\" == 'BIND=127.0.0.1' ]]
  "

  # 51f (#6). net-entrypoint.sh pin_named_route never writes external proxy domains to /etc/hosts.
  ! awk '/^pin_named_route\(\)/,/^}/' "$repo_root/docker/net-entrypoint.sh" | grep -q '/etc/hosts'
  grep -q 'strip_pinned_proxy_hosts' "$repo_root/docker/net-entrypoint.sh"

  # 51g (#21, #27, #28). validate.sh bubblewrap awk block termination, setup-agy bare relative --config, install.sh NONINTERACTIVE=0 default.
  ! awk '
    /apt-get install -y --no-install-recommends/ { in_install=1 }
    in_install && /(^|[[:space:]])&&/ && !/apt-get install/ { in_install=0 }
    in_install && /(^|[[:space:]])bubblewrap([[:space:]\\]|$)/ { found=1 }
    in_install && !/\\[[:space:]]*$/ { in_install=0 }
    END { exit(found ? 0 : 1) }
  ' <<'FAKE_DF'
RUN apt-get install -y --no-install-recommends curl
# bubblewrap mentioned only in a comment later
FAKE_DF
  (cd "$d51/bare" && bash "$repo_root/scripts/setup-agy-permissions.sh" --config bare-settings.json --no-backup >/dev/null 2>&1 && [[ -f "$d51/bare/bare-settings.json" ]])
  grep -q '^NONINTERACTIVE=0$' "$repo_root/install.sh"
  grep -q -- '--yes) NONINTERACTIVE=1;' "$repo_root/install.sh"

  # 51h (#23, #24). harden_workspace_mount preserves ro/noexec/etc. on remount; cac-check check_hostname fails on empty outputs.
  grep -q 'PRESERVE_VFS_FLAGS = ("ro",' "$repo_root/docker/entrypoint.d/10_user_init.sh"
  grep -q 'remount_opts="remount,bind,\${mount_flags:-nosuid,nodev}"' "$repo_root/docker/entrypoint.d/10_user_init.sh"
  cat > "$d51/mockbin/hostname" <<'MOCK'
#!/usr/bin/env bash
exit 1
MOCK
  chmod 0755 "$d51/mockbin/hostname"
  hn_out=""
  hn_rc=0
  hn_out="$(PATH="$d51/mockbin:$PATH" CAC_HOSTNAME="boris-expected" bash -euo pipefail -c "
    eval \"\$(awk '/^check_hostname\\(\\)/,/^}/' '$repo_root/docker/cac-check')\"
    check_hostname
  " 2>&1)" || hn_rc=$?
  [[ "$hn_rc" -ne 0 && "$hn_out" == *"actual=<empty>"* ]]
)
