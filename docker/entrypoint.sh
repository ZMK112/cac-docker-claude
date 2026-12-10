#!/usr/bin/env bash
# Clean workstation container entrypoint.
# All proxy/TUN/routing logic lives strictly inside the separate net-gateway container.
set -euo pipefail

DISABLE_IPV6="${DISABLE_IPV6:-1}"
HEALTHCHECK="${HEALTHCHECK:-1}"
CAC_PROFILE="${CAC_PROFILE:-default}"
CAC_GATEWAY_IP="${CAC_GATEWAY_IP:-}"
CAC_ENABLE_SSH="${CAC_ENABLE_SSH:-1}"
CAC_SSH_PASSWORD="${CAC_SSH_PASSWORD:-}"
CAC_SSH_CONTAINER_PORT="${CAC_SSH_CONTAINER_PORT:-22}"
CAC_ENABLE_DESKTOP="${CAC_ENABLE_DESKTOP:-1}"
CAC_DISPLAY="${CAC_DISPLAY:-:99}"
CAC_SCREEN_RESOLUTION="${CAC_SCREEN_RESOLUTION:-1920x1080x24}"
CAC_FAKE_USER="${CAC_FAKE_USER:-cherny}"
CAC_FAKE_UID="${CAC_FAKE_UID:-1001}"
CAC_FAKE_GID="${CAC_FAKE_GID:-1001}"
CAC_FAKE_HOME="${CAC_FAKE_HOME:-/home/${CAC_FAKE_USER}}"
CAC_FAKE_SHELL="${CAC_FAKE_SHELL:-/bin/bash}"
CAC_FAKE_OS_TYPE="${CAC_FAKE_OS_TYPE:-Linux}"
CAC_FAKE_OS_RELEASE="${CAC_FAKE_OS_RELEASE:-6.6.31-boris}"
CAC_FAKE_OS_VERSION="${CAC_FAKE_OS_VERSION:-Debian GNU/Linux 12}"
CAC_FAKE_OS_PRETTY_NAME="${CAC_FAKE_OS_PRETTY_NAME:-Debian GNU/Linux 12 (bookworm)}"
CAC_FAKE_DISTRO_ID="${CAC_FAKE_DISTRO_ID:-debian}"
CAC_FAKE_DISTRO_VERSION="${CAC_FAKE_DISTRO_VERSION:-12}"
CAC_FAKE_PROC_VERSION="${CAC_FAKE_PROC_VERSION:-Linux version ${CAC_FAKE_OS_RELEASE} (builder@${CAC_FAKE_USER}) #1 SMP PREEMPT_DYNAMIC}"
CAC_FAKE_TERM="${CAC_FAKE_TERM:-xterm-256color}"
CAC_FAKE_CGROUP_TEXT="${CAC_FAKE_CGROUP_TEXT:-0::/}"
CAC_FAKE_MOUNTINFO_TEXT="${CAC_FAKE_MOUNTINFO_TEXT:-24 23 0:1 / / rw,relatime - ext4 /dev/root rw}"
PROFILE_HOME="$CAC_FAKE_HOME"
CAC_RUNTIME_ENV_FILE="${PROFILE_HOME}/.cac-env"
CAC_RUNTIME_ENV_TMP=""
PROFILE_BASHRC="${PROFILE_HOME}/.bashrc"
PROFILE_PROFILE="${PROFILE_HOME}/.profile"
PROFILE_BASH_PROFILE="${PROFILE_HOME}/.bash_profile"
PROFILE_ZSHRC="${PROFILE_HOME}/.zshrc"
PROFILE_ZPROFILE="${PROFILE_HOME}/.zprofile"
PROFILE_ZSHENV="${PROFILE_HOME}/.zshenv"
CAC_RUNTIME_READY_FILE="${CAC_RUNTIME_READY_FILE:-/run/cac/runtime-ready}"
CAC_RUNTIME_INSTANCE_ID="$(awk '{print $22}' /proc/1/stat)"
_SSHD_PID=""
_XVFB_PID=""
_DBUS_PID=""
_OPENBOX_PID=""
DESKTOP_XDG_RUNTIME_DIR=""
DESKTOP_DBUS_SOCKET=""
DESKTOP_DBUS_ADDR=""

normalize_desktop_display() {
  local raw="${CAC_DISPLAY:-:99}" num=""
  num="${raw#:}"
  num="${num%%.*}"
  if [[ ! "$num" =~ ^[0-9]+$ ]]; then
    num="99"
  fi
  CAC_DISPLAY=":${num}"
}
normalize_desktop_display

# Guarantee zero proxy env vars leak into the workstation environment.
unset ALL_PROXY HTTP_PROXY HTTPS_PROXY all_proxy http_proxy https_proxy \
      NO_PROXY no_proxy PROXY_URI CAC_SINGBOX_CONFIG_B64 SINGBOX_ENABLE 2>/dev/null || true

mkdir -p /workspace /run/cac
rm -f "$CAC_RUNTIME_READY_FILE"

shell_quote() {
  printf "'%s'" "${1//\'/\'\\\'\'}"
}

append_runtime_export() {
  local target="${CAC_RUNTIME_ENV_TMP:-$CAC_RUNTIME_ENV_FILE}"
  printf 'export %s=%s\n' "$1" "$(shell_quote "$2")" >> "$target"
}

append_runtime_unset() {
  local target="${CAC_RUNTIME_ENV_TMP:-$CAC_RUNTIME_ENV_FILE}"
  printf 'unset %s\n' "$1" >> "$target"
}

configure_lan_gateway() {
  local gw="${CAC_GATEWAY_IP:-}" lan_dev=""
  [[ -n "$gw" ]] || return 0
  lan_dev="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $2; exit}' || true)"
  if [[ -n "$lan_dev" ]]; then
    ip -4 route replace default via "$gw" dev "$lan_dev" 2>/dev/null || true
  fi
  printf 'nameserver %s\noptions ndots:0\n' "$gw" > /etc/resolv.conf
}

detect_exit_geo() {
  python3 - <<'PY' 2>/dev/null || true
import json, os, re, shlex, urllib.request

DEFAULT_TZ, DEFAULT_LANG = "Asia/Tokyo", "ja_JP.UTF-8"
TZ_RE = re.compile(r"^[A-Za-z0-9_+.-]+(?:/[A-Za-z0-9_+.-]+){0,3}$")
CC_LANG = {
    "JP": "ja_JP.UTF-8", "US": "en_US.UTF-8", "GB": "en_GB.UTF-8",
    "AU": "en_AU.UTF-8", "CA": "en_US.UTF-8", "SG": "en_US.UTF-8",
    "KR": "ko_KR.UTF-8", "TW": "zh_TW.UTF-8", "HK": "zh_TW.UTF-8",
    "DE": "de_DE.UTF-8", "FR": "fr_FR.UTF-8", "CN": "zh_CN.UTF-8",
}

def sanitize_tz(raw: str) -> str:
    tz = (raw or "").strip()
    if not tz or ".." in tz or not TZ_RE.match(tz):
        return DEFAULT_TZ
    if os.path.isdir("/usr/share/zoneinfo") and not os.path.isfile(os.path.join("/usr/share/zoneinfo", tz)):
        return DEFAULT_TZ
    return tz

def fetch(url: str):
    req = urllib.request.Request(url, headers={"User-Agent": "curl/8.5"})
    with urllib.request.urlopen(req, timeout=4) as resp:
        return json.loads(resp.read().decode("utf-8"))

info = None
for url in ("https://ipwho.is/", "https://ipapi.co/json/"):
    try:
        data = fetch(url)
        if not isinstance(data, dict):
            continue
        if "success" in data and not data.get("success"):
            continue
        tz_field = data.get("timezone")
        tz = tz_field.get("id") if isinstance(tz_field, dict) else tz_field
        cc = data.get("country_code")
        if tz and cc:
            info = (sanitize_tz(str(tz)), CC_LANG.get(str(cc).upper(), "en_US.UTF-8"))
            break
    except Exception:
        continue

if info:
    tz, lang = info
    print(f"export TZ={shlex.quote(tz)}")
    print(f"export LANG={shlex.quote(lang)}")
PY
}

