#!/usr/bin/env bash
# lib/common.sh — Colors, logging, prompts, error handling
# shellcheck disable=SC2034

# ─── Terminal colors ────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RED=$'\033[0;31m'
  YELLOW=$'\033[1;33m'
  GREEN=$'\033[0;32m'
  CYAN=$'\033[0;36m'
  BLUE=$'\033[0;34m'
  MAGENTA=$'\033[0;35m'
  BOLD=$'\033[1m'
  DIM=$'\033[2m'
  RESET=$'\033[0m'
else
  RED='' YELLOW='' GREEN='' CYAN='' BLUE='' MAGENTA='' BOLD='' DIM='' RESET=''
fi

# ─── Logging ────────────────────────────────────────────────────────────────────

# Log location: a private per-user directory instead of the fixed, guessable
# /tmp/portless-install.log used before 0.8.14 (any local user could pre-create
# or symlink that path, and the log can contain secrets from error output).
PORTLESS_LOG_DIR="${PORTLESS_LOG_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/portless}"
if [[ -z "${LOG_FILE:-}" ]]; then
  (umask 077 && mkdir -p "$PORTLESS_LOG_DIR") 2>/dev/null || true
  LOG_FILE="${PORTLESS_LOG_DIR}/portless.log"
fi

# Write a plain-text (no ANSI) line to the log file
_log_to_file() {
  local logfile="${LOG_FILE}"
  # Create with restricted permissions on first write to protect secrets in log output
  if [[ ! -f "$logfile" ]]; then
    install -m 600 /dev/null "$logfile" 2>/dev/null || true
  fi
  printf '%s\n' "$*" >> "$logfile" 2>/dev/null || true
}

log_info()    { echo -e "${CYAN}[INFO]${RESET}  $*";  _log_to_file "[INFO]  $*"; }
log_ok()      { echo -e "${GREEN}[OK]${RESET}    $*";  _log_to_file "[OK]    $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; _log_to_file "[WARN]  $*"; }
log_error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; _log_to_file "[ERROR] $*"; }
log_step()    { echo -e "\n${BOLD}${BLUE}══ $* ══${RESET}"; _log_to_file ""; _log_to_file "══ $* ══"; }
log_sub()     { echo -e "  ${DIM}▸${RESET} $*"; _log_to_file "  > $*"; }
log_blank()   { echo ""; }

# Print a banner
banner() {
  local title="$1"
  local width=60
  local line
  line=$(printf '═%.0s' $(seq 1 $width))
  echo -e "${BOLD}${BLUE}"
  echo "╔${line}╗"
  printf "║  %-$((width - 2))s║\n" "$title"
  echo "╚${line}╝"
  echo -e "${RESET}"
}

# ─── Error handling ──────────────────────────────────────────────────────────────
die() {
  log_error "$*"
  exit 1
}

require_root() {
  [[ $EUID -eq 0 ]] || die "This step requires root privileges. Run with sudo."
}

# Run a command, log stdout+stderr to file, die on failure
run_cmd() {
  local desc="$1"; shift
  local logfile="${LOG_FILE}"
  log_sub "$desc"
  _log_to_file "  \$ $*"
  if "$@" >> "$logfile" 2>&1; then
    log_ok "$desc"
  else
    log_error "$desc — FAILED (see $logfile)"
    return 1
  fi
}

# ─── Prompt helpers ──────────────────────────────────────────────────────────────

# prompt_input <prompt> <default> → sets REPLY
prompt_input() {
  local prompt="$1"
  local default="$2"
  if [[ -n "$default" ]]; then
    echo -ne "${BOLD}${prompt}${RESET} ${DIM}[${default}]${RESET}: "
  else
    echo -ne "${BOLD}${prompt}${RESET}: "
  fi
  read -r REPLY
  if [[ -z "$REPLY" && -n "$default" ]]; then
    REPLY="$default"
  fi
}

# prompt_secret <prompt> → sets REPLY (no echo)
prompt_secret() {
  local prompt="$1"
  echo -ne "${BOLD}${prompt}${RESET}: "
  read -rs REPLY
  echo ""
}

