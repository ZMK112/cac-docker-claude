# ── cac docker — subcommands and dispatcher ─────────────────────────
# shellcheck disable=SC2154  # globals are defined in cmd_docker_common.sh before sourcing

_dk_run_cac_check() {
  local quick_flag="${1:-}" runtime_user
  runtime_user="$(_dk_runtime_user_name)"
  _dk_compose exec -T -u "$runtime_user" "$_dk_service" \
    timeout 90 sh -c 'unset CAC_GATEWAY_IP; exec /usr/local/bin/cac-check "$@"' _ ${quick_flag:+"$quick_flag"}
}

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
  ls                           List direct domain keywords
  rm <keyword> [keyword...]    Remove direct domain keywords

Examples:
  cac docker direct add akamai-access.com timeresearch rockbund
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

_dk_cmd_create() {
  _dk_init || return 1
  if [[ ! -f "$_dk_env_file" || -z "$(_dk_read_env PROXY_URI)" ]]; then
    _warn "No config found, running setup first..."
    _dk_cmd_setup || return 1
  fi
  _dk_load_env
  _dk_prepare_ssh_password_env || return 1
  echo ""
  if _dk_should_build_local; then
    _dk_build_runtime_image_locally || return 1
  else
    _dk_prepare_pinned_runtime_image || return 1
  fi
  echo ""
  _ok "Image ready"
  _info "Start with: \033[1mcac docker start\033[0m"
}

# shellcheck disable=SC2120
_dk_cmd_start() {
  local override_workspace="${1:-}"
  if [[ -n "$override_workspace" ]]; then
    # shellcheck disable=SC2034
    local CAC_WORKSPACE_HOST="$override_workspace"
  fi
  _dk_init || return 1
  local ssh_enabled ssh_port current_state net_state running_workspace requested_workspace runtime_user
  if [[ ! -f "$_dk_env_file" || -z "$(_dk_read_env PROXY_URI)" ]]; then
    _warn "No config found, running setup first..."
    _dk_cmd_setup || return 1
  fi
  _dk_load_env
  if [[ -n "$override_workspace" ]]; then
    CAC_WORKSPACE_HOST="$override_workspace"
  fi
  local _dk_pinned_compose_project="${_dk_pinned_compose_project:-}"
  if [[ -z "$_dk_pinned_compose_project" ]]; then
    _dk_preserve_existing_compose_project || return 1
    _dk_pinned_compose_project="$_dk_preserved_compose_project"
  fi
  _dk_prepare_ssh_password_env || return 1
  local dind_on=0 dind_state=""
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi
  _dk_query_compose_service_states "$dind_on"
  current_state="$_dk_ps_main_state"
  net_state="$_dk_ps_net_state"
  dind_state="$_dk_ps_dind_state"
  if [[ "$_dk_ps_matched_any" -eq 0 ]]; then
    # Fallback for test mocks returning unstructured output or non-Compose containers.
    if ! _dk_fn_has_marker _dk_container_state "_dk_compose ps --all"; then
      current_state="$(_dk_container_state)"
    fi
    if [[ "$dind_on" -eq 1 ]] && ! _dk_fn_has_marker _dk_dind_state "_dk_dind_container_name"; then
      dind_state="$(_dk_dind_state)"
    fi
  elif [[ "$current_state" == "running" && "$net_state" == "running" && "$dind_on" -eq 1 && -z "$dind_state" ]]; then
    dind_state="$(_dk_dind_state)"
  fi
  if [[ "$current_state" == "running" && "$net_state" == "running" && ( "$dind_on" -eq 0 || "$dind_state" == "running" ) ]]; then
    if ! _dk_wait_runtime_ready; then
      _err "Existing containers are not ready. Check cac docker status and cac docker check."
      return 1
    fi
    requested_workspace="$(_dk_workspace_host_abs 2>/dev/null || echo "")"
    ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
    ssh_enabled="${ssh_enabled:-1}"
    _ok "Container already running"
    local _cname="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}" _cfg_ws_img="" _cfg_ws_id="" _run_ws_id="" _run_ws_ref=""
    _cname="${_cname:-boris-main}"
    if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
      _cfg_ws_img="$(_dk_effective_workstation_image_ref)"
    else
      _cfg_ws_img="$_dk_image"
    fi
    local _run_ws_meta=""
    _run_ws_meta="$(_dk_host_docker inspect -f '{{.Image}}|{{.Config.Image}}|{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "$_cname" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
    if [[ "$_run_ws_meta" == *"|"* ]]; then
      IFS='|' read -r _run_ws_id _run_ws_ref running_workspace <<<"$_run_ws_meta"
    else
      _run_ws_id="$_run_ws_meta"
      _run_ws_ref=""
      running_workspace=""
    fi
    if [[ -z "$running_workspace" ]] || ! _dk_fn_has_marker _dk_workspace_host_current "_dk_workspace_host_mounted" || ! _dk_fn_has_marker _dk_workspace_host_mounted 'Destination "/workspace"'; then
      running_workspace="$(_dk_workspace_host_current 2>/dev/null || echo "")"
    fi
    _dk_image_id_into _cfg_ws_id "$_cfg_ws_img"
    if [[ -n "$_run_ws_id" ]] && { [[ -n "$_cfg_ws_id" && "$_run_ws_id" != "$_cfg_ws_id" ]] || [[ -z "$_cfg_ws_id" && -n "$_run_ws_ref" && "$_run_ws_ref" != "$_cfg_ws_img" ]]; }; then
      _warn "Running container image (${_run_ws_ref:-$_run_ws_id}) differs from configured image (${_cfg_ws_img})."
      _info "Apply the updated image with: \033[1mcac docker restart\033[0m"
    fi
    _dk_clip_autostart_if_supported
    _info "Base data:    \033[1m$(_dk_data_dir_display)\033[0m (container /home & /root login/config)"
    [[ -n "$running_workspace" ]] && _info "Workspace:    \033[1m/workspace\033[0m (host: ${running_workspace})"
    if [[ -n "$requested_workspace" && -n "$running_workspace" && "$requested_workspace" != "$running_workspace" ]]; then
      _info "Current directory would mount as /workspace after restart: \033[1m${requested_workspace}\033[0m"
      _info "Use: \033[1mcac docker restart\033[0m"
    fi
    [[ "$ssh_enabled" != "0" ]] && _info "Remote clip:  \033[1m$(_dk_clip_remote_command_hint)\033[0m"
    _info "Enter with:   \033[1mcac docker enter\033[0m"
    _info "Check with:   \033[1mcac docker check\033[0m"
    return 0
  fi
  if [[ "${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}" == "mihomo-chain" ]]; then
    local start_chain_src=""
    start_chain_src="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
    if [[ -n "$start_chain_src" && -f "$start_chain_src" ]]; then
      if ! _dk_refresh_mihomo_chain_configs "$start_chain_src"; then
        _err "Failed to refresh Mihomo proxy chain config from ${start_chain_src}; refusing to start with stale cached config."
        return 1
      fi
      _dk_load_env
      if [[ -n "$override_workspace" ]]; then
        CAC_WORKSPACE_HOST="$override_workspace"
      fi
    elif [[ -n "$start_chain_src" ]]; then
      _warn "Mihomo proxy chain source file not found (${start_chain_src}); using cached sing-box config."
    fi
  fi
  _dk_prepare_host_ports || return 1
  local target_platform start_workspace="" data_dir_abs=""
  data_dir_abs="$(_dk_data_dir_abs)" || return 1
  _dk_assert_safe_data_dir_path "$data_dir_abs" || return 1
  start_workspace="$(_dk_workspace_host_abs)" || {
    _err "Workspace directory does not exist: ${CAC_WORKSPACE_HOST:-$(pwd)}"
    return 1
  }
  _dk_assert_safe_host_mount_path "$start_workspace" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || return 1
  if [[ "$dind_on" -eq 1 ]]; then
    local start_dind_mode=""
    start_dind_mode="$(_dk_dind_mode)" || return 1
    _dk_dind_assert_mode_allowed "$start_dind_mode" || return 1
    if declare -F _dk_dind_preflight_rootless_host >/dev/null 2>&1; then
      _dk_dind_preflight_rootless_host "$start_dind_mode" || return 1
    fi
  fi
  _dk_docker_platform_into target_platform || return 1
  local need_prepare=0 dind_img="" cpp_on=0 ws_img=""
  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    cpp_on=1
  fi
  if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
    ws_img="$(_dk_effective_workstation_image_ref)"
  else
    ws_img="$_dk_image"
  fi
  if [[ "$dind_on" -eq 1 ]]; then
    dind_img="$(_dk_dind_image_ref 2>/dev/null || true)"
  fi
  _dk_image_meta_prefetch "$ws_img" "$_dk_net_image" ${dind_img:+"$dind_img"}
  if ! _dk_local_image_matches_platform "$ws_img" "$target_platform" \
    || ! _dk_local_image_matches_platform "$_dk_net_image" "$target_platform"; then
    need_prepare=1
  fi
  if [[ "$dind_on" -eq 1 && -n "$dind_img" ]] && ! _dk_local_image_matches_platform "$dind_img" "$target_platform"; then
    need_prepare=1
  fi
  local stack_extras=""
  [[ "$cpp_on" -eq 1 ]] && stack_extras="${stack_extras} + cpp"
  [[ "$dind_on" -eq 1 ]] && stack_extras="${stack_extras} + dind"
  _info "Starting isolated stack (gateway + workstation${stack_extras}, ${target_platform})..."
  if _dk_should_build_local; then
    if _dk_force_local_rebuild || [[ "$need_prepare" -eq 1 ]]; then
      _dk_build_runtime_image_locally || return 1
    fi
  elif [[ "$need_prepare" -eq 1 ]]; then
    _dk_prepare_pinned_runtime_image || return 1
  fi
  _dk_skip_dind_host_preflight=1 _dk_compose up -d || return 1
  _dk_ro_cache_reset

  local state
  if _dk_wait_runtime_ready; then
    runtime_user="$(_dk_runtime_user_name)"
    ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
    ssh_enabled="${ssh_enabled:-1}"
    ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
    ssh_port="${ssh_port:-2222}"
    _ok "Container running"
    _dk_clip_autostart_if_supported
    _info "Enter with:   \033[1mcac docker enter\033[0m"
    _info "Check with:   \033[1mcac docker check\033[0m"
    if [[ "$ssh_enabled" != "0" ]]; then
      _info "SSH with:     \033[1mssh -p ${ssh_port} ${runtime_user}@$(_dk_ssh_connect_host)\033[0m"
      _info "Remote clip:  \033[1m$(_dk_clip_remote_command_hint)\033[0m"
    fi
    _dk_warn_ssh_exposure
    _info "Forward port: \033[1mcac docker port <port>\033[0m"
    _info "Base data:    \033[1m$(_dk_data_dir_display)\033[0m (container /home & /root login/config)"
    _info "Workspace:    \033[1m/workspace\033[0m (host: $(_dk_workspace_host_current 2>/dev/null || echo unset))"
  else
    state="$(_dk_container_state)"
    _err "Container state: $state"
    _dk_abort_startup
    return 1
  fi
}

