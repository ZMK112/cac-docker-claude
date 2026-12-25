# ── cac docker — interactive setup, mounts, direct keywords, mihomo chain ────────────────────────────
# shellcheck disable=SC2154  # globals are defined in sibling src/cmd_docker_*.sh modules

_dk_probe_mount_writable() {
  local target_path="$1" runtime_user
  runtime_user="${CAC_FAKE_USER:-$(_dk_runtime_user_name)}"
  _dk_compose exec -T -u "$runtime_user" -e CAC_MOUNT_TARGET="$target_path" "$_dk_service" sh -lc '
    test -d "$CAC_MOUNT_TARGET" || exit 1
    probe_file="$CAC_MOUNT_TARGET/.cac-mount-probe-$$"
    : > "$probe_file"
    rm -f "$probe_file"
  ' >/dev/null 2>&1
}

_dk_print_mounts() {
  local lines host_path target_path mode
  lines="$(_dk_mounts_list_tsv)"
  if [[ -z "$lines" ]]; then
    _info "No extra Docker mounts configured."
    return 0
  fi

  while IFS=$'\t' read -r host_path target_path mode; do
    [[ -n "$target_path" ]] || continue
    printf '  %s -> %s (%s)\n' "$host_path" "$target_path" "${mode:-rw}"
  done <<< "$lines"
}

_dk_direct_keywords_update() {
  local action="$1" current="$2"
  shift 2
  python3 - "$action" "$current" "$@" <<'PY'
import re, sys

action, current, inputs = sys.argv[1], sys.argv[2], sys.argv[3:]
allowed = re.compile(r"^[A-Za-z0-9._-]+$")


def split(values):
    out = []
    for value in values:
        for item in value.split(","):
            item = item.strip().lower()
            if item:
                if not allowed.match(item):
                    raise SystemExit(f"invalid direct domain keyword: {item}")
                out.append(item)
    return out


items, seen = [], set()
for item in split([current]):
    if item not in seen:
        items.append(item)
        seen.add(item)

targets = split(inputs)
if action == "add":
    for item in targets:
        if item not in seen:
            items.append(item)
            seen.add(item)
elif action == "rm":
    remove = set(targets)
    items = [item for item in items if item not in remove]
else:
    raise SystemExit(f"unknown action: {action}")

print(",".join(items))
PY
}

_dk_direct_keywords_print() {
  python3 - "$1" <<'PY'
import sys
seen = set()
for item in sys.argv[1].split(","):
    item = item.strip()
    if item and item not in seen:
        seen.add(item)
        print(item)
PY
}

_dk_effective_direct_keywords() {
  if [[ -n "${CAC_DIRECT_DOMAIN_KEYWORDS+x}" ]]; then
    printf '%s\n' "$CAC_DIRECT_DOMAIN_KEYWORDS"
  elif _dk_has_env CAC_DIRECT_DOMAIN_KEYWORDS; then
    _dk_read_env CAC_DIRECT_DOMAIN_KEYWORDS
  else
    printf '%s\n' ""
  fi
}

_dk_render_mihomo_chain_b64() {
  local proxy_chain_yaml="$1" direct_keywords="$2"
  local converter chain_policy chain_internal_cidrs allow_lan_cidrs allow_lan_cidrs_explicit=0 chain_internal_domains chain_direct_dns dns_server tun_address tun_mtu gateway_ip lan_subnet allow_unverified_hy2_pin main_cfg main_b64
  local -a chain_extra_args=()

  if [[ -z "$proxy_chain_yaml" || ! -f "$proxy_chain_yaml" ]]; then
    _err "Cannot refresh Mihomo chain config because CAC_PROXY_CHAIN_SOURCE is missing or unreadable."
    _info "Run \033[1mcac docker setup\033[0m again with the original YAML file, then retry." >&2
    return 1
  fi

  converter="$(_dk_chain_converter_script)"
  [[ -f "$converter" ]] || {
    _err "Cannot find Mihomo-to-sing-box converter: $converter"
    return 1
  }

  chain_policy="${CAC_PROXY_CHAIN_POLICY:-$(_dk_read_env CAC_PROXY_CHAIN_POLICY)}"
  chain_policy="${chain_policy:-Claude-专用链路}"
  chain_internal_cidrs="${CAC_PROXY_CHAIN_INTERNAL_CIDRS:-$(_dk_read_env CAC_PROXY_CHAIN_INTERNAL_CIDRS)}"
  allow_lan_cidrs=""
  if [[ -n "${CAC_ALLOW_LAN_CIDRS+x}" ]]; then
    allow_lan_cidrs="$CAC_ALLOW_LAN_CIDRS"
    allow_lan_cidrs_explicit=1
  elif _dk_has_env CAC_ALLOW_LAN_CIDRS; then
    allow_lan_cidrs="$(_dk_read_env CAC_ALLOW_LAN_CIDRS)"
    allow_lan_cidrs_explicit=1
  fi
  chain_internal_domains="${CAC_PROXY_CHAIN_INTERNAL_DOMAINS:-$(_dk_read_env CAC_PROXY_CHAIN_INTERNAL_DOMAINS)}"
  chain_direct_dns="${CAC_DIRECT_DNS_SERVER:-$(_dk_read_env CAC_DIRECT_DNS_SERVER)}"
  chain_direct_dns="${chain_direct_dns:-127.0.0.11}"
  dns_server="${DNS_SERVER:-$(_dk_read_env DNS_SERVER)}"
  dns_server="${dns_server:-https://1.1.1.1/dns-query}"
  tun_address="${TUN_ADDRESS:-$(_dk_read_env TUN_ADDRESS)}"
  tun_address="${tun_address:-198.18.0.1/30}"
  tun_mtu="${TUN_MTU:-$(_dk_read_env TUN_MTU)}"
  tun_mtu="${tun_mtu:-9000}"
  gateway_ip="${CAC_GATEWAY_IP:-$(_dk_read_env CAC_GATEWAY_IP)}"
  gateway_ip="${gateway_ip:-192.168.188.2}"
  lan_subnet="${CAC_LAN_SUBNET:-$(_dk_read_env CAC_LAN_SUBNET)}"
  lan_subnet="${lan_subnet:-192.168.188.0/24}"
  allow_unverified_hy2_pin="${CAC_ALLOW_UNVERIFIED_HY2_PIN:-$(_dk_read_env CAC_ALLOW_UNVERIFIED_HY2_PIN)}"
  allow_unverified_hy2_pin="${allow_unverified_hy2_pin:-0}"

  if [[ "$allow_lan_cidrs_explicit" -eq 1 ]]; then
    chain_extra_args+=(--no-default-lan)
    [[ -n "$allow_lan_cidrs" ]] && chain_extra_args+=(--internal-cidr "$allow_lan_cidrs")
  fi
  [[ -n "$chain_internal_cidrs" ]] && chain_extra_args+=(--internal-cidr "$chain_internal_cidrs")
  [[ -n "$chain_internal_domains" ]] && chain_extra_args+=(--internal-domain "$chain_internal_domains")
  [[ -n "$direct_keywords" ]] && chain_extra_args+=(--direct-domain-keyword "$direct_keywords")
  [[ -n "$chain_direct_dns" ]] && chain_extra_args+=(--direct-dns-server "$chain_direct_dns")

  main_cfg="$(mktemp)" || return 1
  if ! CAC_ALLOW_UNVERIFIED_HY2_PIN="$allow_unverified_hy2_pin" python3 "$converter" "$proxy_chain_yaml" \
    --policy "$chain_policy" \
    --dns-server "$dns_server" \
    --tun-address "$tun_address" \
    --tun-mtu "$tun_mtu" \
    --gateway-listen-ip "$gateway_ip" \
    --lan-subnet "$lan_subnet" \
    --internal-cidr "$lan_subnet" \
    ${chain_extra_args[@]+"${chain_extra_args[@]}"} \
    --verify-no-bypass \
    -o "$main_cfg"; then
    rm -f "$main_cfg"
    _err "Failed to convert Mihomo YAML to sing-box TUN config"
    return 1
  fi
  main_b64="$(_dk_file_b64 "$main_cfg")" || { rm -f "$main_cfg"; return 1; }
  rm -f "$main_cfg"
  printf '%s\t%s\n' "$main_b64" "$chain_policy"
}

