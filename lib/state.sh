#!/usr/bin/env bash
# lib/state.sh — Read/write .portless-state.json via jq

[[ -n "$PORTLESS_COMMON_LOADED" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
PORTLESS_STATE_LOADED=1

# Default state file location (can be overridden)
STATE_FILE="${DOCKERDIR:-$HOME/docker}/.portless-state.json"

# ─── Initialization ──────────────────────────────────────────────────────────────

state_init() {
  local dockerdir="${1:-$HOME/docker}"
  STATE_FILE="${dockerdir}/.portless-state.json"

  if [[ ! -f "$STATE_FILE" ]]; then
    log_sub "Initializing state file: $STATE_FILE"
    ensure_dir "$(dirname "$STATE_FILE")"
    cat > "$STATE_FILE" <<'EOF'
{
  "hostname": "",
  "domain": "",
  "server_ip": "",
  "dockerdir": "",
  "auth_method": "",
  "cloudflare_api_token": "",
  "tunnel": {
    "method": "none",
    "cloudflare": {
      "account_id": "",
      "zone_id": "",
      "tunnel_id": "",
      "tunnel_name": "",
      "tunnel_token": ""
    },
    "pangolin": {
      "enabled": false,
      "vps_host": "",
      "domain": "",
      "org_id": "",
      "site_id": null,
      "newt_id": "",
      "newt_secret": "",
      "ssh_user": "root",
      "ssh_auth": "key",
      "ssh_key": "",
      "ssh_pass": "",
      "admin_email": "",
      "next_internal_port": 65400
    },
    "tailscale": {
      "auth_key": "",
      "hostname": "",
      "subnet_router": false
    },
    "headscale": {
      "vps_host": "",
      "server_url": "",
      "domain": "",
      "admin_email": "",
      "ssh_user": "root",
      "ssh_auth": "key",
      "ssh_key": "",
      "ssh_pass": "",
      "username": "",
      "preauth_key": ""
    },
    "netbird": {
      "self_hosted": false,
      "management_url": "",
      "setup_key": "",
      "vps_host": "",
      "domain": "",
      "admin_email": "",
      "ssh_user": "root",
      "ssh_auth": "key",
      "ssh_key": "",
      "ssh_pass": ""
    }
  },
  "apps": {}
}
EOF
    chmod 600 "$STATE_FILE"
  fi
}

# ─── Core read/write ─────────────────────────────────────────────────────────────

# state_get <jq_path>  e.g. state_get '.hostname'
state_get() {
  local path="$1"
  require_command jq
  jq -r "$path // empty" "$STATE_FILE" 2>/dev/null
}

# state_set <jq_filter>  e.g. state_set '.hostname = "themedia"'
#
# Locked against ${STATE_FILE}.lock so two concurrent install/manage
# invocations can't race on the read-jq-mv sequence and silently drop
# whichever write loses. Callers that need an atomic read-modify-write
# spanning more than one jq call (e.g. pangolin_next_port) must not call
# state_set from inside their own lock — take the lock directly instead,
# since flock is per-fd and a second flock in the same process on a fresh
# fd for the same file will block on itself.
state_set() {
  local filter="$1"
  require_command jq
  (
    flock -x 200
    local tmp
    tmp=$(mktemp)
    if jq "$filter" "$STATE_FILE" > "$tmp"; then
      mv "$tmp" "$STATE_FILE"
    else
      rm -f "$tmp"
      exit 1
    fi
  ) 200>"${STATE_FILE}.lock" || die "Failed to update state file with filter: $filter"
}

# state_set_kv <key> <value>  — sets top-level string key
state_set_kv() {
  local key="$1"
  local value="$2"
  state_set ".${key} = $(jq -n --arg v "$value" '$v')"
}

# _jq_arg <value>  — renders a raw string as a safely-quoted JSON string
# literal for splicing into a jq filter built by string interpolation.
# Use this instead of hand-written \"$var\" anywhere a filter embeds
# free-text input (paths, hostnames, emails, secrets, user-entered names).
_jq_arg() {
  require_command jq
  jq -n --arg v "$1" '$v'
}

# state_set_num <key> <number>
state_set_num() {
  local key="$1"
  local value="$2"
  [[ "$key" =~ ^[a-zA-Z0-9._]+$ ]]  || die "state_set_num: invalid key: $key"
  [[ "$value" =~ ^[0-9]+$ ]]         || die "state_set_num: value must be a non-negative integer: $value"
  state_set ".${key} = ${value}"
}

# state_set_bool <key> true|false
state_set_bool() {
  local key="$1"
  local value="$2"
  [[ "$key" =~ ^[a-zA-Z0-9._]+$ ]]               || die "state_set_bool: invalid key: $key"
  [[ "$value" == "true" || "$value" == "false" ]]  || die "state_set_bool: value must be 'true' or 'false': $value"
  state_set ".${key} = ${value}"
}

# ─── Pangolin state ──────────────────────────────────────────────────────────────

pangolin_state_enable() {
  local vps_host="$1"
  local org_id="$2"
  local site_id="$3"
  [[ "$site_id" =~ ^[0-9]+$ ]] || die "pangolin_state_enable: site_id must be numeric: $site_id"
  state_set "
    .tunnel.method = \"pangolin\" |
    .tunnel.pangolin.enabled = true |
    .tunnel.pangolin.vps_host = $(_jq_arg "$vps_host") |
    .tunnel.pangolin.org_id = $(_jq_arg "$org_id") |
    .tunnel.pangolin.site_id = $site_id
  "
}

pangolin_next_port() {
  require_command jq
  # The read, increment, and write must happen under a single lock — taking
  # separate locks for a state_get then a state_set leaves a window where two
  # concurrent callers both read the same value and both allocate the same port.
  #
  # Note: the subshell below writes its result to a temp file rather than
  # being captured via `result=$(...) 200>lockfile` — combining a command
  # substitution with an fd redirection on the same statement causes bash to
  # hand fd 200 to the wrong subshell ("flock: 200: Bad file descriptor"),
  # silently running the body unlocked. Writing to a file sidesteps that.
  local result_file
  result_file=$(mktemp)
  (
    flock -x 200
    local current
    current=$(jq -r '.tunnel.pangolin.next_internal_port // empty' "$STATE_FILE" 2>/dev/null)
    current="${current:-65400}"
    if (( current >= 65535 )); then
      echo "EXHAUSTED:${current}" > "$result_file"
      exit 1
    fi
    local next=$((current + 1))
    local tmp
    tmp=$(mktemp)
    if jq ".tunnel.pangolin.next_internal_port = ${next}" "$STATE_FILE" > "$tmp"; then
      mv "$tmp" "$STATE_FILE"
    else
      rm -f "$tmp"
      echo "WRITE_FAILED:${current}" > "$result_file"
      exit 1
    fi
    echo "OK:${current}" > "$result_file"
  ) 200>"${STATE_FILE}.lock"

  local result
  result=$(cat "$result_file")
  rm -f "$result_file"

  case "$result" in
    OK:*)
      current="${result#OK:}"
      (( current >= 65500 )) \
        && log_warn "Pangolin internal port range nearly exhausted (current: ${current}). Consider reviewing allocated ports."
      echo "$current"
      ;;
    EXHAUSTED:*)
      die "Pangolin internal port range exhausted (reached ${result#EXHAUSTED:}). Cannot allocate more ports."
      ;;
    *)
      die "Failed to allocate next Pangolin internal port."
      ;;
  esac
}