_dk_cmd_stop() {
  _dk_init_readonly || return 1
  local _dk_pinned_compose_project="${_dk_pinned_compose_project:-}"
  if [[ -z "$_dk_pinned_compose_project" ]]; then
    _dk_preserve_existing_compose_project --best-effort || return 1
    _dk_pinned_compose_project="$_dk_preserved_compose_project"
  fi
  _dk_port_stop_all
  _dk_clip_stop --quiet || true
  _info "Stopping container..."
  _dk_compose down --remove-orphans || return $?
  _ok "Stopped"
}

_dk_cmd_restart() {
  local target="${1:-}"
  case "$target" in
    net|network|gateway)
      if [[ -n "${2:-}" ]]; then
        _dk_net_set_proxy "$2"
      else
        _dk_restart_net_only
      fi
      return $?
      ;;
    ""|all) ;;
    *)
      _err "Usage: cac docker restart [net [proxy_uri|mihomo.yaml]]"
      return 1
      ;;
  esac
  local workspace_host=""
  workspace_host="$(_dk_workspace_host_abs)" || {
    _err "Workspace directory does not exist: ${CAC_WORKSPACE_HOST:-$(pwd 2>/dev/null || echo unknown)}"
    return 1
  }
  _dk_assert_safe_host_mount_path "$workspace_host" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || return 1
  # Validate .env, mounts.json, and secret files BEFORE tearing down the active session.
  _dk_init || return 1
  local _dk_pinned_compose_project=""
  _dk_preserve_existing_compose_project || return 1
  _dk_pinned_compose_project="$_dk_preserved_compose_project"
  _info "Restarting with workspace: \033[1m${workspace_host}\033[0m → /workspace"
  local snapshot=""
  snapshot="$(_dk_recovery_snapshot 2>/dev/null)" || snapshot=""
  _dk_cmd_stop || return $?
  if ! _dk_cmd_start "$workspace_host"; then
    _dk_recover_stack "$snapshot" || true
    return 1
  fi
}

_dk_net_set_proxy() {
  local raw_proxy="${1:-}" proxy="" proxy_chain_yaml="" direct_keywords=""
  local chain_main_b64="" chain_policy="" host_os=""
  local had_prev_env=0 prev_had_proxy=0 k=""
  local -a env_ops=() rollback_ops=()
  local saved_msg=""
  if [[ "$raw_proxy" == --stdin ]]; then
    raw_proxy=""
    if [[ -t 0 ]]; then
      raw_proxy="$(_dk_prompt_secret "Proxy URI or Mihomo YAML path (input hidden)")" || return 1
    else
      IFS= read -r raw_proxy || [[ -n "$raw_proxy" ]] || return 1
      raw_proxy="${raw_proxy%$'\r'}"
    fi
  fi
  if [[ -z "$raw_proxy" ]]; then
    _err "Usage: cac docker net proxy <proxy_uri|mihomo.yaml|--stdin>"
    return 1
  fi
  _dk_init || return 1
  _dk_load_env
  host_os="$(_cac_host_os)" || return 1

  if proxy_chain_yaml="$(_dk_yaml_file_abs "$raw_proxy" 2>/dev/null)"; then
    local rendered_chain=""
    direct_keywords="$(_dk_effective_direct_keywords)"
    _info "Mihomo YAML detected; generating sing-box TUN chain config..."
    rendered_chain="$(_dk_render_mihomo_chain_b64 "$proxy_chain_yaml" "$direct_keywords")" || return 1
    IFS=$'\t' read -r chain_main_b64 chain_policy <<<"$rendered_chain"
    [[ -n "$chain_main_b64" ]] || return 1
    env_ops=(
      set PROXY_URI "mihomo-chain://generated"
      set CAC_PROXY_CONFIG_KIND "mihomo-chain"
      set CAC_SINGBOX_CONFIG_B64 "$chain_main_b64"
      set CAC_PROXY_CHAIN_POLICY "$chain_policy"
      set CAC_PROXY_CHAIN_SOURCE "$proxy_chain_yaml"
    )
    saved_msg="Saved Mihomo chain proxy (policy: ${chain_policy})"
  else
    local allow_unverified_hy2_pin=""
    allow_unverified_hy2_pin="${CAC_ALLOW_UNVERIFIED_HY2_PIN:-$(_dk_read_env CAC_ALLOW_UNVERIFIED_HY2_PIN)}"
    allow_unverified_hy2_pin="${allow_unverified_hy2_pin:-0}"
    proxy="$(_dk_normalize_proxy_uri "$raw_proxy")"
    _dk_validate_proxy_uri_for_singbox "$proxy" "$allow_unverified_hy2_pin" "$raw_proxy" || return 1
    case "$proxy" in
      host.docker.internal:*|*://*host.docker.internal:*)
        _info "Rewrote loopback proxy to \033[1m$(_dk_mask_proxy_display "$proxy")\033[0m for gateway access"
        if [[ "$host_os" == "linux" ]]; then
          _warn "On Linux, ensure the host proxy listens on 0.0.0.0 (or docker0) so host.docker.internal can reach it."
        fi
        ;;
    esac
    env_ops=(
      set PROXY_URI "$proxy"
      set CAC_PROXY_CONFIG_KIND "uri"
      del CAC_SINGBOX_CONFIG_B64
      del CAC_PROXY_CHAIN_SOURCE
      del CAC_PROXY_CHAIN_POLICY
    )
    saved_msg="Saved proxy: $(_dk_mask_proxy_display "$proxy")"
  fi

  # Capture only the 5 proxy keys in memory for locked, secret-file-free rollback that
  # never clobbers concurrent updates to unrelated keys in .env.
  if [[ -f "$_dk_env_file" && ! -L "$_dk_env_file" ]]; then
    had_prev_env=1
    if [[ -n "$(_dk_read_env PROXY_URI)" || -n "$(_dk_read_env CAC_SINGBOX_CONFIG_B64)" ]]; then
      prev_had_proxy=1
    fi
  fi
  for k in PROXY_URI CAC_PROXY_CONFIG_KIND CAC_SINGBOX_CONFIG_B64 CAC_PROXY_CHAIN_SOURCE CAC_PROXY_CHAIN_POLICY; do
    if [[ "$had_prev_env" -eq 1 ]] && _dk_has_env "$k"; then
      rollback_ops+=(set "$k" "$(_dk_read_env "$k")")
    else
      rollback_ops+=(del "$k")
    fi
  done

  _dk_write_env_batch "${env_ops[@]}" || return 1
  _ok "$saved_msg"

  if _dk_skip_mihomo_refresh=1 _dk_restart_net_only; then
    return 0
  fi

  _warn "New proxy gateway failed to become ready; rolling back previous proxy configuration..."
  if _dk_write_env_batch "${rollback_ops[@]}"; then
    if [[ "$had_prev_env" -eq 0 && -f "$_dk_env_file" && ! -s "$_dk_env_file" ]]; then
      rm -f "$_dk_env_file" 2>/dev/null || true
    fi
    _dk_env_reset_loaded
    _dk_load_env || true
    if declare -F _dk_sync_secret_files >/dev/null 2>&1; then
      _dk_sync_secret_files >/dev/null 2>&1 || true
    fi
    if [[ "$prev_had_proxy" -eq 1 ]]; then
      if _dk_skip_mihomo_refresh=1 _dk_restart_net_only; then
        _warn "Rolled back to previous proxy configuration and restored network gateway."
      else
        _err "Restored previous ${_dk_env_file}, but automatic rollback restart of network gateway failed; check: cac docker net logs"
      fi
    else
      _warn "Restored previous ${_dk_env_file}."
    fi
  else
    _err "Failed to roll back previous proxy keys in ${_dk_env_file}"
  fi
  return 1
}

