#!/bin/sh
# Isolated Docker-in-Docker sidecar entrypoint for cac-docker-claude.
# Runs on an internal-only LAN (`cac_dind_lan`), routes all egress through `net` gateway,
# disables IPv6, and exposes `dockerd` ONLY over a dedicated Unix socket directory volume.
set -eu
if [ "$(umask 2>/dev/null || true)" = "0000" ] || [ "$(umask 2>/dev/null || true)" = "000" ]; then
  umask 022
fi

CAC_DIND_MODE="${CAC_DIND_MODE:-privileged}"
CAC_DIND_GATEWAY_IP="${CAC_DIND_GATEWAY_IP:-192.168.189.2}"
CAC_DIND_BIP="${CAC_DIND_BIP:-172.26.0.1/16}"
CAC_DIND_POOL_BASE="${CAC_DIND_POOL_BASE:-172.27.0.0/16}"
CAC_DIND_POOL_SIZE="${CAC_DIND_POOL_SIZE:-24}"
CAC_DIND_SOCK_DIR="${CAC_DIND_SOCK_DIR:-/run/cac-dind}"
CAC_DIND_SOCK_UID="${CAC_DIND_SOCK_UID:-${CAC_FAKE_UID:-1000}}"
CAC_DIND_SOCK_GID="${CAC_DIND_SOCK_GID:-${CAC_FAKE_GID:-1001}}"
CAC_DIND_LOG_MAX_SIZE="${CAC_DIND_LOG_MAX_SIZE:-10m}"
CAC_DIND_LOG_MAX_FILE="${CAC_DIND_LOG_MAX_FILE:-3}"
DISABLE_IPV6="${DISABLE_IPV6:-1}"

# Never expose TCP 2375/2376 listeners on the sidecar; control plane is strictly Unix socket.
export DOCKER_TLS_CERTDIR=""

case "$CAC_DIND_MODE" in
  privileged|rootless) ;;
  *)
    echo "error: invalid CAC_DIND_MODE: ${CAC_DIND_MODE} (expected privileged or rootless)" >&2
    exit 1
    ;;
esac

validate_ipv4() {
  printf '%s\n' "$1" | awk -F. 'NF==4 {for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || $i+0<0 || $i+0>255) exit 1; exit 0} {exit 1}'
}

validate_cidr() {
  ip_part="${1%/*}"
  mask_part="${1#*/}"
  [ "$ip_part" != "$1" ] || return 1
  validate_ipv4 "$ip_part" || return 1
  case "$mask_part" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$mask_part" -ge 0 ] && [ "$mask_part" -le 32 ]
}

cidrs_overlap() {
  awk -v a="$1" -v b="$2" '
    function parse(cidr,   p, o, ip, m, size, net) {
      split(cidr, p, "/")
      split(p[1], o, ".")
      ip = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
      m = p[2] + 0
      size = 2 ^ (32 - m)
      net = int(ip / size) * size
      return net " " (net + size - 1)
    }
    BEGIN {
      split(parse(a), r1, " ")
      split(parse(b), r2, " ")
      if (r1[1] <= r2[2] && r2[1] <= r1[2]) exit 0
      exit 1
    }
  '
}

if [ -n "$CAC_DIND_GATEWAY_IP" ] && ! validate_ipv4 "$CAC_DIND_GATEWAY_IP"; then
  echo "error: invalid CAC_DIND_GATEWAY_IP: ${CAC_DIND_GATEWAY_IP}" >&2
  exit 1
fi
validate_cidr "$CAC_DIND_BIP" || { echo "error: invalid CAC_DIND_BIP: ${CAC_DIND_BIP}" >&2; exit 1; }
validate_cidr "$CAC_DIND_POOL_BASE" || { echo "error: invalid CAC_DIND_POOL_BASE: ${CAC_DIND_POOL_BASE}" >&2; exit 1; }
case "$CAC_DIND_POOL_SIZE" in
  ''|*[!0-9]*) echo "error: invalid CAC_DIND_POOL_SIZE: ${CAC_DIND_POOL_SIZE}" >&2; exit 1 ;;
esac
if [ "$CAC_DIND_POOL_SIZE" -lt 8 ] || [ "$CAC_DIND_POOL_SIZE" -gt 30 ]; then
  echo "error: invalid CAC_DIND_POOL_SIZE: ${CAC_DIND_POOL_SIZE} (expected 8-30)" >&2
  exit 1
fi
pool_base_prefix="${CAC_DIND_POOL_BASE#*/}"
if [ "$CAC_DIND_POOL_SIZE" -lt "$pool_base_prefix" ]; then
  echo "error: CAC_DIND_POOL_SIZE (${CAC_DIND_POOL_SIZE}) must be >= prefix of CAC_DIND_POOL_BASE (${CAC_DIND_POOL_BASE})" >&2
  exit 1
fi
if cidrs_overlap "$CAC_DIND_BIP" "$CAC_DIND_POOL_BASE"; then
  echo "error: CAC_DIND_BIP (${CAC_DIND_BIP}) overlaps CAC_DIND_POOL_BASE (${CAC_DIND_POOL_BASE})" >&2
  exit 1