tunnel_method() {
  state_get '.tunnel.method'
}

# ─── App state ───────────────────────────────────────────────────────────────────

# Mark app as installed with its config
# app_state_set_installed <name> <port> [subdomain]
app_state_set_installed() {
  local app="$1"
  local port="$2"
  local subdomain="${3:-$app}"
  local domain
  domain=$(state_get '.domain')
  [[ "$port" =~ ^[0-9]+$ ]] || die "app_state_set_installed: port must be numeric: $port"

  state_set "
    .apps[$(_jq_arg "$app")].installed = true |
    .apps[$(_jq_arg "$app")].port = $port |
    .apps[$(_jq_arg "$app")].subdomain = $(_jq_arg "$subdomain") |
    .apps[$(_jq_arg "$app")].domain = $(_jq_arg "${subdomain}.${domain}")
  "
}

# Record Pangolin resource for an app
# app_state_set_pangolin <name> <resource_id> <internal_port>
app_state_set_pangolin() {
  local app="$1"
  local resource_id="$2"
  local internal_port="$3"
  [[ "$resource_id" =~ ^[0-9]+$ ]]   || die "app_state_set_pangolin: resource_id must be numeric: $resource_id"
  [[ "$internal_port" =~ ^[0-9]+$ ]] || die "app_state_set_pangolin: internal_port must be numeric: $internal_port"

  state_set "
    .apps[$(_jq_arg "$app")].pangolin_resource_id = $resource_id |
    .apps[$(_jq_arg "$app")].internal_port = $internal_port
  "
}

app_state_remove_pangolin() {
  local app="$1"
  state_set "
    del(.apps[$(_jq_arg "$app")].pangolin_resource_id) |
    del(.apps[$(_jq_arg "$app")].internal_port)
  "
}

