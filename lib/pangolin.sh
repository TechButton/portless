#!/usr/bin/env bash
# lib/pangolin.sh — Full Pangolin VPS setup + Newt + resource registration
#
# Based on proven patterns from PANGOLIN_INFRASTRUCTURE.md and THEMEDIA_SETUP.md
# Critical: method must be 'https' and tlsServerName must be set (avoids redirect loop)

[[ -n "$PORTLESS_COMMON_LOADED" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
PORTLESS_PANGOLIN_LOADED=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADD_RESOURCE_SCRIPT="${REPO_ROOT}/templates/pangolin/add_resource.cjs"
REPAIR_DB_SCRIPT="${REPO_ROOT}/templates/pangolin/repair_pangolin_db.cjs"
DIAGNOSE_SCRIPT="${REPO_ROOT}/templates/pangolin/diagnose_pangolin.cjs"
FIX_404_SCRIPT="${REPO_ROOT}/templates/pangolin/fix_404.cjs"
SET_AUTH_SCRIPT="${REPO_ROOT}/templates/pangolin/set_resource_auth.cjs"
FIX_PANGOLIN_SCRIPT="${REPO_ROOT}/templates/pangolin/fix_pangolin.cjs"
VPS_INIT_SCRIPT="${REPO_ROOT}/templates/pangolin/vps-init.sh"
PANGOLIN_COMPOSE_TMPL="${REPO_ROOT}/templates/pangolin/pangolin-compose.yml.tmpl"
PANGOLIN_CONFIG_TMPL="${REPO_ROOT}/templates/pangolin/pangolin-config.yml.tmpl"
PANGOLIN_TRAEFIK_TMPL="${REPO_ROOT}/templates/pangolin/traefik_config.yml.tmpl"
PANGOLIN_DYNAMIC_TMPL="${REPO_ROOT}/templates/pangolin/dynamic_config.yml.tmpl"
PANGOLIN_SETUP_SCRIPT="${REPO_ROOT}/templates/pangolin/setup_pangolin.cjs"

# ─── SSH connection state ──────────────────────────────────────────────────────
# Set by _pang_init_connection(); used by _pang_ssh() and _pang_scp_to()
_PANG_VPS_HOST=""
_PANG_SSH_USER="root"
_PANG_SSH_AUTH="key"         # 'key' or 'password'
_PANG_SSH_KEY=""
_PANG_SSH_PASS=""
_PANG_SSH_PORT="22"
# Built once by _pang_init_connection
_PANG_SSH_BASE_OPTS=""

# ─── Connection setup ──────────────────────────────────────────────────────────

# _pang_init_ssh_from_state — initialise connection variables from .portless-state.json
# No-op if already connected to the same host.
_pang_init_ssh_from_state() {
  local vps_host ssh_user ssh_auth ssh_key ssh_pass
  vps_host=$(state_get '.tunnel.pangolin.vps_host')
  ssh_user=$(state_get '.tunnel.pangolin.ssh_user')
  ssh_auth=$(state_get '.tunnel.pangolin.ssh_auth')
  ssh_key=$(state_get '.tunnel.pangolin.ssh_key')
  ssh_pass=$(state_get '.tunnel.pangolin.ssh_pass')
  ssh_user="${ssh_user:-root}"
  ssh_auth="${ssh_auth:-key}"
  ssh_key="${ssh_key:-$HOME/.ssh/id_rsa}"

  [[ -n "$vps_host" ]] || die "Pangolin VPS host not in state"

  if [[ -z "$_PANG_VPS_HOST" || "$_PANG_VPS_HOST" != "$vps_host" ]]; then
    if [[ "$ssh_auth" == "password" ]]; then
      _pang_init_connection "$vps_host" "$ssh_user" "password" "$ssh_pass"
    else
      _pang_init_connection "$vps_host" "$ssh_user" "key" "$ssh_key"
    fi
  fi
}

# _pang_init_connection — call once to configure the SSH session variables
# Usage: _pang_init_connection <host> <user> <auth> <key_or_pass> [port]
#   auth: 'key' or 'password'
_pang_init_connection() {
  _PANG_VPS_HOST="$1"
  _PANG_SSH_USER="$2"
  _PANG_SSH_AUTH="$3"
  local key_or_pass="$4"
  _PANG_SSH_PORT="${5:-22}"

  if [[ "$_PANG_SSH_AUTH" == "key" ]]; then
    _PANG_SSH_KEY="$key_or_pass"
    # TOFU: first connection auto-accepts the host key — verify VPS fingerprint manually for new servers
    log_warn "SSH: first connection will auto-accept the VPS host key. Verify the fingerprint manually if this is a new server."
    _PANG_SSH_BASE_OPTS="-i ${_PANG_SSH_KEY} -p ${_PANG_SSH_PORT} -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o BatchMode=yes"
  else
    _PANG_SSH_PASS="$key_or_pass"
    _pang_require_sshpass
    # TOFU: first connection auto-accepts the host key — verify VPS fingerprint manually for new servers
    log_warn "SSH: first connection will auto-accept the VPS host key. Verify the fingerprint manually if this is a new server."
    _PANG_SSH_BASE_OPTS="-p ${_PANG_SSH_PORT} -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o PasswordAuthentication=yes -o PubkeyAuthentication=no"
  fi
}

# _pang_require_sshpass — ensure sshpass is installed for password-based SSH
_pang_require_sshpass() {
  if ! command -v sshpass &>/dev/null; then
    log_warn "sshpass is required for password-based SSH"
    if command -v apt-get &>/dev/null; then
      log_sub "Installing sshpass..."
      sudo apt-get install -y -q sshpass >> "${LOG_FILE}" 2>&1 || \
        die "Cannot install sshpass. Install it manually: sudo apt-get install sshpass"
    elif command -v brew &>/dev/null; then
      brew install sshpass >> "${LOG_FILE}" 2>&1 || \
        die "Cannot install sshpass. Install it manually."
    else
      die "sshpass not found. Install it with your package manager, or use an SSH key instead."
    fi
    log_ok "sshpass installed"
  fi
}

# _pang_ssh <cmd> — run a command on the VPS via SSH
_pang_ssh() {
  local cmd="$*"
  if [[ "$_PANG_SSH_AUTH" == "password" ]]; then
    # shellcheck disable=SC2086
    SSHPASS="$_PANG_SSH_PASS" sshpass -e \
      ssh $_PANG_SSH_BASE_OPTS "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" "$cmd"
  else
    # shellcheck disable=SC2086
    ssh $_PANG_SSH_BASE_OPTS "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" "$cmd"
  fi
}

# _pang_ssh_script — pipe a heredoc/script to bash on the VPS
# Usage: _pang_ssh_script << 'EOF' ... EOF
_pang_ssh_script() {
  if [[ "$_PANG_SSH_AUTH" == "password" ]]; then
    # shellcheck disable=SC2086
    SSHPASS="$_PANG_SSH_PASS" sshpass -e \
      ssh $_PANG_SSH_BASE_OPTS "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" bash -s
  else
    # shellcheck disable=SC2086
    ssh $_PANG_SSH_BASE_OPTS "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" bash -s
  fi
}

# _pang_scp_to <local_file> <remote_path> — copy a file to the VPS
# _pang_remote_mktemp — create a private (mode 700) temp dir on the VPS and
# print its path. Replaces the fixed /tmp/<name> paths used before 0.8.14,
# which another local user on the VPS could pre-create or symlink (and which
# held the admin password / Newt secret in plaintext while they existed).
_pang_remote_mktemp() {
  local d
  d=$(_pang_ssh 'umask 077 && mktemp -d /tmp/portless.XXXXXXXXXX' 2>/dev/null | tr -d '\r') || return 1
  [[ "$d" =~ ^/tmp/portless\.[A-Za-z0-9]{10}$ ]] || return 1
  printf '%s' "$d"
}

# _pang_run_cjs <local_script> [remote_args]
# Uploads a .cjs helper into a private temp dir on the VPS, copies it into the
# pangolin container under /app (so require() resolves /app/node_modules),
# runs it with <remote_args> (a string the caller has already validated and
# quoted for the remote shell), then removes both copies. Prints the script's
# stdout (add "2>&1" to remote_args to include stderr); returns its exit code.
_pang_run_cjs() {
  local local_script="$1" args="${2:-}" name rdir
  name=$(basename "$local_script")
  [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
  rdir=$(_pang_remote_mktemp) || { log_warn "Could not create a temp dir on the VPS" >&2; return 1; }
  if ! _pang_scp_to "$local_script" "${rdir}/${name}" >> "${LOG_FILE}" 2>&1; then
    _pang_ssh "rm -rf '${rdir}'" >/dev/null 2>&1 || true
    log_warn "Could not upload ${name} to the VPS" >&2
    return 1
  fi
  _pang_ssh "sudo docker cp '${rdir}/${name}' pangolin:/app/${name} && \
     sudo docker exec pangolin node /app/${name} ${args}; \
     rc=\$?; sudo docker exec pangolin rm -f /app/${name} >/dev/null 2>&1; rm -rf '${rdir}'; exit \$rc"
}

_pang_scp_to() {
  local local_file="$1"
  local remote_path="$2"
  if [[ "$_PANG_SSH_AUTH" == "password" ]]; then
    # shellcheck disable=SC2086
    SSHPASS="$_PANG_SSH_PASS" sshpass -e \
      scp -P "${_PANG_SSH_PORT}" -o StrictHostKeyChecking=accept-new \
        -o PasswordAuthentication=yes -o PubkeyAuthentication=no \
        "$local_file" "${_PANG_SSH_USER}@${_PANG_VPS_HOST}:${remote_path}"
  else
    # shellcheck disable=SC2086
    scp -P "${_PANG_SSH_PORT}" -i "${_PANG_SSH_KEY}" -o StrictHostKeyChecking=accept-new \
      "$local_file" "${_PANG_SSH_USER}@${_PANG_VPS_HOST}:${remote_path}"
  fi
}

# _pang_test_connection — returns 0 if SSH works
_pang_test_connection() {
  _pang_ssh "echo OK" &>/dev/null
}

# ─── VPS Installation ──────────────────────────────────────────────────────────
#
# pangolin_install_vps <vps_ip> <ssh_user> <ssh_auth> <key_or_pass> <domain> <acme_email>
#
# Full install:
#   1. Test SSH, detect sudo ability
#   2. Run vps-init.sh (hardening + Docker)
#   3. Deploy Pangolin docker-compose stack
#   4. Wait for Pangolin API
#
pangolin_install_vps() {
  local vps_ip="$1"
  local ssh_user="$2"
  local ssh_auth="$3"       # 'key' or 'password'
  local key_or_pass="$4"
  local pangolin_domain="$5"
  local acme_email="$6"

  _pang_init_connection "$vps_ip" "$ssh_user" "$ssh_auth" "$key_or_pass"

  log_step "Installing Pangolin on VPS: ${vps_ip}"

  # ── 1. Test SSH ──────────────────────────────────────────────────────────────
  log_sub "Testing SSH connection..."
  if ! _pang_test_connection; then
    die "Cannot SSH to ${ssh_user}@${vps_ip}. Check credentials and that the VPS is reachable."
  fi
  log_ok "SSH connection successful"

  # ── 2. Harden + install Docker ───────────────────────────────────────────────
  log_sub "Running VPS initialization (hardening + Docker)..."
  log_sub "  This will take 2-5 minutes. Progress logged to ${LOG_FILE}"

  # A deploy user created by this wizard has scoped sudo (see
  # pangolin_wizard_fresh) that only allows the root-owned copy installed at
  # /usr/local/sbin/portless-vps-init. Root, or a pre-existing user with full
  # sudo, runs a freshly uploaded copy from a private mktemp dir.
  local init_output init_cmd init_rdir=""
  if [[ "$ssh_user" != "root" ]] && _pang_ssh "test -x /usr/local/sbin/portless-vps-init" >/dev/null 2>&1; then
    init_cmd="sudo -n /usr/local/sbin/portless-vps-init"
  else
    init_rdir=$(_pang_remote_mktemp) || die "Could not create a temp dir on the VPS"
    _pang_scp_to "$VPS_INIT_SCRIPT" "${init_rdir}/portless-vps-init.sh" \
      >> "${LOG_FILE}" 2>&1 || die "Could not copy init script to VPS"
    init_cmd="sudo bash '${init_rdir}/portless-vps-init.sh'; rc=\$?; rm -rf '${init_rdir}'; exit \$rc"
  fi
  init_output=$(_pang_ssh "$init_cmd" 2>&1) \
    || { echo "$init_output" >> "${LOG_FILE}"; die "VPS init script failed — see ${LOG_FILE}"; }

  echo "$init_output" >> "${LOG_FILE}"
  if ! echo "$init_output" | grep -q "VPS_INIT_DONE"; then
    log_warn "VPS init completed with warnings — check ${LOG_FILE}"
    log_warn "Continuing with Pangolin setup..."
  else
    log_ok "VPS hardening and Docker install complete"
  fi

  # ── 3. Deploy Pangolin stack ──────────────────────────────────────────────────
  log_sub "Deploying Pangolin docker-compose stack..."

  # Extract base domain (strip first subdomain: pangolin.example.com → example.com)
  local base_domain
  base_domain=$(echo "$pangolin_domain" | cut -d. -f2-)

  # WireGuard endpoint: separate DNS-only subdomain so WireGuard UDP bypasses
  # Cloudflare proxy (which only handles TCP/HTTPS, not UDP).
  # Use wg.<base_domain> — e.g. wg.example.com → VPS IP, DNS-only, no Cloudflare proxy.
  local wg_endpoint="wg.${base_domain}"

  # Generate a random secret for this Pangolin instance (min 32 chars, required)
  # Use openssl only — tr+head triggers pipefail (tr gets SIGPIPE when head closes the pipe)
  local pangolin_secret
  pangolin_secret=$(openssl rand -hex 32)

  # Render templates locally
  local tmp_compose; tmp_compose=$(mktemp /tmp/pangolin-compose.XXXXXX.yml)
  local tmp_config;  tmp_config=$(mktemp /tmp/pangolin-config.XXXXXX.yml)
  local tmp_traefik; tmp_traefik=$(mktemp /tmp/pangolin-traefik.XXXXXX.yml)
  local tmp_dynamic; tmp_dynamic=$(mktemp /tmp/pangolin-dynamic.XXXXXX.yml)
  # tmp_config holds the Pangolin secret in plaintext — clean up on any exit
  # path, not just the happy path. `die` calls `exit`, which a RETURN trap
  # would not catch, so this needs an EXIT trap; cleared once the normal
  # cleanup below runs so it doesn't linger for the rest of the process.
  trap 'rm -f "$tmp_compose" "$tmp_config" "$tmp_traefik" "$tmp_dynamic"' EXIT

  render_template "$PANGOLIN_COMPOSE_TMPL" "$tmp_compose" \
    "PANGOLIN_DOMAIN=${pangolin_domain}"

  render_template "$PANGOLIN_CONFIG_TMPL" "$tmp_config" \
    "PANGOLIN_DOMAIN=${pangolin_domain}" \
    "BASE_DOMAIN=${base_domain}" \
    "ACME_EMAIL=${acme_email}" \
    "SECRET=${pangolin_secret}" \
    "WG_ENDPOINT=${wg_endpoint}"

  render_template "$PANGOLIN_TRAEFIK_TMPL" "$tmp_traefik" \
    "ACME_EMAIL=${acme_email}"

  render_template "$PANGOLIN_DYNAMIC_TMPL" "$tmp_dynamic" \
    "PANGOLIN_DOMAIN=${pangolin_domain}"

  # Upload to VPS — use sudo for /opt, then chown so the SSH user can write directly
  # Plain mkdir first: a deploy user created by the wizard already owns
  # /opt/pangolin (and has no general-purpose sudo). Fall back to sudo for
  # root / pre-existing users with full sudo.
  _pang_ssh "mkdir -p /opt/pangolin/config/letsencrypt /opt/pangolin/config/traefik/logs 2>/dev/null || { sudo mkdir -p /opt/pangolin/config/letsencrypt /opt/pangolin/config/traefik/logs && sudo chown -R \$(id -u):\$(id -g) /opt/pangolin; }" \
    >> "${LOG_FILE}" 2>&1 \
    || die "Could not create /opt/pangolin on VPS (sudo required)"

  _pang_scp_to "$tmp_compose" "/opt/pangolin/docker-compose.yml" \
    >> "${LOG_FILE}" 2>&1 || die "Could not upload Pangolin compose file"

  _pang_scp_to "$tmp_config" "/opt/pangolin/config/config.yml" \
    >> "${LOG_FILE}" 2>&1 || die "Could not upload Pangolin config file"

  _pang_scp_to "$tmp_traefik" "/opt/pangolin/config/traefik/traefik_config.yml" \
    >> "${LOG_FILE}" 2>&1 || die "Could not upload Traefik config file"

  _pang_scp_to "$tmp_dynamic" "/opt/pangolin/config/traefik/dynamic_config.yml" \
    >> "${LOG_FILE}" 2>&1 || die "Could not upload Traefik dynamic config file"

  # Set correct permissions on acme.json (Traefik requirement) and config.yml (contains secret)
  _pang_ssh "touch /opt/pangolin/config/letsencrypt/acme.json && chmod 600 /opt/pangolin/config/letsencrypt/acme.json && chmod 600 /opt/pangolin/config/config.yml" \
    >> "${LOG_FILE}" 2>&1

  rm -f "$tmp_compose" "$tmp_config" "$tmp_traefik" "$tmp_dynamic"
  trap - EXIT

  # Start the stack — use sudo for docker in case the user's group membership hasn't refreshed
  log_sub "Starting Pangolin stack (docker compose up -d)..."
  _pang_ssh "cd /opt/pangolin && sudo docker compose pull -q 2>/dev/null; sudo docker compose up -d" \
    >> "${LOG_FILE}" 2>&1 \
    || die "Failed to start Pangolin stack — check ${LOG_FILE}"
  log_ok "Pangolin stack started"

  # ── 4. Wait for Pangolin API ──────────────────────────────────────────────────
  log_sub "Waiting for Pangolin API to be ready (up to 120s)..."

  # Use a SSH ControlMaster socket so all polls share one connection.
  # If the socket drops we detect it and re-open before the next poll.
  #
  # The socket lives inside a mktemp -d directory rather than a bare
  # `mktemp -u` path — `-u` only returns a name without creating anything,
  # leaving a window where another local user could pre-create/symlink that
  # exact path before the ControlMaster binds to it. `mktemp -d` atomically
  # creates a mode-700 directory that only this process can write into.
  local ctrl_dir ctrl_sock elapsed ready ping_result
  ctrl_dir=$(mktemp -d /tmp/portless-ctrl.XXXXXX)
  ctrl_sock="${ctrl_dir}/sock"
  elapsed=0
  ready=false

  # All connections over this socket must go through the same
  # sshpass-or-not logic as _pang_ssh — without it, password-auth users hang
  # indefinitely on an invisible password prompt (stdout/stderr are
  # redirected to /dev/null) since there's no other way to supply the
  # password non-interactively.
  # shellcheck disable=SC2086
  _pang_ctrl_ssh() {
    if [[ "$_PANG_SSH_AUTH" == "password" ]]; then
      SSHPASS="$_PANG_SSH_PASS" sshpass -e ssh -S "$ctrl_sock" "$@"
    else
      ssh -S "$ctrl_sock" "$@"
    fi
  }

  # Open the persistent master connection
  # shellcheck disable=SC2086
  _pang_ctrl_open() {
    if [[ "$_PANG_SSH_AUTH" == "password" ]]; then
      SSHPASS="$_PANG_SSH_PASS" sshpass -e ssh $_PANG_SSH_BASE_OPTS \
          -o ControlMaster=yes -o ControlPath="$ctrl_sock" -o ControlPersist=150s \
          "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" "true" &>/dev/null || true
    else
      ssh $_PANG_SSH_BASE_OPTS \
          -o ControlMaster=yes -o ControlPath="$ctrl_sock" -o ControlPersist=150s \
          "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" "true" &>/dev/null || true
    fi
  }
  _pang_ctrl_open

  while [[ $elapsed -lt 120 ]]; do
    printf "  [%3ds] checking Pangolin API...\r" "$elapsed" >&2

    # Re-open master if it went away (VPS reboot, network blip, etc.)
    if ! _pang_ctrl_ssh -O check "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" &>/dev/null; then
      printf "  [%3ds] SSH disconnected — reconnecting...\r" "$elapsed" >&2
      _pang_ctrl_open
    fi

    # Poll the API through the multiplexed socket
    ping_result=$(_pang_ctrl_ssh \
        "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" \
        "curl -sf --max-time 5 http://localhost:3001/api/v1/ 2>/dev/null || echo FAIL") || true

    if [[ -n "$ping_result" && "$ping_result" != "FAIL" ]]; then
      ready=true
      break
    fi

    # Every 30s print live container status so the user can see what's happening
    if (( elapsed > 0 && elapsed % 30 == 0 )); then
      printf "\r\033[K" >&2
      log_sub "Still waiting (${elapsed}s) — container status:"
      _pang_ctrl_ssh "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" \
          "cd /opt/pangolin && sudo docker compose ps 2>/dev/null" \
          2>/dev/null | while IFS= read -r line; do
            echo -e "  ${DIM}${line}${RESET}"
          done || true
    fi

    sleep 5
    elapsed=$(( elapsed + 5 ))
  done

  # Tear down the control socket cleanly
  _pang_ctrl_ssh -O exit "${_PANG_SSH_USER}@${_PANG_VPS_HOST}" &>/dev/null || true
  rm -rf "$ctrl_dir"
  printf "\r\033[K" >&2

  if [[ "$ready" == "true" ]]; then
    log_ok "Pangolin API is ready (${elapsed}s)"
  else
    log_warn "Pangolin API not responding after ${elapsed}s — container logs:"
    local container_logs
    container_logs=$(_pang_ssh \
        "cd /opt/pangolin && sudo docker compose logs --tail=30 pangolin 2>/dev/null") || true
    if [[ -n "$container_logs" ]]; then
      echo "$container_logs" | while IFS= read -r line; do
        echo -e "  ${DIM}${line}${RESET}"
      done
    fi
    log_warn "Continuing — setup will attempt API calls. To check the VPS manually:"
    log_warn "  ssh ${_PANG_SSH_USER:-root}@${vps_ip} 'cd /opt/pangolin && sudo docker compose ps'"
  fi

  PANGOLIN_VPS_HOST="$vps_ip"
  PANGOLIN_DOMAIN="$pangolin_domain"
}

# ─── Create admin, org, and site via Pangolin API ─────────────────────────────
#
# pangolin_setup_admin_and_site <admin_email> <admin_password> <org_name> <site_name>
#
# Must be called AFTER pangolin_install_vps (connection already initialized)
#
# Sets: PANGOLIN_ORG_ID, PANGOLIN_SITE_ID, NEWT_ID, NEWT_SECRET
#
# Implementation notes (see docs/pangolin-api-database.md for full reference):
#   - Admin creation uses the one-time setup token via the external API (port 3000)
#   - Org + site creation also go through the external API, running inside the container
#     via docker exec (avoids CSRF and network port issues — port 3000 is only reachable
#     from inside the Docker network, not from the VPS host)
#   - We pre-generate newtId and newtSecret; Pangolin hashes the secret with Argon2
#   - Falls back to manual credential entry if any API call fails
#
pangolin_setup_admin_and_site() {
  local admin_email="$1"
  local admin_password="$2"
  local org_name="$3"
  local site_name="$4"

  log_step "Configuring Pangolin: admin user, organization, and site"

  # ── Derive org_id (URL-safe slug) ─────────────────────────────────────────────
  # Pattern required by Pangolin: ^[a-z0-9_]+(-[a-z0-9_]+)*$
  local org_id
  org_id=$(printf '%s' "$org_name" \
    | tr '[:upper:]' '[:lower:]' \
    | sed 's/[^a-z0-9]/-/g' \
    | sed 's/--*/-/g' \
    | sed 's/^-\|-$//g' \
    | cut -c1-32)
  [[ -n "$org_id" ]] || org_id="portless"

  # ── Generate Newt credentials ──────────────────────────────────────────────────
  # We supply these when creating the site.  Pangolin hashes the secret server-side
  # (Argon2 via oslo@1.2.1) and stores the hash in the 'newt' table.
  # We keep the plaintext secret for the Newt client config.
  # Use openssl only — tr+head triggers pipefail (tr gets SIGPIPE when head closes the pipe)
  local newt_id newt_secret
  newt_id=$(openssl rand -hex 8)     # 16 lowercase hex chars
  newt_secret=$(openssl rand -hex 32) # 64 lowercase hex chars

  # ── Get the one-time setup token from container logs ──────────────────────────
  # Pangolin logs: "=== SETUP TOKEN [GENERATED] ===" then "Token: <32-char-alphanum>"
  log_sub "Getting Pangolin setup token from container logs..."
  local setup_token="" attempts=0
  while [[ -z "$setup_token" && $attempts -lt 10 ]]; do
    setup_token=$(_pang_ssh \
      "sudo docker logs pangolin 2>&1 | grep -i 'Token:' | tail -1 | sed 's/.*[Tt]oken:[[:space:]]*//' | awk '{print \$1}'" \
      2>/dev/null || true)
    setup_token="${setup_token//[[:space:]]/}"
    if [[ -z "$setup_token" ]]; then
      sleep 3
      (( attempts++ )) || true
    fi
  done

  if [[ -z "$setup_token" ]]; then
    log_warn "Could not auto-extract setup token from Pangolin logs"
    log_sub "To find it manually: ssh ${_PANG_SSH_USER}@${_PANG_VPS_HOST} 'sudo docker logs pangolin 2>&1 | grep -i Token'"
    prompt_input "Enter the Pangolin setup token" ""
    setup_token="$REPLY"
    [[ -n "$setup_token" ]] || die "Setup token is required to configure Pangolin"
  fi

  # ── Wait for Pangolin DB schema to be ready ───────────────────────────────────
  # Pangolin creates its SQLite tables on first startup. The health check passes
  # before migrations finish, so we poll until the 'users' table exists.
  # Wait for the CURRENT run's setup token to appear in logs.
  # Docker logs persist across restarts, so we grep for the specific token we extracted —
  # it only appears after migrations complete for THIS container run.
  log_sub "Waiting for Pangolin to finish initializing (migrations + token)..."
  local db_ready=0
  for _attempt in $(seq 1 30); do
    if _pang_ssh \
        "sudo docker logs pangolin 2>&1 | grep -qF '${setup_token}'" \
        2>/dev/null; then
      db_ready=1
      break
    fi
    sleep 3
  done
  if [[ "$db_ready" -eq 0 ]]; then
    die "Pangolin did not finish initializing after 90s. Check: sudo docker logs pangolin"
  fi
  log_ok "Pangolin database ready"

  # ── Build config JSON for the setup script ────────────────────────────────────
  # jq handles escaping of all values (passwords, names with special characters, etc.)
  log_sub "Running automated Pangolin setup (admin → org '${org_id}' → site)..."
  local tmp_cfg
  tmp_cfg=$(mktemp /tmp/pangolin-cfg-XXXXXX.json)

  jq -n \
    --arg email      "$admin_email" \
    --arg password   "$admin_password" \
    --arg setupToken "$setup_token" \
    --arg orgId      "$org_id" \
    --arg orgName    "$org_name" \
    --arg siteName   "$site_name" \
    --arg newtId     "$newt_id" \
    --arg newtSecret "$newt_secret" \
    '{email:$email, password:$password, setupToken:$setupToken,
      orgId:$orgId, orgName:$orgName, siteName:$siteName,
      newtId:$newtId, newtSecret:$newtSecret}' > "$tmp_cfg"

  # ── Upload config JSON and setup script to VPS, copy into container ───────────
  local setup_rdir
  setup_rdir=$(_pang_remote_mktemp) || { rm -f "$tmp_cfg"; die "Could not create a temp dir on the VPS"; }
  _pang_scp_to "$tmp_cfg" "${setup_rdir}/pangolin-cfg.json" \
    >> "${LOG_FILE}" 2>&1 \
    || { rm -f "$tmp_cfg"; _pang_ssh "rm -rf '${setup_rdir}'" >/dev/null 2>&1 || true; die "Could not upload setup config to VPS"; }
  rm -f "$tmp_cfg"

  _pang_scp_to "$PANGOLIN_SETUP_SCRIPT" "${setup_rdir}/pangolin-setup.cjs" \
    >> "${LOG_FILE}" 2>&1 \
    || { _pang_ssh "rm -rf '${setup_rdir}'" >/dev/null 2>&1 || true; die "Could not upload Pangolin setup script to VPS"; }

  # Copy into /app inside the container (not /tmp) so Node can resolve
  # require('better-sqlite3') and import('oslo/password') from /app/node_modules.
  # The VPS-host-side /tmp copies (containing admin_password/newt_secret in
  # plaintext) are cleaned up unconditionally below — previously the `rm -f`
  # was chained with `&&` after both `docker cp` calls, so a failure in
  # either one (e.g. the container not running yet) skipped cleanup entirely
  # and left the secrets sitting in the VPS's /tmp indefinitely.
  local copy_status=0
  _pang_ssh \
    "sudo docker cp '${setup_rdir}/pangolin-cfg.json' pangolin:/tmp/pangolin-cfg.json && \
     sudo docker cp '${setup_rdir}/pangolin-setup.cjs' pangolin:/app/pangolin-setup.cjs" \
    >> "${LOG_FILE}" 2>&1 || copy_status=$?
  _pang_ssh "rm -rf '${setup_rdir}'" \
    >> "${LOG_FILE}" 2>&1 || true
  (( copy_status == 0 )) || die "Could not copy setup files into Pangolin container"

  local api_result
  api_result=$(_pang_ssh \
    "sudo docker exec pangolin node /app/pangolin-setup.cjs /tmp/pangolin-cfg.json 2>&1" \
    2>/dev/null) || true

  # Redact any accidental secret echoes before writing to log. Pure bash
  # literal substitution (quoted pattern + quoted replacement): the old
  # sed-based version put the admin password into sed's argv — visible to
  # every local user via ps — and its escaping missed some metacharacters.
  local _redacted="$api_result"
  [[ -n "$admin_password" ]] && _redacted="${_redacted//"$admin_password"/"[REDACTED]"}"
  [[ -n "$newt_secret" ]]    && _redacted="${_redacted//"$newt_secret"/"[REDACTED]"}"
  printf '%s\n' "$_redacted" >> "${LOG_FILE}"

  # Clean up
  _pang_ssh \
    "sudo docker exec pangolin rm -f /app/pangolin-setup.cjs /tmp/pangolin-cfg.json 2>/dev/null; true" \
    >> "${LOG_FILE}" 2>&1 || true

  # ── Parse result ──────────────────────────────────────────────────────────────
  if echo "$api_result" | grep -q "SETUP_RESULT"; then
    local result_line
    result_line=$(echo "$api_result" | grep "SETUP_RESULT")
    PANGOLIN_ORG_ID=$(echo "$result_line"  | grep -o 'org_id=[^ ]*'    | cut -d= -f2)
    PANGOLIN_SITE_ID=$(echo "$result_line" | grep -o 'site_id=[^ ]*'   | cut -d= -f2)
    PANGOLIN_ROLE_ID=$(echo "$result_line" | grep -o 'role_id=[^ ]*'   | cut -d= -f2)
    NEWT_ID=$(echo "$result_line"          | grep -o 'newt_id=[^ ]*'   | cut -d= -f2)
    # newtSecret is not echoed by the setup script — use the locally held value directly
    NEWT_SECRET="$newt_secret"
    [[ -z "$PANGOLIN_SITE_ID" || "$PANGOLIN_SITE_ID" =~ ^[0-9]+$ ]] \
      || die "Pangolin setup script returned a non-numeric site_id: $PANGOLIN_SITE_ID"
    log_ok "Pangolin configured: org=${PANGOLIN_ORG_ID} site=${PANGOLIN_SITE_ID} role=${PANGOLIN_ROLE_ID:-?}"

    # Run the repair script immediately after setup to ensure all access tables are correct
    log_sub "Verifying database access grants..."
    pangolin_repair_db "${admin_email}" || true
  else
    log_warn "Automated Pangolin DB setup failed. Error output:"
    echo "$api_result" | head -20 | while IFS= read -r line; do
      [[ -n "$line" ]] && echo -e "  ${DIM}${line}${RESET}"
    done
    echo ""
    log_warn "Manual setup required. Complete these steps in your browser:"
    echo ""
    echo -e "  ${BOLD}1. Open:${RESET} ${CYAN}https://${PANGOLIN_DOMAIN}/auth/initial-setup${RESET}"
    echo ""
    if [[ -n "${setup_token:-}" ]]; then
      echo -e "  ${BOLD}2. Setup token:${RESET} ${CYAN}${setup_token}${RESET}"
    else
      echo -e "  ${BOLD}2. Get setup token:${RESET}"
      echo -e "     ${DIM}ssh ${_PANG_SSH_USER}@${_PANG_VPS_HOST} 'sudo docker logs pangolin 2>&1 | grep -i Token'${RESET}"
    fi
    echo ""
    echo -e "  ${BOLD}3.${RESET} Create admin account  →  email: ${CYAN}${admin_email}${RESET}"
    echo -e "  ${BOLD}4.${RESET} Create organization   →  name:  ${CYAN}${org_name}${RESET}   id: ${CYAN}${org_id}${RESET}"
    echo -e "  ${BOLD}5.${RESET} Create site           →  type: Newt,  name: ${CYAN}${site_name}${RESET}"
    echo -e "  ${BOLD}6.${RESET} Copy the Newt credentials shown after site creation"
    echo ""
    _pang_prompt_manual_credentials
  fi
}

# ─── Manual credential fallback ────────────────────────────────────────────────

_pang_prompt_manual_credentials() {
  echo ""
  prompt_input "Pangolin organization ID" ""
  PANGOLIN_ORG_ID="$REPLY"
  [[ "$PANGOLIN_ORG_ID" =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    || die "Invalid organization ID — only lowercase letters, numbers, hyphens, and underscores are allowed"

  # Auto-detect site ID from the DB — users can't see the integer siteId in the Pangolin web UI
  log_sub "Looking up site ID from Pangolin database..."
  local db_sites site_count
  db_sites=$(_pang_ssh \
    "sudo docker exec pangolin node -e \
     'const db=require(\"/app/node_modules/better-sqlite3\")(\"/app/config/db/db.sqlite\");\
      console.log(JSON.stringify(db.prepare(\"SELECT siteId,name FROM sites WHERE orgId=?\").all(\"${PANGOLIN_ORG_ID}\")));'" \
    2>/dev/null || echo "[]")
  site_count=$(echo "$db_sites" | jq 'length' 2>/dev/null || echo "0")

  if [[ "$site_count" -eq 1 ]]; then
    PANGOLIN_SITE_ID=$(echo "$db_sites" | jq -r '.[0].siteId')
    local found_name
    found_name=$(echo "$db_sites" | jq -r '.[0].name')
    log_ok "Found site '${found_name}' → site ID: ${PANGOLIN_SITE_ID}"
  elif [[ "$site_count" -gt 1 ]]; then
    echo "  Found multiple sites in org '${PANGOLIN_ORG_ID}':"
    echo "$db_sites" | jq -r '.[] | "  [\(.siteId)] \(.name)"'
    prompt_input "Enter the site ID (number) for this installation" ""
    PANGOLIN_SITE_ID="$REPLY"
  else
    log_warn "Could not auto-detect site ID from database. Enter it manually."
    log_sub "Run this to find it: ssh ${_PANG_SSH_USER}@${_PANG_VPS_HOST} \"sudo docker exec pangolin node -e 'const db=require(\\\"/app/node_modules/better-sqlite3\\\")(\\\"/app/config/db/db.sqlite\\\"); console.log(JSON.stringify(db.prepare(\\\"SELECT siteId,name FROM sites\\\").all()));'\""
    prompt_input "Pangolin site ID (integer)" ""
    PANGOLIN_SITE_ID="$REPLY"
  fi

  [[ "$PANGOLIN_SITE_ID" =~ ^[0-9]+$ ]] \
    || die "Invalid site ID — must be a plain integer: $PANGOLIN_SITE_ID"

  prompt_input "Newt client ID" ""
  NEWT_ID="$REPLY"

  prompt_secret "Newt secret"
  NEWT_SECRET="$REPLY"
}

# ─── SSH hardening (optional, called after key-based auth is confirmed) ─────────
#
# pangolin_harden_ssh <vps_ip> <ssh_user> [--disable-password-auth]
#
# Call this AFTER confirming SSH key access works, to optionally disable passwords
#
pangolin_harden_ssh() {
  local disable_pw="${1:---keep-password}"

  log_step "SSH Hardening"

  _pang_ssh "bash -s" << 'SSH_HARDEN'
set -euo pipefail

# Backup sshd_config
cp /etc/ssh/sshd_config /etc/ssh/sshd_config.bak.$(date +%Y%m%d)

# Settings to apply
declare -A SETTINGS=(
  ["MaxAuthTries"]="3"
  ["LoginGraceTime"]="30"
  ["X11Forwarding"]="no"
  ["AllowTcpForwarding"]="local"
  ["PermitEmptyPasswords"]="no"
)

for key in "${!SETTINGS[@]}"; do
  val="${SETTINGS[$key]}"
  if grep -qE "^#?${key}" /etc/ssh/sshd_config; then
    sed -i "s|^#\?${key}.*|${key} ${val}|" /etc/ssh/sshd_config
  else
    echo "${key} ${val}" >> /etc/ssh/sshd_config
  fi
done

echo "[OK] SSH settings hardened"
SSH_HARDEN
  log_ok "Basic SSH hardening applied"

  if [[ "$disable_pw" == "--disable-password-auth" ]]; then
    log_sub "Disabling SSH password authentication..."
    _pang_ssh "bash -s" << 'DISABLE_PW'
sed -i 's|^#\?PasswordAuthentication.*|PasswordAuthentication no|' /etc/ssh/sshd_config
sed -i 's|^#\?ChallengeResponseAuthentication.*|ChallengeResponseAuthentication no|' /etc/ssh/sshd_config
sed -i 's|^#\?PermitRootLogin.*|PermitRootLogin prohibit-password|' /etc/ssh/sshd_config
systemctl reload sshd && echo "[OK] Password auth disabled — key-only access enforced"
DISABLE_PW
    log_ok "SSH password authentication disabled"
    log_warn "Make sure your SSH key is in ~/.ssh/authorized_keys on the VPS!"
  fi
}

# ─── Copy SSH public key to VPS (when connecting via password) ─────────────────
#
# pangolin_copy_ssh_key <public_key_path>
#
pangolin_copy_ssh_key() {
  local pub_key_path="${1:-$HOME/.ssh/id_rsa.pub}"

  if [[ ! -f "$pub_key_path" ]]; then
    log_warn "SSH public key not found: $pub_key_path"
    if prompt_yn "Generate a new SSH key pair now?" "Y"; then
      local key_path="${pub_key_path%.pub}"
      ssh-keygen -t ed25519 -f "$key_path" -N "" -C "portless-$(hostname)" \
        >> "${LOG_FILE}" 2>&1
      pub_key_path="${key_path}.pub"
      log_ok "SSH key pair created: $key_path"
    else
      return 1
    fi
  fi

  local pub_key_content
  pub_key_content=$(cat "$pub_key_path")

  log_sub "Copying SSH public key to VPS..."
  # Pipe the key content rather than interpolating it, to avoid single-quote injection
  printf '%s\n' "$pub_key_content" | _pang_ssh "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && echo OK"
  log_ok "SSH public key installed on VPS"
  log_info "Key file: ${pub_key_path%.pub}"
}

# ─── Setup Newt locally ────────────────────────────────────────────────────────
#
# pangolin_setup_newt <newt_id> <newt_secret> <pangolin_host> <compose_file> [network_mode]
#
# Appends (or updates) the newt service in the local docker-compose file.
# Default network_mode is "bridge" (hardened: default + t3_proxy, off socket_proxy).
# Pass "host" only when preserving an imported external stack whose Pangolin
# targets point at host bridge IPs (e.g. 192.168.91.1:444).
#
pangolin_setup_newt() {
  local newt_id="$1"
  local newt_secret="$2"
  local pangolin_host="$3"
  local compose_file="$4"
  local net_mode="${5:-bridge}"

  log_sub "Configuring Newt tunnel client (${net_mode} network mode)..."

  # Write credentials to a restricted env file (600) rather than embedding them
  # in the compose file where they are visible in plain text to any Docker user.
  local secrets_dir
  secrets_dir="$(dirname "$compose_file")/secrets"
  ensure_dir "$secrets_dir"
  local newt_env_file="${secrets_dir}/newt.env"
  printf 'PANGOLIN_ENDPOINT=https://%s\nNEWT_ID=%s\nNEWT_SECRET=%s\n' \
    "$pangolin_host" "$newt_id" "$newt_secret" > "$newt_env_file"
  chmod 600 "$newt_env_file"
  log_sub "Newt credentials written to ${newt_env_file} (mode 600)"

  # Check if newt service already exists in compose — update env file only
  if grep -q "container_name: newt" "$compose_file" 2>/dev/null; then
    log_sub "Newt service already present — credentials updated in env file"
    return 0
  fi

  # Append newt service to compose file (env_file keeps secrets off the compose file)
  if [[ "$net_mode" == "host" ]]; then
    cat >> "$compose_file" <<'EOF'

  ########## PANGOLIN TUNNEL ##########
  newt:
    image: fosrl/newt:${NEWT_VERSION_PIN:-1.20.1}
    container_name: newt
    restart: unless-stopped
    # Preserved from imported server so existing Pangolin host/gateway targets keep working
    network_mode: host
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun:/dev/net/tun
    env_file:
      - ./secrets/newt.env
EOF
  else
    cat >> "$compose_file" <<'EOF'

  ########## PANGOLIN TUNNEL ##########
  newt:
    image: fosrl/newt:${NEWT_VERSION_PIN:-1.20.1}
    container_name: newt
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
    sysctls:
      - net.ipv4.conf.all.src_valid_mark=1
    env_file:
      - ./secrets/newt.env
    # default + t3_proxy: Newt reaches app containers by name. Deliberately
    # NOT on socket_proxy — a tunnel client that the Pangolin server can point
    # at arbitrary targets must not be able to reach the Docker API.
    networks:
      - default
      - t3_proxy
EOF
  fi

  log_ok "Newt service added to compose file"
}

# ─── Register a resource in Pangolin ──────────────────────────────────────────
#
# pangolin_register_resource <app_name> <subdomain> <service_port> <internal_port>
#   Returns: resource row ID via stdout, 0 on success
#
pangolin_register_resource() {
  local app_name="$1"
  local subdomain="$2"
  local service_port="$3"      # The app's actual service port (inside docker)
  local internal_port="$4"     # The pangolin tunnel internal port (65400+)

  local vps_host ssh_user ssh_key ssh_auth ssh_pass server_ip domain site_id
  vps_host=$(state_get '.tunnel.pangolin.vps_host')
  ssh_user=$(state_get '.tunnel.pangolin.ssh_user')
  ssh_auth=$(state_get '.tunnel.pangolin.ssh_auth')
  ssh_key=$(state_get '.tunnel.pangolin.ssh_key')
  ssh_pass=$(state_get '.tunnel.pangolin.ssh_pass')
  server_ip=$(state_get '.server_ip')
  domain=$(state_get '.domain')
  site_id=$(state_get '.tunnel.pangolin.site_id')

  [[ -n "$vps_host" ]]  || die "Pangolin VPS host not in state"
  [[ -n "$site_id" ]]   || die "Pangolin site_id not in state"
  [[ -n "$server_ip" ]] || die "Server IP not in state"

  ssh_user="${ssh_user:-root}"
  ssh_auth="${ssh_auth:-key}"
  ssh_key="${ssh_key:-$HOME/.ssh/id_rsa}"

  local fqdn="${subdomain}.${domain}"

  # Newt reaches the app over the Docker network by container name (0.8.14+:
  # apps are no longer published on host ports). Host-network apps and
  # hand-added services without a snippet still use the LAN IP.
  local target_host
  target_host=$(app_upstream_host "$app_name")
  target_host="${target_host:-$server_ip}"

  [[ "$site_id" =~ ^[0-9]+$ ]]        || die "Pangolin site_id must be numeric: $site_id"
  [[ "$internal_port" =~ ^[0-9]+$ ]]  || die "internal port must be numeric: $internal_port"
  [[ "$service_port" =~ ^[0-9]+$ ]]   || die "service port must be numeric: $service_port"
  [[ "$app_name" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "invalid app name: $app_name"
  [[ "$target_host" =~ ^[A-Za-z0-9._-]+$ ]]  || die "invalid Pangolin target host: $target_host"
  [[ "$fqdn" =~ ^[a-z0-9.-]+$ ]]      || die "invalid FQDN: $fqdn"

  # Initialize connection using state (if not already initialized this session)
  if [[ -z "$_PANG_VPS_HOST" || "$_PANG_VPS_HOST" != "$vps_host" ]]; then
    if [[ "$ssh_auth" == "password" ]]; then
      _pang_init_connection "$vps_host" "$ssh_user" "password" "$ssh_pass"
    else
      _pang_init_connection "$vps_host" "$ssh_user" "key" "$ssh_key"
    fi
  fi

  log_sub "Registering Pangolin resource: $app_name → $fqdn → ${target_host}:${service_port} (tunnel port $internal_port)" >&2

  local resource_id err_log
  err_log=$(mktemp)
  resource_id=$(_pang_run_cjs "$ADD_RESOURCE_SCRIPT" \
      "--site-id '${site_id}' --name '${app_name}' --subdomain '${fqdn}' \
       --http-port '${internal_port}' --target-port '${service_port}' \
       --target-host '${target_host}'" 2>"$err_log") || true

  if [[ -z "$resource_id" || ! "$resource_id" =~ ^[0-9]+$ ]]; then
    log_error "Pangolin resource registration failed" >&2
    log_error "stderr: $(cat "$err_log" 2>/dev/null)" >&2
    rm -f "$err_log"
    return 1
  fi
  rm -f "$err_log"

  log_ok "Pangolin resource registered: $app_name (ID: $resource_id, tunnel port: $internal_port)" >&2
  echo "$resource_id"
}

# ─── Remove a resource from Pangolin ──────────────────────────────────────────

pangolin_remove_resource() {
  local resource_id="$1"
  [[ "$resource_id" =~ ^[0-9]+$ ]] || die "pangolin_remove_resource: invalid resource ID — must be a positive integer"

  local vps_host ssh_user ssh_auth ssh_key ssh_pass
  vps_host=$(state_get '.tunnel.pangolin.vps_host')
  ssh_user=$(state_get '.tunnel.pangolin.ssh_user')
  ssh_auth=$(state_get '.tunnel.pangolin.ssh_auth')
  ssh_key=$(state_get '.tunnel.pangolin.ssh_key')
  ssh_pass=$(state_get '.tunnel.pangolin.ssh_pass')
  ssh_user="${ssh_user:-root}"
  ssh_auth="${ssh_auth:-key}"
  ssh_key="${ssh_key:-$HOME/.ssh/id_rsa}"

  [[ -n "$vps_host" ]]    || die "Pangolin VPS host not in state"
  [[ -n "$resource_id" ]] || die "resource_id is required"

  if [[ -z "$_PANG_VPS_HOST" || "$_PANG_VPS_HOST" != "$vps_host" ]]; then
    if [[ "$ssh_auth" == "password" ]]; then
      _pang_init_connection "$vps_host" "$ssh_user" "password" "$ssh_pass"
    else
      _pang_init_connection "$vps_host" "$ssh_user" "key" "$ssh_key"
    fi
  fi

  [[ "$resource_id" =~ ^[0-9]+$ ]] || die "resource_id must be numeric: $resource_id"
  log_sub "Removing Pangolin resource ID: $resource_id"

  _pang_ssh "sudo docker exec pangolin node -e \"
    const Database = require('/app/node_modules/better-sqlite3');
    const db = new Database('/app/config/db/db.sqlite');
    const result = db.prepare('DELETE FROM resources WHERE rowid = ?').run(${resource_id});
    console.log(result.changes > 0 ? 'deleted' : 'not_found');
    db.close();
  \"" 2>>"${LOG_FILE}"

  log_ok "Pangolin resource $resource_id removed"
}

# ─── Restart Pangolin after changes ───────────────────────────────────────────

pangolin_restart() {
  local vps_host ssh_user ssh_auth ssh_key ssh_pass
  vps_host=$(state_get '.tunnel.pangolin.vps_host')
  ssh_user=$(state_get '.tunnel.pangolin.ssh_user')
  ssh_auth=$(state_get '.tunnel.pangolin.ssh_auth')
  ssh_key=$(state_get '.tunnel.pangolin.ssh_key')
  ssh_pass=$(state_get '.tunnel.pangolin.ssh_pass')
  ssh_user="${ssh_user:-root}"
  ssh_auth="${ssh_auth:-key}"
  [[ -n "$vps_host" ]] || return 0

  if [[ -z "$_PANG_VPS_HOST" || "$_PANG_VPS_HOST" != "$vps_host" ]]; then
    if [[ "$ssh_auth" == "password" ]]; then
      _pang_init_connection "$vps_host" "$ssh_user" "password" "$ssh_pass"
    else
      _pang_init_connection "$vps_host" "$ssh_user" "key" "${ssh_key:-$HOME/.ssh/id_rsa}"
    fi
  fi

  log_sub "Restarting Pangolin on VPS..."
  _pang_ssh "cd /opt/pangolin && sudo docker compose restart pangolin" \
    >> "${LOG_FILE}" 2>&1 && log_ok "Pangolin restarted"
}

# ─── Restart local Newt ────────────────────────────────────────────────────────

pangolin_restart_newt() {
  local dockerdir hostname compose_file
  dockerdir=$(state_get '.dockerdir')
  hostname=$(state_get '.hostname')
  compose_file="${dockerdir}/docker-compose-${hostname}.yml"

  if [[ -f "$compose_file" ]] && grep -q "container_name: newt" "$compose_file" 2>/dev/null; then
    log_sub "Restarting Newt..."
    docker compose -f "$compose_file" restart newt >> "${LOG_FILE}" 2>&1 \
      && log_ok "Newt restarted"
  fi
}

# ─── Port allocation ────────────────────────────────────────────────────────────

pangolin_alloc_port() {
  pangolin_next_port  # from state.sh — increments and returns current
}

# ─── Interactive wizard: existing Pangolin ─────────────────────────────────────

pangolin_wizard_existing() {
  log_step "Connecting to Existing Pangolin Instance"

  prompt_input "Pangolin VPS hostname or IP" ""
  PANGOLIN_VPS_HOST="$REPLY"

  _pang_prompt_ssh_credentials

  prompt_input "Pangolin organization ID" ""
  PANGOLIN_ORG_ID="$REPLY"
  [[ "$PANGOLIN_ORG_ID" =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    || die "Invalid organization ID — only lowercase letters, numbers, hyphens, and underscores are allowed"

  prompt_input "Pangolin site ID (integer)" ""
  PANGOLIN_SITE_ID="$REPLY"
  [[ "$PANGOLIN_SITE_ID" =~ ^[0-9]+$ ]] || die "Site ID must be a number"

  prompt_input "Newt client ID" ""
  NEWT_ID="$REPLY"
  prompt_secret "Newt secret"
  NEWT_SECRET="$REPLY"
}

# ─── Interactive wizard: fresh Pangolin install ────────────────────────────────
#
# Sets: PANGOLIN_VPS_HOST, PANGOLIN_SSH_USER, PANGOLIN_SSH_AUTH, PANGOLIN_SSH_KEY
#       PANGOLIN_ORG_ID, PANGOLIN_SITE_ID, NEWT_ID, NEWT_SECRET
#
pangolin_wizard_fresh() {
  log_step "Setting Up Pangolin on a Fresh VPS"

  echo -e "  ${DIM}You need a VPS with a public IP and your domain's DNS pointed to it.${RESET}"
  echo -e "  ${DIM}Any VPS with 1 vCPU / 512 MB RAM and a public IP will work (~\$18-24/year).${RESET}"
  echo ""

  # ── VPS connection details ──────────────────────────────────────────────────
  ans_prompt_input "PANGOLIN_VPS_IP" "VPS public IP address" ""
  local vps_ip="$REPLY"
  validate_ip "$vps_ip" || die "Invalid IP address: $vps_ip"

  ans_prompt_input "PANGOLIN_SSH_PORT" "SSH port" "22"
  local ssh_port="$REPLY"

  _pang_prompt_ssh_credentials
  local ssh_auth="$PANGOLIN_SSH_AUTH"
  local ssh_user="$PANGOLIN_SSH_USER"
  local key_or_pass
  if [[ "$ssh_auth" == "key" ]]; then
    key_or_pass="$PANGOLIN_SSH_KEY"
  else
    key_or_pass="$PANGOLIN_SSH_PASS"
  fi

  # ── Initialize connection ───────────────────────────────────────────────────
  _pang_init_connection "$vps_ip" "$ssh_user" "$ssh_auth" "$key_or_pass" "$ssh_port"

  log_sub "Testing SSH connection..."
  if ! _pang_test_connection; then
    die "Cannot connect to ${ssh_user}@${vps_ip}:${ssh_port}. Check credentials and firewall."
  fi
  log_ok "SSH connection successful"

  # ── Non-root user recommendation ────────────────────────────────────────────
  if [[ "$ssh_user" == "root" ]]; then
    echo ""
    log_warn "You are connected as root. Running services as root is a security risk."
    log_info "Best practice: create a dedicated sudo user for all operations."
    if ans_prompt_yn "PANGOLIN_CREATE_USER" "Create a non-root sudo user on the VPS now?" "Y"; then
      ans_prompt_input "PANGOLIN_DEPLOY_USER" "New username" "deploy"
      local new_vps_user="$REPLY"
      new_vps_user="${new_vps_user//[^a-z0-9_-]/}"   # sanitize
      [[ -n "$new_vps_user" ]] || new_vps_user="deploy"

      log_sub "Creating user '${new_vps_user}' on VPS..."
      # The VPS init script is installed root-owned at a fixed path *now*,
      # while we are still root, so the deploy user's sudo can be scoped to
      # exactly that script plus docker instead of NOPASSWD:ALL.
      local useradd_rdir
      useradd_rdir=$(_pang_remote_mktemp) || die "Could not create a temp dir on the VPS"
      _pang_scp_to "$VPS_INIT_SCRIPT" "${useradd_rdir}/portless-vps-init.sh" \
        >> "${LOG_FILE}" 2>&1 || die "Could not copy init script to VPS"
      _pang_ssh "bash -s" << USERADD_SCRIPT
set -e
# Create user if not already there
if ! id '${new_vps_user}' &>/dev/null; then
  useradd -m -s /bin/bash '${new_vps_user}'
fi
# Add to sudo group (password-protected sudo, should the user ever set a password)
usermod -aG sudo '${new_vps_user}'
# Root-owned copy of the init script that the scoped sudo rule below allows
install -o root -g root -m 0700 '${useradd_rdir}/portless-vps-init.sh' /usr/local/sbin/portless-vps-init
rm -rf '${useradd_rdir}'
# Passwordless sudo, scoped to what portless runs remotely (was NOPASSWD:ALL).
# Honest caveat: docker access is root-equivalent by itself, so this narrows
# accidental/unrelated sudo use — it is not a sandbox.
cat > /etc/sudoers.d/90-portless-${new_vps_user}.tmp << 'SUDOERS'
# Written by portless — passwordless sudo scoped to the portless deploy workflow
Cmnd_Alias PORTLESS_DEPLOY = /usr/bin/docker, /usr/local/bin/docker, /usr/local/sbin/portless-vps-init
${new_vps_user} ALL=(root) NOPASSWD: PORTLESS_DEPLOY
SUDOERS
chmod 440 /etc/sudoers.d/90-portless-${new_vps_user}.tmp
visudo -cf /etc/sudoers.d/90-portless-${new_vps_user}.tmp
mv /etc/sudoers.d/90-portless-${new_vps_user}.tmp /etc/sudoers.d/90-portless-${new_vps_user}
# The deploy user owns the Pangolin directory, so no sudo is needed to write it
install -d -o '${new_vps_user}' -g '${new_vps_user}' -m 0755 /opt/pangolin
# Copy root's authorized_keys so the same SSH key works for this user
mkdir -p /home/${new_vps_user}/.ssh
cp /root/.ssh/authorized_keys /home/${new_vps_user}/.ssh/authorized_keys 2>/dev/null || true
chmod 700 /home/${new_vps_user}/.ssh
chmod 600 /home/${new_vps_user}/.ssh/authorized_keys
chown -R ${new_vps_user}:${new_vps_user} /home/${new_vps_user}/.ssh
echo "USER_CREATED"
USERADD_SCRIPT

      # Test that the new user can SSH in
      log_sub "Testing SSH as '${new_vps_user}'..."
      local old_user="$ssh_user"
      _pang_init_connection "$vps_ip" "$new_vps_user" "$ssh_auth" "$key_or_pass" "$ssh_port"
      if _pang_test_connection; then
        log_ok "SSH as '${new_vps_user}' confirmed — switching to new user"
        # Disabling root login needs root, and the deploy user deliberately
        # has no general sudo — so do it over the (still valid) root
        # connection, then switch. (Previously this ran as the new user
        # without sudo, so it always failed and only logged a warning.)
        log_sub "Disabling root SSH login for security..."
        _pang_init_connection "$vps_ip" "$old_user" "$ssh_auth" "$key_or_pass" "$ssh_port"
        if _pang_ssh "sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config && { systemctl reload ssh 2>/dev/null || systemctl reload sshd; } && echo OK" \
            >> "${LOG_FILE}" 2>&1; then
          log_ok "Root SSH login disabled"
        else
          log_warn "Could not disable root login — do it manually: PermitRootLogin no in /etc/ssh/sshd_config"
        fi
        _pang_init_connection "$vps_ip" "$new_vps_user" "$ssh_auth" "$key_or_pass" "$ssh_port"
        ssh_user="$new_vps_user"
      else
        log_warn "Could not SSH as '${new_vps_user}' — falling back to root for this install"
        _pang_init_connection "$vps_ip" "$old_user" "$ssh_auth" "$key_or_pass" "$ssh_port"
      fi
    fi
    echo ""
  fi

  # ── Pangolin domain ─────────────────────────────────────────────────────────
  local domain
  domain=$(state_get '.domain')

  ans_prompt_input "PANGOLIN_DOMAIN" "Hostname for Pangolin dashboard (DNS must point to VPS)" "pangolin.${domain}"
  local pangolin_domain="$REPLY"

  ans_prompt_input "PANGOLIN_ACME_EMAIL" "Email for Let's Encrypt TLS certificates" ""
  local acme_email="$REPLY"
  [[ -n "$acme_email" ]] || die "ACME email is required for TLS certificates"
  validate_email "$acme_email" || die "Invalid ACME email address: $acme_email"

  # ── Auto-create Cloudflare DNS A records ────────────────────────────────────
  # pangolin.<domain>  → proxied (Cloudflare provides TLS for dashboard/API)
  # wg.<domain>        → DNS-only (WireGuard UDP 21820 bypasses Cloudflare proxy)
  local cf_token
  cf_token=$(state_get '.cloudflare_api_token' 2>/dev/null || true)
  local wg_host="wg.${domain}"
  if [[ -n "$cf_token" && "$cf_token" != "null" ]]; then
    [[ -n "${PORTLESS_CLOUDFLARE_LOADED:-}" ]] || source "${REPO_ROOT}/lib/cloudflare.sh"
    cf_init "$cf_token"
    if cf_get_zone_id "$domain" > /dev/null 2>&1; then
      # Pangolin dashboard — Cloudflare-proxied for TLS
      cf_upsert_a_record "$pangolin_domain" "$vps_ip" true || \
        log_warn "DNS auto-create failed — add manually: ${pangolin_domain} A ${vps_ip} (proxied)"
      # WireGuard endpoint — DNS-only so UDP reaches VPS directly
      cf_upsert_a_record "$wg_host" "$vps_ip" false || \
        log_warn "DNS auto-create failed — add manually: ${wg_host} A ${vps_ip} (DNS-only)"
    else
      log_warn "Domain '$domain' not in Cloudflare — add DNS manually:"
      log_warn "  ${pangolin_domain} A ${vps_ip} (proxied)"
      log_warn "  ${wg_host} A ${vps_ip} (DNS-only)"
    fi
  else
    log_info "No Cloudflare token in state — add DNS manually:"
    log_info "  ${pangolin_domain} A ${vps_ip} (Cloudflare-proxied)"
    log_info "  ${wg_host} A ${vps_ip} (DNS-only, not proxied)"
  fi

  # ── Admin credentials for Pangolin dashboard ────────────────────────────────
  echo ""
  log_info "These credentials will be used to log into the Pangolin dashboard."
  ans_prompt_input "PANGOLIN_ADMIN_EMAIL" "Pangolin admin email" "$acme_email"
  local admin_email="$REPLY"
  validate_email "$admin_email" || die "Invalid admin email address: $admin_email"
  ans_prompt_secret "PANGOLIN_ADMIN_PASSWORD" "Pangolin admin password (min 8 chars)"
  local admin_password="$REPLY"
  [[ ${#admin_password} -ge 8 ]] || die "Password must be at least 8 characters"

  # ── Organization and site names ─────────────────────────────────────────────
  ans_prompt_input "PANGOLIN_ORG" "Organization name (short, no spaces)" "portless"
  local org_name="$REPLY"

  local hostname
  hostname=$(state_get '.hostname')
  ans_prompt_input "PANGOLIN_SITE" "Site name (your server name)" "${hostname:-homeserver}"
  local site_name="$REPLY"

  PANGOLIN_VPS_HOST="$vps_ip"

  # ── Optional: copy SSH key to VPS (if connecting via password) ──────────────
  if [[ "$ssh_auth" == "password" ]]; then
    echo ""
    log_info "You're connecting via password. SSH keys are more secure."
    if ans_prompt_yn "PANGOLIN_COPY_KEY" "Copy an SSH key to the VPS for future access?" "Y"; then
      ans_prompt_input "PANGOLIN_PUBKEY_PATH" "Path to SSH public key" "$HOME/.ssh/id_rsa.pub"
      pangolin_copy_ssh_key "$REPLY"
    fi
  fi

  # ── Install Pangolin ────────────────────────────────────────────────────────
  pangolin_install_vps "$vps_ip" "$ssh_user" "$ssh_auth" "$key_or_pass" "$pangolin_domain" "$acme_email"

  # ── Create admin user, org, and site ───────────────────────────────────────
  pangolin_setup_admin_and_site "$admin_email" "$admin_password" "$org_name" "$site_name"

  # Validate we got the credentials
  if [[ -z "${PANGOLIN_SITE_ID:-}" || -z "${NEWT_ID:-}" || -z "${NEWT_SECRET:-}" ]]; then
    log_warn "Could not obtain Newt credentials automatically."
    _pang_prompt_manual_credentials
  fi

  # ── Save everything to state ────────────────────────────────────────────────
  # Never write the plaintext SSH password to state in the first place — a
  # separate write-then-blank sequence leaves a real window (crash, jq
  # failure, disk full) where the password sits in .portless-state.json.
  local _stored_ssh_key=""
  [[ "$ssh_auth" == "password" ]] || _stored_ssh_key="$key_or_pass"

  state_set "
    .tunnel.method = \"pangolin\" |
    .tunnel.pangolin.enabled = true |
    .tunnel.pangolin.vps_host = $(_jq_arg "${vps_ip}") |
    .tunnel.pangolin.domain = $(_jq_arg "${pangolin_domain}") |
    .tunnel.pangolin.org_id = $(_jq_arg "${PANGOLIN_ORG_ID:-}") |
    .tunnel.pangolin.site_id = $(_jq_arg "${PANGOLIN_SITE_ID:-0}") |
    .tunnel.pangolin.role_id = $(_jq_arg "${PANGOLIN_ROLE_ID:-}") |
    .tunnel.pangolin.newt_id = $(_jq_arg "${NEWT_ID:-}") |
    .tunnel.pangolin.newt_secret = $(_jq_arg "${NEWT_SECRET:-}") |
    .tunnel.pangolin.ssh_user = $(_jq_arg "${ssh_user}") |
    .tunnel.pangolin.ssh_auth = $(_jq_arg "${ssh_auth}") |
    .tunnel.pangolin.ssh_key = $(_jq_arg "${_stored_ssh_key}") |
    .tunnel.pangolin.ssh_pass = \"\" |
    .tunnel.pangolin.admin_email = $(_jq_arg "${admin_email}")
  "

  if [[ "$ssh_auth" == "password" ]]; then
    log_warn "Note: SSH password not saved to state. Set up SSH key access for future management."
  fi

  log_ok "Pangolin setup complete"
  echo ""
  echo -e "  ${BOLD}Dashboard:${RESET} https://${pangolin_domain}"
  echo -e "  ${BOLD}Admin:${RESET}     ${admin_email}"
  echo -e "  ${BOLD}Org ID:${RESET}    ${PANGOLIN_ORG_ID:-manual}"
  echo -e "  ${BOLD}Site ID:${RESET}   ${PANGOLIN_SITE_ID:-manual}"
  echo ""
  echo -e "  ${BOLD}${YELLOW}Enterprise Edition license (free):${RESET}"
  echo -e "  Get a free key at ${CYAN}https://app.pangolin.net${RESET} → Licenses"
  echo -e "  Then activate at   ${CYAN}https://${pangolin_domain}/admin/license${RESET}"
  echo ""

  _pangolin_crowdsec_tip "$vps_ip" "$pangolin_domain"
}

#
# _pangolin_crowdsec_tip — post-setup tip for adding CrowdSec to the Pangolin VPS
# Called after Pangolin install completes. Non-blocking — just prints guidance.
#
_pangolin_crowdsec_tip() {
  local vps_ip="$1"
  local pangolin_domain="$2"

  cat <<EOF

  ${BOLD}${BLUE}── Optional: CrowdSec on your Pangolin VPS ──${RESET}

  Your Pangolin VPS is the real public-facing entry point — ${BOLD}this${RESET} is where
  CrowdSec should run, not your home server. It sees real attacker IPs and
  can block them before traffic ever enters the tunnel.

  Pangolin already runs Traefik internally, so CrowdSec integrates naturally.

  ${BOLD}To add CrowdSec to your Pangolin VPS:${RESET}

  1. SSH into your VPS:
     ${CYAN}ssh ${_PANG_SSH_USER:-root}@${vps_ip}${RESET}

  2. Add CrowdSec to the Pangolin compose:
     ${CYAN}cd /opt/pangolin${RESET}

     Add to docker-compose.yml:
     ${DIM}crowdsec:
       image: crowdsecurity/crowdsec:v1.8.2
       restart: unless-stopped
       volumes:
         - /opt/pangolin/logs:/logs:ro
         - /var/log:/var/log:ro
         - crowdsec_data:/var/lib/crowdsec/data
         - crowdsec_config:/etc/crowdsec
       environment:
         - COLLECTIONS=crowdsecurity/traefik crowdsecurity/http-cve crowdsecurity/linux
     traefik-bouncer:
       image: fbonalair/traefik-crowdsec-bouncer:0.5.0
       restart: unless-stopped
       environment:
         - CROWDSEC_BOUNCER_API_KEY=\${CROWDSEC_BOUNCER_API_KEY}
         - CROWDSEC_AGENT_HOST=crowdsec:8080${RESET}

  3. Generate the bouncer key and wire it in:
     ${CYAN}docker compose up -d crowdsec
     docker exec crowdsec cscli bouncers add traefik-bouncer${RESET}
     Then add the key to your .env and restart traefik-bouncer.

  4. Add the bouncer middleware to Pangolin's Traefik dynamic config.

  ${DIM}Skip this if you're using Cloudflare as your tunnel — Cloudflare's WAF
  already provides equivalent (and better) edge protection for free.${RESET}

EOF
}

# ─── Prompt for SSH credentials (sets PANGOLIN_SSH_* globals) ─────────────────

_pang_prompt_ssh_credentials() {
  # Headless mode: INSTALL_PANGOLIN_SSH_AUTH set via answers file
  if [[ -n "${INSTALL_PANGOLIN_SSH_AUTH:-}" ]]; then
    PANGOLIN_SSH_AUTH="${INSTALL_PANGOLIN_SSH_AUTH}"
    PANGOLIN_SSH_USER="${INSTALL_PANGOLIN_SSH_USER:-root}"
    if [[ "$PANGOLIN_SSH_AUTH" == "key" ]]; then
      PANGOLIN_SSH_KEY="${INSTALL_PANGOLIN_SSH_KEY:-$HOME/.ssh/id_rsa}"
      PANGOLIN_SSH_PASS=""
      log_sub "SSH auth: key (${PANGOLIN_SSH_KEY})  (answers file)"
    else
      PANGOLIN_SSH_PASS="${INSTALL_PANGOLIN_SSH_PASS:-}"
      PANGOLIN_SSH_KEY=""
      log_sub "SSH auth: password  (answers file)"
    fi
    return 0
  fi

  prompt_select "SSH authentication method:" \
    "SSH key (recommended)" \
    "Username and password"

  if [[ "$REPLY" == SSH\ key* ]]; then
    PANGOLIN_SSH_AUTH="key"
    prompt_input "SSH username" "root"
    PANGOLIN_SSH_USER="$REPLY"

    while true; do
      prompt_input "Path to SSH private key" "$HOME/.ssh/id_rsa"
      PANGOLIN_SSH_KEY="$REPLY"

      if [[ -f "$PANGOLIN_SSH_KEY" ]]; then
        break
      fi

      log_warn "SSH key not found: $PANGOLIN_SSH_KEY"
      log_blank
      prompt_select "What would you like to do?" \
        "Generate a new SSH key pair" \
        "Enter a different key path" \
        "Use password authentication instead"

      case "$REPLY" in
        "Generate a new SSH key pair")
          mkdir -p "$(dirname "$PANGOLIN_SSH_KEY")" 2>/dev/null || true
          if ssh-keygen -t ed25519 -f "$PANGOLIN_SSH_KEY" -N "" -C "portless-$(hostname)" \
              >> "${LOG_FILE}" 2>&1; then
            log_ok "SSH key pair created: $PANGOLIN_SSH_KEY"
            local pub_key
            pub_key=$(cat "${PANGOLIN_SSH_KEY}.pub")
            log_blank
            log_info "Add this public key to your VPS:"
            echo ""
            echo -e "  ${BOLD}${pub_key}${RESET}"
            echo ""
            log_info "How to add it:"
            log_info "  • VPS control panel / dashboard (Vultr, Hetzner, DigitalOcean, etc.)"
            log_info "  • Or paste it into ~/.ssh/authorized_keys on the VPS"
            log_info "  • Or: ssh-copy-id -i ${PANGOLIN_SSH_KEY}.pub ${PANGOLIN_SSH_USER}@<vps-ip>"
            log_blank
            prompt_yn "Press Y once you've added the key to the VPS and are ready to continue" "Y" || true
            break
          else
            log_error "Key generation failed — check permissions on $(dirname "$PANGOLIN_SSH_KEY")"
          fi
          ;;
        "Enter a different key path")
          # Loop back to prompt_input
          ;;
        "Use password authentication instead")
          PANGOLIN_SSH_AUTH="password"
          prompt_secret "SSH password"
          PANGOLIN_SSH_PASS="$REPLY"
          PANGOLIN_SSH_KEY=""
          return 0
          ;;
      esac
    done

    PANGOLIN_SSH_PASS=""
  else
    PANGOLIN_SSH_AUTH="password"
    prompt_input "SSH username" "root"
    PANGOLIN_SSH_USER="$REPLY"
    prompt_secret "SSH password"
    PANGOLIN_SSH_PASS="$REPLY"
    PANGOLIN_SSH_KEY=""
  fi
}

# ─── Add all installed apps to Pangolin ───────────────────────────────────────

pangolin_register_all_apps() {
  local apps
  apps=$(app_list_installed)
  [[ -n "$apps" ]] || return 0

  log_step "Registering apps with Pangolin"

  while IFS= read -r app; do
    [[ -n "$app" ]] || continue
    local subdomain host_port service_port lan_only
    subdomain=$(state_get ".apps[$(_jq_arg "$app")].subdomain")
    # Skip daemon / no-UI apps (e.g. watchtower) that have no HTTP subdomain
    [[ -n "$subdomain" ]] || continue
    lan_only=$(state_get ".apps[$(_jq_arg "$app")].lan_only // false")
    if [[ "$lan_only" == "true" ]]; then
      log_sub "  Skipping ${app} (LAN-only — expose later with: ./manage.sh security lan-only off ${app})"
      continue
    fi
    host_port=$(state_get ".apps[\"$app\"].port")
    # Since 0.8.14 Newt reaches containers directly by container name, so it
    # must target the container's internal APP_SERVICE_PORT (e.g. 80 for
    # audiobookshelf), not the host port (8097).
    service_port=$(app_service_port "$app" "$host_port")
    [[ -n "$service_port" && "$service_port" != "0" ]] || continue

    local internal_port
    internal_port=$(pangolin_alloc_port)

    local resource_id
    if resource_id=$(pangolin_register_resource "$app" "$subdomain" "$service_port" "$internal_port"); then
      app_state_set_pangolin "$app" "$resource_id" "$internal_port"
    else
      log_warn "Skipping Pangolin registration for $app (retry with: ./manage.sh pangolin add $app)"
    fi
  done <<< "$apps"

  # Restart Pangolin + Newt to pick up new resources
  pangolin_restart

  # Ensure all resources are accessible to the admin user
  local admin_email
  admin_email=$(state_get '.tunnel.pangolin.admin_email' 2>/dev/null || true)
  log_sub "Verifying database access grants for all resources..."
  pangolin_repair_db "${admin_email:-}" || true
}

# ─── Repair Pangolin database access grants ────────────────────────────────────
#
# pangolin_repair_db [admin_email]
#
# Runs repair_pangolin_db.cjs inside the Pangolin container to fix missing
# access-control entries (userOrgs, roleSites, userSites, roleResources).
# Safe to run multiple times — all operations are INSERT OR IGNORE / UPDATE.
#
pangolin_repair_db() {
  local admin_email="${1:-}"

  local vps_host ssh_user ssh_auth ssh_key ssh_pass
  vps_host=$(state_get '.tunnel.pangolin.vps_host')
  ssh_user=$(state_get '.tunnel.pangolin.ssh_user')
  ssh_auth=$(state_get '.tunnel.pangolin.ssh_auth')
  ssh_key=$(state_get '.tunnel.pangolin.ssh_key')
  ssh_pass=$(state_get '.tunnel.pangolin.ssh_pass')
  ssh_user="${ssh_user:-root}"
  ssh_auth="${ssh_auth:-key}"
  ssh_key="${ssh_key:-$HOME/.ssh/id_rsa}"

  [[ -n "$vps_host" ]] || { log_warn "Pangolin VPS not configured — skipping DB repair"; return 0; }

  if [[ -z "$_PANG_VPS_HOST" || "$_PANG_VPS_HOST" != "$vps_host" ]]; then
    if [[ "$ssh_auth" == "password" ]]; then
      _pang_init_connection "$vps_host" "$ssh_user" "password" "$ssh_pass"
    else
      _pang_init_connection "$vps_host" "$ssh_user" "key" "$ssh_key"
    fi
  fi

  [[ -f "$REPAIR_DB_SCRIPT" ]] || { log_warn "repair_pangolin_db.cjs not found at $REPAIR_DB_SCRIPT"; return 1; }

  local email_arg=""
  if [[ -n "$admin_email" ]]; then
    validate_email "$admin_email" || { log_warn "Invalid admin email in state: $admin_email"; return 1; }
    email_arg="--email '${admin_email}'"
  fi

  local repair_output
  repair_output=$(_pang_run_cjs "$REPAIR_DB_SCRIPT" "${email_arg} 2>&1" 2>/dev/null) || true

  echo "$repair_output" >> "${LOG_FILE}"

  # Display results with colour-coded prefixes
  local had_fix=false
  while IFS= read -r line; do
    case "$line" in
      FIXED:*)          log_ok    "${line#FIXED: }"; had_fix=true ;;
      WARNING:*)        log_warn  "${line#WARNING: }" ;;
      "ERROR: "*)       log_error "${line#ERROR: }" ;;
      INFO:*)           log_sub   "${line#INFO: }" ;;
      REPAIR_COMPLETE*) ;;
    esac
  done <<< "$repair_output"

  local summary
  summary=$(echo "$repair_output" | grep "^REPAIR_COMPLETE" || true)
  if [[ -n "$summary" ]]; then
    local n_fixed n_issues
    n_fixed=$(echo  "$summary" | grep -o 'fixed=[0-9]*'  | cut -d= -f2)
    n_issues=$(echo "$summary" | grep -o 'issues=[0-9]*' | cut -d= -f2)
    if [[ "$n_fixed" -gt 0 ]]; then
      log_ok "DB repair: ${n_fixed} issue(s) fixed, ${n_issues} remaining"
    elif [[ "$n_issues" -gt 0 ]]; then
      log_warn "DB repair: ${n_issues} issue(s) could not be fixed automatically"
    else
      log_ok "DB repair: no issues found"
    fi
  else
    log_warn "DB repair script did not complete cleanly — check ${LOG_FILE}"
  fi
}

# ─── Diagnose Pangolin routing (404 debugging) ────────────────────────────────
#
# pangolin_diagnose
#
pangolin_diagnose() {
  _pang_init_ssh_from_state

  [[ -f "$DIAGNOSE_SCRIPT" ]] || { log_warn "diagnose_pangolin.cjs not found"; return 1; }

  local output
  output=$(_pang_run_cjs "$DIAGNOSE_SCRIPT" "2>&1" 2>/dev/null) || true

  echo "$output"
}

# ─── Fix 404 errors on Pangolin resources ──────────────────────────────────────
#
# pangolin_fix_404 [--dry-run]
#
# Fixes: method=https→http, enableProxy, enabled, domain linking
#
pangolin_fix_404() {
  local dry_run="${1:-}"
  local extra_arg=""
  [[ "$dry_run" == "--dry-run" ]] && extra_arg="--dry-run"

  _pang_init_ssh_from_state

  [[ -f "$FIX_404_SCRIPT" ]] || { log_warn "fix_404.cjs not found"; return 1; }

  log_step "Fixing 404 causes in Pangolin database${extra_arg:+ (dry run)}"

  local output
  output=$(_pang_run_cjs "$FIX_404_SCRIPT" "${extra_arg} 2>&1" 2>/dev/null) || true

  echo "$output" >> "${LOG_FILE}"

  while IFS= read -r line; do
    case "$line" in
      "FIXED "*)       log_ok   "${line#FIXED }" ;;
      WARNING:*)       log_warn "${line#WARNING: }" ;;
      "DRY RUN"*)      log_info "$line" ;;
      FIX_COMPLETE*)
        local changes
        changes=$(echo "$line" | grep -o 'changes=[0-9]*' | cut -d= -f2)
        [[ "$changes" -gt 0 ]] && log_ok "Applied ${changes} fix(es)" || log_ok "No changes needed"
        ;;
      "")              ;;
      *)               log_sub "$line" ;;
    esac
  done <<< "$output"

  if [[ -z "$dry_run" ]]; then
    log_sub "Restarting Pangolin to pick up changes..."
    pangolin_restart
    log_ok "Done — try accessing your apps again"
  fi
}