fi
if [ "$CAC_DIND_MODE" = "rootless" ]; then
  if cidrs_overlap "$CAC_DIND_BIP" "10.0.2.0/24" || cidrs_overlap "$CAC_DIND_POOL_BASE" "10.0.2.0/24"; then
    echo "error: DinD bridge/pool overlaps rootless slirp4netns subnet 10.0.2.0/24" >&2
    exit 1
  fi
fi
for peer_cidr in "${CAC_DIND_LAN_SUBNET:-}" "${CAC_LAN_SUBNET:-}" "${TUN_ADDRESS:-}"; do
  [ -n "$peer_cidr" ] || continue
  validate_cidr "$peer_cidr" || continue
  if cidrs_overlap "$CAC_DIND_BIP" "$peer_cidr" || cidrs_overlap "$CAC_DIND_POOL_BASE" "$peer_cidr"; then
    echo "error: DinD bridge/pool (${CAC_DIND_BIP}, ${CAC_DIND_POOL_BASE}) overlaps ${peer_cidr}" >&2
    exit 1
  fi
done
case "$CAC_DIND_SOCK_GID" in
  ''|*[!0-9]*) echo "error: invalid CAC_DIND_SOCK_GID: ${CAC_DIND_SOCK_GID}" >&2; exit 1 ;;
esac
if [ "$CAC_DIND_SOCK_GID" -lt 1 ]; then
  echo "error: invalid CAC_DIND_SOCK_GID: ${CAC_DIND_SOCK_GID} (expected >= 1)" >&2
  exit 1
fi
if ! printf '%s\n' "$CAC_DIND_LOG_MAX_SIZE" | awk '/^[0-9]+[kmgKMG]?$/ && /[1-9]/ { ok=1 } END { exit ok ? 0 : 1 }'; then
  echo "error: invalid CAC_DIND_LOG_MAX_SIZE: ${CAC_DIND_LOG_MAX_SIZE} (expected positive integer with optional k/m/g suffix, e.g. 10m)" >&2
  exit 1
fi
if ! printf '%s\n' "$CAC_DIND_LOG_MAX_FILE" | awk '/^[0-9]+$/ && ($0 + 0) >= 1 { ok=1 } END { exit ok ? 0 : 1 }'; then
  echo "error: invalid CAC_DIND_LOG_MAX_FILE: ${CAC_DIND_LOG_MAX_FILE} (expected positive integer >= 1)" >&2
  exit 1
fi

if [ "$DISABLE_IPV6" = "1" ]; then
  for p in \
    /proc/sys/net/ipv6/conf/all/disable_ipv6 \
    /proc/sys/net/ipv6/conf/default/disable_ipv6 \
    /proc/sys/net/ipv6/conf/lo/disable_ipv6 \
    /proc/sys/net/ipv6/conf/*/disable_ipv6
  do
    { [ -w "$p" ] && printf '1\n' > "$p"; } 2>/dev/null || true
  done
fi

if [ -n "$CAC_DIND_GATEWAY_IP" ]; then
  lan_dev="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $2; exit}' || true)"
  lan_dev="${lan_dev%%@*}"
  lan_cidr="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $4; exit}' || true)"
  lan_ip="${lan_cidr%/*}"
  if [ -n "$lan_dev" ]; then
    ip -4 route replace default via "$CAC_DIND_GATEWAY_IP" dev "$lan_dev" 2>/dev/null || {
      echo "error: failed to set default route via gateway ${CAC_DIND_GATEWAY_IP}" >&2
      exit 1
    }
    # Block direct L2 probing of Docker internal bridge host-side IP (typically .1) so DinD stays fail-closed.
    net_cidr="$(ip -4 route show dev "$lan_dev" proto kernel scope link 2>/dev/null | awk '{print $1; exit}' || true)"
    net_addr="${net_cidr%/*}"
    net_prefix="${net_cidr#*/}"
    if [ -n "$net_addr" ] && [ -n "$net_prefix" ] && [ "$net_prefix" -le 30 ] 2>/dev/null; then
      bridge_ip="$(printf '%s\n' "$net_addr" | awk -F. 'NF==4 {printf "%d.%d.%d.%d\n", $1, $2, $3, $4+1}')"
      if [ -n "$bridge_ip" ] && [ "$bridge_ip" != "$CAC_DIND_GATEWAY_IP" ] && [ "$bridge_ip" != "$lan_ip" ]; then
        ip -4 route replace unreachable "${bridge_ip}/32" 2>/dev/null || true
      fi
    fi
  else
    ip -4 route replace default via "$CAC_DIND_GATEWAY_IP" 2>/dev/null || {
      echo "error: failed to set default route via gateway ${CAC_DIND_GATEWAY_IP}" >&2
      exit 1
    }
  fi
  printf 'nameserver %s\noptions ndots:0 timeout:2 attempts:2\n' "$CAC_DIND_GATEWAY_IP" > /etc/resolv.conf
fi

