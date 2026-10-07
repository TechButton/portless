# Pangolin Tunnel Guide

Pangolin is the self-hosted remote access option in portless. It creates an encrypted WireGuard tunnel between a cheap VPS and your home server — so you can reach every service from anywhere in the world without opening a single port on your router.

## Why Pangolin instead of port forwarding?

| | Port Forwarding | Pangolin |
|---|---|---|
| Works with CGNAT | ✗ | ✓ |
| Works with dynamic IP | Requires DDNS | ✓ |
| Exposes home IP | Yes | No |
| Router changes needed | Yes | No |
| ISP restrictions matter | Yes | No |
| Setup difficulty | Medium | Easy (wizard handles it) |

Many ISPs — especially mobile, cable, and fiber — now use **Carrier-Grade NAT (CGNAT)**, which makes traditional port forwarding impossible. Pangolin works regardless.

## Getting a VPS

You need a small VPS with a public IP to run Pangolin. Any provider works. Minimum specs:

- 1 vCPU
- 512 MB RAM (1 GB recommended)
- Public IP
- A domain or subdomain pointed at it

Popular affordable options: Hetzner, BuyVM, RackNerd, Linode Nanode, Oracle Free Tier (free). Pangolin doesn't need much — even the cheapest tier from any provider is fine.

## Architecture

```
Your phone / laptop
      │
      ▼ HTTPS (port 443)
 ┌────────────────────────────────────┐
 │  Your VPS                          │
 │                                    │
 │  ┌──────────┐   ┌──────────────┐   │
 │  │ Pangolin │   │   Traefik    │   │
 │  │ (tunnel) │   │   (proxy)    │   │
 │  └────┬─────┘   └──────┬───────┘   │
 └───────┼────────────────┼───────────┘
         │ WireGuard      │ routes via tunnel
         ▼
 ┌────────────────────────────────────┐
 │  Your Home Server                  │
 │                                    │
 │  ┌──────┐  ┌──────┐  ┌─────────┐  │
 │  │ Newt │  │Radarr│  │ Sonarr  │  │
 │  │(client) │      │  │         │  │
 │  └──────┘  └──────┘  └─────────┘  │
 │                                    │
 │  No open ports. No exposed IP.     │
 └────────────────────────────────────┘
```

**Newt** (running on your home server) makes an outbound-only WireGuard connection to Pangolin. Your home server never accepts inbound connections from the internet.

## Setup during install

During `./install.sh` Phase 5, choose Pangolin:

```
Remote access method:
  1) Cloudflare Tunnel (free, no VPS, public URLs)
  2) Pangolin on a VPS (~$18/year, self-hosted, public URLs)
  3) Tailscale (free, private VPN, no public URLs)
  4) Headscale (free, self-hosted Tailscale, VPS required)
  5) Netbird (free, WireGuard mesh, cloud or self-hosted)
  6) Skip — LAN only
```

Select **2**, then pick between a fresh install or connecting to an existing Pangolin instance.

**Fresh VPS install:**
- Enter your VPS IP, SSH user, and auth method
- The wizard hardens the VPS (UFW, fail2ban, swap), installs Docker, and deploys Pangolin
- Creates an org, generates Newt credentials, registers all selected apps as tunnel resources

**Existing Pangolin:**
- Enter your VPS host, Pangolin domain, SSH details, org ID, and site ID
- The wizard registers your apps and configures Newt

## Setting up Pangolin after install

```bash
./manage.sh tunnel setup
# or go directly to Pangolin:
./manage.sh pangolin setup
```

## Adding / removing apps

```bash
# Expose a new app via tunnel (automatically called by manage.sh add)
./manage.sh pangolin add radarr

# Remove tunnel access for an app
./manage.sh pangolin remove radarr

# Check what's exposed
./manage.sh pangolin status
```

## DNS configuration

Point your domain at the VPS IP. A wildcard record is simplest:

```
*.example.com  →  A  →  <VPS IP>
```

Or per-service records:
```
movies.example.com  →  A  →  <VPS IP>
tv.example.com      →  A  →  <VPS IP>
plex.example.com    →  A  →  <VPS IP>
```

> **Note:** Cloudflare proxy (orange cloud) should be **disabled** (grey cloud / DNS only) for these records by default. Pangolin handles TLS termination directly. You can enable the proxy later with `./manage.sh tunnel cloudflare-proxy` — but set SSL mode to Full (strict) first.

## Resource authentication (Pangolin SSO)

Pangolin supports a second authentication gate at the VPS level, before traffic reaches Traefik or TinyAuth. This gives you two independent login layers for sensitive apps.

**Recommended for:** Portainer, VS Code, Traefik dashboard
**Leave off for:** Plex, Jellyfin, Overseerr (they need public URL sharing to work with mobile apps)

To enable it:
1. Log into your Pangolin dashboard: `https://pangolin.example.com`
2. Go to your site → **Resources**
3. Click an app → toggle **Enable Authentication**
4. Set type to **Pangolin SSO**

