#!/usr/bin/env bash
# lib/wire.sh — Bring stack online, verify container health, and auto-connect
# the media stack together (SABnzbd, qBittorrent, Sonarr, Radarr, Lidarr,
# Prowlarr, Bazarr, Seerr, Homepage).
#
# All wiring operations are idempotent: they check existing config before
# adding anything and never overwrite user-configured entries. Safe to run
# automatically at the end of install.sh AND on demand via `./manage.sh wire`.

# shellcheck source=lib/common.sh
[[ -n "${PORTLESS_COMMON_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=lib/docker.sh
[[ -n "${PORTLESS_DOCKER_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/docker.sh"
# shellcheck source=lib/state.sh
[[ -n "${PORTLESS_STATE_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/state.sh"
# shellcheck disable=SC2034
PORTLESS_WIRE_LOADED=1

# ─── Internal helpers ─────────────────────────────────────────────────────────

# _wire_container_ip <container_name> — first IPv4 address of a running container
# Apps are not published on host ports by default (0.8.14+), so talking to the
# container's bridge IP directly from the Linux host works regardless of lan-ports.
_wire_container_ip() {
  local container="$1"
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$container" 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/){print $i; exit}}'
}

# _wire_app_ip <app> — resolves companion container (e.g. qbittorrent-vpn → gluetun)
_wire_app_ip() {
  local app="$1" host
  host=$(app_upstream_host "$app" 2>/dev/null || echo "$app")
  _wire_container_ip "$host"
}

# _wire_wait_http <url> [api_key_header] [timeout_secs]
# Polls an HTTP endpoint until it returns 2xx (returns 0) or times out (returns 1).
_wire_wait_http() {
  local url="$1"
  local header="${2:-}"
  local timeout="${3:-45}"
  local elapsed=0
  local -a args=(-sf --max-time 3)
  [[ -n "$header" ]] && args+=(-H "$header")

  while (( elapsed < timeout )); do
    if curl "${args[@]}" "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done
  return 1
}

# _wire_wait_file <path> [timeout_secs]
_wire_wait_file() {
  local path="$1"
  local timeout="${2:-30}"
  local elapsed=0
  while (( elapsed < timeout )); do
    [[ -s "$path" ]] && return 0
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done
  return 1
}

# _wire_arr_api <method> <base_url> <api_key> <endpoint> [json_body]
_wire_arr_api() {
  local method="$1" base_url="$2" api_key="$3" endpoint="$4" body="${5:-}"
  local -a args=(-sf --max-time 10 -X "$method" -H "X-Api-Key: ${api_key}" -H "Content-Type: application/json")
  [[ -n "$body" ]] && args+=(-d "$body")
  curl "${args[@]}" "${base_url}${endpoint}" 2>/dev/null
}

# ─── Stack bring-up & readiness verification ──────────────────────────────────

# wire_wait_for_stack <compose_file> <env_file> [timeout_secs]
# Waits briefly for containers to stabilize and prints a per-container status table.
wire_wait_for_stack() {
  local compose_file="$1"
  local env_file="$2"
  local timeout="${3:-30}"

  log_step "Verifying Containers Are Online"

  local -a services=()
  mapfile -t services < <(docker compose --env-file "$env_file" -f "$compose_file" ps --services 2>/dev/null || true)
  if (( ${#services[@]} == 0 )); then
    log_warn "No containers reported by docker compose ps"
    return 0
  fi

  # Give freshly started containers a brief settle window so crash-loops surface
  local elapsed=0
  while (( elapsed < timeout )); do
    local not_ready=0 svc cname status
    for svc in "${services[@]}"; do
      [[ -n "$svc" ]] || continue
      cname=$(docker compose --env-file "$env_file" -f "$compose_file" ps -q "$svc" 2>/dev/null | head -1)
      if [[ -z "$cname" ]]; then
        not_ready=$(( not_ready + 1 ))
        continue
      fi
      status=$(docker inspect -f '{{.State.Status}}' "$cname" 2>/dev/null || echo "unknown")
      if [[ "$status" != "running" ]]; then
        not_ready=$(( not_ready + 1 ))
      fi
    done
    (( not_ready == 0 )) && break
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done

  local ok_count=0 fail_count=0 svc cname status health
  printf "  %-22s %-14s %-14s\n" "SERVICE" "STATE" "HEALTH"
  printf "  %-22s %-14s %-14s\n" "-------" "-----" "------"
  for svc in "${services[@]}"; do
    [[ -n "$svc" ]] || continue
    cname=$(docker compose --env-file "$env_file" -f "$compose_file" ps -q "$svc" 2>/dev/null | head -1)
    if [[ -z "$cname" ]]; then
      printf "  ${RED}✗${RESET} %-20s %-14s %-14s\n" "$svc" "not started" "-"
      fail_count=$(( fail_count + 1 ))
      continue
    fi
    status=$(docker inspect -f '{{.State.Status}}' "$cname" 2>/dev/null || echo "unknown")
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}—{{end}}' "$cname" 2>/dev/null || echo "—")
    if [[ "$status" == "running" ]]; then
      printf "  ${GREEN}✓${RESET} %-20s %-14s %-14s\n" "$svc" "$status" "$health"
      ok_count=$(( ok_count + 1 ))
    else
      printf "  ${RED}✗${RESET} %-20s %-14s %-14s\n" "$svc" "$status" "$health"
      fail_count=$(( fail_count + 1 ))
    fi
  done
  echo ""

  if (( fail_count > 0 )); then
    log_warn "${ok_count} running, ${fail_count} need attention — inspect with: ./manage.sh logs <service>"
  else
    log_ok "All ${ok_count} service(s) are running"
  fi
}

# ─── Per-app wiring helpers ───────────────────────────────────────────────────

# _wire_sabnzbd <dockerdir> <env_file>
# Extracts SABnzbd API key to .env, configures host_whitelist + download dirs.
# Stops SABnzbd before editing sabnzbd.ini because SABnzbd flushes its in-memory
# config to disk on SIGTERM, which otherwise overwrites edits made while running.
_wire_sabnzbd() {
  local dockerdir="$1" env_file="$2"
  app_is_installed "sabnzbd" || return 0
  container_running "sabnzbd" || { log_warn "sabnzbd is not running — skipping SABnzbd wiring"; return 0; }

  local ip
  ip=$(_wire_container_ip "sabnzbd")
  [[ -n "$ip" ]] || return 0

  log_sub "Waiting for SABnzbd to finish initial boot..."
  _wire_wait_http "http://${ip}:8080/api?mode=version" "" 35 || true

  local ini="${dockerdir}/appdata/sabnzbd/sabnzbd.ini"
  if ! _wire_wait_file "$ini" 20; then
    log_warn "SABnzbd did not create sabnzbd.ini in time — re-run ./manage.sh wire shortly"
    return 0
  fi

  local domain server_ip sub fqdn need_edit=0
  domain=$(state_get '.domain')
  server_ip=$(state_get '.server_ip')
  sub=$(state_get '.apps["sabnzbd"].subdomain // "sabnzbd"')
  fqdn="${sub}.${domain}"

  local cur_wl new_wl entry
  cur_wl=$(awk -F'=[[:space:]]*' '/^host_whitelist[[:space:]]*=/ { print $2; exit }' "$ini")
  cur_wl="${cur_wl%,}"
  cur_wl="${cur_wl%, }"
  new_wl="$cur_wl"
  for entry in "sabnzbd" "$fqdn" "$server_ip"; do
    [[ -n "$entry" ]] || continue
    if [[ ",${new_wl// /}," != *",${entry},"* ]]; then
      new_wl="${new_wl:+${new_wl}, }${entry}"
      need_edit=1
    fi
  done

  if grep -qE '^download_dir[[:space:]]*=[[:space:]]*Downloads/incomplete[[:space:]]*$' "$ini" 2>/dev/null; then
    need_edit=1
  fi
  if grep -qE '^complete_dir[[:space:]]*=[[:space:]]*Downloads/complete[[:space:]]*$' "$ini" 2>/dev/null; then
    need_edit=1
  fi

  if (( need_edit == 1 )); then
    log_sub "Applying SABnzbd host whitelist & download folders..."
    docker stop sabnzbd >> "${LOG_FILE}" 2>&1 || true

    # Re-read whitelist after graceful stop flushed any first-boot defaults
    cur_wl=$(awk -F'=[[:space:]]*' '/^host_whitelist[[:space:]]*=/ { print $2; exit }' "$ini")
    cur_wl="${cur_wl%,}"
    cur_wl="${cur_wl%, }"
    new_wl="$cur_wl"
    for entry in "sabnzbd" "$fqdn" "$server_ip"; do
      [[ -n "$entry" ]] || continue
      if [[ ",${new_wl// /}," != *",${entry},"* ]]; then
        new_wl="${new_wl:+${new_wl}, }${entry}"
      fi
    done

    local tmp
    tmp=$(mktemp)
    awk -v wl="$new_wl" '
      /^host_whitelist[[:space:]]*=/ { print "host_whitelist = " wl; found=1; next }
      { print }
      END { if (!found) print "host_whitelist = " wl }
    ' "$ini" > "$tmp" && cat "$tmp" > "$ini"
    rm -f "$tmp"

    sed -i 's|^download_dir[[:space:]]*=[[:space:]]*Downloads/incomplete[[:space:]]*$|download_dir = /data/downloads/usenet/incomplete|' "$ini"
    sed -i 's|^complete_dir[[:space:]]*=[[:space:]]*Downloads/complete[[:space:]]*$|complete_dir = /data/downloads/usenet/complete|' "$ini"

    docker start sabnzbd >> "${LOG_FILE}" 2>&1 || true
    sleep 2
    ip=$(_wire_container_ip "sabnzbd")
    [[ -n "$ip" ]] && _wire_wait_http "http://${ip}:8080/api?mode=version" "" 35 || true
    WIRED_ITEMS+=("SABnzbd: host_whitelist (${fqdn}, sabnzbd) + /data/downloads/usenet paths + API key synced")
  else
    WIRED_ITEMS+=("SABnzbd: API key synced")
  fi

  # Read the final persisted API key after SABnzbd is up
  local api_key
  api_key=$(awk -F'=[[:space:]]*' '/^api_key[[:space:]]*=/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$ini")
  if [[ -n "$api_key" ]]; then
    env_set_var "$env_file" SABNZBD_API_KEY "$api_key"
    WIRE_SABNZBD_API_KEY="$api_key"
    log_ok "SABnzbd API key synced to .env"

    # Pre-create categories (tv, movies, music, prowlarr) in SABnzbd so
    # Sonarr/Radarr/Lidarr/Prowlarr pass their category validation check.
    ip=$(_wire_container_ip "sabnzbd")
    if [[ -n "$ip" ]]; then
      local cat_name
      for cat_name in tv movies music prowlarr; do
        curl -sf --max-time 5 -H "Host: sabnzbd:8080" \
          "http://${ip}:8080/api?mode=set_config&section=categories&keyword=${cat_name}&name=${cat_name}&dir=${cat_name}&apikey=${api_key}&output=json" \
          >/dev/null 2>&1 || true
      done
    fi
  fi
}

# _wire_qbit_arr_whitelist <qbit_host>
# Prints a comma-separated list of /32 IPs for running *arr / companion API
# clients sharing a Docker network with <qbit_host>, explicitly excluding
# Traefik. Never falls back to RFC1918 or the full bridge CIDR (Traefik also
# joins the stack's default network and would otherwise bypass WebUI auth).
_wire_qbit_arr_whitelist() {
  local qbit_host="$1"
  local -a qbit_nets=()
  mapfile -t qbit_nets < <(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "$qbit_host" 2>/dev/null || true)
  (( ${#qbit_nets[@]} > 0 )) || return 0

  local -A traefik_ips=()
  local tip
  while IFS= read -r tip; do
    [[ "$tip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && traefik_ips["$tip"]=1
  done < <(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{"\n"}}{{end}}' traefik 2>/dev/null || true)

  local -a candidates=(sonarr radarr lidarr prowlarr readarr whisparr mylar3 cleanuparr holyarrs huntarr cross-seed autobrr)
  local -a cidrs=()
  local -A seen=()
  local c net ip
  for c in "${candidates[@]}"; do
    container_running "$c" || continue
    for net in "${qbit_nets[@]}"; do
      [[ -n "$net" ]] || continue
      ip=$(docker inspect -f "{{with index .NetworkSettings.Networks \"${net}\"}}{{.IPAddress}}{{end}}" "$c" 2>/dev/null || true)
      if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && -z "${traefik_ips[$ip]:-}" && -z "${seen[$ip]:-}" ]]; then
        seen["$ip"]=1
        cidrs+=("${ip}/32")
      fi
    done
  done

  if (( ${#cidrs[@]} > 0 )); then
    local out="" item
    for item in "${cidrs[@]}"; do
      out+="${out:+, }${item}"
    done
    printf '%s' "$out"
  fi
}

# _wire_qbittorrent <dockerdir>
# Whitelists only the specific running *arr container /32 IPs (never RFC1918
# or Traefik) + sets /data/downloads/torrents paths for *arr integration.
# Stops qBittorrent before editing qBittorrent.conf so shutdown flush doesn't overwrite edits.
_wire_qbittorrent() {
  local dockerdir="$1"
  local qbit_app="" qbit_host=""
  if app_is_installed "qbittorrent-vpn"; then
    qbit_app="qbittorrent-vpn"
    qbit_host="gluetun"
  elif app_is_installed "qbittorrent"; then
    qbit_app="qbittorrent"
    qbit_host="qbittorrent"
  else
    return 0
  fi

  container_running "$qbit_app" || { log_warn "${qbit_app} is not running — skipping qBittorrent wiring"; return 0; }
  WIRE_QBIT_HOST="$qbit_host"

  local conf="${dockerdir}/appdata/${qbit_app}/qBittorrent/qBittorrent.conf"
  if ! _wire_wait_file "$conf" 25; then
    log_warn "${qbit_app}: qBittorrent.conf not ready yet — re-run ./manage.sh wire later"
    return 0
  fi

  local whitelist desired_enabled cur_enabled cur_list
  whitelist=$(_wire_qbit_arr_whitelist "$qbit_host")
  if [[ -n "$whitelist" ]]; then
    desired_enabled="true"
  else
    desired_enabled="false"
  fi

  cur_enabled=$(grep -m1 '^WebUI\\AuthSubnetWhitelistEnabled=' "$conf" 2>/dev/null | cut -d= -f2- || true)
  cur_list=$(grep -m1 '^WebUI\\AuthSubnetWhitelist=' "$conf" 2>/dev/null | cut -d= -f2- || true)

  local need_auth_edit=0 need_save_edit=0
  if [[ "$desired_enabled" == "true" ]]; then
    if [[ "$cur_enabled" != "true" || "$cur_list" != "$whitelist" ]]; then
      need_auth_edit=1
    fi
  else
    log_warn "${qbit_app}: no running *arr containers found on shared Docker network — skipping WebUI auth whitelist (re-run ./manage.sh wire once started)"
    if [[ "$cur_enabled" == "true" && ( "$cur_list" == *"172.16.0.0/12"* || "$cur_list" == *"192.168.0.0/16"* || "$cur_list" == *"10.0.0.0/8"* || "$cur_list" == *"0.0.0.0/0"* ) ]]; then
      need_auth_edit=1
    fi
  fi
  if grep -qE '^Downloads\\SavePath=/downloads/?$' "$conf" 2>/dev/null; then
    need_save_edit=1
  fi

  if (( need_auth_edit == 1 || need_save_edit == 1 )); then
    docker stop "$qbit_app" >> "${LOG_FILE}" 2>&1 || true
    if (( need_auth_edit == 1 )); then
      local tmp_conf tmp_conf2 line inserted=0
      tmp_conf=$(mktemp)
      grep -vE '^WebUI\\AuthSubnetWhitelist(Enabled)?=' "$conf" > "$tmp_conf" 2>/dev/null || true
      if grep -qxF '[Preferences]' "$tmp_conf" 2>/dev/null; then
        tmp_conf2=$(mktemp)
        while IFS= read -r line || [[ -n "$line" ]]; do
          printf '%s\n' "$line" >> "$tmp_conf2"
          if (( inserted == 0 )) && [[ "$line" == "[Preferences]" ]]; then
            printf 'WebUI\\AuthSubnetWhitelistEnabled=%s\n' "$desired_enabled" >> "$tmp_conf2"
            [[ -n "$whitelist" ]] && printf 'WebUI\\AuthSubnetWhitelist=%s\n' "$whitelist" >> "$tmp_conf2"
            inserted=1
          fi
        done < "$tmp_conf"
        mv "$tmp_conf2" "$tmp_conf"
      else
        {
          printf '\n[Preferences]\n'
          printf 'WebUI\\AuthSubnetWhitelistEnabled=%s\n' "$desired_enabled"
          [[ -n "$whitelist" ]] && printf 'WebUI\\AuthSubnetWhitelist=%s\n' "$whitelist"
        } >> "$tmp_conf"
      fi
      cat "$tmp_conf" > "$conf"
      rm -f "$tmp_conf"

      local verify_ok=1
      grep -qxF "WebUI\\AuthSubnetWhitelistEnabled=${desired_enabled}" "$conf" 2>/dev/null || verify_ok=0
      if [[ "$desired_enabled" == "true" ]]; then
        grep -qxF "WebUI\\AuthSubnetWhitelist=${whitelist}" "$conf" 2>/dev/null || verify_ok=0
      fi
      if (( verify_ok == 0 )); then
        log_warn "${qbit_app}: failed to verify WebUI auth whitelist in ${conf}"
      elif [[ "$desired_enabled" == "true" ]]; then
        WIRED_ITEMS+=("${qbit_app}: WebUI auth whitelist set to *arr container IP(s): ${whitelist}")
      else
        WIRED_ITEMS+=("${qbit_app}: removed broad RFC1918 WebUI auth whitelist (auth required)")
      fi
    fi
    if (( need_save_edit == 1 )); then
      sed -i -E 's|^Downloads\\SavePath=/downloads/?$|Downloads\\SavePath=/data/downloads/torrents/complete|' "$conf"
    fi
    docker start "$qbit_app" >> "${LOG_FILE}" 2>&1 || true
    sleep 3
  fi
}

# _wire_arr_app <app> <api_ver> <port> <api_key> <root_path> <sab_cat_field> <sab_cat_val> <qbit_cat_field> <qbit_cat_val>
_wire_arr_app() {
  local app="$1" api_ver="$2" port="$3" api_key="$4" root_path="$5"
  local sab_cat_field="$6" sab_cat_val="$7" qbit_cat_field="$8" qbit_cat_val="$9"

  app_is_installed "$app" || return 0
  [[ -n "$api_key" && "$api_key" != "CHANGE_ME" ]] || return 0
  container_running "$app" || { log_warn "${app} is not running — skipping"; return 0; }

  local ip base_url
  ip=$(_wire_container_ip "$app")
  [[ -n "$ip" ]] || { log_warn "${app}: could not resolve container IP — skipping"; return 0; }
  base_url="http://${ip}:${port}"

  log_sub "Waiting for ${app} API..."
  if ! _wire_wait_http "${base_url}/api/${api_ver}/system/status" "X-Api-Key: ${api_key}" 45; then
    log_warn "${app} API not ready yet — re-run ./manage.sh wire once it finishes starting"
    return 0
  fi

  # 1. Root folder
  local existing_roots
  existing_roots=$(_wire_arr_api GET "$base_url" "$api_key" "/api/${api_ver}/rootfolder" || echo "[]")
  if ! echo "$existing_roots" | jq -e --arg p "$root_path" '.[] | select(.path == $p)' >/dev/null 2>&1; then
    local rf_body
    if [[ "$app" == "lidarr" ]]; then
      local qp_id mp_id
      qp_id=$(_wire_arr_api GET "$base_url" "$api_key" "/api/v1/qualityprofile" | jq -r '.[0].id // 1' 2>/dev/null || echo 1)
      mp_id=$(_wire_arr_api GET "$base_url" "$api_key" "/api/v1/metadataprofile" | jq -r '.[0].id // 1' 2>/dev/null || echo 1)
      rf_body=$(jq -n --arg p "$root_path" --argjson qp "$qp_id" --argjson mp "$mp_id" \
        '{name:"Music", path:$p, defaultQualityProfileId:$qp, defaultMetadataProfileId:$mp, defaultMonitorOption:"all"}')
    else
      rf_body=$(jq -n --arg p "$root_path" '{path:$p}')
    fi
    if _wire_arr_api POST "$base_url" "$api_key" "/api/${api_ver}/rootfolder" "$rf_body" >/dev/null; then
      log_ok "${app}: root folder set → ${root_path}"
      WIRED_ITEMS+=("${app}: root folder ${root_path}")
    else
      log_warn "${app}: could not add root folder ${root_path} (check folder permissions)"
    fi
  fi

  # 2. Download clients
  local existing_dcs
  existing_dcs=$(_wire_arr_api GET "$base_url" "$api_key" "/api/${api_ver}/downloadclient" || echo "[]")

  # 2a. SABnzbd
  if [[ -n "${WIRE_SABNZBD_API_KEY:-}" ]]; then
    if ! echo "$existing_dcs" | jq -e '.[] | select(.implementation == "Sabnzbd")' >/dev/null 2>&1; then
      local sab_body
      sab_body=$(jq -n \
        --arg key "$WIRE_SABNZBD_API_KEY" \
        --arg cat_field "$sab_cat_field" \
        --arg cat_val "$sab_cat_val" \
        '{
          enable: true,
          protocol: "usenet",
          priority: 1,
          removeCompletedDownloads: true,
          removeFailedDownloads: true,
          name: "SABnzbd",
          implementation: "Sabnzbd",
          configContract: "SabnzbdSettings",
          fields: [
            {name: "host", value: "sabnzbd"},
            {name: "port", value: 8080},
            {name: "useSsl", value: false},
            {name: "urlBase", value: ""},
            {name: "apiKey", value: $key},
            {name: $cat_field, value: $cat_val}
          ]
        }')
      if _wire_arr_api POST "$base_url" "$api_key" "/api/${api_ver}/downloadclient" "$sab_body" >/dev/null; then
        log_ok "${app}: connected SABnzbd (category: ${sab_cat_val})"
        WIRED_ITEMS+=("${app} → SABnzbd (${sab_cat_val})")
      else
        log_warn "${app}: could not auto-add SABnzbd download client"
      fi
    fi
  fi

  # 2b. qBittorrent / qBittorrent-VPN
  if [[ -n "${WIRE_QBIT_HOST:-}" ]]; then
    if ! echo "$existing_dcs" | jq -e '.[] | select(.implementation == "QBittorrent")' >/dev/null 2>&1; then
      local qbit_body
      qbit_body=$(jq -n \
        --arg host "$WIRE_QBIT_HOST" \
        --arg cat_field "$qbit_cat_field" \
        --arg cat_val "$qbit_cat_val" \
        '{
          enable: true,
          protocol: "torrent",
          priority: 1,
          removeCompletedDownloads: true,
          removeFailedDownloads: true,
          name: "qBittorrent",
          implementation: "QBittorrent",
          configContract: "QBittorrentSettings",
          fields: [
            {name: "host", value: $host},
            {name: "port", value: 8080},
            {name: "useSsl", value: false},
            {name: "urlBase", value: ""},
            {name: "username", value: ""},
            {name: "password", value: ""},
            {name: $cat_field, value: $cat_val}
          ]
        }')
      if _wire_arr_api POST "$base_url" "$api_key" "/api/${api_ver}/downloadclient" "$qbit_body" >/dev/null; then
        log_ok "${app}: connected qBittorrent (${WIRE_QBIT_HOST}:8080)"
        WIRED_ITEMS+=("${app} → qBittorrent (${qbit_cat_val})")
      else
        log_warn "${app}: could not auto-add qBittorrent (verify qBittorrent WebUI auth/subnet whitelist)"
      fi
    fi
  fi
}

# _wire_prowlarr <env_file>
# Connects Prowlarr to Sonarr, Radarr, Lidarr (fullSync) and SABnzbd.
_wire_prowlarr() {
  local env_file="$1"
  app_is_installed "prowlarr" || return 0
  container_running "prowlarr" || { log_warn "prowlarr is not running — skipping Prowlarr wiring"; return 0; }

  local prowlarr_key
  prowlarr_key=$(env_get_var "$env_file" PROWLARR_API_KEY)
  [[ -n "$prowlarr_key" && "$prowlarr_key" != "CHANGE_ME" ]] || return 0

  local ip base_url
  ip=$(_wire_container_ip "prowlarr")
  [[ -n "$ip" ]] || return 0
  base_url="http://${ip}:9696"

  log_sub "Waiting for Prowlarr API..."
  if ! _wire_wait_http "${base_url}/api/v1/system/status" "X-Api-Key: ${prowlarr_key}" 45; then
    log_warn "Prowlarr API not ready yet — re-run ./manage.sh wire once it finishes starting"
    return 0
  fi

  local existing_apps
  existing_apps=$(_wire_arr_api GET "$base_url" "$prowlarr_key" "/api/v1/applications" || echo "[]")

  _wire_prowlarr_add_app() {
    local app="$1" impl="$2" port="$3" key="$4" cats_json="$5"
    app_is_installed "$app" || return 0
    [[ -n "$key" && "$key" != "CHANGE_ME" ]] || return 0
    if echo "$existing_apps" | jq -e --arg i "$impl" '.[] | select(.implementation == $i)' >/dev/null 2>&1; then
      return 0
    fi
    local body
    body=$(jq -n \
      --arg name "$impl" \
      --arg impl "$impl" \
      --arg cc "${impl}Settings" \
      --arg url "http://${app}:${port}" \
      --arg key "$key" \
      --argjson cats "$cats_json" \
      '{
        name: $name,
        syncLevel: "fullSync",
        implementation: $impl,
        configContract: $cc,
        fields: [
          {name: "prowlarrUrl", value: "http://prowlarr:9696"},
          {name: "baseUrl", value: $url},
          {name: "apiKey", value: $key},
          {name: "syncCategories", value: $cats}
        ]
      }')
    if _wire_arr_api POST "$base_url" "$prowlarr_key" "/api/v1/applications" "$body" >/dev/null; then
      log_ok "Prowlarr: linked ${impl} (fullSync)"
      WIRED_ITEMS+=("Prowlarr ↔ ${impl} (fullSync)")
    else
      log_warn "Prowlarr: could not link ${impl} (check ${app} is online, then run ./manage.sh wire)"
    fi
  }

  _wire_prowlarr_add_app "sonarr" "Sonarr" 8989 "$(env_get_var "$env_file" SONARR_API_KEY)" '[5000,5010,5020,5030,5040,5045,5050,5090]'
  _wire_prowlarr_add_app "radarr" "Radarr" 7878 "$(env_get_var "$env_file" RADARR_API_KEY)" '[2000,2010,2020,2030,2040,2045,2050,2060,2070,2080]'
  _wire_prowlarr_add_app "lidarr" "Lidarr" 8686 "$(env_get_var "$env_file" LIDARR_API_KEY)" '[3000,3010,3020,3030,3040,3050,3060]'

  # Connect SABnzbd to Prowlarr for manual searches
  if [[ -n "${WIRE_SABNZBD_API_KEY:-}" ]]; then
    local existing_dcs
    existing_dcs=$(_wire_arr_api GET "$base_url" "$prowlarr_key" "/api/v1/downloadclient" || echo "[]")
    if ! echo "$existing_dcs" | jq -e '.[] | select(.implementation == "Sabnzbd")' >/dev/null 2>&1; then
      local sab_body
      sab_body=$(jq -n --arg key "$WIRE_SABNZBD_API_KEY" '{
        enable: true,
        protocol: "usenet",
        priority: 1,
        name: "SABnzbd",
        implementation: "Sabnzbd",
        configContract: "SabnzbdSettings",
        fields: [
          {name: "host", value: "sabnzbd"},
          {name: "port", value: 8080},
          {name: "useSsl", value: false},
          {name: "urlBase", value: ""},
          {name: "apiKey", value: $key},
          {name: "category", value: "prowlarr"}
        ]
      }')
      _wire_arr_api POST "$base_url" "$prowlarr_key" "/api/v1/downloadclient" "$sab_body" >/dev/null \
        && WIRED_ITEMS+=("Prowlarr → SABnzbd") || true
    fi
  fi

  # Connect FlareSolverr as an Indexer Proxy in Prowlarr (with tag 'flaresolverr')
  if app_is_installed "flaresolverr" && container_running "flaresolverr"; then
    local existing_proxies
    existing_proxies=$(_wire_arr_api GET "$base_url" "$prowlarr_key" "/api/v1/indexerproxy" || echo "[]")
    if ! echo "$existing_proxies" | jq -e '.[] | select(.implementation == "FlareSolverr")' >/dev/null 2>&1; then
      # Wait for FlareSolverr's HTTP server to finish booting before Prowlarr tests it
      local fs_ip
      fs_ip=$(_wire_container_ip "flaresolverr")
      if [[ -n "$fs_ip" ]]; then
        log_sub "Waiting for FlareSolverr API..."
        _wire_wait_http "http://${fs_ip}:8191/health" "" 30 || true
      fi
      # Ensure 'flaresolverr' tag exists in Prowlarr
      local tag_id
      tag_id=$(_wire_arr_api GET "$base_url" "$prowlarr_key" "/api/v1/tag" \
        | jq -r '.[] | select(.label == "flaresolverr") | .id' 2>/dev/null | head -1 || true)
      if [[ -z "$tag_id" ]]; then
        tag_id=$(_wire_arr_api POST "$base_url" "$prowlarr_key" "/api/v1/tag" '{"label":"flaresolverr"}' \
          | jq -r '.id // empty' 2>/dev/null || true)
      fi
      local tags_json="[]"
      [[ "$tag_id" =~ ^[0-9]+$ ]] && tags_json="[${tag_id}]"
      local fs_body
      fs_body=$(jq -n --argjson tags "$tags_json" '{
        name: "FlareSolverr",
        implementation: "FlareSolverr",
        configContract: "FlareSolverrSettings",
        tags: $tags,
        fields: [
          {name: "host", value: "http://flaresolverr:8191"},
          {name: "requestTimeout", value: 60}
        ]
      }')
      if _wire_arr_api POST "$base_url" "$prowlarr_key" "/api/v1/indexerproxy" "$fs_body" >/dev/null; then
        log_ok "Prowlarr: linked FlareSolverr indexer proxy (tag: flaresolverr)"
        WIRED_ITEMS+=("Prowlarr → FlareSolverr proxy (tag: flaresolverr)")
      else
        log_warn "Prowlarr: could not auto-add FlareSolverr proxy (retry with ./manage.sh wire)"
      fi
    fi
  fi
}

# _wire_recyclarr <dockerdir> <env_file>
# Writes a Recyclarr v8 recyclarr.yml pre-wired to Sonarr and/or Radarr using
# TRaSH Guides profiles, then runs an initial sync. Never overwrites existing config.
_wire_recyclarr() {
  local dockerdir="$1" env_file="$2"
  app_is_installed "recyclarr" || return 0
  container_running "recyclarr" || { log_warn "recyclarr is not running — skipping Recyclarr wiring"; return 0; }

  local rc_dir="${dockerdir}/appdata/recyclarr"
  local rc_file="${rc_dir}/recyclarr.yml"
  ensure_dir "$rc_dir"

  local sonarr_key radarr_key has_any=0
  sonarr_key=$(env_get_var "$env_file" SONARR_API_KEY)
  radarr_key=$(env_get_var "$env_file" RADARR_API_KEY)

  if [[ ! -s "$rc_file" ]]; then
    local yaml_out="# yaml-language-server: \$schema=https://schemas.recyclarr.dev/v8/config-schema.json
# Auto-generated by portless — TRaSH Guides profiles for Sonarr & Radarr
"
    if app_is_installed "radarr" && [[ -n "$radarr_key" && "$radarr_key" != "CHANGE_ME" ]]; then
      yaml_out+="
radarr:
  movies:
    base_url: http://radarr:7878
    api_key: ${radarr_key}
    delete_old_custom_formats: true
    quality_definition:
      type: movie
    quality_profiles:
      - trash_id: d1d67249d3890e49bc12e275d989a7e9  # HD Bluray + WEB
        reset_unmatched_scores:
          enabled: true
"
      has_any=1
    fi
    if app_is_installed "sonarr" && [[ -n "$sonarr_key" && "$sonarr_key" != "CHANGE_ME" ]]; then
      yaml_out+="
sonarr:
  series:
    base_url: http://sonarr:8989
    api_key: ${sonarr_key}
    delete_old_custom_formats: true
    quality_definition:
      type: series
    quality_profiles:
      - trash_id: 72dae194fc92bf828f32cde7744e51a1  # WEB-1080p
        reset_unmatched_scores:
          enabled: true
"
      has_any=1
    fi

    if (( has_any == 1 )); then
      (umask 077 && printf '%s' "$yaml_out" > "$rc_file")
      chmod 600 "$rc_file" 2>/dev/null || true
      log_sub "Running initial Recyclarr TRaSH Guides sync..."
      if docker exec recyclarr recyclarr sync >> "${LOG_FILE}" 2>&1; then
        log_ok "Recyclarr: TRaSH Guides quality profiles & custom formats synced"
        WIRED_ITEMS+=("Recyclarr → Sonarr/Radarr (TRaSH Guides 1080p profiles synced)")
      else
        log_warn "Recyclarr config written (${rc_file}) — initial sync had warnings (check: docker exec recyclarr recyclarr sync)"
        WIRED_ITEMS+=("Recyclarr: recyclarr.yml generated (run: docker exec recyclarr recyclarr sync)")
      fi
    fi
  fi
}

# _wire_bazarr <dockerdir> <env_file>
# Syncs Bazarr API key and connects Sonarr + Radarr.
_wire_bazarr() {
  local dockerdir="$1" env_file="$2"
  app_is_installed "bazarr" || return 0
  container_running "bazarr" || { log_warn "bazarr is not running — skipping Bazarr wiring"; return 0; }

  local cfg="${dockerdir}/appdata/bazarr/config/config.yaml"
  if ! _wire_wait_file "$cfg" 35; then
    log_warn "Bazarr config.yaml not ready yet — re-run ./manage.sh wire shortly"
    return 0
  fi

  local bazarr_key
  bazarr_key=$(awk '/^[[:space:]]*apikey:/ { gsub(/["\047[:space:]]/, "", $2); print $2; exit }' "$cfg")
  [[ -n "$bazarr_key" ]] || return 0
  env_set_var "$env_file" BAZARR_API_KEY "$bazarr_key"

  local ip base_url
  ip=$(_wire_container_ip "bazarr")
  [[ -n "$ip" ]] || return 0
  base_url="http://${ip}:6767"

  _wire_wait_http "${base_url}/api/system/status" "X-API-KEY: ${bazarr_key}" 30 || return 0

  local -a form_args=()
  local wired_sub=()
  local sonarr_key radarr_key
  sonarr_key=$(env_get_var "$env_file" SONARR_API_KEY)
  radarr_key=$(env_get_var "$env_file" RADARR_API_KEY)

  if app_is_installed "sonarr" && [[ -n "$sonarr_key" && "$sonarr_key" != "CHANGE_ME" ]]; then
    if ! grep -q 'use_sonarr: true' "$cfg" 2>/dev/null; then
      form_args+=(
        -F "settings-general-use_sonarr=true"
        -F "settings-sonarr-ip=sonarr"
        -F "settings-sonarr-port=8989"
        -F "settings-sonarr-apikey=${sonarr_key}"
        -F "settings-sonarr-ssl=false"
      )
      wired_sub+=("Sonarr")
    fi
  fi
  if app_is_installed "radarr" && [[ -n "$radarr_key" && "$radarr_key" != "CHANGE_ME" ]]; then
    if ! grep -q 'use_radarr: true' "$cfg" 2>/dev/null; then
      form_args+=(
        -F "settings-general-use_radarr=true"
        -F "settings-radarr-ip=radarr"
        -F "settings-radarr-port=7878"
        -F "settings-radarr-apikey=${radarr_key}"
        -F "settings-radarr-ssl=false"
      )
      wired_sub+=("Radarr")
    fi
  fi

  if (( ${#form_args[@]} > 0 )); then
    if curl -sf --max-time 10 -X POST -H "X-API-KEY: ${bazarr_key}" "${form_args[@]}" \
        "${base_url}/api/system/settings" >/dev/null 2>&1; then
      log_ok "Bazarr: connected to ${wired_sub[*]}"
      WIRED_ITEMS+=("Bazarr → ${wired_sub[*]}")
    fi
  fi
}

# _wire_seerr <dockerdir> <env_file>
# Connects Seerr to Sonarr & Radarr once Seerr has completed initial sign-in.
_wire_seerr() {
  local dockerdir="$1" env_file="$2"
  app_is_installed "seerr" || return 0

  local settings="${dockerdir}/appdata/seerr/settings.json"
  local sub domain
  sub=$(state_get '.apps["seerr"].subdomain // "requests"')
  domain=$(state_get '.domain')

  if [[ ! -s "$settings" ]] || [[ "$(jq -r '.main.initialized // false' "$settings" 2>/dev/null)" != "true" ]]; then
    MANUAL_STEPS+=("Sign into Seerr (https://${sub}.${domain}) with Plex/Jellyfin, then run ${CYAN}./manage.sh wire${RESET} to auto-connect Sonarr & Radarr")
    return 0
  fi

  local seerr_key
  seerr_key=$(jq -r '.main.apiKey // empty' "$settings" 2>/dev/null)
  [[ -n "$seerr_key" ]] || return 0
  env_set_var "$env_file" SEERR_API_KEY "$seerr_key"

  local ip base_url
  ip=$(_wire_container_ip "seerr")
  [[ -n "$ip" ]] || return 0
  base_url="http://${ip}:5055"
  _wire_wait_http "${base_url}/api/v1/status" "X-Api-Key: ${seerr_key}" 20 || return 0

  # Add Radarr if installed and not yet linked
  local radarr_key
  radarr_key=$(env_get_var "$env_file" RADARR_API_KEY)
  if app_is_installed "radarr" && [[ -n "$radarr_key" && "$radarr_key" != "CHANGE_ME" ]]; then
    local existing_r
    existing_r=$(curl -sf -H "X-Api-Key: ${seerr_key}" "${base_url}/api/v1/settings/radarr" 2>/dev/null || echo "[]")
    if [[ "$(echo "$existing_r" | jq 'length' 2>/dev/null || echo 1)" -eq 0 ]]; then
      local rip rprof_id rprof_name
      rip=$(_wire_container_ip "radarr")
      rprof_id=$(_wire_arr_api GET "http://${rip}:7878" "$radarr_key" "/api/v3/qualityprofile" | jq -r '.[0].id // 1' 2>/dev/null || echo 1)
      rprof_name=$(_wire_arr_api GET "http://${rip}:7878" "$radarr_key" "/api/v3/qualityprofile" | jq -r '.[0].name // "Any"' 2>/dev/null || echo "Any")
      local rbody
      rbody=$(jq -n --arg key "$radarr_key" --argjson pid "$rprof_id" --arg pname "$rprof_name" '{
        name: "Radarr", hostname: "radarr", port: 7878, apiKey: $key,
        useSsl: false, activeProfileId: $pid, activeProfileName: $pname,
        activeDirectory: "/data/movies", is4k: false, minimumAvailability: "released",
        isDefault: true, syncEnabled: true
      }')
      curl -sf -X POST -H "X-Api-Key: ${seerr_key}" -H "Content-Type: application/json" \
        -d "$rbody" "${base_url}/api/v1/settings/radarr" >/dev/null 2>&1 \
        && WIRED_ITEMS+=("Seerr → Radarr") || true
    fi
  fi

  # Add Sonarr if installed and not yet linked
  local sonarr_key
  sonarr_key=$(env_get_var "$env_file" SONARR_API_KEY)
  if app_is_installed "sonarr" && [[ -n "$sonarr_key" && "$sonarr_key" != "CHANGE_ME" ]]; then
    local existing_s
    existing_s=$(curl -sf -H "X-Api-Key: ${seerr_key}" "${base_url}/api/v1/settings/sonarr" 2>/dev/null || echo "[]")
    if [[ "$(echo "$existing_s" | jq 'length' 2>/dev/null || echo 1)" -eq 0 ]]; then
      local sip sprof_id sprof_name
      sip=$(_wire_container_ip "sonarr")
      sprof_id=$(_wire_arr_api GET "http://${sip}:8989" "$sonarr_key" "/api/v3/qualityprofile" | jq -r '.[0].id // 1' 2>/dev/null || echo 1)
      sprof_name=$(_wire_arr_api GET "http://${sip}:8989" "$sonarr_key" "/api/v3/qualityprofile" | jq -r '.[0].name // "Any"' 2>/dev/null || echo "Any")
      local sbody
      sbody=$(jq -n --arg key "$sonarr_key" --argjson pid "$sprof_id" --arg pname "$sprof_name" '{
        name: "Sonarr", hostname: "sonarr", port: 8989, apiKey: $key,
        useSsl: false, activeProfileId: $pid, activeProfileName: $pname,
        activeDirectory: "/data/tv", is4k: false, enableSeasonFolders: true,
        isDefault: true, syncEnabled: true
      }')
      curl -sf -X POST -H "X-Api-Key: ${seerr_key}" -H "Content-Type: application/json" \
        -d "$sbody" "${base_url}/api/v1/settings/sonarr" >/dev/null 2>&1 \
        && WIRED_ITEMS+=("Seerr → Sonarr") || true
    fi
  fi
}

# _wire_homepage <dockerdir> <env_file>
# Populates Homepage's docker.yaml, settings.yaml, and services.yaml with all
# installed apps + live API widgets so the dashboard works out of the box.
_wire_homepage() {
  local dockerdir="$1" env_file="$2"
  app_is_installed "homepage" || return 0

  local hp_dir="${dockerdir}/appdata/homepage"
  ensure_dir "$hp_dir"

  # Point Homepage's Docker integration at the read-only socket-proxy
  if [[ ! -s "${hp_dir}/docker.yaml" ]] || grep -q '^# my-docker:' "${hp_dir}/docker.yaml" 2>/dev/null; then
    cat > "${hp_dir}/docker.yaml" <<'EOF'
my-docker:
  host: socket-proxy
  port: 2375
EOF
  fi

  local hostname domain
  hostname=$(state_get '.hostname')
  domain=$(state_get '.domain')

  if [[ ! -s "${hp_dir}/settings.yaml" ]] || grep -q '^# For configuration options' "${hp_dir}/settings.yaml" 2>/dev/null; then
    cat > "${hp_dir}/settings.yaml" <<EOF
title: ${hostname^} Media Server
theme: dark
color: slate
headerStyle: clean
layout:
  Media:
    style: row
    columns: 3
  Automation:
    style: row
    columns: 3
  Downloads:
    style: row
    columns: 2
  Management:
    style: row
    columns: 3
EOF
  fi

  # Only generate services.yaml if missing or still Homepage's default boilerplate
  local svc_file="${hp_dir}/services.yaml"
  if [[ -s "$svc_file" ]] && ! grep -q 'My First Group' "$svc_file" 2>/dev/null; then
    return 0
  fi

  local sonarr_key radarr_key lidarr_key prowlarr_key sab_key bazarr_key
  sonarr_key=$(env_get_var "$env_file" SONARR_API_KEY)
  radarr_key=$(env_get_var "$env_file" RADARR_API_KEY)
  lidarr_key=$(env_get_var "$env_file" LIDARR_API_KEY)
  prowlarr_key=$(env_get_var "$env_file" PROWLARR_API_KEY)
  sab_key=$(env_get_var "$env_file" SABNZBD_API_KEY)
  bazarr_key=$(env_get_var "$env_file" BAZARR_API_KEY)

  local media_yaml="" arr_yaml="" dl_yaml="" mgmt_yaml=""
  local apps app sub url
  apps=$(app_list_installed)

  while IFS= read -r app; do
    [[ -n "$app" && "$app" != "homepage" ]] || continue
    sub=$(state_get ".apps[\"$app\"].subdomain")
    [[ -n "$sub" ]] || continue
    url="https://${sub}.${domain}"

    case "$app" in
      plex)
        media_yaml+="    - Plex:
        icon: plex.png
        href: ${url}
        description: Media Server
        server: my-docker
        container: plex
" ;;
      jellyfin)
        media_yaml+="    - Jellyfin:
        icon: jellyfin.png
        href: ${url}
        description: Media Server
        server: my-docker
        container: jellyfin
" ;;
      emby)
        media_yaml+="    - Emby:
        icon: emby.png
        href: ${url}
        description: Media Server
        server: my-docker
        container: emby
" ;;
      seerr)
        media_yaml+="    - Seerr:
        icon: overseerr.png
        href: ${url}
        description: Media Requests
        server: my-docker
        container: seerr
" ;;
      tautulli)
        media_yaml+="    - Tautulli:
        icon: tautulli.png
        href: ${url}
        description: Plex Monitoring
        server: my-docker
        container: tautulli
" ;;
      jellystat)
        media_yaml+="    - Jellystat:
        icon: jellystat.png
        href: ${url}
        description: Jellyfin Statistics
        server: my-docker
        container: jellystat
" ;;
      wizarr)
        media_yaml+="    - Wizarr:
        icon: wizarr.png
        href: ${url}
        description: Media Invites
        server: my-docker
        container: wizarr
" ;;
      audiobookshelf)
        media_yaml+="    - Audiobookshelf:
        icon: audiobookshelf.png
        href: ${url}
        description: Audiobooks & Podcasts
        server: my-docker
        container: audiobookshelf
" ;;
      holyarrs)
        media_yaml+="    - HolyArrs:
        icon: mdi-movie-search
        href: ${url}
        description: All-in-One Media & Requests
        server: my-docker
        container: holyarrs
" ;;
      sonarr)
        arr_yaml+="    - Sonarr:
        icon: sonarr.png
        href: ${url}
        description: TV Shows
        server: my-docker
        container: sonarr
"
        [[ -n "$sonarr_key" && "$sonarr_key" != "CHANGE_ME" ]] && arr_yaml+="        widget:
          type: sonarr
          url: http://sonarr:8989
          key: ${sonarr_key}
" ;;
      radarr)
        arr_yaml+="    - Radarr:
        icon: radarr.png
        href: ${url}
        description: Movies
        server: my-docker
        container: radarr
"
        [[ -n "$radarr_key" && "$radarr_key" != "CHANGE_ME" ]] && arr_yaml+="        widget:
          type: radarr
          url: http://radarr:7878
          key: ${radarr_key}
" ;;
      lidarr)
        arr_yaml+="    - Lidarr:
        icon: lidarr.png
        href: ${url}
        description: Music
        server: my-docker
        container: lidarr
"
        [[ -n "$lidarr_key" && "$lidarr_key" != "CHANGE_ME" ]] && arr_yaml+="        widget:
          type: lidarr
          url: http://lidarr:8686
          key: ${lidarr_key}
" ;;
      prowlarr)
        arr_yaml+="    - Prowlarr:
        icon: prowlarr.png
        href: ${url}
        description: Indexers
        server: my-docker
        container: prowlarr
"
        [[ -n "$prowlarr_key" && "$prowlarr_key" != "CHANGE_ME" ]] && arr_yaml+="        widget:
          type: prowlarr
          url: http://prowlarr:9696
          key: ${prowlarr_key}
" ;;
      bazarr)
        arr_yaml+="    - Bazarr:
        icon: bazarr.png
        href: ${url}
        description: Subtitles
        server: my-docker
        container: bazarr
"
        [[ -n "$bazarr_key" && "$bazarr_key" != "CHANGE_ME" ]] && arr_yaml+="        widget:
          type: bazarr
          url: http://bazarr:6767
          key: ${bazarr_key}
" ;;
      sabnzbd)
        dl_yaml+="    - SABnzbd:
        icon: sabnzbd.png
        href: ${url}
        description: Usenet Downloader
        server: my-docker
        container: sabnzbd
"
        [[ -n "$sab_key" && "$sab_key" != "CHANGE_ME" ]] && dl_yaml+="        widget:
          type: sabnzbd
          url: http://sabnzbd:8080
          key: ${sab_key}
" ;;
      qbittorrent|qbittorrent-vpn)
        dl_yaml+="    - qBittorrent:
        icon: qbittorrent.png
        href: ${url}
        description: Torrent Client
        server: my-docker
        container: ${app}
" ;;
      dozzle)
        mgmt_yaml+="    - Dozzle:
        icon: dozzle.png
        href: ${url}
        description: Container Logs
        server: my-docker
        container: dozzle
" ;;
      cleanuparr)
        arr_yaml+="    - Cleanuparr:
        icon: cleanuparr.png
        href: ${url}
        description: Queue & Malware Cleaner
        server: my-docker
        container: cleanuparr
" ;;
      *)
        mgmt_yaml+="    - ${app^}:
        icon: ${app}.png
        href: ${url}
        server: my-docker
        container: ${app}