accept_language_for_locale() {
  case "${1:-ja_JP.UTF-8}" in
    ja_JP*) printf 'ja,en-US;q=0.9,en;q=0.8\n' ;;
    ko_KR*) printf 'ko,en-US;q=0.9,en;q=0.8\n' ;;
    zh_TW*) printf 'zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    zh_CN*) printf 'zh-CN,zh;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    de_DE*) printf 'de-DE,de;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    fr_FR*) printf 'fr-FR,fr;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    en_GB*) printf 'en-GB,en;q=0.9\n' ;;
    en_AU*) printf 'en-AU,en;q=0.9\n' ;;
    *)      printf 'en-US,en;q=0.9\n' ;;
  esac
}

ensure_profile_home() {
  mkdir -p "$PROFILE_HOME" "$PROFILE_HOME/.local/bin"
  touch "$PROFILE_BASHRC" "$PROFILE_PROFILE" "$PROFILE_BASH_PROFILE" "$PROFILE_ZSHRC" "$PROFILE_ZPROFILE" "$PROFILE_ZSHENV"
}

ensure_claude_binary() {
  local seed_dir="/usr/local/share/cac-claude-seed"
  local seed_ver="" seed_bin="" target_dir="$PROFILE_HOME/.local/share/claude/versions" target_link="$PROFILE_HOME/.local/bin/claude"
  local need_seed=0 cur_target="" cur_ver=""

  rm -f /usr/local/bin/claude 2>/dev/null || true

  [[ -f "${seed_dir}/version" ]] || return 0
  seed_ver="$(tr -d '[:space:]' < "${seed_dir}/version")"
  [[ -n "$seed_ver" ]] || return 0
  seed_bin="${seed_dir}/versions/${seed_ver}"
  [[ -x "$seed_bin" ]] || return 0

  mkdir -p "$PROFILE_HOME/.local/bin" "$target_dir"
  local target_dir_real
  target_dir_real="$(readlink -f "$target_dir" 2>/dev/null || printf '%s' "$target_dir")"

  if [[ ! -x "$target_link" ]]; then
    need_seed=1
  elif [[ -L "$target_link" ]]; then
    cur_target="$(readlink -f "$target_link" 2>/dev/null || true)"
    if [[ -z "$cur_target" || ! -x "$cur_target" ]]; then
      need_seed=1
    elif [[ "$cur_target" == "${target_dir}/"* || "$cur_target" == "${target_dir_real}/"* ]]; then
      cur_ver="$(basename "$cur_target")"
      if python3 - "$seed_ver" "$cur_ver" <<'PY'
import re, sys
def parse_ver(raw: str):
    parts = re.findall(r"\d+", raw)
    return tuple(int(p) for p in parts) if parts else ()
seed_t, cur_t = parse_ver(sys.argv[1]), parse_ver(sys.argv[2])
raise SystemExit(0 if (seed_t and cur_t and seed_t > cur_t) else 1)
PY
      then
        need_seed=1
      fi
    fi
  fi

  if [[ "$need_seed" == "1" ]]; then
    local target_bin="${target_dir}/${seed_ver}"
    if [[ ! -x "$target_bin" ]]; then
      cp "$seed_bin" "${target_bin}.tmp.$$"
      chmod 0755 "${target_bin}.tmp.$$"
      mv -f "${target_bin}.tmp.$$" "$target_bin"
    fi
    ln -sfn "$target_bin" "$target_link"
  fi

  chown -R "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_HOME/.local/bin" "$PROFILE_HOME/.local/share/claude" 2>/dev/null || true
}

ensure_agy_binary() {
  local seed_dir="/usr/local/share/cac-agy-seed"
  local seed_ver="" seed_bin="${seed_dir}/agy" target_bin="$PROFILE_HOME/.local/bin/agy"
  local need_seed=0 cur_ver=""

  rm -f /usr/local/bin/agy 2>/dev/null || true

  [[ -x "$seed_bin" ]] || return 0
  seed_ver="$(tr -d '[:space:]' < "${seed_dir}/version" 2>/dev/null || true)"
  mkdir -p "$PROFILE_HOME/.local/bin"

  if [[ ! -x "$target_bin" ]]; then
    need_seed=1
  elif [[ -n "$seed_ver" ]]; then
    cur_ver="$("$target_bin" --version 2>/dev/null | head -n1 | tr -cd '0-9A-Za-z._-' || true)"
    if [[ -n "$cur_ver" ]] && python3 - "$seed_ver" "$cur_ver" <<'PY'
import re, sys
def parse_ver(raw: str):
    parts = re.findall(r"\d+", raw)
    return tuple(int(p) for p in parts) if parts else ()
seed_t, cur_t = parse_ver(sys.argv[1]), parse_ver(sys.argv[2])
raise SystemExit(0 if (seed_t and cur_t and seed_t > cur_t) else 1)
PY
    then
      need_seed=1
    fi
  fi

  if [[ "$need_seed" == "1" ]]; then
    cp "$seed_bin" "${target_bin}.tmp.$$"
    chmod 0755 "${target_bin}.tmp.$$"
    mv -f "${target_bin}.tmp.$$" "$target_bin"
  fi

  chown "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_HOME/.local/bin" "$target_bin" 2>/dev/null || true
}

migrate_root_state() {
  [[ "$PROFILE_HOME" == "/root" ]] && return 0

  if [[ -d /root/.cac && ! -L /root/.cac && ! -e "$PROFILE_HOME/.cac" ]]; then
    mv /root/.cac "$PROFILE_HOME/.cac"
  fi
  if [[ -d /root/.claude && ! -L /root/.claude && ! -e "$PROFILE_HOME/.claude" ]]; then
    mv /root/.claude "$PROFILE_HOME/.claude"
  fi
  if [[ -f /root/.claude.json && ! -L /root/.claude.json && ! -e "$PROFILE_HOME/.claude.json" ]]; then
    mv /root/.claude.json "$PROFILE_HOME/.claude.json"
  fi
  if [[ -f /root/.cac-env && ! -L /root/.cac-env && ! -e "$CAC_RUNTIME_ENV_FILE" ]]; then
    mv /root/.cac-env "$CAC_RUNTIME_ENV_FILE"
  fi

  if [[ -e "$PROFILE_HOME/.cac" && ( ! -d /root/.cac || -L /root/.cac ) ]]; then
    ln -sfn "$PROFILE_HOME/.cac" /root/.cac 2>/dev/null || true
  fi
  if [[ -e "$PROFILE_HOME/.claude" && ( ! -d /root/.claude || -L /root/.claude ) ]]; then
    ln -sfn "$PROFILE_HOME/.claude" /root/.claude 2>/dev/null || true
  fi
  if [[ -e "$PROFILE_HOME/.claude.json" && ( ! -e /root/.claude.json || -L /root/.claude.json ) ]]; then
    ln -sfn "$PROFILE_HOME/.claude.json" /root/.claude.json 2>/dev/null || true
  fi
  if [[ ! -e /root/.cac-env || -L /root/.cac-env ]]; then
    ln -sfn "$CAC_RUNTIME_ENV_FILE" /root/.cac-env 2>/dev/null || true
  fi
}

sync_shell_rc() {
  local rc
  for rc in \
    "$PROFILE_BASHRC" \
    "$PROFILE_PROFILE" \
    "$PROFILE_BASH_PROFILE" \
    "$PROFILE_ZSHRC" \
    "$PROFILE_ZPROFILE" \
    "$PROFILE_ZSHENV" \
    /root/.bashrc \
    /root/.profile \
    /root/.zshrc \
    /root/.zprofile
  do
    touch "$rc"
    grep -q 'cac-env' "$rc" 2>/dev/null || \
      echo '[ -f ~/.cac-env ] && . ~/.cac-env' >> "$rc"
  done
  printf '[ -f "%s" ] && . "%s"\n' "$CAC_RUNTIME_ENV_FILE" "$CAC_RUNTIME_ENV_FILE" > /etc/profile.d/cac-env.sh
  {
    printf 'PATH="%s/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"\n' "$PROFILE_HOME"
    printf 'PLAYWRIGHT_BROWSERS_PATH="%s"\n' "${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"
    printf 'NODE_PATH="%s"\n' "${NODE_PATH:-/usr/local/lib/node_modules}"
    printf 'CHROME_DEVEL_SANDBOX="%s"\n' "${CHROME_DEVEL_SANDBOX:-/usr/local/libexec/chrome-sandbox}"
    if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
      printf 'DISPLAY="%s"\n' "$CAC_DISPLAY"
      printf 'XDG_RUNTIME_DIR="%s"\n' "$DESKTOP_XDG_RUNTIME_DIR"
      printf 'DBUS_SESSION_BUS_ADDRESS="%s"\n' "$DESKTOP_DBUS_ADDR"
      printf 'XDG_SESSION_TYPE="x11"\n'
      printf 'XDG_CURRENT_DESKTOP="Openbox"\n'
    fi
  } > /etc/environment
}