write_daemon_json() {
  target_path="$1"
  mkdir -p "$(dirname "$target_path")"
  dns_line=""
  if [ -n "$CAC_DIND_GATEWAY_IP" ]; then
    dns_line="  \"dns\": [\"${CAC_DIND_GATEWAY_IP}\"],"
  fi
  {
    printf '{\n'
    printf '  "bip": "%s",\n' "${CAC_DIND_BIP}"
    printf '  "default-address-pools": [\n'
    printf '    {\n'
    printf '      "base": "%s",\n' "${CAC_DIND_POOL_BASE}"
    printf '      "size": %s\n' "${CAC_DIND_POOL_SIZE}"
    printf '    }\n'
    printf '  ],\n'
    if [ -n "$dns_line" ]; then
      printf '%s\n' "$dns_line"
    fi
    printf '  "ipv6": false,\n'
    printf '  "log-driver": "json-file",\n'
    printf '  "log-opts": {\n'
    printf '    "max-size": "%s",\n' "${CAC_DIND_LOG_MAX_SIZE:-10m}"
    printf '    "max-file": "%s"\n' "${CAC_DIND_LOG_MAX_FILE:-3}"
    printf '  },\n'
    printf '  "features": {\n'
    printf '    "buildkit": true\n'
    printf '  },\n'
    buildkit_keep="${CAC_DIND_BUILDKIT_KEEP_STORAGE:-10GB}"
    if ! printf '%s' "$buildkit_keep" | grep -qiE '^[0-9]+(\.[0-9]+)?(B|KB|MB|GB|TB|KiB|MiB|GiB|TiB|K|M|G|T)?$'; then
      echo "warning: invalid CAC_DIND_BUILDKIT_KEEP_STORAGE (${buildkit_keep}); falling back to 10GB" >&2
      buildkit_keep="10GB"
    fi
    printf '  "builder": {\n'
    printf '    "gc": {\n'
    printf '      "enabled": true,\n'
    printf '      "defaultKeepStorage": "%s"\n' "$buildkit_keep"
    printf '    }\n'
    printf '  },\n'
    printf '  "live-restore": false\n'
    printf '}\n'
  } > "$target_path"
}