# prompt_yn <prompt> <default Y|N> → returns 0 for yes, 1 for no
prompt_yn() {
  local prompt="$1"
  local default="${2:-N}"
  local choices
  if [[ "${default^^}" == "Y" ]]; then
    choices="Y/n"
  else
    choices="y/N"
  fi
  echo -ne "${BOLD}${prompt}${RESET} ${DIM}[${choices}]${RESET}: "
  read -r REPLY
  if [[ -z "$REPLY" ]]; then
    REPLY="$default"
  fi
  [[ "${REPLY^^}" == "Y" ]]
}

# prompt_select <prompt> <option1> <option2> ... → sets REPLY to chosen option
prompt_select() {
  local prompt="$1"; shift
  local options=("$@")
  echo -e "${BOLD}${prompt}${RESET}"
  local i=1
  for opt in "${options[@]}"; do
    echo -e "  ${CYAN}${i})${RESET} ${opt}"
    ((i++))
  done
  local choice
  while true; do
    echo -ne "Enter choice [1-${#options[@]}]: "
    read -r choice || die "Input closed (EOF) while waiting for selection: ${prompt}"
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
      REPLY="${options[$((choice - 1))]}"
      return 0
    fi
    log_warn "Please enter a number between 1 and ${#options[@]}"
  done
}