# ─── Comprehensive fix (UI redirect loop, 404s, domains, roleResources) ────────
#
# pangolin_fix_all [--dry-run]
#
# Runs fix_pangolin.cjs which applies all fixes in one pass:
#   - isShareableSite=0 (stops the UI /resources/proxy redirect loop)
#   - enableProxy=1, enabled=1, targets.method=http
#   - domains table creation and linking
#   - roleResources admin grants
#
pangolin_fix_all() {
  local mode="${1:-}"
  local extra_arg=""
  case "$mode" in
    --dry-run) extra_arg="--dry-run" ;;
    --force)   extra_arg="--force" ;;   # fixes 2-4 only touch existing rows with --force
    "")        ;;
    *)         die "Usage: manage.sh pangolin fix-all [--dry-run|--force]" ;;
  esac

  _pang_init_ssh_from_state

  [[ -f "$FIX_PANGOLIN_SCRIPT" ]] || { log_warn "fix_pangolin.cjs not found"; return 1; }

  log_step "Running comprehensive Pangolin fix${extra_arg:+ (${extra_arg#--})}"

  local output
  output=$(_pang_run_cjs "$FIX_PANGOLIN_SCRIPT" "${extra_arg} 2>&1" 2>/dev/null) || true

  echo "$output" >> "${LOG_FILE}"

  while IFS= read -r line; do
    case "$line" in
      "FIXED "*)       log_ok   "${line#FIXED }" ;;
      "OK "*)          log_sub  "${line#OK }" ;;
      WARNING:*)       log_warn "${line#WARNING: }" ;;
      "DRY RUN"*)      log_info "$line" ;;
      FIX_COMPLETE*)
        local changes
        changes=$(echo "$line" | grep -o 'changes=[0-9]*' | cut -d= -f2)
        [[ "$changes" -gt 0 ]] && log_ok "Applied ${changes} fix(es)" || log_ok "No changes needed"
        ;;
      "")              ;;
      *)               log_sub "$line" ;;
    esac
  done <<< "$output"

  if [[ "$mode" != "--dry-run" ]]; then
    log_sub "Restarting Pangolin to pick up changes..."
    pangolin_restart
    log_ok "Done — reload https://pangolin.${_domain:-yourdomain} in your browser"
  fi
}

