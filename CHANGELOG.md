# Changelog

## [1.0.0] — 2026-12-05

First stable release.

### Added

- **Express install wizard** (default): auto-detects system settings, offers
  ready-made media stack presets (Plex or Jellyfin, with or without VPN
  torrents, Minimal, Custom). `--advanced` restores every prompt.
- **Media-stack auto-wiring** (`lib/wire.sh`, `./manage.sh wire`): connects
  Prowlarr, Sonarr/Radarr/Lidarr, SABnzbd/qBittorrent, FlareSolverr, Bazarr,
  Recyclarr, Seerr and Homepage widgets; `./manage.sh creds` shows generated keys.
- **`./manage.sh doctor`**: end-to-end health check (Docker, mounts, perms, TLS, app APIs).
- **Backup and new-server rollout** (`lib/ops.sh`): `./manage.sh backup`,
  `./install.sh --from-backup`, `--migrate` for non-portless servers.
- New apps: Jellystat, Wizarr, Recyclarr, Unpackerr, Kometa, qBittorrent-VPN.

### Changed

- Updated image pins (Traefik, socket-proxy, Authentik, CrowdSec, Newt); several
  templates now use explicit `:latest`/`:stable` tags.
- README and getting-started docs updated for the new workflow.

## [0.8.14] — 2026-10-07

### ⚠️ Breaking — apps are no longer published on host ports

Every app template used to publish its web UI on all interfaces
(`"$RADARR_PORT:7878"`). That let anyone on the network reach
`http://<server-ip>:<port>` and skip Traefik's auth middleware entirely, and
because Docker programs iptables itself, `ufw` rules did not stop it. Traefik
also *depended* on those published ports: its rules pointed at
`http://<SERVER_LAN_IP>:<host-port>`.

Now:

- **Traefik routes to containers by name** (`http://radarr:7878`, using the
  catalog's `APP_SERVICE_PORT`). Traefik joins the stack's `default` network
  alongside `t3_proxy`. Host-network apps (Home Assistant, ESPHome,
  Homebridge, GPTWOL, ZeroTier) and hand-added services without a snippet keep
  the LAN-IP route.
- **Newt (Pangolin) targets containers by name too** and now sits on
  `default` + `t3_proxy`, and no longer on `socket_proxy`. A tunnel client that
  the Pangolin server can point at arbitrary targets shouldn't be able to reach
  the Docker API.
- Each template keeps its old mapping as an inert marker,
  `#lan-port: "$RADARR_PORT:7878"`. **To opt an app back into direct
  `http://<ip>:<port>` access:**
  ```bash
  ./manage.sh lan-ports on radarr          # or: on all
  ./manage.sh lan-ports bind 192.168.1.10  # LAN_BIND_IP — default 127.0.0.1 (this host only)
  ./manage.sh regen && docker compose -f ~/docker/docker-compose-$(hostname).yml up -d
  ```
  Opted-in ports bind to `${LAN_BIND_IP:-127.0.0.1}`, never `0.0.0.0`, unless
  you set it that way yourself. A published port still skips Traefik's auth, so
  only the app's own login protects it.
- LAN-only, non-HTTP services stay published but bind to
  `${LAN_BIND_IP:-127.0.0.1}`: Mosquitto (1883, 9001), MariaDB, PostgreSQL,
  Redis, Forgejo SSH (222) and the Dozzle agent (7007). Set `LAN_BIND_IP` to
  your LAN IP if IoT devices / DB clients / remote Dozzle need them.
- Still published on all interfaces, because the protocol needs it: Traefik
  80/81/443/444, Pi-hole DNS 53 tcp/udp, Plex (32400 + GDM/DLNA/companion
  ports; Plex clients and Plex remote access connect directly), qBittorrent and
  Transmission peer ports (6881, 51413 tcp/udp), Resilio Sync peer port (55555)
  and the WireGuard port of wg-easy (51820/udp). The Traefik dashboard port
  (`$TRAEFIK_PORT:8080`) was dropped from `compose/hs/traefik.yml`.

### Security — HIGH

- **Cloud Commander exposed the whole host.** `compose/hs/cloud-commander.yml`
  mounted host `/` read-only and `$DOCKERDIR` read-write behind an
  unauthenticated, published port. Anyone who reached it could read
  `.env`, `secrets/`, SSH keys and `/etc/shadow`, and could rewrite compose files
  and Traefik rules. It now mounts only `$DATADIR` and `$DOWNLOADSDIR`, and
  you reach it only through Traefik.
- **Published app ports bypassed auth and ufw.** See the breaking change above.

### Security — MEDIUM

- **Shared default credentials.** 26 templates fell back to public defaults
  when a variable was unset (`AUTHENTIK_SECRET_KEY:-changeme-…`, DB passwords
  `:-changeme123`, Grafana/Gotify/Flame/Flowise/… admin passwords, Mealie's
  `MyPassword`, an *empty* wg-easy password hash). `env.template` wrote
  `changeme` for Grafana/Gotify, and the Radarr/Sonarr/Lidarr/Prowlarr API
  keys, which the containers apply as their real API key, were literally
  `CHANGE_ME` on every install. Templates now use `${VAR:?…}` (compose refuses to
  start without a value). The new `lib/secrets.sh` generates a strong random
  value for each one, in the format the app expects (60-char Authentik key,
  64-hex Homarr key, `base64:` Laravel key, bcrypt hash for wg-easy, 32-hex
  *arr keys). It runs at install, on `manage.sh add`, and on `manage.sh regen`,
  and it never overwrites an existing value.
- **Raw Docker socket mounts.** WUD, Flame, Netdata and the Dozzle agent now
  use the read-only `socket-proxy` (`DOCKER_HOST` / `WUD_WATCHER_LOCAL_HOST`;
  for Flame, set *Settings → Docker → host* to `socket-proxy:2375`). The
  Authentik worker no longer mounts the socket at all, because it is only
  needed for managed outposts (instructions are in the template). Watchtower
  needs write access, so it gets its own `socket-proxy-rw` on a private
  `internal` network that only it joins, instead of `POST=1` on the shared
  proxy. DweebUI is a full container manager, so it keeps the socket, with a
  comment saying plainly that `:ro` on a socket does not restrict the API. The
  shared proxy in `compose/hs/socket-proxy.yml` is now `POST=0` and `:ro`. The
  generated proxy gains GET-only `IMAGES=1`/`INFO=1` (WUD, Dozzle, Portainer
  need them) and `read_only: true`.
- **Mutable tags on security-critical images.** Pinned to versions:
  Traefik `v3.7.14`, socket-proxy `3.4.6`, TinyAuth `v3.6.2` (last v3 release;
  v4+/v5 changed the config format), Authentik `2026.8.3`, Newt `1.18.1`,
  CrowdSec `v1.8.1`, traefik-crowdsec-bouncer `0.5.0`, and on the VPS Pangolin
  `ee-1.24.0`, Gerbil `1.5.2`, Traefik `v3.7.14`, badger `v1.7.0` (the set
  Pangolin's own installer deploys for 1.24). Home-server pins are
  `*_VERSION_PIN` variables in `.env`. App images stay on `:latest`, which is
  the project's stated convention (`docs/adding-apps.md`).
- **`curl https://get.docker.com | sh` as root** on Headscale/Netbird/Pangolin
  VPSes is replaced by Docker's signed apt (or dnf) repository: keyring plus
  `signed-by`. The repo key's fingerprint
  (`9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88`) is checked before it is
  trusted. The shared logic is in `templates/install-docker.sh`, and
  `vps-init.sh` carries the same logic inline.
- **`NOPASSWD:ALL` for the Pangolin deploy user.** Sudo is now scoped to
  `docker` plus a root-owned `/usr/local/sbin/portless-vps-init`, which is
  installed while still connected as root. The rule is validated with
  `visudo -c` before it goes live, and the deploy user owns `/opt/pangolin`.
  Docker access on its own is still root-equivalent, so this narrows unrelated
  sudo use; it is not a sandbox. Disabling root SSH login now actually works:
  it used to run as the new user without sudo, so it always failed with only a
  warning.

### Security — LOW

- `render_template`: the replacement is now quoted. Under bash 5.2's default
  `patsub_replacement`, a `&` in a value (passwords!) expanded to the matched
  `{KEY}` text, so `a&b` became `a{KEY}b`. Reproduced on bash 5.2 before and
  after the fix.
- `.env` is rendered under `umask 077` instead of being world-readable until
  the later `chmod 600`. `backup_file` now uses `cp -p`, because `.env.bak.*`
  copies were created world-readable.
- The Cloudflare API token is no longer in curl's argv (visible to every local
  user via `ps`). It is passed as `-H @<(…)` from a builtin `printf`. This
  applies to install.sh token validation, `cf_init` and `_cf_api`.
- Pangolin setup-output redaction used `sed -e "s/<password>/…/"`, which put
  the admin password in sed's argv. It is now a pure-bash literal substitution.
- Fixed `/tmp` paths: VPS-side uploads (`portless-vps-init.sh`,
  `pangolin-cfg.json`, every `.cjs` helper) now go to a per-run
  `mktemp -d` directory with mode 700 (`_pang_remote_mktemp` / `_pang_run_cjs`).
  The install log moved from `/tmp/portless-install.log` to
  `~/.local/state/portless/install.log` (mode 700 dir), the migration drop
  folder moved from `/tmp/portless-migration` to `~/portless-migration` (mode
  700), and the local Pangolin stderr capture uses `mktemp`.
- `api.insecure: true` / `dashboard: true` in the Pangolin VPS Traefik config
  are now `false`.
- Auth defaults disagreed: `install.sh` assumed `tinyauth` when writing the
  compose file but `none` when creating secrets. Worse, `lib/traefik.sh`
  defaulted `TRAEFIK_AUTH_SYSTEM=tinyauth` at source time, so `manage.sh`
  ignored the user's actual choice. There is now one resolver,
  `traefik_auth_system()`, with one default.

### Fixed — found along the way

- **`manage.sh pangolin fix-all --dry-run` applied the fixes anyway**, because
  the flag was read from the wrong position (`$3` instead of `$2`). The same
  bug affected `fix-404`. Separately, the 0.8.13 `--force` flag for
  `fix_pangolin.cjs` couldn't be passed through at all. Both now work:
  `fix-all [--dry-run|--force]`.
- **`manage.sh add` retry duplicated the service.** Since 0.8.13 marks the
  app installed only at the end, a retry after a failure appended the compose
  snippet a second time and broke the YAML. Appending is now idempotent.
- **Snippets with named volumes broke the compose file.** Authentik, Immich,
  Gamevault, Paperless-ngx and Prometheus end with a top-level `volumes:`
  block, which was spliced into the middle of `services:`, so every app added
  after them became a "volume". Those blocks are now hoisted into the
  generated header. Volume names are unchanged, so existing data is kept.
- Install, `manage.sh add` and `regen` share one snippet appender
  (`compose_append_app_snippet`) instead of three copies.
- `DOCKER_API_VERSION=1.41` is no longer forced on Traefik. Docker Engine 29.0
  raised the minimum API version to 1.44 (a later 29.x release lowered it back
  to 1.40), so the forced value broke Traefik's Docker provider on some
  engines. Traefik negotiates the version itself.
- `.gitattributes` forces LF, so a Windows clone with `core.autocrlf=true`
  doesn't check out CRLF shell scripts.

### Upgrade notes (existing installs)

1. `git pull`, then `./manage.sh regen` (this rewrites the compose file and
   Traefik rules, and generates any newly required secrets), then
   `docker compose -f ~/docker/docker-compose-$(hostname).yml up -d --remove-orphans`.
2. **If you open apps by `http://<ip>:<port>`**, that stops working. Use
   `https://<app>.<domain>`, or opt specific apps back in with
   `./manage.sh lan-ports on <app>` plus `./manage.sh lan-ports bind <LAN-IP>`
   before running `regen`.
3. **Pangolin users:** resources registered before 0.8.14 target
   `<LAN-IP>:<port>`, which no longer answers once ports are unpublished. For
   each exposed app, re-register it with
   `./manage.sh pangolin remove <app> && ./manage.sh pangolin add <app>`, then
   re-apply `./manage.sh pangolin auth <app> on|off`. Alternatively, keep the
   old routing with `lan-ports on <app>` + `lan-ports bind <LAN-IP>`.
4. **Existing `.env` values are never rotated.** If `regen` warns that a value
   is "still the old public default" (`changeme`, `CHANGE_ME`, …), change the
   password inside the app first, then update `.env` to match. Most of these
   are only read when the app's database is first initialised. For the *arr
   API keys, set a new key in `.env`, restart the app, and update anything
   that calls its API (Prowlarr, Overseerr/Jellyseerr, Notifiarr, …).
5. `.env` keeps any old `TRAEFIK_VERSION_PIN=3.3` / `TINYAUTH_VERSION_PIN=v3`.
   Bump them to `v3.7.14` / `v3.6.2` (and add `SOCKET_PROXY_VERSION_PIN`,
   `CROWDSEC_VERSION_PIN`, `AUTHENTIK_VERSION_PIN`, `NEWT_VERSION_PIN` if you
   want to control those too; the templates have the same defaults).
6. Flame: set *Settings → Docker → Docker host* to `socket-proxy:2375`.
   Authentik managed outposts: see the comment in `compose/hs/authentik.yml`.
7. VPSes provisioned by earlier versions keep their `NOPASSWD:ALL` sudoers
   file. To scope it, replace `/etc/sudoers.d/90-portless-<user>` with the rule
   in `lib/pangolin.sh` (search for `PORTLESS_DEPLOY`).

## [0.8.13] — 2026-07-16

### Fixed — critical: `_check_resume` could silently abort the entire installer

Found while tracing through the install flow end-to-end (not from static review):
when a partial install exists and the user answers **No** to "Resume from
where you left off?", `_check_resume`'s last statement was
`[[ "$REPLY" == "Y" ]] && _restore_cfg_from_state ...` — with the answer "No",
that `&&` expression is false, so the function returned 1. Since `_check_resume`
is called bare in `main()` under `set -euo pipefail`, returning 1 there
silently killed the whole installer the moment someone declined to resume, with
no error message. Confirmed with an isolated repro before and after the fix.
Now returns 0 explicitly regardless of the user's answer — declining to resume
is a normal outcome, not a failure.

### Security / correctness — second follow-up pass (post-0.8.12)

Twelve more fixes, mostly non-injection correctness/reliability issues that
surfaced from re-reading the files touched in 0.8.12 plus files not yet looked
at closely (`gui.sh`, `lib/docker.sh`):

- **`gui.sh` — resume-install always reported success** — routed through `_run`,
  whose `"$@" || true` discards the wrapped command's exit code, so
  `./gui.sh` run non-interactively (`./gui.sh && echo ok`) reported success
  even when a resumed install actually failed. Now calls `install.sh` directly
  so its exit code propagates, matching the fresh-install path.
- **Plaintext SSH password persistence window (`lib/pangolin.sh`,
  `lib/headscale.sh`, `lib/netbird.sh`)** — all three "connect to existing VPS"
  wizards wrote the plaintext SSH password to state and blanked it in a
  separate, later call (or, in `headscale_wizard_existing`, never blanked it
  at all) — an interruption between the two left the password sitting in
  `.portless-state.json`. Now the password is simply never written in the
  first place when `ssh_auth == password`.
- **`lib/cloudflare.sh` — two functions reported success on API failure** —
  `cf_delete_tunnel_dns()` and `cf_enable_proxy_on_pangolin()` didn't check
  the Cloudflare API response's `success` field, unlike every other mutating
  call in the file. Now checked, with per-record warnings for the bulk-proxy
  function rather than aborting the whole batch on one failure.
- **`manage.sh cmd_add` — state marked "installed" before setup actually
  succeeded** — a failure in the compose/Traefik/Pangolin steps (which `die`
  aborts the whole script on) left state saying the app was installed with
  nothing actually set up; a retry then refused to finish because
  `app_is_installed` only checks state. Moved the state write to the end,
  after everything else succeeds. Also fixed the identical dead-code pattern
  in `_pangolin_add_single` (bare `resource_id=$(...)` under `set -e` made its
  own `else`-branch error message unreachable) and `cmd_remove`'s destructive
  `&&`-chain (a Pangolin-removal failure aborted the function before the
  container/Traefik/state cleanup that follows it, despite the user having
  already confirmed the destructive prompt).
- **`lib/mount.sh` — NFS/SMB hardening** — added `nosuid,nodev,noexec` to both
  the live mount and fstab entry for NFS and CIFS (blocks a compromised/malicious
  server from planting a setuid/device/executable file), added
  `file_mode=0660,dir_mode=0770` to the CIFS mount (was falling back to
  server-reported, often world-readable permissions), surfaced the
  post-mount `chown` failure as a warning instead of swallowing it silently,
  and fixed the existing-mount detector to decode `/proc/mounts`' octal-escaped
  paths (`\040` for space, etc.) before comparing, so a data directory
  containing a space is now detected correctly.
- **`lib/traefik.sh` — weak password hashing + unvalidated auth fields** —
  `htpasswd` was called without `-C`, defaulting to bcrypt cost 5 (well below
  the 2026 OWASP-recommended minimum) for both Basic Auth and TinyAuth
  credentials; now `-C 12`. Also rejects a Basic Auth username starting with
  `-` (would be parsed as an htpasswd flag) or containing `:`, and validates
  the TinyAuth email against the same `validate_email()` used for Pangolin's
  ACME email (the `users_file` format is `email:hash`, so a colon in the
  email would corrupt it).
- **`lib/cloudflare.sh` — token verified only by non-emptiness** — `cf_init()`
  now calls Cloudflare's `/user/tokens/verify` before the wizard proceeds
  through account/zone lookup and tunnel/DNS creation, so a bad token fails
  immediately instead of after Cloudflare-side resources already exist with
  nothing in local state pointing back at them.
- **`lib/docker.sh` — network creation failure was a warning, not fatal** —
  if `docker network create` failed (e.g. subnet collision) the installer
  proceeded anyway; `docker compose up` would then silently auto-create the
  network with default settings instead of the intended subnet, a much
  harder-to-diagnose failure discovered downstream. Now dies immediately with
  a pointer to the log.
- **`gui.sh` — assorted minor fixes** — the app-selection wizard page
  swallowed Cancel and continued the install with zero apps instead of
  aborting like every other page; the auth-toggle screen's jq filter spliced
  `$app` in unescaped (same defect class fixed for `state_set()` in 0.8.12,
  just not attacker-reachable today); `_state_get`'s failure path was
  `sf=$(...) || echo ""` (prints a stray blank line, never actually assigns
  `sf=""`) instead of `|| sf=""`; removed two unused dimension-helper functions.
- **`lib/pangolin.sh` — secret-bearing temp files not cleaned up on failure**
  — `tmp_config` (holds the Pangolin instance secret) and friends were only
  `rm -f`'d after all four VPS uploads succeeded; a failure partway through
  left them on disk indefinitely. Added an EXIT trap. Separately, the
  VPS-host-side `/tmp/pangolin-cfg.json` (admin password + Newt secret in
  plaintext) was only cleaned up if BOTH `docker cp` steps succeeded
  (`&&`-chained with the `rm -f`) — a failure in the second `docker cp` left
  it on the VPS indefinitely; cleanup is now unconditional. Also closed a
  `mktemp -u` TOCTOU race on the SSH ControlMaster socket path (switched to
  `mktemp -d`), and fixed the ControlMaster open/reconnect calls to actually
  use `sshpass` for password-auth VPSes — previously they'd hang on an
  invisible password prompt (output redirected to `/dev/null`) and the
  120-second wait would misreport "Pangolin API not responding" for what was
  really an authentication problem.
- **`lib/traefik.sh` — dead code and swallowed failures in the staging-cert
  toggle** — the first of two `sed` calls meant to enable Let's Encrypt
  staging mode targeted a commented-out line that `traefik_write_compose_service()`
  never actually writes, making it a permanent no-op (removed). The one `sed`
  that does work had its result unverified; now checked, and both places that
  remove the staging flag now warn if the `sed` didn't actually remove it,
  instead of risking Traefik staying pinned to Let's Encrypt staging
  (browser-untrusted certs) with no error surfaced.

## [0.8.12] — 2026-07-16

### Fixed — VERSION file drift

`VERSION` had been stuck at `0.8.5` since the 0.8.6/0.8.11 releases despite README.md
and this CHANGELOG correctly advancing — bumped to match reality.

### Security — follow-up code audit (post-0.8.11)

A broader audit covering files the v0.8.11 SDL/STRIDE/PASTA pass didn't reach
(`install.sh`, `manage.sh`, `gui.sh`, `lib/traefik.sh`, `lib/headscale.sh`,
`lib/netbird.sh`, `lib/tailscale.sh`, `lib/mount.sh`, `lib/docker.sh`) plus a
second look at files it did (`lib/pangolin.sh`, `lib/state.sh`,
`templates/pangolin/*.cjs`) for defects that survived the first pass. 15 findings
fixed:

- **`lib/pangolin.sh` — unvalidated site ID → RCE** — the manual-credential
  fallback path (used when site auto-detection finds 0 or >1 sites) accepted
  `PANGOLIN_SITE_ID` with no format check, unlike the equivalent prompt in
  `pangolin_wizard_existing`. The value was later interpolated unquoted into both
  a `node -e` JavaScript string and an SSH remote command, letting a crafted site
  ID execute arbitrary code in the Pangolin container or on the VPS. Now validated
  against `^[0-9]+$` at every entry point (including the setup-script stdout
  parse path).
- **Subdomain injection chain (`manage.sh` → `lib/state.sh` → `lib/traefik.sh`)** —
  a custom subdomain entered via `./manage.sh add <app>` was never validated,
  then spliced unescaped into a raw jq filter (state corruption) and into a
  Traefik `Host()` rule inside a YAML heredoc (arbitrary router/middleware
  injection into the shared file-provider directory, potentially bypassing auth
  on unrelated apps). Both `manage.sh` and `traefik_gen_rule()` now reject
  anything that isn't a valid DNS label.
- **`install.sh` — SSH option injection in the migration flow** — the SSH port
  and key-path prompts during "migrate from old server" were unvalidated and
  expanded unquoted as `ssh` arguments, letting a crafted port value (e.g.
  `22 -o ProxyCommand=...`) execute arbitrary commands. Port is now validated
  numeric and `ssh` is invoked via an array instead of unquoted word-splitting;
  the two `rsync -e` invocations use a `printf %q`-quoted string for the same
  reason.
- **`install.sh` — `--answers` path injection via `sg -c`** — when Docker was
  just installed and the script re-execs itself under `sg docker -c "..."` to
  activate group membership without a logout, the answers-file path was spliced
  unescaped into a string handed to a second shell for parsing. Now built with
  `printf %q` per segment.
- **`lib/headscale.sh` — unvalidated username/namespace → SSH injection** — the
  Headscale username/namespace prompt (both the "install fresh" and "connect to
  existing" wizards) had no format check before being interpolated into remote
  SSH commands. Now validated against `^[a-z0-9][a-z0-9_-]*$` at every entry
  point, matching the fix already applied to `PANGOLIN_ORG_ID` in v0.8.11.
- **`install.sh` — broken "start fresh anyway?" resume logic** — choosing to
  start fresh over a completed install left the old state file in place, so
  every `_phase_is_done` check in `main()` still read "complete" from it, every
  phase was skipped, and the "Already complete" log lines crashed under `set -u`
  referencing `CFG_*` variables that were never (re)populated this run. The old
  state file is now backed up and moved aside before continuing.
- **`lib/mount.sh` — path traversal in the custom NFS folder-name prompt** — a
  folder name containing `..` could mount an NFS export outside the intended
  data directory (e.g. onto `/etc/cron.d`). Now rejects `/`- and `..`-containing
  names and canonicalizes+verifies the resolved path stays under the mount root.
- **`lib/traefik.sh` — TinyAuth login unreachable in hybrid tunnel mode** — the
  TinyAuth router was hardcoded to `websecure-internal` only, so in hybrid mode
  (local + tunnel) remote users got a 404 trying to reach the login page and
  could never obtain a session cookie, breaking SSO for every
  `chain-tinyauth`-protected app when accessed remotely. Now adds
  `websecure-external` in hybrid mode, matching `traefik_gen_rule()`.
- **`lib/common.sh`/`lib/pangolin.sh` — ACME email could leak the Pangolin
  secret** — `render_template()`'s documented single-pass-substitution
  limitation was concretely exploitable: an ACME/admin email containing
  `{SECRET}` got re-substituted when rendered into the same config as the actual
  Pangolin secret, and the resulting (secret-bearing) value was later
  echoed/logged. Added `validate_email()` (rejecting `{`/`}`) and applied it to
  both email prompts in the Pangolin fresh-install wizard.
- **`lib/state.sh` — no locking on state read-modify-write** — concurrent
  install/manage invocations could race on `pangolin_next_port()`'s
  read-then-increment, allocating the same internal port to two apps, or lose
  either side of two overlapping `state_set()` writes. Both are now wrapped in
  `flock`-protected critical sections (verified with a 20-way concurrent
  allocation test — 20/20 unique ports, no lost writes).
- **`lib/headscale.sh` — pre-auth key in plaintext, world-readable compose
  file** — the Headscale pre-auth key was baked directly into the generated
  compose file's `environment:` block, and that file is never `chmod`'d (unlike
  the state/log files). Moved to a `chmod 600` `secrets/headscale.env`
  referenced via `env_file:`, matching the fix already applied to Cloudflare's
  `TUNNEL_TOKEN` and Pangolin's `NEWT_SECRET` in earlier releases.
- **Non-idempotent tunnel setup (`headscale.sh`/`netbird.sh`/`tailscale.sh`)** —
  re-running `./manage.sh tunnel setup` appended a duplicate service block to
  the compose file every time, unlike the already-idempotent Pangolin/Cloudflare
  equivalents. All three now check for an existing `container_name:` block first.
- **`templates/pangolin/add_resource.cjs` — reintroduced the `isShareableSite`
  redirect-loop bug** — the resource INSERT explicitly set `sso` (documented as
  defaulting to 1) but never set `isShareableSite`, which defaults the same way
  on some EE schema versions and causes the same UI redirect loop
  `fix_pangolin.cjs`'s Fix 1 exists to repair — so every newly-created resource
  was born broken. Now set to `0` explicitly when the column exists.
- **`templates/pangolin/fix_pangolin.cjs` — blanket fixes could revert
  deliberate admin config** — Fixes 2-4 (re-enable all disabled
  resources/targets, force `targets.method` back to `http`) had no way to tell
  "still broken from the setup-time bug" apart from "an admin deliberately
  disabled this" or "this target genuinely terminates TLS." They now report
  what they'd change and require a new `--force` flag to actually apply it.
  Also fixed an unguarded `TypeError` in the domain-relinking branch (missing
  try/catch, unlike its sibling branch) that could abort the script before
  Fixes 6-9 ran.
- **Systemic jq *value* injection in `state_set()` filters** — the v0.8.11 audit
  sanitized filter *keys* in `state_set_num`/`state_set_bool` but every other
  call site across `install.sh`, `manage.sh`, `lib/pangolin.sh`,
  `lib/cloudflare.sh`, `lib/headscale.sh`, `lib/netbird.sh`, `lib/tailscale.sh`
  still spliced unescaped free-text *values* (paths, emails, secrets, custom
  names) directly into hand-written jq filter strings. Added `_jq_arg()` — a
  thin wrapper around `jq -n --arg` — and applied it at every affected call
  site. Also replaced a `sed`-based `.env` rewrite for the CrowdSec bouncer key
  in `manage.sh` with a `grep -v`+append rewrite, closing the same
  metacharacter-injection class for a value not sourced from user input but
  cheap to fix while in the area.

### Documentation

Added a "Pangolin/Newt version notes" section to `docs/pangolin-guide.md`
covering changes since 1.15.4/1.9.1 relevant to self-hosted operators: site
provisioning keys (1.17+), the `acme.json` cert-scraping change (1.18+), and the
SSH private-resource migration (1.19+, requires Newt 1.13.0+). portless deploys
Pangolin/Newt on mutable `ee-latest`/`latest` tags, so no version pin needed
updating — these are awareness notes, not compatibility fixes.

## [0.8.11] — 2026-03-07

### Security — SDL + STRIDE/PASTA threat-model review

Full Security Development Lifecycle audit followed by STRIDE and PASTA threat modelling. 19 findings resolved across 7 files.

#### SDL findings (11)

- **`lib/state.sh` — jq key injection** — `state_set_num()` and `state_set_bool()` now validate the key argument against `^[a-zA-Z0-9._]+$` before interpolating it into a jq filter string. Unsanitised keys could have escaped the jq expression.
- **`lib/state.sh` — port range exhaustion** — `pangolin_next_port()` now emits a warning at port ≥ 65500 and dies at ≥ 65535, preventing silent wrap-around or invalid port allocation.
- **`lib/state.sh` — state file permissions** — `state_init()` now runs `chmod 600` on the state file immediately after creation so credentials stored there are not world-readable before the first write.
- **`lib/common.sh` — log file permissions** — `_log_to_file()` creates the log file with `install -m 600 /dev/null` on first write, preventing a window where the file is world-readable.
- **`lib/cloudflare.sh` — `noTLSVerify: true`** — `cf_configure_tunnel_wildcard()` had `"noTLSVerify": true` in the Cloudflare ingress config. Changed to `false` so origin TLS is always verified.
- **`lib/cloudflare.sh` — tunnel token in compose env** — `TUNNEL_TOKEN` was written inline in the docker-compose `environment:` block (visible via `docker inspect`). Now written to `secrets/cloudflared.env` (chmod 600) and referenced via `env_file:`.
- **`lib/pangolin.sh` — SSH host key TOFU** — all three SSH init functions (`_pang_init_connection`, `_nb_init_ssh`, `_hs_init_connection`) now emit an explicit warning when `StrictHostKeyChecking=accept-new` is active so operators know the first connection is TOFU and can verify fingerprints manually.
- **`lib/pangolin.sh` — sed log redaction metacharacter injection** — log redaction of `admin_password` and `newt_secret` used raw string interpolation in `sed`. Added `_pang_sed_escape()` to escape all sed metacharacters before substitution.
- **`lib/pangolin.sh` — org ID shell injection** — `PANGOLIN_ORG_ID` is interpolated into SSH remote commands. Both entry points (`_pang_prompt_manual_credentials`, `pangolin_wizard_existing`) now validate the value against `^[a-z0-9][a-z0-9_-]*$` before use.
- **`lib/pangolin.sh` — resource ID injection** — `pangolin_remove_resource()` validates `resource_id` against `^[0-9]+$` before passing it to the API.
- **`lib/pangolin.sh` — SSH authorized_keys command injection** — `pangolin_copy_ssh_key()` piped the public key content via a variable expansion into a remote command. Replaced with `printf '%s\n' "$pub_key_content" | _pang_ssh "cat >> ~/.ssh/authorized_keys"` so the key value never touches the remote shell command line.

#### STRIDE / PASTA findings (8)

- **`lib/pangolin.sh` — `AllowTcpForwarding yes`** (Elevation of Privilege) — SSH hardening block changed to `AllowTcpForwarding local`, restricting TCP forwards to loopback. Prevents the VPS from being used as a general-purpose jump host.
- **`lib/pangolin.sh` — Pangolin config file permissions** — `chmod 600` added for `/opt/pangolin/config/config.yml` on the VPS. The config contains secrets (DB passwords, JWT keys).
- **`lib/pangolin.sh` — Newt secrets in compose env** — `NEWT_SECRET`, `NEWT_ID`, and `PANGOLIN_ENDPOINT` were written inline in the Newt docker-compose `environment:` block. Moved to `secrets/newt.env` (chmod 600) referenced via `env_file:`.
- **`templates/pangolin/pangolin-compose.yml.tmpl` — mutable image tags** — Added comment block documenting that `ee-latest` and `latest` tags are mutable; advises pinning images to SHA digests for production use with instructions on how to verify digests.
- **`lib/state.sh` — `state_set_bool()` value validation** — enforces only `true` or `false` as valid values, preventing boolean fields from being set to arbitrary strings.
- **`lib/state.sh` — `state_set_num()` integer validation** — enforces non-negative integer values, preventing numeric fields from being set to negative numbers or non-numeric strings.
- **`lib/common.sh` — `render_template()` single-pass substitution** — added comment documenting that template rendering is single-pass and template variable names must not contain content matching other variable patterns.
- **`lib/state.sh` — `state_init()` permissions race** — `chmod 600` is now called immediately after the heredoc write (before any further state operations) to minimise the window during which the file is world-readable.

---

## [0.8.6] — 2026-03-05

### Security — `setup_pangolin.cjs` audit and hardening

- **Path traversal fix** — `cfgPath` (from `process.argv[2]`) is now resolved with `path.resolve()` and rejected unless it starts with `/tmp/`. This prevents arbitrary file reads and deletes if the argument is attacker-controlled.
- **SQL injection hardening** — `getColumns()` now validates `tableName` against an explicit `ALLOWED_TABLES` allowlist before issuing the `PRAGMA table_info(...)` query. Dynamic column names in INSERT statements are documented as derived from hardcoded ternary pairs with no user input path.
- **`newtSecret` plaintext exposure** — Removed `newt_secret=…` from the `SETUP_RESULT` stdout line; the secret no longer appears in Docker logs or the install log file. `pangolin.sh` now assigns `NEWT_SECRET` from its local variable instead of parsing it back from output. The log write in `pangolin.sh` is also piped through `sed` to redact `admin_password` and `newt_secret`.
- **Input validation** — All eight config fields (`email`, `password`, `setupToken`, `orgId`, `orgName`, `siteName`, `newtId`, `newtSecret`) are validated for presence, string type, max length, and email format before any database operations begin.

---

## [0.8.5] — 2026-03-02

### Fixed — Pangolin dashboard empty (critical)

- **`roleActions` / `userActions` missing** (`setup_pangolin.cjs`, `fix_pangolin.cjs`)
  Pangolin EE enforces permissions via the `roleActions` table for every API call, even
  for roles with `isAdmin = 1`. Without rows in `roleActions`, every request returns
  403 "User does not have permission perform this action", so the dashboard renders with
  empty sites and resources. `setup_pangolin.cjs` now populates `roleActions` and
  `userActions` with all 117 actions immediately after the admin role is created.
  `fix_pangolin.cjs` gains Fix 8 to backfill both tables on existing installs.

- **`termsAcceptedTimestamp` null** (`fix_pangolin.cjs`)
  Pangolin EE may block dashboard rendering if the admin user's `termsAcceptedTimestamp`
  is null. The field is now set during initial DB setup in `setup_pangolin.cjs` and
  backfilled by `fix_pangolin.cjs`.

---

## [0.7.0] — 2026-03-02

### Fixed — Pangolin tunnel (critical)

- **WireGuard endpoint split** (`pangolin-config.yml.tmpl`, `pangolin.sh`)
  Cloudflare proxy only forwards TCP; WireGuard uses UDP. Using the same hostname for
  both the dashboard and the WireGuard endpoint prevented the tunnel from connecting.
  Fix: `pangolin.<domain>` stays Cloudflare-proxied (HTTPS/dashboard), a new
  `wg.<domain>` DNS-only A record is created for the WireGuard endpoint.
  DNS records are now created automatically during VPS setup.

- **`sso` column defaults to 1 in Pangolin EE** (`add_resource.cjs`)
  Resources registered without `--sso 1` still got `sso=1` from the column default,
  causing every resource to demand a Pangolin login. `add_resource.cjs` now always
  writes `sso` explicitly (0 or 1) so the default is never used.

- **`domainId` null** (`add_resource.cjs`)
  Resources with a null `domainId` are silently ignored by Pangolin's routing engine —
  no Traefik rules are generated, so every request returns 404. The script now
  auto-discovers the correct `domainId` by matching the resource's full domain against
  the `domains` table.

- **`sites.pubKey` must be NULL for Newt** (`setup_pangolin.cjs`, documented)
  If a non-null public key is stored in `sites.pubKey` before Newt connects, Pangolin
  logs "Public key mismatch" and overwrites with the old key. Newt has no corresponding
  private key and the WireGuard handshake fails silently. The key must be left NULL so
  Pangolin accepts whatever key Newt presents on first connect.

- **Newt container capabilities** (`install.sh`, `pangolin.sh`)
  Added `cap_add: [NET_ADMIN]` and `sysctls: net.ipv4.conf.all.src_valid_mark=1` to
  the Newt compose snippet. Required for userspace WireGuard to function inside Docker.

- **`SEERR_PORT` / `READMEABOOK_PORT` missing** (`templates/env.template`)
  Added the missing port variables so containers start without `.env` warnings.

- **`userResources` missing** (`add_resource.cjs`, `fix_pangolin.cjs`)
  Pangolin EE requires a row in `userResources` for each (user, resource) pair in
  addition to `roleResources`. Without it the dashboard shows empty connections and
  settings even after successful login. `add_resource.cjs` now populates `userResources`
  for every org user on each new resource insert.

### Added — new `fix_pangolin.cjs` repair script (`templates/pangolin/`)

A comprehensive DB repair script that can be run at any time to fix common issues:
1. Clear `isShareableSite=1` (causes UI redirect loop with `enableProxy=1`)
2. Ensure `enableProxy=1` on all resources
3. Enable all resources and targets
4. Reset `targets.method` from `https` to `http` (prevents TLS handshake failures)
5. Create missing `domains` table records and link resources
6. Link admin role to all resources via `roleResources`
7. Populate `userResources` for all org users (dashboard visibility)

Run manually:
```bash
./manage.sh pangolin repair-db
```

---

## [0.6.0] — 2026-02-28

### Added

- **Headless / non-interactive install** — `install.sh` can now be driven by a
  pre-written answers file. Use `portless-answers.sh.example` as a template.
- **Pangolin SSO per-resource** — `./manage.sh pangolin sso <app> on|off` to toggle
  Pangolin's login gate on individual resources.
- **Compose auto-regen** — if an installed app's compose snippet is missing from the
  generated file (e.g. after adding a new app), `manage.sh` re-adds it automatically.
- **New apps**: Seerr (Jellyseerr wrapper), Readmeabook (audiobook manager)
- **`fix_404.cjs`** — targeted repair for the 404-on-all-resources bug caused by null
  `domainId`.
- **Pangolin DB schema reference** (`docs/pangolin-api-database.md`) — field-by-field
  notes on the Pangolin EE SQLite schema.
- **Migration guide** (`docs/migrating.md`) — steps to move an existing stack to a new
  server.
- **Whiptail GUI** (`gui.sh`) — optional TUI wrapper around the install wizard and
  management commands.

### Fixed

- Pangolin `setup_pangolin.cjs` now outputs `role_id` in `SETUP_RESULT` so it is
  stored in state for later use by repair scripts.
- Strip Docker `profiles:` from compose snippets at startup to avoid service selection
  issues.
- Various prompt/readline fixes for headless install mode.

---

## [0.5.x] — 2026-02-20

### Added

- **Pangolin VPS tunnel** — full automated setup: VPS init, Pangolin/Gerbil/Traefik
  stack, Newt sidecar, and per-app resource registration via direct SQLite access
  (no API calls, bypasses CSRF issues).
- **`setup_pangolin.cjs`** — zero-API initial setup: admin user, org, role, site, newt
  record — all written directly to the SQLite DB via Argon2id password hashing.
- **`add_resource.cjs`** — register HTTP resources in Pangolin's DB, creating both the
  `resources` and `targets` rows in one transaction.
- **Per-resource auth control** (`set_resource_auth.cjs`) — enable/disable Pangolin SSO
  per resource without touching the dashboard.
- **NFS per-share mounts** — each NFS export can be mounted to its own subfolder
  (`/mnt/data/movies`, `/mnt/data/tv`, etc.) using `showmount` discovery.

---

## [0.2.0] — 2026-02-10

### Added

- Initial Pangolin DB setup automation
- CrowdSec placement guidance (home server vs VPS)
- TinyAuth SSO integration

### Fixed

- Pangolin 404 repair tooling
- SSO configuration for arr stack

---

## [0.1.0] — 2026-01

Initial release:
- Interactive install wizard (6 phases)
- Traefik reverse proxy with wildcard TLS via Cloudflare DNS-01
- App catalog: Plex, Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, SABnzbd, Portainer,
  and 90+ optional apps
- Remote access: Cloudflare Tunnel, Tailscale, Headscale, Netbird
- TinyAuth / Basic Auth / None authentication options
- CrowdSec intrusion prevention