" ;;
    esac
  done <<< "$apps"

  # Always include Traefik in Management
  mgmt_yaml+="    - Traefik:
        icon: traefik.png
        href: https://traefik.${domain}
        description: Reverse Proxy
        server: my-docker
        container: traefik
"

  {
    [[ -n "$media_yaml" ]] && { echo "- Media:"; printf '%s' "$media_yaml"; echo ""; }
    [[ -n "$arr_yaml" ]]   && { echo "- Automation:"; printf '%s' "$arr_yaml"; echo ""; }
    [[ -n "$dl_yaml" ]]    && { echo "- Downloads:"; printf '%s' "$dl_yaml"; echo ""; }
    [[ -n "$mgmt_yaml" ]]  && { echo "- Management:"; printf '%s' "$mgmt_yaml"; }
  } > "$svc_file"
  chmod 600 "$svc_file" 2>/dev/null || true

  WIRED_ITEMS+=("Homepage: auto-generated dashboard at https://$(state_get '.apps["homepage"].subdomain // "home"').${domain} with live widgets")
  log_ok "Homepage dashboard configured (${svc_file})"
}

# ─── Public entrypoints ───────────────────────────────────────────────────────

# wire_media_stack <dockerdir>
# Runs all idempotent auto-wiring steps for installed media apps.
wire_media_stack() {
  local dockerdir="$1"
  local env_file="${dockerdir}/.env"

  [[ -f "$env_file" ]] || { log_warn "No .env found at ${env_file} — skipping auto-wiring"; return 0; }

  log_step "Connecting Media Stack Together"

  WIRED_ITEMS=()
  MANUAL_STEPS=()
  WIRE_SABNZBD_API_KEY=$(env_get_var "$env_file" SABNZBD_API_KEY)
  [[ "$WIRE_SABNZBD_API_KEY" == "CHANGE_ME" ]] && WIRE_SABNZBD_API_KEY=""
  WIRE_QBIT_HOST=""

  # 1. Download clients first so API keys & whitelists are ready for *arr apps
  _wire_sabnzbd "$dockerdir" "$env_file"
  _wire_qbittorrent "$dockerdir"

  # 2. *Arr root folders + download clients
  _wire_arr_app "sonarr" "v3" 8989 "$(env_get_var "$env_file" SONARR_API_KEY)" "/data/tv" \
    "tvCategory" "tv" "tvCategory" "tv-sonarr"
  _wire_arr_app "radarr" "v3" 7878 "$(env_get_var "$env_file" RADARR_API_KEY)" "/data/movies" \
    "movieCategory" "movies" "movieCategory" "radarr"
  _wire_arr_app "lidarr" "v1" 8686 "$(env_get_var "$env_file" LIDARR_API_KEY)" "/data/music" \
    "musicCategory" "music" "musicCategory" "lidarr"

  # 3. Prowlarr → *Arr apps + download clients + FlareSolverr
  _wire_prowlarr "$env_file"

  # 4. Recyclarr → TRaSH Guides profiles for Sonarr & Radarr
  _wire_recyclarr "$dockerdir" "$env_file"

  # 5. Bazarr → Sonarr + Radarr
  _wire_bazarr "$dockerdir" "$env_file"

  # 6. Seerr → Sonarr + Radarr (if already initialized)
  _wire_seerr "$dockerdir" "$env_file"

  # 7. Homepage dashboard
  _wire_homepage "$dockerdir" "$env_file"

  # 7. Remaining human steps
  if app_is_installed "holyarrs"; then
    local hsub domain
    hsub=$(state_get '.apps["holyarrs"].subdomain // "holyarrs"')
    domain=$(state_get '.domain')
    MANUAL_STEPS+=("Claim your owner account in HolyArrs (https://${hsub}.${domain}) — first visitor becomes owner; then connect your downloader (http://sabnzbd:8080 / http://gluetun:8090), media server, and sources using /data/movies, /data/tv, /data/music, /data/downloads")
  fi
  if app_is_installed "prowlarr"; then
    local psub domain
    psub=$(state_get '.apps["prowlarr"].subdomain // "indexers"')
    domain=$(state_get '.domain')
    MANUAL_STEPS+=("Add your Usenet/torrent indexers in Prowlarr (https://${psub}.${domain}) — they auto-sync to Sonarr/Radarr")
  fi
  if app_is_installed "sabnzbd"; then
    local ssub domain
    ssub=$(state_get '.apps["sabnzbd"].subdomain // "sabnzbd"')
    domain=$(state_get '.domain')
    MANUAL_STEPS+=("Add your Usenet provider server in SABnzbd (https://${ssub}.${domain})")
  fi
  if app_is_installed "plex" && [[ ! -s "${dockerdir}/secrets/plex_claim" ]]; then
    local plsub domain
    plsub=$(state_get '.apps["plex"].subdomain // "plex"')
    domain=$(state_get '.domain')
    MANUAL_STEPS+=("Claim Plex at https://${plsub}.${domain} (or paste a claim token from https://plex.tv/claim into ${dockerdir}/secrets/plex_claim and restart plex)")
  fi

  echo ""
  if (( ${#WIRED_ITEMS[@]} > 0 )); then
    echo -e "${BOLD}Auto-connected:${RESET}"
    local item
    for item in "${WIRED_ITEMS[@]}"; do
      echo -e "  ${GREEN}✓${RESET} ${item}"
    done
    echo ""
  fi

  if (( ${#MANUAL_STEPS[@]} > 0 )); then
    echo -e "${BOLD}Quick finish (only your personal accounts left):${RESET}"
    local step i=1
    for step in "${MANUAL_STEPS[@]}"; do
      echo -e "  ${CYAN}${i}.${RESET} ${step}"
      i=$(( i + 1 ))
    done
    echo ""
  fi
}

# wire_show_creds <dockerdir>
# Displays generated API keys, admin passwords, and internal Docker URLs.
wire_show_creds() {
  local dockerdir="$1"
  local env_file="${dockerdir}/.env"
  local domain
  domain=$(state_get '.domain')

  log_step "Stack Credentials & Internal URLs"

  if [[ -f "$env_file" ]]; then
    echo -e "\n${BOLD}API Keys & Generated Passwords (${env_file}):${RESET}"
    local key val
    for key in SONARR_API_KEY RADARR_API_KEY LIDARR_API_KEY PROWLARR_API_KEY \
               SABNZBD_API_KEY BAZARR_API_KEY SEERR_API_KEY \
               GRAFANA_ADMIN_PASSWORD GOTIFY_ADMIN_PASSWORD FLAME_PASSWORD \
               MEALIE_DEFAULT_PASSWORD LINKDING_ADMIN_PASSWORD WG_EASY_PASSWORD; do
      val=$(env_get_var "$env_file" "$key")
      if [[ -n "$val" && "$val" != "CHANGE_ME" ]]; then
        printf "  %-26s %s\n" "${key}:" "$val"
      fi
    done
  fi

  echo -e "\n${BOLD}Internal Docker URLs (for connecting apps to each other):${RESET}"
  local apps app port host sub
  apps=$(app_list_installed)
  while IFS= read -r app; do
    [[ -n "$app" ]] || continue
    sub=$(state_get ".apps[\"$app\"].subdomain")
    [[ -n "$sub" ]] || continue
    host=$(app_upstream_host "$app")
    port=$(app_service_port "$app" "$(state_get ".apps[\"$app\"].port")")
    printf "  %-18s %-28s → https://%s.%s\n" "$app" "http://${host}:${port}" "$sub" "$domain"
  done <<< "$apps"
  echo ""
}
