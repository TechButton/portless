#!/usr/bin/env bash
# lib/traefik.sh — Traefik setup wizard, compose generation, and dynamic rule generation

[[ -n "$PORTLESS_COMMON_LOADED" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# docker.sh provides app_upstream_host / app_service_port for traefik_gen_rule
[[ -n "${PORTLESS_DOCKER_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/docker.sh"
PORTLESS_TRAEFIK_LOADED=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Reference templates (used by manage.sh regen for manual rule creation)
TRAEFIK_TMPL_NOAUTH="${REPO_ROOT}/templates/traefik/app-noauth.yml.tmpl"
TRAEFIK_TMPL_TINYAUTH="${REPO_ROOT}/templates/traefik/app-tinyauth.yml.tmpl"
TRAEFIK_TMPL_BASICAUTH="${REPO_ROOT}/templates/traefik/app-basic-auth.yml.tmpl"

# Defaults — overridden from state during setup
TRAEFIK_ACCESS_MODE="${TRAEFIK_ACCESS_MODE:-hybrid}"
# Left empty (not defaulted here): a non-empty value overrides state in
# traefik_auth_system(), so defaulting it at source time made manage.sh treat
# every install as TinyAuth regardless of what the user picked.
TRAEFIK_AUTH_SYSTEM="${TRAEFIK_AUTH_SYSTEM:-}"
TRAEFIK_CROWDSEC_ENABLED="${TRAEFIK_CROWDSEC_ENABLED:-false}"

# ══════════════════════════════════════════════════════════════════════════════
# WIZARD — Access mode, auth system, CrowdSec
# ══════════════════════════════════════════════════════════════════════════════

#
# traefik_setup_wizard — ask user for access mode (local vs hybrid)
# Sets: TRAEFIK_ACCESS_MODE, writes to state
#
# Default auth system when state doesn't record one. Every reader must use
# traefik_auth_system() — install.sh used to default to "tinyauth" when
# writing the compose file but "none" when creating secrets, so a state file
# without .traefik.auth_system produced a TinyAuth container with no users.
TRAEFIK_DEFAULT_AUTH_SYSTEM="tinyauth"

# traefik_auth_system — the effective auth system (wizard choice, then state, then default)
traefik_auth_system() {
  if [[ -n "${TRAEFIK_AUTH_SYSTEM:-}" ]]; then
    printf '%s' "$TRAEFIK_AUTH_SYSTEM"
    return 0
  fi
  local v
  v=$(state_get '.traefik.auth_system' 2>/dev/null || true)
  printf '%s' "${v:-$TRAEFIK_DEFAULT_AUTH_SYSTEM}"
}

traefik_setup_wizard() {
  echo ""
  log_step "Traefik Access Mode"

  cat <<EOF

  ${BOLD}How will you access your services?${RESET}

  ${CYAN}1) Hybrid — LAN + remote (recommended)${RESET}
     • LAN access on port ${BOLD}443${RESET}  (fast, direct, always works)
     • Remote access on port ${BOLD}444${RESET} via your tunnel (Pangolin / Cloudflare)
     • Apps can be restricted to LAN-only or available both ways
     • ${DIM}This is what most homelabs use${RESET}

  ${CYAN}2) Local only${RESET}
     • LAN access on port ${BOLD}443${RESET} only
     • No external entrypoint — add remote access later
     • ${DIM}Good if you only need access inside your home network${RESET}

EOF

  prompt_select "Access mode:" \
    "Hybrid — LAN + remote access (recommended)" \
    "Local only — LAN access only"

  if [[ "$REPLY" == Hybrid* ]]; then
    TRAEFIK_ACCESS_MODE="hybrid"
    state_set ".traefik.access_mode = \"hybrid\""
    log_ok "Hybrid mode: LAN (:443) + remote (:444)"
    log_info "Tunnel provider will connect to port 444 on this server."
  else
    TRAEFIK_ACCESS_MODE="local"
    state_set ".traefik.access_mode = \"local\""
    log_ok "Local only mode: LAN (:443)"
    log_info "Remote access can be added later with: ./manage.sh tunnel setup"
  fi
}

#
# traefik_select_auth — choose authentication system
# Sets: TRAEFIK_AUTH_SYSTEM, writes to state
#
traefik_select_auth() {
  echo ""
  log_step "Authentication Layer"

  cat <<EOF

  An authentication layer protects all your services with a single login.
  Without one, anyone who can reach a URL can access the app behind it.

  ${CYAN}1) TinyAuth (recommended)${RESET}
     • Self-hosted single sign-on — one login protects all apps
     • Local user accounts + optional GitHub/Google OAuth
     • Optional 2FA support
     • Lightweight: single container, ~50 MB RAM
     • ${DIM}Docs: https://tinyauth.app${RESET}

  ${CYAN}2) Basic Auth${RESET}
     • Username/password prompt built into Traefik
     • Simple but no SSO — each browser session prompts separately
     • No extra container required

  ${CYAN}3) None${RESET}
     • No authentication layer added
     • ${YELLOW}Only safe for LAN-only setups or apps with built-in auth${RESET}

EOF

  prompt_select "Authentication system:" \
    "TinyAuth — self-hosted SSO (recommended)" \
    "Basic Auth — simple username/password" \
    "None — no auth layer"

  case "$REPLY" in
    TinyAuth*)
      TRAEFIK_AUTH_SYSTEM="tinyauth"
      state_set ".traefik.auth_system = \"tinyauth\""
      log_ok "TinyAuth selected"
      ;;
    Basic*)
      TRAEFIK_AUTH_SYSTEM="basic"
      state_set ".traefik.auth_system = \"basic\""
      log_ok "Basic Auth selected"
      if [[ "${TRAEFIK_ACCESS_MODE}" == "hybrid" ]]; then
        log_warn "Basic Auth credentials will be asked for every new browser session."
        log_warn "Consider upgrading to TinyAuth for a better experience."
      fi
      ;;
    None*)
      TRAEFIK_AUTH_SYSTEM="none"
      state_set ".traefik.auth_system = \"none\""
      if [[ "${TRAEFIK_ACCESS_MODE}" == "hybrid" ]]; then
        log_warn "No auth selected with remote access enabled."
        log_warn "Your apps will be publicly accessible to anyone with the URL!"
        log_warn "You can add TinyAuth later: ./manage.sh security auth"
      fi
      ;;
  esac
}