# shellcheck disable=SC2120
_dk_refresh_mihomo_chain_configs() {
  local proxy_chain_yaml="${1:-}" direct_keywords_override="${2:-}"
  local proxy_kind direct_keywords rendered="" main_b64="" chain_policy=""

  proxy_kind="${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}"
  [[ "$proxy_kind" == "mihomo-chain" ]] || return 0

  proxy_chain_yaml="${proxy_chain_yaml:-${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}}"

  if [[ -n "${2+x}" ]]; then
    direct_keywords="$direct_keywords_override"
  else
    direct_keywords="$(_dk_effective_direct_keywords)"
  fi

  rendered="$(_dk_render_mihomo_chain_b64 "$proxy_chain_yaml" "$direct_keywords")" || return 1
  IFS=$'\t' read -r main_b64 chain_policy <<<"$rendered"
  [[ -n "$main_b64" ]] || return 1

  _dk_write_env_batch \
    set CAC_SINGBOX_CONFIG_B64 "$main_b64" \
    set CAC_PROXY_CHAIN_POLICY "$chain_policy" \
    set CAC_PROXY_CHAIN_SOURCE "$proxy_chain_yaml" || return 1
}

_dk_cmd_mount() {
  local action="${1:-}"
  shift 2>/dev/null || true

  case "$action" in
    add)
      _dk_init_readonly || return 1
      local host_input="${1:-}" target_input="${2:-}" host_path="" target_path="" current_state existing_host recreate_workspace=""
      if [[ -z "$host_input" ]]; then
        _err "Usage: cac docker mount add <host_dir> [container_path]"
        return 1
      fi

      host_path="$(_dk_mount_host_abs "$host_input" 2>/dev/null)" || {
        _err "Host directory does not exist or is not a directory: $host_input"
        return 1
      }
      _dk_assert_safe_host_mount_path "$host_path" "extra mount" CAC_ALLOW_UNSAFE_MOUNT || return 1

      if [[ -n "$target_input" ]]; then
        target_path="$(_dk_mount_target_normalize "$target_input" 2>/dev/null)" || {
          _err "Container path must be an absolute path"
          return 1
        }
      else
        target_path="$(_dk_mount_default_target "$host_path")"
      fi

      if _dk_mount_target_reserved "$target_path"; then
        _err "Refusing to mount into reserved container path: $target_path"
        return 1
      fi

      existing_host="$(_dk_mounts_get_host_for_target "$target_path")"
      current_state="$(_dk_container_state)"

      echo ""
      printf "\033[1mcac docker mount add\033[0m\n"
      echo ""
      _warn "This will add a read-write host bind mount to the container."
      _info "Host path: \033[1m${host_path}\033[0m"
      _info "Container path: \033[1m${target_path}\033[0m"
      _info "Access: \033[1mrw\033[0m"
      _info "Container state: \033[1m${current_state}\033[0m"
      [[ -n "$existing_host" ]] && _warn "An existing mount for ${target_path} will be replaced: ${existing_host}"
      if ! _dk_prompt_yes_no "Save this mount?" "N"; then
        _warn "Aborted."
        return 1
      fi
      _dk_init || return 1

      local state_file="" backup_file="" had_state=0
      state_file="$(_dk_mounts_state_file)"
      if [[ -f "$state_file" ]]; then
        had_state=1
        backup_file="$(mktemp 2>/dev/null || true)"
        [[ -n "$backup_file" ]] && cp -p "$state_file" "$backup_file" 2>/dev/null || true
      fi
      _dk_mounts_upsert "$host_path" "$target_path"
      if ! _dk_mounts_refresh_compose; then
        if [[ "$had_state" -eq 1 && -n "$backup_file" && -f "$backup_file" ]]; then
          mv -f "$backup_file" "$state_file" 2>/dev/null || true
        else
          rm -f "$state_file" 2>/dev/null || true
        fi
        rm -f "$backup_file" 2>/dev/null || true
        return 1
      fi
      [[ -n "$backup_file" ]] && rm -f "$backup_file" 2>/dev/null || true
      _ok "Mount saved"

      if [[ "$current_state" == "running" ]]; then
        echo ""
        _warn "A Docker container is already running for this install."
        if _dk_prompt_yes_no "Recreate the running Docker container now to apply this mount?" "N"; then
          recreate_workspace="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)"
          CAC_WORKSPACE_HOST="$recreate_workspace" _dk_compose up -d --force-recreate || return 1
          if ! _dk_wait_runtime_ready; then
            _dk_abort_startup
            _err "Container did not become ready after applying mount changes"
            return 1
          fi
          if _dk_probe_mount_writable "$target_path"; then
            _ok "Mount is writable for the Claude runtime user at \033[1m${target_path}\033[0m"
          else
            _warn "Mount applied, but the Claude runtime user could not write to \033[1m${target_path}\033[0m"
            _info "Check host-directory ownership/permissions and retry."
            return 1
          fi
        else
          _info "Saved only. Restart or recreate the container later to apply the mount."
        fi
      else
        _info "Saved only. The mount will apply on the next create/start/restart."
      fi
      ;;
    ls|list)
      _dk_init_readonly || return 1
      echo ""
      printf "\033[1mcac docker mount ls\033[0m\n"
      echo ""
      _dk_print_mounts
      ;;
    rm)
      _dk_init_readonly || return 1
      local target_input="${1:-}" target_path="" host_path="" current_state recreate_workspace=""
      if [[ -z "$target_input" ]]; then
        _err "Usage: cac docker mount rm <container_path>"
        return 1
      fi
      if target_path="$(_dk_mount_target_normalize "$target_input" 2>/dev/null)"; then
        host_path="$(_dk_mounts_get_host_for_target "$target_path")"
      else
        host_path="$(_dk_mounts_get_host_for_target "$target_input")"
        if [[ -n "$host_path" ]]; then
          target_path="$target_input"
        else
          _err "Container path must be an absolute path"
          return 1
        fi
      fi
      if [[ -z "$host_path" && "$target_input" != "$target_path" ]]; then
        host_path="$(_dk_mounts_get_host_for_target "$target_input")"
        [[ -n "$host_path" ]] && target_path="$target_input"
      fi
      if [[ -z "$host_path" ]]; then
        _err "No mount is configured for ${target_path}"
        return 1
      fi
      current_state="$(_dk_container_state)"

      echo ""
      printf "\033[1mcac docker mount rm\033[0m\n"
      echo ""
      _info "Host path: \033[1m${host_path}\033[0m"
      _info "Container path: \033[1m${target_path}\033[0m"
      _info "Container state: \033[1m${current_state}\033[0m"
      if ! _dk_prompt_yes_no "Remove this mount?" "N"; then
        _warn "Aborted."
        return 1
      fi

      _dk_mounts_remove "$target_path" || {
        _err "Failed to remove mount for ${target_path}"
        return 1
      }
      _dk_mounts_refresh_compose
      _ok "Mount removed"

      if [[ "$current_state" == "running" ]]; then
        echo ""
        _warn "A Docker container is already running for this install."
        if _dk_prompt_yes_no "Recreate the running Docker container now to apply this removal?" "N"; then
          _dk_refresh_image_ref
          _dk_refresh_build_mode
          recreate_workspace="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)"
          CAC_WORKSPACE_HOST="$recreate_workspace" _dk_compose up -d --force-recreate || return 1
          if ! CAC_WORKSPACE_HOST="$recreate_workspace" _dk_wait_runtime_ready; then
            _dk_abort_startup
            _err "Container did not become ready after removing the mount"
            return 1
          fi
          _ok "Running container recreated"
        else
          _info "Saved only. Restart or recreate the container later to remove the mount."
        fi
      else
        _info "Saved only. The removal will apply on the next create/start/restart."
      fi
      ;;
    ""|help|-h|--help)
      cat <<'EOF'