write_default_tmux_conf() {
  local target="$1" default_shell=""
  if [[ -f "$target" ]] && ! grep -q 'cac-docker-claude default tmux' "$target" 2>/dev/null; then
    return 0
  fi
  default_shell="$(command -v "$(basename "$CAC_FAKE_SHELL")" 2>/dev/null || printf '%s' "$CAC_FAKE_SHELL")"
  cat > "$target" <<EOF
# cac-docker-claude default tmux

# =========================
# 基础
# =========================

set -g default-shell ${default_shell}
set -g mouse on
set -g history-limit 100000
set -s set-clipboard on
EOF
  cat >> "$target" <<'EOF'

# 窗口/Pane 从 1 开始
set -g base-index 1
setw -g pane-base-index 1

# 自动重新编号
set -g renumber-windows on

# 更快 ESC 响应
set -sg escape-time 0

# =========================
# Terminal / 颜色
# =========================

set -g default-terminal "tmux-256color"

# true color
set-option -sa terminal-overrides ",xterm-256color:Tc"
set-option -ga terminal-overrides ",*256col*:Tc"

# =========================
# Prefix
# =========================

unbind C-b
set -g prefix C-a
bind C-a send-prefix

# =========================
# 分屏
# =========================

bind-key % split-window -h
bind-key '"' split-window -v
bind | split-window -h
bind - split-window -v

# =========================
# 隐藏 / 恢复 Pane
# =========================

bind-key h \
    set-option -gFq @hidden_pane '#{pane_id}' \; \
    set-option -gFq @restore_window '#{window_id}' \; \
    break-pane -d

bind-key u run-shell 'tmux join-pane -d -v \
    -s "$(tmux show-option -gqv @hidden_pane)" \
    -t "$(tmux show-option -gqv @restore_window)"'

# =========================
# Vim 风格 Resize
# =========================

bind -r H resize-pane -L 5
bind -r J resize-pane -D 5
bind -r K resize-pane -U 5
bind -r L resize-pane -R 5

# =========================
# Reload Config
# =========================

bind r source-file ~/.tmux.conf \; display-message "tmux.conf reloaded"

# =========================
# Copy Mode
# =========================

setw -g mode-keys vi

bind-key -T copy-mode-vi v send -X begin-selection
bind-key -T copy-mode-vi y send -X copy-selection-and-cancel

# =========================
# Claude Code / Terminal Title
# =========================

# 允许程序修改标题
set -g allow-rename on

# 自动使用 pane title 更新 window 名
set -g automatic-rename on
set -g automatic-rename-format '#{pane_title}'

# 同步 terminal title
set -g set-titles on
set -g set-titles-string '#T'

# Pane border 显示 pane id 与当前命令
set -g pane-border-status top
set -g pane-border-format " #{pane_id} | #{pane_current_command} "

# =========================
# 状态栏
# =========================

set -g status-position bottom
set -g status-justify left

set -g status-style "bg=#1f2335,fg=#c0caf5"

set -g status-left-length 50
set -g status-right-length 120

set -g status-left "#[fg=#7aa2f7,bold] #S "

set -g status-right "#[fg=#a9b1d6]#(whoami)@#H #[fg=#7dcfff]%Y-%m-%d %H:%M "

# =========================
# Window 样式
# =========================

setw -g window-status-format " #I:#W "
setw -g window-status-current-format " #[fg=#1a1b26,bg=#7aa2f7,bold] #I:#W "

# =========================
# Pane Border
# =========================

set -g pane-border-style "fg=#3b4261"
set -g pane-active-border-style "fg=#7aa2f7"

# =========================
# Focus Event
# =========================

set -g focus-events on
EOF
}

write_default_zshrc() {
  local target="$1"
  cat > "$target" <<'EOF'
# cac-docker-claude default zsh
export ZSH="$HOME/.oh-my-zsh"
export ZSH_CUSTOM="/usr/local/share/zsh-plugins"
ZSH_THEME="agnoster"
plugins=(git zsh-autosuggestions zsh-syntax-highlighting)

source "$ZSH/oh-my-zsh.sh"

[ -f ~/.cac-env ] && . ~/.cac-env

# tmux & AI CLI shortcuts
alias tl='tmux ls'
alias tll="tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index} → #{pane_id}'"
alias tn='tmux new-session -s'
alias tk='tmux kill-session -t'
alias ta='tmux attach-session -t'
alias tt='tmux switch-client -t'
alias tkw='tmux kill-window -t'
alias cc='claude -r'

# Tool & build defaults
# Make the Claude Code Bash tool use bash instead of zsh
export CLAUDE_CODE_SHELL=/usr/bin/bash
export AGY_CLI_AUTO_COMPACT_OVERRIDE=500K
export CMAKE_EXPORT_COMPILE_COMMANDS=ON
if command -v ccache >/dev/null 2>&1; then
  export CMAKE_C_COMPILER_LAUNCHER=ccache
  export CMAKE_CXX_COMPILER_LAUNCHER=ccache
fi

# Append common user tool bin directories when present
for _p in "$HOME/.npm-global/bin" "$HOME/.cargo/bin"; do
  if [[ -d "$_p" ]]; then
    case ":$PATH:" in
      *":$_p:"*) ;;
      *) export PATH="$_p:$PATH" ;;
    esac
  fi
done
unset _p

[[ ! -r ~/.tmux-agnoster.zsh ]] || builtin source ~/.tmux-agnoster.zsh
EOF
}

should_initialize_zshrc() {
  local target="$1" content=""
  [[ ! -s "$target" ]] && return 0
  content="$(tr -d '\r' < "$target" 2>/dev/null || true)"
  [[ "$content" == "[ -f ~/.cac-env ] && . ~/.cac-env" ]]
}

configure_zsh_defaults_if_selected() {
  mkdir -p "$PROFILE_HOME"
  write_default_tmux_conf "$PROFILE_HOME/.tmux.conf"
  chown "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_HOME/.tmux.conf" 2>/dev/null || true

  case "$(basename "$CAC_FAKE_SHELL")" in
    zsh) ;;
    *) return 0 ;;
  esac

  if [[ ! -e "$PROFILE_HOME/.oh-my-zsh" && -d /usr/local/share/oh-my-zsh ]]; then
    ln -s /usr/local/share/oh-my-zsh "$PROFILE_HOME/.oh-my-zsh"
  fi

  if should_initialize_zshrc "$PROFILE_ZSHRC"; then
    write_default_zshrc "$PROFILE_ZSHRC"
  fi

  chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_HOME/.oh-my-zsh" 2>/dev/null || true
  chown "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_ZSHRC" 2>/dev/null || true
}