# ─── Per-resource auth (SSO on/off) ───────────────────────────────────────────
#
# pangolin_set_resource_auth <resource_id> <0|1>
#
# Enables (1) or disables (0) Pangolin SSO authentication for a resource.
# Works by running set_resource_auth.cjs inside the pangolin container.
#
pangolin_set_resource_auth() {
  local resource_id="$1"
  local sso_val="$2"   # 0 or 1

  [[ -n "$resource_id" ]] || { log_error "pangolin_set_resource_auth: resource_id required"; return 1; }
  [[ "$sso_val" == "0" || "$sso_val" == "1" ]] || { log_error "pangolin_set_resource_auth: sso_val must be 0 or 1"; return 1; }

  [[ -f "$SET_AUTH_SCRIPT" ]] || { log_warn "set_resource_auth.cjs not found"; return 1; }

  [[ "$resource_id" =~ ^[0-9]+$ ]] || { log_error "pangolin_set_resource_auth: resource_id must be numeric"; return 1; }

  local output
  output=$(_pang_run_cjs "$SET_AUTH_SCRIPT" \
    "--resource-id '${resource_id}' --sso '${sso_val}' 2>&1" 2>/dev/null) || true

  if echo "$output" | grep -q "AUTH_SET"; then
    local label
    label=$(echo "$output" | grep -o 'name="[^"]*"' | cut -d'"' -f2)
    if [[ "$sso_val" == "1" ]]; then
      log_ok "${label:-resource $resource_id}: SSO auth enabled"
    else
      log_ok "${label:-resource $resource_id}: SSO auth disabled (public access)"
    fi
    return 0
  else
    log_warn "Unexpected output from set_resource_auth: $output"
    return 1
  fi
}