Usage: cac docker mount <subcommand>

  add <host_dir> [container_path]   Add a read-write host bind mount
  ls                                List configured extra mounts
  rm <container_path>               Remove a configured extra mount

Notes:
  - If container_path is omitted, the default is /mnt/<host_dir_basename>
  - Mount targets like /, /root, /home, and /workspace are rejected
EOF
      ;;
    *)
      _err "Unknown docker mount subcommand: $action"
      _info "Use: cac docker mount help"
      return 1
      ;;
  esac
}

_dk_direct_check_fakeip_notice() {
  local dns_server="${1:-127.0.0.11}" allow_prompt="${2:-0}"
  local probe_tsv="" is_fake="0" is_bs_fake="0" reason=""
  probe_tsv="$(_dk_probe_direct_dns_fakeip_tsv "$dns_server" 2>/dev/null || true)"
  [[ -n "$probe_tsv" ]] || return 1
  IFS=$'\t' read -r is_fake is_bs_fake reason <<<"$probe_tsv"
  [[ "$is_fake" == "1" ]] || return 1
  echo ""
  _warn "FakeIP (198.18.0.0/15) detected on direct DNS (${dns_server}): ${reason:-198.18.0.0/15 returned}"
  if [[ "$is_bs_fake" == "1" ]]; then
    _warn "A domain-based direct DoH URL relies on bootstrap DNS (127.0.0.11), which is returning FakeIP."
  else
    _warn "Host transparent proxy FakeIP conflicts with gateway ip_is_private: reject and causes direct domains to fail (SSL_ERROR_SYSCALL)."
  fi
  _info "Recommended fix (IP-literal encrypted DoH, scoped strictly to direct keywords): \033[1mcac docker direct dns https://223.5.5.5/dns-query\033[0m"
  if [[ "$allow_prompt" == "1" && -t 0 && -t 1 ]]; then
    if _dk_prompt_yes_no "Switch CAC_DIRECT_DNS_SERVER to https://223.5.5.5/dns-query now?" "Y"; then
      return 0
    fi
  fi
  return 2
}