#
# traefik_ask_crowdsec — offer CrowdSec intrusion prevention
# Sets: TRAEFIK_CROWDSEC_ENABLED, writes to state
#
# Behaviour varies by tunnel type:
#   pangolin/cloudflare — home server only sees tunnel IP, not real attacker IPs.
#                         CrowdSec is more useful on the VPS. Shown as optional/off.
#   tailscale/headscale/netbird — private VPN mesh, no public exposure at all.
#                         CrowdSec provides no benefit here; silently skipped.
#   none (local only)  — if someone is doing direct port-forwarding, real IPs are
#                         visible and CrowdSec is genuinely useful. Prompted normally.
#
traefik_ask_crowdsec() {
  # Read tunnel method — set by phase5 before this is called
  local tunnel_method="${TUNNEL_METHOD:-$(state_get '.tunnel.method // "none"')}"

  # ── VPN mesh: no public ports at all — CrowdSec adds nothing ─────────────────
  if [[ "$tunnel_method" == "tailscale" || "$tunnel_method" == "headscale" || "$tunnel_method" == "netbird" ]]; then
    TRAEFIK_CROWDSEC_ENABLED="false"
    state_set ".traefik.crowdsec_enabled = false"
    return 0
  fi

  echo ""
  log_step "Intrusion Prevention (CrowdSec)"

  # ── Proxy tunnel (Pangolin/Cloudflare): better on the VPS / Cloudflare WAF ──
  if [[ "$tunnel_method" == "pangolin" || "$tunnel_method" == "cloudflare" ]]; then
    # In Express mode (default) or when INSTALL_CROWDSEC is not explicitly Y,
    # skip CrowdSec automatically — the home server only sees tunnel IPs.
    if [[ "${INSTALL_CROWDSEC:-}" =~ ^[Yy]$ ]]; then
      TRAEFIK_CROWDSEC_ENABLED="true"
      state_set ".traefik.crowdsec_enabled = true"
      log_ok "CrowdSec enabled (answers file)"
      return 0
    elif [[ "${PORTLESS_ADVANCED:-0}" != "1" ]]; then
      TRAEFIK_CROWDSEC_ENABLED="false"
      state_set ".traefik.crowdsec_enabled = false"
      log_sub "CrowdSec skipped on home server (edge protection belongs on ${tunnel_method})"
      return 0
    fi

    if [[ "$tunnel_method" == "pangolin" ]]; then
      cat <<EOF

  ${BOLD}You're using Pangolin — your home server has no direct internet exposure.${RESET}

  All traffic arrives through the WireGuard tunnel from your VPS. This means
  Traefik on this home server only sees the ${BOLD}tunnel IP${RESET}, not real attacker IPs.
  CrowdSec on this machine would have nothing meaningful to block.

  ${BOLD}CrowdSec is much more effective on your Pangolin VPS${RESET}, where the real public
  IPs are visible. See the post-install notes for how to add it there.

  ${DIM}You can still install CrowdSec here for defence-in-depth (e.g. if you ever
  add direct port-forwards later), but it's not recommended for this setup.${RESET}

EOF
    else
      # Cloudflare Tunnel
      cat <<EOF

  ${BOLD}You're using Cloudflare Tunnel — Cloudflare already handles edge protection.${RESET}

  Cloudflare's network blocks bots, DDoS, and known malicious IPs before
  traffic ever reaches your server. CrowdSec on this home server would only
  see Cloudflare's edge IPs, not real attacker IPs — so it can't act on them.

  ${DIM}You can still install CrowdSec here for defence-in-depth, but it's not
  recommended or useful for this setup.${RESET}

EOF
    fi

    if ans_prompt_yn "CROWDSEC" "Install CrowdSec on this home server anyway? (not recommended)" "N"; then
      TRAEFIK_CROWDSEC_ENABLED="true"
      state_set ".traefik.crowdsec_enabled = true"
      log_ok "CrowdSec will be installed"
      log_info "After deploy, run: ./manage.sh security crowdsec-setup"
    else
      TRAEFIK_CROWDSEC_ENABLED="false"
      state_set ".traefik.crowdsec_enabled = false"
      log_ok "CrowdSec skipped (recommended for this setup)"
    fi
    return 0
  fi

  # ── No tunnel / local only ──────────────────────────────────────────────────
  if [[ -n "${INSTALL_CROWDSEC:-}" ]]; then
    if [[ "${INSTALL_CROWDSEC^^}" == "Y" ]]; then
      TRAEFIK_CROWDSEC_ENABLED="true"
      state_set ".traefik.crowdsec_enabled = true"
      log_ok "CrowdSec enabled (answers file)"
    else
      TRAEFIK_CROWDSEC_ENABLED="false"
      state_set ".traefik.crowdsec_enabled = false"
      log_sub "CrowdSec skipped (answers file)"
    fi
    return 0
  fi

  if [[ "${PORTLESS_ADVANCED:-0}" != "1" ]]; then
    TRAEFIK_CROWDSEC_ENABLED="false"
    state_set ".traefik.crowdsec_enabled = false"
    log_sub "CrowdSec skipped for LAN-only setup (enable later: ./manage.sh security crowdsec-setup)"
    return 0
  fi

  cat <<EOF

  ${BOLD}CrowdSec${RESET} is a free, open-source intrusion prevention system.
  It watches your Traefik access logs and automatically blocks IPs that
  match known attack patterns — using threat intelligence from millions
  of servers worldwide.

  ${GREEN}✓${RESET}  Blocks bots, scanners, and brute-force attacks automatically
  ${GREEN}✓${RESET}  Community-sourced blocklist (updated continuously)
  ${GREEN}✓${RESET}  Free and open-source — no account required for basic use
  ${DIM}   Adds ~100 MB RAM. Requires a one-time API key setup after install.${RESET}

EOF

  if ans_prompt_yn "CROWDSEC" "Enable CrowdSec intrusion prevention?" "Y"; then
    TRAEFIK_CROWDSEC_ENABLED="true"
    state_set ".traefik.crowdsec_enabled = true"
    log_ok "CrowdSec will be installed"
    log_info "After deploy, run: ./manage.sh security crowdsec-setup  (generates API key)"
  else
    TRAEFIK_CROWDSEC_ENABLED="false"
    state_set ".traefik.crowdsec_enabled = false"
    log_info "CrowdSec skipped — add later with: ./manage.sh security crowdsec-setup"
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
# COMPOSE SERVICE GENERATION
# ══════════════════════════════════════════════════════════════════════════════

#
# traefik_write_compose_service <compose_file> [access_mode] [auth_system]
#
# Appends socket-proxy + traefik service blocks to the compose file.
# Entrypoints depend on access_mode: local (443/80 only) or hybrid (443/80 + 444/81).
#
traefik_write_compose_service() {
  local compose_file="$1"
  local access_mode="${2:-${TRAEFIK_ACCESS_MODE:-hybrid}}"
  local auth_system="${3:-${TRAEFIK_AUTH_SYSTEM:-tinyauth}}"

  local traefik_chain
  case "$auth_system" in
    tinyauth) traefik_chain="chain-tinyauth" ;;
    basic)    traefik_chain="chain-basic-auth" ;;
    *)        traefik_chain="chain-no-auth" ;;
  esac

  log_sub "Generating socket-proxy and Traefik service definitions..."

  # ── Socket Proxy ────────────────────────────────────────────────────────────
  cat >> "$compose_file" <<'EOF'

  ########## SOCKET PROXY ##########
  socket-proxy:
    container_name: socket-proxy
    image: lscr.io/linuxserver/socket-proxy:${SOCKET_PROXY_VERSION_PIN:-3.4.8}
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
    read_only: true
    networks:
      socket_proxy:
        ipv4_address: 192.168.91.254
    # Read-only (GET) API for Traefik, dashboards and log viewers. POST stays
    # off: anything on the socket_proxy network can reach this, and
    # POST /containers/create is root-equivalent. Apps that genuinely need
    # write access get their own proxy on a private network (watchtower).
    environment:
      - CONTAINERS=1
      - POST=0
      - NETWORKS=1
      - SERVICES=0
      - TASKS=0
      - IMAGES=1   # GET only — WUD / Portainer image info
      - INFO=1     # GET only — Dozzle, Portainer
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    tmpfs:
      - /run
