# shellcheck shell=bash
# shellcheck disable=SC2154
# Stage 20: runtime env helpers, gateway/geo detection, agent seed installers, shell/tmux/zsh defaults, and shims.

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
  local gw="${CAC_GATEWAY_IP:-}" lan_dev="" lan_cidr="" bridge_ip=""
  [[ -n "$gw" ]] || return 0
  if ! [[ "$gw" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Invalid CAC_GATEWAY_IP: ${gw}" >&2
    exit 1
  fi
  lan_dev="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $2; exit}' || true)"
  lan_cidr="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $4; exit}' || true)"
  if [[ -z "$lan_dev" ]]; then
    echo "Failed to detect LAN interface for gateway ${gw}" >&2
    exit 1
  fi
  if ! ip -4 route replace default via "$gw" dev "$lan_dev"; then
    echo "Failed to configure default route via ${gw} on ${lan_dev}" >&2
    exit 1
  fi
  # Block direct L2 probing of the Docker internal bridge's host-side IP (typically .1) (N3).
  if [[ -n "$lan_cidr" && "$lan_cidr" == */* ]]; then
    local _ip_part="${lan_cidr%/*}" _pfx="${lan_cidr#*/}" _o1 _o2 _o3 _o4 _ip_int _mask _net_int _gw_int
    if [[ "$_pfx" =~ ^[0-9]+$ && "$_pfx" -le 30 ]]; then
      IFS='.' read -r _o1 _o2 _o3 _o4 <<<"$_ip_part"
      if [[ "$_o1" =~ ^[0-9]+$ && "$_o2" =~ ^[0-9]+$ && "$_o3" =~ ^[0-9]+$ && "$_o4" =~ ^[0-9]+$ ]]; then
        _ip_int=$(( ((10#$_o1 << 24) | (10#$_o2 << 16) | (10#$_o3 << 8) | 10#$_o4) ))
        if (( _pfx == 0 )); then
          _mask=0
        else
          _mask=$(( (0xFFFFFFFF << (32 - _pfx)) & 0xFFFFFFFF ))
        fi
        _net_int=$(( _ip_int & _mask ))
        _gw_int=$(( _net_int + 1 ))
        bridge_ip="$(( (_gw_int >> 24) & 255 )).$(( (_gw_int >> 16) & 255 )).$(( (_gw_int >> 8) & 255 )).$(( _gw_int & 255 ))"
      fi
    fi
    if [[ -n "$bridge_ip" && "$bridge_ip" != "$gw" && "$bridge_ip" != "${lan_cidr%/*}" ]]; then
      ip -4 route replace unreachable "${bridge_ip}/32" 2>/dev/null || true
    fi
  fi
  printf 'nameserver %s\noptions ndots:0 timeout:2 attempts:2\n' "$gw" > /etc/resolv.conf
}

detect_exit_geo() {
  setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs --bounding-set=-all -- \
    env -i PATH="/usr/local/bin:/usr/bin:/bin" timeout 6 python3 - <<'PY' 2>/dev/null || true
import json, os, queue, re, sys, threading, time, urllib.request

MAX_GEO_BYTES = 65536
TZ_RE = re.compile(r"^[A-Za-z0-9_+.-]+(?:/[A-Za-z0-9_+.-]+){0,3}$")
CC_LANG = {
    "JP": "ja_JP.UTF-8", "US": "en_US.UTF-8", "GB": "en_GB.UTF-8",
    "AU": "en_AU.UTF-8", "CA": "en_US.UTF-8", "SG": "en_US.UTF-8",
    "KR": "ko_KR.UTF-8", "TW": "zh_TW.UTF-8", "HK": "zh_TW.UTF-8",
    "DE": "de_DE.UTF-8", "FR": "fr_FR.UTF-8",
}
CC_DEFAULT_TZ = {
    "JP": "Asia/Tokyo", "US": "America/New_York", "GB": "Europe/London",
    "AU": "Australia/Sydney", "CA": "America/Toronto", "SG": "Asia/Singapore",
    "KR": "Asia/Seoul", "TW": "Asia/Taipei", "HK": "Asia/Hong_Kong",
    "DE": "Europe/Berlin", "FR": "Europe/Paris",
}

def sanitize_tz(raw: str, cc: str) -> str | None:
    tz = (raw or "").strip()
    if tz and ".." not in tz and TZ_RE.match(tz):
        if not os.path.isdir("/usr/share/zoneinfo") or os.path.isfile(os.path.join("/usr/share/zoneinfo", tz)):
            return tz
    fallback = CC_DEFAULT_TZ.get(cc)
    if fallback and (not os.path.isdir("/usr/share/zoneinfo") or os.path.isfile(os.path.join("/usr/share/zoneinfo", fallback))):
        return fallback
    return None

def probe(url: str):
    req = urllib.request.Request(url, headers={"User-Agent": "curl/8.5"})
    with urllib.request.urlopen(req, timeout=4) as resp:
        body = resp.read(MAX_GEO_BYTES + 1)
        if len(body) > MAX_GEO_BYTES:
            raise ValueError("geolocation response exceeded 64KiB")
        data = json.loads(body.decode("utf-8"))
    if not isinstance(data, dict):
        return None
    if "success" in data and not data.get("success"):
        return None
    tz_field = data.get("timezone")
    tz = tz_field.get("id") if isinstance(tz_field, dict) else tz_field
    raw_country = data.get("country")
    fallback_cc = raw_country.strip() if isinstance(raw_country, str) and len(raw_country.strip()) == 2 else ""
    cc = str(data.get("country_code") or fallback_cc).strip().upper()
    if cc:
        clean_tz = sanitize_tz(str(tz or ""), cc)
        if clean_tz:
            return (clean_tz, CC_LANG.get(cc, "en_US.UTF-8"))
    return None

urls = ("https://ipwho.is/", "https://ipapi.co/json/", "https://ipinfo.io/json")
result_q: queue.Queue[tuple[str, str] | None] = queue.Queue()

def worker(url: str) -> None:
    try:
        res = probe(url)
    except Exception:
        res = None
    result_q.put(res)

for u in urls:
    threading.Thread(target=worker, args=(u,), daemon=True).start()

deadline = time.monotonic() + 4.5
finished = 0
while finished < len(urls):
    rem = deadline - time.monotonic()
    if rem <= 0:
        break
    try:
        res = result_q.get(timeout=rem)
    except queue.Empty:
        break
    finished += 1
    if res:
        tz, lang = res
        print(f"{tz}|{lang}")
        sys.stdout.flush()
        os._exit(0)
sys.stdout.flush()
os._exit(0)
PY
}

accept_language_for_locale() {
  case "${1:-ja_JP.UTF-8}" in
    ja_JP*) printf 'ja,en-US;q=0.9,en;q=0.8\n' ;;
    ko_KR*) printf 'ko,en-US;q=0.9,en;q=0.8\n' ;;
    zh_TW*) printf 'zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    de_DE*) printf 'de-DE,de;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    fr_FR*) printf 'fr-FR,fr;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    en_GB*) printf 'en-GB,en;q=0.9\n' ;;
    en_AU*) printf 'en-AU,en;q=0.9\n' ;;
    *)      printf 'en-US,en;q=0.9\n' ;;
  esac
}