_dk_cmd_net_status() {
  _dk_init_readonly || return 1
  _dk_load_env
  local net_state net_health net_platform main_state proxy_kind proxy _h _p _rest
  local ssh_enabled ssh_bind ssh_port tun_status="inactive" ks_status="inactive" v6_status="unknown"
  _dk_inspect_stack_containers 0
  net_state="$_dk_insp_net_state"
  net_health="$_dk_insp_net_health"
  main_state="$_dk_insp_main_state"
  if ! _dk_fn_has_marker _dk_container_state "_dk_compose ps --all"; then
    main_state="$(_dk_container_state)"
  fi
  _dk_image_platform_into net_platform "$_dk_net_image"
  proxy_kind="${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}"
  proxy="$(_dk_read_env PROXY_URI)"
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"

  echo ""
  printf "\033[1mcac docker net status\033[0m\n"
  echo ""
  printf "  Gateway:    %s (%s%s)\n" "${CAC_NET_CONTAINER_NAME:-boris-net}" "${net_state:-not created}" "${net_health:+, $net_health}"
  printf "  Net image:  %s (%s)\n" "$_dk_net_image" "${net_platform:-not built}"
  if [[ "$proxy_kind" == "mihomo-chain" ]]; then
    printf "  Proxy:      mihomo-chain (%s)\n" "${CAC_PROXY_CHAIN_POLICY:-auto}"
    [[ -n "${CAC_PROXY_CHAIN_SOURCE:-}" ]] && printf "  Source:     %s\n" "$CAC_PROXY_CHAIN_SOURCE"
  elif [[ -n "$proxy" ]]; then
    printf "  Proxy:      %s\n" "$(_dk_mask_proxy_display "$proxy")"
  else
    printf "  Proxy:      \033[33mnot configured\033[0m\n"
  fi
  printf "  LAN subnet: %s (gw %s -> main %s)\n" "${CAC_LAN_SUBNET:-192.168.188.0/24}" "${CAC_GATEWAY_IP:-192.168.188.2}" "${CAC_MAIN_IP:-192.168.188.10}"
  if [[ "$ssh_enabled" == "0" ]]; then
    printf "  SSH listen: disabled (CAC_ENABLE_SSH=0)\n"
  else
    printf "  SSH listen: %s:%s -> %s:%s\n" "$ssh_bind" "$ssh_port" "${CAC_MAIN_IP:-192.168.188.10}" "${CAC_SSH_CONTAINER_PORT:-22}"
  fi

  if [[ "$net_state" == "running" ]]; then
    local _net_probe_out="" _net_probe_line=""
    _net_probe_out="$(_dk_compose exec -T "$_dk_net_service" sh -c '
      backend_line="inactive"
      if [ -r /run/cac-net/status.json ]; then
        parsed="$(python3 -c '\''import json; d=json.load(open("/run/cac-net/status.json")); b=d.get("backend","none"); t=d.get("tun_dev",""); m=d.get("effective_mode",b); r=d.get("ready",False); print(("active (%s%s)" % (m, (" + " + t) if t else "")) if r else ("not ready (%s)" % m))'\'' 2>/dev/null || true)"
        [ -n "$parsed" ] && backend_line="$parsed"
      elif [ -d /sys/class/net/tun0 ] && pgrep -x sing-box >/dev/null 2>&1; then
        backend_line="active (sing-box + tun0)"
      elif ip -o link show tun0 >/dev/null 2>&1 && pgrep -x sing-box >/dev/null 2>&1; then
        backend_line="active (sing-box + tun0)"
      fi
      ks_line="inactive"
      nft list table inet cac_killswitch 2>/dev/null | grep -q "policy drop" && ks_line="enforced (forward drop)"
      v6_line="partial"
      if [ ! -d /proc/sys/net/ipv6 ]; then
        v6_line="blocked (kernel disabled)"
      elif [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = "1" ] && nft list table ip6 cac_block_v6 2>/dev/null | grep -q "policy drop"; then
        v6_line="blocked"
      fi
      printf "BACKEND=%s\nKS=%s\nV6=%s\n" "$backend_line" "$ks_line" "$v6_line"
    ' 2>/dev/null | tr -d '\r' || true)"
    while IFS= read -r _net_probe_line; do
      case "$_net_probe_line" in
        BACKEND=*) tun_status="${_net_probe_line#BACKEND=}" ;;
        KS=*)      ks_status="${_net_probe_line#KS=}" ;;
        V6=*)      v6_status="${_net_probe_line#V6=}" ;;
      esac
    done <<<"$_net_probe_out"
    [[ -n "$v6_status" ]] || v6_status="unknown"
    printf "  Backend:    %s\n" "$tun_status"
    printf "  KillSwitch: %s\n" "$ks_status"
    printf "  IPv6:       %s\n" "$v6_status"
  fi
  printf "  Main state: %s\n" "${main_state:-not created}"
  echo ""
}

_dk_cmd_net() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    restart)
      if [[ -n "${1:-}" ]]; then
        _dk_net_set_proxy "$1"
      else
        _dk_restart_net_only
      fi
      ;;
    proxy|set-proxy)
      _dk_net_set_proxy "${1:-}"
      ;;
    status)
      _dk_cmd_net_status
      ;;
    logs)
      _dk_init_readonly || return 1
      _dk_compose logs --tail=50 -f "$_dk_net_service"
      ;;
    ""|help|-h|--help)
      cat <<'EOF'
Usage: cac docker net <subcommand>

  restart [proxy|yaml]  Hot-restart ONLY the network gateway (main container stays running)
  proxy <proxy|yaml>    Update proxy URI or Mihomo YAML and hot-restart ONLY the gateway
  proxy --stdin         Read one URI or YAML path privately from stdin or a hidden prompt
  status                Show gateway container, TUN, kill-switch, IPv6, and SSH forwarding state
  logs                  Follow network gateway container logs
EOF
      ;;
    *)
      _err "Unknown net subcommand: $action"
      _info "Use: cac docker net help"
      return 1
      ;;
  esac
}

_dk_docker_err_is_not_found() {
  local msg=""
  msg="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  case "$msg" in
    *"no such image"*|*"no such object"*|*"no such container"*|*"not found"*) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_project_image_cleanup_candidates() {
  local current_id="" err_out="" protected_file="" images_file="" container_id=""
  local ps_out="" ls_out="" ref=""
  local -a protect_refs=("$_dk_image" "$_dk_net_image")

  protected_file="$(mktemp)" || return 1
  images_file="$(mktemp)" || { rm -f "$protected_file"; return 1; }

  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    local cpp_ref=""
    cpp_ref="$(_dk_cpp_image_ref 2>/dev/null || true)"
    [[ -n "$cpp_ref" ]] && protect_refs+=("$cpp_ref")
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    local dind_ref=""
    dind_ref="$(_dk_dind_image_ref 2>/dev/null || true)"
    [[ -n "$dind_ref" ]] && protect_refs+=("$dind_ref")
  fi

  for ref in "${protect_refs[@]}"; do
    [[ -n "$ref" ]] || continue
    if current_id="$(_dk_host_docker image inspect -f '{{.Id}}' "$ref" 2>&1)"; then
      [[ -n "$current_id" ]] && printf '%s\n' "$current_id" >> "$protected_file"
    elif ! _dk_docker_err_is_not_found "$current_id"; then
      _err "Failed to inspect protected image ${ref}: ${current_id:-unknown error}"
      rm -f "$protected_file" "$images_file"
      return 1
    fi
  done

  if ! ps_out="$(_dk_host_docker ps -aq 2>&1)"; then
    _err "Failed to list containers before old image cleanup: ${ps_out:-unknown error}"
    rm -f "$protected_file" "$images_file"
    return 1
  fi
  local -a container_ids=()
  while IFS= read -r container_id; do
    [[ -n "$container_id" ]] && container_ids+=("$container_id")
  done <<< "$ps_out"
  if (( ${#container_ids[@]} > 0 )); then
    if err_out="$(_dk_host_docker inspect -f '{{.Image}}' "${container_ids[@]}" 2>&1)"; then
      [[ -n "$err_out" ]] && printf '%s\n' "$err_out" >> "$protected_file"
    else
      for container_id in "${container_ids[@]}"; do
        if err_out="$(_dk_host_docker inspect -f '{{.Image}}' "$container_id" 2>&1)"; then
          [[ -n "$err_out" ]] && printf '%s\n' "$err_out" >> "$protected_file"
        elif ! _dk_docker_err_is_not_found "$err_out"; then
          _err "Failed to inspect container ${container_id} before old image cleanup: ${err_out:-unknown error}"
          rm -f "$protected_file" "$images_file"
          return 1
        fi
      done
    fi
  fi

  if ! ls_out="$(_dk_host_docker image ls --no-trunc --filter "label=com.cac-docker-claude.project=true" \
    --format '{{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}\t{{.CreatedSince}}' 2>&1)"; then
    _err "Failed to list labeled project images: ${ls_out:-unknown error}"
    rm -f "$protected_file" "$images_file"
    return 1
  fi
  [[ -n "$ls_out" ]] && printf '%s\n' "$ls_out" >> "$images_file"

  if ! ls_out="$(_dk_host_docker image ls --no-trunc \
    --format '{{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}\t{{.CreatedSince}}' 2>&1)"; then
    _err "Failed to list local Docker images: ${ls_out:-unknown error}"
    rm -f "$protected_file" "$images_file"
    return 1
  fi
  if [[ -n "$ls_out" ]]; then
    printf '%s\n' "$ls_out" | awk -F '\t' '
      $2 == "ghcr.io/zmk112/cac-docker-claude" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-cpp" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-cpp-dind-client" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-net" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-dind" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-dind-rootless" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-dind-client" ||
      $2 == "ghcr.io/zmk112/claude-docker" ||
      $2 == "ghcr.io/zmk112/claude-docker-net" ||
      $2 == "ghcr.io/zmk112/cac-docker" ||
      $2 == "ghcr.io/nmhjklnm/cac-docker" { print }
    ' >> "$images_file"
  fi

  local rc=0
  awk -F '\t' -v mode="${1:-all}" '
    FILENAME == ARGV[1] { if ($1 != "") protected[$1] = 1; next }
    {
      id=$1; repo=$2; tag=$3
      if (id == "" || seen[id "|" repo "|" tag]++) next
      if (mode == "retain") {
        if (repo == "<none>" || tag !~ /^v[0-9]+\.[0-9]+\.[0-9]+$/) next
        split(substr(tag, 2), v, /\./)
        ver=sprintf("v%012d.%012d.%012d", v[1], v[2], v[3])
        if (ver > first[repo]) { second[repo]=first[repo]; first[repo]=ver }
        else if (ver != first[repo] && ver > second[repo]) second[repo]=ver
        version[NR]=ver
      }
      if (id in protected) next
      ref = (repo == "<none>" || tag == "<none>") ? id : (repo ":" tag)
      row[NR]=ref "\t" repo "\t" tag "\t" $4 "\t" $5
      repos[NR]=repo
    }
    END {
      for (i=1; i<=NR; i++) if (i in row) {
        if (mode == "retain" && version[i] >= second[repos[i]]) continue
        print row[i]
      }
    }
  ' "$protected_file" "$images_file" || rc=$?

  rm -f "$protected_file" "$images_file"
  return "$rc"
}

_dk_cleanup_project_images_now() {
  local candidates ref _repo _tag _size _created removed=0 failed=0
  local approved="${1:-}"
  if ! candidates="$(_dk_project_image_cleanup_candidates retain)"; then
    _err "Aborted old project image cleanup because Docker image discovery failed."
    return 1
  fi
  [[ -n "$candidates" ]] || return 0

  while IFS=$'\t' read -r ref _repo _tag _size _created; do
    [[ -n "$ref" ]] || continue
    if [[ -n "$approved" ]] && ! cut -f1 <<<"$approved" | grep -Fxq -- "$ref"; then continue; fi
    if _dk_host_docker image rm "$ref"; then
      removed=$((removed + 1))
    else
      failed=$((failed + 1))
    fi
  done <<< "$candidates"

  if [[ "$failed" -eq 0 ]]; then
    _ok "Removed ${removed} old project image(s)"
  else
    _warn "Removed ${removed} old project image(s); ${failed} image(s) could not be removed"
    return 1
  fi
}

_dk_prompt_cleanup_project_images() {
  local candidates ref _repo _tag size created
  if ! candidates="$(_dk_project_image_cleanup_candidates retain)"; then
    _warn "Skipping old project image cleanup because Docker image discovery failed."
    return 1
  fi
  [[ -n "$candidates" ]] || return 0

  echo ""
  _warn "Found old cac-docker-claude images that are not used by current containers."
  while IFS=$'\t' read -r ref _repo _tag size created; do
    [[ -n "$ref" ]] || continue
    printf '  %s  %s  %s\n' "$ref" "${size:-unknown-size}" "${created:-unknown-age}"
  done <<< "$candidates"

  if ! _dk_prompt_yes_no "Remove these old project images now?" "N"; then
    _info "Skipped old image cleanup."
    return 0
  fi

  _dk_cleanup_project_images_now "$candidates"
}

_dk_cmd_rebuild() {
  local refresh_claude=0 refresh_codex=0 refresh_agy=0 disable_seed_cache="${CAC_DISABLE_SEED_CACHE:-0}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --refresh-agents)
        refresh_claude=1
        refresh_codex=1
        refresh_agy=1
        shift
        ;;
      --refresh-claude)
        refresh_claude=1
        shift
        ;;
      --refresh-codex)
        refresh_codex=1
        shift
        ;;
      --refresh-agy)
        refresh_agy=1
        shift
        ;;
      --no-seed-cache)
        disable_seed_cache=1
        shift
        ;;
      -h|--help)
        cat <<'EOF'