EOF

  # ── Traefik — entrypoints vary by access mode ───────────────────────────────
  local ports_block entrypoint_cmds forwardedheaders_cmds tls_cmds

  if [[ "$access_mode" == "hybrid" ]]; then
    ports_block='    ports:
      - "80:80"
      - "81:81"
      - "443:443"
      - "444:444"'
    entrypoint_cmds='      - --entrypoints.web-internal.address=:80
      - --entrypoints.web-external.address=:81
      - --entrypoints.web-tunnel.address=:82
      - --entrypoints.websecure-internal.address=:443
      - --entrypoints.websecure-external.address=:444
      - --entrypoints.web-internal.http.redirections.entrypoint.to=websecure-internal
      - --entrypoints.web-internal.http.redirections.entrypoint.scheme=https
      - --entrypoints.web-internal.http.redirections.entrypoint.permanent=true
      - --entrypoints.web-external.http.redirections.entrypoint.to=websecure-external
      - --entrypoints.web-external.http.redirections.entrypoint.scheme=https
      - --entrypoints.web-external.http.redirections.entrypoint.permanent=true'
    forwardedheaders_cmds='      - --entrypoints.web-tunnel.forwardedHeaders.trustedIPs=${CLOUDFLARE_IPS},${LOCAL_IPS}
      - --entrypoints.websecure-internal.forwardedHeaders.trustedIPs=${CLOUDFLARE_IPS},${LOCAL_IPS}
      - --entrypoints.websecure-external.forwardedHeaders.trustedIPs=${CLOUDFLARE_IPS},${LOCAL_IPS}'
    tls_cmds='      - --entrypoints.websecure-internal.http.tls=true
      - --entrypoints.websecure-internal.http.tls.certresolver=dns-cloudflare
      - --entrypoints.websecure-internal.http.tls.options=tls-opts@file
      - --entrypoints.websecure-internal.http.tls.domains[0].main=${DOMAINNAME_1}
      - --entrypoints.websecure-internal.http.tls.domains[0].sans=*.${DOMAINNAME_1}
      - --entrypoints.websecure-external.http.tls=true
      - --entrypoints.websecure-external.http.tls.certresolver=dns-cloudflare
      - --entrypoints.websecure-external.http.tls.options=tls-opts@file
      - --entrypoints.websecure-external.http.tls.domains[0].main=${DOMAINNAME_1}
      - --entrypoints.websecure-external.http.tls.domains[0].sans=*.${DOMAINNAME_1}'
  else
    # local mode — single entrypoint pair
    ports_block='    ports:
      - "80:80"
      - "443:443"'
    entrypoint_cmds='      - --entrypoints.web-internal.address=:80
      - --entrypoints.websecure-internal.address=:443
      - --entrypoints.web-internal.http.redirections.entrypoint.to=websecure-internal
      - --entrypoints.web-internal.http.redirections.entrypoint.scheme=https
      - --entrypoints.web-internal.http.redirections.entrypoint.permanent=true'
    forwardedheaders_cmds='      - --entrypoints.websecure-internal.forwardedHeaders.trustedIPs=${CLOUDFLARE_IPS},${LOCAL_IPS}'
    tls_cmds='      - --entrypoints.websecure-internal.http.tls=true
      - --entrypoints.websecure-internal.http.tls.certresolver=dns-cloudflare
      - --entrypoints.websecure-internal.http.tls.options=tls-opts@file
      - --entrypoints.websecure-internal.http.tls.domains[0].main=${DOMAINNAME_1}
      - --entrypoints.websecure-internal.http.tls.domains[0].sans=*.${DOMAINNAME_1}'
  fi

  cat >> "$compose_file" <<EOF

  ########## TRAEFIK ##########
  traefik:
    container_name: traefik
    image: traefik:\${TRAEFIK_VERSION_PIN:-v3.8.0}
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
    depends_on:
      - socket-proxy
    networks:
      t3_proxy:
        ipv4_address: 192.168.90.254
      socket_proxy:
      default:   # reach app containers by name — apps are no longer published on host ports
${ports_block}
    command:
      - --global.checkNewVersion=true
      - --global.sendAnonymousUsage=false
      - --api=true
      - --api.dashboard=true
      - --log=true
      - --log.filePath=/logs/traefik.log
      - --log.level=INFO
      - --accessLog=true
      - --accessLog.filePath=/logs/access.log
      - --accessLog.bufferingSize=100
      - --accessLog.filters.statusCodes=204-299,400-499,500-599
      - --providers.docker=true
      - --providers.docker.endpoint=tcp://socket-proxy:2375
      - --providers.docker.exposedByDefault=false
      - --providers.docker.network=t3_proxy
      - --providers.file.directory=/rules
      - --providers.file.watch=true
      - --certificatesResolvers.dns-cloudflare.acme.storage=/acme.json
      - --certificatesResolvers.dns-cloudflare.acme.dnsChallenge.provider=cloudflare
      - --certificatesResolvers.dns-cloudflare.acme.dnsChallenge.resolvers=1.1.1.1:53,1.0.0.1:53
      - --certificatesResolvers.dns-cloudflare.acme.dnsChallenge.propagation.delayBeforeChecks=15
${entrypoint_cmds}
${forwardedheaders_cmds}
${tls_cmds}
    volumes:
      - \${DOCKERDIR}/appdata/traefik3/rules/\${HOSTNAME}:/rules
      - \${DOCKERDIR}/appdata/traefik3/acme/acme.json:/acme.json
      - \${DOCKERDIR}/logs/\${HOSTNAME}/traefik:/logs
    environment:
      - TZ=\${TZ}
      - CF_DNS_API_TOKEN_FILE=/run/secrets/cf_dns_api_token
      - DOMAINNAME_1
    secrets:
      - cf_dns_api_token
      - basic_auth_credentials
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.traefik-rtr.entrypoints=websecure-internal"
      - "traefik.http.routers.traefik-rtr.rule=Host(\`traefik.\${DOMAINNAME_1}\`)"
      - "traefik.http.routers.traefik-rtr.service=api@internal"
      - "traefik.http.routers.traefik-rtr.middlewares=${traefik_chain}@file"
EOF

  log_ok "Traefik service added (mode: ${access_mode}, auth: ${auth_system})"
}

