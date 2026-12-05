#!/usr/bin/env bash
# lib/docker.sh — Docker + Docker Compose v2 installation helpers

# shellcheck source=lib/common.sh
[[ -n "$PORTLESS_COMMON_LOADED" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
PORTLESS_DOCKER_LOADED=1

# ─── Detection ──────────────────────────────────────────────────────────────────

docker_is_installed() {
  command -v docker &>/dev/null
}

docker_compose_v2_available() {
  docker compose version &>/dev/null 2>&1
}

docker_running() {
  docker info &>/dev/null 2>&1
}

# ─── Installation ────────────────────────────────────────────────────────────────

install_docker() {
  log_step "Installing Docker"

  detect_os

  case "$OS_FAMILY" in
    debian)
      _install_docker_debian
      ;;
    arch)
      _install_docker_arch
      ;;
    rhel)
      _install_docker_rhel
      ;;
    *)
      die "Unsupported OS: $OS_NAME. Please install Docker manually: https://docs.docker.com/engine/install/"
      ;;
  esac

  _post_install_docker
}

_install_docker_debian() {
  log_sub "Installing Docker via official apt repository (Debian/Ubuntu)"

  # Remove old versions
  sudo apt-get remove -y docker docker-engine docker.io containerd runc 2>/dev/null || true

  # Dependencies
  sudo apt-get update -qq
  sudo apt-get install -y -qq \
    ca-certificates \
    curl \
    gnupg \
    lsb-release

  # Add Docker GPG key
  sudo install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg 2>/dev/null
  sudo chmod a+r /etc/apt/keyrings/docker.gpg

  # Determine correct repo for Ubuntu vs Debian
  local distro
  if [[ "$OS_ID" == "ubuntu" ]]; then
    distro="ubuntu"
  else
    distro="debian"
  fi

  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/${distro} \
$(lsb_release -cs) stable" \
    | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

  sudo apt-get update -qq
  sudo apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  log_ok "Docker installed successfully"
}

_install_docker_arch() {
  log_sub "Installing Docker via pacman (Arch Linux)"
  sudo pacman -Sy --noconfirm docker docker-compose
  log_ok "Docker installed successfully"
}

_install_docker_rhel() {
  log_sub "Installing Docker via official yum/dnf repository (RHEL/CentOS/Fedora)"

  # Remove old versions
  sudo dnf remove -y docker docker-client docker-client-latest docker-common \
    docker-latest docker-latest-logrotate docker-logrotate docker-engine 2>/dev/null || true

  sudo dnf -y install dnf-plugins-core
  sudo dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
  sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  log_ok "Docker installed successfully"
}

_post_install_docker() {
  # Enable + start Docker service
  sudo systemctl enable docker --now

  # Add current user to docker group
  if ! groups | grep -qw docker; then
    sudo usermod -aG docker "$USER"
    log_info "Added $USER to the 'docker' group (activating automatically...)"
    export DOCKER_GROUP_ADDED=1
  fi

  # Verify daemon (use systemctl when docker group isn't active in this shell yet)
  if docker_running || sudo systemctl is-active --quiet docker 2>/dev/null; then
    log_ok "Docker daemon is running"
  else
    log_warn "Docker was installed but the daemon isn't running yet."
    log_warn "Try: sudo systemctl start docker"
  fi
}

# ─── Compose v2 check / install ──────────────────────────────────────────────────

ensure_compose_v2() {
  if docker_compose_v2_available; then
    local version
    version=$(docker compose version --short 2>/dev/null || docker compose version | grep -oP 'v[\d.]+')
    log_ok "Docker Compose v2 available: $version"
    return 0
  fi

  log_warn "Docker Compose v2 plugin not found."

  # Try to install docker-compose-plugin
  detect_os
  case "$OS_FAMILY" in
    debian)
      log_sub "Installing docker-compose-plugin..."
      sudo apt-get install -y -qq docker-compose-plugin && \
        log_ok "docker-compose-plugin installed" || \
        log_warn "Could not auto-install. See: https://docs.docker.com/compose/install/"
      ;;
    arch)
      sudo pacman -Sy --noconfirm docker-compose
      ;;
    rhel)
      sudo dnf install -y docker-compose-plugin
      ;;
  esac

  if ! docker_compose_v2_available; then
    die "Docker Compose v2 is required but could not be installed. Please install it manually."
  fi
}

# ─── Docker network helpers ──────────────────────────────────────────────────────