Usage: cac docker rebuild [options]

Rebuild local Docker images using cached base/agent layers and host seed cache
(~/.cac/cache/seeds/<arch>) so Claude Code (320 MB) and Agy (317 MB) are NOT
re-downloaded unless explicitly requested.

Options:
  --refresh-agents   Force re-download latest Claude Code, Codex, and Agy
  --refresh-claude   Force re-download latest Claude Code only
  --refresh-codex    Force re-download latest Codex CLI only
  --refresh-agy      Force re-download latest Agy CLI only
  --no-seed-cache    Ignore host local seed cache for this build
  -h, --help         Show this help
EOF
        return 0
        ;;
      *)
        _err "Unknown option for 'cac docker rebuild': $1"
        _info "Use: cac docker rebuild --help"
        return 1
        ;;
    esac
  done

  _dk_init || return 1
  local state="not created" recreate_workspace="" bust_ts="" built_locally=1
  if ! _dk_can_build_local; then
    built_locally=0
    _warn "Local Dockerfiles are not present in $(_docker_dir); refreshing pinned prebuilt images instead of rebuilding locally."
    if [[ "$refresh_claude" -eq 1 || "$refresh_codex" -eq 1 || "$refresh_agy" -eq 1 ]]; then
      _warn "--refresh-* flags only apply to local Dockerfile builds and will be ignored for prebuilt images."
    fi
  fi
  state="$(_dk_container_state)"
  recreate_workspace="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)"
  local snapshot=""
  if [[ "$state" == running ]]; then snapshot="$(_dk_recovery_snapshot 2>/dev/null)" || snapshot=""; fi
  bust_ts="$(date +%s)"

  local c_bust="${CAC_CLAUDE_CACHE_BUST:-0}" x_bust="${CAC_CODEX_CACHE_BUST:-0}" a_bust="${CAC_AGY_CACHE_BUST:-0}"
  [[ "$refresh_claude" -eq 1 ]] && c_bust="$bust_ts"
  [[ "$refresh_codex" -eq 1 ]] && x_bust="$bust_ts"
  [[ "$refresh_agy" -eq 1 ]] && a_bust="$bust_ts"

  CAC_DOCKER_REBUILD=1 \
    CAC_CLAUDE_CACHE_BUST="$c_bust" \
    CAC_CODEX_CACHE_BUST="$x_bust" \
    CAC_AGY_CACHE_BUST="$a_bust" \
    CAC_DISABLE_SEED_CACHE="$disable_seed_cache" \
    _dk_cmd_create || return 1

  echo ""
  if [[ "$state" == "running" || "$state" == "exited" || "$state" == "created" || "$state" == "restarting" ]]; then
    _dk_load_env
    if [[ "${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}" == "mihomo-chain" ]]; then
      local start_chain_src=""
      start_chain_src="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
      if [[ -n "$start_chain_src" && -f "$start_chain_src" ]]; then
        if ! _dk_refresh_mihomo_chain_configs "$start_chain_src"; then
          _err "Failed to refresh Mihomo proxy chain config from ${start_chain_src}; refusing to recreate container with stale cached config."
          return 1
        fi
        _dk_load_env
      elif [[ -n "$start_chain_src" ]]; then
        _warn "Mihomo proxy chain source file not found (${start_chain_src}); using cached sing-box config."
      fi
    fi
    _dk_prepare_host_ports || return 1
    if [[ "$built_locally" -eq 1 ]]; then
      _info "Recreating existing container to use the rebuilt image..."
    else
      _info "Recreating existing container to use the refreshed prebuilt image..."
    fi
    if CAC_WORKSPACE_HOST="$recreate_workspace" _dk_compose up -d --force-recreate &&
       CAC_WORKSPACE_HOST="$recreate_workspace" _dk_wait_runtime_ready; then
      if [[ "$built_locally" -eq 1 ]]; then
        _ok "Container recreated with rebuilt image"
      else
        _ok "Container recreated with refreshed prebuilt image"
      fi
      _info "Next: \033[1mcac docker check\033[0m"
    else
      _err "Container did not finish initialization after rebuild"
      _dk_abort_startup
      _dk_recover_stack "$snapshot" || true
      return 1
    fi
  else
    _info "Next: \033[1mcac docker start\033[0m"
  fi
  _dk_prompt_cleanup_project_images
}

_dk_cmd_enter() {
  _dk_init_readonly || return 1
  local shell_path runtime_user
  runtime_user="$(_dk_runtime_user_name)"
  shell_path="${CAC_FAKE_SHELL:-$(_dk_read_env CAC_FAKE_SHELL)}"
  shell_path="${shell_path:-/bin/bash}"
  _dk_compose exec -u "$runtime_user" "$_dk_service" "$shell_path" -l
}