write_runtime_shims() {
  local shim_dir="$CAC_DIR/shim-bin"
  mkdir -p "$shim_dir"

  cat > "$shim_dir/uname" <<'EOF'
#!/usr/bin/env bash
real_uname="/usr/bin/uname"
[[ -x "$real_uname" ]] || real_uname="/bin/uname"

if [[ "$#" -eq 0 ]]; then
  printf '%s\n' "${CAC_OS_TYPE:-Linux}"
  exit 0
fi

want_s=0 want_n=0 want_r=0 want_v=0 want_m=0 want_o=0
for arg in "$@"; do
  case "$arg" in
    -a|--all) want_s=1; want_n=1; want_r=1; want_v=1; want_m=1; want_o=1 ;;
    --kernel-name) want_s=1 ;;
    --nodename) want_n=1 ;;
    --kernel-release) want_r=1 ;;
    --kernel-version) want_v=1 ;;
    --machine) want_m=1 ;;
    --operating-system) want_o=1 ;;
    -[snrvmo]*)
      flags="${arg#-}"
      while [[ -n "$flags" ]]; do
        ch="${flags:0:1}"
        flags="${flags:1}"
        case "$ch" in
          s) want_s=1 ;;
          n) want_n=1 ;;
          r) want_r=1 ;;
          v) want_v=1 ;;
          m) want_m=1 ;;
          o) want_o=1 ;;
          *) exec "$real_uname" "$@" ;;
        esac
      done
      ;;
    *) exec "$real_uname" "$@" ;;
  esac
done

out=()
[[ "$want_s" -eq 1 ]] && out+=("${CAC_OS_TYPE:-Linux}")
[[ "$want_n" -eq 1 ]] && out+=("${CAC_HOSTNAME:-localhost}")
[[ "$want_r" -eq 1 ]] && out+=("${CAC_OS_RELEASE:-6.6.31-boris}")
[[ "$want_v" -eq 1 ]] && out+=("#1 SMP PREEMPT_DYNAMIC")
[[ "$want_m" -eq 1 ]] && out+=("$("$real_uname" -m 2>/dev/null || echo x86_64)")
[[ "$want_o" -eq 1 ]] && out+=("GNU/Linux")
printf '%s\n' "${out[*]}"
EOF

  cat > "$shim_dir/cat" <<'EOF'
#!/usr/bin/env bash
real_cat="/bin/cat"

if [[ "$#" -eq 1 && "$1" != -* ]]; then
  case "$1" in
    /etc/os-release|/usr/lib/os-release)
      printf 'PRETTY_NAME="%s"\n' "${CAC_OS_PRETTY_NAME:-Debian GNU/Linux 12 (bookworm)}"
      printf 'NAME="%s"\n' "${CAC_OS_VERSION:-Debian GNU/Linux}"
      printf 'VERSION_ID="%s"\n' "${CAC_LINUX_DISTRO_VERSION:-12}"
      printf 'VERSION="%s"\n' "${CAC_OS_VERSION:-Debian GNU/Linux 12}"
      printf 'ID=%s\n' "${CAC_LINUX_DISTRO_ID:-debian}"
      exit 0
      ;;
    /proc/version)
      printf '%s\n' "${CAC_PROC_VERSION:-}"
      exit 0
      ;;
    /proc/sys/kernel/osrelease)
      printf '%s\n' "${CAC_OS_RELEASE:-6.6.31-boris}"
      exit 0
      ;;
    /etc/machine-id|/var/lib/dbus/machine-id)
      if [[ -n "${CAC_MACHINE_ID:-}" ]]; then
        printf '%s\n' "$CAC_MACHINE_ID"
        exit 0
      fi
      ;;
    /proc/1/cgroup|/proc/self/cgroup|/proc/thread-self/cgroup)
      printf '%s\n' "${CAC_CGROUP_TEXT:-0::/}"
      exit 0
      ;;
    /proc/1/mountinfo|/proc/self/mountinfo|/proc/thread-self/mountinfo)
      printf '%s\n' "${CAC_MOUNTINFO_TEXT:-24 23 0:1 / / rw,relatime - ext4 /dev/root rw}"
      exit 0
      ;;
  esac
fi

exec "$real_cat" "$@"
EOF

  cat > "$shim_dir/hostname" <<'EOF'
#!/usr/bin/env bash
if [[ "$#" -eq 0 ]]; then
  printf '%s\n' "${CAC_HOSTNAME:-localhost}"
  exit 0
fi
exec /bin/hostname "$@"
EOF

  cat > "$shim_dir/whoami" <<'EOF'
#!/usr/bin/env bash
if [[ "$#" -eq 0 ]]; then
  printf '%s\n' "${CAC_USERNAME:-${USER:-unknown}}"
  exit 0
fi
exec /usr/bin/whoami "$@"
EOF

  cat > "$shim_dir/id" <<'EOF'
#!/usr/bin/env bash
if [[ "$#" -eq 1 ]]; then
  case "$1" in
    -u) printf '%s\n' "${CAC_UID:-$(/usr/bin/id -u)}"; exit 0 ;;
    -g) printf '%s\n' "${CAC_GID:-$(/usr/bin/id -g)}"; exit 0 ;;
    -un) printf '%s\n' "${CAC_USERNAME:-${USER:-$(/usr/bin/id -un)}}"; exit 0 ;;
    -gn) printf '%s\n' "${CAC_USERNAME:-${USER:-$(/usr/bin/id -gn)}}"; exit 0 ;;
  esac
fi
exec /usr/bin/id "$@"
EOF

  chmod 0755 "$shim_dir"/uname "$shim_dir"/cat "$shim_dir"/hostname "$shim_dir"/whoami "$shim_dir"/id
  chown -R "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$shim_dir" 2>/dev/null || true
}

prepend_fingerprint_options() {
  local hook="/usr/local/bin/fingerprint-hook.js"
  [[ -f "$hook" ]] || return 0

  case " ${NODE_OPTIONS:-} " in
    *" --require $hook "*) ;;
    *) export NODE_OPTIONS="--require $hook ${NODE_OPTIONS:-}" ;;
  esac

  case " ${BUN_OPTIONS:-} " in
    *" --preload $hook "*) ;;
    *) export BUN_OPTIONS="--preload $hook ${BUN_OPTIONS:-}" ;;
  esac
}

ensure_hostname_hosts_entry() {
  local host_name="${1:-}" lan_ip="" kernel_hn=""
  [[ -n "$host_name" ]] || return 0
  lan_ip="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {sub(/\/.*/, "", $4); print $4; exit}' || true)"
  kernel_hn="$(/bin/hostname 2>/dev/null || true)"
  {
    printf '127.0.0.1 localhost\n'
    if [[ -n "$kernel_hn" && "$kernel_hn" != "$host_name" && "$kernel_hn" != "localhost" ]]; then
      printf '127.0.0.1 %s %s\n' "$host_name" "$kernel_hn"
    else
      printf '127.0.0.1 %s\n' "$host_name"
    fi
    [[ -n "$lan_ip" ]] && printf '%s %s\n' "$lan_ip" "$host_name"
  } > /etc/hosts 2>/dev/null || true
}

configure_ssh_password() {
  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0
  mkdir -p "${PROFILE_HOME}/.ssh"
  chmod 700 "${PROFILE_HOME}/.ssh"
  chown -R "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "${PROFILE_HOME}/.ssh" 2>/dev/null || true
  printf '%s:%s\n' "$CAC_FAKE_USER" "$CAC_SSH_PASSWORD" | chpasswd
  unset CAC_SSH_PASSWORD
}

configure_root_password() {
  mkdir -p /run/cac
  if [[ -n "${CAC_ROOT_PASSWORD_HASH:-}" ]]; then
    printf 'root:%s\n' "$CAC_ROOT_PASSWORD_HASH" | chpasswd -e
    printf 'password-protected\n' > /run/cac/sudo-mode
  elif [[ -n "${CAC_ROOT_PASSWORD:-}" ]]; then
    printf 'root:%s\n' "$CAC_ROOT_PASSWORD" | chpasswd
    printf 'password-protected\n' > /run/cac/sudo-mode
  else
    passwd -l root >/dev/null 2>&1 || true
    printf 'locked\n' > /run/cac/sudo-mode
  fi
  chmod 0644 /run/cac/sudo-mode
  unset CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH
}

write_sshd_config() {
  mkdir -p /etc/ssh/sshd_config.d
  cat > /etc/ssh/sshd_config.d/cac.conf <<EOF
Port ${CAC_SSH_CONTAINER_PORT}
AddressFamily inet
ListenAddress 0.0.0.0
PermitRootLogin no
PasswordAuthentication yes
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
AllowUsers ${CAC_FAKE_USER}
UsePAM yes
UseDNS no
ClientAliveInterval 60
ClientAliveCountMax 3
X11Forwarding no
PrintMotd no
EOF
}