version_gt() {
  local raw_a="${1:-}" raw_b="${2:-}" tok=""
  local -a pa=() pb=()
  while [[ "$raw_a" =~ ([0-9]+)(.*) ]]; do
    tok="${BASH_REMATCH[1]}"
    raw_a="${BASH_REMATCH[2]}"
    pa+=("$((10#$tok))")
  done
  while [[ "$raw_b" =~ ([0-9]+)(.*) ]]; do
    tok="${BASH_REMATCH[1]}"
    raw_b="${BASH_REMATCH[2]}"
    pb+=("$((10#$tok))")
  done
  (( ${#pa[@]} > 0 && ${#pb[@]} > 0 )) || return 1
  local i=0 min_len=${#pa[@]}
  (( ${#pb[@]} < min_len )) && min_len=${#pb[@]}
  for (( i = 0; i < min_len; i++ )); do
    if (( pa[i] > pb[i] )); then
      return 0
    elif (( pa[i] < pb[i] )); then
      return 1
    fi
  done
  (( ${#pa[@]} > ${#pb[@]} ))
}

ensure_claude_binary() {
  local seed_dir="/usr/local/share/cac-claude-seed"
  local seed_ver="" seed_bin="" target_dir="$PROFILE_HOME/.local/share/claude/versions" target_link="$PROFILE_HOME/.local/bin/claude"
  local need_seed=0 repair_target=0 cur_target="" cur_ver=""

  [[ -f "${seed_dir}/version" ]] || return 0
  seed_ver="$(tr -d '[:space:]' < "${seed_dir}/version")"
  [[ -n "$seed_ver" ]] || return 0
  seed_bin="${seed_dir}/versions/${seed_ver}"
  [[ -x "$seed_bin" ]] || return 0
  local effective_seed_ver="$seed_ver"
  case "$effective_seed_ver" in
    cached|bundled|*[!0-9A-Za-z._-]*)
      effective_seed_ver="$(timeout 5 "$seed_bin" --version 2>/dev/null | awk '{print $1}' | tr -cd '0-9A-Za-z._-' || true)"
      effective_seed_ver="${effective_seed_ver:-$seed_ver}"
      ;;
  esac
  if [[ ! "$effective_seed_ver" =~ [0-9] ]]; then
    local probed_seed_ver=""
    probed_seed_ver="$(timeout 5 "$seed_bin" --version 2>/dev/null | awk '{print $1}' | tr -cd '0-9A-Za-z._-' || true)"
    [[ -n "$probed_seed_ver" ]] && effective_seed_ver="$probed_seed_ver"
  fi

  [[ -L "$PROFILE_HOME/.local/bin" ]] && rm -f "$PROFILE_HOME/.local/bin"
  [[ -L "$PROFILE_HOME/.local/share" ]] && rm -f "$PROFILE_HOME/.local/share"
  [[ -L "$PROFILE_HOME/.local/share/claude" ]] && rm -f "$PROFILE_HOME/.local/share/claude"
  [[ -L "$target_dir" ]] && rm -f "$target_dir"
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
      if ! timeout 5 "$cur_target" --version >/dev/null 2>&1; then
        if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
          need_seed=1
          repair_target=1
        fi
      else
        if [[ ! "$cur_ver" =~ [0-9] ]]; then
          cur_ver="$(timeout 5 "$cur_target" --version 2>/dev/null | awk '{print $1}' | tr -cd '0-9A-Za-z._-' || true)"
        fi
        if [[ -z "$cur_ver" ]]; then
          if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
            need_seed=1
            repair_target=1
          fi
        elif version_gt "$effective_seed_ver" "$cur_ver"; then
          need_seed=1
        fi
      fi
    elif ! timeout 5 "$cur_target" --version >/dev/null 2>&1; then
      if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
        need_seed=1
        repair_target=1
      fi
    fi
  elif ! timeout 5 "$target_link" --version >/dev/null 2>&1; then
    if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
      need_seed=1
      repair_target=1
    fi
  fi

  if [[ "$need_seed" == "1" ]]; then
    local target_ver="$effective_seed_ver"
    [[ "$target_ver" =~ [0-9] ]] || target_ver="$seed_ver"
    local target_bin="${target_dir}/${target_ver}"
    [[ -L "$target_bin" ]] && rm -f "$target_bin"
    if [[ "$repair_target" == "1" || ! -x "$target_bin" ]] || ! timeout 5 "$target_bin" --version >/dev/null 2>&1; then
      if [[ ! -x "$target_bin" ]] || timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
        cp "$seed_bin" "${target_bin}.tmp.$$"
        chmod 0755 "${target_bin}.tmp.$$"
        mv -f "${target_bin}.tmp.$$" "$target_bin"
      fi
    fi
    ln -sfn "$target_bin" "$target_link"
  fi

  # Prune stale old Claude binaries (>300 MB each) keeping up to 2 versions total
  # (the active target plus at most 1 newest fallback version).
  local active_real="" target_dir_real="" max_other=2 other_kept=0 f=""
  active_real="$(readlink -f "$target_link" 2>/dev/null || true)"
  target_dir_real="$(readlink -f "$target_dir" 2>/dev/null || printf '%s' "$target_dir")"
  if [[ -n "$active_real" && -f "$active_real" && "$(dirname "$active_real")" == "$target_dir_real" ]]; then
    max_other=1
  fi
  while IFS= read -r f; do
    [[ -n "$f" && -f "$f" && ! -L "$f" ]] || continue
    local f_real=""
    f_real="$(readlink -f "$f" 2>/dev/null || printf '%s' "$f")"
    if [[ -n "$active_real" && "$f_real" == "$active_real" ]]; then
      continue
    fi
    if (( other_kept < max_other )); then
      other_kept=$((other_kept + 1))
    else
      rm -f "$f" 2>/dev/null || true
    fi
  done < <(
    {
      find "$target_dir" -maxdepth 1 -type f ! -name '*.tmp.*' -name '*[0-9]*' 2>/dev/null | sort -Vr
      find "$target_dir" -maxdepth 1 -type f ! -name '*.tmp.*' ! -name '*[0-9]*' 2>/dev/null | sort -Vr
    }
  )
}

ensure_agy_binary() {
  local seed_dir="/usr/local/share/cac-agy-seed"
  local seed_ver="" seed_bin="${seed_dir}/agy" target_bin="$PROFILE_HOME/.local/bin/agy"
  local need_seed=0 cur_ver=""

  [[ -x "$seed_bin" ]] || return 0
  [[ -f "${seed_dir}/version" ]] && seed_ver="$(tr -d '[:space:]' < "${seed_dir}/version" 2>/dev/null || true)"
  case "$seed_ver" in
    ""|cached|bundled)
      seed_ver="$(timeout 5 "$seed_bin" --version 2>/dev/null | head -n1 | tr -cd '0-9A-Za-z._-' || true)"
      ;;
  esac
  [[ -L "$PROFILE_HOME/.local/bin" ]] && rm -f "$PROFILE_HOME/.local/bin"
  mkdir -p "$PROFILE_HOME/.local/bin"

  local ver_cache="${PROFILE_HOME}/.local/share/cac-agy-ver.cache"
  local cur_sig="" cached_sig="" cached_ver=""
  if [[ -L "$target_bin" ]]; then
    rm -f "$target_bin"
    need_seed=1
  elif [[ ! -x "$target_bin" ]]; then
    need_seed=1
  else
    cur_sig="$(stat -c '%i:%s:%Y:%y' "$target_bin" 2>/dev/null || true)"
    if [[ -n "$cur_sig" && -f "$ver_cache" && ! -L "$ver_cache" ]]; then
      IFS='|' read -r cached_sig cached_ver < "$ver_cache" 2>/dev/null || true
    fi
    if [[ -n "$cur_sig" && "$cur_sig" == "$cached_sig" && -n "$cached_ver" ]]; then
      cur_ver="$cached_ver"
      if [[ -n "$seed_ver" ]] && version_gt "$seed_ver" "$cur_ver"; then
        need_seed=1
      fi
    else
      local ver_out="" ver_rc=0
      ver_out="$(timeout 5 "$target_bin" --version 2>/dev/null)" || ver_rc=$?
      cur_ver="$(printf '%s\n' "$ver_out" | head -n1 | tr -cd '0-9A-Za-z._-' || true)"
      if [[ "$ver_rc" -ne 0 || -z "$cur_ver" ]]; then
        if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
          need_seed=1
        fi
      else
        if [[ -n "$cur_sig" ]]; then
          mkdir -p "${PROFILE_HOME}/.local/share" 2>/dev/null || true
          printf '%s|%s\n' "$cur_sig" "$cur_ver" > "${ver_cache}.tmp.$$" 2>/dev/null \
            && mv -f "${ver_cache}.tmp.$$" "$ver_cache" 2>/dev/null || rm -f "${ver_cache}.tmp.$$" 2>/dev/null || true
        fi
        if [[ -n "$seed_ver" ]] && version_gt "$seed_ver" "$cur_ver"; then
          need_seed=1
        fi
      fi
    fi
  fi

  if [[ "$need_seed" == "1" ]]; then
    [[ -L "$target_bin" ]] && rm -f "$target_bin"
    cp "$seed_bin" "${target_bin}.tmp.$$"
    chmod 0755 "${target_bin}.tmp.$$"
    mv -f "${target_bin}.tmp.$$" "$target_bin"
    cur_sig="$(stat -c '%i:%s:%Y:%y' "$target_bin" 2>/dev/null || true)"
    if [[ -n "$cur_sig" && -n "$seed_ver" ]]; then
      mkdir -p "${PROFILE_HOME}/.local/share" 2>/dev/null || true
      printf '%s|%s\n' "$cur_sig" "$seed_ver" > "${ver_cache}.tmp.$$" 2>/dev/null \
        && mv -f "${ver_cache}.tmp.$$" "$ver_cache" 2>/dev/null || rm -f "${ver_cache}.tmp.$$" 2>/dev/null || true
    fi
  fi
}

write_root_env_file() {
  local root_tmp
  mkdir -p "$CAC_SYSTEM_ENV_DIR"
  chown root:root "$CAC_SYSTEM_ENV_DIR"
  chmod 0755 "$CAC_SYSTEM_ENV_DIR"
  root_tmp="$(mktemp "${CAC_SYSTEM_ENV_DIR}/.root.env.XXXXXX")"
  {
    printf '# Generated by workstation entrypoint for root shells only.\n'
    printf '%s\n' 'if [ -r /proc/self/status ]; then _cac_um=""; while IFS= read -r _cac_um; do case "$_cac_um" in Umask:*) break ;; esac; done < /proc/self/status; case "$_cac_um" in Umask:*[[:blank:]]0000|Umask:*[[:blank:]]000) umask 022 ;; esac; unset _cac_um; else case "$(umask 2>/dev/null || true)" in 0000|000) umask 022 ;; esac; fi'
    printf 'export HOME=%s\n' "$(shell_quote "/root")"
    printf 'export USER=%s\n' "$(shell_quote "root")"
    printf 'export LOGNAME=%s\n' "$(shell_quote "root")"
    printf 'export PATH=%s\n' "$(shell_quote "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")"
    printf 'export TERM="${TERM:-xterm-256color}"\n'
    printf 'export TZ=%s\n' "$(shell_quote "${TZ:-Asia/Tokyo}")"
    printf 'export LANG=%s\n' "$(shell_quote "${LANG:-ja_JP.UTF-8}")"
    printf 'export LC_ALL=%s\n' "$(shell_quote "${LC_ALL:-ja_JP.UTF-8}")"
    printf 'export LANGUAGE=%s\n' "$(shell_quote "${LANGUAGE:-ja_JP:ja}")"
    local _u
    for _u in \
      HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy \
      PROXY_URI CAC_SINGBOX_CONFIG_B64 SINGBOX_ENABLE CAC_SSH_PASSWORD CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH CAC_GATEWAY_IP
    do
      printf 'unset %s\n' "$_u"
    done
  } > "$root_tmp"
  chown root:root "$root_tmp"
  chmod 0600 "$root_tmp"
  mv -f "$root_tmp" "$CAC_ROOT_ENV_FILE"
}

sync_shell_rc() {
  local rc
  # Root shell rc files only ever source root-owned /etc/cac/root.env.
  for rc in /root/.bashrc /root/.profile /root/.zshrc /root/.zprofile; do
    if [[ -L "$rc" ]]; then
      rm -f "$rc"
    fi
    touch "$rc"
    sed -i '/\.cac-env/d' "$rc" 2>/dev/null || true
    grep -q '/etc/cac/root\.env' "$rc" 2>/dev/null || \
      printf '[ -r /etc/cac/root.env ] && . /etc/cac/root.env\n' >> "$rc"
    chown root:root "$rc" 2>/dev/null || true
    chmod 0600 "$rc" 2>/dev/null || true
  done

  # Runtime user shell rc files are modified strictly as the runtime user.
  # Prepend a once-only /etc/cac/runtime.env hook at the very top of ~/.bashrc
  # and ~/.zshenv so non-interactive `ssh user@host 'cmd'` and `docker exec`
  # load runtime env before /etc/skel/.bashrc's early `return`, while child
  # bash/zsh scripts inherit the already-loaded environment without clobbering
  # per-command overrides (HOME, DOCKER_HOST, CAC_*, TZ, etc.).
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    old_hook='\''[ "$(/usr/bin/id -u 2>/dev/null)" != "0" ] && [ -r /etc/cac/runtime.env ] && . /etc/cac/runtime.env'\''
    old_top_hook='\''[ -z "${CAC_RUNTIME_USER:-}" ] && [ "$(/usr/bin/id -u 2>/dev/null)" != "0" ] && [ -r /etc/cac/runtime.env ] && . /etc/cac/runtime.env'\''
    top_hook='\''[ -z "${CAC_RUNTIME_USER:-}" ] && [ "${EUID:-$(/usr/bin/id -u 2>/dev/null)}" != "0" ] && [ -r /etc/cac/runtime.env ] && . /etc/cac/runtime.env'\''
    for top_rc in "$1" "$2"; do
      if [[ -L "$top_rc" && ! -e "$top_rc" ]]; then
        rm -f "$top_rc"
      fi
      touch "$top_rc"
      if ! head -n 5 "$top_rc" 2>/dev/null | grep -Fq "$top_hook"; then
        tmp_rc="${top_rc}.tmp.$$"
        {
          printf "%s\n" "$top_hook"
          grep -Fv "$top_hook" "$top_rc" 2>/dev/null | grep -Fv "$old_top_hook" | grep -Fv "$old_hook" || true
        } > "$tmp_rc"
        mv -f "$tmp_rc" "$top_rc"
      fi
    done
    bash_profile="$4"
    shift 2
    old_cac_hook='\''[ -f ~/.cac-env ] && . ~/.cac-env'\''
    new_cac_hook='\''[ -z "${CAC_RUNTIME_USER:-}" ] && [ -f ~/.cac-env ] && . ~/.cac-env'\''
    for rc in "$@"; do
      if [[ -L "$rc" && ! -e "$rc" ]]; then
        rm -f "$rc"
      fi
      touch "$rc"
      if grep -Fxq "$old_cac_hook" "$rc" 2>/dev/null && ! grep -Fq "$new_cac_hook" "$rc" 2>/dev/null; then
        tmp_rc="${rc}.tmp.$$"
        awk -v old="$old_cac_hook" -v repl="$new_cac_hook" '\''$0 == old { print repl; next } { print }'\'' "$rc" > "$tmp_rc"
        mv -f "$tmp_rc" "$rc"
      elif ! grep -q "cac-env" "$rc" 2>/dev/null; then
        printf "%s\n" "$new_cac_hook" >> "$rc"
      fi
    done
    # Ensure Bash login shells that read ~/.bash_profile also source ~/.bashrc.
    if [[ -f "$bash_profile" ]] && ! grep -Eq "(^|[[:space:]])(\\.|source)[[:space:]]+.*\\.bashrc" "$bash_profile" 2>/dev/null; then
      printf "%s\n" "[ -f ~/.bashrc ] && . ~/.bashrc" >> "$bash_profile"
    fi
  ' _ "$PROFILE_BASHRC" "$PROFILE_ZSHENV" \
      "$PROFILE_PROFILE" "$PROFILE_BASH_PROFILE" "$PROFILE_ZSHRC" "$PROFILE_ZPROFILE"

  cat > /etc/profile.d/cac-env.sh <<EOF
if [ "\${EUID:-\$(/usr/bin/id -u 2>/dev/null)}" = "0" ]; then
  [ -r "${CAC_ROOT_ENV_FILE}" ] && . "${CAC_ROOT_ENV_FILE}"
elif [ -z "\${CAC_RUNTIME_USER:-}" ]; then
  [ -r "${CAC_SYSTEM_RUNTIME_ENV_FILE}" ] && . "${CAC_SYSTEM_RUNTIME_ENV_FILE}"
fi
EOF
  chown root:root /etc/profile.d/cac-env.sh
  chmod 0644 /etc/profile.d/cac-env.sh

  # Load runtime.env once for non-login `docker exec -u <user> ... bash -c ...`
  # while keeping root shells untouched, letting cac-check inspect raw caller env,
  # and never clobbering per-command overrides in already-initialized child scripts.
  cat > "${CAC_SYSTEM_ENV_DIR}/bash-env.sh" <<EOF
case "\${0##*/}" in
  cac-check|cac-cpp-check|cat|uname|id|hostname|whoami) ;;
  *)
    if [ -r /proc/self/status ]; then
      _cac_benv_um=""
      while IFS= read -r _cac_benv_um; do
        case "\${_cac_benv_um}" in
          Umask:*) break ;;
        esac
      done < /proc/self/status
      case "\${_cac_benv_um}" in
        Umask:*[[:blank:]]0000|Umask:*[[:blank:]]000) umask 022 ;;
      esac
      unset _cac_benv_um
    else
      case "\$(umask 2>/dev/null || true)" in
        0000|000) umask 022 ;;
      esac
    fi
    if [ -z "\${CAC_RUNTIME_USER:-}" ] && [ "\${EUID:-\$(/usr/bin/id -u 2>/dev/null)}" != "0" ] && [ -r "${CAC_SYSTEM_RUNTIME_ENV_FILE}" ]; then
      . "${CAC_SYSTEM_RUNTIME_ENV_FILE}"
    fi
    ;;
esac
EOF
  chown root:root "${CAC_SYSTEM_ENV_DIR}/bash-env.sh"
  chmod 0644 "${CAC_SYSTEM_ENV_DIR}/bash-env.sh"

  {
    printf 'PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"\n'
    printf 'BASH_ENV="%s/bash-env.sh"\n' "${CAC_SYSTEM_ENV_DIR}"
    printf 'COREPACK_ENABLE_DOWNLOAD_PROMPT="0"\n'
    printf 'UV_LINK_MODE="copy"\n'
    printf 'PLAYWRIGHT_BROWSERS_PATH="%s"\n' "${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"
    printf 'NODE_PATH="%s"\n' "${NODE_PATH:-/usr/local/lib/node_modules}"
    printf 'CHROME_DEVEL_SANDBOX="%s"\n' "${CHROME_DEVEL_SANDBOX:-/usr/local/libexec/chrome-sandbox}"
    if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
      printf 'DISPLAY="%s"\n' "$CAC_DISPLAY"
    fi
  } > /etc/environment
  chown root:root /etc/environment
  chmod 0644 /etc/environment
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
set -g history-limit ${CAC_TMUX_HISTORY_LIMIT:-20000}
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

set -g status-right "#[fg=#a9b1d6]#{user}@#H #[fg=#7dcfff]%Y-%m-%d %H:%M "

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

[ -z "${CAC_RUNTIME_USER:-}" ] && [ -f ~/.cac-env ] && . ~/.cac-env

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
export CLAUDE_CODE_SHELL="${CLAUDE_CODE_SHELL:-/usr/bin/bash}"
export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"
export CMAKE_EXPORT_COMPILE_COMMANDS="${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}"
if command -v ccache >/dev/null 2>&1; then
  export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER:-ccache}"
  export CMAKE_CXX_COMPILER_LAUNCHER="${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}"
fi

# Append common user tool bin directories after shim-bin / ~/.local/bin
for _p in "$HOME/.npm-global/bin" "$HOME/.cargo/bin"; do
  if [[ -d "$_p" ]]; then
    case ":$PATH:" in
      *":$_p:"*) ;;
      *) export PATH="$PATH:$_p" ;;
    esac
  fi
done
unset _p

[[ ! -r ~/.tmux-agnoster.zsh ]] || builtin source ~/.tmux-agnoster.zsh
EOF
}