_dk_cmd_root() {
  _dk_init_readonly || return 1
  if [[ $# -gt 0 ]]; then
    _dk_compose exec -u root -e HOME=/root -e USER=root -e LOGNAME=root "$_dk_service" "$@"
  else
    _dk_compose exec -u root -e HOME=/root -e USER=root -e LOGNAME=root "$_dk_service" /bin/bash -l
  fi
}

_dk_stats_alerts() {
  local states stats require_dind=0
  if _dk_dind_enabled; then require_dind=1; fi
  states="$(_dk_host_docker inspect -f '{{.Name}} {{.State.Status}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{index .Config.Labels "com.docker.compose.service"}}' "$@")" || return 1
  stats="$(_dk_host_docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemPerc}} {{.PIDs}}' "$@")" || return 1
  printf '%s\n' "$states" "$stats" | LC_ALL=C awk -v dind="$require_dind" '
    /^\// {
      seen[$5]=1
      if ($2 != "running" || $3+0 >= 3 || $4 == "unhealthy") {
        print "WARN", $1, $2, "restarts=" $3, $4; alert=1
      }
      next
    }
    NF {
      high = ($2+0 >= 95 || $3+0 >= 85 || $4+0 >= 512)
      if (high) alert=1
      print (high ? "WARN" : "OK"), $1, "cpu=" $2, "memory=" $3, "pids=" $4
    }
    END {
      if (!seen["cac"]) { print "WARN missing workstation (cac)"; alert=1 }
      if (!seen["net"]) { print "WARN missing gateway (net)"; alert=1 }
      if (dind && !seen["dind"]) { print "WARN missing dind"; alert=1 }
      if (alert) exit 2
    }'
}

_dk_cmd_stats() {
  local ids id arg watch=0 alerts=0 rc=0 usage="Usage: cac docker stats [--watch] [--alerts]"
  local -a args=() targets=()
  for arg in "$@"; do
    case "$arg" in
      --watch) watch=1 ;;
      --alerts) alerts=1 ;;
      -h|--help) echo "$usage"; return 0 ;;
      *) _err "$usage"; return 1 ;;
    esac
  done
  _dk_init_readonly || return 1
  if (( ! watch )); then args+=(--no-stream); fi
  while true; do
    targets=()
    if (( alerts )); then ids="$(_dk_compose ps -aq)" || return 1
    else ids="$(_dk_compose ps -q)" || return 1
    fi
    while IFS= read -r id; do
      [[ -n "$id" ]] && targets+=("$id")
    done <<< "$ids"
    if (( ! ${#targets[@]} )); then
      _info "No running CAC containers"
      if (( alerts )); then return 2; fi
      return 0
    fi
    if (( ! alerts )); then
      _dk_host_docker stats ${args[@]+"${args[@]}"} "${targets[@]}"
      return
    fi
    rc=0
    _dk_stats_alerts "${targets[@]}" || rc=$?
    if (( ! watch || rc == 1 )); then return "$rc"; fi
    sleep 10
  done
}

_dk_cmd_clean() {
  local apply=0 preview=0 cache=0 candidates="" ref rest failed=0
  local usage="Usage: cac docker clean [--cache] [--dry-run | --apply]"
  while (( $# )); do
    case "$1" in
      --cache) cache=1 ;;
      --apply) apply=1 ;;
      --dry-run) preview=1 ;;
      -h|--help) echo "$usage"; return 0 ;;
      *) _err "$usage"; return 1 ;;
    esac
    shift
  done
  if (( apply && preview )); then _err "$usage"; return 1; fi
  if (( cache )); then
    _warn "Shared Docker builder cache across ALL projects, unused for at least 14 days."
    if (( apply )); then
      _dk_host_docker builder prune --filter until=336h --force
    else
      _info "Preview only. The Build Cache row is the host total, not a deletion estimate."
      _dk_host_docker system df
    fi
    return
  fi
  _dk_init_readonly || return 1
  candidates="$(_dk_project_image_cleanup_candidates retain)" || return 1
  _info "Unused CAC release images, excluding the two newest versions per repository"
  if [[ -z "$candidates" ]]; then _info "No eligible images"; return 0; fi
  if (( ! apply )); then
    printf '%s\n' "$candidates" | cut -f1,4,5
    _info "Preview only. Use --apply to remove these image tags."
    return 0
  fi
  while IFS=$'\t' read -r ref rest; do
    [[ -n "$ref" ]] || continue
    _dk_host_docker image rm "$ref" || failed=1
  done <<< "$candidates"
  return "$failed"
}

_dk_valid_exit_ipv4() {
  local octet
  [[ "${1:-}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[@]:1}"; do
    [[ "$octet" != 0?* ]] && (( 10#$octet <= 255 )) || return 1
  done
}

_dk_check_exit_ipv4() {
  # Accept both current and legacy check output. Never parse durations or a failed probe.
  LC_ALL=C awk '
    { sub(/\r$/, ""); gsub(/\033\[[0-9;]*[A-Za-z]/, "") }
    /^\[EXIT[[:space:]]*\][[:space:]]+(ok|PASS)[[:space:]]+/ {
      sub(/^\[EXIT[[:space:]]*\][[:space:]]+(ok|PASS)[[:space:]]+/, "")
      if (split($1, a, /\./) != 4) next
      for (i=1; i<=4; i++) if (a[i] !~ /^[0-9]+$/ || a[i] ~ /^0[0-9]/ || length(a[i])>3 || a[i]+0>255) next
      print $1
      exit
    }'
}

_dk_cmd_check() {
  local quick_arg=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --quick) quick_arg="--quick"; shift ;;
      -h|--help)
        echo "Usage: cac docker check [--quick]"
        return 0
        ;;
      *)
        _err "Unknown option for 'cac docker check': $1"
        return 1
        ;;
    esac
  done
  _dk_init_readonly || return 1
  local rc=0 ssh_enabled ssh_port runtime_user target_platform net_actual_platform net_state singbox_enabled
  local container_name="" ws_state="" configured_ws_img="" configured_ws_id="" configured_ws_plat=""
  local running_ws_id="" running_ws_ref="" ws_plat=""
  runtime_user="$(_dk_runtime_user_name)"
  _dk_docker_platform_into target_platform || return 1
  if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
    configured_ws_img="$(_dk_effective_workstation_image_ref)"
  else
    configured_ws_img="$_dk_image"
  fi
  local check_dind_img=""
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    check_dind_img="$(_dk_dind_image_ref 2>/dev/null || true)"
  fi
  _dk_image_meta_prefetch "$_dk_net_image" "$configured_ws_img" ${check_dind_img:+"$check_dind_img"}
  _dk_image_platform_into net_actual_platform "$_dk_net_image"
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  singbox_enabled="${SINGBOX_ENABLE:-$(_dk_read_env SINGBOX_ENABLE)}"
  singbox_enabled="${singbox_enabled:-1}"

  printf "\033[1mGateway Container\033[0m\n"
  net_state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
  if [[ "$net_state" == "running" ]]; then
    if [[ "$singbox_enabled" == "1" ]]; then
      if _dk_compose exec -T "$_dk_net_service" sh -c 'if [ -x /usr/local/bin/net-entrypoint.sh ] && grep -q -- "--healthcheck" /usr/local/bin/net-entrypoint.sh 2>/dev/null; then /usr/local/bin/net-entrypoint.sh --healthcheck; else ip -o link show tun0 >/dev/null 2>&1 && pgrep -x sing-box >/dev/null 2>&1; fi' 2>/dev/null; then
        _ok "Gateway running and healthy in ${_dk_net_service} (${net_actual_platform:-unknown})"
      else
        _err "Gateway running, but healthcheck failed (backend/kill-switch not active)"
        rc=1
      fi
    else
      _ok "Gateway running (SINGBOX_ENABLE=0)"
    fi
  else
    _err "Gateway container state: ${net_state:-not running}"
    rc=1
  fi
  echo ""

  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    _dk_dind_run_host_inspect_check || rc=1
  fi

  local _host_ip_tmp="" _host_ip_pid="" _cac_check_tmp="" _cac_check_rc=0
  if [[ -z "$quick_arg" ]]; then
    _host_ip_tmp="$(mktemp 2>/dev/null || true)"
    if [[ -n "$_host_ip_tmp" ]]; then
      (
        _hi=""
        for _ip_url in https://ifconfig.me https://api.ipify.org https://icanhazip.com https://ipinfo.io/ip; do
          _hi="$(curl -4 --connect-timeout 5 --max-time 8 -sf "$_ip_url" 2>/dev/null | tr -d '[:space:]' || true)"
          if _dk_valid_exit_ipv4 "$_hi"; then
            printf '%s\n' "$_hi" > "$_host_ip_tmp"
            break
          fi
        done
      ) &
      _host_ip_pid=$!
    fi
    _cac_check_tmp="$(mktemp 2>/dev/null || true)"
  fi

  if [[ -n "$_cac_check_tmp" ]]; then
    _dk_run_cac_check "$quick_arg" | tee "$_cac_check_tmp" || _cac_check_rc=$?
    [[ "$_cac_check_rc" -eq 0 ]] || rc=1
  else
    _dk_run_cac_check "$quick_arg" || rc=1
  fi

  ws_state="$(_dk_container_state 2>/dev/null || true)"
  if [[ "$ws_state" == "running" ]]; then
    local _ws_meta=""
    _ws_meta="$(_dk_host_docker inspect -f '{{.Image}}|{{.Config.Image}}' "$container_name" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
    if [[ "$_ws_meta" == *"|"* ]]; then
      running_ws_id="${_ws_meta%%|*}"
      running_ws_ref="${_ws_meta#*|}"
    else
      running_ws_id="${_ws_meta:-$(_dk_host_docker inspect -f '{{.Image}}' "$container_name" 2>/dev/null | head -n1 | tr -d '\r\n' || true)}"
      running_ws_ref="$(_dk_host_docker inspect -f '{{.Config.Image}}' "$container_name" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
    fi
  fi
  if [[ -n "$running_ws_id" ]]; then
    _dk_image_platform_into ws_plat "$running_ws_id"
    if [[ -n "$ws_plat" && "$ws_plat" != "$target_platform" ]]; then
      _err "Workstation running image platform mismatch (${running_ws_ref:-$running_ws_id}): running image is ${ws_plat}, expected ${target_platform}"
      rc=1
    fi
    _dk_image_id_into configured_ws_id "$configured_ws_img"
    if [[ ( -n "$configured_ws_id" && "$running_ws_id" != "$configured_ws_id" ) || ( -z "$configured_ws_id" && -n "$running_ws_ref" && "$running_ws_ref" != "$configured_ws_img" ) ]]; then
      _warn "Workstation image differs from configuration: running ${running_ws_ref:-$running_ws_id}, configured ${configured_ws_img} (apply with: cac docker restart)"
      _dk_image_platform_into configured_ws_plat "$configured_ws_img"
      if [[ -n "$configured_ws_plat" && "$configured_ws_plat" != "$target_platform" ]]; then
        _err "Configured workstation image platform mismatch (${configured_ws_img}): local image is ${configured_ws_plat}, expected ${target_platform}"
        rc=1
      fi
    fi
  else
    _dk_image_platform_into ws_plat "$configured_ws_img"
    if [[ -n "$ws_plat" && "$ws_plat" != "$target_platform" ]]; then
      _err "Workstation image platform mismatch (${configured_ws_img}): local image is ${ws_plat}, expected ${target_platform}"
      rc=1
    fi
  fi

  if [[ -n "$net_actual_platform" && "$net_actual_platform" != "$target_platform" ]]; then
    _err "Gateway image platform mismatch: local image is ${net_actual_platform}, expected ${target_platform}"
    rc=1
  fi
  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    local _cpp_probe_status=""
    _cpp_probe_status="$(_dk_compose exec -T -u "$runtime_user" "$_dk_service" sh -c '
      if [ ! -x /usr/local/bin/cac-cpp-check ]; then
        printf "MISSING\n"
      elif grep -q "check_cpp_toolchain" /usr/local/bin/cac-check 2>/dev/null; then
        printf "EMBEDDED\n"
      elif /usr/local/bin/cac-cpp-check >/dev/null 2>&1; then
        printf "OK\n"
      else
        printf "FAIL\n"
      fi
    ' 2>/dev/null | tr -d '\r\n' || echo "MISSING")"
    case "$_cpp_probe_status" in
      EMBEDDED) ;;
      OK)
        printf "\033[1mC++ Toolchain\033[0m\n"
        _ok "All 21 pinned C++ development tools verified (details: cac docker cpp status)"
        echo ""
        ;;
      FAIL)
        printf "\033[1mC++ Toolchain\033[0m\n"
        _err "C++ toolchain version check failed (run: cac docker cpp status)"
        rc=1
        echo ""
        ;;
      *)
        printf "\033[1mC++ Toolchain\033[0m\n"
        _err "C++ toolchain enabled in .env, but running container lacks /usr/local/bin/cac-cpp-check (apply: cac docker cpp on)"
        rc=1
        echo ""
        ;;
    esac
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    local dind_img="$check_dind_img" dind_plat=""
    [[ -n "$dind_img" ]] || dind_img="$(_dk_dind_image_ref 2>/dev/null || true)"
    if [[ -n "$dind_img" ]]; then
      _dk_image_platform_into dind_plat "$dind_img"
      if [[ -n "$dind_plat" && "$dind_plat" != "$target_platform" ]]; then
        _err "DinD image platform mismatch (${dind_img}): local image is ${dind_plat}, expected ${target_platform}"
        rc=1
      fi
    fi
  fi
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"
  local ssh_bind="" ssh_probe_host="127.0.0.1"
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  case "$ssh_bind" in
    0.0.0.0|""|::|localhost) ssh_probe_host="127.0.0.1" ;;
    *) ssh_probe_host="$ssh_bind" ;;
  esac

  if [[ "$ssh_enabled" != "0" ]]; then
    printf "\033[1mHost Access\033[0m\n"
    if _dk_tcp_probe "$ssh_probe_host" "$ssh_port"; then
      _ok "SSH: \033[1mssh -p ${ssh_port} ${runtime_user}@$(_dk_ssh_connect_host)\033[0m"
    else
      _err "SSH port ${ssh_probe_host}:${ssh_port} is not reachable"
      rc=1
    fi
    echo ""
  fi

  if [[ -n "$quick_arg" ]]; then
    echo ""
    _info "Exit IP Comparison skipped (--quick)"
    echo ""
    return "$rc"
  fi

  echo ""
  printf "\033[1mExit IP Comparison\033[0m\n"
  echo ""

  local container_ip="" host_ip="" ip_url=""
  if [[ -n "$_cac_check_tmp" && -f "$_cac_check_tmp" ]]; then
    # Reuse the validated IPv4 already obtained by cac-check's [EXIT ] probe instead of
    # spawning a duplicate container exec + external HTTP request.
    container_ip="$(_dk_check_exit_ipv4 < "$_cac_check_tmp" || true)"
    rm -f "$_cac_check_tmp" 2>/dev/null || true
  fi
  if [[ -z "$container_ip" ]]; then
    for ip_url in https://ifconfig.me https://api.ipify.org https://icanhazip.com https://ipinfo.io/ip; do
      container_ip="$(_dk_compose exec -T -u "$runtime_user" "$_dk_service" timeout 8 curl -4 -sf "$ip_url" 2>/dev/null | tr -d '[:space:]' || true)"
      if _dk_valid_exit_ipv4 "$container_ip"; then
        break
      fi
      container_ip=""
    done
  fi
  if [[ -n "$container_ip" ]]; then
    _ok "Container exit: \033[1m${container_ip}\033[0m"
  else
    _err "Container cannot reach exit IP probe endpoints"
    rc=1
  fi

  if [[ -n "$_host_ip_pid" ]]; then
    wait "$_host_ip_pid" 2>/dev/null || true
    host_ip="$(tr -d '[:space:]' < "$_host_ip_tmp" 2>/dev/null || true)"
    rm -f "$_host_ip_tmp" 2>/dev/null || true
  else
    for ip_url in https://ifconfig.me https://api.ipify.org https://icanhazip.com https://ipinfo.io/ip; do
      host_ip="$(curl -4 --connect-timeout 5 --max-time 8 -sf "$ip_url" 2>/dev/null | tr -d '[:space:]' || true)"
      if _dk_valid_exit_ipv4 "$host_ip"; then
        break
      fi
      host_ip=""
    done
  fi
  if [[ -n "$host_ip" ]]; then
    _ok "Host exit:      \033[1m${host_ip}\033[0m"
  else
    _info "Host exit IP probe unavailable (host curl missing, blocked, or timed out)"
  fi

  echo ""
  if [[ -n "$container_ip" && -n "$host_ip" ]]; then
    if [[ "$container_ip" != "$host_ip" ]]; then
      _ok "Exit IPs differ — container uses a different network path than host"
    else
      _info "Exit IPs are the same — verify \033[1m${container_ip}\033[0m is your proxy's exit IP"
    fi
  elif [[ -n "$container_ip" && -z "$host_ip" ]]; then
    _info "Host exit IP comparison unavailable — verify \033[1m${container_ip}\033[0m is your proxy's exit IP"
  fi
  echo ""
  return "$rc"
}

