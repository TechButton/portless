#!/usr/bin/env bash
# lib/secrets.sh — per-install secrets for app compose templates
#
# Before 0.8.14 many templates fell back to a shared, public default when a
# variable was unset (AUTHENTIK_SECRET_KEY:-changeme-..., DB passwords
# :-changeme123, ...) and the installer never generated real values, so every
# portless install of those apps ran on the same known credentials. Templates
# now reference secrets as ${VAR:?...} (compose refuses to start without them)
# and this file generates a strong random value for each one at install /
# `manage.sh add` / `manage.sh regen` time.
#
# Convention: in compose templates, ${VAR:?...} is reserved for secrets whose
# names contain PASS, SECRET, KEY, TOKEN or HASH. Anything else that is
# required gets reported, not generated.

# shellcheck source=lib/common.sh
[[ -n "${PORTLESS_COMMON_LOADED:-}" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck disable=SC2034  # read by other libs as a load guard
PORTLESS_SECRETS_LOADED=1

# Defaults that shipped in templates / env.template before 0.8.14. A value
# matching this in an existing .env is reported, never silently rotated —
# most of these (DB passwords, admin passwords) are only read on first init,
# so changing .env alone would lock the app out of its own database.
_SECRETS_KNOWN_WEAK_RE='^(changeme.*|change_this.*|base64:changeme.*|MyPassword|CHANGE_ME)$'
_SECRETS_NAME_RE='(PASS|SECRET|KEY|TOKEN|HASH)'

# _secret_value_for <VAR> — a fresh value in the format the app expects
_secret_value_for() {
  case "$1" in
    AUTHENTIK_SECRET_KEY) gen_random_string 60 ;;
    HOMARR_SECRET_KEY)    gen_random_string 64 'a-f0-9' ;;   # must be 64 hex chars
    SPEEDTEST_APP_KEY)    printf 'base64:%s' "$(head -c 32 /dev/urandom | base64 | tr -d '\n')" ;;
    *_API_KEY)            gen_random_string 32 'a-f0-9' ;;   # *arr apps: 32 hex chars
    *SECRET*|*_KEY)       gen_random_string 50 ;;
    *)                    gen_random_string 32 ;;           # alphanumeric: safe in DB URLs (immich etc.)
  esac
}

# secrets_required_vars <file>... — variable names referenced as ${VAR:?...}
secrets_required_vars() {
  grep -ho '\${[A-Z0-9_]*:?' "$@" 2>/dev/null | sed 's/^\${//; s/:?$//' | sort -u || true
}

# _secrets_gen_wg_easy <env_file>
# wg-easy wants a bcrypt hash, not a password. Generate a password for the
# user (WG_EASY_PASSWORD) plus its hash, written single-quoted so compose
# doesn't try to interpolate the hash's '$' characters.
_secrets_gen_wg_easy() {
  local env_file="$1" pw hash
  if ! command -v htpasswd &>/dev/null && command -v apt-get &>/dev/null; then
    log_sub "Installing apache2-utils for htpasswd (wg-easy password hash)..."
    # -n: never block on a password prompt (manage.sh regen may run unattended)
    # shellcheck disable=SC2024  # the log is ours; only apt-get needs root
    sudo -n apt-get install -y -q apache2-utils >> "${LOG_FILE}" 2>&1 || true
  fi
  if ! command -v htpasswd &>/dev/null; then
    log_warn "htpasswd not found — cannot generate WG_PASSWORD_HASH for wg-easy (install apache2-utils, then run ./manage.sh regen)"
    return 1
  fi
  pw=$(env_get_var "$env_file" WG_EASY_PASSWORD)
  if [[ -z "$pw" ]]; then
    pw=$(gen_random_string 24)
    env_set_var "$env_file" WG_EASY_PASSWORD "$pw"
  fi
  # -i: password on stdin, so it never appears in htpasswd's argv
  hash=$(printf '%s' "$pw" | htpasswd -n -i -B -C 12 "" | cut -d: -f2) || return 1
  [[ -n "$hash" ]] || return 1
  env_set_var "$env_file" WG_PASSWORD_HASH "$hash" single
}

# secrets_ensure_env <env_file> <compose_snippet>...
# Generates every missing ${VAR:?} secret referenced by the given snippets
# and writes it to <env_file> (mode 600). Existing values are never changed.
secrets_ensure_env() {
  local env_file="$1"; shift
  [[ $# -gt 0 ]] || return 0
  [[ -f "$env_file" ]] || { (umask 077 && : > "$env_file"); }

  local var cur
  local -a generated=() weak=() unresolved=()
  while IFS= read -r var; do
    [[ -n "$var" ]] || continue
    cur=$(env_get_var "$env_file" "$var")
    if [[ -n "$cur" ]]; then
      [[ "$cur" =~ $_SECRETS_KNOWN_WEAK_RE ]] && weak+=("$var")
      continue
    fi
    if [[ ! "$var" =~ $_SECRETS_NAME_RE ]]; then
      unresolved+=("$var")
      continue
    fi
    if ! grep -q '^# ── Generated app secrets' "$env_file" 2>/dev/null; then
      printf '\n# ── Generated app secrets (portless) — unique to this install, keep private ──\n' >> "$env_file"
    fi
    case "$var" in
      WG_PASSWORD_HASH) _secrets_gen_wg_easy "$env_file" || { unresolved+=("$var"); continue; } ;;
      *)                env_set_var "$env_file" "$var" "$(_secret_value_for "$var")" ;;
    esac
    generated+=("$var")
  done < <(secrets_required_vars "$@")
  chmod 600 "$env_file" 2>/dev/null || true

  if (( ${#generated[@]} > 0 )); then
    log_ok "Generated ${#generated[@]} app secret(s) in ${env_file}: ${generated[*]}"
    log_sub "Admin passwords for apps that need one (e.g. GRAFANA_ADMIN_PASSWORD) are in that file."
  fi
  if (( ${#weak[@]} > 0 )); then
    log_warn "These .env values are still the old public defaults: ${weak[*]}"
    log_warn "Change the password inside each app first, then update ${env_file} to match —"
    log_warn "changing .env alone won't change a password an app already stored."
  fi
  if (( ${#unresolved[@]} > 0 )); then
    log_warn "Required .env values not set (compose will refuse to start these apps): ${unresolved[*]}"
  fi
  return 0
}