_dk_cmd_direct() {
  local action="${1:-}" current="" updated="" dns_server="" state="" changed=0 had_key=0
  shift 2>/dev/null || true

  case "$action" in
    add|rm|remove|del|delete)
      _dk_init || return 1
      _dk_load_env
      local op="add" verb="saved"
      [[ "$action" != "add" ]] && { op="rm"; verb="removed"; }
      if [[ "$#" -lt 1 ]]; then
        _err "Usage: cac docker direct ${op} <keyword> [keyword...]"
        return 1
      fi
      _dk_has_env CAC_DIRECT_DOMAIN_KEYWORDS && had_key=1
      current="$(_dk_effective_direct_keywords)"
      updated="$(_dk_direct_keywords_update "$op" "$current" "$@")" || return 1
      if [[ "$had_key" -eq 1 && "$updated" == "$current" ]]; then
        _ok "Direct domain keywords unchanged"
      else
        local -a direct_env_ops=(set CAC_DIRECT_DOMAIN_KEYWORDS "$updated")
        local direct_proxy_kind="" direct_chain_source="" direct_rendered="" direct_main_b64="" direct_chain_policy=""
        direct_proxy_kind="${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}"
        if [[ "$direct_proxy_kind" == "mihomo-chain" ]]; then
          direct_chain_source="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
          if [[ -n "$direct_chain_source" && -f "$direct_chain_source" ]]; then
            direct_rendered="$(_dk_render_mihomo_chain_b64 "$direct_chain_source" "$updated")" || return 1
            IFS=$'\t' read -r direct_main_b64 direct_chain_policy <<<"$direct_rendered"
            [[ -n "$direct_main_b64" ]] || return 1
            direct_env_ops+=(
              set CAC_SINGBOX_CONFIG_B64 "$direct_main_b64"
              set CAC_PROXY_CHAIN_POLICY "$direct_chain_policy"
              set CAC_PROXY_CHAIN_SOURCE "$direct_chain_source"
            )
          elif [[ -n "$(_dk_read_env CAC_SINGBOX_CONFIG_B64)" ]]; then
            _warn "Original Mihomo YAML (${direct_chain_source:-unset}) not found; saving CAC_DIRECT_DOMAIN_KEYWORDS so gateway startup patches cached sing-box config."
          else
            _err "Mihomo YAML source (${direct_chain_source:-unset}) not found and no cached CAC_SINGBOX_CONFIG_B64 exists"
            return 1
          fi
        fi
        _dk_write_env_batch "${direct_env_ops[@]}" || return 1
        _ok "Direct domain keyword(s) ${verb}"
        changed=1
      fi
      if [[ "$op" == "add" && -n "$updated" ]]; then
        dns_server="$(_dk_read_env CAC_DIRECT_DNS_SERVER)"
        dns_server="${dns_server:-127.0.0.11}"
        local fakeip_rc=0
        _dk_direct_check_fakeip_notice "$dns_server" 1 || fakeip_rc=$?
        if [[ "$fakeip_rc" -eq 0 ]]; then
          local switch_ops=(set CAC_DIRECT_DNS_SERVER "https://223.5.5.5/dns-query")
          _dk_write_env_batch "${switch_ops[@]}" || return 1
          if [[ "${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}" == "mihomo-chain" ]]; then
            local cs_src=""
            cs_src="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
            [[ -n "$cs_src" && -f "$cs_src" ]] && _dk_refresh_mihomo_chain_configs "$cs_src" "$updated" || true
          fi
          _ok "Switched CAC_DIRECT_DNS_SERVER to https://223.5.5.5/dns-query (strictly scoped to direct keywords; non-direct domains still use remote-dns via proxy)"
          changed=1
        fi
      fi
      ;;
    dns)
      local dns_arg="${1:-}"
      if [[ -z "$dns_arg" || "$dns_arg" == "status" ]]; then
        _dk_init_readonly || return 1
        _dk_load_env
        dns_server="$(_dk_read_env CAC_DIRECT_DNS_SERVER)"
        dns_server="${dns_server:-127.0.0.11}"
        _info "Direct DNS: \033[1m${dns_server}\033[0m"
        _dk_direct_check_fakeip_notice "$dns_server" 0 || true
        return 0
      fi
      _dk_init || return 1
      _dk_load_env
      local -a dns_ops=()
      local dns_msg="" val_meta="" dns_host="" dns_is_ip=""
      case "$dns_arg" in
        reset|default)
          dns_ops=(del CAC_DIRECT_DNS_SERVER)
          dns_msg="Reset CAC_DIRECT_DNS_SERVER to default (127.0.0.11)"
          ;;
        *)
          val_meta="$(_dk_validate_dns_server "direct-dns" "$dns_arg")" || {
            _err "Invalid direct DNS server: ${dns_arg}"
            return 1
          }
          IFS='|' read -r _ dns_host _ dns_is_ip <<<"$val_meta"
          if [[ "$dns_is_ip" == "0" ]]; then
            local bs_fake_rc=0
            _dk_direct_check_fakeip_notice "$dns_arg" 0 || bs_fake_rc=$?
            if [[ "$bs_fake_rc" -ne 2 ]]; then
              _info "Note: domain-based direct DNS (${dns_host}) resolves via bootstrap DNS (127.0.0.11); on FakeIP hosts prefer an IP-literal DoH URL like https://223.5.5.5/dns-query."
            fi
          fi
          dns_ops=(set CAC_DIRECT_DNS_SERVER "$dns_arg")
          dns_msg="Saved CAC_DIRECT_DNS_SERVER=${dns_arg} (scoped strictly to direct domain keywords; non-direct domains still resolve 100% via proxy)"
          ;;
      esac
      _dk_write_env_batch "${dns_ops[@]}" || return 1
      local d_proxy_kind="" d_chain_src=""
      d_proxy_kind="${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}"
      if [[ "$d_proxy_kind" == "mihomo-chain" ]]; then
        d_chain_src="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
        if [[ -n "$d_chain_src" && -f "$d_chain_src" ]]; then
          _dk_refresh_mihomo_chain_configs "$d_chain_src" || return 1
        elif [[ -n "$(_dk_read_env CAC_SINGBOX_CONFIG_B64)" ]]; then
          _warn "Original Mihomo YAML (${d_chain_src:-unset}) not found; gateway startup will patch cached sing-box direct-dns."
        fi
      fi
      _ok "$dns_msg"
      changed=1
      ;;
    ls|list)
      _dk_init_readonly || return 1
      _dk_load_env
      current="$(_dk_effective_direct_keywords)"
      dns_server="$(_dk_read_env CAC_DIRECT_DNS_SERVER)"
      dns_server="${dns_server:-127.0.0.11}"
      echo ""
      printf "\033[1mcac docker direct ls\033[0m\n"
      echo ""
      _info "Direct DNS: \033[1m${dns_server}\033[0m"
      if [[ -z "$current" ]]; then
        _info "No direct domain keywords configured."
      else
        _info "Direct domain keywords:"
        _dk_direct_keywords_print "$current" | sed 's/^/  - /'
      fi
      return 0
      ;;
    ""|help|-h|--help)
      cat <<'EOF'
Usage: cac docker direct <subcommand>

  add <keyword> [keyword...]   Add domain keywords that use direct DNS and direct route
  ls                           List direct domain keywords and direct DNS server
  rm <keyword> [keyword...]    Remove direct domain keywords
  dns [<url>|reset|status]     Set or inspect direct DNS server (e.g. https://223.5.5.5/dns-query for FakeIP hosts)

Examples:
  cac docker direct add akamai-access.com timeresearch rockbund
  cac docker direct dns https://223.5.5.5/dns-query
  cac docker direct ls
  cac docker direct rm timeresearch
EOF
      return 0
      ;;
    *)
      _err "Unknown docker direct subcommand: $action"
      _info "Use: cac docker direct help"
      return 1
      ;;
  esac

  _dk_cmd_direct ls
  [[ "$changed" -eq 0 ]] && return 0
  state="$(_dk_container_state)"
  if [[ "$state" == "running" ]]; then
    echo ""
    _warn "The running network gateway still uses its previous sing-box config."
    if _dk_prompt_yes_no "Restart ONLY the network gateway now to apply changes (keeps main container running)?" "Y"; then
      _dk_restart_net_only || return 1
      _info "Next: \033[1mcac docker check\033[0m"
    else
      _info "Saved only. Apply later without restarting main container: \033[1mcac docker restart net\033[0m"
    fi
  else
    _info "Changes will apply on the next create/start/restart."
  fi
}

# ── Docker subcommands ───────────────────────────────────────────────