_dk_cmd_port() {
  local subcmd="${1:-}" port="${2:-}"
  case "$subcmd" in
    ""|ls|list)
      _dk_init_readonly || return 1
      _dk_port_list
      ;;
    stop)
      _dk_init_readonly || return 1
      if [[ -z "$port" ]]; then
        _dk_port_stop_all; _ok "All port forwarders stopped"
      else
        _dk_port_stop "$port"
      fi ;;
    *)
      if _dk_validate_port "$subcmd"; then
        _dk_init_readonly || return 1
        _dk_port_forward "$subcmd"
      else
        echo "Usage:"
        echo "  cac docker port <port>       Forward localhost:port to container (1-65535)"
        echo "  cac docker port list         List active forwarders"
        echo "  cac docker port stop [port]  Stop forwarder(s)"
        [[ "$subcmd" == "help" || "$subcmd" == "-h" || "$subcmd" == "--help" ]] && return 0
        return 1
      fi ;;
  esac
}

_dk_cmd_logs() {
  case "${1:-}" in
    -h|--help|help)
      printf 'Usage: cac docker logs [cac|main|net|gateway|dind]\n'
      return 0
      ;;
  esac
  if [[ "$#" -gt 1 ]]; then
    _err "Unexpected argument for 'cac docker logs': $2"
    _info "Usage: cac docker logs [cac|main|net|gateway|dind]"
    return 1
  fi
  _dk_init_readonly || return 1
  local svc="${1:-$_dk_service}"
  [[ "$svc" == "main" ]] && svc="$_dk_service"
  [[ "$svc" == "gateway" ]] && svc="$_dk_net_service"
  if [[ "$svc" == "dind" ]]; then
    if ! (declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled); then
      _err "DinD sidecar is disabled. Enable it with: cac docker dind on"
      return 1
    fi
  fi
  _dk_compose logs --tail=50 -f "$svc"
}