start_sshd() {
  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0
  command -v sshd >/dev/null 2>&1 || { echo "CAC_ENABLE_SSH=1 but sshd is not installed" >&2; exit 1; }

  mkdir -p /run/sshd
  chmod 0755 /run/sshd
  write_sshd_config
  local host_key_dir="${CAC_SSH_HOST_KEY_DIR:-/root/.cac-ssh-host-keys}"
  local key_type key_file
  mkdir -p "$host_key_dir"
  chmod 0700 "$host_key_dir"
  for key_type in rsa ecdsa ed25519; do
    key_file="$host_key_dir/ssh_host_${key_type}_key"
    if [[ ! -s "$key_file" ]]; then
      ssh-keygen -q -t "$key_type" -N '' -f "$key_file"
    fi
    chmod 0600 "$key_file"
    chmod 0644 "${key_file}.pub"
  done
  configure_ssh_password
  if pgrep -x sshd >/dev/null 2>&1; then
    _SSHD_PID="$(pgrep -xo sshd)"
  else
    rm -f /run/sshd.pid
    /usr/sbin/sshd \
      -p "$CAC_SSH_CONTAINER_PORT" \
      -o "PidFile=/run/sshd.pid" \
      -o "HostKey=${host_key_dir}/ssh_host_rsa_key" \
      -o "HostKey=${host_key_dir}/ssh_host_ecdsa_key" \
      -o "HostKey=${host_key_dir}/ssh_host_ed25519_key"
    _SSHD_PID="$(cat /run/sshd.pid 2>/dev/null || true)"
  fi
  [[ -n "$_SSHD_PID" ]] && kill -0 "$_SSHD_PID" 2>/dev/null || { echo "SSH service failed to start" >&2; exit 1; }
}

prepare_desktop_dirs() {
  DESKTOP_XDG_RUNTIME_DIR="/run/user/${CURRENT_RUNTIME_UID}"
  DESKTOP_DBUS_SOCKET="${DESKTOP_XDG_RUNTIME_DIR}/bus"
  DESKTOP_DBUS_ADDR="unix:path=${DESKTOP_DBUS_SOCKET}"
  mkdir -p /tmp/.X11-unix /run/user /run/dbus /var/lib/dbus
  chown root:root /tmp/.X11-unix 2>/dev/null || true
  chmod 1777 /tmp/.X11-unix 2>/dev/null || true
  mkdir -p "$DESKTOP_XDG_RUNTIME_DIR" "$PROFILE_HOME/.config/openbox"
  chown "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$DESKTOP_XDG_RUNTIME_DIR" "$PROFILE_HOME/.config/openbox" 2>/dev/null || true
  chmod 0700 "$DESKTOP_XDG_RUNTIME_DIR" 2>/dev/null || true
}

start_desktop_xvfb() {
  local disp_num="${CAC_DISPLAY#:}"
  disp_num="${disp_num%%.*}"
  command -v Xvfb >/dev/null 2>&1 || { echo "CAC_ENABLE_DESKTOP=1 but Xvfb is not installed" >&2; return 1; }
  rm -f "/tmp/.X${disp_num}-lock" "/tmp/.X11-unix/X${disp_num}"
  setpriv --reuid="$CURRENT_RUNTIME_UID" --regid="$CURRENT_RUNTIME_GID" --init-groups \
    env HOME="$PROFILE_HOME" USER="$CAC_FAKE_USER" LOGNAME="$CAC_FAKE_USER" \
        XDG_RUNTIME_DIR="$DESKTOP_XDG_RUNTIME_DIR" \
        TZ="${TZ:-Asia/Tokyo}" LANG="${LANG:-ja_JP.UTF-8}" LC_ALL="${LC_ALL:-ja_JP.UTF-8}" \
    /usr/bin/Xvfb "$CAC_DISPLAY" -screen 0 "$CAC_SCREEN_RESOLUTION" \
        -ac +extension GLX +render -noreset -nolisten tcp \
    >"${DESKTOP_XDG_RUNTIME_DIR}/xvfb.log" 2>&1 &
  _XVFB_PID=$!

  local _i
  for _i in $(seq 1 50); do
    kill -0 "$_XVFB_PID" 2>/dev/null || { echo "Xvfb exited unexpectedly" >&2; return 1; }
    if xdpyinfo -display "$CAC_DISPLAY" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  echo "Xvfb failed to become ready on ${CAC_DISPLAY}" >&2
  return 1
}

start_desktop_dbus() {
  command -v dbus-daemon >/dev/null 2>&1 || { echo "CAC_ENABLE_DESKTOP=1 but dbus-daemon is not installed" >&2; return 1; }
  rm -f "$DESKTOP_DBUS_SOCKET"
  setpriv --reuid="$CURRENT_RUNTIME_UID" --regid="$CURRENT_RUNTIME_GID" --init-groups \
    env HOME="$PROFILE_HOME" USER="$CAC_FAKE_USER" LOGNAME="$CAC_FAKE_USER" \
        XDG_RUNTIME_DIR="$DESKTOP_XDG_RUNTIME_DIR" \
        DISPLAY="$CAC_DISPLAY" \
        TZ="${TZ:-Asia/Tokyo}" LANG="${LANG:-ja_JP.UTF-8}" LC_ALL="${LC_ALL:-ja_JP.UTF-8}" \
    /usr/bin/dbus-daemon --session --address="$DESKTOP_DBUS_ADDR" --nofork --nopidfile \
    >"${DESKTOP_XDG_RUNTIME_DIR}/dbus.log" 2>&1 &
  _DBUS_PID=$!

  local _i
  for _i in $(seq 1 30); do
    kill -0 "$_DBUS_PID" 2>/dev/null || { echo "D-Bus session daemon exited unexpectedly" >&2; return 1; }
    if [[ -S "$DESKTOP_DBUS_SOCKET" ]]; then
      return 0
    fi
    sleep 0.1
  done
  echo "D-Bus session socket failed to appear at ${DESKTOP_DBUS_SOCKET}" >&2
  return 1
}

start_desktop_openbox() {
  command -v openbox >/dev/null 2>&1 || { echo "CAC_ENABLE_DESKTOP=1 but openbox is not installed" >&2; return 1; }
  setpriv --reuid="$CURRENT_RUNTIME_UID" --regid="$CURRENT_RUNTIME_GID" --init-groups \
    env HOME="$PROFILE_HOME" USER="$CAC_FAKE_USER" LOGNAME="$CAC_FAKE_USER" \
        PATH="${CAC_DIR}/shim-bin:${PROFILE_HOME}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        XDG_RUNTIME_DIR="$DESKTOP_XDG_RUNTIME_DIR" \
        DBUS_SESSION_BUS_ADDRESS="$DESKTOP_DBUS_ADDR" \
        DISPLAY="$CAC_DISPLAY" \
        XDG_SESSION_TYPE="x11" \
        XDG_CURRENT_DESKTOP="Openbox" \
        TZ="${TZ:-Asia/Tokyo}" LANG="${LANG:-ja_JP.UTF-8}" LC_ALL="${LC_ALL:-ja_JP.UTF-8}" LANGUAGE="${LANGUAGE:-ja_JP:ja}" \
    /usr/bin/openbox \
    >"${DESKTOP_XDG_RUNTIME_DIR}/openbox.log" 2>&1 &
  _OPENBOX_PID=$!

  local _i
  for _i in $(seq 1 30); do
    kill -0 "$_OPENBOX_PID" 2>/dev/null || { echo "Openbox exited unexpectedly" >&2; return 1; }
    if xprop -display "$CAC_DISPLAY" -root _NET_SUPPORTING_WM_CHECK >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  kill -0 "$_OPENBOX_PID" 2>/dev/null
}

start_desktop_session() {
  [[ "$CAC_ENABLE_DESKTOP" == "1" ]] || return 0
  prepare_desktop_dirs
  start_desktop_xvfb
  start_desktop_dbus
  start_desktop_openbox
}