migrate_default_zshrc() {
  local target="$1" tmp_rc=""
  [[ -f "$target" && ! -L "$target" ]] || return 0
  # Only migrate exact legacy template lines in cac-managed default .zshrc files;
  # preserve all user customizations and custom .zshrc files verbatim.
  [[ "$(head -n 1 "$target" 2>/dev/null || true)" == "# cac-docker-claude default zsh" ]] || return 0
  tmp_rc="${target}.tmp.$$"
  awk '
    $0 == "export CLAUDE_CODE_SHELL=/usr/bin/bash" {
      print "export CLAUDE_CODE_SHELL=\"${CLAUDE_CODE_SHELL:-/usr/bin/bash}\""
      next
    }
    $0 == "export AGY_CLI_AUTO_COMPACT_OVERRIDE=500K" || $0 == "export AGY_CLI_AUTO_COMPACT_OVERRIDE=500k" {
      if (!seen_agy_default) {
        print "export AGY_CLI_AUTO_COMPACT_OVERRIDE=\"${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}\""
        seen_agy_default = 1
      }
      next
    }
    $0 == "export AGY_CLI_AUTO_COMPACT_OVERRIDE=\"${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}\"" {
      if (!seen_agy_default) {
        print $0
        seen_agy_default = 1
      }
      next
    }
    $0 == "export CMAKE_EXPORT_COMPILE_COMMANDS=ON" {
      print "export CMAKE_EXPORT_COMPILE_COMMANDS=\"${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}\""
      next
    }
    $0 == "  export CMAKE_C_COMPILER_LAUNCHER=ccache" {
      print "  export CMAKE_C_COMPILER_LAUNCHER=\"${CMAKE_C_COMPILER_LAUNCHER:-ccache}\""
      next
    }
    $0 == "  export CMAKE_CXX_COMPILER_LAUNCHER=ccache" {
      print "  export CMAKE_CXX_COMPILER_LAUNCHER=\"${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}\""
      next
    }
    $0 == "      *) export PATH=\"$_p:$PATH\" ;;" {
      print "      *) export PATH=\"$PATH:$_p\" ;;"
      next
    }
    { print }
  ' "$target" > "$tmp_rc"
  if ! cmp -s "$target" "$tmp_rc"; then
    mv -f "$tmp_rc" "$target"
  else
    rm -f "$tmp_rc"
  fi
}