_dk_cmd_status() {
  _dk_init_readonly || return 1
  _dk_load_env
  echo ""
  printf "\033[1mcac docker status\033[0m\n"
  echo ""

  local host_os host_arch target_platform effective_ws_img="" local_platform="" net_local_platform="" net_state="" main_img_note="" net_img_note=""
  local dind_on=0
  host_os="$(_cac_host_os)" || return 1
  host_arch="$(_cac_host_arch)" || return 1
  _dk_docker_platform_into target_platform || return 1
  if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
    effective_ws_img="$(_dk_effective_workstation_image_ref)"
  else
    effective_ws_img="$_dk_image"
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi
  _dk_image_meta_prefetch "$effective_ws_img" "$_dk_net_image"
  _dk_image_platform_into local_platform "$effective_ws_img"
  _dk_image_platform_into net_local_platform "$_dk_net_image"
  _dk_inspect_stack_containers "$dind_on"
  net_state="$_dk_insp_net_state"
  [[ -n "${_dk_pending_main_image:-}" && "$effective_ws_img" == "$_dk_image" ]] && main_img_note="; pending update: ${_dk_pending_main_image}"
  [[ -n "${_dk_pending_net_image:-}" ]] && net_img_note="; pending update: ${_dk_pending_net_image}"
  printf "  Platform:   %s/%s (target: %s)\n" "$host_os" "$host_arch" "$target_platform"
  printf "  Main image: %s (%s%s)\n" "$effective_ws_img" "${local_platform:-not pulled/built}" "$main_img_note"
  printf "  Net image:  %s (%s, gateway: %s%s)\n" "$_dk_net_image" "${net_local_platform:-not pulled/built}" "${net_state:-not created}" "$net_img_note"

  local proxy
  proxy=$(_dk_read_env PROXY_URI)
  if [[ -n "$proxy" ]]; then
    printf "  Proxy:      %s\n" "$(_dk_mask_proxy_display "$proxy")"
  else
    printf "  Proxy:      \033[33mnot configured\033[0m\n"
  fi

  local workspace_host ssh_enabled ssh_port data_dir_raw data_dir_abs data_state_summary mount_lines host_path target_path mode state health
  workspace_host="$_dk_insp_main_workspace"
  if [[ -z "$workspace_host" ]] && ! _dk_fn_has_marker _dk_workspace_host_mounted 'Destination "/workspace"'; then
    workspace_host=$(_dk_workspace_host_mounted 2>/dev/null || echo "")
  fi
  ssh_enabled=$(_dk_read_env CAC_ENABLE_SSH)
  ssh_enabled="${ssh_enabled:-1}"
  ssh_port=$(_dk_read_env CAC_HOST_SSH_PORT)
  ssh_port="${ssh_port:-2222}"
  data_dir_raw="$(_dk_data_dir_raw)"
  data_dir_abs="$(_dk_data_dir_abs "$data_dir_raw")"
  data_state_summary="$(_dk_claude_state_summary "$data_dir_abs")"

  printf "  Data dir:   %s\n" "$data_dir_raw"
  printf "  Data path:  %s\n" "$data_dir_abs"
  printf "  Claude:     %s\n" "$data_state_summary"
  [[ -n "$workspace_host" ]] && printf "  Workspace:  %s -> /workspace\n" "$workspace_host"
  mount_lines="$(_dk_mounts_list_tsv)"
  if [[ -n "$mount_lines" ]]; then
    printf "  Extra mounts:\n"
    while IFS=$'\t' read -r host_path target_path mode; do
      [[ -n "$target_path" ]] || continue
      printf "    %s -> %s (%s)\n" "$host_path" "$target_path" "${mode:-rw}"
    done <<< "$mount_lines"
  fi
  [[ "$ssh_enabled" != "0" ]] && printf "  SSH:        ssh -p %s %s@%s\n" "$ssh_port" "${CAC_FAKE_USER:-cherny}" "$(_dk_ssh_connect_host)"

  state="$_dk_insp_main_state"
  if ! _dk_fn_has_marker _dk_container_state "_dk_compose ps --all"; then
    state="$(_dk_container_state)"
  fi
  case "$state" in
    running) printf "  Status:     \033[32mrunning\033[0m\n" ;;
    *)       printf "  Status:     \033[33m%s\033[0m\n" "$state" ;;
  esac

  health="$_dk_insp_main_health"
  [[ -n "$health" ]] && printf "  Health:     %s\n" "$health"

  if [[ "$dind_on" -eq 1 ]]; then
    local dind_mode dind_state dind_health dind_ws_mode
    dind_mode="$(_dk_dind_mode 2>/dev/null || echo privileged)"
    dind_state="$_dk_insp_dind_state"
    dind_health="$_dk_insp_dind_health"
    if ! _dk_fn_has_marker _dk_dind_state "_dk_dind_container_name"; then
      dind_state="$(_dk_dind_state)"
    fi
    if ! _dk_fn_has_marker _dk_dind_health "_dk_dind_container_name"; then
      dind_health="$(_dk_dind_health)"
    fi
    dind_ws_mode="$(_dk_dind_workspace_mode)"
    printf "  DinD:       enabled (mode=%s, state=%s%s, /workspace=%s)\n" "$dind_mode" "$dind_state" "${dind_health:+, $dind_health}" "$dind_ws_mode"
  else
    printf "  DinD:       disabled (enable: cac docker dind on)\n"
  fi

  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    local cpp_active_img="" cpp_active_plat=""
    cpp_active_img="$effective_ws_img"
    cpp_active_plat="$local_platform"
    printf "  C++ dev:    enabled (%s, %s)\n" "$cpp_active_img" "${cpp_active_plat:-not built}"
  else
    printf "  C++ dev:    disabled (enable: cac docker cpp on)\n"
  fi

  local clip_mode clip_hotkey clip_pid=""
  clip_mode="$(_dk_clip_autostart_mode)"
  clip_hotkey="$(_dk_clip_effective_hotkey)"
  if clip_pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    printf "  Clipboard:  \033[32mrunning\033[0m (pid %s, hotkey: %s, image+file)\n" "$clip_pid" "$(_dk_clip_running_hotkey)"
  elif [[ "$clip_mode" == "0" || "$clip_mode" == "false" || "$clip_mode" == "off" || "$clip_mode" == "disabled" ]]; then
    printf "  Clipboard:  disabled (hotkey: %s)\n" "$clip_hotkey"
  elif ! _dk_clip_host_has_desktop; then
    if [[ "$ssh_enabled" == "0" ]]; then
      printf "  Clipboard:  headless host (enable CAC_ENABLE_SSH=1 for remote clipboard tunnel)\n"
    else
      printf "  Clipboard:  headless host (remote: %s)\n" "$(_dk_clip_remote_command_hint)"
    fi
  else
    printf "  Clipboard:  \033[33mstopped\033[0m (hotkey: %s; run: cac clip start)\n" "$clip_hotkey"
  fi

  echo ""
  _dk_warn_ssh_exposure
  echo ""
  printf "\033[1mPorts\033[0m\n"
  _dk_port_list
  echo ""
}

_dk_cmd_destroy_usage() {
  cat <<'EOF'
Usage: cac docker destroy [options]

Remove containers, networks, and local images while preserving DinD persistent
data volumes (cac_dind_data, cac_dind_rootless_data) by default.

Options:
  --purge-dind-data   Inspect and, after a separate confirmation listing the
                      actual existing DinD persistent data volumes, remove them.
  -h, --help          Show this help
EOF
}

_dk_cmd_destroy() {
  local purge_dind_data=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --purge-dind-data)
        purge_dind_data=1
        shift
        ;;
      -h|--help)
        _dk_cmd_destroy_usage
        return 0
        ;;
      *)
        _err "Unknown option for 'cac docker destroy': $1"
        _dk_cmd_destroy_usage
        return 1
        ;;
    esac
  done

  _dk_init_readonly || return 1
  local down_rc=0 dind_mode="privileged" proj_name="" vol="" existing_out=""
  local -a existing_dind_vols=()
  if _dk_prompt_yes_no "Remove containers, networks, and local images? (DinD persistent data volumes will be preserved)" "N"; then
    _dk_port_stop_all
    _dk_clip_stop --quiet || true
    if declare -F _dk_dind_mode >/dev/null 2>&1; then
      dind_mode="$(_dk_dind_mode 2>/dev/null || echo privileged)"
    fi
    local _dk_pinned_compose_project=""
    if [[ "$purge_dind_data" -eq 0 ]]; then
      _dk_preserve_existing_compose_project --best-effort --include-dind || return 1
      _dk_pinned_compose_project="$_dk_preserved_compose_project"
    else
      _dk_pinned_compose_project="$(_dk_resolve_compose_project --include-dind)" || return 1
    fi
    proj_name="$_dk_pinned_compose_project"
    if [[ -z "$proj_name" ]]; then
      proj_name="$(_dk_normalize_compose_project_name "$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)")"
    fi
    if [[ -z "$proj_name" ]]; then
      proj_name="$(_dk_compose config --format json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("name",""))' 2>/dev/null || true)"
    fi
    if [[ -z "$proj_name" ]]; then
      proj_name="$(_dk_default_compose_project)"
    fi
    if [[ -f "$(_docker_dir)/docker-compose.dind.yml" ]] && declare -F _dk_dind_compose_with_files >/dev/null 2>&1; then
      _dk_dind_compose_with_files "$dind_mode" down --rmi local --remove-orphans || down_rc=$?
    else
      _dk_compose down --rmi local --remove-orphans || down_rc=$?
    fi
    if [[ -n "$proj_name" ]]; then
      # Remove only ephemeral DinD runtime transport resources; persistent data volumes stay untouched by default.
      _dk_host_docker volume rm "${proj_name}_cac_dind_sock" >/dev/null 2>&1 || true
      _dk_host_docker network rm "${proj_name}_cac_dind_lan" >/dev/null 2>&1 || true
    fi
    if [[ "$down_rc" -ne 0 ]]; then
      if [[ "$purge_dind_data" -eq 1 && -n "$proj_name" ]]; then
        _dk_persist_compose_project_if_needed "$proj_name" 1
      fi
      _err "Failed to remove one or more containers/networks/images (exit ${down_rc})"
      return "$down_rc"
    fi
    _ok "Removed containers, networks, and local images"

    if [[ -n "$proj_name" ]] && declare -F _dk_dind_list_existing_data_volumes >/dev/null 2>&1; then
      if [[ "$purge_dind_data" -eq 1 ]]; then
        if ! existing_out="$(_dk_dind_list_existing_data_volumes "$proj_name")"; then
          _dk_persist_compose_project_if_needed "$proj_name" 1
          return 1
        fi
        while IFS= read -r vol; do
          [[ -n "$vol" ]] && existing_dind_vols+=("$vol")
        done <<< "$existing_out"
        if [[ "${#existing_dind_vols[@]}" -eq 0 ]]; then
          _info "No persistent DinD data volumes found."
        else
          echo ""
          _warn "The following persistent DinD data volume(s) store inner Docker images, containers, named volumes, and database state:"
          for vol in "${existing_dind_vols[@]}"; do
            printf '  • %s\n' "$vol"
          done
          if _dk_prompt_yes_no "Permanently delete these DinD persistent data volume(s)?" "N"; then
            if ! _dk_dind_purge_data_volumes "$proj_name" "${existing_dind_vols[@]}"; then
              _dk_persist_compose_project_if_needed "$proj_name" 1
              return 1
            fi
          else
            _dk_persist_compose_project_if_needed "$proj_name" 1
            _info "Kept DinD persistent data volume(s): ${existing_dind_vols[*]}"
          fi
        fi
      else
        if existing_out="$(_dk_dind_list_existing_data_volumes "$proj_name" 2>/dev/null)"; then
          while IFS= read -r vol; do
            [[ -n "$vol" ]] && existing_dind_vols+=("$vol")
          done <<< "$existing_out"
          if [[ "${#existing_dind_vols[@]}" -gt 0 ]]; then
            _info "Preserved DinD persistent data volume(s): ${existing_dind_vols[*]} (use 'cac docker destroy --purge-dind-data' to delete them)"
          fi
        fi
      fi
    elif [[ "$purge_dind_data" -eq 1 ]]; then
      _err "Could not determine Compose project name to inspect DinD data volumes."
      return 1
    fi
  fi
}