CURRENT_RUNTIME_UID="$CAC_FAKE_UID"
CURRENT_RUNTIME_GID="$CAC_FAKE_GID"

detect_runtime_identity() {
  CURRENT_RUNTIME_UID="${CAC_RUNTIME_UID:-$CAC_FAKE_UID}"
  CURRENT_RUNTIME_GID="${CAC_RUNTIME_GID:-$CAC_FAKE_GID}"
}

prepare_runtime_user() {
  detect_runtime_identity
  local current_uid current_gid current_group_name target_group_name owner_marker desired_owner current_owner
  if ! id -u "$CAC_FAKE_USER" >/dev/null 2>&1; then
    target_group_name="$(getent group "$CURRENT_RUNTIME_GID" 2>/dev/null | cut -d: -f1 || true)"
    if [[ -z "$target_group_name" ]]; then
      groupadd -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" 2>/dev/null || true
    fi
    useradd -M -d "$PROFILE_HOME" -o -u "$CURRENT_RUNTIME_UID" -g "$CURRENT_RUNTIME_GID" -s "$CAC_FAKE_SHELL" "$CAC_FAKE_USER" 2>/dev/null || true
    usermod -aG sudo "$CAC_FAKE_USER" 2>/dev/null || true
  fi

  current_uid="$(id -u "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_UID")"
  current_gid="$(id -g "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_GID")"
  current_group_name="$(id -gn "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_USER")"

  if [[ "$CURRENT_RUNTIME_GID" != "$current_gid" ]]; then
    target_group_name="$(getent group "$CURRENT_RUNTIME_GID" 2>/dev/null | cut -d: -f1 || true)"
    if [[ -n "$target_group_name" ]]; then
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" 2>/dev/null || true
    else
      groupmod -o -g "$CURRENT_RUNTIME_GID" "$current_group_name" 2>/dev/null || true
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" 2>/dev/null || true
    fi
  fi
  [[ "$CURRENT_RUNTIME_UID" != "$current_uid" ]] && usermod -o -u "$CURRENT_RUNTIME_UID" "$CAC_FAKE_USER" 2>/dev/null || true

  usermod -d "$PROFILE_HOME" -s "$CAC_FAKE_SHELL" "$CAC_FAKE_USER" 2>/dev/null || true
  printf 'Defaults !fqdn\nDefaults rootpw\nDefaults timestamp_timeout=0\n%s ALL=(ALL:ALL) ALL\n' "$CAC_FAKE_USER" > /etc/sudoers.d/90-cac-runtime-user
  chmod 0440 /etc/sudoers.d/90-cac-runtime-user

  owner_marker="$PROFILE_HOME/.cac-runtime-owner"
  desired_owner="${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}"
  current_owner="$(cat "$owner_marker" 2>/dev/null || true)"
  if [[ "$current_owner" != "$desired_owner" ]]; then
    echo "Preparing runtime home ownership: ${PROFILE_HOME} -> ${desired_owner}"
    chown -R "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_HOME" 2>/dev/null || true
    printf '%s\n' "$desired_owner" > "$owner_marker" 2>/dev/null || true
    chown "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$owner_marker" 2>/dev/null || true
  fi
  [[ -f "$CAC_RUNTIME_ENV_FILE" ]] && chown "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$CAC_RUNTIME_ENV_FILE" 2>/dev/null || true
}

repair_runtime_home_permissions() {
  local uid_gid="${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}" path
  mkdir -p \
    "$PROFILE_HOME" "$PROFILE_HOME/.local" "$PROFILE_HOME/.local/bin" \
    "$PROFILE_HOME/.cache" "$PROFILE_HOME/.config" "$PROFILE_HOME/.claude" "$PROFILE_HOME/.codex" "$PROFILE_HOME/.gemini" "$PROFILE_HOME/.cac"

  chown -R "$uid_gid" \
    "$PROFILE_HOME/.local" "$PROFILE_HOME/.cache" "$PROFILE_HOME/.config" \
    "$PROFILE_HOME/.claude" "$PROFILE_HOME/.codex" "$PROFILE_HOME/.gemini" "$PROFILE_HOME/.cac" 2>/dev/null || true
  [[ -d "$PROFILE_HOME/.ssh" ]] && chown -R "$uid_gid" "$PROFILE_HOME/.ssh" 2>/dev/null || true

  for path in \
    "$PROFILE_HOME" "$PROFILE_BASHRC" "$PROFILE_PROFILE" "$PROFILE_BASH_PROFILE" \
    "$PROFILE_ZSHRC" "$PROFILE_ZPROFILE" "$PROFILE_ZSHENV" \
    "$PROFILE_HOME/.tmux.conf" "$PROFILE_HOME/.claude.json" "$CAC_RUNTIME_ENV_FILE"
  do
    [[ -e "$path" || -L "$path" ]] || continue
    chown -h "$uid_gid" "$path" 2>/dev/null || true
  done

  chmod 0750 "$PROFILE_HOME" 2>/dev/null || true
  chmod -R u+rwX,g+rwX \
    "$PROFILE_HOME/.local" "$PROFILE_HOME/.cache" "$PROFILE_HOME/.config" \
    "$PROFILE_HOME/.claude" "$PROFILE_HOME/.codex" "$PROFILE_HOME/.gemini" "$PROFILE_HOME/.cac" 2>/dev/null || true

  [[ -f "$CAC_RUNTIME_ENV_FILE" ]] && chmod 0600 "$CAC_RUNTIME_ENV_FILE" 2>/dev/null || true
  [[ -f "$PROFILE_HOME/.claude.json" ]] && chmod 0600 "$PROFILE_HOME/.claude.json" 2>/dev/null || true
  [[ -f "$PROFILE_HOME/.claude/.credentials.json" ]] && chmod 0600 "$PROFILE_HOME/.claude/.credentials.json" 2>/dev/null || true
  [[ -f "$PROFILE_HOME/.codex/auth.json" ]] && chmod 0600 "$PROFILE_HOME/.codex/auth.json" 2>/dev/null || true
  [[ -d "$PROFILE_HOME/.ssh" ]] && chmod 0700 "$PROFILE_HOME/.ssh" 2>/dev/null || true
  [[ -f "$PROFILE_HOME/.ssh/authorized_keys" ]] && chmod 0600 "$PROFILE_HOME/.ssh/authorized_keys" 2>/dev/null || true
}

hide_container_traces() {
  rm -f /.dockerenv /run/.containerenv 2>/dev/null || true
}

if [[ "$DISABLE_IPV6" == "1" ]]; then
  sysctl -w net.ipv6.conf.all.disable_ipv6=1 2>/dev/null || true
  sysctl -w net.ipv6.conf.default.disable_ipv6=1 2>/dev/null || true
  sysctl -w net.ipv6.conf.lo.disable_ipv6=1 2>/dev/null || true
  for _v6 in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
    [[ -w "$_v6" ]] && printf '1\n' > "$_v6" 2>/dev/null || true
  done
fi

configure_lan_gateway
ensure_profile_home

if [[ "$CAC_ENABLE_SSH" == "1" && ( -z "$CAC_SSH_PASSWORD" || "$CAC_SSH_PASSWORD" == "cherny" ) ]]; then
  echo "CAC_SSH_PASSWORD is missing or still uses the legacy default; run cac docker setup or start to persist a generated password" >&2
  exit 1
fi

hide_container_traces

export HOME="$PROFILE_HOME"
export CAC_DIR="$HOME/.cac"
export ENVS_DIR="$CAC_DIR/envs"
export USER="$CAC_FAKE_USER"
export LOGNAME="$CAC_FAKE_USER"
export SHELL="$CAC_FAKE_SHELL"
export TERM="$CAC_FAKE_TERM"

detect_runtime_identity
migrate_root_state
prepare_runtime_user
configure_root_password
repair_runtime_home_permissions
ensure_claude_binary
ensure_agy_binary