should_initialize_zshrc() {
  local target="$1" content=""
  [[ ! -s "$target" ]] && return 0
  content="$(tr -d '\r' < "$target" 2>/dev/null || true)"
  [[ "$content" == "[ -f ~/.cac-env ] && . ~/.cac-env" || "$content" == '[ -z "${CAC_RUNTIME_USER:-}" ] && [ -f ~/.cac-env ] && . ~/.cac-env' ]]
}

configure_zsh_defaults_if_selected() {
  mkdir -p "$PROFILE_HOME"
  [[ -L "$PROFILE_HOME/.tmux.conf" ]] && rm -f "$PROFILE_HOME/.tmux.conf"
  write_default_tmux_conf "$PROFILE_HOME/.tmux.conf"

  case "$(basename "$CAC_FAKE_SHELL")" in
    zsh) ;;
    *) return 0 ;;
  esac

  if [[ ! -e "$PROFILE_HOME/.oh-my-zsh" && ! -L "$PROFILE_HOME/.oh-my-zsh" && -d /usr/local/share/oh-my-zsh ]]; then
    ln -s /usr/local/share/oh-my-zsh "$PROFILE_HOME/.oh-my-zsh"
  fi

  if should_initialize_zshrc "$PROFILE_ZSHRC"; then
    [[ -L "$PROFILE_ZSHRC" ]] && rm -f "$PROFILE_ZSHRC"
    write_default_zshrc "$PROFILE_ZSHRC"
  else
    migrate_default_zshrc "$PROFILE_ZSHRC"
  fi
}