The installer's post-setup guide covers this for the apps that benefit most.

## CrowdSec on the Pangolin VPS

Your VPS is where real public IPs are visible — this is where CrowdSec should run, not on your home server. The portless installer shows step-by-step instructions after Pangolin setup completes.

Quick summary:
1. SSH into your VPS
2. Add CrowdSec + traefik-bouncer to the Pangolin docker compose
3. Generate the bouncer API key: `docker exec crowdsec cscli bouncers add traefik-bouncer`
4. Add the forwardAuth middleware to Pangolin's Traefik dynamic config

Once running:
```bash
# View blocked IPs
docker exec crowdsec cscli decisions list

# View alerts
docker exec crowdsec cscli alerts list

# Install community collections
docker exec crowdsec cscli hub update
docker exec crowdsec cscli collections install crowdsecurity/traefik
```

## Pangolin/Newt version notes

Since 0.8.14 portless pins the Pangolin stack (`fosrl/pangolin:ee-1.24.0`,
`fosrl/gerbil:1.5.2`, `traefik:v3.7.14`, badger `v1.7.0` in
`templates/pangolin/*.tmpl`) and Newt (`NEWT_VERSION_PIN=1.18.1` in `.env`) instead of
tracking `ee-latest`/`latest`. Bump them together after reading the upstream release notes.

Since 0.8.14 Newt also targets apps by **container name** (e.g. `radarr:7878`) over the
stack's Docker network rather than `<server-LAN-IP>:<port>`, because apps are no longer
published on host ports. Resources registered by older versions still point at the LAN IP —
see the 0.8.14 upgrade notes in CHANGELOG.md.

The notes below were written against Pangolin **1.20.0** / Newt **1.14.0** — a few changes
since earlier 1.15.x/1.9.x releases are worth knowing about if you're troubleshooting an
existing install or managing resources by hand in the dashboard:

- **Site provisioning keys (Pangolin 1.17+)** — sites can now be created from a
  provisioning key without pre-generating a site ID/Newt secret, with a "pending
  sites" approval step. `templates/pangolin/setup_pangolin.cjs` still creates sites
  via direct SQLite inserts (the approach documented Pangolin's own Integration API
  didn't support at the time this was written) — that still works, but if you're
  scripting your own site creation going forward, the provisioning-key flow is the
  officially supported path and worth checking against docs.pangolin.net.
- **TLS cert handling changed (Pangolin 1.18+)** — Enterprise Edition now reads
  certificates directly from Traefik's `acme.json` (default path
  `config/letsencrypt/acme.json`) instead of managing its own. If you're running an
  older Pangolin install and upgrade past 1.18, confirm your `acme.json` path is
  mounted into the Pangolin container as documented at
  docs.pangolin.net/self-host/advanced/private-config-file#acme-configuration —
  otherwise dashboard/API TLS can break on upgrade.
- **SSH private-resource mode (Pangolin 1.19+)** — a new "SSH resource" type was
  added, requiring Newt **1.13.0+**. If you (or anyone with dashboard access)
  previously exposed SSH via a "host resource" with the SSH access tab, that keeps
  working as-is but should be migrated to the new SSH resource type to keep managing
  its settings — see the 1.19 release notes for the exact migration steps. portless
  itself doesn't create SSH resources (`add_resource.cjs` only creates HTTP/TCP web
  resources), so this only matters if you've added SSH access manually.

## Troubleshooting

### Service returns 502 Bad Gateway

1. Check Newt is running: `./manage.sh logs newt`
2. Verify the Pangolin resource exists: `./manage.sh pangolin status`
3. Confirm the internal port in the resource matches the app's actual port
4. Restart Newt: `docker restart newt`

### "Connection refused" from internet but works on LAN

Pangolin is routing but the app isn't reachable through the tunnel.
1. Check the resource's target host: since 0.8.14 it is the app's container name (e.g.
   `radarr`), reached by Newt over the Docker network; resources created by older versions
   use your server's LAN IP and only work if the app is opted into `./manage.sh lan-ports`
2. Check the resource's target port matches the app's *container* port (`APP_SERVICE_PORT`)
3. Restart Pangolin on the VPS:
   ```bash
   ssh user@vps-ip "cd /opt/pangolin && docker compose restart pangolin"
   ```

### Newt keeps disconnecting

1. Check the Newt ID and secret in your `.env` match what's in the Pangolin dashboard
2. Verify the Pangolin VPS is reachable: `curl https://pangolin.example.com`
3. Check Pangolin logs: `ssh user@vps "docker logs pangolin"`

### TLS certificate errors

Pangolin handles its own TLS via Let's Encrypt. Ensure:
- DNS A record points to the VPS IP (not your home IP)
- Ports 80 and 443 are open on the VPS firewall
- Wait up to 5 minutes after first setup for cert provisioning