#
# crowdsec_write_compose_service <compose_file>
#
# Appends CrowdSec + traefik-bouncer service blocks to the compose file.
#
crowdsec_write_compose_service() {
  local compose_file="$1"

  log_sub "Adding CrowdSec + Traefik bouncer services..."

  cat >> "$compose_file" <<'EOF'

  ########## CROWDSEC ##########
  crowdsec:
    container_name: crowdsec
    image: crowdsecurity/crowdsec:${CROWDSEC_VERSION_PIN:-v1.8.2}
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
    networks:
      - default
      - t3_proxy
    environment:
      - COLLECTIONS=crowdsecurity/traefik crowdsecurity/http-cve crowdsecurity/whitelist-good-actors crowdsecurity/linux
      - GID=${PGID}
      - CUSTOM_HOSTNAME=${HOSTNAME}
    volumes:
      - ${DOCKERDIR}/logs/${HOSTNAME}:/logs/${HOSTNAME}:ro
      - /var/log:/var/log:ro
      - ${DOCKERDIR}/appdata/crowdsec/data:/var/lib/crowdsec/data
      - ${DOCKERDIR}/appdata/crowdsec/config:/etc/crowdsec

  ########## CROWDSEC TRAEFIK BOUNCER ##########
  traefik-bouncer:
    container_name: traefik-bouncer
    image: fbonalair/traefik-crowdsec-bouncer:0.5.0   # last release (2022); pinned so a hijacked :latest can't land
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
    networks:
      - default
      - t3_proxy
    environment:
      - GIN_MODE=release
      - CROWDSEC_BOUNCER_API_KEY=${CROWDSEC_TRAEFIK_BOUNCER_API_KEY}
      - CROWDSEC_AGENT_HOST=crowdsec:8080
      - CROWDSEC_BOUNCER_LOG_LEVEL=2
EOF

  log_ok "CrowdSec + bouncer services added"
}

#
# tinyauth_write_compose_service <compose_file> [access_mode]
#
# Appends TinyAuth SSO service block to the compose file.
#
tinyauth_write_compose_service() {
  local compose_file="$1"
  local access_mode="${2:-$(state_get '.traefik.access_mode // "hybrid"')}"
  local domain
  domain=$(state_get '.domain')

  # In hybrid mode, remote requests arrive on websecure-external (Pangolin) or
  # web-tunnel (Cloudflare Tunnel on internal :82). Expose TinyAuth on both so
  # remote users can reach the login page to obtain a session cookie.
  local tinyauth_entrypoints="websecure-internal"
  local tinyauth_tunnel_labels=""
  if [[ "$access_mode" == "hybrid" ]]; then
    tinyauth_entrypoints="websecure-internal,websecure-external"
    tinyauth_tunnel_labels='      - "traefik.http.routers.tinyauth-tunnel-rtr.entrypoints=web-tunnel"
      - "traefik.http.routers.tinyauth-tunnel-rtr.rule=Host(`auth.${DOMAINNAME_1}`)"
      - "traefik.http.routers.tinyauth-tunnel-rtr.middlewares=chain-no-auth@file"
      - "traefik.http.routers.tinyauth-tunnel-rtr.service=tinyauth-svc"'
  fi

  log_sub "Adding TinyAuth SSO service..."

  cat >> "$compose_file" <<EOF

  ########## TINYAUTH ##########
  tinyauth:
    container_name: tinyauth
    image: ghcr.io/steveiliop56/tinyauth:\${TINYAUTH_VERSION_PIN:-v3.6.2}
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
    networks:
      - default
      - t3_proxy
    volumes:
      - \${DOCKERDIR}/appdata/tinyauth/users_file:/tinyauth/users_file
    environment:
      - SECRET_FILE=/run/secrets/tinyauth_secret
      - APP_URL=https://auth.\${DOMAINNAME_1}
      - USERS_FILE=users_file
      - LOG_LEVEL=0
      - LOGIN_MAX_RETRIES=3
      - LOGIN_TIMEOUT=300
      - DISABLE_CONTINUE=true
    secrets:
      - tinyauth_secret
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.tinyauth-rtr.entrypoints=${tinyauth_entrypoints}"
      - "traefik.http.routers.tinyauth-rtr.rule=Host(\`auth.\${DOMAINNAME_1}\`)"
      - "traefik.http.routers.tinyauth-rtr.middlewares=chain-no-auth@file"
      - "traefik.http.routers.tinyauth-rtr.service=tinyauth-svc"
      - "traefik.http.services.tinyauth-svc.loadbalancer.server.port=3000"
${tinyauth_tunnel_labels}
EOF

  log_ok "TinyAuth service added"
}

# ══════════════════════════════════════════════════════════════════════════════
# MIDDLEWARE / CHAIN FILE GENERATION
# ══════════════════════════════════════════════════════════════════════════════

#
# traefik_scaffold_chains <hostname> <dockerdir>
#
# Generates all middleware and chain YAML files in the Traefik rules directory.
# Uses state for auth_system and crowdsec_enabled if not passed.
#
traefik_scaffold_chains() {
  local hostname="$1"
  local dockerdir="$2"
  local auth_system
  auth_system=$(traefik_auth_system)
  local crowdsec_enabled="${TRAEFIK_CROWDSEC_ENABLED:-$(state_get '.traefik.crowdsec_enabled // false')}"

  local dst_dir="${dockerdir}/appdata/traefik3/rules/${hostname}"
  ensure_dir "$dst_dir"

  log_sub "Writing Traefik middleware and chain files..."
  _traefik_write_chains "$dst_dir" "$auth_system" "$crowdsec_enabled"

  # Create log directories and files
  local log_dir="${dockerdir}/logs/${hostname}/traefik"
  ensure_dir "$log_dir"
  touch "${log_dir}/traefik.log" "${log_dir}/access.log"
  log_sub "Created Traefik log files: ${log_dir}"

  log_ok "Traefik chain files scaffolded in: ${dst_dir}"
}

# _traefik_write_lan_only_middleware <rules_dir>
# Restricts access to loopback and private RFC1918 / ULA ranges (defense-in-depth
# alongside binding LAN-only apps to websecure-internal only).
_traefik_write_lan_only_middleware() {
  local rules_dir="$1"
  cat > "${rules_dir}/middlewares-lan-only.yml" <<'EOF'
http:
  middlewares:
    middlewares-lan-only:
      ipAllowList:
        sourceRange:
          - "127.0.0.1/32"
          - "10.0.0.0/8"
          - "172.16.0.0/12"
          - "192.168.0.0/16"
          - "::1/128"
          - "fc00::/7"
EOF
}