app_state_remove() {
  local app="$1"
  state_set "del(.apps[$(_jq_arg "$app")])"
}

app_is_installed() {
  local app="$1"
  local installed
  installed=$(state_get ".apps[\"$app\"].installed")
  [[ "$installed" == "true" ]]
}

app_has_pangolin() {
  local app="$1"
  local rid
  rid=$(state_get ".apps[\"$app\"].pangolin_resource_id")
  [[ -n "$rid" && "$rid" != "null" ]]
}

app_list_installed() {
  state_get '.apps | to_entries[] | select(.value.installed == true) | .key'
}

# ─── Load full state into env vars ───────────────────────────────────────────────

state_load() {
  STATE_HOSTNAME=$(state_get '.hostname')
  STATE_DOMAIN=$(state_get '.domain')
  STATE_SERVER_IP=$(state_get '.server_ip')
  STATE_DOCKERDIR=$(state_get '.dockerdir')
  STATE_AUTH_METHOD=$(state_get '.traefik.auth_system // .auth_method')
  STATE_TUNNEL_METHOD=$(state_get '.tunnel.method')
  STATE_PANGOLIN_ENABLED=$(state_get '.tunnel.pangolin.enabled')
  STATE_PANGOLIN_VPS=$(state_get '.tunnel.pangolin.vps_host')
  STATE_PANGOLIN_ORG=$(state_get '.tunnel.pangolin.org_id')
  STATE_PANGOLIN_SITE=$(state_get '.tunnel.pangolin.site_id')
  STATE_CF_TUNNEL_ID=$(state_get '.tunnel.cloudflare.tunnel_id')
  STATE_TS_HOSTNAME=$(state_get '.tunnel.tailscale.hostname')
  STATE_HEADSCALE_URL=$(state_get '.tunnel.headscale.server_url')
  STATE_NETBIRD_MODE=$(state_get '.tunnel.netbird.self_hosted')
  STATE_NETBIRD_URL=$(state_get '.tunnel.netbird.management_url')
}

# ─── Display state summary ───────────────────────────────────────────────────────

state_summary() {
  state_load
  echo -e "\n${BOLD}Current Configuration:${RESET}"
  echo -e "  Hostname:     ${CYAN}${STATE_HOSTNAME}${RESET}"
  echo -e "  Domain:       ${CYAN}${STATE_DOMAIN}${RESET}"
  echo -e "  Server IP:    ${CYAN}${STATE_SERVER_IP}${RESET}"
  echo -e "  Docker Dir:   ${CYAN}${STATE_DOCKERDIR}${RESET}"
  echo -e "  Auth:         ${CYAN}${STATE_AUTH_METHOD}${RESET}"

  local tunnel_method="${STATE_TUNNEL_METHOD:-none}"
  case "$tunnel_method" in
    cloudflare) echo -e "  Remote:       ${CYAN}Cloudflare Tunnel (${STATE_CF_TUNNEL_ID})${RESET}" ;;
    pangolin)   echo -e "  Remote:       ${CYAN}Pangolin (${STATE_PANGOLIN_VPS})${RESET}" ;;
    tailscale)  echo -e "  Remote:       ${CYAN}Tailscale (${STATE_TS_HOSTNAME:-device})${RESET}" ;;
    headscale)  echo -e "  Remote:       ${CYAN}Headscale — ${STATE_HEADSCALE_URL}${RESET}" ;;
    netbird)
      if [[ "$STATE_NETBIRD_MODE" == "true" ]]; then
        echo -e "  Remote:       ${CYAN}Netbird (self-hosted — ${STATE_NETBIRD_URL})${RESET}"
      else
        echo -e "  Remote:       ${CYAN}Netbird Cloud (app.netbird.io)${RESET}"
      fi
      ;;
    none)       echo -e "  Remote:       ${DIM}LAN only${RESET}" ;;
    *)          echo -e "  Remote:       ${CYAN}${tunnel_method}${RESET}" ;;
  esac

  local apps
  apps=$(app_list_installed)
  if [[ -n "$apps" ]]; then
    echo -e "\n  ${BOLD}Installed apps:${RESET}"
    while IFS= read -r app; do
      [[ -n "$app" ]] || continue
      local domain
      domain=$(state_get ".apps[\"$app\"].domain")
      local pangolin=""
      app_has_pangolin "$app" && pangolin=" [pangolin]"
      if [[ -n "$domain" ]]; then
        echo -e "    ${GREEN}✓${RESET} ${app} → https://${domain}${pangolin}"
      else
        echo -e "    ${GREEN}✓${RESET} ${app} ${DIM}(background service)${RESET}"
      fi
    done <<< "$apps"
  fi
}