write_runtime_shims() {
  local shim_dir="$CAC_DIR/shim-bin"
  [[ -L "$shim_dir" ]] && rm -f "$shim_dir"
  mkdir -p "$shim_dir"
  local _s
  for _s in uname cat hostname whoami id; do
    [[ -L "$shim_dir/$_s" ]] && rm -f "$shim_dir/$_s"
  done

  cat > "$shim_dir/uname" <<'EOF'
#!/usr/bin/env bash
real_uname="/usr/bin/uname"
[[ -x "$real_uname" ]] || real_uname="/bin/uname"

if [[ "$#" -eq 0 ]]; then
  printf '%s\n' "${CAC_OS_TYPE:-Linux}"
  exit 0
fi

want_s=0 want_n=0 want_r=0 want_v=0 want_m=0 want_p=0 want_i=0 want_o=0 saw_flag=0 end_opts=0
for arg in "$@"; do
  if [[ "$end_opts" -eq 1 ]]; then
    exec -a uname "$real_uname" "$@"
  fi
  case "$arg" in
    --) end_opts=1 ;;
    --help|--version) exec -a uname "$real_uname" "$@" ;;
    -a|--all) want_s=1; want_n=1; want_r=1; want_v=1; want_m=1; want_o=1; saw_flag=1 ;;
    --kernel-name) want_s=1; saw_flag=1 ;;
    --nodename) want_n=1; saw_flag=1 ;;
    --kernel-release) want_r=1; saw_flag=1 ;;
    --kernel-version) want_v=1; saw_flag=1 ;;
    --machine) want_m=1; saw_flag=1 ;;
    --processor) want_p=1; saw_flag=1 ;;
    --hardware-platform) want_i=1; saw_flag=1 ;;
    --operating-system) want_o=1; saw_flag=1 ;;
    -[!-]*)
      flags="${arg#-}"
      while [[ -n "$flags" ]]; do
        ch="${flags:0:1}"
        flags="${flags:1}"
        case "$ch" in
          a) want_s=1; want_n=1; want_r=1; want_v=1; want_m=1; want_o=1; saw_flag=1 ;;
          s) want_s=1; saw_flag=1 ;;
          n) want_n=1; saw_flag=1 ;;
          r) want_r=1; saw_flag=1 ;;
          v) want_v=1; saw_flag=1 ;;
          m) want_m=1; saw_flag=1 ;;
          p) want_p=1; saw_flag=1 ;;
          i) want_i=1; saw_flag=1 ;;
          o) want_o=1; saw_flag=1 ;;
          *) exec -a uname "$real_uname" "$@" ;;
        esac
      done
      ;;
    *) exec -a uname "$real_uname" "$@" ;;
  esac
done

[[ "$saw_flag" -eq 1 ]] || { printf '%s\n' "${CAC_OS_TYPE:-Linux}"; exit 0; }

out=()
kernel_ver="${CAC_KERNEL_VERSION:-}"
if [[ -z "$kernel_ver" && "${CAC_PROC_VERSION:-}" == *" #"* ]]; then
  kernel_ver="#${CAC_PROC_VERSION#* #}"
fi
[[ -n "$kernel_ver" ]] || kernel_ver="#1 SMP PREEMPT_DYNAMIC"
[[ "$want_s" -eq 1 ]] && out+=("${CAC_OS_TYPE:-Linux}")
[[ "$want_n" -eq 1 ]] && out+=("${CAC_HOSTNAME:-localhost}")
[[ "$want_r" -eq 1 ]] && out+=("${CAC_OS_RELEASE:-6.6.31-boris}")
[[ "$want_v" -eq 1 ]] && out+=("$kernel_ver")
if [[ "$want_m" -eq 1 ]]; then
  case "${HOSTTYPE:-}" in
    x86_64|aarch64|arm64|i386|i686|armv7l|riscv64|s390x|ppc64le) out+=("$HOSTTYPE") ;;
    *) out+=("$("$real_uname" -m 2>/dev/null || echo x86_64)") ;;
  esac
