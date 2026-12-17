# portless

An interactive setup wizard and management CLI for a self-hosted media stack. No port forwarding, no exposed home IP, no router changes required.

[![Version](https://img.shields.io/badge/version-1.0.0-blue.svg)](CHANGELOG.md)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-support-yellow?logo=buy-me-a-coffee)](https://buymeacoffee.com/techbutton)

---

## What it does

Run `./install.sh` and walk through everything: Docker, wildcard TLS certs, authentication, app selection, and remote access. When it's done, all your services are behind HTTPS with Traefik, protected by a single login, and reachable from anywhere — without touching your router.

Works with any ISP including CGNAT.

---

## Quick Start

```bash
git clone https://github.com/techbutton/portless.git
cd portless
chmod +x install.sh manage.sh
./install.sh
```

The Express wizard auto-detects your system settings, lets you pick a ready-made media stack preset (Plex or Jellyfin + classic *Arr stack **or** [HolyArrs](https://github.com/HolyArrs/HolyArrs) all-in-one + SABnzbd/qBittorrent-VPN + FlareSolverr + Unpackerr + Recyclarr + Seerr + Dozzle + Watchtower + Homepage), pulls the latest images, verifies every container is online, and automatically connects the media stack together (Prowlarr ↔ Sonarr/Radarr/Lidarr + FlareSolverr, download clients, root folders, Bazarr, Recyclarr TRaSH profiles, and Homepage widgets).

Pass `--advanced` for every optional prompt, `--from-backup <archive | user@host:/path>` to roll out a backup onto a new server, `--migrate` to import a non-portless server, `./gui.sh` for the whiptail TUI, or `--answers portless-answers.sh` for fully unattended installs (see `portless-answers.sh.example`).

---

## Remote Access — pick one

| Method | Cost | VPS needed | Public URLs | Setup |
|--------|------|-----------|-------------|-------|
| **Cloudflare Tunnel** | Free | No | Yes | ~5 min |
| **Pangolin** | ~$18/yr | Yes | Yes | ~15 min |
| **Tailscale** | Free | No | No | ~3 min |
| **Headscale** | ~$18/yr | Yes | No | ~20 min |
| **Netbird** | Free | No (cloud) | No | ~3 min |

All methods avoid port forwarding and work with CGNAT. Your home IP is never exposed. See [Remote Access Guide](docs/remote-access.md) for the full comparison.

> **Testers wanted!** Pangolin is the most actively tested tunnel method. If you use **Cloudflare Tunnel**, **Tailscale**, **Headscale**, or **Netbird**, your testing and feedback would be very welcome. Open an issue or start a discussion to share what works, what breaks, and any rough edges you hit. Every report helps.

---

## Security

### Security Audits

Portless has been through multiple structured security reviews. Below is a record of each process, what was found, and what was fixed.

---

#### v0.8.6 — Initial code audit (`setup_pangolin.cjs`)

Manual review of the Pangolin initial-setup script:

| Finding | Fix |
|---------|-----|
| Path traversal — `process.argv[2]` not constrained | `path.resolve()` + `/tmp/` prefix check before any file access |
| SQL injection — `PRAGMA table_info(tableName)` with unsanitised input | Explicit `ALLOWED_TABLES` allowlist; all dynamic column names from hardcoded ternary pairs |
| `newtSecret` echoed to stdout and log | Removed from `SETUP_RESULT` output; caller uses locally-held value |
| No input validation on config fields | All 8 fields validated for presence, type, max length, and email format before DB operations |

---

#### v0.8.11 — Full SDL + STRIDE + PASTA review

A three-process security review was run across the entire codebase.

##### SDL (Security Development Lifecycle) — 11 findings fixed

| # | Severity | File | Finding | Fix |
|---|----------|------|---------|-----|
| 1 | 🔴 High | `lib/state.sh` | State file (stores CF token, tunnel token, SSH password, Newt secret) created with default world-readable permissions | Added `chmod 600` immediately after creation in `state_init()` |
| 2 | 🔴 High | `lib/pangolin.sh` | SSH public key injection — `pub_key_content` interpolated inside single quotes in remote shell string; a key containing `'` breaks out and executes arbitrary commands | Replaced interpolation with a pipe: `printf '%s\n' "$pub_key_content" \| _pang_ssh "cat >> ~/.ssh/authorized_keys"` |
| 3 | 🔴 High | `lib/pangolin.sh` | `PANGOLIN_ORG_ID` from user input injected directly into a remote `node -e` shell string with no validation | Added `^[a-z0-9][a-z0-9_-]*$` guard in both `_pang_prompt_manual_credentials` and `pangolin_wizard_existing` |
| 4 | 🟡 Med | `lib/common.sh` | Log file created at `/tmp/portless-install.log` with default (world-readable) permissions; may contain secrets in error output | `_log_to_file` now uses `install -m 600` to create the file on first write |
| 5 | 🟡 Med | `lib/state.sh` | SSH password stored in plaintext in state JSON | Mitigated by fix #1 (chmod 600); documented as residual risk |
| 6 | 🟡 Med | `lib/pangolin.sh` | `sed` log redaction only escaped `/`; passwords containing `.`, `*`, `[`, `\`, `^`, `$`, `&` were not matched, leaving secrets in the log | Replaced with `_pang_sed_escape()` helper that escapes all basic-regex metacharacters before substitution |
| 7 | 🟡 Med | `lib/state.sh` | `state_set_num` and `state_set_bool` interpolated `key` and `value` directly into a jq filter with no validation — jq injection possible | Added `^[a-zA-Z0-9._]+$` check on key and type-specific check on value (`^[0-9]+$` / `true\|false`) in both functions |
| 8 | 🟡 Med | `lib/pangolin.sh` | `resource_id` parameter used in inline remote `node -e` SQL without validation in `pangolin_remove_resource` | Added `^[0-9]+$` guard at function entry |
| 9 | 🟢 Low | `lib/pangolin.sh` | `StrictHostKeyChecking=accept-new` silently accepts any VPS host key on first connection — MITM risk | Added `log_warn` TOFU notice in both key and password auth branches of `_pang_init_connection` |
| 10 | 🟢 Low | `lib/cloudflare.sh` | `noTLSVerify: true` in Cloudflare tunnel ingress config — would silently suppress TLS errors if service URL changed from HTTP to HTTPS | Changed to `noTLSVerify: false` |
| 11 | 🟢 Low | `lib/common.sh` | `render_template` single-pass substitution — a value containing `{KEY}` matching a later argument is itself substituted | Added explanatory comment to document the behaviour for future maintainers |

##### STRIDE analysis — 8 additional findings fixed

STRIDE was applied across all components: installer, state file, SSH transport, VPS/Pangolin stack, Traefik/Docker config, and runtime traffic.

| Threat | Finding | Fix |
|--------|---------|-----|
| **Spoofing** | `netbird.sh` and `headscale.sh` used `StrictHostKeyChecking=accept-new` with no TOFU warning | Added `log_warn` TOFU notice to `_nb_init_ssh()` and `_hs_init_connection()` — consistent with pangolin.sh |
| **Spoofing** | All Docker images used mutable `:latest` / `:ee-latest` tags — supply chain attack possible via compromised registry account | Added comment to `pangolin-compose.yml.tmpl` documenting SHA digest pinning for production use |
| **Elevation of Privilege** | `AllowTcpForwarding yes` in VPS SSH hardening allows VPS to be used as a jump host to arbitrary internet hosts | Changed to `AllowTcpForwarding local` — forwarding restricted to loopback destinations only |
| **Information Disclosure** | Pangolin `config.yml` (contains `SECRET`) uploaded via SCP with no explicit permissions | Added `chmod 600 /opt/pangolin/config/config.yml` alongside the existing `acme.json` chmod |
| **Information Disclosure** | `NEWT_SECRET` and `NEWT_ID` embedded as plaintext environment variables in the Docker Compose file — visible via `docker inspect` and readable from disk by any Docker user | Moved to `secrets/newt.env` (mode 600); Compose references via `env_file:` |
| **Information Disclosure** | `TUNNEL_TOKEN` embedded as plaintext environment variable in the Cloudflare Compose service block | Moved to `secrets/cloudflared.env` (mode 600); Compose references via `env_file:` |
| **Denial of Service** | Pangolin internal port allocator (`pangolin_next_port`) incremented without bounds — would silently overflow past 65535 | Added warning at port ≥ 65500 and hard `die` at port ≥ 65535 |

##### PASTA analysis — key attack paths modelled

*Process for Attack Simulation and Threat Analysis (7 stages) was used to validate the threat landscape end-to-end.*

Three credible attack paths were modelled:

1. **Credential theft from state file** — an attacker with local shell access reads `.portless-state.json` and extracts the CF API token to modify DNS records, or the SSH password to reach VPS root. Mitigated by chmod 600 on state file and secrets env files; residual risk is plaintext-at-rest.

2. **Supply chain via `:latest` image tags** — a compromised Docker Hub account pushes a malicious image as `:latest`; on next `docker compose pull` it runs in place of the real container. The Newt container (`NET_ADMIN` capability) is the highest-impact target. Mitigated by digest pinning documentation; residual risk if pinning is not practised.

3. **VPS container escape** — an attacker finds RCE in Pangolin web interface, escapes to VPS host (Gerbil runs with `SYS_MODULE`), and observes or disrupts the WireGuard tunnel to the home server. Mitigated by the socket-proxy pattern on the home side; VPS side relies on image integrity and Pangolin upstream security.

**Residual risks accepted (homelab threat model):**
- Secrets remain plaintext in `state.json` (chmod 600; recommend `age`-based encryption for high-sensitivity deployments)
- Image digest pinning is documented but not enforced (would require per-release updates to templates) — *since 0.8.14 the security-critical images are pinned to versions; app images still track `:latest`*
- VPS SSH defaults to root user (non-root deployment documented as a recommended hardening step)

---

#### v0.8.14 — Exposure, secrets and supply-chain review

Focused on what an attacker on the LAN (or the internet, where ports are forwarded) can reach without going through Traefik, and on credentials that were identical across every install. Full detail in [CHANGELOG.md](CHANGELOG.md#0814--2026-10-07).

| Severity | Finding | Fix |
|----------|---------|-----|
| 🔴 High | Every app template published its port on `0.0.0.0` — `http://<server-ip>:<port>` skipped Traefik's auth chain entirely, and Docker's iptables rules bypass ufw | Apps are no longer published. Traefik and Newt reach them by container name over Docker networks. Opt individual apps back in with `./manage.sh lan-ports on <app>` (binds to `LAN_BIND_IP`, default `127.0.0.1`) |
| 🔴 High | Cloud Commander mounted host `/` and `$DOCKERDIR` (read-write) behind a published, unauthenticated port | Mounts scoped to `$DATADIR` / `$DOWNLOADSDIR`; reached only through Traefik |
| 🟡 Med | 26 templates fell back to public defaults (`changeme…`, `MyPassword`, or empty — incl. `AUTHENTIK_SECRET_KEY` and DB passwords); the *arr API keys were literally `CHANGE_ME` on every install | Templates use `${VAR:?}`; `lib/secrets.sh` generates a unique value per install |
| 🟡 Med | Raw `docker.sock` mounts; shared socket-proxy template had `POST=1`; Newt (tunnel client) sat on the socket-proxy network | Routed through the read-only proxy where supported; Watchtower gets its own write proxy on a private network; Newt moved off `socket_proxy` |
| 🟡 Med | Traefik, socket-proxy, TinyAuth, Authentik, Pangolin/Gerbil/Newt and CrowdSec on mutable tags | Pinned to specific versions (`*_VERSION_PIN` in `.env`) |
| 🟡 Med | `curl get.docker.com \| sh` as root on VPSes; deploy user got `NOPASSWD:ALL` | Docker's signed apt/dnf repo with key-fingerprint check; sudo scoped to docker + the init script |
| 🟢 Low | `&` in template values mangled by bash 5.2; `.env` briefly world-readable; CF token and Pangolin password in argv; fixed `/tmp` paths; `api.insecure: true` on the VPS Traefik; inconsistent auth defaults | All fixed |

---

### Authentication
Every service is protected by a single login — pick one during setup:

| Option | Description |
|--------|-------------|
| **TinyAuth** *(recommended)* | Self-hosted SSO. One login covers all apps. Optional GitHub/Google OAuth and TOTP 2FA. Runs as a single lightweight container. |
| **Basic Auth** | Username/password built into Traefik. Simple, no extra container. No SSO — each browser session prompts separately. |
| **None** | No auth layer. Only safe if all your apps have their own login (Plex, Portainer, etc.) and you're LAN-only. |

### Middleware chains
Traefik applies a chain of middleware to every request:

```
[CrowdSec bouncer] → rate limit → secure headers → [auth]
```

Three named chains are always available:
- `chain-no-auth` — rate limit + secure headers only (for apps with built-in auth)
- `chain-tinyauth` — + TinyAuth SSO gate
- `chain-basic-auth` — + HTTP Basic Auth prompt
- `chain-default` — alias for whichever auth system you chose at install

### CrowdSec
CrowdSec intrusion prevention is available but **placement matters**:

- **Behind Pangolin or Cloudflare Tunnel** — CrowdSec on your home server sees only the tunnel IP, not real attacker IPs. It's more effective on your Pangolin VPS (the installer shows you how after setup). Cloudflare Tunnel users already get edge protection from Cloudflare's WAF for free.
- **No tunnel / direct exposure** — CrowdSec on the home server makes sense and is offered as the default during install.
- **Tailscale / Headscale / Netbird** — private VPN only, no public exposure at all. CrowdSec is skipped.

### Pangolin resource authentication (double lock)
If you use Pangolin, you can enable a second login gate at the VPS level — before traffic even reaches Traefik or TinyAuth. Recommended for sensitive apps (Portainer, VS Code, Traefik dashboard). See the post-install guidance for steps.

---

## Access modes

Choose during install how Traefik listens:

| Mode | Ports | Use case |
|------|-------|----------|
| **Hybrid** *(recommended)* | 443 (LAN) + 444 (tunnel) | Fast local access plus remote via tunnel |
| **Local only** | 443 (LAN) | Home network only — add remote later |

In hybrid mode, apps can be restricted to LAN-only (`websecure-internal` + `middlewares-lan-only` IP allow-list) or made available on both entrypoints. Sensitive apps and apps without built-in auth default to LAN-only; toggle anytime with `./manage.sh security lan-only [status | on <app|all> | off <app|all>]`. The tunnel provider connects to port 444.

---

## TLS certificates

Portless uses Cloudflare's DNS-01 challenge for automatic wildcard certs (`*.yourdomain.com`) via Let's Encrypt. This works even without any open ports.

Before switching to production certs, the installer runs a **staging certificate test** to verify your Cloudflare token and DNS are correct. Let's Encrypt's rate limits won't punish you for configuration mistakes.

---

## Included apps

| Category | Apps |
|----------|------|
| Core | Traefik, Socket Proxy, TinyAuth |
| Security | CrowdSec (optional) |
| Media | Plex, Jellyfin, Emby |
| *Arr | HolyArrs (all-in-one), Sonarr, Radarr, Lidarr, Bazarr, Prowlarr, Recyclarr, FlareSolverr, Cleanuparr |
| Books / Comics | Kavita, Komga, Calibre-Web, Mylar3 |
| Music | Navidrome |
| Audiobooks | Audiobookshelf, Readmeabook |
| Downloads | SABnzbd, qBittorrent+VPN (Gluetun), Unpackerr |
| Management | Homepage, Dozzle, Portainer, Watchtower, VS Code, WUD, Uptime Kuma, IT-Tools, Glances |
| Requests & Invites | Seerr, Wizarr |
| Media Tools | Tautulli, Jellystat, Kometa, Maintainerr, Notifiarr |
| Other | Stirling PDF, and 90+ more optional apps |

---

## Management

```bash
# Apps
./manage.sh add jellyfin            # Add an app (pulls latest & wires media apps)
./manage.sh remove jellyfin         # Stop and remove
./manage.sh update                  # Pull latest images and restart all
./manage.sh update radarr           # Update one app
./manage.sh status                  # Running containers + URLs
./manage.sh doctor                  # Health check (Docker, mounts, perms, TLS, live app APIs)
./manage.sh logs sonarr             # Tail container logs
./manage.sh wire                    # Auto-connect media stack (Prowlarr/Arr/SAB/qBit/Bazarr/Recyclarr/Seerr/Homepage)
./manage.sh creds                   # Show generated API keys, passwords & internal URLs
./manage.sh regen                   # Regenerate compose + Traefik rules from state

# Backup & new-server rollout (works on Portless AND existing Docker stacks)
./manage.sh backup                        # Create portable rollout archive (mode 600, incl. /etc/fstab shares)
./manage.sh backup --stop --lean          # Cold SQLite snapshot, skipping regenerable Plex/Arr artwork & caches
./manage.sh backup --from-dir /opt/media --lean  # Read-only backup from a non-Portless Docker media server
./install.sh --from-backup <file>         # Roll out onto a new server (restores shares, paths, tunnel & apps)
./install.sh --from-backup <file> --no-tunnel    # Safe staging rollout (skips live tunnel cutover)
./manage.sh restore <file>                # Alias for rolling out a backup archive

# Direct access (apps are only reachable through Traefik by default)
./manage.sh lan-ports               # Which apps are published on host ports
./manage.sh lan-ports on jellyfin   # Opt an app back into http://<ip>:<port>
./manage.sh lan-ports bind 192.168.1.10   # Address those ports bind to (default 127.0.0.1)

# Security
./manage.sh security crowdsec-setup # Generate CrowdSec bouncer API key
./manage.sh security auth           # Change auth layer (TinyAuth / Basic Auth)

# Remote access
./manage.sh tunnel setup            # Set up or switch remote access method
./manage.sh tunnel status           # Show current tunnel config
./manage.sh tunnel cloudflare-proxy # Enable Cloudflare proxy on Pangolin DNS

# Pangolin
./manage.sh pangolin add radarr     # Expose specific app via Pangolin
./manage.sh pangolin remove radarr  # Remove Pangolin exposure
./manage.sh pangolin sso radarr on  # Enable Pangolin SSO gate for an app
./manage.sh pangolin sso radarr off # Disable Pangolin SSO gate for an app
./manage.sh pangolin status         # Show config and exposed apps
./manage.sh pangolin repair-db      # Fix common Pangolin DB issues (permissions, routing)
```

---

## Project structure

```
portless/
├── install.sh                    # Interactive setup wizard
├── manage.sh                     # Management CLI
├── gui.sh                        # Optional whiptail TUI wrapper
├── portless-answers.sh.example   # Template for headless/unattended installs
├── lib/
│   ├── common.sh                 # Logging, prompts, helpers
│   ├── docker.sh                 # Docker installer, app snippet assembly / upstreams
│   ├── secrets.sh                # Per-install app secrets (${VAR:?} in templates)
│   ├── mount.sh                  # NFS / SMB / local data directory setup
│   ├── traefik.sh                # Traefik wizard, compose gen, rule generator
│   ├── state.sh                  # State file (JSON via jq)
│   ├── cloudflare.sh             # Cloudflare Tunnel + DNS API
│   ├── pangolin.sh               # Pangolin VPS tunnel
│   ├── tailscale.sh              # Tailscale VPN
│   ├── headscale.sh              # Headscale (self-hosted Tailscale)
│   ├── netbird.sh                # Netbird WireGuard mesh
│   ├── wire.sh                   # Post-deploy health checks & media stack auto-wiring
│   ├── ops.sh                    # Doctor health checks, portable backups, new-server rollout
│   └── apps/                     # Per-app catalog
│       ├── crowdsec.sh
│       ├── tinyauth.sh
│       └── ...
├── compose/hs/                   # Docker Compose service snippets
├── templates/
│   ├── env.template              # .env template
│   ├── install-docker.sh         # Docker from the signed apt/dnf repo (VPS setups)
│   ├── traefik/                  # Traefik rule templates
│   │   ├── app-noauth.yml.tmpl
│   │   ├── app-tinyauth.yml.tmpl
│   │   └── app-basic-auth.yml.tmpl
│   ├── pangolin/                 # Pangolin VPS setup scripts
│   │   ├── setup_pangolin.cjs    # Zero-API initial DB setup
│   │   ├── add_resource.cjs      # Register HTTP resources in Pangolin DB
│   │   ├── fix_pangolin.cjs      # Comprehensive DB repair (9 fixes)
│   │   ├── set_resource_auth.cjs # Toggle SSO per resource
│   │   └── *.tmpl                # Config/compose templates
│   ├── headscale/                # Headscale VPS setup
│   └── netbird/                  # Netbird management stack
└── docs/
    ├── getting-started.md
    ├── remote-access.md
    ├── pangolin-guide.md
    ├── pangolin-api-database.md  # Pangolin EE SQLite schema reference
    ├── migrating.md              # Moving an existing stack to a new server
    ├── adding-apps.md
    └── troubleshooting.md
```

---

## Documentation

- [Getting Started](docs/getting-started.md)
- [Remote Access Guide](docs/remote-access.md) — pick the right method for your situation
- [Pangolin Guide](docs/pangolin-guide.md)
- [Adding Apps](docs/adding-apps.md)
- [Troubleshooting](docs/troubleshooting.md)
- [References & Credits](docs/references.md) — every open source project that powers the stack
- [Changelog](CHANGELOG.md)

---

## Credits

portless builds on a lot of great open source work. See [docs/references.md](docs/references.md) for the full list with links and licenses.

Highlights:
- [Traefik](https://traefik.io/) — reverse proxy
- [TinyAuth](https://github.com/steveiliop56/tinyauth) — self-hosted SSO
- [Pangolin](https://github.com/fosrl/pangolin) — self-hosted tunnel server
- [CrowdSec](https://github.com/crowdsecurity/crowdsec) — community IPS
- [Headscale](https://github.com/juanfont/headscale) — self-hosted Tailscale control plane
- [LinuxServer.io](https://linuxserver.io/) — container images

---

## Support

If portless saves you time, you can support the project here:

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-buymeacoffee.com%2Ftechbutton-yellow?logo=buy-me-a-coffee&logoColor=white)](https://buymeacoffee.com/techbutton)

---

## License

MIT — see [LICENSE](LICENSE) for details.
