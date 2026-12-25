# shellcheck shell=bash
# shellcheck disable=SC2154
# Stage 10: user/profile home validation, auth secrets, SSH setup, UID/GID relocation, and mount/trace hardening.

validate_profile_home_path() {
  local candidate="${1:-}" base_root="${2:-/home}"
  local rel="" seg="" cur=""
  if [[ -z "$candidate" ]]; then
    echo "Invalid CAC_FAKE_HOME: empty path" >&2
    return 1
  fi
  case "$candidate" in
    *$'\n'*|*$'\r'*|*$'\t'*|*" "*)
      echo "Invalid CAC_FAKE_HOME (whitespace/control characters not allowed): ${candidate}" >&2
      return 1
      ;;
  esac
  base_root="${base_root%/}"
  [[ -n "$base_root" ]] || base_root="/home"
  if [[ "$candidate" == "$base_root" || "$candidate" == "${base_root}/" || "$candidate" != "${base_root}/"* ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): must be a subdirectory under ${base_root}/" >&2
    return 1
  fi
  if [[ "$candidate" == *"//"* || "$candidate" == */ ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): must be a normalized path without trailing or duplicate slashes" >&2
    return 1
  fi
  rel="${candidate#"${base_root}/"}"
  if [[ -z "$rel" ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): missing user directory component" >&2
    return 1
  fi
  cur="$base_root"
  if [[ -L "$cur" ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): base directory ${base_root} must not be a symlink" >&2
    return 1
  fi
  local IFS='/'
  local -a parts=()
  local base_dev="" base_mnt="" cur_dev="" cur_mnt=""
  if [[ -d "$base_root" ]]; then
    base_dev="$(stat -c '%d' "$base_root" 2>/dev/null || true)"
    base_mnt="$(stat -c '%m' "$base_root" 2>/dev/null || true)"
  fi
  read -r -a parts <<<"$rel"
  for seg in "${parts[@]}"; do
    if [[ -z "$seg" || "$seg" == "." || "$seg" == ".." || ! "$seg" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "Invalid CAC_FAKE_HOME (${candidate}): disallowed path component '${seg}'" >&2
      return 1
    fi
    cur="${cur}/${seg}"
    if [[ -L "$cur" ]]; then
      echo "Invalid CAC_FAKE_HOME (${candidate}): symlink component not allowed at ${cur}" >&2
      return 1
    fi
    if [[ -e "$cur" ]]; then
      if [[ ! -d "$cur" ]]; then
        echo "Invalid CAC_FAKE_HOME (${candidate}): non-directory path component at ${cur}" >&2
        return 1
      fi
      if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$cur" 2>/dev/null; then
        echo "Invalid CAC_FAKE_HOME (${candidate}): refuses separate mountpoint at ${cur}" >&2
        return 1
      fi
      if [[ -n "$base_dev" ]]; then
        cur_dev="$(stat -c '%d' "$cur" 2>/dev/null || true)"
        if [[ -n "$cur_dev" && "$base_dev" != "$cur_dev" ]]; then
          echo "Invalid CAC_FAKE_HOME (${candidate}): refuses separate mountpoint on different device than ${base_root} at ${cur}" >&2
          return 1
        fi
      fi
      if [[ -n "$base_mnt" ]]; then
        cur_mnt="$(stat -c '%m' "$cur" 2>/dev/null || true)"
        if [[ -n "$cur_mnt" && "$base_mnt" != "$cur_mnt" ]]; then
          echo "Invalid CAC_FAKE_HOME (${candidate}): refuses separate mountpoint than ${base_root} at ${cur}" >&2
          return 1
        fi
      fi
    fi
  done
  return 0
}

read_auth_secret_key() {
  local key="$1"
  [[ -r "$CAC_AUTH_SECRET_FILE" && -f "$CAC_AUTH_SECRET_FILE" ]] || return 0
  python3 - "$CAC_AUTH_SECRET_FILE" "$key" <<'PY' 2>/dev/null || true
import sys

path, target_key = sys.argv[1], sys.argv[2]
ESCAPE_MAP = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "$": "$"}

def unquote(raw_val: str) -> str:
    val = raw_val.lstrip()
    if not val:
        return ""
    if val.startswith("#") and raw_val[:1].isspace():
        return ""
    if val[0] == "'":
        end = val.find("'", 1)
        if end != -1:
            return val[1:end]
        return val
    if val[0] == '"':
        out, i = [], 1
        while i < len(val):
            ch = val[i]
            if ch == '"':
                return "".join(out)
            if ch == "\\" and i + 1 < len(val):
                nxt = val[i + 1]
                out.append(ESCAPE_MAP.get(nxt, nxt))
                i += 2
                continue
            out.append(ch)
            i += 1
        return "".join(out)
    for idx, ch in enumerate(val):
        if ch == "#" and idx > 0 and val[idx - 1].isspace():
            return val[:idx].rstrip()
    return val.rstrip()

result = {}
with open(path, "r", encoding="utf-8") as fh:
    for line in fh:
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("export ") and "=" in s[7:]:
            s = s[7:].lstrip()
        if "=" not in s:
            continue
        k, v = s.split("=", 1)
        result[k.strip()] = unquote(v)

if target_key in result:
    sys.stdout.write(result[target_key])
PY
}

ensure_profile_home_root() {
  if [[ "$PROFILE_HOME" == /home/* ]]; then
    validate_profile_home_path "$PROFILE_HOME" "/home" || return 1
  elif [[ -L "$PROFILE_HOME" ]]; then
    echo "Invalid PROFILE_HOME (${PROFILE_HOME}): refusing symlink home root" >&2
    return 1
  fi
  mkdir -p "$PROFILE_HOME"
  chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_HOME" 2>/dev/null || true
  chmod 0750 "$PROFILE_HOME" 2>/dev/null || true
}

run_as_runtime_user() {
  local -a clean_env=(
    HOME="$PROFILE_HOME"
    USER="$CAC_FAKE_USER"
    LOGNAME="$CAC_FAKE_USER"
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    TERM="${CAC_FAKE_TERM:-xterm-256color}"
    TZ="${TZ:-Asia/Tokyo}"
    LANG="${LANG:-ja_JP.UTF-8}"
    LC_ALL="${LC_ALL:-ja_JP.UTF-8}"
  )
  if [[ "$(/usr/bin/id -u)" == "$CURRENT_RUNTIME_UID" && "$(/usr/bin/id -g)" == "$CURRENT_RUNTIME_GID" ]]; then
    env -i "${clean_env[@]}" "$@"
  else
    setpriv --reuid="$CURRENT_RUNTIME_UID" --regid="$CURRENT_RUNTIME_GID" --init-groups -- \
      env -i "${clean_env[@]}" "$@"
  fi
}

ensure_profile_home() {
  ensure_profile_home_root
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    home="$1"
    if [[ -L "$home/.local" ]]; then rm -f "$home/.local"; fi
    mkdir -p "$home/.local"
    if [[ -L "$home/.local/bin" ]]; then rm -f "$home/.local/bin"; fi
    mkdir -p "$home/.local/bin"
    shift
    for rc in "$@"; do
      if [[ -L "$rc" && ! -e "$rc" ]]; then
        rm -f "$rc"
      fi
      touch "$rc"
    done
  ' _ "$PROFILE_HOME" \
    "$PROFILE_BASHRC" "$PROFILE_PROFILE" "$PROFILE_BASH_PROFILE" \
    "$PROFILE_ZSHRC" "$PROFILE_ZPROFILE" "$PROFILE_ZSHENV"
}

migrate_root_state() {
  [[ "$PROFILE_HOME" == "/root" ]] && return 0

  # Never leave symlinks or user-writable env files in /root or the persisted host root dir.
  local src_root="" root_item=""
  local -a root_sources=("/root")
  if [[ -n "${CAC_ROOT_PERSIST_DIR:-}" && "$CAC_ROOT_PERSIST_DIR" != "/root" && -d "$CAC_ROOT_PERSIST_DIR" ]]; then
    root_sources+=("$CAC_ROOT_PERSIST_DIR")
  fi

  ensure_profile_home_root
  for src_root in "${root_sources[@]}"; do
    for root_item in "${src_root}/.cac" "${src_root}/.claude" "${src_root}/.claude.json" "${src_root}/.cac-env"; do
      if [[ -L "$root_item" ]]; then
        rm -f "$root_item"
      fi
    done
    rm -f "${src_root}/.cac-env" 2>/dev/null || true

    if [[ -d "${src_root}/.cac" && ! -L "${src_root}/.cac" && ! -e "$PROFILE_HOME/.cac" && ! -L "$PROFILE_HOME/.cac" ]]; then
      chown -RP "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "${src_root}/.cac" 2>/dev/null || true
      mv "${src_root}/.cac" "$PROFILE_HOME/.cac"
    fi
    if [[ -d "${src_root}/.claude" && ! -L "${src_root}/.claude" && ! -e "$PROFILE_HOME/.claude" && ! -L "$PROFILE_HOME/.claude" ]]; then
      chown -RP "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "${src_root}/.claude" 2>/dev/null || true
      mv "${src_root}/.claude" "$PROFILE_HOME/.claude"
    fi
    if [[ -f "${src_root}/.claude.json" && ! -L "${src_root}/.claude.json" && ! -e "$PROFILE_HOME/.claude.json" && ! -L "$PROFILE_HOME/.claude.json" ]]; then
      chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "${src_root}/.claude.json" 2>/dev/null || true
      mv "${src_root}/.claude.json" "$PROFILE_HOME/.claude.json"
    fi
  done
}

_assert_single_line_secret() {
  local label="$1" val="$2"
  case "$val" in
    *$'\n'*|*$'\r'*)
      echo "Refusing ${label}: control/newline characters are not allowed" >&2
      exit 1
      ;;
  esac
}

configure_ssh_password() {
  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0
  _assert_single_line_secret "CAC_SSH_PASSWORD" "$_SECRET_SSH_PW"
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    ssh_dir="$1/.ssh"
    if [[ -L "$ssh_dir" ]]; then rm -f "$ssh_dir"; fi
    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
  ' _ "$PROFILE_HOME"
  printf '%s:%s\n' "$CAC_FAKE_USER" "$_SECRET_SSH_PW" | chpasswd
  _SECRET_SSH_PW=""
  unset CAC_SSH_PASSWORD
}

configure_root_password() {
  mkdir -p /run/cac
  if [[ -n "${_SECRET_ROOT_HASH:-}" ]]; then
    _assert_single_line_secret "CAC_ROOT_PASSWORD_HASH" "$_SECRET_ROOT_HASH"
    printf 'root:%s\n' "$_SECRET_ROOT_HASH" | chpasswd -e
    printf 'password-protected\n' > /run/cac/sudo-mode
  elif [[ -n "${_SECRET_ROOT_PW:-}" ]]; then
    _assert_single_line_secret "CAC_ROOT_PASSWORD" "$_SECRET_ROOT_PW"
    printf 'root:%s\n' "$_SECRET_ROOT_PW" | chpasswd
    printf 'password-protected\n' > /run/cac/sudo-mode
  else
    passwd -l root >/dev/null 2>&1 || true
    printf 'locked\n' > /run/cac/sudo-mode
  fi
  chmod 0644 /run/cac/sudo-mode
  _SECRET_ROOT_PW=""
  _SECRET_ROOT_HASH=""
  unset CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH
}

write_sshd_config() {
  local sshd_main_cfg="${CAC_SSHD_MAIN_CONFIG:-/etc/ssh/sshd_config}"
  local sshd_conf_dir="${CAC_SSHD_CONFIG_D:-/etc/ssh/sshd_config.d}"
  local pam_sshd_cfg="${CAC_PAM_SSHD_CONFIG:-/etc/pam.d/sshd}"
  if [[ -f "$sshd_main_cfg" && -w "$sshd_main_cfg" ]] && grep -Eq '^[[:space:]]*AcceptEnv[[:space:]]+' "$sshd_main_cfg" 2>/dev/null; then
    sed -i -E 's/^[[:space:]]*AcceptEnv[[:space:]]+/# AcceptEnv /' "$sshd_main_cfg"
  fi
  if [[ -f "$pam_sshd_cfg" && -w "$pam_sshd_cfg" ]] && grep -Eq '^[[:space:]]*session[[:space:]]+.*pam_motd\.so|pam_env\.so[^#]*user_readenv=1' "$pam_sshd_cfg" 2>/dev/null; then
    sed -i -E 's/^[[:space:]]*(session[[:space:]]+.*pam_motd\.so)/# \1/' "$pam_sshd_cfg"
    sed -i -E 's/(pam_env\.so[^#]*)user_readenv=1/\1user_readenv=0/' "$pam_sshd_cfg"
  fi
  mkdir -p "$sshd_conf_dir"
  chown root:root "$sshd_conf_dir" 2>/dev/null || true
  chmod 0755 "$sshd_conf_dir"
  cat > "${sshd_conf_dir}/cac.conf" <<EOF
Port ${CAC_SSH_CONTAINER_PORT}
AddressFamily inet
ListenAddress 0.0.0.0
PermitRootLogin no
PasswordAuthentication yes
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
AllowUsers ${CAC_FAKE_USER}
UsePAM yes
UseDNS no
DebianBanner no
ClientAliveInterval 60
ClientAliveCountMax 3
X11Forwarding no
AllowAgentForwarding no
AllowStreamLocalForwarding no
AllowTcpForwarding yes
GatewayPorts no
PermitTunnel no
PermitUserEnvironment no
MaxAuthTries 4
MaxSessions 16
MaxStartups 10:30:30
PrintMotd no
EOF
  chown root:root "${sshd_conf_dir}/cac.conf" 2>/dev/null || true
  chmod 0644 "${sshd_conf_dir}/cac.conf"
}

start_sshd() {
  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0
  command -v sshd >/dev/null 2>&1 || { echo "CAC_ENABLE_SSH=1 but sshd is not installed" >&2; exit 1; }

  mkdir -p /run/sshd
  chmod 0755 /run/sshd
  write_sshd_config
  local host_key_dir="${CAC_SSH_HOST_KEY_DIR:-}"
  if [[ -z "$host_key_dir" ]]; then
    if [[ -n "${CAC_ROOT_PERSIST_DIR:-}" && -d "$CAC_ROOT_PERSIST_DIR" ]]; then
      host_key_dir="${CAC_ROOT_PERSIST_DIR}/.cac-ssh-host-keys"
    else
      host_key_dir="/root/.cac-ssh-host-keys"
    fi
  fi
  local runtime_key_dir="$host_key_dir"
  local key_type key_file
  mkdir -p "$host_key_dir"
  chmod 0700 "$host_key_dir" 2>/dev/null || true
  for key_type in rsa ecdsa ed25519; do
    key_file="$host_key_dir/ssh_host_${key_type}_key"
    if [[ ! -s "$key_file" ]]; then
      rm -f "$key_file" "${key_file}.pub"
      ssh-keygen -q -t "$key_type" -N '' -f "$key_file" </dev/null
    elif [[ ! -s "${key_file}.pub" ]]; then
      # Stage a 0600 overlayfs copy before running `ssh-keygen -y` so VirtioFS permissions
      # (which may report wider mode than 0600) never cause ssh-keygen to reject a valid key.
      local tmp_priv_dir="/run/cac-secrets" tmp_priv=""
      if [[ "$(id -u 2>/dev/null || echo 1)" == "0" ]]; then
        mkdir -p "$tmp_priv_dir"
        chown 0:0 "$tmp_priv_dir" 2>/dev/null || true
        chmod 0700 "$tmp_priv_dir" 2>/dev/null || true
      else
        tmp_priv_dir="${TMPDIR:-/tmp}"
      fi
      tmp_priv="$(mktemp "${tmp_priv_dir}/.ssh-keygen-${key_type}.XXXXXX")"
      if ! cp -f "$key_file" "$tmp_priv" 2>/dev/null \
        || ! chmod 0600 "$tmp_priv" 2>/dev/null \
        || ! ssh-keygen -y -f "$tmp_priv" </dev/null > "${key_file}.pub" 2>/dev/null \
        || [[ ! -s "${key_file}.pub" ]]; then
        rm -f "$tmp_priv" "$key_file" "${key_file}.pub"
        ssh-keygen -q -t "$key_type" -N '' -f "$key_file" </dev/null
      else
        rm -f "$tmp_priv"
      fi
    fi
    chmod 0600 "$key_file" 2>/dev/null || true
    chmod 0644 "${key_file}.pub" 2>/dev/null || true
  done
  # Stage root-owned 0600 copies on container overlayfs so sshd never reads VirtioFS-mapped keys.
  if [[ "$(id -u 2>/dev/null || echo 1)" == "0" ]]; then
    runtime_key_dir="/run/cac-secrets/ssh-host-keys"
    mkdir -p /run/cac-secrets "$runtime_key_dir"
    chown 0:0 /run/cac-secrets "$runtime_key_dir" 2>/dev/null || true
    chmod 0700 /run/cac-secrets "$runtime_key_dir" 2>/dev/null || true
    for key_type in rsa ecdsa ed25519; do
      cp -f "${host_key_dir}/ssh_host_${key_type}_key" "${runtime_key_dir}/ssh_host_${key_type}_key"
      cp -f "${host_key_dir}/ssh_host_${key_type}_key.pub" "${runtime_key_dir}/ssh_host_${key_type}_key.pub"
      chown 0:0 "${runtime_key_dir}/ssh_host_${key_type}_key" "${runtime_key_dir}/ssh_host_${key_type}_key.pub" 2>/dev/null || true
      chmod 0600 "${runtime_key_dir}/ssh_host_${key_type}_key"
      chmod 0644 "${runtime_key_dir}/ssh_host_${key_type}_key.pub"
    done
  fi
  configure_ssh_password
  local existing_pid=""
  if [[ -s /run/sshd.pid ]]; then
    existing_pid="$(tr -cd '0-9' < /run/sshd.pid 2>/dev/null || true)"
  fi
  if [[ -n "$existing_pid" ]] && kill -0 "$existing_pid" 2>/dev/null && [[ "$(cat "/proc/${existing_pid}/comm" 2>/dev/null || true)" == "sshd" ]]; then
    _SSHD_PID="$existing_pid"
  else
    rm -f /run/sshd.pid
    /usr/sbin/sshd -D \
      -p "$CAC_SSH_CONTAINER_PORT" \
      -o "PidFile=/run/sshd.pid" \
      -o "HostKey=${runtime_key_dir}/ssh_host_rsa_key" \
      -o "HostKey=${runtime_key_dir}/ssh_host_ecdsa_key" \
      -o "HostKey=${runtime_key_dir}/ssh_host_ed25519_key" &
    _SSHD_PID=$!
    local _si
    for _si in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$_SSHD_PID" 2>/dev/null || { echo "SSH service failed to start" >&2; exit 1; }
      if [[ -s /run/sshd.pid ]] || timeout 1 bash --noprofile --norc -c 'echo >/dev/tcp/127.0.0.1/"$1"' _ "$CAC_SSH_CONTAINER_PORT" 2>/dev/null; then
        break
      fi
      sleep 0.02
    done
    kill -0 "$_SSHD_PID" 2>/dev/null || { echo "SSH service failed to start" >&2; exit 1; }
    printf '%s\n' "$_SSHD_PID" > /run/sshd.pid
  fi
  [[ -n "$_SSHD_PID" ]] && kill -0 "$_SSHD_PID" 2>/dev/null || { echo "SSH service failed to start" >&2; exit 1; }
}

_find_free_system_id() {
  local db="$1" start="${2:-60000}"
  getent "$db" 2>/dev/null | awk -F: -v start="$start" '
    { used[$3] = 1 }
    END {
      for (id = start; id >= 10000; id--) {
        if (!used[id]) {
          print id
          exit 0
        }
      }
      exit 1
    }
  '
}

_relocate_conflicting_groups() {
  local target_gid="$1" keep_group="$2" other_group="" free_gid=""
  [[ "$target_gid" =~ ^[0-9]+$ ]] || return 0
  (( 10#$target_gid >= 1000 && 10#$target_gid < 65534 )) || return 0
  while IFS= read -r other_group; do
    [[ -n "$other_group" && "$other_group" != "$keep_group" ]] || continue
    free_gid="$(_find_free_system_id group 60000)" || return 0
    groupmod -g "$free_gid" "$other_group" >/dev/null 2>&1 || true
  done < <(getent group 2>/dev/null | awk -F: -v gid="$target_gid" -v keep="$keep_group" '$3 == gid && $1 != keep { print $1 }')
}

_relocate_conflicting_users() {
  local target_uid="$1" keep_user="$2" other_user="" other_home="" free_uid=""
  [[ "$target_uid" =~ ^[0-9]+$ ]] || return 0
  (( 10#$target_uid >= 1000 && 10#$target_uid < 65534 )) || return 0
  while IFS= read -r other_user; do
    [[ -n "$other_user" && "$other_user" != "$keep_user" ]] || continue
    free_uid="$(_find_free_system_id passwd 60000)" || return 0
    other_home="$(getent passwd "$other_user" 2>/dev/null | cut -d: -f6 || true)"
    if [[ -n "$other_home" && "$other_home" == "$PROFILE_HOME" ]]; then
      usermod -d /nonexistent "$other_user" >/dev/null 2>&1 || true
    fi
    usermod -u "$free_uid" "$other_user" >/dev/null 2>&1 || true
  done < <(getent passwd 2>/dev/null | awk -F: -v uid="$target_uid" -v keep="$keep_user" '$3 == uid && $1 != keep { print $1 }')
}

prepare_runtime_user() {
  local current_uid current_gid current_group_name target_group_name owner_marker desired_owner current_owner sudoers_tmp
  _relocate_conflicting_groups "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER"
  _relocate_conflicting_users "$CURRENT_RUNTIME_UID" "$CAC_FAKE_USER"

  if ! id -u "$CAC_FAKE_USER" >/dev/null 2>&1; then
    target_group_name="$(getent group "$CURRENT_RUNTIME_GID" 2>/dev/null | cut -d: -f1 || true)"
    if [[ -z "$target_group_name" ]]; then
      if getent group "$CAC_FAKE_USER" >/dev/null 2>&1; then
        groupmod -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      else
        groupadd -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      fi
    fi
    useradd -M -d "$PROFILE_HOME" -o -u "$CURRENT_RUNTIME_UID" -g "$CURRENT_RUNTIME_GID" -s "$CAC_FAKE_SHELL" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    usermod -aG sudo "$CAC_FAKE_USER" >/dev/null 2>&1 || true
  fi

  current_uid="$(id -u "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_UID")"
  current_gid="$(id -g "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_GID")"
  current_group_name="$(id -gn "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_USER")"

  if [[ "$CURRENT_RUNTIME_GID" != "$current_gid" ]]; then
    target_group_name="$(getent group "$CURRENT_RUNTIME_GID" 2>/dev/null | cut -d: -f1 || true)"
    if [[ -n "$target_group_name" ]]; then
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    elif [[ "$current_group_name" == "$CAC_FAKE_USER" ]]; then
      groupmod -o -g "$CURRENT_RUNTIME_GID" "$current_group_name" >/dev/null 2>&1 || true
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    elif getent group "$CAC_FAKE_USER" >/dev/null 2>&1; then
      groupmod -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    else
      groupadd -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    fi
  fi
  [[ "$CURRENT_RUNTIME_UID" != "$current_uid" ]] && usermod -o -u "$CURRENT_RUNTIME_UID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true

  usermod -d "$PROFILE_HOME" -s "$CAC_FAKE_SHELL" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
  sudoers_tmp="$(mktemp /etc/sudoers.d/.90-cac-runtime-user.XXXXXX)"
  printf 'Defaults !fqdn\nDefaults rootpw\nDefaults timestamp_timeout=0\n%s ALL=(ALL:ALL) ALL\n' "$CAC_FAKE_USER" > "$sudoers_tmp"
  chmod 0440 "$sudoers_tmp"
  if visudo -cf "$sudoers_tmp" >/dev/null 2>&1; then
    mv -f "$sudoers_tmp" /etc/sudoers.d/90-cac-runtime-user
  else
    rm -f "$sudoers_tmp"
    echo "Failed to validate generated sudoers entry for ${CAC_FAKE_USER}" >&2
    exit 1
  fi

  ensure_profile_home_root
  owner_marker="$PROFILE_HOME/.cac-runtime-owner"
  desired_owner="${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}"
  current_owner=""
  if [[ -f "$owner_marker" && ! -L "$owner_marker" ]]; then
    current_owner="$(cat "$owner_marker" 2>/dev/null || true)"
  fi
  if [[ "$current_owner" != "$desired_owner" ]]; then
    echo "Preparing runtime home ownership: ${PROFILE_HOME} -> ${desired_owner}"
    local chown_err="" chown_rc=0 verify_err="" verify_rc=0 remaining_bad=""
    chown_err="$(mktemp /run/cac-secrets/.home-chown.XXXXXX 2>/dev/null || mktemp)"
    verify_err="$(mktemp /run/cac-secrets/.home-chown-verify.XXXXXX 2>/dev/null || mktemp)"
    # Never chown multiply-hardlinked regular files (-type f -links +1) in place, which could
    # mutate ownership of external files sharing the same inode outside PROFILE_HOME.
    if find "$PROFILE_HOME" -xdev \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) \
      \( ! -type f -o -links 1 \) \
      -exec chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" {} + 2>"$chown_err"; then
      chown_rc=0
    else
      chown_rc=$?
    fi
    if [[ "$chown_rc" -eq 0 ]]; then
      if remaining_bad="$(find "$PROFILE_HOME" -xdev \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) \( ! -type f -o -links 1 \) -print -quit 2>"$verify_err")"; then
        verify_rc=0
      else
        verify_rc=$?
      fi
      local skipped_hl=""
      skipped_hl="$(find "$PROFILE_HOME" -xdev -type f -links +1 \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) -print -quit 2>/dev/null || true)"
      if [[ -n "$skipped_hl" ]]; then
        echo "Warning: skipped ownership migration on multiply-hardlinked file to protect external hardlinks: ${skipped_hl}" >&2
      fi
    fi
    if [[ "$chown_rc" -eq 0 && "$verify_rc" -eq 0 && -z "$remaining_bad" ]]; then
      rm -f "$chown_err" "$verify_err"
      run_as_runtime_user /bin/bash -c '
        set -euo pipefail
        tmp="${1}.tmp.$$"
        printf "%s\n" "$2" > "$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" "$1"
      ' _ "$owner_marker" "$desired_owner"
    else
      echo "Warning: runtime home ownership migration for ${PROFILE_HOME} -> ${desired_owner} did not fully succeed; keeping previous owner marker so next startup retries." >&2
      if [[ -s "$chown_err" ]]; then
        head -n 5 "$chown_err" >&2 || true
      elif [[ -s "$verify_err" ]]; then
        head -n 5 "$verify_err" >&2 || true
      elif [[ -n "$remaining_bad" ]]; then
        echo "  Remaining mismatched path: ${remaining_bad}" >&2
      fi
      rm -f "$chown_err" "$verify_err"
    fi
  fi
}

repair_runtime_home_permissions() {
  local uid_gid="${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}"
  ensure_profile_home_root
  # Repair any root-owned leftovers in top-level home/tool directories without traversing
  # deep caches/histories (full-tree UID/GID migration is handled once by prepare_runtime_home_ownership).
  # Skip multiply-hardlinked regular files (-type f -links +1) so external hardlinks are never modified.
  find "$PROFILE_HOME" -maxdepth 3 -xdev \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) \
    \( ! -type f -o -links 1 \) \
    -exec chown -h "$uid_gid" {} + 2>/dev/null || true

  # All directory creations and chmod calls inside PROFILE_HOME execute with runtime user privileges.
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    home="$1"
    _safe_chmod_single_file() {
      local mode="$1" f="$2" nlink=""
      [[ -f "$f" && ! -L "$f" ]] || return 0
      nlink="$(stat -c %h "$f" 2>/dev/null || echo 2)"
      [[ "$nlink" == "1" ]] || return 0
      chmod "$mode" "$f" 2>/dev/null || true
    }
    for sub in .local .local/bin .local/share/pnpm .local/share/pnpm/bin .local/share/pnpm/store .npm-global .npm-global/bin .cache .config .claude .codex .gemini .cac; do
      if [[ -L "$home/$sub" && ! -d "$home/$sub" ]]; then
        rm -f "$home/$sub"
      fi
      mkdir -p "$home/$sub"
    done
    chmod 0750 "$home" 2>/dev/null || true
    # Only repair missing owner permissions (never broaden group bits like g+rwX onto 0600 credentials,
    # and avoid unconditionally chmod-ing thousands of unchanged files on virtiofs every boot).
    # Also strip any world-writable (o+w) bits left behind if a prior container runtime started with umask 0000.
    # Never chmod multiply-hardlinked regular files (-type f -links +1).
    _perm_roots=()
    for sub in .local .npm-global .cache .config .claude .codex .gemini .cac; do
      [[ -L "$home/$sub" || ! -d "$home/$sub" ]] && continue
      chmod u+rwx,o-w "$home/$sub" 2>/dev/null || true
      _perm_roots+=("$home/$sub")
    done
    if (( ${#_perm_roots[@]} > 0 )); then
      find "${_perm_roots[@]}" -maxdepth 3 -xdev ! -type l \( ! -type f -o -links 1 \) \
        \( \( -type d ! -perm -u=rwx \) -o \( -type f ! -perm -u=rw \) -o -perm -o=w \) \
        -exec chmod u+rwX,o-w {} + 2>/dev/null || true
    fi
    for rc_item in "$home/.bashrc" "$home/.bash_profile" "$home/.profile" "$home/.zshrc" "$home/.zprofile" "$home/.zshenv" "$home/.tmux.conf"; do
      _safe_chmod_single_file go-w "$rc_item"
    done
    for secret in \
      "$home/.cac-env" \
      "$home/.claude.json" \
      "$home/.claude/.credentials.json" \
      "$home/.codex/auth.json" \
      "$home/.config/gh/hosts.yml" \
      "$home/.Xauthority"
    do
      _safe_chmod_single_file 0600 "$secret"
    done
    if [[ -d "$home/.ssh" && ! -L "$home/.ssh" ]]; then
      chmod 0700 "$home/.ssh" 2>/dev/null || true
      _safe_chmod_single_file 0600 "$home/.ssh/authorized_keys"
    fi
  ' _ "$PROFILE_HOME"
}

hide_container_traces() {
  rm -f /.dockerenv /run/.containerenv 2>/dev/null || true
}

harden_workspace_mount() {
  # Prevent SUID/device privilege escalation via /workspace, /home, and ANY extra user bind mounts
  # (directories or files). Remount existing mountpoints in-place (remount,bind,...) so nested
  # child bind mounts are never shadowed and restarts never stack duplicate mounts.
  command -v mount >/dev/null 2>&1 || return 0
  local is_mp="" mount_flags="" target="" remount_opts=""
  while IFS=$'\t' read -r is_mp mount_flags target; do
    [[ -n "$target" && -e "$target" && ! -L "$target" ]] || continue
    remount_opts="remount,bind,${mount_flags:-nosuid,nodev}"
    if [[ "$is_mp" == "1" ]]; then
      mount -o "$remount_opts" "$target" 2>/dev/null || true
    elif mount --bind "$target" "$target" 2>/dev/null; then
      if ! mount -o "$remount_opts" "$target" 2>/dev/null; then
        umount -l "$target" 2>/dev/null || true
      fi
    fi
  done < <(python3 - <<'PY' 2>/dev/null || printf '0\tnosuid,nodev\t/workspace\n'
import os

SKIP_EXACT = {"/", "/proc", "/sys", "/dev", "/run", "/etc", "/root", "/tmp", "/var", "/usr", "/bin", "/sbin", "/lib", "/lib64", "/opt"}
SKIP_PREFIXES = ("/proc/", "/sys/", "/dev/", "/run/", "/etc/", "/var/", "/usr/", "/lib/", "/lib64/")
DIND_SOCK_EXACT = {"/run/cac-dind"}
DIND_SOCK_PREFIXES = ("/run/cac-dind/",)
PRESERVE_VFS_FLAGS = ("ro", "noexec", "nosymfollow", "noatime", "nodiratime", "relatime", "strictatime", "lazytime")

def unescape_mount_path(raw: str) -> str:
    return raw.replace("\\040", " ").replace("\\011", "\t").replace("\\012", "\n").replace("\\134", "\\")

latest_opts = {}
try:
    with open("/proc/self/mountinfo", "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.split()
            if len(parts) < 6:
                continue
            mp = unescape_mount_path(parts[4])
            opts = set(parts[5].split(","))
            latest_opts[mp] = opts
except OSError:
    latest_opts = {}

targets = {}
for mp, opts in latest_opts.items():
    is_dind_sock = mp in DIND_SOCK_EXACT or any(mp.startswith(p) for p in DIND_SOCK_PREFIXES)
    if not is_dind_sock and (mp in SKIP_EXACT or any(mp.startswith(p) for p in SKIP_PREFIXES)):
        continue
    required_flags = ("noexec", "nosuid", "nodev") if is_dind_sock else ("nosuid", "nodev")
    if all(flag in opts for flag in required_flags):
        continue
    if os.path.exists(mp) and not os.path.islink(mp):
        preserved = [f for f in PRESERVE_VFS_FLAGS if f in opts]
        for flag in required_flags:
            if flag not in preserved:
                preserved.append(flag)
        targets[mp] = (1, ",".join(preserved))

if (
    "/workspace" not in latest_opts
    and not any(m.startswith("/workspace/") for m in latest_opts)
    and os.path.isdir("/workspace")
    and not os.path.islink("/workspace")
):
    targets["/workspace"] = (0, "nosuid,nodev")

for mp in sorted(targets):
    is_mp, flags = targets[mp]
    print(f"{is_mp}\t{flags}\t{mp}")
PY
)
}
