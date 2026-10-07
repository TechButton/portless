# shellcheck shell=bash
# templates/install-docker.sh — Docker CE from Docker's signed package repo
#
# Sourced (prepended) into the remote `bash -s` scripts that set up the
# Headscale and Netbird VPSes; templates/pangolin/vps-init.sh carries the same
# logic inline because it is uploaded as a single file. Keep them in sync.
#
# Replaces `curl -fsSL https://get.docker.com | sh` (0.8.14): piping a remote
# script straight into a root shell executes whatever that URL serves at that
# moment, with no integrity check. Here only the repository signing key is
# downloaded, its fingerprint is checked against Docker's published one, and
# packages come from apt/dnf, which verify every package signature.
#
# Defines one function and runs nothing by itself:
#   portless_install_docker   — must run as root

# Docker's release signing key: https://docs.docker.com/engine/install/ubuntu/
PORTLESS_DOCKER_GPG_FPR="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"

portless_install_docker() {
  if command -v docker >/dev/null 2>&1; then
    return 0
  fi
  if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Docker is not installed and this session is not root — install Docker first (https://docs.docker.com/engine/install/) or connect as root" >&2
    return 1
  fi
  [ -r /etc/os-release ] || { echo "ERROR: /etc/os-release missing — install Docker manually" >&2; return 1; }
  # shellcheck disable=SC1091
  . /etc/os-release

  if command -v apt-get >/dev/null 2>&1; then
    local repo_os codename
    case "${ID:-}" in
      ubuntu|debian) repo_os="$ID" ;;
      *)
        case " ${ID_LIKE:-} " in
          *" ubuntu "*) repo_os="ubuntu" ;;
          *" debian "*) repo_os="debian" ;;
          *) echo "ERROR: unsupported apt-based distro '${ID:-?}' — install Docker manually: https://docs.docker.com/engine/install/" >&2; return 1 ;;
        esac
        ;;
    esac
    if [ "$repo_os" = "ubuntu" ]; then
      codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
    else
      codename="${VERSION_CODENAME:-}"
    fi
    [ -n "$codename" ] || { echo "ERROR: cannot determine distro codename" >&2; return 1; }

    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq ca-certificates curl gnupg >/dev/null

    install -m 0755 -d /etc/apt/keyrings
    local key_tmp
    key_tmp=$(mktemp)
    curl -fsSL "https://download.docker.com/linux/${repo_os}/gpg" -o "$key_tmp"
    # Captured first, then matched in-shell: piping into `grep -q` can SIGPIPE
    # the producer and fail the check under `set -o pipefail`.
    local fprs
    fprs=$(gpg --show-keys --with-colons "$key_tmp" 2>/dev/null | awk -F: '$1 == "fpr" { print $10 }') || fprs=""
    case "
${fprs}
" in
      *"
${PORTLESS_DOCKER_GPG_FPR}
"*) ;;
      *)
        rm -f "$key_tmp"
        echo "ERROR: Docker repository key fingerprint mismatch — refusing to trust it" >&2
        return 1
        ;;
    esac
    install -m 0644 "$key_tmp" /etc/apt/keyrings/docker.asc
    rm -f "$key_tmp"

    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
      "$(dpkg --print-architecture)" "$repo_os" "$codename" > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
  elif command -v dnf >/dev/null 2>&1; then
    local repo_os="centos"
    [ "${ID:-}" = "fedora" ] && repo_os="fedora"
    dnf -y -q install dnf-plugins-core >/dev/null 2>&1 || true
    # dnf verifies packages against the repo's gpgkey (gpgcheck=1 in docker-ce.repo)
    dnf config-manager --add-repo "https://download.docker.com/linux/${repo_os}/docker-ce.repo" \
      || dnf config-manager addrepo --from-repofile="https://download.docker.com/linux/${repo_os}/docker-ce.repo"
    dnf -y -q install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  else
    echo "ERROR: no apt-get or dnf — install Docker manually: https://docs.docker.com/engine/install/" >&2
    return 1
  fi

  systemctl enable --now docker
}