_dk_cmd_update() {
  local repo="" ref="" force=0 use_lan=0 explicit_lan=0 expected_sha256="" verify_pubkey="" ca_bundle=""
  [[ "${CAC_UPDATE_SOURCE:-}" == "lan" ]] && use_lan=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --lan|--gitea)
        use_lan=1
        explicit_lan=1
        shift
        ;;
      --ref|--branch|--tag)
        ref="${2:-}"
        [[ -n "$ref" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        use_lan=1
        explicit_lan=1
        shift 2
        ;;
      --ref=*|--branch=*|--tag=*)
        ref="${1#*=}"
        [[ -n "$ref" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        use_lan=1
        explicit_lan=1
        shift
        ;;
      --repo)
        repo="${2:-}"
        [[ -n "$repo" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        shift 2
        ;;
      --repo=*)
        repo="${1#--repo=}"
        [[ -n "$repo" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        shift
        ;;
      --sha256)
        expected_sha256="${2:-}"
        [[ -n "$expected_sha256" ]] || { _err "--sha256 requires a 64-char hex digest"; return 1; }
        shift 2
        ;;
      --sha256=*)
        expected_sha256="${1#--sha256=}"
        [[ -n "$expected_sha256" ]] || { _err "--sha256 requires a 64-char hex digest"; return 1; }
        shift
        ;;
      --verify-pubkey)
        verify_pubkey="${2:-}"
        [[ -n "$verify_pubkey" ]] || { _err "--verify-pubkey requires an SSH public key or file path"; return 1; }
        shift 2
        ;;
      --verify-pubkey=*)
        verify_pubkey="${1#--verify-pubkey=}"
        [[ -n "$verify_pubkey" ]] || { _err "--verify-pubkey requires an SSH public key or file path"; return 1; }
        shift
        ;;
      --ca-cert)
        ca_bundle="${2:-}"
        [[ -n "$ca_bundle" ]] || { _err "--ca-cert requires a PEM file path"; return 1; }
        shift 2
        ;;
      --ca-cert=*)
        ca_bundle="${1#--ca-cert=}"
        [[ -n "$ca_bundle" ]] || { _err "--ca-cert requires a PEM file path"; return 1; }
        shift
        ;;
      --force)
        force=1
        shift
        ;;
      -h|--help|help)
        cat <<'EOF'
Usage: cac update [options]
       cac docker update [options]

Update the local ~/.cac install with atomic backup and automatic rollback.

Options:
  --lan, --gitea          Update from internal Gitea/Git over verified SSH (2222) or HTTPS
  --ref <branch|tag>      Branch, tag, or commit to install via LAN/Git (default: main)
  --repo <target>         GitHub owner/repo (default: ZMK112/cac-docker-claude) or SSH/HTTPS Git URL
  --sha256 <hex>          Expected SHA-256 digest for archive downloads
  --verify-pubkey <spec>  SSH signing public key (file or inline) to verify .sig / signed Git ref
  --ca-cert <pem>         Custom TLS CA bundle for internal HTTPS Gitea
  --force                 Reinstall even if version matches

Environment overrides:
  CAC_UPDATE_SOURCE=lan   Default 'cac update' to internal Gitea
  CAC_LAN_SSH_REPO        Private SSH mirror URL (or ~/.cac/lan-ssh-repo)
  CAC_LAN_HTTPS_URL       Optional verified HTTPS Gitea URL
  CAC_VERIFY_PUBKEY       SSH public key for signature verification
  CAC_HTTPS_CA_BUNDLE     Custom TLS CA bundle path for HTTPS
  GITEA_TOKEN             Optional token for private HTTPS Gitea (never sent over HTTP or cross-origin)
EOF
        return 0
        ;;
      *)
        _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"
        return 1
        ;;
    esac
  done
  case "$repo" in
    http://*|https://*|ssh://*|git@*|/*) use_lan=1 ;;
    */*)
      if [[ "$explicit_lan" -eq 0 && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        use_lan=0
      fi
      ;;
  esac
  if [[ "$use_lan" -eq 1 ]]; then
    _self_cmd_update_lan "$repo" "${ref:-${CAC_LAN_REF:-main}}" "$force" "$expected_sha256" "$verify_pubkey" "$ca_bundle"
  else
    if [[ -n "$expected_sha256" || -n "$ca_bundle" ]]; then
      _err "--sha256 and --ca-cert are only supported with --lan / internal URL updates"
      return 1
    fi
    _self_cmd_update_stable "$repo" "$force" "$verify_pubkey"
  fi
}

_dk_cmd_ssh_password() {
  _dk_init_readonly || return 1
  _dk_load_env
  local pw=""
  pw="${CAC_SSH_PASSWORD:-$(_dk_read_env CAC_SSH_PASSWORD)}"
  if [[ -z "$pw" ]]; then
    _err "CAC_SSH_PASSWORD is not configured yet. Run 'cac docker setup' or 'cac docker start' first."
    return 1
  fi
  printf '%s\n' "$pw"
}

# ── Docker command dispatcher ────────────────────────────────────────

_dk_reject_extra_args() {
  local sub="$1"
  shift
  [[ "$#" -eq 0 ]] && return 0
  case "$1" in
    -h|--help)
      printf 'Usage: cac docker %s\n' "$sub"
      printf 'Run "cac docker help" for full documentation.\n'
      return 2
      ;;
    *)
      _err "Unknown option for 'cac docker ${sub}': $1"
      _info "Use: cac docker help"
      return 1
      ;;
  esac
}

cmd_docker() {
  local subcmd="${1:-}"
  shift 2>/dev/null || true

  case "$subcmd" in
    setup|create|start|stop|enter|status|ssh-password)
      local _arg_rc=0
      _dk_reject_extra_args "$subcmd" "$@" || _arg_rc=$?
      [[ "$_arg_rc" -eq 2 ]] && return 0
      [[ "$_arg_rc" -ne 0 ]] && return "$_arg_rc"
      case "$subcmd" in
        setup)        _dk_cmd_setup ;;
        create)       _dk_cmd_create ;;
        start)        _dk_cmd_start ;;
        stop)         _dk_cmd_stop ;;
        enter)        _dk_cmd_enter ;;
        status)       _dk_cmd_status ;;
        ssh-password) _dk_cmd_ssh_password ;;
      esac
      ;;
    rebuild)  _dk_cmd_rebuild "$@" ;;
    restart)  _dk_cmd_restart "$@" ;;
    net|network) _dk_cmd_net "$@" ;;
    dind)     _dk_cmd_dind "$@" ;;
    cpp)      _dk_cmd_cpp "$@" ;;
    root)     _dk_cmd_root "$@" ;;
    mount)    _dk_cmd_mount "$@" ;;
    direct)   _dk_cmd_direct "$@" ;;
    clip)     _dk_cmd_clip "$@" ;;
    stats)    _dk_cmd_stats "$@" ;;
    disk)
      case "$*" in
        "") _dk_host_docker system df ;;
        -h|--help) echo "Usage: cac docker disk (Docker host totals)" ;;
        *) _err "Usage: cac docker disk"; return 1 ;;
      esac
      ;;
    clean)    _dk_cmd_clean "$@" ;;
    check)    _dk_cmd_check "$@" ;;
    port)     _dk_cmd_port "$@" ;;
    logs)     _dk_cmd_logs "$@" ;;
    update)   _dk_cmd_update "$@" ;;
    migrate)  _dk_cmd_migrate "$@" ;;
    destroy)  _dk_cmd_destroy "$@" ;;
    ""|help|-h|--help)
      cat <<'EOF'
Usage: cac docker <subcommand>

  setup      Configure proxy, SSH, shell, and data directory (interactive)
  create     Build or pull the image
  rebuild    Force rebuild, recreate if needed, then offer old-image cleanup
  start      Start the container; no-op if already running
  stop       Stop the container
  restart    Restart and remount the current directory as /workspace (or 'restart net' for gateway only)
  net        Hot-restart, switch proxy, inspect, or view logs for the network gateway only
  dind       Manage optional isolated Docker-in-Docker sidecar (on/off/status/logs/prune)
  cpp        Manage optional C++ development toolchain workstation image (on/off/status)
  enter      Shell into the container
  root       Run an admin shell or command as root inside the container (from host)
  ssh-password Print the configured SSH password from host .env
  clip       Manage host/remote image & file clipboard sync (hotkey -> container)
  mount      Manage extra host-directory mounts
  direct     Manage domain keywords that use direct DNS and direct route
  check      Diagnostics (network + identity)
  port       Forward a localhost port to the container
  status     Show current status
  stats      Show CAC container resource use (--watch, --alerts)
  disk       Show Docker host disk usage
  clean      Preview old CAC images or shared --cache (requires --apply to delete)
  logs       Follow container logs
  update     Update from GitHub Release or internal Gitea (--lan) with rollback
  migrate    Migrate legacy/older config, layout, secrets, and containers to the current architecture
  destroy    Remove containers/networks/local images (preserves DinD data volumes unless --purge-dind-data)
EOF
      ;;
    *)
      _err "Unknown docker subcommand: $subcmd"
      _info "Use: cac docker help"
      return 1 ;;
  esac
}
