#!/usr/bin/env bash
# lib/ops.sh — Stack diagnostics (`doctor`), portable backups (`backup`), and
# single-command rollout onto a new server (`--from-backup` / `restore`).

# shellcheck source=lib/common.sh
[[ -n "${PORTLESS_COMMON_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=lib/docker.sh
[[ -n "${PORTLESS_DOCKER_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/docker.sh"
# shellcheck source=lib/secrets.sh
[[ -n "${PORTLESS_SECRETS_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/secrets.sh"
# shellcheck source=lib/state.sh
[[ -n "${PORTLESS_STATE_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/state.sh"
# shellcheck source=lib/traefik.sh
[[ -n "${PORTLESS_TRAEFIK_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/traefik.sh"
# shellcheck source=lib/wire.sh
[[ -n "${PORTLESS_WIRE_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/wire.sh"
# shellcheck disable=SC2034
PORTLESS_OPS_LOADED=1

# ─── Doctor (one-command health diagnostic) ───────────────────────────────────

ops_doctor() {
  local dockerdir="${1:-$(state_get '.dockerdir')}"
  local hostname domain server_ip datadir compose_file env_file
  hostname=$(state_get '.hostname')
  domain=$(state_get '.domain')
  server_ip=$(state_get '.server_ip')
  datadir=$(state_get '.install.datadir // "/mnt/data"')
  compose_file="${dockerdir}/docker-compose-${hostname}.yml"
  env_file="${dockerdir}/.env"

  log_step "Portless Doctor — Stack Health Check"

  local ok=0 warn=0 fail=0

  _doc_ok()   { echo -e "  ${GREEN}✓${RESET} $*"; ok=$(( ok + 1 )); }
  _doc_warn() { echo -e "  ${YELLOW}⚠${RESET} $*"; warn=$(( warn + 1 )); }
  _doc_fail() { echo -e "  ${RED}✗${RESET} $*"; fail=$(( fail + 1 )); }

  # 1. Docker & Compose
  echo -e "\n${BOLD}1. Docker & Host${RESET}"
  if docker_running; then
    local dv cv
    dv=$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo "?")
    cv=$(docker compose version --short 2>/dev/null || echo "?")
    _doc_ok "Docker Engine ${dv} / Compose ${cv}"
  else
    _doc_fail "Docker daemon is not running"
  fi

  # Disk usage on / and $datadir
  local root_pct data_pct
  root_pct=$(df -P / 2>/dev/null | awk 'NR==2 { gsub(/%/,"",$5); print $5 }')
  if [[ "$root_pct" =~ ^[0-9]+$ ]]; then
    if (( root_pct >= 95 )); then _doc_fail "Root filesystem / is ${root_pct}% full"
    elif (( root_pct >= 85 )); then _doc_warn "Root filesystem / is ${root_pct}% full"
    else _doc_ok "Root filesystem / disk usage: ${root_pct}%"
    fi
  fi

  if [[ -d "$datadir" ]]; then
    data_pct=$(df -P "$datadir" 2>/dev/null | awk 'NR==2 { gsub(/%/,"",$5); print $5 }')
    if touch "${datadir}/.portless-write-test.$$" 2>/dev/null; then
      rm -f "${datadir}/.portless-write-test.$$"
      _doc_ok "Media directory ${datadir} is writable (${data_pct:-?}% used)"
    else
      _doc_fail "Media directory ${datadir} is NOT writable by $(id -un) (check mount / NFS root_squash / permissions)"
    fi
  else
    _doc_fail "Media directory ${datadir} does not exist"
  fi

  # 2. Permissions on sensitive files
  echo -e "\n${BOLD}2. Config & Secret Permissions${RESET}"
  local f mode
  for f in "$env_file" "${dockerdir}/.portless-state.json" "${dockerdir}/appdata/traefik3/acme/acme.json"; do
    [[ -f "$f" ]] || continue
    mode=$(stat -c '%a' "$f" 2>/dev/null || echo "?")
    if [[ "$mode" == "600" ]]; then
      _doc_ok "$(basename "$f") permissions: ${mode}"
    else
      _doc_warn "$(basename "$f") permissions are ${mode} (expected 600 — fix: chmod 600 $f)"
    fi
  done

  # 3. Containers
  echo -e "\n${BOLD}3. Containers${RESET}"
  if [[ -f "$compose_file" && -f "$env_file" ]]; then
    local -a svcs=()
    mapfile -t svcs < <(docker compose --env-file "$env_file" -f "$compose_file" config --services 2>/dev/null || true)
    local svc cid st health
    for svc in "${svcs[@]}"; do
      [[ -n "$svc" ]] || continue
      cid=$(docker compose --env-file "$env_file" -f "$compose_file" ps -q "$svc" 2>/dev/null | head -1)
      if [[ -z "$cid" ]]; then
        _doc_fail "${svc}: not created / stopped"
        continue
      fi
      st=$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || echo "unknown")
      health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid" 2>/dev/null || echo "none")
      if [[ "$st" == "running" && "$health" != "unhealthy" ]]; then
        _doc_ok "${svc}: running${health:+$( [[ "$health" != "none" ]] && echo " (${health})" )}"
      elif [[ "$st" == "running" && "$health" == "unhealthy" ]]; then
        _doc_warn "${svc}: running but UNHEALTHY (check: ./manage.sh logs ${svc})"
      else
        _doc_fail "${svc}: ${st} (check: ./manage.sh logs ${svc})"
      fi
    done
  else
    _doc_fail "Compose file missing: ${compose_file}"
  fi

  # 4. Traefik & TLS
  echo -e "\n${BOLD}4. Traefik & TLS${RESET}"
  local rules_dir="${dockerdir}/appdata/traefik3/rules/${hostname}"
  if [[ -d "$rules_dir" ]]; then
    local rule_count
    rule_count=$(find "$rules_dir" -maxdepth 1 -name 'app-*.yml' 2>/dev/null | wc -l)
    _doc_ok "Traefik dynamic rules directory present (${rule_count} app rule(s))"
  else
    _doc_fail "Traefik rules directory missing: ${rules_dir}"
  fi

  local acme_json="${dockerdir}/appdata/traefik3/acme/acme.json"
  if [[ -s "$acme_json" ]]; then
    local cert_count
    cert_count=$(jq -r '[.. | .certificate? // empty] | length' "$acme_json" 2>/dev/null || echo 0)
    if (( cert_count > 0 )); then
      _doc_ok "TLS certificates stored in acme.json: ${cert_count}"
    else
      _doc_warn "acme.json has 0 certificates yet (expected for Manual DNS / fake test domains; otherwise check: docker logs traefik)"
    fi
  else
    _doc_warn "acme.json is empty — no Let's Encrypt certificate obtained yet"
  fi

  # 5. Live App API Probes
  echo -e "\n${BOLD}5. Media App APIs${RESET}"
  local ip key
  _probe_http() {
    local name="$1" url="$2" hdr="${3:-}"
    local -a cargs=(-s -o /dev/null -w "%{http_code}" --max-time 4)
    [[ -n "$hdr" ]] && cargs+=(-H "$hdr")
    local code
    code=$(curl "${cargs[@]}" "$url" 2>/dev/null || echo "000")
    if [[ "$code" =~ ^(200|204|301|302|303|307|401)$ ]]; then
      _doc_ok "${name}: reachable (HTTP ${code})"
    else
      _doc_fail "${name}: unreachable at ${url} (HTTP ${code})"
    fi
  }

  for app in holyarrs sonarr radarr lidarr prowlarr bazarr sabnzbd seerr plex jellyfin homepage jellystat wizarr flaresolverr; do
    app_is_installed "$app" || continue
    ip=$(_wire_app_ip "$app")
    if [[ -z "$ip" ]]; then
      _doc_fail "${app}: container has no IP (not running)"
      continue
    fi
    case "$app" in
      holyarrs)
        _probe_http "holyarrs" "http://${ip}:6262/" ;;
      sonarr)
        key=$(env_get_var "$env_file" SONARR_API_KEY)
        _probe_http "sonarr" "http://${ip}:8989/api/v3/system/status" "X-Api-Key: ${key}" ;;
      radarr)
        key=$(env_get_var "$env_file" RADARR_API_KEY)
        _probe_http "radarr" "http://${ip}:7878/api/v3/system/status" "X-Api-Key: ${key}" ;;
      lidarr)
        key=$(env_get_var "$env_file" LIDARR_API_KEY)
        _probe_http "lidarr" "http://${ip}:8686/api/v1/system/status" "X-Api-Key: ${key}" ;;
      prowlarr)
        key=$(env_get_var "$env_file" PROWLARR_API_KEY)
        _probe_http "prowlarr" "http://${ip}:9696/api/v1/system/status" "X-Api-Key: ${key}" ;;
      bazarr)
        key=$(env_get_var "$env_file" BAZARR_API_KEY)
        _probe_http "bazarr" "http://${ip}:6767/api/system/status" "X-API-KEY: ${key}" ;;
      sabnzbd)
        _probe_http "sabnzbd" "http://${ip}:8080/api?mode=version" "Host: sabnzbd:8080" ;;
      seerr)
        _probe_http "seerr" "http://${ip}:5055/api/v1/status" ;;
      plex)
        _probe_http "plex" "http://${ip}:32400/identity" ;;
      jellyfin)
        _probe_http "jellyfin" "http://${ip}:8096/System/Info/Public" ;;
      homepage)
        _probe_http "homepage" "http://${ip}:3000/" "Host: home.${domain}" ;;
      jellystat)
        _probe_http "jellystat" "http://${ip}:3000/" ;;
      wizarr)
        _probe_http "wizarr" "http://${ip}:5690/" ;;
      flaresolverr)
        _probe_http "flaresolverr" "http://${ip}:8191/health" ;;
    esac
  done

  # 6. Tunnel status
  echo -e "\n${BOLD}6. Remote Access${RESET}"
  local tm
  tm=$(state_get '.tunnel.method // "none"')
  case "$tm" in
    cloudflare)
      container_running "cloudflared" && _doc_ok "Cloudflare Tunnel (cloudflared) running" || _doc_fail "Cloudflare Tunnel (cloudflared) NOT running" ;;
    pangolin)
      container_running "newt" && _doc_ok "Pangolin Tunnel (newt) running" || _doc_fail "Pangolin Tunnel (newt) NOT running" ;;
    tailscale|headscale)
      container_running "tailscale" && _doc_ok "${tm^} VPN (tailscale) running" || _doc_fail "${tm^} VPN (tailscale) NOT running" ;;
    netbird)
      container_running "netbird" && _doc_ok "Netbird VPN running" || _doc_fail "Netbird VPN NOT running" ;;
    *)
      _doc_ok "LAN-only mode (add remote access anytime: ./manage.sh tunnel setup)" ;;
  esac

  echo ""
  echo -e "${BOLD}Summary:${RESET} ${GREEN}${ok} passed${RESET}, ${YELLOW}${warn} warnings${RESET}, ${RED}${fail} failed${RESET}"
  echo ""
  (( fail == 0 ))
}