migrate_rootless_data_dir() {
  _mig_dir="$1"
  _from_uid="$2"
  _from_gid="$3"
  _to_uid="$4"
  _to_gid="$5"
  _mig_mode="${6:-fresh}"
  _tx_id="${7:-}"
  _state_dir="${CAC_DIND_MIG_STATE_DIR:-/var/lib/cac-dind-mig}"
  _mig_dir_real="$(cd -P "$_mig_dir" && pwd)"
  _mig_dev="$(stat -c %d "$_mig_dir_real")"

  # Enforce strict trust boundary for migration state & journals:
  # state directory MUST be absolute, non-symlink, mode 0700, owned by current root/runner UID,
  # and strictly outside the rootless-writable data volume.
  case "$_state_dir" in
    /*) ;;
    *) echo "error: invalid CAC_DIND_MIG_STATE_DIR (must be absolute): ${_state_dir}" >&2; exit 1 ;;
  esac
  if [ -L "$_state_dir" ] || { [ -e "$_state_dir" ] && [ ! -d "$_state_dir" ]; }; then
    echo "error: unsafe CAC_DIND_MIG_STATE_DIR (symlink or non-directory): ${_state_dir}" >&2
    exit 1
  fi
  mkdir -p "$_state_dir"
  if [ "$(id -u)" = "0" ]; then
    chown 0:0 "$_state_dir"
  fi
  chmod 0700 "$_state_dir"
  _state_dir_real="$(cd -P "$_state_dir" && pwd)"
  case "$_state_dir_real" in
    "$_mig_dir_real"|"${_mig_dir_real}/"*)
      echo "error: CAC_DIND_MIG_STATE_DIR must reside outside rootless data volume (${_state_dir_real})" >&2
      exit 1
      ;;
  esac
  _expected_owner="$(id -u)"
  if [ "$(stat -c %u "$_state_dir_real")" != "$_expected_owner" ]; then
    echo "error: CAC_DIND_MIG_STATE_DIR must be owned by UID ${_expected_owner} (${_state_dir_real})" >&2
    exit 1
  fi

  case "$_to_uid" in
    ''|*[!0-9]*) echo "error: invalid migration target UID: ${_to_uid}" >&2; exit 1 ;;
  esac
  case "$_to_gid" in
    ''|*[!0-9]*) echo "error: invalid migration target GID: ${_to_gid}" >&2; exit 1 ;;
  esac
  if [ "$_to_uid" -lt 1 ] || [ "$_to_uid" -ge 100000 ] || [ "$_to_gid" -lt 1 ] || [ "$_to_gid" -ge 100000 ]; then
    echo "error: migration target UID/GID out of rootless range (1-99999): ${_to_uid}:${_to_gid}" >&2
    exit 1
  fi
  if [ -n "$_from_uid" ]; then
    case "$_from_uid" in
      *[!0-9]*) echo "error: invalid migration source UID: ${_from_uid}" >&2; exit 1 ;;
    esac
  fi
  if [ -n "$_from_gid" ]; then
    case "$_from_gid" in
      *[!0-9]*) echo "error: invalid migration source GID: ${_from_gid}" >&2; exit 1 ;;
    esac
  fi

  _state="${_state_dir_real}/.cac-mig.state"
  _state_tmp="${_state}.tmp"
  _modes="${_state_dir_real}/.cac-mig-modes.journal"
  _modes_tmp="${_modes}.tmp"
  _caps="${_state_dir_real}/.cac-mig-caps.journal"
  _caps_tmp="${_caps}.tmp"
  _caps_raw="${_caps}.raw"
  _nl='
'
  _need_uid=0
  _need_gid=0
  if [ -n "$_from_uid" ] && [ "$_from_uid" != "0" ] && [ "$_from_uid" -lt 100000 ] 2>/dev/null && [ "$_from_uid" != "$_to_uid" ]; then
    _need_uid=1
  fi
  if [ -n "$_from_gid" ] && [ "$_from_gid" != "0" ] && [ "$_from_gid" -lt 100000 ] 2>/dev/null && [ "$_from_gid" != "$_to_gid" ]; then
    _need_gid=1
  fi
  if [ "$_need_uid" = "0" ] && [ "$_need_gid" = "0" ]; then
    rm -f "$_state" "$_state_tmp" "$_modes" "$_modes_tmp" "$_caps" "$_caps_tmp" "$_caps_raw"
    return 0
  fi
  echo "info: migrating rootless DinD volume ownership (${_from_uid}:${_from_gid} -> ${_to_uid}:${_to_gid})..." >&2

  if [ "$_mig_mode" = "resume" ]; then
    # Resuming a committed PHASE=migrating transaction: TX_ID is mandatory and journals MUST be regular files matching TX_ID.
    case "$_tx_id" in
      ''|*[!A-Za-z0-9._-]*)
        echo "error: missing or invalid TX_ID while resuming rootless DinD migration" >&2
        exit 1
        ;;
    esac
    if [ ! -f "$_modes" ] || [ -L "$_modes" ]; then
      echo "error: missing modes journal while resuming rootless DinD migration (${_modes})" >&2
      exit 1
    fi
    _modes_hdr="$(sed -n '1p' "$_modes" 2>/dev/null || true)"
    if [ "$_modes_hdr" != "# TX_ID=${_tx_id}" ]; then
      echo "error: modes journal transaction mismatch while resuming rootless DinD migration" >&2
      exit 1
    fi
    if command -v getcap >/dev/null 2>&1 && command -v setcap >/dev/null 2>&1; then
      if [ ! -f "$_caps" ] || [ -L "$_caps" ]; then
        echo "error: missing capabilities journal while resuming rootless DinD migration (${_caps})" >&2
        exit 1
      fi
      _caps_hdr="$(sed -n '1p' "$_caps" 2>/dev/null || true)"
      if [ "$_caps_hdr" != "# TX_ID=${_tx_id}" ]; then
        echo "error: capabilities journal transaction mismatch while resuming rootless DinD migration" >&2
        exit 1
      fi
    elif [ -f "$_caps" ] || [ -L "$_caps" ]; then
      echo "error: getcap/setcap required to resume existing rootless DinD volume migration without stripping file capabilities" >&2
      exit 1
    fi
  else
    # Fresh migration: discard any orphan/partial journals left from an interrupted pre-commit scan,
    # then persist PHASE=scanning with a unique TX_ID BEFORE generating new journals.
    rm -f "$_state" "$_state_tmp" "$_modes" "$_modes_tmp" "$_caps" "$_caps_tmp" "$_caps_raw"
    _tx_id="$(date +%s 2>/dev/null || echo 0)-$$"
    printf 'TX_ID=%s\nPHASE=scanning\nFROM_UID=%s\nFROM_GID=%s\nTO_UID=%s\nTO_GID=%s\n' \
      "$_tx_id" "$_from_uid" "$_from_gid" "$_to_uid" "$_to_gid" > "$_state_tmp"
    mv "$_state_tmp" "$_state"

    # 1. Journal special permission modes and file capabilities using RELATIVE paths (base64-encoded
    # to handle spaces and embedded/trailing newlines) before changing ownership.
    printf '# TX_ID=%s\n' "$_tx_id" > "$_modes_tmp"
    find "$_mig_dir_real" -mindepth 1 -xdev \
      ! -type l \( -perm -4000 -o -perm -2000 -o -perm -1000 \) \
      -exec sh -c 'set -eu; root="$1"; shift; for p do rel="${p#"${root}/"}"; [ -n "$rel" ] && [ "$rel" != "$p" ]; printf "%s %s\n" "$(stat -c %a "$p")" "$(printf "%s" "$rel" | base64 | tr -d "\n")"; done' _ "$_mig_dir_real" {} + >> "$_modes_tmp"
    mv "$_modes_tmp" "$_modes"

    if command -v getcap >/dev/null 2>&1 && command -v setcap >/dev/null 2>&1; then
      printf '# TX_ID=%s\n' "$_tx_id" > "$_caps_tmp"
      # Paths with embedded newlines: inspect one-by-one and strip exact path prefix.
      find "$_mig_dir_real" -mindepth 1 -xdev -type f \
        -path "*${_nl}*" \
        -exec sh -c '
          set -eu
          root="$1"
          shift
          for p do
            out="$(getcap -n "$p")"
            [ -n "$out" ] || continue
            rest="${out#"$p"}"
            rest="${rest# }"
            rest="${rest#= }"
            rid="0"
            case "$rest" in
              *" [rootid="[0-9]*"]")
                rid="${rest##*\[rootid=}"
                rid="${rid%\]}"
                rest="${rest% \[rootid=*}"
                ;;
            esac
            rel="${p#"${root}/"}"
            [ -n "$rel" ] && [ "$rel" != "$p" ]
            printf "%s %s %s\n" "$rid" "$(printf "%s" "$rest" | base64 | tr -d "\n")" "$(printf "%s" "$rel" | base64 | tr -d "\n")"
          done
        ' _ "$_mig_dir_real" {} + >> "$_caps_tmp"
      # Normal paths (no embedded newlines): fast batched getcap scan without hiding find errors in a pipe.
      find "$_mig_dir_real" -mindepth 1 -xdev -type f \
        ! -path "*${_nl}*" \
        -exec getcap -n {} + > "$_caps_raw"
      while IFS= read -r _cap_line; do
        [ -n "$_cap_line" ] || continue
        _rid="0"
        _rest="$_cap_line"
        case "$_rest" in
          *" [rootid="[0-9]*"]")
            _rid="${_rest##*\[rootid=}"
            _rid="${_rid%\]}"
            _rest="${_rest% \[rootid=*}"
            ;;
        esac
        _spec=""
        _path="$_rest"
        while [ "${_path#* }" != "$_path" ]; do
          _tok="${_path##* }"
          _path="${_path% *}"
          if [ -n "$_spec" ]; then
            _spec="${_tok} ${_spec}"
          else
            _spec="${_tok}"
          fi
          if [ -f "$_path" ]; then
            break
          fi
          if [ "${_path% =}" != "$_path" ] && [ -f "${_path% =}" ]; then
            _path="${_path% =}"
            break
          fi
        done
        if [ ! -f "$_path" ] || [ -z "$_spec" ]; then
          echo "error: failed to parse file capability record during rootless volume migration: ${_cap_line}" >&2
          exit 1
        fi
        _rel="${_path#"${_mig_dir_real}/"}"
        if [ -z "$_rel" ] || [ "$_rel" = "$_path" ]; then
          echo "error: capability record outside rootless volume: ${_path}" >&2
          exit 1
        fi
        printf '%s %s %s\n' "$_rid" "$(printf '%s' "$_spec" | base64 | tr -d '\n')" "$(printf '%s' "$_rel" | base64 | tr -d '\n')" >> "$_caps_tmp"
      done < "$_caps_raw"
      rm -f "$_caps_raw"
      mv "$_caps_tmp" "$_caps"
    elif [ -n "$(find "$_mig_dir_real" -mindepth 1 -maxdepth 1 2>/dev/null || true)" ]; then
      echo "error: getcap/setcap required to migrate existing rootless DinD volume without stripping file capabilities" >&2
      exit 1
    fi

    # 2. Commit PHASE=migrating only after both journals are durably in place, before changing ownership.
    printf 'TX_ID=%s\nPHASE=migrating\nFROM_UID=%s\nFROM_GID=%s\nTO_UID=%s\nTO_GID=%s\n' \
      "$_tx_id" "$_from_uid" "$_from_gid" "$_to_uid" "$_to_gid" > "$_state_tmp"
    mv "$_state_tmp" "$_state"
  fi

  # 3. Migrate UID and primary GID separately (-mindepth 1), never touching subordinate IDs (100000+).
  if [ "$_need_uid" = "1" ]; then
    find "$_mig_dir_real" -mindepth 1 -xdev -user "$_from_uid" \
      -exec chown -h "$_to_uid" {} +
  fi
  if [ "$_need_gid" = "1" ]; then
    find "$_mig_dir_real" -mindepth 1 -xdev -group "$_from_gid" \
      -exec chgrp -h "$_to_gid" {} +
  fi

  # 4. Restore journaled special modes (before setcap) and file capabilities (remapping v3 rootid).
  # Every journaled entry MUST be a confined relative path inside $_mig_dir_real with zero symlink
  # traversal and matching filesystem device ID; modes, rootid, and capability specs are strictly validated.
  if [ -f "$_modes" ]; then
    while IFS=' ' read -r _orig_mode _b64_path _extra_tok; do
      case "$_orig_mode" in ''|'#'*) continue ;; esac
      if [ -n "$_extra_tok" ]; then
        echo "error: malformed modes journal record during rootless DinD migration" >&2
        exit 1
      fi
      case "$_orig_mode" in
        [1-7][0-7][0-7][0-7]) ;;
        *)
          echo "error: invalid mode '${_orig_mode}' in rootless DinD migration journal" >&2
          exit 1
          ;;
      esac
      _rel_path="$(printf '%s' "$_b64_path" | base64 -d; printf x)"
      _rel_path="${_rel_path%x}"
      case "$_rel_path" in
        ''|/*|*/|*'//'*)
          echo "error: unsafe path in rootless DinD modes journal" >&2
          exit 1
          ;;
      esac
      _walk_rest="$_rel_path"
      _orig_path="$_mig_dir_real"
      _walk_vanished=0
      while [ -n "$_walk_rest" ]; do
        case "$_walk_rest" in
          */*) _walk_seg="${_walk_rest%%/*}"; _walk_rest="${_walk_rest#*/}" ;;
          *)   _walk_seg="$_walk_rest"; _walk_rest="" ;;
        esac
        case "$_walk_seg" in
          ''|'.'|'..')
            echo "error: path traversal segment in rootless DinD modes journal" >&2
            exit 1
            ;;
        esac
        _orig_path="${_orig_path}/${_walk_seg}"
        if [ -L "$_orig_path" ]; then
          echo "error: refusing symlink component in rootless DinD modes journal" >&2
          exit 1
        fi
        if [ ! -e "$_orig_path" ]; then
          _walk_vanished=1
          break
        fi
        if [ "$(stat -c %d "$_orig_path" 2>/dev/null || true)" != "$_mig_dev" ]; then
          echo "error: refusing cross-device path in rootless DinD modes journal" >&2
          exit 1
        fi
      done
      [ "$_walk_vanished" = "0" ] || continue
      chmod "$_orig_mode" "$_orig_path"
    done < "$_modes"
  fi
  if [ -f "$_caps" ]; then
    while IFS=' ' read -r _rid _b64_spec _b64_path _extra_tok; do
      case "$_rid" in ''|'#'*) continue ;; esac
      if [ -n "$_extra_tok" ]; then
        echo "error: malformed capabilities journal record during rootless DinD migration" >&2
        exit 1
      fi
      case "$_rid" in
        *[!0-9]*)
          echo "error: invalid rootid '${_rid}' in rootless DinD capabilities journal" >&2
          exit 1
          ;;
      esac
      if [ "$_rid" -gt 165535 ]; then
        echo "error: rootid '${_rid}' out of range in rootless DinD capabilities journal" >&2
        exit 1
      fi
      _spec="$(printf '%s' "$_b64_spec" | base64 -d; printf x)"
      _spec="${_spec%x}"
      case "$_spec" in
        ''|-*|*"$_nl"*)
          echo "error: invalid capability spec in rootless DinD capabilities journal" >&2
          exit 1
          ;;
      esac
      if ! printf '%s\n' "$_spec" | grep -Eq '^[a-zA-Z0-9_,+=-]+( [a-zA-Z0-9_,+=-]+)*$'; then
        echo "error: unsafe capability spec '${_spec}' in rootless DinD capabilities journal" >&2
        exit 1
      fi
      _rel_path="$(printf '%s' "$_b64_path" | base64 -d; printf x)"
      _rel_path="${_rel_path%x}"
      case "$_rel_path" in
        ''|/*|*/|*'//'*)
          echo "error: unsafe path in rootless DinD capabilities journal" >&2
          exit 1
          ;;
      esac
      _walk_rest="$_rel_path"
      _path="$_mig_dir_real"
      _walk_vanished=0
      while [ -n "$_walk_rest" ]; do
        case "$_walk_rest" in
          */*) _walk_seg="${_walk_rest%%/*}"; _walk_rest="${_walk_rest#*/}" ;;
          *)   _walk_seg="$_walk_rest"; _walk_rest="" ;;
        esac
        case "$_walk_seg" in
          ''|'.'|'..')
            echo "error: path traversal segment in rootless DinD capabilities journal" >&2
            exit 1
            ;;
        esac
        _path="${_path}/${_walk_seg}"
        if [ -L "$_path" ]; then
          echo "error: refusing symlink component in rootless DinD capabilities journal" >&2
          exit 1
        fi
        if [ ! -e "$_path" ]; then
          _walk_vanished=1
          break
        fi
        if [ "$(stat -c %d "$_path" 2>/dev/null || true)" != "$_mig_dev" ]; then
          echo "error: refusing cross-device path in rootless DinD capabilities journal" >&2
          exit 1
        fi
      done
      [ "$_walk_vanished" = "0" ] || continue
      [ -f "$_path" ] || continue
      if [ "$_rid" != "0" ]; then
        if [ "$_need_uid" = "1" ] && [ "$_rid" = "$_from_uid" ]; then
          _rid="$_to_uid"
        fi
        setcap -n "$_rid" "$_spec" "$_path"
      else
        setcap "$_spec" "$_path"
      fi
    done < "$_caps"
  fi

  # 5. Commit migration by flipping top-level ownership, then remove journals and state.
  chown "${_to_uid}:${_to_gid}" "$_mig_dir_real"
  rm -f "$_state" "$_state_tmp" "$_modes" "$_modes_tmp" "$_caps" "$_caps_tmp" "$_caps_raw"
  echo "info: rootless DinD volume ownership migration complete (${_to_uid}:${_to_gid})." >&2
}