_GEO_TZ="" _GEO_LANG=""
if [[ -n "$CAC_GATEWAY_IP" ]]; then
  echo "Detecting exit geolocation..."
  _geo_tmp="$(mktemp)"
  if detect_exit_geo > "$_geo_tmp"; then
    # shellcheck disable=SC1090
    source "$_geo_tmp"
    _GEO_TZ="${TZ:-}"
    _GEO_LANG="${LANG:-}"
    [[ -n "$_GEO_TZ" ]] && echo "Geo: ${_GEO_TZ} / ${_GEO_LANG}"
  fi
  rm -f "$_geo_tmp"
fi

_env_dir="$ENVS_DIR/$CAC_PROFILE"
if [[ ! -f "$_env_dir/uuid" ]]; then
  echo "Creating profile: $CAC_PROFILE"
  mkdir -p "$_env_dir"
  uuidgen | tr '[:lower:]' '[:upper:]'                > "$_env_dir/uuid"
  uuidgen | tr '[:upper:]' '[:lower:]'                > "$_env_dir/stable_id"
  python3 -c "import os; print(os.urandom(32).hex())" > "$_env_dir/user_id"
  uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]'    > "$_env_dir/machine_id"
  echo "boris-$(uuidgen | cut -d- -f1 | tr '[:upper:]' '[:lower:]')" > "$_env_dir/hostname"
  printf 'd8:bb:c1:%02x:%02x:%02x' $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) > "$_env_dir/mac_address"
  echo "${_GEO_TZ:-Asia/Tokyo}"    > "$_env_dir/tz"
  echo "${_GEO_LANG:-ja_JP.UTF-8}" > "$_env_dir/lang"
fi

# Refresh persisted tz/lang when live geo detection succeeded
[[ -n "$_GEO_TZ" ]] && echo "$_GEO_TZ" > "$_env_dir/tz"
[[ -n "$_GEO_LANG" ]] && echo "$_GEO_LANG" > "$_env_dir/lang"

printf '%s\n' "$CAC_FAKE_USER" > "$_env_dir/username"
printf '%s\n' "$CAC_FAKE_UID" > "$_env_dir/uid"
printf '%s\n' "$CAC_FAKE_GID" > "$_env_dir/gid"
printf '%s\n' "$CAC_FAKE_HOME" > "$_env_dir/home_dir"
printf '%s\n' "$CAC_FAKE_SHELL" > "$_env_dir/shell_path"
printf '%s\n' "$CAC_FAKE_OS_TYPE" > "$_env_dir/os_type"
printf '%s\n' "$CAC_FAKE_OS_RELEASE" > "$_env_dir/os_release"
printf '%s\n' "$CAC_FAKE_OS_VERSION" > "$_env_dir/os_version"
printf '%s\n' "$CAC_FAKE_OS_PRETTY_NAME" > "$_env_dir/os_pretty_name"
printf '%s\n' "$CAC_FAKE_DISTRO_ID" > "$_env_dir/linux_distro_id"
printf '%s\n' "$CAC_FAKE_DISTRO_VERSION" > "$_env_dir/linux_distro_version"
printf '%s\n' "$CAC_FAKE_PROC_VERSION" > "$_env_dir/proc_version"
printf '%s\n' "$CAC_FAKE_CGROUP_TEXT" > "$_env_dir/cgroup_text"
printf '%s\n' "$CAC_FAKE_MOUNTINFO_TEXT" > "$_env_dir/mountinfo_text"
rm -f "$_env_dir/proxy"

echo "$CAC_PROFILE" > "$CAC_DIR/current"
rm -f "$CAC_DIR/stopped"

CAC_HOSTNAME="$(cat "$_env_dir/hostname" 2>/dev/null)"
CAC_MAC="$(cat "$_env_dir/mac_address" 2>/dev/null)"
CAC_MACHINE_ID="$(cat "$_env_dir/machine_id" 2>/dev/null)"
export CAC_HOSTNAME CAC_MAC CAC_MACHINE_ID
export CAC_USERNAME="$CAC_FAKE_USER"
export CAC_UID="$CAC_FAKE_UID"
export CAC_GID="$CAC_FAKE_GID"
export CAC_HOME="$CAC_FAKE_HOME"
export CAC_SHELL="$CAC_FAKE_SHELL"
export CAC_OS_TYPE="$CAC_FAKE_OS_TYPE"
export CAC_OS_RELEASE="$CAC_FAKE_OS_RELEASE"
export CAC_OS_VERSION="$CAC_FAKE_OS_VERSION"
export CAC_OS_PRETTY_NAME="$CAC_FAKE_OS_PRETTY_NAME"
export CAC_LINUX_DISTRO_ID="$CAC_FAKE_DISTRO_ID"
export CAC_LINUX_DISTRO_VERSION="$CAC_FAKE_DISTRO_VERSION"
export CAC_PROC_VERSION="$CAC_FAKE_PROC_VERSION"
TZ="$(cat "$_env_dir/tz" 2>/dev/null || echo Asia/Tokyo)"
LANG="$(cat "$_env_dir/lang" 2>/dev/null || echo ja_JP.UTF-8)"
export TZ LANG
export LC_ALL="$LANG"
case "$LANG" in
  ja_JP.UTF-8) export LANGUAGE="ja_JP:ja" ;;
  *) export LANGUAGE="${LANG%%.*}" ;;
esac
ACCEPT_LANGUAGE="$(accept_language_for_locale "$LANG")"
export ACCEPT_LANGUAGE

hostname "$CAC_HOSTNAME" 2>/dev/null || true
printf '%s\n' "$CAC_HOSTNAME" > /etc/hostname 2>/dev/null || true
ensure_hostname_hosts_entry "$CAC_HOSTNAME"

# Apply real system timezone, locale, and machine-id so native binaries (not just Node/shims) match.
if [[ -f "/usr/share/zoneinfo/${TZ}" ]]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime 2>/dev/null || true
  printf '%s\n' "$TZ" > /etc/timezone 2>/dev/null || true
fi
printf 'LANG=%s\nLC_ALL=%s\n' "$LANG" "$LC_ALL" > /etc/default/locale 2>/dev/null || true
if [[ -n "${CAC_MACHINE_ID:-}" ]]; then
  printf '%s\n' "$CAC_MACHINE_ID" > /etc/machine-id 2>/dev/null || true
  mkdir -p /var/lib/dbus 2>/dev/null || true
  printf '%s\n' "$CAC_MACHINE_ID" > /var/lib/dbus/machine-id 2>/dev/null || true
fi

if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
  prepare_desktop_dirs
fi

CAC_RUNTIME_ENV_TMP="$(mktemp "${PROFILE_HOME}/.cac-env.XXXXXX")"
printf '# Generated by workstation entrypoint.\n' > "$CAC_RUNTIME_ENV_TMP"