fi
[[ "$want_p" -eq 1 ]] && out+=("unknown")
[[ "$want_i" -eq 1 ]] && out+=("unknown")
[[ "$want_o" -eq 1 ]] && out+=("GNU/Linux")
printf '%s\n' "${out[*]}"
EOF

  cat > "$shim_dir/cat" <<'EOF'
#!/usr/bin/env bash
real_cat="/bin/cat"

# Fast path: 0-arg stdin passthrough.
[[ "$#" -eq 0 ]] && exec -a cat "$real_cat"

_is_plain_safe_file() {
  local f="$1"
  [[ "$f" != *".."* && "$f" != */ && "$f" != *".dockerenv"* && "$f" != *".containerenv"* && ! -L "$f" && -f "$f" ]] || return 1
  case "${f##*/}" in
    os-release|lsb-release|issue|issue.net|debian_version|version|osrelease|ostype|hostname|cmdline|machine-id|cgroup|mountinfo|mounts|mtab|mountstats|comm|stat|status|sched|address|.dockerenv|.containerenv)
      return 1
      ;;
  esac
  return 0
}

# Fast path: single plain path argument without flags.
if [[ "$#" -eq 1 && "$1" != -* ]]; then
  if _is_plain_safe_file "$1"; then
    exec -a cat "$real_cat" "$@"
  fi
fi