#
# pangolin_set_app_auth <app_name> <on|off>
#
# High-level: looks up the app's resource_id from state, calls
# pangolin_set_resource_auth, then updates state.
#
pangolin_set_app_auth() {
  local app="$1"
  local setting="$2"   # "on" or "off"

  local resource_id
  resource_id=$(state_get ".apps[\"$app\"].pangolin_resource_id")
  [[ -n "$resource_id" && "$resource_id" != "null" ]] \
    || { log_warn "$app has no Pangolin resource registered"; return 1; }

  local sso_val
  [[ "$setting" == "on" ]] && sso_val=1 || sso_val=0

  pangolin_set_resource_auth "$resource_id" "$sso_val" || return 1

  # Persist to state
  state_set ".apps[$(_jq_arg "$app")].pangolin_sso = $([ "$sso_val" = "1" ] && echo "true" || echo "false")"
}

#
# pangolin_list_app_auth
#
# Prints a table of all Pangolin-exposed apps and their current auth setting.
#
pangolin_list_app_auth() {
  echo ""
  printf "  %-20s %-12s %-10s\n" "APP" "RESOURCE ID" "SSO AUTH"
  printf "  %-20s %-12s %-10s\n" "---" "-----------" "--------"
  while IFS=$'\t' read -r app resource_id sso; do
    local auth_label
    [[ "$sso" == "true" ]] && auth_label="${GREEN}on${RESET}" || auth_label="${DIM}off${RESET}"
    printf "  %-20s %-12s " "$app" "$resource_id"
    echo -e "$auth_label"
  done < <(state_get \
    '.apps | to_entries[]
     | select(.value.pangolin_resource_id != null)
     | [.key, (.value.pangolin_resource_id | tostring), (.value.pangolin_sso // "false" | tostring)]
     | @tsv' 2>/dev/null)
  echo ""
}

# ─── Tunnel health check ───────────────────────────────────────────────────────
#
# pangolin_check_tunnel_health
#
# Checks: local Newt container, Pangolin VPS reachability, site online status
#
pangolin_check_tunnel_health() {
  log_step "Pangolin Tunnel Health"

  local vps_host domain site_id
  vps_host=$(state_get '.tunnel.pangolin.vps_host')
  domain=$(state_get '.tunnel.pangolin.domain')
  site_id=$(state_get '.tunnel.pangolin.site_id')

  # 1. Local Newt container
  echo -e "\n  ${BOLD}Newt tunnel client (local):${RESET}"
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^newt$'; then
    local newt_status
    newt_status=$(docker inspect --format '{{.State.Status}}' newt 2>/dev/null || echo "unknown")
    log_ok "  Newt container: ${newt_status}"
  else
    log_error "  Newt container: NOT running"
    log_info "  Fix: docker compose -f <compose_file> up -d newt"
    local dockerdir hostname compose_file
    dockerdir=$(state_get '.dockerdir')
    hostname=$(state_get '.hostname')
    compose_file="${dockerdir}/docker-compose-${hostname}.yml"
    [[ -f "$compose_file" ]] && log_info "  File: $compose_file"
  fi

  # 2. Pangolin VPS reachability
  echo ""
  echo -e "  ${BOLD}Pangolin VPS:${RESET}"
  if [[ -n "$domain" ]]; then
    if curl -sf --max-time 8 "https://${domain}/api/v1/" &>/dev/null 2>&1; then
      log_ok "  Pangolin API reachable at https://${domain}"
    else
      log_warn "  Pangolin API unreachable at https://${domain}"
      log_info "  Check DNS, firewall, and Pangolin container status on VPS"
    fi
  elif [[ -n "$vps_host" ]]; then
    if curl -sf --max-time 8 "http://${vps_host}:3001/api/v1/" &>/dev/null 2>&1; then
      log_ok "  Pangolin health endpoint reachable on VPS ${vps_host}"
    else
      log_warn "  Cannot reach Pangolin health endpoint on ${vps_host}:3001"
    fi
  fi

  # 3. Site online status (via SSH)
  echo ""
  echo -e "  ${BOLD}Site connectivity:${RESET}"
  if [[ -n "$site_id" && -n "$vps_host" ]]; then
    local ssh_user ssh_auth ssh_key ssh_pass
    ssh_user=$(state_get '.tunnel.pangolin.ssh_user')
    ssh_auth=$(state_get '.tunnel.pangolin.ssh_auth')
    ssh_key=$(state_get '.tunnel.pangolin.ssh_key')
    ssh_pass=$(state_get '.tunnel.pangolin.ssh_pass')
    ssh_user="${ssh_user:-root}"
    ssh_auth="${ssh_auth:-key}"
    ssh_key="${ssh_key:-$HOME/.ssh/id_rsa}"

    if [[ -z "$_PANG_VPS_HOST" || "$_PANG_VPS_HOST" != "$vps_host" ]]; then
      if [[ "$ssh_auth" == "password" ]]; then
        _pang_init_connection "$vps_host" "$ssh_user" "password" "$ssh_pass"
      else
        _pang_init_connection "$vps_host" "$ssh_user" "key" "$ssh_key"
      fi
    fi

    local online_status
    online_status=$(_pang_ssh \
      "sudo docker exec pangolin node -e \"
        const db=require('/app/node_modules/better-sqlite3')('/app/config/db/db.sqlite');
        const row=db.prepare('SELECT name,online FROM sites WHERE siteId=?').get(${site_id});
        console.log(row ? (row.online ? 'online' : 'offline') + ':' + row.name : 'not_found');
        db.close();
      \"" 2>/dev/null || echo "error")

    case "$online_status" in
      online:*)
        log_ok "  Site '${online_status#online:}' (id=${site_id}): ONLINE — tunnel active"
        ;;
      offline:*)
        log_error "  Site '${online_status#offline:}' (id=${site_id}): OFFLINE — Newt not connected"
        log_info "  Check: docker logs newt"
        log_info "  Check: ssh ${ssh_user}@${vps_host} 'sudo docker logs pangolin | tail -20'"
        ;;
      not_found)
        log_warn "  Site id=${site_id} not found in Pangolin DB — re-run setup"
        ;;
      *)
        log_warn "  Could not query site status (SSH error or Pangolin not running)"
        ;;
    esac
  fi

  echo ""
}