# ─── Network Share & Host Metadata Helpers ────────────────────────────────────

# _ops_capture_host_mounts <stage_dir>
# Reads non-comment nfs/nfs4/cifs/smb3 entries from /etc/fstab (read-only) into
# <stage_dir>/host-mounts.fstab, bundling any referenced SMB credentials files
# under <stage_dir>/host-smb-creds/ (mode 600) with portable placeholders.
# Echoes the number of captured mounts.
_ops_capture_host_mounts() {
  local stage_dir="$1"
  local out_fstab="${stage_dir}/host-mounts.fstab"
  local creds_dir="${stage_dir}/host-smb-creds"
  local count=0 cred_idx=0

  [[ -r /etc/fstab ]] || { echo 0; return 0; }

  (umask 077 && : > "$out_fstab")
  local line src mp fstype opts dump pass
  while IFS= read -r line; do
    # Skip blank lines and comments
    [[ "$line" =~ ^[[:space:]]*($|#) ]] && continue
    read -r src mp fstype opts dump pass <<< "$line"
    case "${fstype,,}" in
      nfs|nfs4|cifs|smb3) ;;
      *) continue ;;
    esac
    [[ -n "$src" && -n "$mp" ]] || continue

    # Bundle SMB credentials file if referenced via credentials=/path
    if [[ "$opts" =~ credentials=([^,]+) ]]; then
      local cred_path="${BASH_REMATCH[1]}"
      if [[ -r "$cred_path" ]] || sudo test -r "$cred_path" 2>/dev/null; then
        cred_idx=$(( cred_idx + 1 ))
        (umask 077 && mkdir -p "$creds_dir")
        if [[ -r "$cred_path" ]]; then
          (umask 077 && cp "$cred_path" "${creds_dir}/smb-${cred_idx}.cred")
        else
          (umask 077 && sudo cat "$cred_path" > "${creds_dir}/smb-${cred_idx}.cred")
        fi
        chmod 600 "${creds_dir}/smb-${cred_idx}.cred" 2>/dev/null || true
        opts="${opts/credentials=${cred_path}/credentials=@PORTLESS_SMB_CRED_${cred_idx}@}"
      fi
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$src" "$mp" "$fstype" "${opts:-defaults,_netdev,nofail}" "${dump:-0}" "${pass:-0}" >> "$out_fstab"
    count=$(( count + 1 ))
  done < /etc/fstab

  if (( count == 0 )); then
    rm -f "$out_fstab"
  else
    chmod 600 "$out_fstab"
  fi
  echo "$count"
}

# _ops_detect_newt_mode <dockerdir>
# Returns "host" if the source server runs Newt with network_mode: host, else "bridge".
_ops_detect_newt_mode() {
  local dockerdir="$1"
  local c mode
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    case "$c" in
      newt|*_newt)
        mode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$c" 2>/dev/null || true)
        if [[ "$mode" == "host" ]]; then
          echo "host"
          return 0
        fi
        ;;
    esac
  done < <(docker ps -a --format '{{.Names}}' 2>/dev/null || true)

  local f
  for f in "${dockerdir}"/services/*/newt*.y*ml "${dockerdir}"/compose*/newt*.y*ml; do
    if [[ -f "$f" ]] && grep -qE '^[[:space:]]*network_mode:[[:space:]]*host\b' "$f" 2>/dev/null; then
      echo "host"
      return 0
    fi
  done
  echo "bridge"
}

# _ops_detect_media_paths <env_file> <mounts_file>
# Outputs a JSON object mapping library keys (movies, tv, music, books, audiobooks,
# comics) to any explicit custom paths discovered in .env or host-mounts.fstab.
_ops_detect_media_paths() {
  local env_file="$1" mounts_file="$2"
  local movies="" tv="" music="" books="" audiobooks="" comics=""

  if [[ -f "$env_file" ]]; then
    movies=$(env_get_var "$env_file" MOVIES_DIR)
    tv=$(env_get_var "$env_file" TV_DIR)
    music=$(env_get_var "$env_file" MUSIC_DIR)
    books=$(env_get_var "$env_file" BOOKS_DIR)
    [[ -n "$books" ]] || books=$(env_get_var "$env_file" BOOKSDIR)
    audiobooks=$(env_get_var "$env_file" AUDIOBOOKS_DIR)
    [[ -n "$audiobooks" ]] || audiobooks=$(env_get_var "$env_file" AUDIOBOOKSDIR)
    comics=$(env_get_var "$env_file" COMICS_DIR)
  fi

  if [[ -f "$mounts_file" ]]; then
    local _src _mp _rest _base
    while IFS=$'\t' read -r _src _mp _rest; do
      [[ -n "$_mp" ]] || continue
      _base=$(basename "$_mp")
      case "${_base,,}" in
        movies)            [[ -n "$movies" ]]     || movies="$_mp" ;;
        tv|tvshows|shows)  [[ -n "$tv" ]]         || tv="$_mp" ;;
        music)             [[ -n "$music" ]]      || music="$_mp" ;;
        audiobooks)        [[ -n "$audiobooks" ]] || audiobooks="$_mp" ;;
        books)             [[ -n "$books" ]]      || books="$_mp" ;;
        comics)            [[ -n "$comics" ]]     || comics="$_mp" ;;
      esac
    done < "$mounts_file"
  fi

  jq -n \
    --arg movies "$movies" \
    --arg tv "$tv" \
    --arg music "$music" \
    --arg books "$books" \
    --arg audiobooks "$audiobooks" \
    --arg comics "$comics" \
    '{movies: $movies, tv: $tv, music: $music, books: $books, audiobooks: $audiobooks, comics: $comics}
     | with_entries(select(.value != ""))'
}