# prompt_checklist <prompt> <option1> <option2> ... → sets SELECTED_ITEMS array
# User enters comma-separated numbers or 'all'
prompt_checklist() {
  local prompt="$1"; shift
  local options=("$@")
  SELECTED_ITEMS=()

  echo -e "${BOLD}${prompt}${RESET}"
  echo -e "  ${DIM}Enter numbers separated by spaces, or 'all' for everything${RESET}"
  local i=1
  for opt in "${options[@]}"; do
    echo -e "  ${CYAN}${i})${RESET} ${opt}"
    ((i++))
  done
  echo -ne "Selection: "
  read -r selection

  if [[ "${selection,,}" == "all" ]]; then
    SELECTED_ITEMS=("${options[@]}")
    return 0
  fi

  for num in $selection; do
    if [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= ${#options[@]} )); then
      SELECTED_ITEMS+=("${options[$((num - 1))]}")
    fi
  done
}

# ─── Answers-file aware prompt helpers ───────────────────────────────────────────
#
# Each function checks INSTALL_<KEY> first. If the variable is set (from an
# answers file sourced at startup), the value is used automatically and a brief
# log line is printed. Otherwise the normal interactive prompt runs.
# Result is always in $REPLY, matching the underlying prompt_ functions.

ans_prompt_input() {
  local _key="INSTALL_${1}"
  if [[ -n "${!_key:-}" ]]; then
    REPLY="${!_key}"
    log_sub "$2: ${REPLY}  ${DIM}(answers file)${RESET}"
  else
    prompt_input "$2" "${3:-}"
  fi
}

ans_prompt_secret() {
  local _key="INSTALL_${1}"
  if [[ -n "${!_key:-}" ]]; then
    REPLY="${!_key}"
    log_sub "$2: ***  ${DIM}(answers file)${RESET}"
  else
    prompt_secret "$2"
  fi
}

ans_prompt_yn() {
  local _key="INSTALL_${1}"
  local _prompt="$2"
  local _default="${3:-N}"
  if [[ -n "${!_key:-}" ]]; then
    REPLY="${!_key}"
    log_sub "${_prompt}: ${REPLY}  ${DIM}(answers file)${RESET}"
    if [[ "${REPLY^^}" == "Y" ]]; then return 0; else return 1; fi
  fi
  prompt_yn "$_prompt" "$_default"
}

# ans_prompt_select <ANSWER_KEY> <prompt> [options...]
# Matches INSTALL_<KEY> against options using case-insensitive prefix match.
# Falls back to interactive prompt if no match is found.
ans_prompt_select() {
  local _key_name="$1"
  local _key="INSTALL_${1}"
  local _prompt="$2"; shift 2
  if [[ -n "${!_key:-}" ]]; then
    local _val="${!_key,,}"
    local _opt
    for _opt in "$@"; do
      # Use glob prefix match (not regex) so special chars like () — don't break
      if [[ "${_opt,,}" == "${_val}"* || "${_opt,,}" == *"${_val}"* ]]; then
        REPLY="$_opt"
        log_sub "${_prompt}: ${REPLY}  ${DIM}(answers file)${RESET}"
        return 0
      fi
    done
    log_warn "INSTALL_${_key_name}='${!_key}' did not match any option — prompting interactively"
  fi
  prompt_select "$_prompt" "$@"
}

# ─── Validation helpers ──────────────────────────────────────────────────────────

validate_domain() {
  local domain="$1"
  [[ "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?)*\.[a-zA-Z]{2,}$ ]]
}

validate_ip() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

validate_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 ))
}

# validate_email <email>
# Also rejects '{' and '}' even though they're technically legal in the local
# part of an email address — render_template()'s single-pass substitution
# means a value containing another key's {PLACEHOLDER} syntax gets re-substituted,
# which is exploitable when an email field is rendered into the same template
# as a secret (e.g. Pangolin's ACME_EMAIL + SECRET in config.yml.tmpl).
validate_email() {
  local email="$1"
  [[ "$email" != *"{"* && "$email" != *"}"* ]] \
    && [[ "$email" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]
}

# ─── System detection ────────────────────────────────────────────────────────────

detect_os() {
  if [[ -f /etc/os-release ]]; then
    local ID="" ID_LIKE="" VERSION_ID="" NAME=""
    # shellcheck source=/dev/null
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_ID="${OS_ID,,}"
    OS_ID_LIKE="${ID_LIKE:-}"
    OS_ID_LIKE="${OS_ID_LIKE,,}"
    OS_VERSION="${VERSION_ID:-}"
    OS_NAME="${NAME:-Unknown}"
  else
    OS_ID="unknown"
    OS_ID_LIKE=""
    OS_VERSION=""
    OS_NAME="Unknown"
  fi

  # Normalize to family
  if [[ "$OS_ID" == "ubuntu" || "$OS_ID" == "debian" || "$OS_ID_LIKE" =~ "debian" ]]; then
    OS_FAMILY="debian"
  elif [[ "$OS_ID" == "arch" || "$OS_ID_LIKE" =~ "arch" ]]; then
    OS_FAMILY="arch"
  elif [[ "$OS_ID" =~ ^(rhel|centos|fedora|rocky|almalinux)$ || "$OS_ID_LIKE" =~ "rhel" ]]; then
    OS_FAMILY="rhel"
  else
    OS_FAMILY="unknown"
  fi
}

# Detect current user's PUID/PGID
detect_user_ids() {
  DETECTED_USER=$(whoami)
  DETECTED_PUID=$(id -u)
  DETECTED_PGID=$(id -g)
}

# Auto-detect timezone
detect_timezone() {
  if command -v timedatectl &>/dev/null; then
    DETECTED_TZ=$(timedatectl show --property=Timezone --value 2>/dev/null || timedatectl | grep "Time zone" | awk '{print $3}')
  elif [[ -f /etc/timezone ]]; then
    DETECTED_TZ=$(cat /etc/timezone)
  else
    DETECTED_TZ="America/New_York"
  fi
}

# Auto-detect LAN IP
detect_lan_ip() {
  DETECTED_LAN_IP=$(hostname -I 2>/dev/null | awk '{print $1}' | tr -d '[:space:]')
  # Fallback
  if [[ -z "$DETECTED_LAN_IP" ]]; then
    DETECTED_LAN_IP=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' || echo "")
  fi
}

# ─── Dependency checks ───────────────────────────────────────────────────────────

check_command() {
  command -v "$1" &>/dev/null
}

require_command() {
  local cmd="$1"
  local pkg="${2:-$cmd}"
  if ! check_command "$cmd"; then
    die "'$cmd' is required but not installed. Install with: sudo apt install $pkg"
  fi
}

# Check if Docker compose v2 is available
check_compose_v2() {
  docker compose version &>/dev/null 2>&1
}

# ─── Port utilities ──────────────────────────────────────────────────────────────

port_in_use() {
  local port="$1"
  ss -tlnp "sport = :${port}" 2>/dev/null | grep -q ":${port}" || \
  netstat -tlnp 2>/dev/null | grep -q ":${port} "
}

# ─── File utilities ──────────────────────────────────────────────────────────────

ensure_dir() {
  local dir="$1"
  [[ -d "$dir" ]] || mkdir -p "$dir" || die "Failed to create directory: $dir"
}

backup_file() {
  local file="$1"
  if [[ -f "$file" ]]; then
    # -p keeps the original mode — without it a backup of a mode-600 file
    # (.env, which holds every generated secret) is created with the default
    # umask and ends up world-readable.
    cp -p "$file" "${file}.bak.$(date +%Y%m%d%H%M%S)"
    log_sub "Backed up ${file}"
  fi
}

# Template substitution: replace {KEY} with value in template file → output file
render_template() {
  local template="$1"
  local output="$2"
  shift 2
  # Remaining args: KEY=VALUE pairs
  local content
  content=$(cat "$template") || die "Cannot read template: $template"
  # NOTE: substitution is single-pass per key in argument order.
  # If a value contains {KEY} patterns matching later keys, those will
  # also be substituted. Callers must ensure values don't contain {WORD} literals.
  while [[ $# -gt 0 ]]; do
    local key="${1%%=*}"
    local value="${1#*=}"
    # Both the pattern and the replacement are quoted: an unquoted replacement
    # is subject to bash 5.2's patsub_replacement, which expands a literal '&'
    # in the value (common in generated passwords) to the matched text.
    content="${content//"{${key}}"/"${value}"}"
    shift
  done
  echo "$content" > "$output" || die "Cannot write to: $output"
}

# ─── Secrets / .env helpers ─────────────────────────────────────────────────────

# curl_bearer_header <token>
# Prints an "Authorization: Bearer" header line for `curl -H @file`. Use it as
# a process substitution directly on the curl command line so the token never
# appears in curl's argv (readable by every local user via ps / /proc):
#     curl -H @<(curl_bearer_header "$token") ...
# (curl >= 7.55 reads headers from a file with -H @file.)
curl_bearer_header() {
  printf 'Authorization: Bearer %s\n' "$1"
}

# gen_random_string <length> [charset]
# Prints <length> random characters drawn from [charset] (a tr(1) set,
# default A-Za-z0-9). Reads /dev/urandom in fixed-size chunks rather than
# piping into `head -c`, which would SIGPIPE tr and trip `set -o pipefail`.
gen_random_string() {
  local len="$1" charset="${2:-A-Za-z0-9}" out="" chunk
  while (( ${#out} < len )); do
    chunk=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc "$charset") || true
    out+="$chunk"
  done
  printf '%s' "${out:0:len}"
}

# env_get_var <env_file> <KEY>  — prints the value (surrounding quotes and a
# trailing " # comment" stripped), or nothing if unset.
env_get_var() {
  local env_file="$1" key="$2" line
  [[ -f "$env_file" ]] || return 0
  line=$(grep -E "^${key}=" "$env_file" 2>/dev/null | tail -1) || true
  line="${line#*=}"
  line="${line%%[[:space:]]#*}"
  line="${line#\'}"; line="${line%\'}"
  line="${line#\"}"; line="${line%\"}"
  printf '%s' "$line"
}

# env_set_var <env_file> <KEY> <value> [single]
# Sets KEY=value in an .env file without passing the value through sed (no
# metacharacter injection, and the value never appears in any argv). Pass
# "single" to write KEY='value' — required for values containing '$' such as
# bcrypt hashes, because docker compose interpolates unquoted .env values.
# The file is (re)written mode 600.
env_set_var() {
  local env_file="$1" key="$2" value="$3" quote="${4:-}"
  [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "env_set_var: invalid key: $key"
  if [[ "$quote" == "single" ]]; then
    [[ "$value" != *\'* ]] || die "env_set_var: value for $key contains a single quote"
    value="'${value}'"
  fi
  local tmp
  tmp=$(umask 077 && mktemp "${env_file}.XXXXXX") || die "Cannot create a temp file next to $env_file"
  if [[ -f "$env_file" ]]; then
    grep -vE "^${key}=" "$env_file" > "$tmp" || true
  fi
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$env_file"
}