ensure_docker_network() {
  local network="$1"
  local subnet="${2:-}"

  if ! docker network ls --format '{{.Name}}' | grep -qx "$network"; then
    log_sub "Creating Docker network: $network"
    # die rather than warn-and-continue: if this fails (e.g. subnet collision)
    # and the installer proceeds anyway, `docker compose up` later silently
    # auto-creates the network with default settings instead of the intended
    # subnet — a much harder-to-diagnose failure discovered downstream.
    if [[ -n "$subnet" ]]; then
      docker network create --subnet="$subnet" "$network" >> "${LOG_FILE}" 2>&1 \
        || die "Could not create network $network with subnet $subnet — check ${LOG_FILE}"
    else
      docker network create "$network" >> "${LOG_FILE}" 2>&1 \
        || die "Could not create network $network — check ${LOG_FILE}"
    fi
  else
    log_sub "Docker network '$network' already exists"
  fi
}

# ─── Container utilities ─────────────────────────────────────────────────────────

container_running() {
  local name="$1"
  docker ps --filter "name=^${name}$" --filter "status=running" --format '{{.Names}}' | grep -qx "$name"
}

container_exists() {
  local name="$1"
  docker ps -a --filter "name=^${name}$" --format '{{.Names}}' | grep -qx "$name"
}

pull_image() {
  local image="$1"
  log_sub "Pulling image: $image"
  docker pull "$image" >> "${LOG_FILE}" 2>&1 || log_warn "Could not pull $image"
}

# ─── App compose snippets ────────────────────────────────────────────────────────
#
# Since 0.8.14 app containers are no longer published on host ports. Traefik
# and Newt reach them by container name over Docker networks, and each
# template carries its old web-UI mapping as an inert marker line:
#
#     #lan-port: "$ACTUAL_PORT:5006"
#
# compose_append_app_snippet turns that marker back into a real
#     ports: - "${LAN_BIND_IP:-127.0.0.1}:$ACTUAL_PORT:5006"
# only for apps the user has explicitly opted in (./manage.sh lan-ports on <app>).

_PORTLESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# compose_app_snippet_path <app> [hostname]
# Prints the compose snippet for <app> (host-specific dir first, then the
# shared compose/hs/ dir, then compose/). Returns 1 if there is none.
compose_app_snippet_path() {
  local app="$1"
  local hostname="${2:-$(state_get '.hostname' 2>/dev/null || true)}"
  local candidate
  for candidate in \
      "${_PORTLESS_ROOT}/compose/${hostname}/${app}.yml" \
      "${_PORTLESS_ROOT}/compose/hs/${app}.yml" \
      "${_PORTLESS_ROOT}/compose/${app}.yml"; do
    [[ -n "$hostname" || "$candidate" != *"/compose//"* ]] || continue
    if [[ -f "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# app_upstream_host <app>
# Host name Traefik / Newt should use to reach <app>:
#   network_mode: host        → the server's LAN IP (container shares the host stack)
#   network_mode: service:X   → X (e.g. qBittorrent behind gluetun)
#   otherwise                 → the snippet's first container_name
# Falls back to the server LAN IP when there is no snippet (hand-added
# services keep the pre-0.8.14 IP:port behaviour).
app_upstream_host() {
  local app="$1" src nm cn
  if ! src=$(compose_app_snippet_path "$app"); then
    state_get '.server_ip'
    return 0
  fi
  nm=$(awk '/^[[:space:]]+network_mode:/ { v=$2; gsub(/["\047]/, "", v); print v; exit }' "$src")
  case "$nm" in
    host)      state_get '.server_ip'; return 0 ;;
    service:*) printf '%s' "${nm#service:}"; return 0 ;;
  esac
  cn=$(awk '/^[[:space:]]+container_name:/ { v=$2; gsub(/["\047]/, "", v); print v; exit }' "$src")
  printf '%s' "${cn:-$app}"
}

# app_service_port <app> [fallback]
# The container-side port from the app catalog (APP_SERVICE_PORT), read in a
# subshell so the caller's APP_* variables are not clobbered.
app_service_port() {
  local app="$1" fallback="${2:-}" catalog port=""
  catalog="${_PORTLESS_ROOT}/lib/apps/${app}.sh"
  if [[ -f "$catalog" ]]; then
    # shellcheck source=/dev/null
    port=$(source "$catalog" >/dev/null 2>&1; printf '%s' "${APP_SERVICE_PORT:-}")
  fi
  printf '%s' "${port:-$fallback}"
}

# lan_ports_enabled_for <app> — true if the user opted <app> (or "all") into
# direct host-port publishing.
lan_ports_enabled_for() {
  local app="$1"
  local hit
  hit=$(state_get "[(.lan_ports.apps // [])[] | select(. == \"all\" or . == $(jq -n --arg v "$app" '$v'))] | length" 2>/dev/null || echo 0)
  [[ "${hit:-0}" =~ ^[1-9] ]]
}

# compose_named_volumes_block
# Named volumes declared at the top level of app snippets (authentik,
# immich, ...). Snippets are spliced into the middle of the services: map, so
# their own top-level "volumes:" can't come along — the header writers emit
# this combined block instead. Declaring a volume no service uses is harmless.
compose_named_volumes_block() {
  local names
  names=$(awk '
    /^volumes:/ { inv=1; next }
    /^[^[:space:]#]/ { inv=0 }
    inv && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { sub(/^  /, ""); sub(/:[[:space:]]*$/, ""); print }
  ' "${_PORTLESS_ROOT}"/compose/hs/*.yml 2>/dev/null | sort -u)
  [[ -n "$names" ]] || return 0
  echo ""
  echo "########################### VOLUMES"
  echo "volumes:"
  while IFS= read -r v; do
    echo "  ${v}:"
  done <<< "$names"
}

# compose_append_app_snippet <compose_file> <app> [hostname]
# Appends <app>'s service block(s) to <compose_file>. Idempotent: does nothing
# if the snippet's container is already present (a retried `manage.sh add`
# used to append a second copy and break the YAML). Strips the snippet's
# services:/profiles: lines and any top-level blocks, and activates
# #lan-port markers when the app is opted in.
compose_append_app_snippet() {
  local compose_file="$1" app="$2" hostname="${3:-}"
  local src
  if ! src=$(compose_app_snippet_path "$app" "$hostname"); then
    return 1
  fi

  # Auto-include required companion services (e.g. qbittorrent-vpn → gluetun)
  # before appending the dependent service so `docker compose up` never fails
  # with an undefined depends_on / network_mode: service:<dep> reference.
  case "$app" in
    qbittorrent-vpn)
      compose_append_app_snippet "$compose_file" "gluetun" "$hostname" || true
      ;;
  esac

  local cn
  cn=$(awk '/^[[:space:]]+container_name:/ { v=$2; gsub(/["\047]/, "", v); print v; exit }' "$src")
  if [[ -n "$cn" && -f "$compose_file" ]] \
      && grep -Eq "^[[:space:]]+container_name:[[:space:]]+[\"']?${cn}[\"']?[[:space:]]*$" "$compose_file"; then
    log_sub "  ${app}: already in $(basename "$compose_file") — not appending again"
    return 0
  fi

  local lan=0
  lan_ports_enabled_for "$app" && lan=1

  # Only pass through /dev/dri (Intel/AMD GPU hardware transcoding) when the
  # device actually exists on this host — otherwise `docker compose up` aborts
  # on headless servers / VMs without GPU passthrough.
  local has_dri=0
  if [[ -e /dev/dri || "${PORTLESS_FORCE_DRI:-0}" == "1" ]]; then
    has_dri=1
  elif grep -q '/dev/dri' "$src" 2>/dev/null; then
    log_sub "  ${app}: /dev/dri not present on host — omitting GPU transcode device (re-run ./manage.sh regen if you add a GPU)"
  fi

  {
    echo ""
    echo "  ########## ${app^^} ##########"
    awk -v lan="$lan" -v has_dri="$has_dri" '
      /^services:/            { next }
      /^[^[:space:]#]/        { top=1 }      # snippet-level volumes:/networks: (hoisted by the header)
      top                     { next }
      /^[[:space:]]*profiles:/ { next }
      has_dri == 0 && /^[[:space:]]+devices:[[:space:]]*(#.*)?$/ {
        dev_hdr = $0; in_dev = 1; next
      }
      in_dev == 1 {
        if ($0 ~ /^[[:space:]]+-[[:space:]]+.*\/dev\/dri/) { next }
        if ($0 ~ /^[[:space:]]+-/) { print dev_hdr; in_dev = 0 }
        else { in_dev = 0 }
      }
      /^[[:space:]]*#lan-port:/ {
        if (lan != 1) { print; next }
        line = $0
        match(line, /^[[:space:]]*/)
        indent = substr(line, 1, RLENGTH)
        mapping = line
        sub(/^[[:space:]]*#lan-port:[[:space:]]*"/, "", mapping)
        sub(/".*$/, "", mapping)
        if (length(indent) <= 4) print indent "ports:"
        print "      - \"${LAN_BIND_IP:-127.0.0.1}:" mapping "\"  # opted in: ./manage.sh lan-ports"
        next
      }
      { print }
    ' "$src"
  } >> "$compose_file"
  return 0
}