#
# _traefik_write_chains <rules_dir> <auth_system> <crowdsec_enabled>
#
# Writes all middleware and chain YAML files.
# auth_system: tinyauth | basic | none
# crowdsec_enabled: true | false
#
_traefik_write_chains() {
  local rules_dir="$1"
  local auth_system="${2:-tinyauth}"
  local crowdsec_enabled="${3:-false}"

  # ── TLS options ──────────────────────────────────────────────────────────────
  cat > "${rules_dir}/tls-opts.yml" <<'EOF'
tls:
  options:
    tls-opts:
      minVersion: VersionTLS12
      cipherSuites:
        - TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
        - TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
        - TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384
        - TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
        - TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305
        - TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305
        - TLS_AES_128_GCM_SHA256
        - TLS_AES_256_GCM_SHA384
        - TLS_CHACHA20_POLY1305_SHA256
        - TLS_FALLBACK_SCSV
      curvePreferences:
        - CurveP521
        - CurveP384
      sniStrict: true
EOF

  # ── Secure headers ───────────────────────────────────────────────────────────
  cat > "${rules_dir}/middlewares-secure-headers.yml" <<'EOF'
http:
  middlewares:
    middlewares-secure-headers:
      headers:
        accessControlAllowMethods:
          - GET
          - OPTIONS
          - PUT
        accessControlMaxAge: 100
        hostsProxyHeaders:
          - "X-Forwarded-Host"
        stsSeconds: 63072000
        stsIncludeSubdomains: true
        stsPreload: true
        forceSTSHeader: true
        customFrameOptionsValue: SAMEORIGIN
        contentTypeNosniff: true
        browserXssFilter: true
        referrerPolicy: "same-origin"
        permissionsPolicy: "camera=(), microphone=(), geolocation=(), payment=(), usb=()"
        customResponseHeaders:
          X-Robots-Tag: "none,noindex,nofollow,noarchive,nosnippet,notranslate,noimageindex"
          server: ""
        customRequestHeaders:
          X-Forwarded-Proto: https
EOF

  # ── Rate limit ───────────────────────────────────────────────────────────────
  cat > "${rules_dir}/middlewares-rate-limit.yml" <<'EOF'
http:
  middlewares:
    middlewares-rate-limit:
      rateLimit:
        average: 100
        burst: 50
EOF

  # ── Buffering ────────────────────────────────────────────────────────────────
  cat > "${rules_dir}/middlewares-buffering.yml" <<'EOF'
http:
  middlewares:
    middlewares-buffering:
      buffering:
        maxResponseBodyBytes: 2000000
        maxRequestBodyBytes: 10485760
        memRequestBodyBytes: 2097152
        memResponseBodyBytes: 2097152
        retryExpression: "IsNetworkError() && Attempts() <= 2"
EOF

  # ── Basic auth ───────────────────────────────────────────────────────────────
  cat > "${rules_dir}/middlewares-basic-auth.yml" <<'EOF'
http:
  middlewares:
    middlewares-basic-auth:
      basicAuth:
        usersFile: "/run/secrets/basic_auth_credentials"
        realm: "Homelab"
EOF

  # ── TinyAuth forwardAuth ─────────────────────────────────────────────────────
  cat > "${rules_dir}/middlewares-tinyauth.yml" <<'EOF'
http:
  middlewares:
    middlewares-tinyauth:
      forwardAuth:
        address: "http://tinyauth:3000/api/auth/traefik"
        trustForwardHeader: true
        authResponseHeaders:
          - "Remote-User"
          - "Remote-Groups"
          - "Remote-Email"
          - "Remote-Name"
EOF

  # ── LAN-only IP allow-list ───────────────────────────────────────────────────
  _traefik_write_lan_only_middleware "$rules_dir"

  # ── CrowdSec bouncer (written only if enabled) ───────────────────────────────
  if [[ "$crowdsec_enabled" == "true" ]]; then
    cat > "${rules_dir}/middlewares-crowdsec-bouncer.yml" <<'EOF'
http:
  middlewares:
    middlewares-crowdsec-bouncer:
      forwardAuth:
        address: "http://traefik-bouncer:8080/api/v1/forwardAuth"
        trustForwardHeader: true
EOF
  fi

  # ── Build chain middleware lists based on options ────────────────────────────
  # Chains always include: [crowdsec-bouncer? →] rate-limit → secure-headers → [auth?]
  local bouncer_entry=""
  [[ "$crowdsec_enabled" == "true" ]] && bouncer_entry="          - middlewares-crowdsec-bouncer"

  # chain-no-auth
  {
    echo "http:"
    echo "  middlewares:"
    echo "    chain-no-auth:"
    echo "      chain:"
    echo "        middlewares:"
    [[ -n "$bouncer_entry" ]] && echo "$bouncer_entry"
    echo "          - middlewares-rate-limit"
    echo "          - middlewares-secure-headers"
  } > "${rules_dir}/chain-no-auth.yml"

  # chain-tinyauth
  {
    echo "http:"
    echo "  middlewares:"
    echo "    chain-tinyauth:"
    echo "      chain:"
    echo "        middlewares:"
    [[ -n "$bouncer_entry" ]] && echo "$bouncer_entry"
    echo "          - middlewares-rate-limit"
    echo "          - middlewares-secure-headers"
    echo "          - middlewares-tinyauth"
  } > "${rules_dir}/chain-tinyauth.yml"

  # chain-basic-auth
  {
    echo "http:"
    echo "  middlewares:"
    echo "    chain-basic-auth:"
    echo "      chain:"
    echo "        middlewares:"
    [[ -n "$bouncer_entry" ]] && echo "$bouncer_entry"
    echo "          - middlewares-rate-limit"
    echo "          - middlewares-secure-headers"
    echo "          - middlewares-basic-auth"
  } > "${rules_dir}/chain-basic-auth.yml"

  # chain-default — points to whichever auth system was selected
  local default_auth_middleware
  case "$auth_system" in
    tinyauth) default_auth_middleware="middlewares-tinyauth" ;;
    basic)    default_auth_middleware="middlewares-basic-auth" ;;
    *)        default_auth_middleware="" ;;
  esac

  {
    echo "# chain-default is an alias for the selected auth system: ${auth_system}"
    echo "# Swap this to chain-tinyauth or chain-basic-auth to change auth for all apps at once."
    echo "http:"
    echo "  middlewares:"
    echo "    chain-default:"
    echo "      chain:"
    echo "        middlewares:"
    [[ -n "$bouncer_entry" ]] && echo "$bouncer_entry"
    echo "          - middlewares-rate-limit"
    echo "          - middlewares-secure-headers"
    [[ -n "$default_auth_middleware" ]] && echo "          - ${default_auth_middleware}"
  } > "${rules_dir}/chain-default.yml"

  log_ok "Middleware files written (auth: ${auth_system}, crowdsec: ${crowdsec_enabled})"

  if [[ "$crowdsec_enabled" == "true" ]]; then
    log_sub "  Chains: no-auth, tinyauth, basic-auth, default → all include CrowdSec bouncer"
  else
    log_sub "  Chains: no-auth, tinyauth, basic-auth, default"
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
# BASIC AUTH CREDENTIAL SETUP
# ══════════════════════════════════════════════════════════════════════════════

#
# traefik_setup_basic_auth <dockerdir>
#
# Generates hashed basic auth credentials and writes to secrets.
# Requires htpasswd (apache2-utils).
#
traefik_setup_basic_auth() {
  local dockerdir="$1"
  local secrets_dir="${dockerdir}/secrets"

  echo ""
  log_sub "Setting up Basic Auth credentials..."
  echo -e "  ${DIM}These are used to protect Traefik dashboard and apps using chain-basic-auth.${RESET}"
  echo ""

  if ! command -v htpasswd &>/dev/null; then
    log_sub "Installing apache2-utils for htpasswd..."
    sudo apt-get install -y -q apache2-utils >> "${LOG_FILE}" 2>&1 \
      || die "Could not install apache2-utils. Run: sudo apt-get install apache2-utils"
  fi

  ans_prompt_input "BASIC_AUTH_USER" "Basic Auth username" "admin"
  local ba_user="$REPLY"
  # Reject a leading '-' (htpasswd would parse it as a flag instead of the
  # username) and ':' (the htpasswd file format's own field separator).
  [[ "$ba_user" != -* && "$ba_user" != *:* && -n "$ba_user" ]] \
    || die "Invalid Basic Auth username (must not start with '-' or contain ':'): $ba_user"

  ans_prompt_secret "BASIC_AUTH_PASSWORD" "Basic Auth password"
  local ba_pass="$REPLY"

  # -C 12: htpasswd defaults to bcrypt cost 5 when -C is omitted, well below
  # the OWASP-recommended minimum for hashing credentials in 2026.
  local hashed
  hashed=$(htpasswd -nbB -C 12 "$ba_user" "$ba_pass") \
    || die "htpasswd failed — check apache2-utils is installed"

  ensure_dir "$secrets_dir"
  printf '%s\n' "$hashed" > "${secrets_dir}/basic_auth_credentials"
  chmod 600 "${secrets_dir}/basic_auth_credentials"
  log_ok "Basic Auth credentials written to ${secrets_dir}/basic_auth_credentials"
}

