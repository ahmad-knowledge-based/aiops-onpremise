# AIOps On-Premise — Smart & Cost-Efficient Investigation

Conversational AIOps assistant that analyzes on-premise infrastructure logs
in real time. Read-only by design. Runs on modest hardware.

> 📘 **Read [`CLAUDE.md`](./CLAUDE.md) first** — it is the single source of
> truth for architecture, stack choices, constraints, and roadmap.

---

## Architecture at a glance

```
┌─────────────┐   ┌─────────────┐         ┌────────────────────────────────┐
│  app01      │   │  dev01      │         │  observability01 (central)     │
│  PM2+Nginx  │   │  PHP+Go     │         │  ┌──────────────────────────┐  │
│  ┌────────┐ │   │  ┌────────┐ │         │  │ VictoriaLogs             │  │
│  │ Vector ┼─┼─┐ │  │ Vector ┼─┼──┐      │  │ Streamlit + Agent        │  │
│  │ (sysd) │ │ │ │  │ (sysd) │ │  │      │  │ Grafana ── dashboards    │  │
│  └────────┘ │ │ │  └────────┘ │  │      │  │ vmalert ── LogsQL rules  │  │
└─────────────┘ │ └─────────────┘  │      │  │ Alertmanager → email/TG  │  │
                │                  │      │  └──────────┬───────────────┘  │
                └──── HTTP/JSONL ──┴─────────────────►  │                  │
                  (over private VLAN / WireGuard)       │                  │
                                                        └──────────────────┘
```

- **Central host** runs Docker Compose: log storage + ChatOps UI/Agent +
  dashboards + alert evaluator + alert router.
- **Each log-producing host** runs Vector as a systemd binary (no Docker overhead).
- **Alerts** flow Vector → VictoriaLogs → vmalert (LogsQL stats rules) →
  Alertmanager → email + Telegram.

---

## Part 1 — Central host setup

```bash
# 1. Edit the inventory file describing what THIS deployment monitors
$EDITOR stack.example.yaml

# 2. Copy env template, fill in everything:
#    - LLM API keys (Groq / Gemini)
#    - Grafana admin password
#    - Alerting: TELEGRAM_BOT_TOKEN, SMTP_*, ALERT_EMAIL_TO, TELEGRAM_CHAT_ID
cp .env.example .env
$EDITOR .env

# 3. Bring the stack up
docker compose up -d

# 5. Open the UIs (all loopback-bound by default)
#    ChatOps:      http://127.0.0.1:8501
#    Grafana:      http://127.0.0.1:3100   (admin / GRAFANA_ADMIN_PASSWORD)
#    vmalert:      http://127.0.0.1:8880   (rule status, debug)
#    Alertmanager: http://127.0.0.1:9093   (active alerts, silences)
```

### Upgrading (zero-downtime rolling update)

```bash
docker compose pull --ignore-buildable   # refresh registry images (VictoriaLogs)
docker compose build --pull              # rebuild local images, refreshing base layers
docker compose up -d                     # graceful rolling restart
```

Or as a one-liner:

```bash
docker compose up -d --build --pull always
```

> **Why `--ignore-buildable`?** Four services (`streamlit`, `grafana`,
> `vmalert`, `alertmanager`) are **built locally**, not pulled from a
> registry. They have `pull_policy: build` set so bare
> `docker compose pull` skips them — but `--ignore-buildable` is a
> clearer signal of intent and works on older Compose versions that
> don't honor `pull_policy: build`. Without one of these mitigations,
> those services fail with `pull access denied for aiops-<name>`.

### Scaling out (Docker Swarm)

```bash
docker swarm init
docker stack deploy -c docker-compose.yml aiops
```

### Multi-host network access

The default Compose file binds VictoriaLogs to `127.0.0.1:9428`. For a real
fleet, edge Vector agents on other hosts must reach it. Two options:

1. **Private network bind** — edit `docker-compose.yml` to bind to a private
   interface (e.g. `10.0.0.5:9428:9428`). Use only on trusted networks.
2. **Reverse proxy with auth** — front VictoriaLogs with Caddy or Nginx
   that enforces basic auth + TLS. Recommended for production.

VictoriaLogs has **no built-in authentication**, so one of these is mandatory
before exposing it beyond loopback.

---

## Part 1 (alternative) — Deploying via Dokploy