# _ops_restore_host_mounts <new_dockerdir> <mounts_file> <creds_dir> <no_mounts>
# Prompts and restores captured /etc/fstab NFS/SMB shares onto the target server.
# Sets _OPS_MOUNTS_RESTORED=1 if shares were mounted successfully.
_ops_restore_host_mounts() {
  local new_dockerdir="$1" mounts_file="$2" creds_dir="$3" no_mounts="${4:-0}"
  _OPS_MOUNTS_RESTORED=0

  [[ -s "$mounts_file" ]] || return 0

  local mount_count
  mount_count=$(wc -l < "$mounts_file" | tr -d ' ')
  (( mount_count > 0 )) || return 0

  echo ""
  echo -e "  ${BOLD}Captured network share mounts (${mount_count} from source /etc/fstab):${RESET}"
  local _src _mp _fs _opts _dump _pass first_host=""
  while IFS=$'\t' read -r _src _mp _fs _opts _dump _pass; do
    [[ -n "$_src" && -n "$_mp" ]] || continue
    printf "    %-48s → %-22s (%s)\n" "$_src" "$_mp" "$_fs"
    if [[ -z "$first_host" ]]; then
      if [[ "$_src" == //* ]]; then
        first_host="${_src#//}"
        first_host="${first_host%%/*}"
      elif [[ "$_src" == *:* ]]; then
        first_host="${_src%%:*}"
      fi
    fi
  done < "$mounts_file"
  echo ""

  if (( no_mounts == 1 )); then
    log_warn "Skipping network share mounts (--no-mounts)"
    return 0
  fi

  if ! ans_prompt_yn "MOUNT_SHARES" "Restore and mount these ${mount_count} network share(s) in /etc/fstab?" "Y"; then
    log_info "Skipped network share mounts (you can mount them later from /etc/fstab)"
    return 0
  fi

  # Optional NAS host/IP rewrite (e.g., if source used a dedicated 10GbE VLAN NIC
  # and the new server reaches the same NAS over regular LAN IP).
  local rewrite_host=""
  if [[ -n "$first_host" ]]; then
    if [[ -n "${INSTALL_MOUNT_REWRITE_HOST+x}" ]]; then
      rewrite_host="$INSTALL_MOUNT_REWRITE_HOST"
      [[ -n "$rewrite_host" ]] && log_sub "Rewriting NAS host '${first_host}' → '${rewrite_host}'  ${DIM}(answers file)${RESET}"
    else
      prompt_input "Rewrite NAS host '${first_host}' to another IP/hostname? (Enter to keep '${first_host}')" ""
      rewrite_host="$REPLY"
    fi
  fi

  # Install required filesystem helpers
  if grep -qE $'\t(nfs|nfs4)\t' "$mounts_file" 2>/dev/null; then
    if ! command -v mount.nfs &>/dev/null; then
      log_sub "Installing nfs-common for NFS shares..."
      sudo apt-get update -qq >> "${LOG_FILE}" 2>&1 || true
      sudo apt-get install -y -qq nfs-common >> "${LOG_FILE}" 2>&1 \
        || log_warn "Could not install nfs-common automatically"
    fi
  fi
  if grep -qE $'\t(cifs|smb3)\t' "$mounts_file" 2>/dev/null; then
    if ! command -v mount.cifs &>/dev/null; then
      log_sub "Installing cifs-utils for SMB/CIFS shares..."
      sudo apt-get update -qq >> "${LOG_FILE}" 2>&1 || true
      sudo apt-get install -y -qq cifs-utils >> "${LOG_FILE}" 2>&1 \
        || log_warn "Could not install cifs-utils automatically"
    fi
  fi

  local mounted_ok=0 mounted_fail=0
  ensure_dir "${new_dockerdir}/secrets"

  while IFS=$'\t' read -r _src _mp _fs _opts _dump _pass; do
    [[ -n "$_src" && -n "$_mp" ]] || continue

    # Apply optional NAS host rewrite
    if [[ -n "$rewrite_host" && -n "$first_host" ]]; then
      if [[ "$_src" == "${first_host}:"* ]]; then
        _src="${rewrite_host}:${_src#"${first_host}:"}"
      elif [[ "$_src" == "//${first_host}/"* ]]; then
        _src="//${rewrite_host}/${_src#"//${first_host}/"}"
      fi
    fi

    # Restore bundled SMB credentials if referenced
    if [[ "$_opts" =~ @PORTLESS_SMB_CRED_([0-9]+)@ ]]; then
      local cidx="${BASH_REMATCH[1]}"
      local src_cred="${creds_dir}/smb-${cidx}.cred"
      local dst_cred="${new_dockerdir}/secrets/smb-restored-${cidx}.cred"
      if [[ -f "$src_cred" ]]; then
        (umask 077 && cp "$src_cred" "$dst_cred")
        chmod 600 "$dst_cred"
        _opts="${_opts/@PORTLESS_SMB_CRED_${cidx}@/${dst_cred}}"
      fi
    fi

    # Always guarantee _netdev and nofail so a NAS outage never breaks boot
    [[ ",${_opts}," == *",_netdev,"* ]] || _opts="${_opts},_netdev"
    [[ ",${_opts}," == *",nofail,"* ]]  || _opts="${_opts},nofail"

    sudo mkdir -p "$_mp" 2>/dev/null || true

    # Append to /etc/fstab if mountpoint isn't already configured
    if ! awk -v mp="$_mp" '$1 !~ /^#/ && $2 == mp { found=1 } END { exit !found }' /etc/fstab 2>/dev/null; then
      printf '%s %s %s %s %s %s\n' "$_src" "$_mp" "$_fs" "$_opts" "${_dump:-0}" "${_pass:-0}" \
        | sudo tee -a /etc/fstab >/dev/null
    fi

    if mountpoint -q "$_mp" 2>/dev/null; then
      log_ok "Already mounted: ${_mp}"
      mounted_ok=$(( mounted_ok + 1 ))
    elif sudo mount "$_mp" >> "${LOG_FILE}" 2>&1; then
      log_ok "Mounted: ${_src} → ${_mp}"
      mounted_ok=$(( mounted_ok + 1 ))
    else
      log_warn "Could not mount ${_src} → ${_mp} (added to /etc/fstab with nofail — verify NAS export/network)"
      mounted_fail=$(( mounted_fail + 1 ))
    fi
  done < "$mounts_file"

  if (( mounted_ok > 0 )); then
    _OPS_MOUNTS_RESTORED=1
    log_ok "Network shares restored: ${mounted_ok} mounted${mounted_fail:+, ${mounted_fail} failed}"
  elif (( mounted_fail > 0 )); then
    log_warn "0 of ${mounted_fail} network shares mounted right now (entries added to /etc/fstab with nofail)"
  fi
}

# ─── Portable Server Backup ───────────────────────────────────────────────────

# ops_backup <dockerdir> [output_file] [--stop] [--lean] [--from-dir <dir>]
# Creates a mode-600 portable rollout archive containing state, .env, secrets/,
# appdata/ (excluding huge regenerable caches), and backup-manifest.json.
# Works on BOTH Portless installs and non-Portless Docker media stacks (via
# --from-dir <dir>, 100% read-only on the source directory).
ops_backup() {
  local dockerdir="${1:-}"
  shift || true

  local out_file="" stop_first=0 lean_mode=0 from_dir=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --stop)       stop_first=1; shift ;;
      --online)     stop_first=0; shift ;;
      --lean)       lean_mode=1; shift ;;
      --from-dir=*) from_dir="${1#--from-dir=}"; shift ;;
      --from-dir)   from_dir="${2:-}"; shift 2 ;;
      -*)           die "Unknown backup option: $1 (usage: manage.sh backup [output.tar.gz] [--stop] [--lean] [--from-dir <dir>])" ;;
      *)            out_file="$1"; shift ;;
    esac
  done

  [[ -n "$from_dir" ]] && dockerdir="$from_dir"
  dockerdir="${dockerdir%/}"
  [[ -n "$dockerdir" && -d "$dockerdir" ]] || die "Backup source directory not found: ${dockerdir:-<empty>}"

  local external_mode=0
  [[ -f "${dockerdir}/.portless-state.json" ]] || external_mode=1

  local hostname domain server_ip datadir downloadsdir tunnel_method auth_system compose_file env_file
  local src_puid src_pgid
  env_file="${dockerdir}/.env"

  local stage_dir
  stage_dir=$(umask 077 && mktemp -d)
  local -a skipped_apps=()

  if (( external_mode == 0 )); then
    hostname=$(state_get '.hostname')
    domain=$(state_get '.domain')
    server_ip=$(state_get '.server_ip')
    datadir=$(state_get '.install.datadir // "/mnt/data"')
    downloadsdir=$(state_get '.install.downloadsdir // "/mnt/data/downloads"')
    tunnel_method=$(state_get '.tunnel.method // "none"')
    auth_system=$(traefik_auth_system)
    compose_file="${dockerdir}/docker-compose-${hostname}.yml"
    src_puid=$(state_get '.install.puid // empty' 2>/dev/null || true)
    src_pgid=$(state_get '.install.pgid // empty' 2>/dev/null || true)
    [[ "$src_puid" =~ ^[0-9]+$ ]] || src_puid=$(id -u)
    [[ "$src_pgid" =~ ^[0-9]+$ ]] || src_pgid=$(id -g)
  else
    # External (non-Portless) Docker stack: inspect read-only and synthesize state
    hostname=$(env_get_var "$env_file" HOSTNAME)
    [[ -n "$hostname" ]] || hostname=$(hostname -s 2>/dev/null || echo "homeserver")
    hostname="${hostname,,}"; hostname="${hostname//[^a-z0-9-]/-}"
    domain=$(env_get_var "$env_file" DOMAINNAME_1)
    [[ -n "$domain" ]] || domain="local.test"
    server_ip=$(env_get_var "$env_file" SERVER_LAN_IP)
    [[ -n "$server_ip" ]] || server_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '/src/{print $7; exit}' || echo "127.0.0.1")
    datadir=$(env_get_var "$env_file" DATADIR)
    [[ -n "$datadir" ]] || datadir="/mnt/data"
    downloadsdir=$(env_get_var "$env_file" DOWNLOADSDIR)
    [[ -n "$downloadsdir" ]] || downloadsdir="${datadir}/downloads"
    src_puid=$(env_get_var "$env_file" PUID)
    src_pgid=$(env_get_var "$env_file" PGID)
    [[ "$src_puid" =~ ^[0-9]+$ ]] || src_puid=$(id -u)
    [[ "$src_pgid" =~ ^[0-9]+$ ]] || src_pgid=$(id -g)
    local src_tz
    src_tz=$(env_get_var "$env_file" TZ)
    [[ -n "$src_tz" ]] || src_tz=$(cat /etc/timezone 2>/dev/null || echo "Etc/UTC")

    local newt_id newt_secret pang_ep
    newt_id=$(env_get_var "$env_file" NEWT_ID)
    newt_secret=$(env_get_var "$env_file" NEWT_SECRET)
    pang_ep=$(env_get_var "$env_file" PANGOLIN_ENDPOINT)
    pang_ep="${pang_ep#https://}"; pang_ep="${pang_ep#http://}"; pang_ep="${pang_ep%%/*}"
    if [[ -n "$newt_id" && -n "$newt_secret" ]]; then
      tunnel_method="pangolin"
    else
      tunnel_method="none"
    fi
    auth_system="none"
    compose_file="${dockerdir}/compose.yaml"
    [[ -f "$compose_file" ]] || compose_file="${dockerdir}/docker-compose.yml"

    # Auto-discover Portless-compatible apps from appdata/ + running containers
    local -A _found_apps=()
    local _cand _dir_name
    if [[ -d "${dockerdir}/appdata" ]]; then
      for _cand in "${dockerdir}/appdata"/*; do
        [[ -d "$_cand" ]] || continue
        _dir_name=$(basename "$_cand")
        case "$_dir_name" in
          traefik|traefik3|socket-proxy|socket-proxy-rw|tinyauth|crowdsec|traefik-bouncer|newt|cloudflared)
            continue ;;
        esac
        if [[ -f "${_PORTLESS_ROOT}/lib/apps/${_dir_name}.sh" ]]; then
          _found_apps["$_dir_name"]=1
        else
          skipped_apps+=("$_dir_name")
        fi
      done
    fi
    while IFS= read -r _cand; do
      [[ -n "$_cand" ]] || continue
      case "$_cand" in
        traefik|socket-proxy|socket-proxy-rw|tinyauth|crowdsec|traefik-bouncer|*_newt|newt|cloudflared)
          continue ;;
      esac
      if [[ -f "${_PORTLESS_ROOT}/lib/apps/${_cand}.sh" ]]; then
        _found_apps["$_cand"]=1
      fi
    done < <(docker ps --format '{{.Names}}' 2>/dev/null || true)

    # Build synthesized .portless-state.json in stage_dir (zero writes to source dir!)
    local apps_obj="{}" _app
    for _app in $(printf '%s\n' "${!_found_apps[@]}" | sort); do
      APP_DEFAULT_SUBDOMAIN="" APP_DEFAULT_HOST_PORT="0" APP_AUTH="default" APP_LAN_ONLY="false"
      # shellcheck source=/dev/null
      source "${_PORTLESS_ROOT}/lib/apps/${_app}.sh"
      local _p="${APP_DEFAULT_HOST_PORT:-0}"
      [[ "$_p" =~ ^[0-9]+$ ]] || _p=0
      local _lan="false"
      [[ "${APP_LAN_ONLY:-false}" == "true" ]] && _lan="true"
      apps_obj=$(jq --arg k "$_app" --arg sub "${APP_DEFAULT_SUBDOMAIN:-}" \
        --arg dom "${APP_DEFAULT_SUBDOMAIN:+${APP_DEFAULT_SUBDOMAIN}.${domain}}" \
        --arg auth "${APP_AUTH:-default}" --argjson port "$_p" --argjson lan "$_lan" \
        '.[$k] = {installed: true, port: $port, subdomain: $sub, domain: $dom, auth_type: $auth, lan_only: $lan}' <<< "$apps_obj")
    done

    local _access_mode="local"
    [[ "$tunnel_method" != "none" ]] && _access_mode="hybrid"
    local _newt_mode
    _newt_mode=$(_ops_detect_newt_mode "$dockerdir")

    (umask 077 && jq -n \
      --arg host "$hostname" \
      --arg domain "$domain" \
      --arg ip "$server_ip" \
      --arg ddir "$dockerdir" \
      --arg user "$(id -un)" \
      --arg tz "$src_tz" \
      --arg datadir "$datadir" \
      --arg downloadsdir "$downloadsdir" \
      --arg tunnel "$tunnel_method" \
      --arg auth "$auth_system" \
      --arg amode "$_access_mode" \
      --arg nid "$newt_id" \
      --arg nsec "$newt_secret" \
      --arg pep "$pang_ep" \
      --arg nmode "$_newt_mode" \
      --argjson puid "$src_puid" \
      --argjson pgid "$src_pgid" \
      --argjson apps "$apps_obj" \
      '{
        hostname: $host,
        domain: $domain,
        server_ip: $ip,
        dockerdir: $ddir,
        source_type: "external",
        install: {
          user: $user, puid: $puid, pgid: $pgid, timezone: $tz,
          datadir: $datadir, downloadsdir: $downloadsdir,
          phases: {phase1: true, phase2: true, phase3: true, phase4: true, phase5: true}
        },
        traefik: { access_mode: $amode, auth_system: $auth, crowdsec_enabled: false },
        tunnel: {
          method: $tunnel,
          pangolin: {
            enabled: ($tunnel == "pangolin"),
            domain: $pep, vps_host: $pep,
            newt_id: $nid, newt_secret: $nsec,
            newt_network_mode: $nmode
          },
          cloudflare: { enabled: false }
        },
        apps: $apps
      }' > "${stage_dir}/.portless-state.json")
  fi

  # Capture host /etc/fstab NFS/SMB share definitions (read-only)
  local mounts_count media_paths_json
  mounts_count=$(_ops_capture_host_mounts "$stage_dir")
  media_paths_json=$(_ops_detect_media_paths "$env_file" "${stage_dir}/host-mounts.fstab")
  if (( external_mode == 1 )) && [[ "$media_paths_json" != "{}" ]]; then
    local _tmp_st
    _tmp_st=$(jq --argjson mp "$media_paths_json" '.install.media_paths = $mp' "${stage_dir}/.portless-state.json")
    (umask 077 && printf '%s\n' "$_tmp_st" > "${stage_dir}/.portless-state.json")
  fi

  if [[ -z "$out_file" ]]; then
    local backup_dir="${HOME}/portless-backups"
    (umask 077 && mkdir -p "$backup_dir")
    out_file="${backup_dir}/portless-backup-${hostname}-$(date +%Y%m%d-%H%M%S).tar.gz"
  else
    (umask 077 && mkdir -p "$(dirname "$out_file")")
  fi

  log_step "Creating Portable Server Backup"
  echo -e "  Source:      ${CYAN}${dockerdir}${RESET} $( (( external_mode == 1 )) && echo '(external Docker stack — read-only import)' || echo '(portless)' )"
  echo -e "  Destination: ${CYAN}${out_file}${RESET}"
  echo -e "  Mode:        $( (( stop_first == 1 )) && echo 'cold snapshot (containers stopped briefly)' || echo 'live backup (pass --stop for cold SQLite snapshot)' )$( (( lean_mode == 1 )) && echo ' + lean (skipping regenerable artwork/caches)' || true )"
  if (( mounts_count > 0 )); then
    echo -e "  Shares:      ${CYAN}${mounts_count} network mount(s) captured from /etc/fstab${RESET}"
  fi
  if (( ${#skipped_apps[@]} > 0 )); then
    echo -e "  ${DIM}Non-catalog apps skipped: ${skipped_apps[*]}${RESET}"
  fi
  echo ""

  local stopped_stack=0
  _ops_backup_cleanup() {
    rm -rf "$stage_dir" 2>/dev/null || true
    if (( stopped_stack == 1 )) && [[ -f "$compose_file" && -f "$env_file" ]]; then
      stopped_stack=0
      log_sub "Restarting stack after backup..."
      docker compose --env-file "$env_file" -f "$compose_file" up -d >> "${LOG_FILE}" 2>&1 || true
    fi
  }
  trap '_ops_backup_cleanup' RETURN

  if (( stop_first == 1 )) && [[ -f "$compose_file" && -f "$env_file" ]]; then
    log_sub "Stopping containers for clean database snapshot..."
    docker compose --env-file "$env_file" -f "$compose_file" stop >> "${LOG_FILE}" 2>&1 || true
    stopped_stack=1
  fi

  # Write backup manifest into stage_dir (zero writes inside source dockerdir)
  local apps_json skipped_json="[]"
  if (( external_mode == 0 )); then
    apps_json=$(state_get '[.apps | to_entries[] | select(.value.installed == true) | .key]' 2>/dev/null || echo "[]")
  else
    apps_json=$(jq '[.apps | to_entries[] | select(.value.installed == true) | .key]' "${stage_dir}/.portless-state.json" 2>/dev/null || echo "[]")
    if (( ${#skipped_apps[@]} > 0 )); then
      skipped_json=$(printf '%s\n' "${skipped_apps[@]}" | jq -R . | jq -s .)
    fi
  fi
  [[ -n "$apps_json" ]] || apps_json="[]"

  local ver
  ver=$(cat "${_PORTLESS_ROOT}/VERSION" 2>/dev/null || echo "unknown")

  (umask 077 && jq -n \
    --arg ver "$ver" \
    --arg created "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --arg host "$hostname" \
    --arg domain "$domain" \
    --arg ip "$server_ip" \
    --arg datadir "$datadir" \
    --arg downloadsdir "$downloadsdir" \
    --arg tunnel "$tunnel_method" \
    --arg auth "$auth_system" \
    --arg stype "$( (( external_mode == 1 )) && echo external || echo portless )" \
    --argjson lean "$( (( lean_mode == 1 )) && echo true || echo false )" \
    --argjson puid "$src_puid" \
    --argjson pgid "$src_pgid" \
    --argjson mounts "$mounts_count" \
    --argjson media_paths "$media_paths_json" \
    --argjson apps "$apps_json" \
    --argjson skipped "$skipped_json" \
    '{
      portless_version: $ver,
      created_at: $created,
      source_type: $stype,
      lean: $lean,
      source_hostname: $host,
      source_puid: $puid,
      source_pgid: $pgid,
      domain: $domain,
      server_ip: $ip,
      datadir: $datadir,
      downloadsdir: $downloadsdir,
      mounts_count: $mounts,
      media_paths: $media_paths,
      tunnel_method: $tunnel,
      auth_system: $auth,
      apps: $apps,
      skipped_apps: $skipped
    }' > "${stage_dir}/backup-manifest.json")

  local -a stage_items=("backup-manifest.json")
  local -a include_items=()
  if (( external_mode == 0 )); then
    include_items+=(".portless-state.json")
  else
    stage_items+=(".portless-state.json")
  fi
  [[ -f "${stage_dir}/host-mounts.fstab" ]] && stage_items+=("host-mounts.fstab")
  [[ -d "${stage_dir}/host-smb-creds" ]]    && stage_items+=("host-smb-creds")
  [[ -f "${dockerdir}/.env" ]]       && include_items+=(".env")
  [[ -d "${dockerdir}/secrets" ]]    && include_items+=("secrets")
  [[ -d "${dockerdir}/appdata" ]]    && include_items+=("appdata")

  local -a excludes=(
    "--exclude=appdata/plex/Library/Application Support/Plex Media Server/Cache"
    "--exclude=appdata/plex/Library/Application Support/Plex Media Server/Codecs"
    "--exclude=appdata/plex/Library/Application Support/Plex Media Server/Crash Reports"
    "--exclude=appdata/plex/Library/Application Support/Plex Media Server/Diagnostics"
    "--exclude=appdata/jellyfin/cache"
    "--exclude=appdata/jellyfin/transcodes"
    "--exclude=appdata/emby/cache"
    "--exclude=appdata/emby/transcoding-temp"
  )
  if (( external_mode == 1 )); then
    excludes+=("--exclude=appdata/traefik" "--exclude=appdata/crowdsec")
  fi
  if (( lean_mode == 1 )); then
    excludes+=(
      "--exclude=appdata/plex/Library/Application Support/Plex Media Server/Media"
      "--exclude=appdata/plex/Library/Application Support/Plex Media Server/Metadata"
      "--exclude=appdata/plex/Library/Application Support/Plex Media Server/Logs"
      "--exclude=appdata/*/MediaCover"
      "--exclude=appdata/*/Backups"
      "--exclude=appdata/*/logs"
      "--exclude=appdata/readmeabook/cache"
    )
    local _sk
    for _sk in "${skipped_apps[@]:-}"; do
      [[ -n "$_sk" ]] && excludes+=("--exclude=appdata/${_sk}")
    done
  fi

  # Containers like Postgres (UID 70) and Portainer (UID 0) write mode-600/700
  # files under appdata/. Use sudo tar --numeric-owner when available so every
  # database and key is captured cleanly and preserves service UIDs on restore.
  local -a tar_prefix=()
  if [[ "$EUID" -ne 0 ]] && command -v sudo &>/dev/null; then
    tar_prefix=(sudo)
  fi

  log_sub "Archiving config, secrets, and appdata (excluding regenerable media caches)..."
  # Stream tar to stdout and redirect as the current user under umask 077:
  # creates $out_file natively owned by the user with mode 600, avoids Ubuntu's
  # fs.protected_regular blocks in sticky /tmp, and works on root_squash mounts.
  if ! (
    umask 077
    set -o pipefail
    "${tar_prefix[@]}" tar --numeric-owner \
      "${excludes[@]}" \
      --warning=no-file-changed \
      -czf - \
      -C "$stage_dir" "${stage_items[@]}" \
      -C "$dockerdir" "${include_items[@]}" > "$out_file"
  ); then
    rm -f "$out_file" 2>/dev/null || true
    _ops_backup_cleanup
    die "Backup archive failed — check disk space and permissions"
  fi
  chmod 600 "$out_file"
  local size sha
  size=$(du -h "$out_file" | awk '{print $1}')
  sha=$(sha256sum "$out_file" 2>/dev/null | awk '{print $1}' || echo "n/a")

  log_ok "Backup created: ${out_file} (${size}, mode 600)"
  log_sub "SHA-256: ${sha}"
  echo ""
  echo -e "  ${BOLD}To roll out this server onto a brand-new host:${RESET}"
  echo -e "  1. Copy archive: ${CYAN}scp ${out_file} <user>@<new-server>:~/${RESET}"
  echo -e "  2. On new host:  ${CYAN}./install.sh --from-backup ~/$(basename "$out_file")${RESET}"
  echo ""
  log_warn "This archive contains .env and secrets/ — keep it private and delete after rollout."
}