_escape_os_rel() {
  local s="$1"
  s="${s//$'\r'/ }"
  s="${s//$'\n'/ }"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

_canon_path() {
  local p="$1" abs="" raw_abs="" stripped=""
  [[ -n "$p" && "$p" != "-" ]] || return 1
  if [[ "$p" == /* ]]; then raw_abs="$p"; else raw_abs="${PWD%/}/${p}"; fi
  # Hide traversal attempts through container marker files (e.g. /.dockerenv/.. or /run/.containerenv/x)
  # even if the marker exists on underlying rootfs, so cat prints ENOENT instead of ENOTDIR.
  case "$raw_abs" in
    /.dockerenv|/.dockerenv/*)
      printf '%s' '/.dockerenv'
      return 0
      ;;
    /run/.containerenv|/run/.containerenv/*|/var/run/.containerenv|/var/run/.containerenv/*)
      printf '%s' '/run/.containerenv'
      return 0
      ;;
  esac
  if command -v readlink >/dev/null 2>&1; then
    abs="$(readlink -f -- "$p" 2>/dev/null || true)"
    if [[ -z "$abs" ]]; then
      # If p has a trailing slash or /. on a symlink targeting a hidden marker, still hide it.
      stripped="$p"
      while [[ "$stripped" != "/" && ( "$stripped" == */ || "$stripped" == */. ) ]]; do
        stripped="${stripped%/.}"
        stripped="${stripped%/}"
      done
      if [[ -n "$stripped" && "$stripped" != "$p" ]]; then
        local maybe=""
        maybe="$(readlink -f -- "$stripped" 2>/dev/null || true)"
        case "$maybe" in
          /.dockerenv|/run/.containerenv|/var/run/.containerenv)
            abs="$maybe"
            ;;
        esac
      fi
      [[ -n "$abs" ]] || return 1
    fi
  else
    abs="$raw_abs"
  fi
  while [[ "$abs" =~ ^(/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/root)(/.*)?$ ]]; do
    local root_prefix="${BASH_REMATCH[1]}" root_who="${BASH_REMATCH[2]}" root_rest="${BASH_REMATCH[4]:-/}"
    if [[ "$root_who" != "self" && "$root_who" != "thread-self" && "$root_who" != "$$" ]]; then
      readlink "$root_prefix" >/dev/null 2>&1 || break
    fi
    abs="$root_rest"
  done
  case "$abs" in
    /lib/os-release) abs="/usr/lib/os-release" ;;
    /var/run) abs="/run" ;;
    /var/run/*) abs="/run/${abs#/var/run/}" ;;
    /etc/mtab) abs="/proc/self/mounts" ;;
  esac
  printf '%s' "$abs"
}

_emit_virtual_file() {
  local canon="$1" raw_arg="${2:-}" pretty="" name="" ver_id="" safe_id="" kernel_ver=""
  case "$canon" in
    /.dockerenv|/run/.containerenv)
      return 2
      ;;
  esac
  # Trailing slash or /. requires a directory; virtual files are regular files so let real_cat raise ENOTDIR.
  if [[ -n "$raw_arg" && "$raw_arg" != "/" && ( "$raw_arg" == */ || "$raw_arg" == */. || "$raw_arg" == "." ) ]]; then
    return 1
  fi
  case "$canon" in
    /etc/os-release|/usr/lib/os-release)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      name="${pretty%% [0-9]*}"
      [[ -n "$name" ]] || name="Linux"
      ver_id="${CAC_LINUX_DISTRO_VERSION:-24.04}"
      safe_id="$(printf '%s' "${CAC_LINUX_DISTRO_ID:-ubuntu}" | tr -cd 'A-Za-z0-9._-')"
      printf 'PRETTY_NAME="%s"\n' "$(_escape_os_rel "$pretty")"
      printf 'NAME="%s"\n' "$(_escape_os_rel "$name")"
      if [[ -n "$ver_id" ]]; then
        printf 'VERSION_ID="%s"\n' "$(_escape_os_rel "$ver_id")"
        printf 'VERSION="%s"\n' "$(_escape_os_rel "$ver_id")"
      fi
      [[ -n "$safe_id" ]] && printf 'ID=%s\n' "$safe_id"
      return 0
      ;;
    /etc/lsb-release)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      name="${pretty%% [0-9]*}"
      [[ -n "$name" ]] || name="Linux"
      ver_id="${CAC_LINUX_DISTRO_VERSION:-24.04}"
      printf 'DISTRIB_ID=%s\n' "$(_escape_os_rel "$name")"
      [[ -n "$ver_id" ]] && printf 'DISTRIB_RELEASE=%s\n' "$(_escape_os_rel "$ver_id")"
      printf 'DISTRIB_DESCRIPTION="%s"\n' "$(_escape_os_rel "$pretty")"
      return 0
      ;;
    /etc/issue)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      printf '%s \\n \\l\n' "${pretty//$'\n'/ }"
      return 0
      ;;
    /etc/issue.net)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      printf '%s\n' "${pretty//$'\n'/ }"
      return 0
      ;;
    /etc/debian_version)
      if [[ "${CAC_LINUX_DISTRO_ID:-ubuntu}" == "ubuntu" ]]; then
        printf 'trixie/sid\n'
      else
        printf '%s\n' "${CAC_LINUX_DISTRO_VERSION:-12}"
      fi
      return 0
      ;;
    /proc/version)
      if [[ -n "${CAC_PROC_VERSION:-}" ]]; then
        printf '%s\n' "$CAC_PROC_VERSION"
      else
        printf 'Linux version %s (builder@%s) #1 SMP PREEMPT_DYNAMIC\n' \
          "${CAC_OS_RELEASE:-6.6.31-boris}" "${CAC_USERNAME:-cherny}"
      fi
      return 0
      ;;
    /proc/sys/kernel/osrelease)
      printf '%s\n' "${CAC_OS_RELEASE:-6.6.31-boris}"
      return 0
      ;;
    /proc/sys/kernel/version)
      kernel_ver="${CAC_KERNEL_VERSION:-}"
      if [[ -z "$kernel_ver" && "${CAC_PROC_VERSION:-}" == *" #"* ]]; then
        kernel_ver="#${CAC_PROC_VERSION#* #}"
      fi
      printf '%s\n' "${kernel_ver:-#1 SMP PREEMPT_DYNAMIC}"
      return 0
      ;;
    /proc/sys/kernel/ostype)
      printf '%s\n' "${CAC_OS_TYPE:-Linux}"
      return 0
      ;;
    /proc/sys/kernel/hostname|/etc/hostname)
      printf '%s\n' "${CAC_HOSTNAME:-localhost}"
      return 0
      ;;
    /proc/cmdline)
      printf '%s\n' "${CAC_PROC_CMDLINE:-BOOT_IMAGE=/boot/vmlinuz root=/dev/sda1 ro quiet}"
      return 0
      ;;
    /etc/machine-id|/var/lib/dbus/machine-id)
      if [[ -n "${CAC_MACHINE_ID:-}" ]]; then
        printf '%s\n' "$CAC_MACHINE_ID"
        return 0
      fi
      return 1
      ;;
  esac
  if [[ "$canon" =~ ^/proc/1(/task/1)?/(cmdline|comm|stat|status|sched)$ ]]; then
    local p1_kind="${BASH_REMATCH[2]}" p1_comm="" p1_cmd=""
    p1_comm="$(printf '%s' "${CAC_PROC1_COMM:-systemd}" | tr -cd 'A-Za-z0-9._-')"
    [[ -n "$p1_comm" ]] || p1_comm="systemd"
    p1_cmd="${CAC_PROC1_CMDLINE:-/sbin/init}"
    case "$p1_kind" in
      cmdline)
        printf '%s\0' "$p1_cmd"
        return 0
        ;;
      comm)
        printf '%s\n' "$p1_comm"
        return 0
        ;;
      stat)
        if [[ -r "$canon" ]]; then
          "$real_cat" "$canon" 2>/dev/null | sed -E "1s/^1 \\([^)]*\\)/1 (${p1_comm})/"
          return 0
        fi
        ;;
      status)
        if [[ -r "$canon" ]]; then
          "$real_cat" "$canon" 2>/dev/null | sed -E "s/^Name:[[:space:]].*/Name:\t${p1_comm}/"
          return 0
        fi
        ;;
      sched)
        if [[ -r "$canon" ]]; then
          "$real_cat" "$canon" 2>/dev/null | sed -E "1s/^.* \\([0-9]+,/${p1_comm} (1,/"
          return 0
        fi
        ;;
    esac
  fi
  if [[ "$canon" =~ ^/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/cgroup$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      printf '%s\n' "${CAC_CGROUP_TEXT:-0::/}"
      return 0
    fi
  fi
  if [[ "$canon" =~ ^/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/mountinfo$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      printf '%s\n' "${CAC_MOUNTINFO_TEXT:-24 23 0:1 / / rw,relatime - ext4 /dev/root rw}"
      return 0
    fi
  fi
  if [[ "$canon" =~ ^/proc/((self|thread-self|[0-9]+)(/task/[0-9]+)?/)?mounts$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      if [[ -n "${CAC_MOUNTS_TEXT:-}" ]]; then
        printf '%s\n' "$CAC_MOUNTS_TEXT"
      else
        printf '%s\n' \
          '/dev/root / ext4 rw,relatime 0 0' \
          'proc /proc proc rw,nosuid,nodev,noexec,relatime 0 0' \
          'sysfs /sys sysfs rw,nosuid,nodev,noexec,relatime 0 0' \
          'devtmpfs /dev devtmpfs rw,nosuid,relatime 0 0' \
          'tmpfs /run tmpfs rw,nosuid,nodev,noexec,relatime 0 0'
      fi
      return 0
    fi
  fi
  if [[ "$canon" =~ ^/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/mountstats$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      printf '%s\n' "${CAC_MOUNTSTATS_TEXT:-device /dev/root mounted on / with fstype ext4}"
      return 0
    fi
  fi
  if [[ -n "${CAC_MAC:-}" && "$canon" =~ ^/sys/(class/net|devices/.+/net)/([^/]+)/address$ ]]; then
    local iface="${BASH_REMATCH[2]}"
    if [[ "$iface" != "lo" && ( ! -d /sys/class/net || -e "$canon" ) ]]; then
      printf '%s\n' "${CAC_MAC,,}"
      return 0
    fi
  fi
  return 1
}

# Single non-flag argument fallback (symlink / virtual / non-regular / missing).
if [[ "$#" -eq 1 && "$1" != -* ]]; then
  _c="$(_canon_path "$1" 2>/dev/null || true)"
  if [[ -n "$_c" ]]; then
    _emit_virtual_file "$_c" "$1"
    _rc=$?
    if [[ "$_rc" -eq 0 ]]; then
      exit 0
    elif [[ "$_rc" -eq 2 ]]; then
      printf 'cat: %s: No such file or directory\n' "$1" >&2
      exit 1
    fi
  fi
  exec -a cat "$real_cat" "$@"
fi

# General path: handle flags, `--`, and multiple arguments without bypassing interception.
flags=()
files=()
end_opts=0
for arg in "$@"; do
  if [[ "$end_opts" -eq 0 && "$arg" == "--" ]]; then
    end_opts=1
    continue
  fi
  if [[ "$end_opts" -eq 0 && "$arg" == -* && "$arg" != "-" ]]; then
    flags+=("$arg")
  else
    files+=("$arg")
  fi
done

[[ "${#files[@]}" -gt 0 ]] || exec -a cat "$real_cat" "$@"

need_intercept=0
file_canons=()
for f in "${files[@]}"; do
  if [[ "$f" == "-" ]] || _is_plain_safe_file "$f"; then
    file_canons+=("")
    continue
  fi
  _c="$(_canon_path "$f" 2>/dev/null || true)"
  file_canons+=("$_c")
  [[ -n "$_c" ]] || continue
  if [[ "$need_intercept" -eq 0 ]]; then
    _emit_virtual_file "$_c" "$f" >/dev/null
    _rc=$?
    if [[ "$_rc" -eq 0 || "$_rc" -eq 2 ]]; then
      need_intercept=1
    fi
  fi
done

[[ "$need_intercept" -eq 1 ]] || exec -a cat "$real_cat" "$@"

_stream_files() {
  local status=0 idx=0 f="" _c="" _rc=0
  for (( idx = 0; idx < ${#files[@]}; idx++ )); do
    f="${files[$idx]}"
    if [[ "$f" == "-" ]]; then
      "$real_cat" - || status=1
      continue
    fi
    _c="${file_canons[$idx]:-}"
    if [[ -n "$_c" ]]; then
      _emit_virtual_file "$_c" "$f"
      _rc=$?
      if [[ "$_rc" -eq 0 ]]; then
        continue
      elif [[ "$_rc" -eq 2 ]]; then
        printf 'cat: %s: No such file or directory\n' "$f" >&2
        status=1
        continue
      fi
    fi
    "$real_cat" -- "$f" || status=1
  done
  return "$status"
}

if [[ "${#flags[@]}" -eq 0 ]]; then
  _stream_files
  exit $?
fi

_flag_out="$("$real_cat" "${flags[@]}" /dev/null)" || exit $?
if [[ -n "$_flag_out" ]]; then
  printf '%s\n' "$_flag_out"
  exit 0
fi

_stream_files | "$real_cat" "${flags[@]}" -
_ps=("${PIPESTATUS[@]}")
_rc_stream="${_ps[0]:-0}"
_rc_cat="${_ps[1]:-0}"
if [[ "$_rc_cat" -ne 0 ]]; then
  exit "$_rc_cat"
fi
exit "$_rc_stream"
EOF

  cat > "$shim_dir/hostname" <<'EOF'
#!/usr/bin/env bash
hn="${CAC_HOSTNAME:-localhost}"
if [[ "$#" -eq 0 ]]; then
  printf '%s\n' "$hn"
  exit 0
fi
arg="$1"
if [[ "$#" -eq 1 ]]; then
  case "$arg" in
    --|-f|--fqdn|--long) printf '%s\n' "$hn"; exit 0 ;;
    -s|--short) printf '%s\n' "${hn%%.*}"; exit 0 ;;
    -a|--alias) printf '\n'; exit 0 ;;
    -d|--domain) printf '\n'; exit 0 ;;
    -i|--ip-address)
      ip_addr="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {sub(/\/.*/, "", $4); print $4; exit}' || true)"
      printf '%s\n' "${ip_addr:-127.0.0.1}"
      exit 0
      ;;
    -I|--all-ip-addresses)
      ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {sub(/\/.*/, "", $4); printf "%s ", $4} END {print ""}'
      exit 0
      ;;
  esac
fi
exec -a hostname /bin/hostname "$@"
EOF

  cat > "$shim_dir/whoami" <<'EOF'
#!/usr/bin/env bash
if [[ "$#" -eq 0 || ( "$#" -eq 1 && "$1" == "--" ) ]]; then
  printf '%s\n' "${CAC_USERNAME:-${USER:-unknown}}"
  exit 0
fi
exec -a whoami /usr/bin/whoami "$@"
EOF

  cat > "$shim_dir/id" <<'EOF'
#!/usr/bin/env bash
_resolve_gname() {
  local gid="${1:-}" gname="" _gn="" _gp="" _gg="" _gr=""
  [[ -n "$gid" ]] || gid="${CAC_GID:-$(/usr/bin/id -g)}"
  if [[ -r /etc/group ]]; then
    while IFS=: read -r _gn _gp _gg _gr || [[ -n "$_gn" ]]; do
      if [[ "$_gg" == "$gid" ]]; then
        gname="$_gn"
        break
      fi
    done < /etc/group
  fi
  if [[ -z "$gname" ]]; then
    gname="$(getent group "$gid" 2>/dev/null || true)"
    gname="${gname%%$'\n'*}"
    gname="${gname%%:*}"
  fi
  if [[ -n "$gname" ]]; then
    _GNAME="$gname"
  else
    _GNAME="${CAC_USERNAME:-$(/usr/bin/id -gn)}"
  fi
}

if [[ "$#" -eq 0 || ( "$#" -eq 1 && "$1" == "--" ) ]]; then
  uid="${CAC_UID:-$(/usr/bin/id -u)}"
  gid="${CAC_GID:-$(/usr/bin/id -g)}"
  uname="${CAC_USERNAME:-${USER:-$(/usr/bin/id -un)}}"
  _resolve_gname "$gid"
  gname="$_GNAME"
  raw="$(/usr/bin/id)"
  groups_part="${raw#* groups=}"
  if [[ "$groups_part" != "$raw" ]]; then
    printf 'uid=%s(%s) gid=%s(%s) groups=%s\n' "$uid" "$uname" "$gid" "$gname" "$groups_part"
  else
    printf 'uid=%s(%s) gid=%s(%s) groups=%s(%s)\n' "$uid" "$uname" "$gid" "$gname" "$gid" "$gname"
  fi
  exit 0
fi

want_u=0 want_g=0 want_n=0 end_opts=0
for arg in "$@"; do
  if [[ "$end_opts" -eq 1 ]]; then
    exec -a id /usr/bin/id "$@"
  fi
  case "$arg" in
    --) end_opts=1 ;;
    --user) want_u=1 ;;
    --group) want_g=1 ;;
    --name) want_n=1 ;;
    -[ugn]*)
      flags="${arg#-}"
      while [[ -n "$flags" ]]; do
        ch="${flags:0:1}"
        flags="${flags:1}"
        case "$ch" in
          u) want_u=1 ;;
          g) want_g=1 ;;
          n) want_n=1 ;;
          *) exec -a id /usr/bin/id "$@" ;;
        esac
      done
      ;;
    *) exec -a id /usr/bin/id "$@" ;;
  esac