_dk_cmd_setup() {
  _dk_init || return 1
  echo ""
  printf "\033[1mcac docker setup\033[0m\n"
  echo ""

  local proxy prompt_proxy_default data_dir prior_data_dir data_dir_abs prior_data_dir_abs data_state_summary
  local container_name net_container_name runtime_hostname image_ref net_image_ref ssh_enabled ssh_bind ssh_port ssh_password
  local lan_subnet gateway_ip main_ip
  local prior_ssh_bind prior_ssh_port prior_ssh_password ssh_password_input ssh_password_generated=0 ssh_changed=0 ssh_password_changed=0
  local prior_root_password prior_root_password_hash root_password="" root_password_hash="" root_password_input="" root_password_changed=0 root_password_locked=0
  local current_state prior_proxy prior_proxy_kind proxy_kind="uri" proxy_chain_yaml="" proxy_changed=0 proxy_probe_ok=0
  local running_workspace new_workspace preferred_shell shell_choice shell_changed=0 data_dir_changed=0
  local prior_cpp_enabled="0" cpp_enabled="0" cpp_changed=0 cpp_default_prompt="N"
  local restart_reason="saved settings" direct_keywords direct_dns runtime_user build_local
  local chain_main_b64="" chain_policy="" host_os="" host_arch="" docker_platform="" allow_unverified_hy2_pin="" raw_proxy_input=""
  host_os="$(_cac_host_os)" || return 1
  host_arch="$(_cac_host_arch)" || return 1
  docker_platform="$(_dk_docker_platform)" || return 1
  _info "Host platform: \033[1m${host_os}/${host_arch}\033[0m (Docker image: \033[1m${docker_platform}\033[0m)"
  echo ""

  prior_proxy="$(_dk_read_env PROXY_URI)"
  prior_proxy_kind="$(_dk_read_env CAC_PROXY_CONFIG_KIND)"
  local prior_chain_source="" prior_chain_b64="" prior_chain_policy="" keep_prior_chain=0
  prior_chain_source="$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)"
  prior_chain_b64="$(_dk_read_env CAC_SINGBOX_CONFIG_B64)"
  prior_chain_policy="$(_dk_read_env CAC_PROXY_CHAIN_POLICY)"
  current_state="$(_dk_container_state)"
  prompt_proxy_default="$prior_proxy"
  if [[ "$prior_proxy_kind" == "mihomo-chain" ]]; then
    prompt_proxy_default="${prior_chain_source:-mihomo-chain://generated}"
  fi
  allow_unverified_hy2_pin="${CAC_ALLOW_UNVERIFIED_HY2_PIN:-$(_dk_read_env CAC_ALLOW_UNVERIFIED_HY2_PIN)}"
  allow_unverified_hy2_pin="${allow_unverified_hy2_pin:-0}"
  local proxy_label="Proxy URI or Mihomo YAML path (input hidden)"
  [[ -z "$prompt_proxy_default" ]] || proxy_label+=" [Enter to keep current]"
  while true; do
    proxy="$(_dk_prompt_secret "$proxy_label")" || return 1
    proxy="${proxy:-$prompt_proxy_default}"
    [[ -z "$proxy" ]] || break
    _warn "Proxy URI or YAML path is required" >&2
  done
  raw_proxy_input="$proxy"

  if proxy_chain_yaml="$(_dk_yaml_file_abs "$proxy" 2>/dev/null)"; then
    proxy_kind="mihomo-chain"
    proxy="$proxy_chain_yaml"
    _info "Mihomo YAML detected; generating a sing-box TUN chain config"
  elif [[ "$prior_proxy_kind" == "mihomo-chain" && -n "$prior_chain_b64" ]] && \
       [[ "$proxy" == "mihomo-chain://generated" || ( -n "$prior_chain_source" && "$proxy" == "$prior_chain_source" ) ]]; then
    proxy_kind="mihomo-chain"
    keep_prior_chain=1
    proxy_chain_yaml="$prior_chain_source"
    chain_main_b64="$prior_chain_b64"
    chain_policy="$prior_chain_policy"
    proxy="mihomo-chain://generated"
    _info "Keeping existing Mihomo YAML sing-box TUN chain config"
  else
    proxy_chain_yaml=""
    proxy="$(_dk_normalize_proxy_uri "$proxy")"
    _dk_validate_proxy_uri_for_singbox "$proxy" "$allow_unverified_hy2_pin" "$raw_proxy_input" || return 1
  fi
  if [[ "$proxy_kind" == "mihomo-chain" && "$prior_proxy_kind" == "mihomo-chain" ]]; then
    [[ "$keep_prior_chain" -eq 0 && "$proxy_chain_yaml" != "$prior_chain_source" ]] && proxy_changed=1
  elif [[ "$proxy" != "$prior_proxy" || "$proxy_kind" != "${prior_proxy_kind:-uri}" ]]; then
    proxy_changed=1
    if [[ "$proxy_kind" == "uri" ]]; then
      case "$proxy" in
        host.docker.internal:*|*://*host.docker.internal:*)
          _info "Rewrote loopback proxy to \033[1m$(_dk_mask_proxy_display "$proxy")\033[0m for container access"
          if [[ "$host_os" == "linux" ]]; then
            _warn "On Linux, ensure the host proxy listens on 0.0.0.0 (or docker0) so host.docker.internal can reach it."
          fi
          ;;
      esac
    fi
  fi

  echo ""
  prior_data_dir="$(_dk_read_env CAC_DATA)"
  prior_data_dir="${prior_data_dir:-./data}"
  data_dir="${CAC_DATA:-$prior_data_dir}"
  data_dir="${data_dir:-./data}"
  prior_data_dir_abs="$(_dk_data_dir_abs "$prior_data_dir")"
  data_dir_abs="$(_dk_data_dir_abs "$data_dir")"
  _dk_assert_safe_data_dir_path "$data_dir_abs" || return 1
  if [[ "$data_dir_abs" != "$prior_data_dir_abs" ]]; then
    data_dir_changed=1
    echo ""
    _warn "Changing \033[1mCAC_DATA\033[0m switches the persisted Claude state location."
    _info "Current data path: \033[1m${prior_data_dir_abs}\033[0m"
    _info "Requested data path: \033[1m${data_dir_abs}\033[0m"
    if ! _dk_prompt_yes_no "Switch Docker data storage to the new directory?" "N"; then
      _warn "Aborted to avoid switching Claude state directories implicitly."
      return 1
    fi
  fi

  local data_dir_display
  data_dir_display="$(_dk_data_dir_display "$data_dir")"
  data_state_summary="$(_dk_claude_state_summary "$data_dir_abs")"
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  net_container_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME)}"
  net_container_name="${net_container_name:-boris-net}"
  runtime_hostname="${CAC_CONTAINER_RUNTIME_HOSTNAME:-$(_dk_read_env CAC_CONTAINER_RUNTIME_HOSTNAME)}"
  runtime_hostname="${runtime_hostname:-$container_name}"
  lan_subnet="${CAC_LAN_SUBNET:-$(_dk_read_env CAC_LAN_SUBNET)}"
  lan_subnet="${lan_subnet:-192.168.188.0/24}"
  gateway_ip="${CAC_GATEWAY_IP:-$(_dk_read_env CAC_GATEWAY_IP)}"
  gateway_ip="${gateway_ip:-192.168.188.2}"
  main_ip="${CAC_MAIN_IP:-$(_dk_read_env CAC_MAIN_IP)}"
  main_ip="${main_ip:-192.168.188.10}"
  runtime_user="$(_dk_runtime_user_name)"

  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  prior_ssh_bind="$(_dk_read_env CAC_HOST_SSH_BIND)"
  prior_ssh_port="$(_dk_read_env CAC_HOST_SSH_PORT)"
  prior_ssh_password="$(_dk_read_env CAC_SSH_PASSWORD)"
  ssh_bind="${CAC_HOST_SSH_BIND:-${prior_ssh_bind:-0.0.0.0}}"
  ssh_port="${CAC_HOST_SSH_PORT:-${prior_ssh_port:-2222}}"
  ssh_password="${CAC_SSH_PASSWORD:-$prior_ssh_password}"

  if [[ "$ssh_enabled" != "0" ]]; then
    ssh_port="$(_dk_prompt_value "External SSH host port" "$ssh_port" 1)" || return 1
    if ! _dk_validate_port "$ssh_port"; then
      _err "Invalid SSH host port: ${ssh_port} (expected 1-65535)"
      return 1
    fi
    ssh_bind="$(_dk_prompt_value "SSH host bind address (0.0.0.0 for external access, 127.0.0.1 for local only)" "$ssh_bind" 1)" || return 1
    if ! python3 - "$ssh_bind" <<'PY' >/dev/null 2>&1