mkdir -p "$CAC_DIND_SOCK_DIR"
rm -f "${CAC_DIND_SOCK_DIR}/docker.sock"

if [ "$CAC_DIND_MODE" = "rootless" ]; then
  # Validate CAC_DIND_SOCK_UID / CAC_DIND_SOCK_GID < 100000 only in rootless mode
  # (so subordinate /etc/subuid & /etc/subgid 100000..165535 never overlap; privileged mode accepts high enterprise GIDs/UIDs).
  case "$CAC_DIND_SOCK_UID" in
    ''|*[!0-9]*) echo "error: invalid CAC_DIND_SOCK_UID: ${CAC_DIND_SOCK_UID}" >&2; exit 1 ;;
  esac
  if [ "$CAC_DIND_SOCK_UID" -lt 1 ] || [ "$CAC_DIND_SOCK_UID" -ge 100000 ]; then
    echo "error: invalid CAC_DIND_SOCK_UID: ${CAC_DIND_SOCK_UID} (expected 1-99999)" >&2
    exit 1
  fi
  if [ "$CAC_DIND_SOCK_GID" -ge 100000 ]; then
    echo "error: invalid CAC_DIND_SOCK_GID: ${CAC_DIND_SOCK_GID} (expected 1-99999 in rootless mode)" >&2
    exit 1
  fi
  # Align rootless UID and primary GID with CAC_DIND_SOCK_UID / CAC_DIND_SOCK_GID so:
  # - /workspace bind-mounts owned by the Linux host UID stay accessible inside rootless DinD,
  # - newuidmap/newgidmap pw_uid/pw_gid match, and
  # - dockerd (--group="") creates /run/cac-dind/docker.sock owned by UID:GID (0660).
  conflict_user="$(awk -F: -v u="$CAC_DIND_SOCK_UID" '$1 != "rootless" && $3 == u {print $1; exit}' /etc/passwd 2>/dev/null || true)"
  if [ -n "$conflict_user" ]; then
    echo "error: CAC_DIND_SOCK_UID (${CAC_DIND_SOCK_UID}) collides with system user '${conflict_user}' in DinD image" >&2
    exit 1
  fi
  conflict_group="$(awk -F: -v g="$CAC_DIND_SOCK_GID" '$1 != "rootless" && $3 == g {print $1; exit}' /etc/group 2>/dev/null || true)"
  if [ -n "$conflict_group" ]; then
    echo "error: CAC_DIND_SOCK_GID (${CAC_DIND_SOCK_GID}) collides with system group '${conflict_group}' in DinD image" >&2
    exit 1
  fi
  cur_rootless_uid="$(awk -F: '$1=="rootless"{print $3; exit}' /etc/passwd 2>/dev/null || true)"
  cur_rootless_gid="$(awk -F: '$1=="rootless"{print $4; exit}' /etc/passwd 2>/dev/null || true)"
  if [ "$cur_rootless_uid" != "$CAC_DIND_SOCK_UID" ] || [ "$cur_rootless_gid" != "$CAC_DIND_SOCK_GID" ]; then
    sed -i "s|^rootless:x:[0-9]*:[0-9]*:|rootless:x:${CAC_DIND_SOCK_UID}:${CAC_DIND_SOCK_GID}:|" /etc/passwd
    sed -i "s|^rootless:x:[0-9]*:|rootless:x:${CAC_DIND_SOCK_GID}:|" /etc/group
  fi
  chown "${CAC_DIND_SOCK_UID}:${CAC_DIND_SOCK_GID}" "$CAC_DIND_SOCK_DIR"
  chmod 2750 "$CAC_DIND_SOCK_DIR"
  write_daemon_json /home/rootless/.config/docker/daemon.json
  rootless_runtime_dir="/run/user/${CAC_DIND_SOCK_UID}"
  mkdir -p /home/rootless/.local/share/docker "$rootless_runtime_dir"
  dind_data_dir="/home/rootless/.local/share/docker"
  mig_state_dir="${CAC_DIND_MIG_STATE_DIR:-/var/lib/cac-dind-mig}"
  if [ -L "$mig_state_dir" ] || { [ -e "$mig_state_dir" ] && [ ! -d "$mig_state_dir" ]; }; then
    echo "error: unsafe rootless DinD migration state dir: ${mig_state_dir}" >&2
    exit 1
  fi
  mkdir -p "$mig_state_dir"
  chown 0:0 "$mig_state_dir"
  chmod 0700 "$mig_state_dir"
  mig_state="${mig_state_dir}/.cac-mig.state"
  if [ -f "$mig_state" ] && [ ! -L "$mig_state" ]; then
    rec_phase="$(awk -F= '$1=="PHASE"{print $2; exit}' "$mig_state" 2>/dev/null || true)"
    rec_tx_id="$(awk -F= '$1=="TX_ID"{print $2; exit}' "$mig_state" 2>/dev/null || true)"
    rec_from_uid="$(awk -F= '$1=="FROM_UID"{print $2; exit}' "$mig_state" 2>/dev/null || true)"
    rec_from_gid="$(awk -F= '$1=="FROM_GID"{print $2; exit}' "$mig_state" 2>/dev/null || true)"
    rec_to_uid="$(awk -F= '$1=="TO_UID"{print $2; exit}' "$mig_state" 2>/dev/null || true)"
    rec_to_gid="$(awk -F= '$1=="TO_GID"{print $2; exit}' "$mig_state" 2>/dev/null || true)"
    if [ "$rec_phase" = "scanning" ]; then
      # Interrupted before any ownership mutation; discard partial journals and rescan cleanly below.
      rm -f "$mig_state" "${mig_state}.tmp" "${mig_state_dir}/.cac-mig-modes.journal"* "${mig_state_dir}/.cac-mig-caps.journal"*
    elif [ "$rec_phase" = "migrating" ] && [ -n "$rec_tx_id" ] \
      && [ -n "$rec_from_uid" ] && [ -n "$rec_from_gid" ] && [ -n "$rec_to_uid" ] && [ -n "$rec_to_gid" ]; then
      migrate_rootless_data_dir "$dind_data_dir" "$rec_from_uid" "$rec_from_gid" "$rec_to_uid" "$rec_to_gid" "resume" "$rec_tx_id"
    else
      echo "error: corrupted rootless DinD migration state file: ${mig_state}" >&2
      exit 1
    fi
  else
    # Guard against orphan journals left behind if a prior scan exited before creating .cac-mig.state.
    rm -f "${mig_state_dir}/.cac-mig-modes.journal"* "${mig_state_dir}/.cac-mig-caps.journal"* "${mig_state}.tmp"
  fi
  prev_data_uid="$(stat -c %u "$dind_data_dir" 2>/dev/null || true)"
  prev_data_gid="$(stat -c %g "$dind_data_dir" 2>/dev/null || true)"
  migrate_rootless_data_dir "$dind_data_dir" "$prev_data_uid" "$prev_data_gid" "$CAC_DIND_SOCK_UID" "$CAC_DIND_SOCK_GID" "fresh"
  find /home/rootless -mindepth 1 -maxdepth 1 ! -name '.local' -exec chown -R "${CAC_DIND_SOCK_UID}:${CAC_DIND_SOCK_GID}" {} + 2>/dev/null || true
  chown "${CAC_DIND_SOCK_UID}:${CAC_DIND_SOCK_GID}" /home/rootless /home/rootless/.local /home/rootless/.local/share "$dind_data_dir"
  chown "${CAC_DIND_SOCK_UID}:${CAC_DIND_SOCK_GID}" "$rootless_runtime_dir"
  chmod 0700 "$rootless_runtime_dir"
  # Keep default umask 022 so child container /etc/hosts & /etc/hostname stay 0644 (world-readable
  # for non-root child containers like postgres/nginx/node). Socket isolation is enforced by
  # /run/cac-dind (2750) and dockerd's explicit 0660 socket chmod.
  umask 022
  aa_userns_path="${CAC_APPARMOR_USERNS_SYSCTL_PATH:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}"
  if [ -r "$aa_userns_path" ] && [ "$(tr -d ' \t\r\n' < "$aa_userns_path" 2>/dev/null || true)" = "1" ]; then
    if ! command -v unshare >/dev/null 2>&1 || ! su-exec rootless unshare --user --map-root-user --pid --fork --mount-proc true >/dev/null 2>&1; then
      echo "error: host kernel restricts unprivileged user namespaces (kernel.apparmor_restrict_unprivileged_userns=1, Ubuntu 24.04+ default), which blocks rootlesskit." >&2
      echo "hint: on the Linux host, persist the sysctl override:" >&2
      echo "  echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-cac-userns.conf" >&2
      echo "  sudo sysctl -p /etc/sysctl.d/99-cac-userns.conf" >&2
      echo "hint: or switch DinD mode on the host: cac docker dind on --mode privileged --allow-linux-privileged (or: cac docker dind off)" >&2
      exit 1
    fi
  fi
  # Pass explicit `dockerd` as $1 so upstream dockerd-entrypoint.sh does NOT inject tcp://0.0.0.0:2375.
  # Pass `--group=""` so dockerd skips chowning the socket to Alpine's `docker` group (2375), which fails
  # or mismatches CAC_DIND_SOCK_GID inside rootlesskit's user namespace.
  # Explicitly reset HOME/USER/XDG_RUNTIME_DIR because `su-exec` preserves root's environment.
  exec env \
    HOME=/home/rootless \
    USER=rootless \
    XDG_RUNTIME_DIR="$rootless_runtime_dir" \
    su-exec rootless dockerd-entrypoint.sh \
    dockerd \
    --host="unix://${CAC_DIND_SOCK_DIR}/docker.sock" \
    --group="" \
    "$@"
elif [ "$CAC_DIND_MODE" = "privileged" ]; then
  chown 0:"${CAC_DIND_SOCK_GID}" "$CAC_DIND_SOCK_DIR"
  chmod 2750 "$CAC_DIND_SOCK_DIR"
  mount -o remount,bind,noexec,nosuid,nodev "$CAC_DIND_SOCK_DIR" 2>/dev/null || true
  write_daemon_json /etc/docker/daemon.json
  # Pass explicit `dockerd` as $1 so upstream dockerd-entrypoint.sh does NOT inject tcp://0.0.0.0:2375 or /var/run/docker.sock.
  exec dockerd-entrypoint.sh \
    dockerd \
    --host="unix://${CAC_DIND_SOCK_DIR}/docker.sock" \
    --group="${CAC_DIND_SOCK_GID}" \
    "$@"
else
  echo "error: unsupported CAC_DIND_MODE: ${CAC_DIND_MODE}" >&2
  exit 1
fi