done

if [[ "$want_u" -eq 1 && "$want_g" -eq 0 ]]; then
  if [[ "$want_n" -eq 1 ]]; then
    printf '%s\n' "${CAC_USERNAME:-${USER:-$(/usr/bin/id -un)}}"
  else
    printf '%s\n' "${CAC_UID:-$(/usr/bin/id -u)}"
  fi
  exit 0
fi
if [[ "$want_g" -eq 1 && "$want_u" -eq 0 ]]; then
  if [[ "$want_n" -eq 1 ]]; then
    _resolve_gname
    printf '%s\n' "$_GNAME"
  else
    printf '%s\n' "${CAC_GID:-$(/usr/bin/id -g)}"
  fi
  exit 0
fi
exec -a id /usr/bin/id "$@"
EOF

  # Prefer direct #!/bin/bash when /bin/bash is bash >= 4 (Linux containers), eliminating
  # an extra /usr/bin/env exec + PATH scan on every shim invocation while keeping macOS
  # host unit tests compatible (where /bin/bash is bash 3.2 without ${var,,}).
  if [[ -x /bin/bash ]] && /bin/bash -c '[[ "${BASH_VERSINFO[0]:-0}" -ge 4 ]]' 2>/dev/null; then
    for _s in uname cat hostname whoami id; do
      {
        printf '#!/bin/bash\n'
        tail -n +2 "$shim_dir/$_s"
      } > "$shim_dir/$_s.tmp" && mv -f "$shim_dir/$_s.tmp" "$shim_dir/$_s"
    done
  fi

  chmod 0755 "$shim_dir"/uname "$shim_dir"/cat "$shim_dir"/hostname "$shim_dir"/whoami "$shim_dir"/id
}

prepend_fingerprint_options() {
  local hook="/usr/local/bin/fingerprint-hook.js"
  [[ -f "$hook" ]] || return 0

  case " ${NODE_OPTIONS:-} " in
    *" --require $hook "*) ;;
    *) export NODE_OPTIONS="--require ${hook}${NODE_OPTIONS:+ ${NODE_OPTIONS}}" ;;
  esac
  # Do not inject BUN_OPTIONS=--preload: compiled Bun executables (e.g. Claude Code)
  # ignore --preload in BUN_OPTIONS and print a noisy warning on interactive TTYs.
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
    if [[ "${CAC_ENABLE_DIND:-0}" == "1" && -n "${CAC_DIND_IP:-}" ]]; then
      printf '%s dind\n' "$CAC_DIND_IP"
    fi
  } > /etc/hosts 2>/dev/null || true
}
