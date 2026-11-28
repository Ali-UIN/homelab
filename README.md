# homelab

A single old laptop running Ubuntu that hosts real workloads: a WhatsApp customer-service bot for a small business, n8n automations, a Telegram AI agent, an AI model gateway and a few Postgres databases. No port is open on the home router. Everything that needs to be reachable from the internet goes out through a Cloudflare Tunnel.

This repo holds the sanitized configuration, the architecture, and the runbook. Hostnames, IPs, tunnel IDs and secrets are replaced with placeholders.

## Architecture

```mermaid
flowchart LR
    client["Website forms, WhatsApp users, admins"] --> edge["Cloudflare edge (TLS)"]
    edge -- "outbound-only tunnel" --> cfd["cloudflared"]

    subgraph host["Home server (Ubuntu, Docker)"]
        cfd --> n8n["n8n workflows"]
        cfd --> omni["OmniRoute AI gateway"]
        cfd --> directus["Directus dashboard"]
        cfd --> ssh["SSH"]

        subgraph wa["WhatsApp CS stack"]
            waha["WAHA gateway"] --> n8n
            n8n --> redis[("Redis debounce")]
            n8n --> wadb[("Postgres")]
            directus --> wadb
        end

        n8n --> crm[("CRM Postgres")]
        n8n --> omni
        hermes["Hermes agent (systemd)"] --> omni
        kuma["Uptime Kuma"] -. "probes every 60 s" .-> n8n & omni & directus & waha & wadb & crm
        hermes -. "push heartbeat" .-> kuma
    end

    omni --> llm["LLM providers"]
    hermes <--> tg["Telegram"]
    kuma -- "alerts" --> tg
```

## Services

| Service | Runs as | Purpose |
|---|---|---|
| cloudflared | systemd | Only path in from the internet. Outbound connection, no inbound ports. |
| n8n | Docker, [`services/n8n`](services/n8n) | Lead capture from the website, AI reply flow for WhatsApp. |
| WhatsApp CS stack | Docker, [`services/wa-cs-stack`](services/wa-cs-stack) | WAHA (NOWEB engine), Redis debounce, Postgres, Directus dashboard for the business owner. |
| Postgres | Docker, [`services/postgres`](services/postgres) | CRM fed by n8n, plus a database for a lab-operations app. |
| OmniRoute | pm2 under systemd | One OpenAI-compatible endpoint in front of several LLM providers, with fallback. |
| Hermes Agent | systemd | Telegram assistant and scheduled reports, calls models through OmniRoute. |
| Uptime Kuma | Docker, [`services/uptime-kuma`](services/uptime-kuma) | Health checks for every service, alerts to Telegram. |

## Security notes

- **No inbound ports.** The router forwards nothing. cloudflared dials out to Cloudflare, and each public hostname maps to one local service ([example config](cloudflared/config.example.yml)). Anything not listed hits the `http_status:404` catch-all.
- **Loopback binds.** The compose files in this repo publish ports on `127.0.0.1` only. Databases have no public hostname at all; admins reach them with an SSH port forward.
- **Auth at the app.** The AI gateway rejects tunnel traffic without an API key; WAHA requires its API key; Directus and Uptime Kuma have their own logins.
- **Secrets stay on the box.** Every service reads secrets from a `.env` next to its compose file (`.env.example` shows the keys). `.env`, databases and backup archives are git-ignored. The tunnel config is root-owned with mode 600.
- **Least privilege.** Services run as an unprivileged user; sudo needs a password. Telemetry is switched off where the app allows it.
- **Shrinking the surface.** Routes for retired services are removed with [`scripts/cf-prune-routes.sh`](scripts/cf-prune-routes.sh), which shows a diff, validates the ingress rules and asks before restarting cloudflared.

## Monitoring

Uptime Kuma runs with host networking so it can reach services that only listen on loopback, while its own UI stays on `127.0.0.1:3001` (open it with `ssh -N -L 3001:127.0.0.1:3001 <server>`).

| Check | Type |
|---|---|
| n8n, OmniRoute, Directus, WAHA | HTTP health endpoint on loopback |
| Three Postgres instances | TCP port |
| Public n8n health URL | HTTP through Cloudflare, tests the whole tunnel path |
| Hermes agent | Push: a cron job pings Kuma every minute only while the systemd unit is active |

Checks run every 60 seconds and alert to a dedicated Telegram bot, separate from the assistant bot, so alerts never mix with conversations.

## Backup and restore

The WhatsApp stack has a nightly backup at 02:00 (cron):

1. `pg_dump --clean --if-exists` of the database
2. copy of `.env`, `docker-compose.yml`, n8n workflow exports and init SQL
3. a status snapshot: running containers, row counts, active workflows
4. packed as `tar.gz`, `chmod 600`, kept for 14 days, then copied off the box with `scp`

WhatsApp session volumes are left out on purpose: copying them between machines is often rejected, so a restore re-pairs the number instead.

Restore:

```bash
tar -xzf wa-cs-YYYYmmdd-HHMMSS.tar.gz -C /tmp/restore
cp /tmp/restore/env.txt services/wa-cs-stack/.env
docker compose -f services/wa-cs-stack/docker-compose.yml up -d db
docker cp /tmp/restore/database.sql wa-cs-db:/tmp/
docker exec wa-cs-db psql -U "$PG_USER" -d "$PG_DB" -f /tmp/database.sql
docker compose -f services/wa-cs-stack/docker-compose.yml up -d
# then pair WhatsApp again in WAHA
```

The AI gateway is backed up before every upgrade (its `.env` files and SQLite store, checked with `PRAGMA integrity_check`).

## Runbook notes

- **Model provider stops answering.** Seen once: a provider began returning a plain-text "this client version is no longer supported" message as if it were the model's reply, so the Telegram bot answered users with that text. Found from the agent's logs (streams ending without `finish_reason`). Fix: point the agent's default and fallback slots at a working provider through the gateway, then upgrade the gateway and re-test every model. Lesson: watch for content-level failures, not just HTTP status.
- **Disk.** Unused images, old package caches and journals add up fast on a 100 GB disk. Prune with a reviewed list, never blind; keep the last known-good backups.
- **WiFi only.** The server has no Ethernet yet, so the tunnel and Telegram drop briefly now and then. Kuma retries before alerting to avoid noise.

## Layout

```
cloudflared/config.example.yml   tunnel ingress template
services/n8n/                    n8n compose + .env.example
services/wa-cs-stack/            WAHA, Redis, Postgres, Directus
services/postgres/               CRM and lab-ops databases
services/uptime-kuma/            monitoring
scripts/cf-prune-routes.sh       remove dead tunnel routes safely
```