[Dokploy](https://dokploy.com) is a self-hosted PaaS that manages Compose
deployments with a UI for env vars, volumes, domains, and auto-TLS via
Traefik. Use this path when:
- You manage **multiple client deployments** and want a UI rather than
  SSH-ing to each box.
- You want **per-client `stack.yaml`** to live outside the git repo (so a
  single repo serves many clients).
- You want **automatic HTTPS** for the Streamlit UI.

### Why a separate Compose file?

Dokploy does a fresh `git clone` on every redeploy. Anything bind-mounted
from a repo-relative path (`./victoriaLogs/data`) would be wiped each
time. `docker-compose.dokploy.yml` replaces those repo mounts with a
**named volume** for VictoriaLogs data (Dokploy can S3-backup it).

`stack.yaml` is handled differently: it's **baked into the Streamlit
image** at build time via the Dockerfile (`COPY stack.example.yaml
/app/stack.yaml`). Per-client customization happens by editing
`stack.example.yaml` in the client's git branch and pushing — Dokploy's
auto-redeploy rebuilds the image with the new inventory. No runtime
mount required, which dodges the limitations of older Dokploy versions
(0.27.0 doesn't expose a Mount Path field on File Mounts).

### Step-by-step

1. **Customize the inventory** — edit [`stack.example.yaml`](./stack.example.yaml)
   on your client's branch. Set `deployment_name`, list the client's hosts
   and the services on each.
2. **Push to your Git host** (GitHub / Gitea / GitLab / Bitbucket).
3. **Dokploy → New Project → Compose application**
   - Source: paste the git URL, pick the branch
   - **Compose Path:** `docker-compose.dokploy.yml`
4. **Environment tab** — paste the variables from `.env.example` and fill
   in real values (`GROQ_API_KEY` or `GEMINI_API_KEY`, etc.). Dokploy
   writes these to a `.env` file next to the compose file, which our
   `env_file: - .env` directive picks up.
5. **Domains → Add Domain** — for the `streamlit` service:
   - Host: e.g. `aiops.your-client.com`
   - Container Port: `8501`
   - HTTPS: enabled
6. **Expose VictoriaLogs to edge agents** — pick one pattern:
   - **Pattern A (recommended):** put the central host and all edge hosts
     on a private network (Tailscale, WireGuard, VLAN). In
     `docker-compose.dokploy.yml`, uncomment the `ports:` block under
     `victorialogs` and bind it to the private interface IP.
   - **Pattern B:** add a Dokploy Domain for the `victorialogs` service
     with **Traefik basic-auth middleware** enabled. Then in each edge
     host's `00-output.toml`, add request headers for the basic-auth
     credentials.
7. **Add Domains for Grafana / Alertmanager (optional)** — same pattern
   as Streamlit. Container ports: Grafana `3000`, vmalert `8880`,
   Alertmanager `9093`. Enable basic-auth middleware on anything you
   don't want public.
8. **Configure alerting entirely via the Environment tab.** On the
   `alertmanager` service Environment tab, add the following (mark the
   first two as **masked**):

   | Variable | Purpose |
   |----------|---------|
   | `TELEGRAM_BOT_TOKEN`        | from [@BotFather](https://t.me/BotFather) |
   | `SMTP_PASSWORD`             | SMTP relay password / app password |
   | `SMTP_SMARTHOST`            | e.g. `smtp.gmail.com:587` |
   | `SMTP_FROM`                 | `From:` address on outgoing alert mail |
   | `SMTP_AUTH_USERNAME`        | optional — defaults to `SMTP_FROM` |
   | `ALERT_EMAIL_TO`            | warning recipient(s), CSV allowed |
   | `ALERT_EMAIL_TO_CRITICAL`   | optional — defaults to `ALERT_EMAIL_TO` |
   | `TELEGRAM_CHAT_ID`          | negative integer for groups/channels |
   | `TELEGRAM_CHAT_ID_CRITICAL` | optional — defaults to `TELEGRAM_CHAT_ID` |

   The alertmanager image's entrypoint shim renders
   `alertmanager.yml.tmpl` at start using these values and writes the
   two secret env vars to file paths that the rendered config
   references. No bind mounts, no File Mounts, no editing of yaml on
   the client branch.
9. **Deploy** — Dokploy clones, builds **four** images (streamlit,
   grafana, vmalert, alertmanager — provisioning files / rules /
   `.yml.tmpl` baked in from your branch), pulls VictoriaLogs, starts
   the stack.
10. **Verify** — open `https://aiops.your-client.com`, then on each edge
    host run `sudo bash vector/install.sh` pointing at the VictoriaLogs
    endpoint chosen in step 6.

> **Why does Dokploy build four images instead of pulling?** Dokploy
> 0.27.x can't honor compose-level bind mounts and can't put files at
> arbitrary container paths via File Mounts. Baking config into the
> image at build time is the only reliable way to get per-client
> dashboards, alert rules, and routing config into the running
> containers. See **CLAUDE.md → "Native vs Dokploy"** for the full
> rationale.

### Updating / redeploying

- Push to the configured branch → webhook → Dokploy redeploys.
- The named volume and File Mounts persist; only the code/image changes.
- Zero-downtime rolling update is automatic.

### Per-client deployment workflow

For each new client:
1. Create a per-client git branch (e.g. `client-acme`).
2. Edit `stack.example.yaml` on that branch with the client's inventory.
3. Spin up a fresh Dokploy project pointing at the same repo, tracking
   the client's branch.
4. Paste that client's API keys + endpoint into the Environment tab.
5. Add that client's domain.
6. Deploy.

The source code stays single-repo; per-client variation lives in
per-client branches. Updates to shared code (agent, tools, Vector
templates) merge into all client branches via normal git workflows.

---

## Part 2 — Edge host setup (per log-producing machine)

On every server that runs apps you want to monitor (`app01`, `dev01`, …):

```bash
# Clone or rsync just the vector/ directory (or the whole repo)
git clone <repo-url> /opt/aiops && cd /opt/aiops

# Run the installer — interactive
sudo bash vector/install.sh
```

The installer will:
1. Install the Vector binary via the official script.
2. Ask which stack templates to enable. Available:
   - `pm2-node`, `nginx`, `php-fpm`, `go-systemd`, `python-generic`
     (application stacks — pick what runs on this host)
   - `aiops-stack` (**central host only** — ships the AIOps Compose
     containers' own logs back into VictoriaLogs, so the agent can
     investigate the stack itself. Requires the `vector` user to be in
     the `docker` group.)
3. Ask for the central VictoriaLogs URL.
4. Drop the chosen configs into `/etc/vector/conf.d/`.
5. Configure systemd and start the service.

After install:
```bash
systemctl status vector
journalctl -u vector -f
```

To add another stack later: rerun the installer, or drop a new template
into `/etc/vector/conf.d/` manually (Vector `--watch-config` hot-reloads).

### Host metrics: node_exporter (in addition to Vector)

To monitor **CPU / memory / disk usage / availability** for the host
(not just logs), install node_exporter alongside Vector. Same systemd
pattern, separate installer:

```bash
sudo bash node-exporter/install.sh
# Prompts for a bind address — pick the host's private interface IP
# on your VLAN/Tailscale/WireGuard so the central vmagent can reach it.
```

The installer:
1. Downloads the upstream `node_exporter` binary (pinned to a version).
2. Creates a `node-exporter` system user with no shell.
3. Writes a hardened systemd unit (NoNewPrivileges, ProtectSystem=strict).
4. Binds to the address you choose (default `127.0.0.1:9100` — safe but
   unreachable from elsewhere; pick a private IP for real deployments).
5. Starts + enables the service.

After install, **register the host with the central vmagent**:

```bash
# 1. On the central host, edit stack.yaml — add the host's metrics block:
#       hosts:
#         - name: app01
#           metrics:
#             node_exporter:
#               address: 10.0.0.21      # the bind address you chose
#               port:    9100
#
# 2. Regenerate vmagent's scrape config from stack.yaml:
python3 scripts/render-prometheus.py
# 3. Commit + push (Dokploy redeploys) OR restart vmagent for native:
docker compose restart vmagent
```

The generator is idempotent and only rewrites the block between
`# === BEGIN EDGE HOSTS ===` markers in `vmagent/prometheus.yml` —
hand edits to other sections (custom exporters, scrape intervals,
relabel rules) are preserved. Run it again any time `stack.yaml`
changes. Add `--check` in CI to fail the build if someone edits
`stack.yaml` without re-rendering.

> **Security note**: node_exporter has no authentication. The bind
> address IS the authentication. Never bind to `0.0.0.0` on a host
> that touches the public internet; use a private fabric or SSH-tunnel
> from the central host.

### PM2 process metrics (add-on to node_exporter)

To monitor **PM2 processes** (online/stopped, restart count, CPU, memory,
uptime per app) on a host that runs PM2, install the pm2-exporter. It is
**not a separate daemon** — it feeds node_exporter's textfile collector,
so the metrics ride the node_exporter scrape vmagent already does. No new
port, no new scrape target.

```bash
# node_exporter must already be installed (above). Then:
sudo bash pm2-exporter/install.sh                 # prompts for the PM2 user(s)
# or non-interactive:
sudo PM2_USER=developer bash pm2-exporter/install.sh
# multiple PM2 users on one host (space- or comma-separated):
sudo PM2_USER="developer deploy" bash pm2-exporter/install.sh
```

The installer:
1. Ensures node_exporter has `--collector.textfile.directory` — **patching
   the existing unit and restarting it (~1 s) if the flag is missing**, so
   you don't reinstall node_exporter.
2. Installs `pm2-metrics.sh` + a systemd **template** timer
   (`pm2-metrics@<user>.timer`) — **one instance per PM2 user**, each
   running as that user every 15 s (PM2 state is per-user; `pm2 jlist`
   must run as whoever owns the daemon).
3. Each user's collector writes its own `pm2-<user>.prom` into the
   textfile dir; node_exporter merges them and serves the `pm2_*` metrics
   on its existing `/metrics`.

> **Multiple PM2 users on one host?** Fully supported — pass all of them.
> Every metric carries a `user="<user>"` label, so two users running an
> identically-named app (`checkout-api` under both `developer` and `deploy`)
> stay distinct instead of colliding into a dropped duplicate series. Add a
> user later with `sudo systemctl enable --now pm2-metrics@<user>.timer`
> (and `usermod -aG pm2-metrics <user>` so it can write its `.prom`).

> **Already have node_exporter running?** Nothing to uninstall. Either
> re-run `node-exporter/install.sh` (now includes the textfile flag and is
> idempotent) **or** just run `pm2-exporter/install.sh` — it detects the
> missing flag, patches the unit, and restarts node_exporter for you.

Metrics exposed: `pm2_up`, `pm2_restarts_total`, `pm2_unstable_restarts`,
`pm2_cpu_percent`, `pm2_memory_bytes`, `pm2_uptime_seconds` (labels: `app`,
`pm_id`, `user`). A provisioned **PM2 Processes** dashboard
(`grafana/dashboards/pm2-processes.json`, UID `aiops-pm2-processes`) shows
online/down status, CPU, memory, restart activity, and uptime, filterable by
`$instance` / `$user` / `$app`. Alert rules ship in
`vmalert/rules/metrics/pm2-process.yml` (`Pm2ProcessDown`, `Pm2RestartLoop`,
`Pm2HighMemory`, `Pm2ExporterStale`) — they route through the same
Alertmanager → email + Telegram. Verify on the edge host with:

```bash
curl -s http://<node_exporter_bind>/metrics | grep '^pm2_'
```

It's read-only: the collector only runs `pm2 jlist` (lists processes, never
restarts or mutates them) — consistent with the project's read-only rule.

> **nvm-installed PM2** (e.g. `/home/developer/.nvm/versions/node/vX/bin/pm2`):
> handled automatically. The systemd timer runs a non-login shell where nvm
> isn't initialized, so the installer resolves each user's `pm2` path via a
> **login** shell and bakes it into `/etc/pm2-exporter/<user>.env`
> (`PM2_BIN=…`). The collector also self-resolves at runtime
> (`$PM2_BIN` → `PATH` → `~/.nvm/versions/node/*/bin/pm2`, highest version),
> so it keeps working after `nvm install` upgrades the node version. If a
> non-standard install (volta, fnm, custom path) isn't found, set `PM2_BIN`
> in that user's env file and `systemctl restart pm2-metrics@<user>.service`.

### RustFS / S3 synthetic probe (add-on to node_exporter)

To verify an S3-compatible endpoint (RustFS, MinIO, …) actually **works** —
not just that its process is up — install the rustfs-probe on a host that
*consumes* the endpoint. Every 60 s it runs a full canary cycle against the
real domain (DNS → TLS → reverse proxy → storage):

| Check      | What it does                                                    |
|------------|-----------------------------------------------------------------|
| `upload`   | PUT a 64 KiB random canary object                                |
| `download` | GET it back + **SHA-256 round-trip verify** (catches corruption) |
| `list`     | ListObjectsV2 on the canary prefix                               |
| `cleanup`  | DELETE the canary (fixed key — nothing ever accumulates)         |

Like pm2-exporter, it is **not a daemon** — pure bash + `curl --aws-sigv4`
(curl ≥ 7.75, no aws-cli/mc needed) feeding node_exporter's textfile
collector, so the metrics ride the scrape vmagent already does.

```bash
# node_exporter must already be installed (above). Then:
sudo bash rustfs-probe/install.sh                 # prompts for endpoint + credentials
# or non-interactive:
sudo PROBE_NAME=assets S3_ENDPOINT=https://assets.example.com \
     S3_BUCKET=aiops-canary S3_ACCESS_KEY=... S3_SECRET_KEY=... \
     bash rustfs-probe/install.sh
# another endpoint later? re-run with a different PROBE_NAME —
# it's a systemd template unit (rustfs-probe@<name>.timer), one per endpoint.
```

**Where to install it matters.** Put the probe on the app server(s) that
actually use the S3 domain — that measures the path your applications
depend on. Since vmagent stamps each series with the probing host's
`instance` label, a failure from *every* probing host means the storage is
down, while a failure from *one* host isolates a network problem on that
segment.

**Security:**
- The canary PUT/DELETE is this stack's only write. Create a **dedicated
  canary bucket** on the S3 server and scope the access key to it — never
  reuse application credentials.
- Credentials live in `/etc/rustfs-probe/<name>.env` (root-owned, `0600`;
  systemd reads it before dropping to the unprivileged `rustfs-probe`
  user). They are never committed — `rustfs-probe/config.env.example`
  documents the format.

Metrics exposed: `rustfs_probe_success`, `rustfs_probe_duration_seconds`,
`rustfs_probe_http_code` (labels: `endpoint`, `probe`, `check`, plus
`instance` = probing host from the scrape). A provisioned **RustFS S3
Probe** dashboard (`grafana/dashboards/rustfs-probe.json`, UID
`aiops-rustfs-probe`) shows per-check OK/FAIL tiles, 24 h availability,
latency trends, and an endpoint × source status table. Alert rules ship in
`vmalert/rules/metrics/rustfs-probe.yml`:

| Alert               | Severity | Trigger                                              |
|---------------------|----------|------------------------------------------------------|
| `RustfsProbeFailed` | critical | any check failing for 2 min                          |
| `RustfsEndpointDown`| critical | ALL checks failing for 3 min (endpoint unreachable)  |
| `RustfsProbeSlow`   | warning  | any check >5 s for 10 min                            |
| `RustfsProbeStale`  | warning  | probe output not refreshed >5 min (dead timer guard) |

Critical alerts route to the **critical Telegram chat** through the same
Alertmanager path as everything else (with resolved notifications). Verify
on the probing host:

```bash
curl -s http://<node_exporter_bind>/metrics | grep '^rustfs_probe_'
journalctl -u rustfs-probe@<name>.service -n 30
```

The system is parameterized in **one place**: `stack.example.yaml`.

```yaml
deployment_name: "Acme Corp Production"
hosts:
  - name: app01
    role: "Customer-facing Node.js"
    services:
      - type: pm2
        runtime: nodejs
        apps: [api-gateway, payment-service]
```

This file:
- Renders the **LLM system prompt** at agent startup (so the AI knows what
  it's monitoring — host names, runtimes, service inventory).
- Documents the deployment for operators.
- (Future) will drive automatic Vector template selection per host.

After editing: `docker compose restart streamlit`.

If you need to override the prompt's wording beyond what `stack.yaml` covers,
edit `agent/prompts/system_prompt.j2` directly.

### Optional — route the agent's LLM through 9router

If you run a [9router](https://github.com/decolua/9router) instance (an
OpenAI-compatible gateway that cascades across providers with automatic
fallback), the agent can use it instead of calling Groq/Gemini directly —
useful when free-tier rate limits bite. 9router is deployed
**independently** of this stack; here you only point the agent at it:

```bash
# .env (native) / Dokploy Environment tab:
LLM_PROVIDER=9router
OPENAI_COMPAT_BASE_URL=http://host.docker.internal:20128/v1   # same host
# OPENAI_COMPAT_BASE_URL=http://<9router-host>:20128/v1        # other host
OPENAI_COMPAT_API_KEY=<from the 9router dashboard — mark MASKED in Dokploy>
OPENAI_COMPAT_MODEL=<model/combo name from the 9router dashboard>
```

`host.docker.internal` works from the streamlit container on Linux because
both compose files wire `extra_hosts: host.docker.internal:host-gateway`.

> ⚠️ **Before switching a deployment over, run the correctness suite** —
> gateways translate between API formats, and a gateway that mangles tool
> calls (or degrades the model's instruction-following) breaks the agent:
>
> ```bash
> docker compose run --rm -v ./scripts:/scripts \
>   -e LLM_PROVIDER=9router \
>   -e OPENAI_COMPAT_BASE_URL=... -e OPENAI_COMPAT_API_KEY=... \
>   -e OPENAI_COMPAT_MODEL=... \
>   streamlit python /scripts/test-llm-tools.py
> ```
>
> This is a deterministic scenario suite covering time computation,
> sidebar-context handling, inventory grounding, zero-result fallback,
> and read-only refusals — see
> [`docs/qa-testing.md → LLM prompt-logic correctness`](docs/qa-testing.md#llm-prompt-logic-correctness-scriptstest-llm-toolspy)
> for what each category proves. Exit 0 = safe. Test every provider tier
> the combo can fall back to.
>
> ⚠️ **Data governance:** the agent's prompts contain client log excerpts.
> A 9router combo decides which third-party providers can receive them —
> restrict combos to providers the client has approved; free-tier
> fallbacks may retain inputs. Rollback is always `LLM_PROVIDER=groq`.

### Attaching images to the chat (ephemeral vision)

The chat input accepts image attachments — drop in a screenshot of an error
page, a Grafana panel, or a stack trace and ask the agent about it. Each image
is re-encoded in memory (EXIF stripped, downscaled) and sent to the LLM inline
**for that turn only — it is never written to disk or object storage.** This
keeps the read-only guarantee intact: there is no upload path.

The model must be **vision-capable** to read the image:

| `LLM_PROVIDER` | Reads images? |
| -------------- | ------------- |
| `gemini` (gemini-2.5-*) | ✅ recommended |
| `groq` (default llama-3.3) | ❌ text-only — use a Llama-4 / vision model |
| `9router` | depends on the combo |

Auto-detection covers the common cases; override with `LLM_SUPPORTS_VISION=true|false`
when it can't tell (9router combos, Groq vision models). If the active model
can't see images, the attachment still shows in the transcript but the agent
answers from text only and says so.

> ⚠️ **Data governance:** a screenshot can carry more sensitive data than a log
> line (PII, internal URLs). Sending it to a cloud model is off-prem data
> egress — the same caveat as the 9router note above.

---

## Part 4 — Dashboards & Alerting

The central stack ships three extra services beyond storage + ChatOps:

| Service        | Image                              | Default port (loopback) | Purpose                                           |
| -------------- | ---------------------------------- | ----------------------- | ------------------------------------------------- |
| `grafana`      | `grafana/grafana-oss:11.3.0`       | `3100`                  | Dashboards over VictoriaLogs                      |
| `vmalert`      | `victoriametrics/vmalert:v1.106.0` | `8880`                  | Evaluates LogsQL alert rules                      |
| `alertmanager` | `prom/alertmanager:v0.27.0`        | `9093`                  | Routes alerts to email + Telegram (with inhibits) |

### Grafana

The `victoriametrics-logs-datasource` plugin is auto-installed at startup
(via `GF_INSTALL_PLUGINS`). A datasource pointing at `http://victorialogs:9428`
is auto-provisioned. Three dashboards are loaded from `grafana/dashboards/`
on every restart:

| Dashboard           | UID                       | Purpose                                                                 |
|---------------------|---------------------------|-------------------------------------------------------------------------|
| ACME AIOps (home)    | `aiops-welcome`           | Branded landing page (replaces "Welcome to Grafana") — nav hub + health tiles |
| AIOps Overview      | `aiops-overview`          | Fleet-wide pulse — errors / log volume / top apps / recent ERROR lines  |
| Host Investigator   | `aiops-host-investigator` | Drill-down — filter by `$host`, `$app`, `$level`, plus free-text `$search` |
| Host Metrics        | `aiops-host-metrics`      | node_exporter — CPU / memory / disk-used % / disk-free GB (per host)    |
| PM2 Processes       | `aiops-pm2-processes`     | PM2 — online/down status, CPU, memory, restarts, uptime ($instance/$user/$app) |
| RustFS S3 Probe     | `aiops-rustfs-probe`      | S3 canary — upload/download/list OK-FAIL, latency, 24h availability ($endpoint/$source) |

**Host Investigator's `$search` text box** filters the "Top error
messages" table and "Live log stream" panel on the message body
(case-insensitive substring). Leave it empty to disable the filter.
Count/timeseries panels deliberately ignore the search so trends aren't
distorted. See [`grafana/dashboards/README.md`](./grafana/dashboards/README.md)
for the full query cookbook.

Add your own dashboards via the UI — they persist in the `grafana_data`
named volume. To check them into git, export JSON and drop into
`grafana/dashboards/`; the provisioner picks them up on restart.

> If Grafana refuses to load the plugin as unsigned, add
> `GF_PLUGINS_ALLOW_LOADING_UNSIGNED_PLUGINS=victoriametrics-logs-datasource`
> to the `grafana:` environment block.

> ⚠️ **`GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD` are first-start-only.**
> Grafana reads these env vars exactly once — when it initializes its
> internal SQLite DB on the very first container start. Changing them
> after the volume is seeded has **no effect on subsequent restarts**;
> the admin user persists in the DB with whatever it was originally
> created as. To rotate the password:
>
> ```bash
> docker exec -it -w /usr/share/grafana aiops-grafana \
>   grafana cli admin reset-admin-password '<new>'
> ```
>
> The `-w /usr/share/grafana` is required — without it the CLI fails
> with `Could not find config defaults, make sure homepath command line
> parameter is set` because Grafana's config defaults live there, not
> in the data volume.
>
> To change the username (or get a true clean slate), wipe the volume —
> `docker compose stop grafana && docker volume rm aiops-onpremise_grafana_data && docker compose up -d grafana`.
> This destroys all UI-created dashboards and users; provisioned content
> (from `grafana/dashboards/`) comes back automatically.

### White-labeling — what's possible on Grafana OSS

Honest scope: on **grafana-oss 13**, the login/nav **logo** and the
"Welcome to Grafana" login text are compiled into Grafana's frontend JS
bundle, so they **cannot** be changed by overlaying `public/img/` files or
via env — that's why first-class logo branding is a Grafana **Enterprise**
feature. So this repo brands the two surfaces OSS *does* expose:

| Surface | How | Works on OSS 13? |
|---|---|---|
| **Favicon** (browser tab) | `grafana/branding/fav32.png` + `apple-touch-icon.png`, `COPY`-ed by `grafana/Dockerfile` over `public/img/` (served via the `[[.FavIcon]]` template) | ✅ |
| **Home page** ("Welcome to Grafana" landing) | `grafana/dashboards/welcome.json` + `GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH` | ✅ |
| Login / nav logo + login text | — | ❌ Enterprise-only (or a brittle reverse-proxy DOM injection, not used here) |
| Footer "Grafana" / version links | — | ❌ Enterprise-only |

Both deployments get the favicon because **both build the grafana image**
from `grafana/Dockerfile` (native via `build:` + bind-mounted provisioning;
Dokploy via its rebuild). The favicon PNGs are committed (generated from the
badge with `rsvg-convert`) so a fresh clone / Dokploy build needs no
rasterizer.

**To rebrand the favicon:** replace `grafana/branding/icon.svg` with your own
mark, then regenerate the PNGs:
```bash
rsvg-convert -w 32  -h 32  grafana/branding/icon.svg -o grafana/branding/fav32.png
rsvg-convert -w 180 -h 180 grafana/branding/icon.svg -o grafana/branding/apple-touch-icon.png
docker compose build grafana && docker compose up -d grafana
```

> **Hard browser cache:** after rebranding, the favicon can stick in your
> browser cache — hard-refresh (Ctrl-Shift-R) or check in a private window.

### Alert rules

Rules live in `vmalert/rules/aiops-rules.yml`. They use `type: vlogs`
(LogsQL stats queries) and are evaluated every 30 s. The starter set:

| Alert                 | Severity | Trigger (5 min window)                        |
| --------------------- | -------- | --------------------------------------------- |
| `HighAppErrorRate`    | warning  | >50 ERROR lines for any `app_name`            |
| `NginxFiveXxSurge`    | warning  | >30 nginx access lines with 5xx status        |
| `PhpFatalError`       | critical | Any `php-fpm` line containing `fatal`         |
| `ProcessCrashKeyword` | critical | `panic` / `out of memory` / `segfault` / etc. |
| `SystemdUnitFailed`   | critical | `main process exited` / `failed with result`  |
| `HostLogSilence`      | warning  | <5 lines over 10 min from a host              |
| `AuthFailureSpike`    | warning  | >100 auth-failure keywords for any app        |

Thresholds are **starting points** — tune after observing ~24 h of real
baseline traffic. Reload after edits:

```bash
docker compose restart vmalert
```

Check `http://127.0.0.1:8880` for rule status, last evaluation, and
which alerts are currently firing.

### Notifications

Routing is structured in `alertmanager/alertmanager.yml.tmpl` (a
template — see below):

- Default route → one receiver (`team-aiops`) → email + Telegram.
- `severity=critical` → a second receiver (`team-aiops-critical`) with
  shorter `repeat_interval` and (configurable) extra recipients.
- Inhibit rule: warnings on the same `alertname`+`host` are silenced
  while a critical is firing.

**Everything per-deployment is env-driven — nothing is hardcoded in the
committed config.** Alertmanager itself doesn't expand env vars in YAML,
so the alertmanager image's `entrypoint.sh` renders the `.tmpl` at every
container start, substituting `${VAR}` placeholders with values from
`.env` (native) or the Dokploy Environment tab.

| Variable                    | Purpose                                              | Default                       |
| --------------------------- | ---------------------------------------------------- | ----------------------------- |
| `TELEGRAM_BOT_TOKEN`        | bot token from [@BotFather](https://t.me/BotFather)  | _(unset → Telegram disabled)_ |
| `SMTP_PASSWORD`             | SMTP relay password / app password                   | _(unset → email disabled)_    |
| `SMTP_SMARTHOST`            | relay host:port                                      | `smtp.gmail.com:587`          |
| `SMTP_FROM`                 | `From:` address on alert mail                        | `aiops-alerts@example.com`    |
| `SMTP_AUTH_USERNAME`        | SMTP auth user                                       | same as `SMTP_FROM`           |
| `ALERT_EMAIL_TO`            | warning recipient(s), comma-separated                | `ops@example.com`             |
| `ALERT_EMAIL_TO_CRITICAL`   | critical recipient(s)                                | same as `ALERT_EMAIL_TO`      |
| `TELEGRAM_CHAT_ID`          | warning chat (negative int for groups)               | `1` (placeholder, set it)     |
| `TELEGRAM_CHAT_ID_CRITICAL` | critical chat                                        | same as `TELEGRAM_CHAT_ID`    |

Edit `.env` (or Dokploy Environment), then
`docker compose restart alertmanager`. To change the **structure** of
routing (add new receivers, change inhibit rules, etc.), edit
`alertmanager.yml.tmpl` directly — but per-client values stay in env.

> **Finding your Telegram `chat_id`:** add the bot to the group, send
> any message, then
> `curl -s "https://api.telegram.org/bot<TOKEN>/getUpdates" | jq '.result[].message.chat.id'`.
> Group/channel IDs are negative integers (e.g. `-1001234567890`).

### Self-monitoring the AIOps stack

Install the `aiops-stack` Vector template **on the central host** to ship
the Compose containers' own stdout/stderr (alertmanager, vmalert, grafana,
victorialogs, streamlit) back into VictoriaLogs. This lets the agent
investigate stack-level issues — "did Alertmanager fail to send to
Telegram?", "is vmalert evaluating rules?".

```bash
sudo bash vector/install.sh          # pick aiops-stack
sudo usermod -aG docker vector       # grants docker.sock access
sudo systemctl restart vector
```

Query in Grafana / VictoriaLogs:

```logsql
source_type:aiops-stack app_name:alertmanager log_level:ERROR
```

---

## Part 5 — Verifying the deploy

After every `docker compose up -d` (native) or Dokploy redeploy, run
the QA script to confirm all six layers — containers, HTTP health,
ingest→query, config wiring, alert path, agent — are green:

```bash
./scripts/qa-check.sh
```

It exits **0** when the stack is ready, **1** with a "Failed checks"
summary otherwise. The full procedure, sample output, manual extras,
and failure interpretation guide live in
[`docs/qa-testing.md`](./docs/qa-testing.md).

For remote (Dokploy) QA from your laptop:

```bash
SKIP_DOCKER=1 \
  GRAFANA_URL=https://grafana.acme.com \
  ALERTMANAGER_URL=https://alerts.acme.com \
  ./scripts/qa-check.sh
```

---

## Project Layout

```
aiops-logs-integration/
├── CLAUDE.md                # ⭐ Project intelligence — read this first
├── docs/
│   └── qa-testing.md        # End-to-end deployment QA guide
├── scripts/
│   ├── qa-check.sh             # One-shot QA probe (color terminal output)
│   └── render-prometheus.py    # Generates vmagent/prometheus.yml from stack.yaml
├── README.md                # You are here
├── stack.example.yaml       # ⭐ Deployment inventory (baked into image at build)
├── docker-compose.yml       # CENTRAL host (direct Docker Compose)
├── docker-compose.dokploy.yml  # CENTRAL host (Dokploy variant)
├── Dockerfile               # Streamlit + agent image
├── .dockerignore
├── requirements.txt
├── .env.example
├── .gitignore
├── .claudeignore
│
├── vector/                  # EDGE host artifacts — log shipper
│   ├── install.sh           # Interactive systemd installer
│   └── conf.d/              # Per-stack source+transform templates
│       ├── 00-output.toml.template   # Sink → central VictoriaLogs
│       ├── pm2-node.toml
│       ├── nginx.toml
│       ├── php-fpm.toml
│       ├── go-systemd.toml
│       ├── python-generic.toml
│       └── aiops-stack.toml          # central-host only: self-monitoring
│
├── node-exporter/           # EDGE host artifacts — host metrics
│   └── install.sh           # Installs node_exporter as a systemd service
│
├── pm2-exporter/            # EDGE host artifacts — PM2 process metrics
│   ├── install.sh           # systemd template timer per PM2 user → node_exporter textfile
│   └── pm2-metrics.sh       # pm2 jlist → prom (per-user file + user label), atomic write
│
├── victoriaLogs/            # CENTRAL log storage
│   └── data/                # (gitignored) persistent storage volume
│
├── victoriaMetrics/         # CENTRAL metrics storage
│   └── data/                # (gitignored) persistent storage volume
│
├── vmagent/                 # CENTRAL — scrape agent (Prom → VM)
│   ├── Dockerfile           # Bakes prometheus.yml (Dokploy)
│   └── prometheus.yml       # GENERATED from stack.yaml — edit via the script
│
├── grafana/                 # CENTRAL — dashboards (built image, both deploys)
│   ├── Dockerfile           # bakes provisioning + dashboards + favicon
│   ├── branding/            # ACME favicon (logo is Enterprise-only on OSS)
│   │   ├── icon.svg         #   favicon source (badge)
│   │   ├── fav32.png        #   → public/img/fav32.png (browser tab)
│   │   └── apple-touch-icon.png
│   ├── provisioning/        # auto-loaded at Grafana start
│   │   ├── datasources/victorialogs.yml
│   │   ├── datasources/victoriametrics.yml
│   │   └── dashboards/default.yml
│   └── dashboards/          # versioned dashboard JSON
│       ├── welcome.json              # branded home page (replaces "Welcome to Grafana")
│       ├── aiops-overview.json
│       ├── host-investigator.json
│       ├── host-metrics.json
│       └── pm2-processes.json
│
├── vmalert/                 # CENTRAL — alert rule evaluators
│   └── rules/
│       ├── logs/aiops-rules.yml      # type: vlogs → VictoriaLogs
│       └── metrics/host-metrics.yml  # type: prometheus → VictoriaMetrics
│
├── alertmanager/            # CENTRAL — alert routing
│   ├── alertmanager.yml     # email + Telegram receivers, inhibit rules
│   └── secrets/             # (gitignored) bot token + SMTP password
│       └── README.md
│
├── agent/                   # LangChain agent + tools
│   ├── agent.py
│   ├── memory.py
│   ├── prompts/
│   │   ├── system_prompt.j2 # Jinja template (rendered from stack.yaml)
│   │   └── render.py
│   └── tools/
│       ├── __init__.py
│       ├── query_logs.py
│       ├── error_summary.py
│       ├── log_timeline.py
│       └── correlate.py
│
├── ui/
│   └── app.py               # Streamlit ChatOps UI
│
└── mcp/                     # (Future Phase 3) MCP Server
    └── server.py
```

---

## Hard Constraints

- 🔒 **Strictly Read-Only.** The agent never restarts services, modifies
  configs, or executes shell commands.
- 🔒 **No public exposure.** VictoriaLogs must only be reachable over the
  private network (loopback by default; private VLAN or auth-gated reverse
  proxy for multi-host).
- 🔒 **No secrets in git.** `.env` is gitignored; use `.env.example`.

See [`CLAUDE.md`](./CLAUDE.md) for the full security spec.