append_runtime_export CAC_HOSTNAME "$CAC_HOSTNAME"
append_runtime_export CAC_MAC "$CAC_MAC"
append_runtime_export CAC_MACHINE_ID "$CAC_MACHINE_ID"
append_runtime_export CAC_USERNAME "$CAC_USERNAME"
append_runtime_export CAC_UID "$CAC_UID"
append_runtime_export CAC_GID "$CAC_GID"
append_runtime_export CAC_HOME "$CAC_HOME"
append_runtime_export CAC_SHELL "$CAC_SHELL"
append_runtime_export CAC_OS_TYPE "$CAC_OS_TYPE"
append_runtime_export CAC_OS_RELEASE "$CAC_OS_RELEASE"
append_runtime_export CAC_OS_VERSION "$CAC_OS_VERSION"
append_runtime_export CAC_OS_PRETTY_NAME "$CAC_OS_PRETTY_NAME"
append_runtime_export CAC_LINUX_DISTRO_ID "$CAC_LINUX_DISTRO_ID"
append_runtime_export CAC_LINUX_DISTRO_VERSION "$CAC_LINUX_DISTRO_VERSION"
append_runtime_export CAC_PROC_VERSION "$CAC_PROC_VERSION"
append_runtime_export CAC_CGROUP_TEXT "$CAC_FAKE_CGROUP_TEXT"
append_runtime_export CAC_MOUNTINFO_TEXT "$CAC_FAKE_MOUNTINFO_TEXT"
append_runtime_export HOME "$HOME"
append_runtime_export USER "$USER"
append_runtime_export LOGNAME "$LOGNAME"
append_runtime_export SHELL "$SHELL"
printf 'export TERM="${TERM:-%s}"\n' "${TERM:-xterm-256color}" >> "$CAC_RUNTIME_ENV_TMP"
append_runtime_export TZ "$TZ"
append_runtime_export LANG "$LANG"
append_runtime_export LC_ALL "$LC_ALL"
append_runtime_export LANGUAGE "$LANGUAGE"
append_runtime_export ACCEPT_LANGUAGE "$ACCEPT_LANGUAGE"
append_runtime_export CAC_ENABLE_SSH "$CAC_ENABLE_SSH"
append_runtime_export CAC_SSH_CONTAINER_PORT "$CAC_SSH_CONTAINER_PORT"
append_runtime_export PLAYWRIGHT_BROWSERS_PATH "${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"
append_runtime_export NODE_PATH "${NODE_PATH:-/usr/local/lib/node_modules}"
append_runtime_export CHROME_DEVEL_SANDBOX "${CHROME_DEVEL_SANDBOX:-/usr/local/libexec/chrome-sandbox}"
printf 'export CLAUDE_CODE_SHELL="${CLAUDE_CODE_SHELL:-/usr/bin/bash}"\n' >> "$CAC_RUNTIME_ENV_TMP"
printf 'export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"\n' >> "$CAC_RUNTIME_ENV_TMP"
append_runtime_export CAC_ENABLE_DESKTOP "$CAC_ENABLE_DESKTOP"
if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
  append_runtime_export DISPLAY "$CAC_DISPLAY"
  append_runtime_export XDG_RUNTIME_DIR "$DESKTOP_XDG_RUNTIME_DIR"
  append_runtime_export DBUS_SESSION_BUS_ADDRESS "$DESKTOP_DBUS_ADDR"
  append_runtime_export XDG_SESSION_TYPE "x11"
  append_runtime_export XDG_CURRENT_DESKTOP "Openbox"
else
  append_runtime_unset DISPLAY
  append_runtime_unset DBUS_SESSION_BUS_ADDRESS
  append_runtime_unset XDG_SESSION_TYPE
  append_runtime_unset XDG_CURRENT_DESKTOP
fi

cat >> "$CAC_RUNTIME_ENV_TMP" <<EOF
_cac_clean_path="\$(printf '%s' "\${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}" | tr ':' '\n' | awk '\$0 != "" && \$0 != "/root/.local/bin" && \$0 != "${PROFILE_HOME}/.local/bin" && \$0 != "${CAC_DIR}/shim-bin" && !seen[\$0]++' | paste -sd ':' -)"
export PATH="${CAC_DIR}/shim-bin:${PROFILE_HOME}/.local/bin\${_cac_clean_path:+:\${_cac_clean_path}}"
unset _cac_clean_path
EOF

for _u in \
  HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy \
  PROXY_URI CAC_SINGBOX_CONFIG_B64 SINGBOX_ENABLE CAC_SSH_PASSWORD CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH CAC_GATEWAY_IP \
  TERM_PROGRAM STY KONSOLE_VERSION GNOME_TERMINAL_SERVICE XTERM_VERSION VTE_VERSION \
  TERMINATOR_UUID KITTY_WINDOW_ID ALACRITTY_LOG TILIX_ID WT_SESSION SESSIONNAME \
  MSYSTEM ConEmuANSI ConEmuPID ConEmuTask WSL_DISTRO_NAME TERMINAL_EMULATOR \
  VSCODE_GIT_ASKPASS_MAIN CURSOR_TRACE_ID VisualStudioVersion __CFBundleIdentifier
do
  append_runtime_unset "$_u"
done

echo "Preparing runtime user..."
prepare_runtime_user
echo "Writing runtime shims..."
write_runtime_shims
export PATH="$CAC_DIR/shim-bin:$PROFILE_HOME/.local/bin:$PATH"
prepend_fingerprint_options
configure_zsh_defaults_if_selected
append_runtime_export CAC_EFFECTIVE_UID "$CURRENT_RUNTIME_UID"
append_runtime_export CAC_EFFECTIVE_GID "$CURRENT_RUNTIME_GID"
append_runtime_export CAC_RUNTIME_USER "$CAC_FAKE_USER"
append_runtime_export WORKSPACES_ROOT "/workspace"
append_runtime_export NODE_OPTIONS "${NODE_OPTIONS:-}"
append_runtime_export BUN_OPTIONS "${BUN_OPTIONS:-}"

chown "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$CAC_RUNTIME_ENV_TMP" 2>/dev/null || true
chmod 0600 "$CAC_RUNTIME_ENV_TMP" 2>/dev/null || true
mv -f "$CAC_RUNTIME_ENV_TMP" "$CAC_RUNTIME_ENV_FILE"
CAC_RUNTIME_ENV_TMP=""

migrate_root_state
sync_shell_rc
repair_runtime_home_permissions

[[ "$HEALTHCHECK" == "1" ]] && echo "Startup checks available via: cac-check"

echo "Starting SSH service..."
start_sshd

if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
  echo "Starting virtual desktop (${CAC_DISPLAY}, ${CAC_SCREEN_RESOLUTION})..."
  start_desktop_session
fi

mkdir -p "$(dirname "$CAC_RUNTIME_READY_FILE")"
printf '%s\n' "$CAC_RUNTIME_INSTANCE_ID" > "$CAC_RUNTIME_READY_FILE"
chmod 0644 "$CAC_RUNTIME_READY_FILE"

_KEEPALIVE_PID=""
_shutdown() {
  local status=$?
  trap - EXIT INT TERM
  rm -f "$CAC_RUNTIME_READY_FILE"
  [[ -n "$_KEEPALIVE_PID" ]] && kill -TERM "$_KEEPALIVE_PID" 2>/dev/null || true
  [[ -n "$_OPENBOX_PID" ]] && kill -TERM "$_OPENBOX_PID" 2>/dev/null || true
  [[ -n "$_DBUS_PID" ]] && kill -TERM "$_DBUS_PID" 2>/dev/null || true
  [[ -n "$_XVFB_PID" ]] && kill -TERM "$_XVFB_PID" 2>/dev/null || true
  [[ -n "$_SSHD_PID" ]] && kill -TERM "$_SSHD_PID" 2>/dev/null || true
  exit "$status"
}
trap _shutdown EXIT INT TERM

echo "Runtime ready for ${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}."
while true; do
  if [[ "$CAC_ENABLE_SSH" == "1" ]] && ! kill -0 "$_SSHD_PID" 2>/dev/null; then
    echo "SSH service exited; stopping container for automatic recovery" >&2
    exit 1
  fi
  if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
    if [[ -z "$_XVFB_PID" ]] || ! kill -0 "$_XVFB_PID" 2>/dev/null; then
      echo "Xvfb exited; restarting virtual desktop..." >&2
      [[ -n "$_XVFB_PID" ]] && wait "$_XVFB_PID" 2>/dev/null || true
      if [[ -n "$_OPENBOX_PID" ]]; then
        kill -TERM "$_OPENBOX_PID" 2>/dev/null || true
        wait "$_OPENBOX_PID" 2>/dev/null || true
      fi
      _OPENBOX_PID=""
      start_desktop_xvfb || true
      start_desktop_openbox || true
    elif [[ -z "$_OPENBOX_PID" ]] || ! kill -0 "$_OPENBOX_PID" 2>/dev/null; then
      echo "Openbox exited; restarting window manager..." >&2
      [[ -n "$_OPENBOX_PID" ]] && wait "$_OPENBOX_PID" 2>/dev/null || true
      start_desktop_openbox || true
    fi
    if [[ -z "$_DBUS_PID" ]] || ! kill -0 "$_DBUS_PID" 2>/dev/null; then
      echo "D-Bus session exited; restarting..." >&2
      [[ -n "$_DBUS_PID" ]] && wait "$_DBUS_PID" 2>/dev/null || true
      start_desktop_dbus || true
    fi
  fi
  sleep 2 &
  _KEEPALIVE_PID=$!
  wait "$_KEEPALIVE_PID" || true
done