# ─── Rollout to a New Server from Backup ──────────────────────────────────────

# ops_rollout_from_backup <archive_or_scp_source> [--no-tunnel] [--no-mounts]
# Restores a portable portless backup onto this server, restores captured
# /etc/fstab shares, rewrites host-specific identity/IP/paths, regenerates
# compose + Traefik rules, pulls latest images, brings the stack online, and runs doctor.
ops_rollout_from_backup() {
  local src="" no_tunnel=0 no_mounts=0
  [[ "${INSTALL_NO_TUNNEL:-N}" =~ ^[Yy]$ ]] && no_tunnel=1
  [[ "${INSTALL_NO_MOUNTS:-N}" =~ ^[Yy]$ ]] && no_mounts=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-tunnel|--staging) no_tunnel=1; shift ;;
      --no-mounts)           no_mounts=1; shift ;;
      -*) die "Unknown restore option: $1" ;;
      *)  src="$1"; shift ;;
    esac
  done
  [[ -n "$src" ]] || die "Usage: ./install.sh --from-backup <backup.tar.gz | user@old-server:/path/backup.tar.gz> [--no-tunnel] [--no-mounts]"

  log_step "Rolling Out Server from Backup"

  local local_archive="$src"
  local cleanup_archive=0

  # Support pulling directly over SSH (user@host:/path/to/backup.tar.gz)
  if [[ ! -f "$src" && "$src" == *:* ]]; then
    local dl_dir
    dl_dir=$(umask 077 && mktemp -d)
    local_archive="${dl_dir}/portless-rollout.tar.gz"
    cleanup_archive=1
    log_sub "Pulling backup archive over SSH: ${src}..."
    scp -o StrictHostKeyChecking=accept-new "$src" "$local_archive" \
      || { rm -rf "$dl_dir"; die "Could not copy backup from ${src}"; }
    chmod 600 "$local_archive"
    log_ok "Backup downloaded (${local_archive})"
  fi

  [[ -f "$local_archive" ]] || die "Backup file not found: $local_archive"

  # List archive entries once (avoids decompressing twice and prevents SIGPIPE
  # under set -o pipefail when grep -q exits early on large archives).
  local tar_list
  if ! tar_list=$(tar -tzf "$local_archive" 2>/dev/null); then
    (( cleanup_archive == 1 )) && rm -rf "$(dirname "$local_archive")"
    die "Could not read backup archive (corrupt or not a .tar.gz file): ${local_archive}"
  fi

  # Security check: reject archives containing absolute paths or '..' traversal
  local bad_entries
  bad_entries=$(grep -E '(^/|(^|/)\.\.(/|$))' <<< "$tar_list" | head -5 || true)
  if [[ -n "$bad_entries" ]]; then
    (( cleanup_archive == 1 )) && rm -rf "$(dirname "$local_archive")"
    die "Refusing to extract unsafe backup archive (contains absolute or '..' path): ${bad_entries}"
  fi

  # Verify archive looks like a portless backup
  if ! grep -qxE '(\./)?\.portless-state\.json' <<< "$tar_list"; then
    (( cleanup_archive == 1 )) && rm -rf "$(dirname "$local_archive")"
    die "Archive does not contain .portless-state.json — not a valid portless backup"
  fi

  # Read manifest / old state into temp dir for inspection
  local inspect_dir
  inspect_dir=$(umask 077 && mktemp -d)
  tar -xzf "$local_archive" -C "$inspect_dir" .portless-state.json 2>/dev/null || true
  tar -xzf "$local_archive" -C "$inspect_dir" backup-manifest.json 2>/dev/null || true

  local old_hostname old_domain old_ip old_datadir old_downloadsdir old_tunnel old_apps_list old_puid
  old_hostname=$(jq -r '.hostname // "homeserver"' "${inspect_dir}/.portless-state.json")
  old_domain=$(jq -r '.domain // ""' "${inspect_dir}/.portless-state.json")
  old_ip=$(jq -r '.server_ip // ""' "${inspect_dir}/.portless-state.json")
  old_datadir=$(jq -r '.install.datadir // "/mnt/data"' "${inspect_dir}/.portless-state.json")
  old_downloadsdir=$(jq -r '.install.downloadsdir // ""' "${inspect_dir}/.portless-state.json")
  old_tunnel=$(jq -r '.tunnel.method // "none"' "${inspect_dir}/.portless-state.json")
  old_apps_list=$(jq -r '[.apps | to_entries[] | select(.value.installed == true) | .key] | join(", ")' "${inspect_dir}/.portless-state.json")
  old_puid=$(jq -r '.source_puid // empty' "${inspect_dir}/backup-manifest.json" 2>/dev/null || true)
  [[ "$old_puid" =~ ^[0-9]+$ ]] || old_puid=$(jq -r '.install.puid // empty' "${inspect_dir}/.portless-state.json" 2>/dev/null || true)
  local backup_date old_mounts_count orig_tunnel
  backup_date=$(jq -r '.created_at // "unknown"' "${inspect_dir}/backup-manifest.json" 2>/dev/null || echo "unknown")
  old_mounts_count=$(jq -r '.mounts_count // 0' "${inspect_dir}/backup-manifest.json" 2>/dev/null || echo "0")
  orig_tunnel="$old_tunnel"
  rm -rf "$inspect_dir"

  echo ""
  echo -e "  ${BOLD}Backup contents:${RESET}"
  echo -e "    From host:  ${CYAN}${old_hostname}${RESET} (${old_ip:-?})  |  Created: ${backup_date}"
  echo -e "    Domain:     ${CYAN}${old_domain}${RESET}  |  Tunnel: ${CYAN}${old_tunnel}${RESET}  |  Shares: ${CYAN}${old_mounts_count}${RESET}"
  echo -e "    Apps:       ${CYAN}${old_apps_list:-none}${RESET}"
  echo ""

  # Detect target host settings
  detect_user_ids
  detect_timezone
  detect_lan_ip

  local def_hostname def_dockerdir def_datadir def_downloadsdir
  def_hostname="${INSTALL_HOSTNAME:-$(hostname -s 2>/dev/null || echo "$old_hostname")}"
  def_hostname="${def_hostname,,}"
  def_hostname="${def_hostname//[^a-z0-9-]/-}"
  def_dockerdir="${INSTALL_DOCKERDIR:-/home/${DETECTED_USER}/docker}"
  def_datadir="${INSTALL_DATADIR:-$old_datadir}"
  def_downloadsdir="${INSTALL_DOWNLOADSDIR:-${old_downloadsdir:-${def_datadir}/downloads}}"

  local new_hostname="$def_hostname"
  local new_user="$DETECTED_USER"
  local new_puid="$DETECTED_PUID"
  local new_pgid="$DETECTED_PGID"
  local new_tz="$DETECTED_TZ"
  local new_ip="${INSTALL_SERVER_IP:-$DETECTED_LAN_IP}"
  local new_dockerdir="$def_dockerdir"
  local new_datadir="$def_datadir"
  local new_downloadsdir="$def_downloadsdir"

  echo -e "  ${BOLD}Target settings for this new server:${RESET}"
  echo -e "    Hostname:   ${CYAN}${new_hostname}${RESET}"
  echo -e "    User:       ${CYAN}${new_user}${RESET} (PUID=${new_puid}, PGID=${new_pgid})"
  echo -e "    LAN IP:     ${CYAN}${new_ip}${RESET}"
  echo -e "    Docker dir: ${CYAN}${new_dockerdir}${RESET}"
  echo -e "    Media dir:  ${CYAN}${new_datadir}${RESET}  (downloads: ${new_downloadsdir})"
  echo ""

  if ! ans_prompt_yn "ROLLOUT_ACCEPT" "Roll out with these target settings?" "Y"; then
    ans_prompt_input "HOSTNAME" "Server nickname" "$new_hostname"
    new_hostname="${REPLY,,}"; new_hostname="${new_hostname//[^a-z0-9-]/-}"
    ans_prompt_input "SERVER_IP" "Server LAN IP" "$new_ip"
    new_ip="$REPLY"
    ans_prompt_input "DOCKERDIR" "Docker directory" "$new_dockerdir"
    new_dockerdir="$REPLY"
    ans_prompt_input "DATADIR" "Media/data directory" "$new_datadir"
    new_datadir="${REPLY%/}"
    ans_prompt_input "DOWNLOADSDIR" "Downloads directory" "${new_datadir}/downloads"
    new_downloadsdir="${REPLY%/}"
  fi

  validate_ip "$new_ip" || die "Invalid target server LAN IP: $new_ip"

  # Extract archive into target dockerdir (preserve service UIDs like Postgres UID 70 / Portainer UID 0)
  log_sub "Extracting backup into ${new_dockerdir}..."
  ensure_dir "$new_dockerdir"
  if [[ "$EUID" -ne 0 ]] && command -v sudo &>/dev/null; then
    (umask 077 && sudo tar --numeric-owner -xzf "$local_archive" -C "$new_dockerdir") \
      || die "Failed to extract backup archive into ${new_dockerdir}"
    sudo rm -f "${new_dockerdir}/backup-manifest.json"
    # Own Portless control files & Traefik config as the new Linux user
    sudo chown "${new_puid}:${new_pgid}" "$new_dockerdir" 2>/dev/null || true
    for _p in ".portless-state.json" ".env" "secrets" "appdata/traefik3"; do
      [[ -e "${new_dockerdir}/${_p}" ]] && sudo chown -R "${new_puid}:${new_pgid}" "${new_dockerdir}/${_p}" 2>/dev/null || true
    done
    # Remap user-owned appdata files if the new server's UID differs from the source server
    if [[ -d "${new_dockerdir}/appdata" && "$old_puid" =~ ^[0-9]+$ && "$old_puid" != "$new_puid" && "$old_puid" != "0" ]]; then
      log_sub "Remapping appdata ownership from UID ${old_puid} → ${new_puid}:${new_pgid}..."
      sudo find "${new_dockerdir}/appdata" -uid "$old_puid" -exec chown "${new_puid}:${new_pgid}" {} + 2>/dev/null || true
    fi
  else
    (umask 077 && tar -xzf "$local_archive" -C "$new_dockerdir" --no-same-owner) \
      || die "Failed to extract backup archive into ${new_dockerdir}"
    rm -f "${new_dockerdir}/backup-manifest.json"
  fi
  (( cleanup_archive == 1 )) && rm -rf "$(dirname "$local_archive")"

  # Enforce strict permissions on config & secrets
  chmod 600 "${new_dockerdir}/.portless-state.json" 2>/dev/null || true
  [[ -f "${new_dockerdir}/.env" ]] && chmod 600 "${new_dockerdir}/.env"
  [[ -d "${new_dockerdir}/secrets" ]] && chmod 600 "${new_dockerdir}/secrets/"* 2>/dev/null || true
  [[ -f "${new_dockerdir}/appdata/traefik3/acme/acme.json" ]] \
    && chmod 600 "${new_dockerdir}/appdata/traefik3/acme/acme.json"

  # Ensure Traefik acme.json exists (required when restoring an external stack)
  ensure_dir "${new_dockerdir}/appdata/traefik3/acme"
  if [[ ! -f "${new_dockerdir}/appdata/traefik3/acme/acme.json" ]]; then
    (umask 077 && : > "${new_dockerdir}/appdata/traefik3/acme/acme.json")
  fi
  chmod 600 "${new_dockerdir}/appdata/traefik3/acme/acme.json"

  # Normalize Audiobookshelf config path if external stack nested it in config/
  if [[ -f "${new_dockerdir}/appdata/audiobookshelf/config/absdatabase.sqlite" \
     && ! -f "${new_dockerdir}/appdata/audiobookshelf/absdatabase.sqlite" ]]; then
    log_sub "Normalizing Audiobookshelf config directory layout..."
    cp -a "${new_dockerdir}/appdata/audiobookshelf/config/." "${new_dockerdir}/appdata/audiobookshelf/" 2>/dev/null || true
  fi

  # Rename Traefik rules dir if hostname changed
  if [[ "$old_hostname" != "$new_hostname" \
     && -d "${new_dockerdir}/appdata/traefik3/rules/${old_hostname}" ]]; then
    ensure_dir "${new_dockerdir}/appdata/traefik3/rules"
    mv "${new_dockerdir}/appdata/traefik3/rules/${old_hostname}" \
       "${new_dockerdir}/appdata/traefik3/rules/${new_hostname}" 2>/dev/null || true
  fi

  # Restore captured /etc/fstab network shares (NFS/SMB) before updating .env paths
  _OPS_MOUNTS_RESTORED=0
  if [[ -f "${new_dockerdir}/host-mounts.fstab" ]]; then
    _ops_restore_host_mounts "$new_dockerdir" \
      "${new_dockerdir}/host-mounts.fstab" \
      "${new_dockerdir}/host-smb-creds" \
      "$no_mounts"
    sudo rm -rf "${new_dockerdir}/host-mounts.fstab" "${new_dockerdir}/host-smb-creds" 2>/dev/null || true
  fi

  # Reconnect state and rewrite host-specific fields
  state_init "$new_dockerdir"
  state_set "
    .hostname             = $(_jq_arg "$new_hostname") |
    .dockerdir            = $(_jq_arg "$new_dockerdir") |
    .server_ip            = $(_jq_arg "$new_ip") |
    .install.user         = $(_jq_arg "$new_user") |
    .install.puid         = ${new_puid} |
    .install.pgid         = ${new_pgid} |
    .install.timezone     = $(_jq_arg "$new_tz") |
    .install.datadir      = $(_jq_arg "$new_datadir") |
    .install.downloadsdir = $(_jq_arg "$new_downloadsdir") |
    .install.migration_done = true |
    .install.phases.phase1 = true |
    .install.phases.phase2 = true |
    .install.phases.phase3 = true |
    .install.phases.phase4 = true |
    .install.phases.phase5 = true
  "

  if (( no_tunnel == 1 )); then
    log_warn "Staging/safe mode (--no-tunnel): disabling remote tunnel & ACME token so production tunnels are never affected"
    state_set '
      .tunnel.method = "none" |
      .tunnel.pangolin.enabled = false |
      .tunnel.cloudflare.enabled = false |
      .traefik.access_mode = "local" |
      .traefik.crowdsec_enabled = false
    '
    old_tunnel="none"
  fi

  # Resolve per-library media paths: if captured network shares were mounted (or
  # exist on this host), preserve custom library mountpoints (e.g. /media/movies,
  # /media/tvshows, /media/audio/audiobooks) instead of resetting them to $new_datadir/*.
  local mp_movies mp_tv mp_music mp_books mp_audiobooks mp_comics
  mp_movies=$(state_get '.install.media_paths.movies // empty')
  mp_tv=$(state_get '.install.media_paths.tv // empty')
  mp_music=$(state_get '.install.media_paths.music // empty')
  mp_books=$(state_get '.install.media_paths.books // empty')
  mp_audiobooks=$(state_get '.install.media_paths.audiobooks // empty')
  mp_comics=$(state_get '.install.media_paths.comics // empty')

  if (( _OPS_MOUNTS_RESTORED == 1 )); then
    [[ -n "$mp_movies"     && -d "$mp_movies"     ]] || mp_movies="${new_datadir}/movies"
    [[ -n "$mp_tv"         && -d "$mp_tv"         ]] || mp_tv="${new_datadir}/tv"
    [[ -n "$mp_music"      && -d "$mp_music"      ]] || mp_music="${new_datadir}/music"
    [[ -n "$mp_books"      && -d "$mp_books"      ]] || mp_books="${new_datadir}/books"
    [[ -n "$mp_audiobooks" && -d "$mp_audiobooks" ]] || mp_audiobooks="${new_datadir}/audiobooks"
    [[ -n "$mp_comics"     && -d "$mp_comics"     ]] || mp_comics="${new_datadir}/comics"
  else
    mp_movies="${new_datadir}/movies"
    mp_tv="${new_datadir}/tv"
    mp_music="${new_datadir}/music"
    mp_books="${new_datadir}/books"
    mp_audiobooks="${new_datadir}/audiobooks"
    mp_comics="${new_datadir}/comics"
  fi

  # Update host-specific variables in .env while preserving every secret & API key
  local env_file="${new_dockerdir}/.env"
  local tmp_env_tmpl
  tmp_env_tmpl=$(umask 077 && mktemp)
  render_template "${_PORTLESS_ROOT}/templates/env.template" "$tmp_env_tmpl" \
    "GENERATED_DATE=$(date '+%Y-%m-%d %H:%M:%S')" \
    "HOSTNAME=${new_hostname}" "PUID=${new_puid}" "PGID=${new_pgid}" \
    "TIMEZONE=${new_tz}" "LINUX_USER=${new_user}" "DOCKERDIR=${new_dockerdir}" \
    "DOMAINNAME_1=${old_domain}" "SERVER_LAN_IP=${new_ip}" "CF_EMAIL=" \
    "DOWNLOADSDIR=${new_downloadsdir}" "DATADIR=${new_datadir}" \
    "MOVIES_DIR=${mp_movies}" "TV_DIR=${mp_tv}" \
    "MUSIC_DIR=${mp_music}" "BOOKS_DIR=${mp_books}" \
    "AUDIOBOOKS_DIR=${mp_audiobooks}" "COMICS_DIR=${mp_comics}" \
    "NEWT_ID=$(state_get '.tunnel.pangolin.newt_id')" \
    "NEWT_SECRET=$(state_get '.tunnel.pangolin.newt_secret')" \
    "PANGOLIN_HOST=$(state_get '.tunnel.pangolin.vps_host')" \
    "PANGOLIN_SITE_ID=$(state_get '.tunnel.pangolin.site_id // 0')"

  if [[ ! -f "$env_file" ]]; then
    log_warn ".env missing from backup — using freshly rendered template"
    mv "$tmp_env_tmpl" "$env_file"
    chmod 600 "$env_file"
  else
    # Backfill any Portless defaults missing from an older or external .env
    # without touching ANY existing secret, API key, or custom setting.
    # First, harvest existing *arr API keys from restored config.xml files so
    # secrets_ensure_env never overrides a real app's key with a fresh random one.
    local _arr _arr_var _xml_key
    for _arr in sonarr radarr lidarr prowlarr; do
      _arr_var="${_arr^^}_API_KEY"
      if ! grep -q "^${_arr_var}=" "$env_file" 2>/dev/null \
         && [[ -f "${new_dockerdir}/appdata/${_arr}/config.xml" ]]; then
        _xml_key=$(awk -F'[<>]' '/<ApiKey>/{print $3; exit}' "${new_dockerdir}/appdata/${_arr}/config.xml" 2>/dev/null || true)
        if [[ -n "$_xml_key" ]]; then
          printf '%s=%s\n' "$_arr_var" "$_xml_key" >> "$env_file"
        fi
      fi
    done

    local _line _k
    while IFS= read -r _line; do
      [[ "$_line" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
      _k="${BASH_REMATCH[1]}"
      if ! grep -q "^${_k}=" "$env_file" 2>/dev/null; then
        printf '%s\n' "$_line" >> "$env_file"
      fi
    done < "$tmp_env_tmpl"
    rm -f "$tmp_env_tmpl"

    env_set_var "$env_file" HOSTNAME "$new_hostname"
    env_set_var "$env_file" PRIMARY_USERNAME "$new_user"
    env_set_var "$env_file" USERDIR "/home/${new_user}"
    env_set_var "$env_file" DOCKERDIR "$new_dockerdir"
    env_set_var "$env_file" PUID "$new_puid"
    env_set_var "$env_file" PGID "$new_pgid"
    env_set_var "$env_file" TZ "$new_tz"
    env_set_var "$env_file" SERVER_LAN_IP "$new_ip"
    env_set_var "$env_file" DATADIR "$new_datadir"
    env_set_var "$env_file" DOWNLOADSDIR "$new_downloadsdir"
    env_set_var "$env_file" MOVIES_DIR "$mp_movies"
    env_set_var "$env_file" TV_DIR "$mp_tv"
    env_set_var "$env_file" MUSIC_DIR "$mp_music"
    env_set_var "$env_file" BOOKS_DIR "$mp_books"
    env_set_var "$env_file" AUDIOBOOKS_DIR "$mp_audiobooks"
    env_set_var "$env_file" COMICS_DIR "$mp_comics"
    env_set_var "$env_file" PLEX_SERVER_NAME "$new_hostname"
    # If LAN_BIND_IP was pinned to the old server's IP, update it to the new server's IP
    local cur_lan_bind
    cur_lan_bind=$(env_get_var "$env_file" LAN_BIND_IP)
    if [[ -n "$old_ip" && "$cur_lan_bind" == "$old_ip" ]]; then
      env_set_var "$env_file" LAN_BIND_IP "$new_ip"
    fi
    chmod 600 "$env_file"
  fi

  # Ensure data directory / mounts exist on the new host
  if setup_data_dir "$new_datadir" "$new_user" "$new_dockerdir"; then
    local subdir
    for subdir in movies tv music books audiobooks comics downloads \
                  usenet/incomplete usenet/complete \
                  torrents/incomplete torrents/complete; do
      local full_path="${new_datadir}/${subdir}"
      if [[ ! -d "$full_path" ]]; then
        sudo mkdir -p "$full_path" || true
        sudo chown "${new_user}:${new_user}" "$full_path" 2>/dev/null || true
      fi
    done
  fi

  # Ensure placeholder Docker secret files exist so compose never complains
  ensure_dir "${new_dockerdir}/secrets"
  local sf
  for sf in cf_dns_api_token basic_auth_credentials tinyauth_secret plex_claim; do
    if [[ ! -f "${new_dockerdir}/secrets/${sf}" ]]; then
      (umask 077 && : > "${new_dockerdir}/secrets/${sf}")
    fi
  done
  if (( no_tunnel == 1 )); then
    (umask 077 && : > "${new_dockerdir}/secrets/cf_dns_api_token")
  fi
  chmod 600 "${new_dockerdir}/secrets/"* 2>/dev/null || true

  # Ensure Docker networks
  ensure_docker_network "socket_proxy" "192.168.91.0/24"
  ensure_docker_network "t3_proxy" "192.168.90.0/24"

  # Regenerate Traefik chains, rules, and compose file for this host
  traefik_scaffold_chains "$new_hostname" "$new_dockerdir"
  traefik_regen_all

  local compose_file="${new_dockerdir}/docker-compose-${new_hostname}.yml"
  _ops_regen_compose_for_rollout "$new_dockerdir" "$new_hostname" "$compose_file"

  # Pull latest images, bring everything online, re-verify wiring & run doctor
  if ans_prompt_yn "START_STACK" "Pull latest images and bring the rolled-out stack online now?" "Y"; then
    log_sub "Pulling latest container images..."
    docker compose --env-file "$env_file" -f "$compose_file" pull --ignore-pull-failures 2>&1 | tee -a "${LOG_FILE}" || true

    log_sub "Starting containers..."
    docker compose --env-file "$env_file" -f "$compose_file" up -d --remove-orphans 2>&1 | tee -a "${LOG_FILE}" \
      || die "docker compose up failed — check ${LOG_FILE}"

    wire_wait_for_stack "$compose_file" "$env_file" 30

    if [[ "${INSTALL_AUTO_WIRE:-Y}" =~ ^[Yy]$ ]]; then
      wire_media_stack "$new_dockerdir" || log_warn "Auto-wiring finished with warnings — re-run: ./manage.sh wire"
    fi

    ops_doctor "$new_dockerdir" || true
  fi

  # Cutover reminder for tunnels
  if [[ "$old_tunnel" == "pangolin" || "$old_tunnel" == "cloudflare" ]]; then
    echo ""
    log_warn "Tunnel cutover reminder (${old_tunnel}):"
    log_warn "  Stop the old server's tunnel container so both hosts don't compete for the same tunnel!"
  elif (( no_tunnel == 1 )) && [[ "$orig_tunnel" == "pangolin" || "$orig_tunnel" == "cloudflare" ]]; then
    echo ""
    log_info "Tunnel (${orig_tunnel}) was paused by --no-tunnel (credentials preserved in state & .env)."
    log_info "When ready to cut over: stop the old server's tunnel, then re-run without --no-tunnel or run: ./manage.sh tunnel setup"
  fi

  log_ok "Server rollout from backup complete!"
  state_summary
}

# _ops_regen_compose_for_rollout <dockerdir> <hostname> <compose_file>
_ops_regen_compose_for_rollout() {
  local dockerdir="$1" hostname="$2" compose_file="$3"
  local access_mode auth_system crowdsec_enabled
  access_mode=$(state_get '.traefik.access_mode // "hybrid"')
  auth_system=$(traefik_auth_system)
  crowdsec_enabled=$(state_get '.traefik.crowdsec_enabled // "false"')

  cat > "$compose_file" <<EOF
# docker-compose-${hostname}.yml
# Rolled out from backup by portless on $(date)
# Manage with: ./manage.sh

name: ${hostname}

networks:
  default:
    driver: bridge
  socket_proxy:
    name: socket_proxy
    external: true
  t3_proxy:
    name: t3_proxy
    external: true
  socket_proxy_rw:   # private network for watchtower's write-capable socket proxy
    internal: true
$(compose_named_volumes_block)

secrets:
  basic_auth_credentials:
    file: \${DOCKERDIR}/secrets/basic_auth_credentials
  cf_dns_api_token:
    file: \${DOCKERDIR}/secrets/cf_dns_api_token
  tinyauth_secret:
    file: \${DOCKERDIR}/secrets/tinyauth_secret
  plex_claim:
    file: \${DOCKERDIR}/secrets/plex_claim

services:
EOF

  traefik_write_compose_service "$compose_file" "$access_mode" "$auth_system"
  [[ "$crowdsec_enabled" == "true" ]] && crowdsec_write_compose_service "$compose_file"
  [[ "$auth_system" == "tinyauth" ]]  && tinyauth_write_compose_service "$compose_file" "$access_mode"

  local apps app src
  local -a snippets=()
  apps=$(app_list_installed)
  while IFS= read -r app; do
    [[ -n "$app" ]] || continue
    ensure_dir "${dockerdir}/appdata/${app}"
    if src=$(compose_app_snippet_path "$app" "$hostname"); then
      compose_append_app_snippet "$compose_file" "$app" "$hostname"
      snippets+=("$src")
    fi
  done <<< "$apps"
  if (( ${#snippets[@]} > 0 )); then
    secrets_ensure_env "${dockerdir}/.env" "${snippets[@]}"
  fi

  local tunnel_method
  tunnel_method=$(state_get '.tunnel.method // "none"')
  case "$tunnel_method" in
    pangolin)
      local newt_id newt_secret newt_endpoint pangolin_domain pangolin_host newt_net_mode
      newt_id=$(state_get '.tunnel.pangolin.newt_id')
      newt_secret=$(state_get '.tunnel.pangolin.newt_secret')
      pangolin_domain=$(state_get '.tunnel.pangolin.domain')
      pangolin_host=$(state_get '.tunnel.pangolin.vps_host')
      newt_net_mode=$(state_get '.tunnel.pangolin.newt_network_mode // "bridge"')
      newt_endpoint="${pangolin_domain:-$pangolin_host}"
      if [[ -n "$newt_id" && -n "$newt_secret" ]]; then
        pangolin_setup_newt "$newt_id" "$newt_secret" "$newt_endpoint" "$compose_file" "$newt_net_mode"
      fi
      ;;
    cloudflare)
      local cf_token
      cf_token=$(state_get '.tunnel.cloudflare.tunnel_token')
      [[ -n "$cf_token" ]] && cf_setup_cloudflared "$cf_token" "$compose_file"
      ;;
    tailscale)
      tailscale_setup_compose "$compose_file"
      tailscale_write_env "${dockerdir}/.env"
      ;;
    headscale)
      headscale_setup_compose "$compose_file"
      ;;
    netbird)
      netbird_setup_compose "$compose_file"
      netbird_write_env "${dockerdir}/.env"
      ;;
  esac

  log_ok "Generated compose file for rollout: ${compose_file}"
}