import ipaddress, sys
val = sys.argv[1].strip()
if val != "localhost":
    ipaddress.IPv4Address(val)
PY
    then
      _err "Invalid SSH host bind address: ${ssh_bind} (expected IPv4 address or localhost)"
      return 1
    fi
    [[ "$ssh_bind" == "localhost" ]] && ssh_bind="127.0.0.1"
    if [[ -n "$ssh_password" && "$ssh_password" != "cherny" ]]; then
      ssh_password_input="$(_dk_prompt_secret "SSH password (Enter to keep current)" 1)" || return 1
      [[ -n "$ssh_password_input" ]] && ssh_password="$ssh_password_input"
    else
      ssh_password_input="$(_dk_prompt_secret "SSH password (Enter to auto-generate strong secret)" 1)" || return 1
      if [[ -n "$ssh_password_input" ]]; then
        ssh_password="$ssh_password_input"
      else
        ssh_password="$(_dk_random_secret)"
        ssh_password_generated=1
      fi
    fi
    if [[ "$ssh_password" == "cherny" ]]; then
      _err "Refusing legacy default SSH password 'cherny'; choose a strong password or press Enter to auto-generate."
      return 1
    fi
    if [[ "$ssh_port" != "${prior_ssh_port:-}" || "$ssh_bind" != "${prior_ssh_bind:-}" || "$ssh_password" != "${prior_ssh_password:-}" ]]; then
      ssh_changed=1
    fi
    if [[ "$ssh_password" != "${prior_ssh_password:-}" ]]; then
      ssh_password_changed=1
    fi
  elif [[ -z "$ssh_password" || "$ssh_password" == "cherny" ]]; then
    ssh_password="$(_dk_random_secret)"
  fi

  prior_root_password="$(_dk_read_env CAC_ROOT_PASSWORD)"
  prior_root_password_hash="$(_dk_read_env CAC_ROOT_PASSWORD_HASH)"
  root_password="${CAC_ROOT_PASSWORD:-$prior_root_password}"
  root_password_hash="${CAC_ROOT_PASSWORD_HASH:-$prior_root_password_hash}"
  if [[ -n "$root_password" || -n "$root_password_hash" ]]; then
    root_password_input="$(_dk_prompt_secret "Container root/sudo password (Enter to keep current; 'lock' to disable sudo)" 1)" || return 1
    if [[ "$root_password_input" == "lock" ]]; then
      root_password=""
      root_password_hash=""
      root_password_locked=1
      root_password_changed=1
    elif [[ -n "$root_password_input" ]]; then
      if [[ "$root_password_input" == "cherny" ]]; then
        _err "Refusing trivial root password 'cherny'; choose a strong password."
        return 1
      fi
      root_password="$root_password_input"
      root_password_hash=""
      [[ "$root_password" != "$prior_root_password" || -n "$prior_root_password_hash" ]] && root_password_changed=1
    fi
  else
    root_password_input="$(_dk_prompt_secret "Container root/sudo password (known only to you; Enter to lock/disable sudo)" 1)" || return 1
    if [[ -n "$root_password_input" && "$root_password_input" != "lock" ]]; then
      if [[ "$root_password_input" == "cherny" ]]; then
        _err "Refusing trivial root password 'cherny'; choose a strong password."
        return 1
      fi
      root_password="$root_password_input"
      root_password_hash=""
      root_password_changed=1
    fi
  fi
  if [[ -n "$root_password" && -n "$ssh_password" && "$root_password" == "$ssh_password" ]]; then
    _warn "Root/sudo password matches SSH password; consider using a distinct password known only to you."
  fi

  preferred_shell="${CAC_FAKE_SHELL:-$(_dk_read_env CAC_FAKE_SHELL)}"
  preferred_shell="${preferred_shell:-/bin/zsh}"
  shell_choice="$(_dk_prompt_value "Default interactive shell (bash or zsh)" "${preferred_shell##*/}" 1)" || return 1
  case "$shell_choice" in
    bash|zsh) preferred_shell="/bin/${shell_choice}" ;;
    *) _err "Unsupported shell choice: ${shell_choice}"; return 1 ;;
  esac
  [[ "$preferred_shell" != "$(_dk_read_env CAC_FAKE_SHELL)" ]] && shell_changed=1

  if declare -F _dk_cpp_enabled >/dev/null 2>&1; then
    case "$(_dk_read_env CAC_ENABLE_CPP)" in
      1|true|True|TRUE|on|ON|yes|YES) prior_cpp_enabled="1" ;;
      *) prior_cpp_enabled="0" ;;
    esac
    if _dk_cpp_enabled; then
      cpp_default_prompt="Y"
    fi
    if _dk_prompt_yes_no "Enable optional C++ development toolchain (GCC 13.3, Clang 19, CMake 4.3.5, Conan 2.32, gdb/perf/Valgrind/nvim)?" "$cpp_default_prompt"; then
      cpp_enabled="1"
    else
      cpp_enabled="0"
    fi
    [[ "$cpp_enabled" != "$prior_cpp_enabled" ]] && cpp_changed=1
  fi

  image_ref="${CAC_DOCKER_IMAGE:-$(_dk_read_env CAC_DOCKER_IMAGE)}"
  if [[ -z "$image_ref" ]]; then
    image_ref="$(_dk_default_image_ref)"
  elif [[ -z "${CAC_DOCKER_IMAGE:-}" ]] && _dk_is_legacy_default_image_ref "$image_ref"; then
    _warn "Migrating old default Docker image ref '$image_ref' to '$(_dk_default_image_ref)'"
    image_ref="$(_dk_default_image_ref)"
  elif ! _dk_is_pinned_image_ref "$image_ref"; then
    if [[ -n "${CAC_DOCKER_IMAGE:-}" ]]; then
      _err "CAC_DOCKER_IMAGE must be pinned to an exact tag or digest, not '$image_ref'"
      return 1
    fi
    _warn "Replacing mutable Docker image ref '$image_ref' with pinned default '$(_dk_default_image_ref)'"
    image_ref="$(_dk_default_image_ref)"
  fi

  net_image_ref="${CAC_NET_IMAGE:-$(_dk_read_env CAC_NET_IMAGE)}"
  if [[ -z "$net_image_ref" ]]; then
    net_image_ref="$(_dk_default_net_image_ref)"
  elif ! _dk_is_pinned_image_ref "$net_image_ref"; then
    if [[ -n "${CAC_NET_IMAGE:-}" ]]; then
      _err "CAC_NET_IMAGE must be pinned to an exact tag or digest, not '$net_image_ref'"
      return 1
    fi
    _warn "Replacing mutable gateway Docker image ref '$net_image_ref' with pinned default '$(_dk_default_net_image_ref)'"
    net_image_ref="$(_dk_default_net_image_ref)"
  fi

  direct_keywords="$(_dk_effective_direct_keywords)"
  direct_dns="${CAC_DIRECT_DNS_SERVER:-$(_dk_read_env CAC_DIRECT_DNS_SERVER)}"

  # Validate and render Mihomo chain config BEFORE mutating .env.
  if [[ "$proxy_kind" == "mihomo-chain" && "$keep_prior_chain" -eq 0 ]]; then
    local rendered_chain=""
    rendered_chain="$(_dk_render_mihomo_chain_b64 "$proxy_chain_yaml" "$direct_keywords")" || return 1
    IFS=$'\t' read -r chain_main_b64 chain_policy <<<"$rendered_chain"
    [[ -n "$chain_main_b64" ]] || return 1
    [[ "$chain_main_b64" != "$prior_chain_b64" ]] && proxy_changed=1
  fi

  mkdir -p "${data_dir_abs}/root" "${data_dir_abs}/home"

  if [[ -n "${CAC_DOCKER_BUILD_LOCAL+x}" && -n "${CAC_DOCKER_BUILD_LOCAL}" ]]; then
    build_local="$CAC_DOCKER_BUILD_LOCAL"
  elif _dk_has_env CAC_DOCKER_BUILD_LOCAL; then
    build_local="$(_dk_read_env CAC_DOCKER_BUILD_LOCAL)"
  else
    build_local="$(_dk_default_build_local)"
  fi

  local -a setup_env_ops=()
  if [[ "$proxy_kind" == "mihomo-chain" ]]; then
    setup_env_ops+=(
      set PROXY_URI "mihomo-chain://generated"
      set CAC_SINGBOX_CONFIG_B64 "$chain_main_b64"
      set CAC_PROXY_CHAIN_POLICY "$chain_policy"
      set CAC_PROXY_CHAIN_SOURCE "$proxy_chain_yaml"
    )
  else
    setup_env_ops+=(
      set PROXY_URI "$proxy"
      del CAC_SINGBOX_CONFIG_B64
      del CAC_PROXY_CHAIN_SOURCE
      del CAC_PROXY_CHAIN_POLICY
    )
  fi
  setup_env_ops+=(
    set CAC_PROXY_CONFIG_KIND "$proxy_kind"
    set CAC_DATA "$data_dir"
    set CAC_CONTAINER_NAME "$container_name"
    set CAC_NET_CONTAINER_NAME "$net_container_name"
    set CAC_CONTAINER_RUNTIME_HOSTNAME "$runtime_hostname"
    set CAC_LAN_SUBNET "$lan_subnet"
    set CAC_GATEWAY_IP "$gateway_ip"
    set CAC_MAIN_IP "$main_ip"
    set CAC_DOCKER_IMAGE "$image_ref"
    set CAC_NET_IMAGE "$net_image_ref"
    set CAC_DOCKER_BUILD_LOCAL "$build_local"
    set CAC_ENABLE_SSH "$ssh_enabled"
    set CAC_HOST_SSH_BIND "$ssh_bind"
    set CAC_HOST_SSH_PORT "$ssh_port"
    set CAC_SSH_PASSWORD "$ssh_password"
  )
  if [[ "$root_password_locked" -eq 1 ]]; then
    setup_env_ops+=(del CAC_ROOT_PASSWORD del CAC_ROOT_PASSWORD_HASH)
  elif [[ -n "$root_password_hash" ]]; then
    setup_env_ops+=(set CAC_ROOT_PASSWORD_HASH "$root_password_hash" del CAC_ROOT_PASSWORD)
  elif [[ -n "$root_password" ]]; then
    setup_env_ops+=(set CAC_ROOT_PASSWORD "$root_password" del CAC_ROOT_PASSWORD_HASH)
  else
    setup_env_ops+=(del CAC_ROOT_PASSWORD del CAC_ROOT_PASSWORD_HASH)
  fi
  setup_env_ops+=(
    set CAC_FAKE_SHELL "$preferred_shell"
    set CAC_ENABLE_CPP "$cpp_enabled"
    set CAC_DIRECT_DOMAIN_KEYWORDS "$direct_keywords"
  )
  if [[ -n "$direct_dns" ]]; then
    setup_env_ops+=(set CAC_DIRECT_DNS_SERVER "$direct_dns")
  fi

  # Remove obsolete keys from legacy macvlan / multi-sidecar deployments.
  local legacy_key="" caller_workspace_host="" caller_workspace_set=0
  for legacy_key in "${_DK_LEGACY_ENV_KEYS[@]}"; do
    setup_env_ops+=(del "$legacy_key")
  done
  if [[ -n "${CAC_WORKSPACE_HOST+x}" ]]; then
    caller_workspace_host="$CAC_WORKSPACE_HOST"
    caller_workspace_set=1
  fi
  _dk_write_env_batch "${setup_env_ops[@]}" || return 1
  if [[ "$caller_workspace_set" -eq 1 ]]; then
    export CAC_WORKSPACE_HOST="$caller_workspace_host"
  fi

  _dk_sync_secret_files || return 1
  _ok "Config saved"
  echo ""
  if [[ "$proxy_kind" == "mihomo-chain" ]]; then
    _info "Proxy: \033[1mMihomo YAML chain\033[0m"
  else
    _info "Proxy: \033[1m$(_dk_mask_proxy_display "$proxy")\033[0m"
    if _dk_is_local_smart_proxy_uri "$proxy"; then
      _info "Remote DNS: \033[1m${CAC_PROXY_DNS_MODE:-auto}\033[0m (auto-detects local/LAN proxy port-53 hijack with DoH fallback; configure via \033[1mcac docker net dns\033[0m)"
    fi
  fi
  _info "Base data dir: \033[1m${data_dir_display}\033[0m (persists container /home & /root login, config, and session data)"
  _info "Claude state: \033[1m${data_state_summary}\033[0m"
  _info "Platform: \033[1m${host_os}/${host_arch}\033[0m (Docker image: \033[1m${docker_platform}\033[0m)"
  _info "Image: \033[1m${image_ref}\033[0m"
  if [[ "$cpp_enabled" == "1" ]]; then
    _info "C++ dev: \033[1menabled\033[0m (active workstation image: \033[1m$(_dk_effective_workstation_image_ref)\033[0m)"
  else
    _info "C++ dev: \033[1mdisabled\033[0m (enable anytime with: \033[1mcac docker cpp on\033[0m)"
  fi
  if _dk_wants_local_build; then
    _info "Build mode: \033[1mlocal source build\033[0m"
  else
    _info "Build mode: \033[1mpinned image pull\033[0m"
  fi
  _info "Container: \033[1m${container_name}\033[0m (hostname: ${runtime_hostname})"
  _info "Shell: \033[1m${preferred_shell}\033[0m"
  if [[ "$ssh_enabled" != "0" ]]; then
    _info "SSH: \033[1mssh -p ${ssh_port} ${runtime_user}@$(_dk_ssh_connect_host)\033[0m (bind: ${ssh_bind})"
    if [[ "$ssh_password_generated" -eq 1 ]]; then
      _info "Generated SSH password: \033[1msaved in ${_dk_env_file}\033[0m (reveal with: \033[1mcac docker ssh-password\033[0m)"
    fi
  fi
  if [[ -n "$root_password" || -n "$root_password_hash" ]]; then
    _info "Root/sudo: \033[1mpassword-protected\033[0m (interactive sudo prompts for root password; passwordless sudo disabled)"
  else
    _info "Root/sudo: \033[1mlocked\033[0m (in-container sudo disabled; use \033[1mcac docker root\033[0m from host)"
  fi
  _info "Workspace mount: mounted dynamically from whichever directory you run \033[1mcac docker start\033[0m in (→ /workspace)"
  _dk_warn_ssh_exposure
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled \
    && [[ "$(_dk_dind_mode 2>/dev/null || echo "")" == "rootless" ]] \
    && declare -F _dk_linux_apparmor_userns_restricted >/dev/null 2>&1 \
    && _dk_linux_apparmor_userns_restricted; then
    _warn "Host kernel has kernel.apparmor_restrict_unprivileged_userns = 1 (Ubuntu 24.04+ default), which blocks rootless DinD and agy auto mode."
    _info "Before 'cac docker start', run: \033[1mecho 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-cac-userns.conf && sudo sysctl -p /etc/sysctl.d/99-cac-userns.conf\033[0m"
  fi
  echo ""
  if [[ "$proxy_kind" == "mihomo-chain" ]]; then
    proxy_probe_ok=1
    _info "Proxy probe skipped for Mihomo YAML chain mode; validate runtime with \033[1mcac docker check\033[0m."
  elif _dk_probe_proxy_uri "$proxy"; then
    proxy_probe_ok=1
  else
    _warn "The new proxy was saved, but the quick probe failed."
    _info "The final runtime validation is still \033[1mcac docker check\033[0m."
  fi

  if [[ "$current_state" == "running" && ( "$proxy_changed" -eq 1 || "$shell_changed" -eq 1 || "$data_dir_changed" -eq 1 || "$ssh_changed" -eq 1 || "$root_password_changed" -eq 1 || "$cpp_changed" -eq 1 ) ]]; then
    echo ""
    if [[ "$proxy_changed" -eq 1 && "$proxy_probe_ok" -eq 0 ]]; then
      _warn "Skipping automatic restart because the new proxy did not pass the quick check."
      _info "Saved only. Fix or verify the proxy first, then run: \033[1mcac docker restart net\033[0m"
      return 0
    fi

    # If only gateway-side settings changed (proxy or SSH host port/bind), restart ONLY `net`
    # so the workstation container and active Claude/tmux sessions stay running uninterrupted.
    if [[ "$shell_changed" -eq 0 && "$data_dir_changed" -eq 0 && "$ssh_password_changed" -eq 0 && "$root_password_changed" -eq 0 && "$cpp_changed" -eq 0 ]]; then
      _info "Only network gateway settings changed; the main container does not need to restart."
      if _dk_prompt_yes_no "Restart ONLY the network gateway now (keeps main container running)?" "Y"; then
        _dk_restart_net_only || return 1
        echo ""
        _info "Next: \033[1mcac docker check\033[0m"
        return 0
      fi
      _info "Saved only. Apply later without stopping main container: \033[1mcac docker restart net\033[0m"
      return 0
    fi

    local restart_workspace=""
    running_workspace="$(_dk_workspace_host_mounted 2>/dev/null || true)"
    new_workspace="$(_dk_workspace_host_abs 2>/dev/null || true)"
    if [[ -n "$new_workspace" ]] && _dk_validate_host_mount_path "$new_workspace" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null 2>&1; then
      restart_workspace="$new_workspace"
    elif [[ -n "$running_workspace" && -d "$running_workspace" ]] && _dk_validate_host_mount_path "$running_workspace" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null 2>&1; then
      restart_workspace="$running_workspace"
    else
      restart_workspace="$new_workspace"
    fi
    _warn "Workstation settings changed; restarting both containers is required to apply them."
    [[ -n "$running_workspace" ]] && _info "Current running workspace: \033[1m${running_workspace}\033[0m"
    if [[ -n "$restart_workspace" ]]; then
      if [[ "$restart_workspace" == "$running_workspace" && "$new_workspace" != "$running_workspace" ]]; then
        _info "Restarting from this directory will keep the running /workspace: \033[1m${restart_workspace}\033[0m"
      else
        _info "If you restart now from this shell, /workspace will mount: \033[1m${restart_workspace}\033[0m"
      fi
    fi
    if [[ "$cpp_changed" -eq 1 ]]; then
      restart_reason="updated C++ toolchain setting"
    elif [[ "$root_password_changed" -eq 1 ]]; then
      restart_reason="saved root/sudo password"
    elif [[ "$ssh_password_changed" -eq 1 ]]; then
      restart_reason="saved SSH password"
    elif [[ "$shell_changed" -eq 1 ]]; then
      restart_reason="saved shell settings"
    elif [[ "$data_dir_changed" -eq 1 ]]; then
      restart_reason="saved data directory"
    fi
    if _dk_prompt_yes_no "Restart both containers now to apply the ${restart_reason}?" "N"; then
      if [[ -z "$restart_workspace" || ! -d "$restart_workspace" ]]; then
        _err "Workspace directory does not exist: ${CAC_WORKSPACE_HOST:-$(pwd 2>/dev/null || echo unknown)}"
        return 1
      fi
      _dk_assert_safe_host_mount_path "$restart_workspace" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || return 1
      if [[ "$cpp_changed" -eq 1 ]]; then
        # Prepare the updated workstation image BEFORE stopping the currently running stack
        # so a pull/build error leaves the active session untouched.
        _dk_load_env
        local setup_plat="" setup_ws_img=""
        setup_plat="$(_dk_docker_platform)" || return 1
        if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
          setup_ws_img="$(_dk_effective_workstation_image_ref)"
        else
          setup_ws_img="$_dk_image"
        fi
        if ! _dk_local_image_matches_platform "$setup_ws_img" "$setup_plat"; then
          if _dk_should_build_local; then
            _dk_build_runtime_image_locally || return 1
          else
            _dk_prepare_pinned_runtime_image || return 1
          fi
        fi
      fi
      _warn "Restarting now so the saved settings take effect..."
      CAC_WORKSPACE_HOST="$restart_workspace" _dk_cmd_restart || return 1
      echo ""
      _info "Next: \033[1mcac docker check\033[0m"
      return 0
    fi

    _info "Saved only. The running container keeps its current runtime state until you restart it manually."
    return 0
  fi

  _info "Next: \033[1mcac docker create\033[0m"
}