# ══════════════════════════════════════════════════════════════════════════════
# TINYAUTH INITIAL USER SETUP
# ══════════════════════════════════════════════════════════════════════════════

#
# tinyauth_setup_user <dockerdir>
#
# Creates TinyAuth users_file with first admin user.
# Hashes password with bcrypt via htpasswd.
#
tinyauth_setup_user() {
  local dockerdir="$1"
  local appdata_dir="${dockerdir}/appdata/tinyauth"
  ensure_dir "$appdata_dir"

  echo ""
  log_sub "Setting up TinyAuth admin account..."
  echo -e "  ${DIM}This is the login you'll use at https://auth.yourdomain.com${RESET}"
  echo ""

  if ! command -v htpasswd &>/dev/null; then
    log_sub "Installing apache2-utils for password hashing..."
    sudo apt-get install -y -q apache2-utils >> "${LOG_FILE}" 2>&1 \
      || die "Could not install apache2-utils. Run: sudo apt-get install apache2-utils"
  fi

  ans_prompt_input "TINYAUTH_EMAIL" "TinyAuth admin email" ""
  local ta_email="$REPLY"
  [[ -n "$ta_email" ]] || die "Email is required"
  # users_file is "email:hash" — an email containing ':' would corrupt the
  # format. validate_email's charset already excludes it, but check
  # explicitly too since that's the concrete failure mode here.
  validate_email "$ta_email" && [[ "$ta_email" != *:* ]] \
    || die "Invalid TinyAuth admin email: $ta_email"

  ans_prompt_secret "TINYAUTH_PASSWORD" "TinyAuth admin password (min 8 chars)"
  local ta_pass="$REPLY"
  [[ ${#ta_pass} -ge 8 ]] || die "Password must be at least 8 characters"

  # -C 12: htpasswd defaults to bcrypt cost 5 when -C is omitted, well below
  # the OWASP-recommended minimum for hashing credentials in 2026.
  local hashed_pass
  hashed_pass=$(htpasswd -nbB -C 12 "" "$ta_pass" | cut -d: -f2) \
    || die "Password hashing failed"

  printf '%s:%s\n' "$ta_email" "$hashed_pass" > "${appdata_dir}/users_file"
  chmod 600 "${appdata_dir}/users_file"
  log_ok "TinyAuth user created: ${ta_email}"
  log_info "Login at: https://auth.$(state_get '.domain')"
}

#
# tinyauth_setup_secret <dockerdir>
#
# Generates TinyAuth session secret and writes to Docker secrets.
#
tinyauth_setup_secret() {
  local dockerdir="$1"
  local secrets_dir="${dockerdir}/secrets"
  ensure_dir "$secrets_dir"

  # TinyAuth v3 validates Secret with len=32 (exactly 32 chars, no newline)
  local _need_gen=0
  if [[ ! -f "${secrets_dir}/tinyauth_secret" ]]; then
    _need_gen=1
  elif [[ $(wc -c < "${secrets_dir}/tinyauth_secret" 2>/dev/null) -ne 32 ]]; then
    log_sub "TinyAuth secret wrong length — regenerating"
    _need_gen=1
  fi
  if [[ "$_need_gen" -eq 1 ]]; then
    printf '%s' "$(openssl rand -hex 16)" > "${secrets_dir}/tinyauth_secret"
    chmod 600 "${secrets_dir}/tinyauth_secret"
    log_sub "TinyAuth session secret generated"
  else
    log_sub "TinyAuth secret already exists — keeping"
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
# STAGING CERTIFICATE VALIDATION
# ══════════════════════════════════════════════════════════════════════════════

#
# traefik_cert_staging_test <compose_file> <env_file> <acme_json>
#
# Temporarily enables the Let's Encrypt staging server to validate the
# Cloudflare DNS challenge works, then switches to production.
# Based on deployrr's proven staging → production pattern.
#
traefik_cert_staging_test() {
  local compose_file="$1"
  local env_file="$2"
  local acme_json="$3"
  local domain
  domain=$(state_get '.domain')

  # In Express mode skip the interactive staging-cert detour unless opted in
  # via INSTALL_STAGING_CERT=Y or --advanced (CF token is already verified in
  # Phase 3, and delayBeforeCheck=15 issues production certs in ~20-30s).
  if [[ -z "${INSTALL_STAGING_CERT:-}" && "${PORTLESS_ADVANCED:-0}" != "1" ]]; then
    log_sub "Skipping staging cert test (Cloudflare token verified; production cert will issue automatically)"
    return 0
  fi

  echo ""
  log_step "Traefik Certificate Validation (Staging)"

  cat <<EOF

  ${BOLD}Why staging first?${RESET}
  Let's Encrypt has strict rate limits. If your DNS or Cloudflare token isn't
  configured correctly, repeated failed attempts will lock you out for hours.
  We'll use a staging certificate first (safe, unlimited retries), confirm it
  works, then switch to a real production certificate.

  ${DIM}This step usually takes 30–60 seconds while DNS propagates.${RESET}

EOF

  if ! ans_prompt_yn "STAGING_CERT" "Run staging certificate test before production?" "N"; then
    log_sub "Skipping staging test — going straight to production certs."
    return 0
  fi

  local docker_dir
  docker_dir=$(state_get '.dockerdir')
  local hostname
  hostname=$(state_get '.hostname')

  # If not present, append staging flag to traefik command.
  # (There used to also be a sed here to "uncomment" a staging CA line, but
  # traefik_write_compose_service() never writes one — that line never
  # matched anything, so it was a permanent no-op. Removed.)
  if ! grep -q "acme-staging" "$compose_file" 2>/dev/null; then
    log_sub "Adding staging CA flag to Traefik command..."
    sed -i '/certificatesResolvers.dns-cloudflare.acme.dnsChallenge.propagation.delayBeforeChecks\|certificatesResolvers.dns-cloudflare.acme.dnsChallenge.delayBeforeCheck/a\      - --certificatesResolvers.dns-cloudflare.acme.caServer=https://acme-staging-v02.api.letsencrypt.org/directory' \
      "$compose_file" 2>/dev/null
    # This insertion is the only mechanism that actually enables staging mode
    # — if it silently failed (e.g. the anchor line it inserts after isn't
    # present), continuing anyway means the 5-minute wait below is doomed
    # from the start with a misleading "certificate not obtained" error
    # instead of a clear "couldn't enable staging mode" one.
    if ! grep -q "acme-staging" "$compose_file" 2>/dev/null; then
      log_error "Could not enable the staging CA flag in ${compose_file} — the expected anchor line was not found."
      log_warn "Skipping staging test — going straight to production. If cert fails, empty acme.json and restart Traefik."
      return 1
    fi
  fi

  log_sub "Clearing acme.json for fresh start..."
  > "$acme_json"

  log_sub "Starting Traefik with staging CA..."
  docker compose --env-file "$env_file" -f "$compose_file" up -d traefik \
    >> "${LOG_FILE}" 2>&1 \
    || { log_error "Traefik failed to start — check ${LOG_FILE}"; return 1; }

  log_sub "Waiting for staging certificate (up to 3 minutes)..."
  local attempts=0
  local cert_found=false
  while (( attempts < 36 )); do
    sleep 5
    attempts=$(( attempts + 1 ))
    local cert_count
    cert_count=$(jq -r '[.. | .certificate? // empty] | length' "$acme_json" 2>/dev/null || echo 0)
    if (( cert_count > 0 )); then
      cert_found=true
      break
    fi
    log_sub "  Still waiting... (${attempts}/36)"
  done

  if [[ "$cert_found" == "true" ]]; then
    log_ok "Staging certificate obtained for ${domain}!"
    echo ""
    echo -e "  ${GREEN}✓${RESET}  DNS challenge working"
    echo -e "  ${GREEN}✓${RESET}  Cloudflare token valid"
    echo -e "  ${GREEN}✓${RESET}  Certificate issued (staging)"
    echo ""
    log_sub "Switching to production certificates..."

    # Remove staging CA line
    sed -i '/acme-staging-v02.api.letsencrypt.org/d' "$compose_file" 2>/dev/null
    grep -q "acme-staging" "$compose_file" 2>/dev/null \
      && log_warn "Could not remove the staging CA flag from ${compose_file} — Traefik will restart still pinned to Let's Encrypt staging (browser-untrusted certs). Remove the acme-staging line manually."

    # Clear staging cert so production one is fetched fresh
    > "$acme_json"

    log_sub "Restarting Traefik with production CA..."
    docker compose --env-file "$env_file" -f "$compose_file" up -d traefik \
      >> "${LOG_FILE}" 2>&1

    log_ok "Traefik restarted — fetching production certificate now"
    log_info "Production cert may take 2-5 minutes. Check: https://traefik.${domain}"

  else
    log_error "Staging certificate not obtained after 5 minutes."
    log_error "Common causes:"
    log_error "  • Cloudflare token doesn't have Zone:DNS:Edit permission"
    log_error "  • Domain doesn't have a DNS A record yet"
    log_error "  • DNS hasn't propagated (wait 5 min and try again)"
    echo ""
    log_warn "Continuing without cert validation. Check Traefik logs:"
    log_warn "  docker logs traefik"
    log_warn "  cat ${docker_dir}/logs/${hostname}/traefik/traefik.log"
    # Remove staging CA so we don't stay on staging
    sed -i '/acme-staging-v02.api.letsencrypt.org/d' "$compose_file" 2>/dev/null
    grep -q "acme-staging" "$compose_file" 2>/dev/null \
      && log_warn "Could not remove the staging CA flag from ${compose_file} — Traefik is still pinned to Let's Encrypt staging (browser-untrusted certs) until you remove the acme-staging line manually."
  fi
}

# ══════════════════════════════════════════════════════════════════════════════
# POST-INSTALL GUIDANCE
# ══════════════════════════════════════════════════════════════════════════════

#
# traefik_show_auth_guide — post-install guidance for the selected auth system
#
traefik_show_auth_guide() {
  local auth_system
  auth_system=$(traefik_auth_system)
  local domain
  domain=$(state_get '.domain')

  echo ""
  echo -e "${BOLD}${BLUE}══ Authentication Setup Guide ══${RESET}"
  echo ""

  case "$auth_system" in
    tinyauth)
      cat <<EOF
  ${BOLD}TinyAuth is running at:${RESET} https://auth.${domain}

  ${BOLD}First login:${RESET}
  1. Open ${CYAN}https://auth.${domain}${RESET}
  2. Log in with the email and password you set during install

  ${BOLD}Adding more users:${RESET}
  Edit ${CYAN}\${DOCKERDIR}/appdata/tinyauth/users_file${RESET}
  Each line: email:bcrypt_hashed_password
  Generate hash: ${CYAN}htpasswd -nbB "" "yourpassword" | cut -d: -f2${RESET}

  ${BOLD}Enabling 2FA:${RESET}
  Log in to TinyAuth → Settings → Enable TOTP

  ${BOLD}Protecting apps:${RESET}
  Apps using chain-tinyauth@file are automatically protected.
  Apps using chain-no-auth@file are unprotected (e.g. Plex has its own auth).
EOF
      traefik_show_pangolin_auth_guide
      ;;
    basic)
      cat <<EOF
  ${BOLD}Basic Auth is enabled.${RESET}
  Your credentials are in: \${DOCKERDIR}/secrets/basic_auth_credentials

  ${BOLD}Apps protected by chain-basic-auth@file${RESET} will prompt for username/password.

  ${BOLD}To change credentials:${RESET}
  htpasswd -nbB "newuser" "newpassword" > \${DOCKERDIR}/secrets/basic_auth_credentials
  Then restart Traefik: docker compose restart traefik
EOF
      ;;
    none)
      cat <<EOF
  ${YELLOW}[WARN]${RESET}  No authentication layer is configured.
  Apps accessible via their URLs have no login protection.

  ${BOLD}To add TinyAuth later:${RESET}
  ./manage.sh security auth
EOF
      ;;
  esac
  echo ""
}

#
# traefik_show_pangolin_auth_guide — guidance for enabling auth via Pangolin
#
traefik_show_pangolin_auth_guide() {
  local tunnel_method
  tunnel_method=$(state_get '.tunnel.method // "none"')
  [[ "$tunnel_method" != "pangolin" ]] && return 0

  local pangolin_domain
  pangolin_domain=$(state_get '.tunnel.pangolin.domain // ""')

  cat <<EOF

  ${BOLD}Pangolin Resource Authentication (Extra Security Layer):${RESET}
  ${DIM}Since you're using Pangolin, you can add a second login at the tunnel level.
  This protects apps even before Traefik or TinyAuth sees the request.${RESET}

  ${BOLD}Recommended for high-sensitivity apps${RESET} (Portainer, VS Code, Traefik dashboard):
  1. Log into your Pangolin dashboard: ${CYAN}https://${pangolin_domain:-pangolin.yourdomain.com}${RESET}
  2. Go to your site → ${BOLD}Resources${RESET}
  3. Click the app → toggle ${BOLD}Enable Authentication${RESET}
  4. Set the authentication type to ${BOLD}Pangolin SSO${RESET}

  ${BOLD}Result:${RESET} Visitors must log into Pangolin first, THEN pass TinyAuth.
  Two independent authentication gates for maximum protection.

  ${BOLD}Leave Pangolin auth OFF for${RESET}: Plex, Seerr, HolyArrs, Jellyfin (they have built-in auth
  and need public URL sharing to work with mobile apps).

EOF
}

# ══════════════════════════════════════════════════════════════════════════════
# DYNAMIC RULE GENERATION (app routing)
# ══════════════════════════════════════════════════════════════════════════════

#
# traefik_gen_rule <app_name> <subdomain> [auth_type] <host_port> [lan_only]
#   auth_type: default | tinyauth | basic | none  (defaults to "default", i.e. chain-default)
#   lan_only:  true | false  (defaults to .apps[app].lan_only in state, or false)
#
traefik_gen_rule() {
  local app="$1"
  local subdomain="$2"
  local auth_type="${3:-default}"
  local host_port="$4"
  local lan_only="${5:-}"

  # Background / daemon apps (e.g. watchtower) have no web UI or subdomain
  if [[ -z "$subdomain" ]]; then
    log_sub "  ${app}: no web UI — skipping Traefik rule"
    return 0
  fi

  [[ "$subdomain" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
    || die "traefik_gen_rule: subdomain must be a valid DNS label: $subdomain"

  local domain server_ip hostname dockerdir access_mode
  domain=$(state_get '.domain')
  server_ip=$(state_get '.server_ip')
  hostname=$(state_get '.hostname')
  dockerdir=$(state_get '.dockerdir')
  access_mode=$(state_get '.traefik.access_mode // "hybrid"')

  [[ -n "$domain" ]]    || die "Domain not set in state."
  [[ -n "$server_ip" ]] || die "Server IP not set in state."
  [[ -n "$hostname" ]]  || die "Hostname not set in state."
  [[ -n "$dockerdir" ]] || die "DOCKERDIR not set in state."

  # Upstream: the app's container on a shared Docker network (Traefik joins
  # the stack's default network). Host-network apps and hand-added services
  # without a snippet fall back to the LAN IP + host port.
  local upstream_host upstream_port
  upstream_host=$(app_upstream_host "$app")
  if [[ "$upstream_host" == "$server_ip" ]]; then
    upstream_port="$host_port"
  else
    upstream_port=$(app_service_port "$app" "$host_port")
  fi
  [[ "$upstream_host" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die "traefik_gen_rule: unexpected upstream host for ${app}: ${upstream_host}"
  [[ "$upstream_port" =~ ^[0-9]+$ ]] \
    || die "traefik_gen_rule: unexpected upstream port for ${app}: ${upstream_port}"

  # Resolve per-app LAN-only setting (explicit arg wins, else state, else false)
  if [[ -z "$lan_only" ]]; then
    lan_only=$(state_get ".apps[$(_jq_arg "$app")].lan_only // false" 2>/dev/null || echo "false")
  fi
  [[ "$lan_only" == "true" ]] || lan_only="false"

  # Determine chain (fail closed to chain-default on missing/unknown values)
  local chain
  case "$auth_type" in
    tinyauth) chain="chain-tinyauth" ;;
    basic)    chain="chain-basic-auth" ;;
    default)  chain="chain-default" ;;
    none)     chain="chain-no-auth" ;;
    *)
      log_warn "${app}: unknown auth_type '${auth_type}' — falling back to chain-default"
      chain="chain-default"
      ;;
  esac

  local rules_dir="${dockerdir}/appdata/traefik3/rules/${hostname}"
  ensure_dir "$rules_dir"

  # Determine entrypoints and middlewares
  local entrypoints tunnel_router="" lan_middleware="" route_tag=""
  if [[ "$lan_only" == "true" ]]; then
    entrypoints="websecure-internal"
    lan_middleware="        - middlewares-lan-only@file"
    route_tag=", lan-only"
    [[ -f "${rules_dir}/middlewares-lan-only.yml" ]] || _traefik_write_lan_only_middleware "$rules_dir"
  elif [[ "$access_mode" == "hybrid" ]]; then
    entrypoints="websecure-internal,websecure-external"
    tunnel_router="    ${app}-tunnel-rtr:
      entryPoints:
        - web-tunnel
      rule: \"Host(\`${subdomain}.${domain}\`)\"
      middlewares:
        - ${chain}@file
      service: ${app}-svc"
    if [[ "$auth_type" == "none" ]]; then
      log_warn "${app}: exposed externally without Traefik auth (${chain}) — ensure it has built-in auth, or restrict with: ./manage.sh security lan-only on ${app}"
    fi
  else
    entrypoints="websecure-internal"
  fi

  local output="${rules_dir}/app-${app}.yml"

  cat > "$output" <<EOF
# Traefik dynamic config — ${app}
# Generated by portless install — regenerate: ./manage.sh regen
http:
  routers:
    ${app}-rtr:
      entryPoints:
$(for ep in ${entrypoints//,/ }; do echo "        - ${ep}"; done)
      rule: "Host(\`${subdomain}.${domain}\`)"
      middlewares:
${lan_middleware:+${lan_middleware}
}        - ${chain}@file
      service: ${app}-svc
      tls:
        certResolver: dns-cloudflare
        options: tls-opts@file
${tunnel_router}

  services:
    ${app}-svc:
      loadBalancer:
        servers:
          - url: "http://${upstream_host}:${upstream_port}"
        passHostHeader: true
EOF

  log_ok "Traefik rule: ${app} → https://${subdomain}.${domain} [${chain}${route_tag}] → ${upstream_host}:${upstream_port}"
  echo "$output"
}

#
# traefik_remove_rule <app_name>
#
traefik_remove_rule() {
  local app="$1"
  local hostname dockerdir
  hostname=$(state_get '.hostname')
  dockerdir=$(state_get '.dockerdir')

  local rule_file="${dockerdir}/appdata/traefik3/rules/${hostname}/app-${app}.yml"
  if [[ -f "$rule_file" ]]; then
    rm "$rule_file"
    log_ok "Removed Traefik rule: $rule_file"
  else
    log_warn "Traefik rule not found (nothing to remove): $rule_file"
  fi
}

#
# traefik_regen_all — regenerate all app rules from state
#
traefik_regen_all() {
  log_step "Regenerating all Traefik rules"

  local apps
  apps=$(app_list_installed)
  if [[ -z "$apps" ]]; then
    log_warn "No installed apps in state — nothing to regenerate"
    return 0
  fi

  while IFS= read -r app; do
    [[ -n "$app" ]] || continue
    local subdomain port auth lan_only
    subdomain=$(state_get ".apps[$(_jq_arg "$app")].subdomain")
    [[ -n "$subdomain" ]] || continue
    port=$(state_get ".apps[$(_jq_arg "$app")].port")
    auth=$(state_get ".apps[$(_jq_arg "$app")].auth_type // \"default\"")
    lan_only=$(state_get ".apps[$(_jq_arg "$app")].lan_only // false")
    traefik_gen_rule "$app" "$subdomain" "$auth" "$port" "$lan_only"
  done <<< "$apps"

  log_ok "All Traefik rules regenerated"
}

# ── Utility ───────────────────────────────────────────────────────────────────

traefik_health_check() {
  local server_ip
  server_ip=$(state_get '.server_ip')
  if curl -sf --max-time 5 "http://${server_ip}/ping" &>/dev/null; then
    log_ok "Traefik is responding"
    return 0
  else
    log_warn "Traefik ping failed — it may still be starting up"
    return 1
  fi
}

traefik_app_url() {
  local subdomain="$1"
  local domain
  domain=$(state_get '.domain')
  echo "https://${subdomain}.${domain}"
}
