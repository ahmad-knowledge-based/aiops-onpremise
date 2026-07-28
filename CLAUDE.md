# 🏗️ AIOps On-Premise — Project Intelligence File

> This document is the single source of truth for the entire project context.
> Any agent reading this must behave as a **Brainstormer + Implementation Technician** with deep understanding of the system's vision, stack, and constraints.

---

## 🎯 Project Vision & Mission

**Project Name:** AIOps On-Premise — Smart & Cost-Efficient Investigation

**Core Vision:**
Build a conversational AI assistant (ChatOps) capable of analyzing on-premise infrastructure logs in real-time, at zero cost (100% Open-Source / Free API Tier), with a strict security constraint: **Strictly Read-Only** operations at all times.

**Core Philosophy:**
- Resource efficiency (CPU/RAM) is the top priority — on-premise servers are not hyperscalers.
- Open-source first. Vendor lock-in is the enemy.
- AI as investigator, never as executor. No destructive actions, ever.
- Pragmatic: a working solution beats a perfect one that exists only on paper.

---

## 🗺️ System Architecture (High-Level)

The deployment is **split across two host roles**: every log-producing
machine runs a lightweight Vector agent (systemd binary, no container),
and a single central host runs the storage + AI brain + UI.

```
┌─────────────────┐   ┌─────────────────┐         ┌────────────────────────────┐
│  app01 (edge)   │   │  dev01 (edge)   │         │  observability01 (central) │
│  ┌───────────┐  │   │  ┌───────────┐  │         │  ┌──────────────────────┐  │
│  │ PM2/Nginx │  │   │  │ PHP / Go  │  │         │  │ VictoriaLogs         │  │
│  │ Vector ───┼──┼─┐ │  │ Vector ───┼──┼───┐     │  │ Streamlit + Agent    │  │
│  │ (systemd) │  │ │ │  │ (systemd) │  │   │     │  │ (Docker Compose)     │  │
│  └───────────┘  │ │ │  └───────────┘  │   │     │  └──────────┬───────────┘  │
└─────────────────┘ │ └─────────────────┘   │     └─────────────│──────────────┘
                    └───────────────────────┴── HTTP/JSONL ────►│
                          (over private VLAN or WireGuard)
```

**Data flow:**
1. **Vector** (systemd binary on each edge host) tails log files from whatever stacks the host runs — PM2, Nginx, PHP-FPM, Go-via-journald, Python, etc. — normalizes them via VRL, and ships JSON to the central VictoriaLogs endpoint over the private network.
2. **VictoriaLogs** (central) stores and indexes logs from every edge host efficiently with minimal resource usage.
3. **LangChain Agent** (central) receives questions from the user, calls tools to query VictoriaLogs, and produces analysis.
4. **Streamlit** (central) renders the chat interface for human interaction.

**One file declares "what we monitor": [`stack.yaml`](./stack.yaml)** — the
hostnames, runtimes, services, and conventions. The same file drives the
agent's system prompt (so the LLM knows the inventory) and guides which
Vector template gets installed on each edge host.

---

## 📦 Stack & Components (Canonical Reference)

### 1. Logging Ecosystem

| Component | Technology | Reason for Choice |
|---|---|---|
| Log Shipper | **Vector** (Rust, systemd binary on each edge host) | Ultra-lightweight, single-binary, no Docker overhead on client app servers |
| Log Storage | **VictoriaLogs** (central, containerized) | Far lower RAM & disk usage vs ELK, native LogsQL, simple HTTP API |
| Data Sources | **Any stack with file or journald logs** — PM2, Nginx, PHP-FPM, Go-via-systemd, Python, etc. | Pluggable via `vector/conf.d/*.toml` templates; one template per stack type |

**Vector Notes:**
- Deployment: **systemd service per edge host**, installed via `vector/install.sh`. NOT bundled into the central Compose.
- Install method: **APT/YUM package repo** (`setup.vector.dev`) — gives `/usr/bin/vector` + `/lib/systemd/system/vector.service`. **Do NOT use `sh.vector.dev`** — that drops a binary in `~/.vector/bin/` with no systemd unit (only suitable for ad-hoc/CI use, not production).
- Config layout: `/etc/vector/conf.d/` — one `.toml` per stack template, started with `vector --config-dir`. Adding a new stack = dropping a new file; `--watch-config` hot-reloads.
- The package's default ExecStart is overridden via `/etc/systemd/system/vector.service.d/override.conf` to switch from `--config` (single file) to `--config-dir` (conf.d pattern).
- Templates shipped: `pm2-node`, `nginx`, `php-fpm`, `go-systemd`, `python-generic`. Operators copy/adapt or add new ones.
- Naming convention: every transform must be named `normalize_*` so the sink (`inputs = ["normalize_*"]`) auto-picks it up.
- Input: `file` (most stacks) or `journald` (systemd-managed services).
- Transform: `remap` (VRL) — enriches every event with the canonical schema (`source_type`, `app_name`, `domain`, `log_level`, `host`, ...).
- Output: `http` sink → `__VICTORIALOGS_URL__/insert/jsonline` (URL filled in at install time). Disk-buffered to survive brief central outages.

**VictoriaLogs Notes:**
- Query language: **LogsQL** (similar to but distinct from LogQL/PromQL — do not confuse them)
- Query endpoint: `GET /select/logsql/query`
- Retention period and storage path must be configured explicitly
- **No built-in authentication** — when reachable beyond loopback, MUST be behind a private network (VLAN / WireGuard / Tailscale) or an auth-enforcing reverse proxy (Caddy + basic auth, Nginx + mTLS).

---

### 1b. Metrics Ecosystem (Phase 2 — added alongside logs)

| Component | Technology | Reason for Choice |
|---|---|---|
| Host metrics exporter | **node_exporter** (Go, systemd binary on each edge host) | Industry standard, ~30 MB RAM, exposes CPU/mem/disk/net via /metrics |
| Scrape agent | **vmagent** (central, containerized) | Pulls /metrics on a schedule and writes to VictoriaMetrics |
| Metrics storage | **VictoriaMetrics** (central, containerized) | Prometheus-compatible API, ~5× less RAM than Prometheus |
| Alert evaluator | **vmalert** (second instance, type: prometheus rules) | Same vmalert image as the logs evaluator; one instance per datasource family |

**node_exporter Notes:**
- Deployment: **systemd service per edge host**, installed via `node-exporter/install.sh`. Single static Go binary downloaded from upstream GitHub releases (pinned version).
- Bind address: configurable, NEVER `0.0.0.0` on a host that touches the public internet — `node_exporter` has zero auth. Use the host's private-fabric IP (Tailscale / WireGuard / VLAN).
- Hardened systemd unit: dedicated `node-exporter` user, `NoNewPrivileges`, `ProtectSystem=strict`, `MemoryDenyWriteExecute`. Reads `/proc` + `/sys` only.
- **`ProtectHome=read-only`, NOT `yes`** — `yes` hides `/home` from the service, so disks mounted under `/home/<user>/...` silently vanish from `node_filesystem_*`.
- **Friendly `instance` labels**: the scrape job has a `relabel_configs` that copies the per-target `host` label onto `instance`, so dashboards/alerts read `app01` not `10.0.0.30:9100`. Wrap Grafana/PromQL var interpolations as `instance=~"^($instance)$"` (anchored) — see `grafana/dashboards/README.md`.
- **Textfile collector** (`--collector.textfile.directory=/var/lib/node_exporter/textfile`): the canonical way to expose custom node-level metrics. A script writes `*.prom` files there (atomically: write tmp → rename) and node_exporter serves them on the same `/metrics`. This is how **pm2-exporter** works — no separate exporter daemon/port. The dir lives OUTSIDE `/home` so `ProtectHome=read-only` can still read it.

**pm2-exporter Notes (PM2 process metrics):**
- NOT a daemon — a systemd timer runs `pm2-exporter/pm2-metrics.sh` every 15 s, which does `pm2 jlist` (READ-ONLY) → prom format → node_exporter textfile dir. node_exporter exposes `pm2_up`, `pm2_restarts_total`, `pm2_cpu_percent`, `pm2_memory_bytes`, `pm2_uptime_seconds` (labels: `app`, `pm_id`, `user`).
- **PM2 is per-user, and a host can run several.** The installer uses a systemd **template unit** `pm2-metrics@<user>.{service,timer}` — one instance per PM2 user, each `User=%i`. The collector self-identifies via `id -un`, writes a per-user file `pm2-<user>.prom`, and stamps a `user="<user>"` label. This is mandatory: without the per-user file two users' writes clobber one file, and without the `user` label two identically-named apps collide into a duplicate series that node_exporter DROPS. `install.sh` accepts a space/comma list (`PM2_USER="developer deploy"`); never hardcode `developer`.
- Textfile dir is group-writable (`pm2-metrics` group, mode 2775 setgid); each PM2 user is added to the group so its timer can write, while node_exporter reads via o+rx / files' o+r.
- **nvm-installed pm2 is the common case and needs care.** The timer's non-login shell has no nvm PATH, and nvm's pm2 has a `#!/usr/bin/env node` shebang so `node` must be on PATH too (same bin dir). install.sh resolves each user's pm2 via a LOGIN shell and bakes `PM2_BIN=…` into `/etc/pm2-exporter/<user>.env` (`EnvironmentFile=-` in the template). The collector self-resolves at runtime (`$PM2_BIN` → PATH → `~/.nvm/versions/node/*/bin/pm2` highest version) and prepends pm2's dir to PATH so the node shebang works — this self-heals across `nvm install` upgrades. Override `PM2_BIN` in the env file for volta/fnm/custom installs.
- `install.sh` is an add-on: it patches an already-installed node_exporter unit to add the textfile flag (idempotent — skips if present) and restarts it (~1 s gap). No node_exporter reinstall needed.
- Alerts in `vmalert/rules/metrics/pm2-process.yml`. `Pm2ExporterStale` watches `node_textfile_mtime_seconds{file=~"(.*/)?pm2-.*\\.prom"}` so a dead collector/PM2 daemon (per user) is itself alertable (otherwise stale `pm2_up` would mislead). **The `(.*/)?` prefix is load-bearing:** node_exporter's `file` label carries the FULL PATH (`/var/lib/node_exporter/textfile/pm2-<user>.prom`) and PromQL regexes are fully anchored — a basename-only pattern silently never matches (the same fix applies to `RustfsProbeStale`).

**rustfs-probe Notes (S3 synthetic functionality probe):**
- Second textfile-collector add-on (same machinery as pm2-exporter): systemd **template timer** `rustfs-probe@<name>.{service,timer}` runs `rustfs-probe/rustfs-probe.sh` every 60 s, one instance per S3-compatible endpoint (e.g. `rustfs-probe@assets` → `https://assets.example.com`). Checks per run: **upload** (PUT 64 KiB random canary), **download** (GET + SHA-256 round-trip verify — catches corruption, not just transport), **list** (ListObjectsV2), **cleanup** (DELETE). Pure bash + `curl --aws-sigv4` (needs curl ≥ 7.75) — no aws-cli/mc. blackbox_exporter can't do this (no SigV4, no checksum round-trip), hence the custom probe.
- Metrics: `rustfs_probe_success` / `rustfs_probe_duration_seconds` / `rustfs_probe_http_code`, labels `endpoint`, `probe` (instance name), `check`. vmagent's scrape adds `instance` = the host the probe **runs from** — failing from all vantages = RustFS down; from one vantage = that segment's network path. **Install on hosts that consume the S3 domain** (e.g. app01), not the RustFS host itself, so the probe exercises the real DNS→TLS→proxy path.
- This probe is the stack's one deliberate WRITE: a single fixed canary key per instance+host, overwritten every run (a failing cleanup never accumulates objects). Credentials must be scoped to a **dedicated canary bucket** and live in `/etc/rustfs-probe/<name>.env` (root, 0600 — systemd reads `EnvironmentFile` as root before dropping to the unprivileged `rustfs-probe` user). Never in the repo. The read-only constraint governs the AI agent; the probe's canary write is out of the agent's reach.
- Reuses the `pm2-metrics` writers group / textfile dir deliberately — pm2-exporter chgrps the dir to that group unconditionally, so sharing it makes install order irrelevant.
- Alerts in `vmalert/rules/metrics/rustfs-probe.yml`: `RustfsProbeFailed` + `RustfsEndpointDown` (critical → critical Telegram chat), `RustfsProbeSlow` (warning), `RustfsProbeStale` (staleness guard mirroring `Pm2ExporterStale`). Dashboard: `grafana/dashboards/rustfs-probe.json` (uid `aiops-rustfs-probe`, endpoint × source variables).

**vmagent Notes:**
- Reads `prometheus.yml` — central host's own node_exporter (static) + edge hosts (GENERATED).
- Edge-host scrape targets are auto-generated from `stack.yaml` by `scripts/render-prometheus.py`. The block between `# === BEGIN EDGE HOSTS ===` markers in `prometheus.yml` is owned by the script; hand edits there are overwritten on next render. The rest of `prometheus.yml` (global settings, AIOps stack self-monitoring, custom exporters) is preserved.
- Per-client workflow: edit `stack.yaml` → `python3 scripts/render-prometheus.py` → commit. CI can enforce with `python3 scripts/render-prometheus.py --check`.

**VictoriaMetrics Notes:**
- Query language: **MetricsQL** (superset of PromQL — most PromQL queries work unchanged).
- Query endpoint: `GET /api/v1/query` (Prometheus-compatible).
- Same auth caveat as VictoriaLogs — no built-in auth, gate via private network or reverse proxy.

**vmalert Notes (two-instance pattern):**
- vmalert is single-datasource per process. To evaluate `type: vlogs` rules AND `type: prometheus` rules we run **two instances** of the same image:
  - `vmalert` → `-datasource.url=http://victorialogs:9428`, `-rule=/etc/vmalert/rules/logs/*.yml`
  - `vmalert-metrics` → `-datasource.url=http://victoriametrics:8428`, `-rule=/etc/vmalert/rules/metrics/*.yml`
- Both push to the same Alertmanager. The user sees a single unified alert stream — no per-rule plumbing required.
- Both write firing-history to VictoriaMetrics via `-remoteWrite.url` so Grafana can graph alert state over time.
- **Both run `-configCheckInterval=60s` — don't remove it.** vmalert reads its `-rule` glob only at startup/SIGHUP by default. On the native deploy the rules are bind-mounted, so a `git reset` updates them on disk but `docker compose up -d` doesn't recreate the container (nothing in its compose config changed) — without this flag, new/changed alert rules silently never load until a manual restart — a freshly-added rule file can sit on disk unloaded through a real outage and never fire. With the flag, rule changes go live within 60 s of the deploy's git step.

---

### 2. AI Agent & LLM Strategy

#### Priority 1 — Free Cloud API (Primary Path) 🌟

**Stack:** LangChain + Groq API or Google Gemini Free Tier

| Provider | Recommended Model | Free Rate Limit | Advantage |
|---|---|---|---|
| Groq | `llama-3.3-70b-versatile` | ~14,400 req/day | Fastest inference, ideal for log analysis |
| Google Gemini | `gemini-2.5-flash` | ~1,500 req/day | Large context window (1M tokens), free, GA-stable. **Note:** the `gemini-1.5-*` family was deprecated by Google; v1beta returns 404 for those names. Avoid preview models (e.g. `gemini-3-flash-preview`) — they can be retired without notice. |

**Mechanism:**
- API keys stored in `.env` (never hardcoded)
- LangChain `AgentExecutor` with custom VictoriaLogs tools
- Conversation history managed via `ConversationBufferWindowMemory` (window = 10 turns)

#### Priority 1b — 9router gateway (optional, per-deployment) 🔀

`LLM_PROVIDER=9router` routes the agent through a self-hosted
[9router](https://github.com/decolua/9router) instance (OpenAI-compatible
`/v1`, provider cascade with automatic fallback) instead of calling
Groq/Gemini directly — the answer to free-tier rate-limit fragility.
Key facts:
- 9router is deployed **independently** (not a service in this compose).
  Config = 3 env vars: `OPENAI_COMPAT_BASE_URL` / `_API_KEY` / `_MODEL`.
  Same-host reach from the streamlit container uses
  `http://host.docker.internal:20128/v1` (both compose files wire
  `extra_hosts: host.docker.internal:host-gateway` — Linux needs it).
- `OPENAI_COMPAT_MODEL` has **deliberately no default**: the 9router
  combo decides which third-party providers can see log excerpts —
  a silent default would route client data to providers nobody approved.
  Restrict combos to client-approved providers; free tiers may retain inputs.
- **Gate every adoption/upgrade on `scripts/test-llm-tools.py`** — a
  DETERMINISTIC scenario suite (not just a smoke test) run through the
  streamlit image. It builds the real agent (real `_build_llm()` + real
  system prompt + the 4 real tools wrapped as recorders returning canned
  data) and injects a FIXED `Current UTC time` via the same
  `build_ui_context()` the UI uses, then asserts on captured tool-call
  args (plus, for vision, the answer text + wall-clock latency) across 6
  categories: (1) time computation, (2) UI-context precedence (question
  beats sidebar), (3) inventory grounding, (4) zero-result retry/widen
  fallback, (5) read-only refusals, (6) vision — an image-only token
  rendered into a synthetic screenshot must round-trip into the answer/tool
  args, with a gating latency ceiling + advisory SLA target; skipped when
  `supports_vision()` is false. The suite's executor mirrors production via
  `MessagesPlaceholder("input")` so text and image turns share one path.
  CRITICAL checks gate exit code; ADVISORY don't. `--only 6` runs a subset.
  Gateways translate API formats AND can degrade instruction-following;
  mangled tool calls or a hallucinated date = broken agent. Exit 0 =
  safe. Full doc: `docs/qa-testing.md → LLM prompt-logic correctness`.
  Rollback is always `LLM_PROVIDER=groq` (one env var). NOTE: the sidebar
  context builder lives in `agent/ui_context.py` (extracted from
  `ui/app.py`) precisely so the UI and this test build the block
  identically — don't reinline it.

#### Priority 2 — Subprocess Wrapper (Fallback) 🛠️

**Stack:** Python `subprocess` + Claude CLI / OpenAI Codex CLI (headless)

**Mechanism:**
- Streamlit spawns the CLI agent via `subprocess.Popen` with `stdout/stderr` piped
- If the output contains an OAuth callback URL, Streamlit renders it as an `st.link_button` for manual login
- Timeout and error handling are mandatory to prevent UI from hanging

#### Priority 3 — MCP Server (Future Roadmap) 🌐

**Stack:** Python MCP SDK + FastMCP

**Concept:**
- Build an MCP Server that exposes VictoriaLogs as "resources" and "tools"
- Enables connections from Claude Desktop or IDEs (Cursor / Windsurf)
- Tools to expose: `query_logs`, `get_error_summary`, `get_log_timeline`

---

### 3. Interface (Streamlit ChatOps)

**Framework:** Streamlit (Python)

**Planned UI features:**
- `st.chat_message` + `st.chat_input` for conversational interface
- Sidebar: time range selector (`st.date_input`), domain/app filter
- Expandable raw log viewer (`st.expander`)
- VictoriaLogs connection health status indicator
- Dark mode (native Streamlit theme)

**Image attachments — ephemeral vision (`agent/vision.py`):** the chat accepts
image uploads via `st.chat_input(accept_file="multiple", …)` (needs Streamlit
≥1.43). Each upload is re-encoded IN MEMORY through Pillow (`process_image` —
strips EXIF, flattens to RGB, caps the long edge at 1568 px) and sent to the
LLM as an inline base64 `image_url` block **for that turn only — never written
to disk or object storage.** This is a deliberate design choice to preserve
the **read-only doctrine**: there is no upload/write path at all (contrast the
RustFS-persistence option, which was rejected precisely because it would need
one). Prior turns' images are not resent (history is text-only via
`session_messages_to_langchain`), bounding token cost.
- **Provider gate:** `supports_vision()` decides whether the configured model
  can read images — `gemini` yes, `groq` default llama-3.3 no (Llama-4/vision
  models yes), `9router` combo-dependent. Override with `LLM_SUPPORTS_VISION`.
  A text-only model is never handed image blocks; the UI keeps the image in the
  transcript for the human and answers text-only with a notice.
- **Agent input contract changed for this:** `build_agent()`'s prompt uses
  `MessagesPlaceholder("input")` (not `("human", "{input}")`) so a turn can
  carry a multimodal content-block list. `ui/app.py` builds it via
  `agent.vision.build_input_messages()`; text-only turns pass a single
  plain-string `HumanMessage`, byte-identical to the old behavior. Any new
  caller of `build_agent().invoke` must pass `input` as a list of messages,
  not a string.
- **Data governance:** a screenshot can carry more sensitive data than a log
  line — sending it to a cloud model is off-prem egress, same caveat as the
  9router log-excerpt note.

---

## 🔧 LangChain Tools Specification

The following tools must be implemented as LangChain `@tool` functions:

### `query_logs`
```
Input : query (LogsQL string), start_iso, end_iso (ISO-8601 UTC), limit (int, max 1000)
Output: {"count": int, "logs": [...]} as JSON string
Desc  : Execute a raw LogsQL query against VictoriaLogs and return matching entries.
        Use when the higher-level tools below can't express the question.
```

### `get_error_summary`
```
Input : target (app_name or domain), time_range ("5m"|"15m"|"30m"|"1h"|"6h"|"12h"|"24h"|"7d")
Output: {target, time_range, total, by_level, top_messages[]} as JSON string
Desc  : Aggregate log counts by level for one app/domain. Quick "is it healthy?" check.
```

### `get_log_timeline`
```
Input : target (app_name or domain), time_range (same set as above),
        bucket ("1m"|"5m"|"15m"|"1h")
Output: {target, time_range, bucket, timeline: [{bucket, total, errors}]} as JSON string
Desc  : Bucketed log counts for spike detection. `errors` = ERROR + WARN counts.
```

### `correlate_logs`
```
Input : identifier (free-text string: request_id, IP, user_id, error fragment, etc.),
        time_window ("5m"|"15m"|"30m"|"1h"|"6h"|"12h"|"24h")
Output: {identifier, time_window, count, logs[]} as JSON string, sorted by time
Desc  : Cross-source correlation — finds all logs from ANY source whose `_msg`
        contains the identifier. Use for tracing one request across services.
```

---

## 📐 Log Normalization Schema (Vector Output Format)

All logs ingested into VictoriaLogs must carry the following standard fields:

```json
{
  "_time"      : "2026-01-15T10:30:00.000Z",  // ISO 8601 — required by VictoriaLogs
  "_msg"       : "raw log message string",      // Primary message field in VictoriaLogs
  "source_type": "pm2 | nginx | php-fpm | systemd | python | <any stack id>",
  "app_name"   : "service / process name | -",
  "domain"     : "- | name.example.com",
  "log_level"  : "INFO | WARN | ERROR | DEBUG | -",
  "pid"        : "12345 | -",
  "log_stream" : "stdout | stderr | access | error",
  "host"       : "edge-server-hostname"
}
```

**Important:**
- VictoriaLogs treats `_time` and `_msg` as reserved fields. Do not remap them to other names.
- `source_type` is **free-form** — every new stack template adds its own value (e.g., `dotnet`, `rust`, `redis`). The agent learns the valid values for a given deployment by reading `stack.yaml`.
- `_stream_fields` in the sink URL is set to `source_type,app_name,domain,host` so VictoriaLogs indexes those dimensions for fast filtering across the fleet.

---

## 🔒 Security Constraints (NON-NEGOTIABLE)

These constraints **must never be violated** in the current phase:

1. **Strictly Read-Only:** The AI Agent and UI may only read data. No tool shall ever:
   - Restart any service (PM2, Nginx, or any other)
   - Modify configuration files (ArgoCD, Nginx config, .env, etc.)
   - Write or delete any file
   - Execute arbitrary shell commands

2. **No Credentials in Logs:** Vector config must never log API keys or passwords that may appear in application output.

3. **VictoriaLogs Network Isolation:** The VictoriaLogs endpoint must NEVER be reachable from the public internet. Acceptable exposure modes, in order of preference:
   - **Loopback only** (`127.0.0.1:9428`) — for single-host labs.
   - **Private network bind** — a VLAN, WireGuard mesh, or Tailscale tailnet shared by the central host and all edge hosts. Vector agents reach VictoriaLogs over this fabric.
   - **Authenticated reverse proxy** — Caddy or Nginx in front of VictoriaLogs enforcing basic auth + TLS. Required when the private network alone is insufficient (e.g., shared internal network with untrusted tenants).
   VictoriaLogs has no built-in auth, so one of these layers is mandatory before any non-loopback binding.

4. **API Key Management:** All API keys (Groq, Gemini) are stored in a `.env` file that is never committed to version control. A `.gitignore` entry is mandatory.

5. **Read-Only DB Access:** If additional databases are introduced in the future, connections must use a user account with `SELECT`-only privileges.

---

## 🚀 Deployment Strategy

The deployment is **split into two artifacts** to match the multi-host reality of real client fleets:

### Central host — Docker Compose
One `docker-compose.yml` runs **VictoriaLogs + Streamlit + Agent** on a single observability host. The two containers share the private bridge `aiops_net` and resolve each other by service name.

### Edge hosts — Vector via systemd binary
Each log-producing server runs **Vector as a systemd service** (not a container). Installed via `vector/install.sh`, which:
1. Installs the Vector binary from the official source.
2. Drops one or more stack templates into `/etc/vector/conf.d/`.
3. Configures systemd to launch Vector with `--config-dir` + `--watch-config`.
4. Substitutes the central VictoriaLogs endpoint URL into the sink template.

**Why systemd binary instead of containers on the edge:** Vector is a single ~30 MB Rust binary. Skipping Docker on client app servers eliminates daemon overhead, image pull bandwidth, and storage-driver complexity — the AIOps presence on each box is as close to zero-cost as possible.

### 1. Resource Efficiency
The `docker-compose.yml` enforces **strict memory and CPU limits per container** so the AIOps stack never starves the client's application server. Each service declares `deploy.resources.limits`. Vector on edge hosts is bounded by systemd `MemoryMax=` (set via override if needed).

Indicative budget (tune per environment):
| Component | Where | Memory Limit | CPU Limit |
|---|---|---|---|
| VictoriaLogs | central (container) | 1 GB | 1.0 |
| Streamlit + Agent | central (container) | 512 MB | 0.5 |
| Vector | each edge host (systemd) | 128–256 MB | 0.5 |

### 2. Scalability & High Availability
The central Compose file is **Docker Swarm compatible** (uses `deploy:`, named networks, external volumes). When the client's scale grows, the same file deploys to a Swarm cluster with `docker stack deploy` to enable automatic replication, rolling updates, and service-level failover — no rewrite required.

The edge tier scales **horizontally by host**: adding a new app server means running `vector/install.sh` on it. No central reconfiguration needed; VictoriaLogs accepts new `host` values automatically.

### 3. Effortless Upgrades
Central host — the stack mixes **built** images (streamlit, grafana, vmalert, vmagent, alertmanager) with **registry** images (victorialogs, victoriametrics, node-exporter), so a bare `docker compose pull` fails on the built ones. Correct sequence:
```bash
docker compose pull --ignore-buildable   # refresh registry images only
docker compose build --pull               # rebuild ALL custom images (base layers too)
docker compose up -d --remove-orphans     # Compose v2 recreates only changed services
```
Docker performs a **graceful rolling update** — Compose v2 recreates only the services whose image ID changed, so unchanged peers keep serving. Named volumes (VictoriaLogs/Metrics data, Grafana state) persist across upgrades.

> ⚠️ **Build ALL images, not just one.** Dashboards (grafana), alert rules (vmalert), the alertmanager template, and the vmagent scrape config are all *baked into their respective images*. A workflow that rebuilds only `streamlit` will silently fail to deploy changes to any of those. `docker compose build` with no service name builds every service that has a `build:` section — always use that form in automation.

Edge hosts: re-run `vector/install.sh` / `node-exporter/install.sh` (they re-fetch the latest binary and re-apply the latest templates). Vector's `--watch-config` reloads on .toml save without process restart.

### 3a. Image-version pinning rules (don't undo these)

Pinned versions as of 2026-06-24. Verify a tag actually exists on the registry (`docker manifest inspect`) before changing one — a phantom tag (e.g. the briefly-pinned `grafana-oss:13.1.0`, which never existed) breaks `build`/`pull`/`up` for that service.

| Image | Pin | Rule |
|---|---|---|
| `victoriametrics/victoria-logs` | `v1.51.0` | **Pin it — never `:latest`.** It stores data; a floating tag invites silent breaking upgrades. Its own version line (≠ victoria-metrics). |
| `victoriametrics/victoria-metrics` | `v1.146.0` | **Must match vmagent + vmalert exactly** — the three are designed to deploy as a version-aligned set. Bump all three together. |
| `victoriametrics/vmagent` | `v1.146.0` | aligned with victoria-metrics |
| `victoriametrics/vmalert` | `v1.146.0` | aligned with victoria-metrics (both vmalert instances) |
| `grafana/grafana-oss` | `13.0.2` | latest stable. Re-QA dashboards + `victoriametrics-logs-datasource` plugin on any major bump. |
| `prom/node-exporter` | `v1.11.1` | low-risk; metric names are stable |
| `prom/alertmanager` | `v0.33.0` | re-check `alertmanager.yml.tmpl` renders on a bump (entrypoint shim) |
| `python` (Streamlit image) | `3.13-slim` | **NEVER bump to 3.14** — breaks LangChain/Pydantic (3.14's annotation changes break Pydantic v2's model building). `3.13-slim` floats patch releases, which is correct. |

> "Use the latest tag" does NOT mean float on `:latest` or blindly take the newest major. Pin a specific verified version; keep the VM trio aligned; keep python on 3.13.

### 3b. CI/CD — auto-deploy on push to main
`.github/workflows/deploy.yml` SSHes into the central host on every push to `main` (minus a `paths-ignore` denylist of docs / edge-only scripts / the Dokploy compose variant) and runs the upgrade sequence above. Key facts:
- **Trigger model is deny-list, not allow-list** — a new directory is deployed-on automatically; you only add to `paths-ignore` the things you DON'T want to trigger a deploy.
- **Secrets** (`DEPLOY_HOST`, `DEPLOY_USER`, `DEPLOY_SSH_KEY`, `DEPLOY_SSH_PORT`) live in Actions → Secrets. **`DEPLOY_PATH` is a Variable** (Actions → Variables), not a secret — it's a path, not a credential. The script reads `vars.DEPLOY_PATH` and aborts loudly if unset.
- Step [6/6] runs `docker compose images` so the Actions log shows each service's image ID + CREATED time — the fastest way to confirm a redeploy actually rebuilt what you changed.
- Dokploy deployments do NOT use this workflow — Dokploy rebuilds on its own webhook. This workflow is for the native (`docker-compose.yml`) host only.

### Service Topology
- **Central host network (`aiops_net`):** internal-only bridge for Compose-managed containers. Services resolve each other by name (Streamlit → `http://victorialogs:9428`).
- **External exposure:** by default, both Streamlit (`127.0.0.1:8501`) and VictoriaLogs (`127.0.0.1:9428`) bind to loopback only. For multi-host deployments, change the VictoriaLogs publish address to a private interface IP or front it with a reverse proxy (see Security Constraint #3).
- **Edge → central traffic:** Vector POSTs JSON lines (gzip-compressed, disk-buffered) over HTTP to the VictoriaLogs URL configured at install time. Traffic should traverse a trusted private fabric (VLAN, WireGuard, Tailscale).
- **Read-only file access on edge:** Vector reads `/home/*/.pm2/logs/`, `/var/log/nginx/`, journald, etc. The systemd unit grants only read permissions; no write paths are needed.

### Operational Notes
- Central configuration lives in mounted files (`./stack.yaml`) and bind-mount volumes (`./victoriaLogs/data`), so config edits do not require image rebuilds. Edit `stack.yaml` → `docker compose restart streamlit`.
- Edge configuration lives in `/etc/vector/conf.d/` on each host. Hot-reloaded by Vector — no service restart needed for `.toml` edits.
- A separate `docker-compose.override.yml` (gitignored) is reserved for per-environment tweaks (dev vs prod).
- `deploy.resources.limits` is honored by both `docker compose` (v2+) and `docker stack deploy`, so the same file serves single-host and Swarm deployments without modification.

### Native vs Dokploy — Two Compose Files, Two Strategies

The repo ships **two Compose files** with deliberately different patterns. Mixing them up causes confusion, so the rules below are load-bearing.

| Concern | `docker-compose.yml` (native) | `docker-compose.dokploy.yml` |
|---|---|---|
| **Config files (grafana provisioning, vmalert rules, alertmanager.yml)** | Bind-mounted from `./` for fast iteration — edit + `docker compose restart`. | Baked into per-service images via `grafana/Dockerfile`, `vmalert/Dockerfile`, `alertmanager/Dockerfile`. Edit on branch → push → Dokploy rebuilds. |
| **Persistent data (VictoriaLogs, Grafana state, Alertmanager nflog)** | Bind-mount `./victoriaLogs/data` + named volumes. | Named Docker volumes **only**. Bind-mounts off repo paths get wiped on every Dokploy redeploy. |
| **App env vars (API keys, model names, agent knobs)** | `env_file: - .env` — developer maintains a local `.env`. | NO `env_file:`. List-style `environment:` with passthrough (`- VAR_NAME`, no value). Dokploy's **Environment tab** is the source of truth; passthrough yanks each named var from the compose-process env into the container. |
| **Alertmanager config (SMTP host, From, recipient emails, Telegram chat_ids)** | `alertmanager/alertmanager.yml.tmpl` is bind-mounted; entrypoint renders it using values from `.env`. | Same `.tmpl` is baked into the image; entrypoint renders it using values from the Dokploy Environment tab. |
| **Alertmanager secrets (Telegram bot token, SMTP password)** | `TELEGRAM_BOT_TOKEN` + `SMTP_PASSWORD` in `.env` (loaded via `env_file:`). Entrypoint writes them to `/etc/alertmanager/secrets/*` at start. | Same two env vars in the Dokploy Environment tab (marked **masked**). Same entrypoint code path. |

**Why no bind mounts on Dokploy:** Dokploy 0.27.x (and several earlier versions) doesn't honor compose-level bind mounts and doesn't expose a Mount Path field on its File Mount UI — meaning files in the repo CANNOT be overlaid into a container at runtime through the platform. The only reliable path is "bake config into the image at build time." Dokploy clones the repo and rebuilds on every deploy, so the bake step is free.

**Why env passthrough instead of `env_file:`:** Dokploy DOES write a `.env` file from the Environment tab in some versions, but it isn't guaranteed across versions and silently breaks deploys when absent. Listing each var explicitly in `environment:` with passthrough syntax (`- VAR_NAME`) is self-documenting, version-independent, and works whether the value comes from the Dokploy UI, the shell env, or is absent (in which case the container sees an empty string and fails loudly at first use).

**Why an entrypoint shim for Alertmanager:** Alertmanager doesn't expand env vars in its YAML config — neither secrets nor regular fields. So the same shim does **two jobs** at container start:
  1. Materialize secrets from `TELEGRAM_BOT_TOKEN` and `SMTP_PASSWORD` env vars into `/etc/alertmanager/secrets/*` (referenced by `*_file:` directives).
  2. Render `alertmanager.yml.tmpl` → `alertmanager.yml` by substituting `${VAR}` placeholders (SMTP host, From, recipient emails, Telegram chat IDs) with env values, applying sensible defaults for any unset vars (see `alertmanager/entrypoint.sh`).
Net effect: **nothing per-deployment is hardcoded in committed config** — the `.tmpl` is identical across clients, and per-client variation lives entirely in env (Dokploy Environment tab / native `.env`).

**When adding a new service or env var:** Mirror it in BOTH files. The Dokploy `environment:` list and `.env.example` must stay in lockstep — drift means the container quietly misses the variable in production. A future CI check that diffs `.env.example` against the Dokploy passthrough list is on the backlog.

**Env-var gotchas worth memorizing:**

- **Grafana admin credentials are first-start-only.** `GF_SECURITY_ADMIN_USER` and `GF_SECURITY_ADMIN_PASSWORD` (which we map from `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD`) are read ONLY when Grafana initializes its internal DB on the first container start. Subsequent env changes do nothing — the seeded user persists in the volume. To rotate the password: `docker exec -it -w /usr/share/grafana aiops-grafana grafana cli admin reset-admin-password '<new>'` — the `-w` flag is non-optional, without it the CLI fails with `Could not find config defaults` because Grafana's home path is `/usr/share/grafana` not the data volume. To change the username (or for any clean slate), wipe the `grafana_data` volume. Tell users this loudly when they hit "I can't log in even though I changed the env var."
- **Most other env vars in this stack ARE re-applied on every restart.** Streamlit/agent reads its env on every Python startup; Alertmanager's entrypoint shim re-renders `alertmanager.yml.tmpl` from env on every container start; vmalert's CLI flags are read each launch. So a `docker compose restart <service>` after editing `.env` (or the Dokploy Environment tab) works for everything except Grafana credentials.
- **Compose `.env` auto-load feeds BOTH list-style and map-style `environment:` blocks.** Empirically verified: `- VAR_NAME` (passthrough) and `VAR_NAME: ${VAR_NAME:-default}` (substitution) both pick up values from a `.env` file in the project directory, which is exactly how Dokploy hands env vars to compose. So either syntax is safe; pick map-syntax when you need a default or a renamed-key mapping, list-syntax when you just want to forward the var by the same name.

**Grafana dashboard conventions worth memorizing:**

- **Variable interpolations MUST be anchored.** LogsQL: `field:~"^(${var:pipe})$"`. PromQL: `field=~"^($var)$"`. Without `^(...)$` the operator is a SUBSTRING regex match — `app_name:~"-"` matches every value containing a hyphen, silently breaking the filter. See [`grafana/dashboards/README.md`](./grafana/dashboards/README.md) → Common gotchas for the full bestiary.
- **Text-box variables (e.g. `$search`) need empty-safe wrapping.** Use `_msg:~"(?i).*$search.*"` so empty input is a no-op (matches everything). Apply text-box filters ONLY to content-heavy panels (logs panel, top-messages table) — never to count/timeseries panels, where the filter distorts the trend.
- **Logs panels need an explicit line limit.** The datasource "Line limit" field is `maxLines` on the panel's query target in JSON (e.g. `"maxLines": 1000` on `host-investigator.json`'s *Live log stream* panel, id 8). It caps how many lines the browser renders (newest first for `queryType: instant`) and is independent of the time range. Set it in the JSON — a provisioned dashboard ignores UI edits unless `allowUiUpdates: true` — then rebuild grafana.
- **Provisioned dashboards aren't editable through the UI by default.** `allowUiUpdates: true` in `provisioning/dashboards/default.yml` lets you save UI edits, then re-export to git when ready. Otherwise the next provisioner sweep overwrites your work.
- **"Welcome to Grafana" is the default home dashboard, not a settings string.** To rebrand it, ship a dashboard (`grafana/dashboards/welcome.json`, uid `aiops-welcome`) and point Grafana at it with `GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH=/var/lib/grafana/dashboards/welcome.json`. Set in both compose files' grafana env.
- **White-label on Grafana 13 OSS = favicon + home page only. The logo is NOT overlay-able.** The login/nav logo and "Welcome to Grafana" text are compiled into Grafana's frontend JS bundle, so overlaying `public/img/grafana_icon.svg` is a silent no-op (that's why logo branding is Enterprise). What works: (1) **favicon** — `grafana/Dockerfile` COPYs `branding/fav32.png` + `apple-touch-icon.png` over `public/img/` (served via the `[[.FavIcon]]`/`[[.AppleTouchIcon]]` templates); (2) **home page** — `welcome.json` + `GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH`. Both compose files build the grafana image (native via `build:` + keeps provisioning/dashboards bind-mounts), so both get the favicon. PNGs are committed (rasterized from `branding/icon.svg` via `rsvg-convert`) so fresh clones/Dokploy need no rasterizer. **Deliberately NOT done:** login/nav logo (would need Enterprise or a brittle reverse-proxy DOM injection — we chose the supported, upgrade-safe path). Footer/login-background are Enterprise-only.

---

## 📁 Project Directory Structure (Target)

```
aiops-onpremise/
├── .env                          # API keys & config (NEVER commit this)
├── .env.example                  # Template without sensitive values
├── .gitignore
├── .claudeignore
├── README.md
├── stack.example.yaml            # ⭐ Deployment inventory — drives the prompt (baked into image)
├── requirements.txt              # Python deps for the Streamlit image
├── Dockerfile                    # Builds the Streamlit + agent image
├── .dockerignore
├── docker-compose.yml            # CENTRAL host — native deploy (bind mounts)
├── docker-compose.dokploy.yml    # CENTRAL host — Dokploy deploy (baked images)
├── docker-compose.override.yml   # (Optional, gitignored) per-env tweaks
│
├── .github/workflows/
│   └── deploy.yml                # CI/CD — SSH auto-deploy to native host on push to main
│
├── scripts/
│   ├── qa-check.sh               # End-to-end QA probe (6 layers, color output)
│   └── render-prometheus.py      # stack.yaml → vmagent/prometheus.yml edge targets
│
├── docs/
│   ├── qa-testing.md             # QA guide (pairs with scripts/qa-check.sh)
│   └── nginx/                    # Reverse-proxy vhosts (TLS) for streamlit + grafana
│       ├── streamlit.conf
│       ├── grafana.conf
│       └── README.md
│
├── vector/                       # EDGE host artifacts (deploy per server)
│   ├── install.sh                # Interactive systemd installer
│   └── conf.d/                   # Per-stack source+transform templates
│       ├── 00-output.toml.template   # Sink → central VictoriaLogs
│       ├── pm2-node.toml
│       ├── nginx.toml
│       ├── php-fpm.toml
│       ├── go-systemd.toml
│       ├── python-generic.toml
│       └── aiops-stack.toml      # CENTRAL host only — self-monitoring
│
├── node-exporter/                # EDGE host artifacts — host metrics exporter
│   └── install.sh                # Systemd installer (hardened unit, ProtectHome=read-only)
│
├── pm2-exporter/                 # EDGE host artifacts — PM2 process metrics
│   ├── install.sh                # systemd template timer per PM2 user; patches node_exporter textfile flag
│   └── pm2-metrics.sh            # pm2 jlist → per-user .prom + user label (textfile collector)
│
├── rustfs-probe/                 # EDGE host artifacts — S3 synthetic probe (RustFS)
│   ├── install.sh                # systemd template timer per endpoint; patches node_exporter textfile flag
│   ├── rustfs-probe.sh           # upload/download+checksum/list/cleanup via curl --aws-sigv4 → .prom
│   └── config.env.example        # per-endpoint env template (real file: /etc/rustfs-probe/<name>.env)
│
├── victoriaLogs/                 # CENTRAL log storage
│   └── data/                     # Persistent storage (bind-mount, gitignored)
│
├── victoriaMetrics/              # CENTRAL metrics storage
│   └── data/                     # Persistent storage (bind-mount, gitignored)
│
├── vmagent/                      # CENTRAL — scrape agent (Prom → VictoriaMetrics)
│   ├── Dockerfile                # Bakes prometheus.yml (Dokploy)
│   └── prometheus.yml            # central node_exporter + GENERATED edge targets
│
├── grafana/                      # CENTRAL — dashboards (built image, native + Dokploy)
│   ├── Dockerfile                # Bakes provisioning + dashboards + favicon
│   ├── branding/                 # ACME favicon: icon.svg (source) + fav32.png + apple-touch-icon.png
│   ├── provisioning/
│   │   ├── datasources/victorialogs.yml
│   │   ├── datasources/victoriametrics.yml
│   │   └── dashboards/default.yml
│   └── dashboards/
│       ├── welcome.json             # branded home page (GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH)
│       ├── aiops-overview.json
│       ├── host-investigator.json   # $host/$app/$level + $search textbox
│       ├── host-metrics.json        # CPU / mem / disk metrics
│       ├── pm2-processes.json       # PM2 status/cpu/mem/restarts/uptime
│       ├── rustfs-probe.json        # S3 probe status/latency/availability ($endpoint × $source)
│       └── README.md                # ⭐ query cookbook + gotchas table
│
├── vmalert/                      # CENTRAL — alert evaluators (two instances)
│   ├── Dockerfile                # Bakes rules into image (Dokploy)
│   └── rules/
│       ├── logs/aiops-rules.yml      # type: vlogs → VictoriaLogs
│       └── metrics/                  # type: prometheus → VictoriaMetrics
│           ├── host-metrics.yml
│           ├── pm2-process.yml
│           └── rustfs-probe.yml      # S3 probe failed/down/slow/stale
│
├── alertmanager/                 # CENTRAL — alert routing
│   ├── Dockerfile                # Bakes .yml.tmpl + entrypoint shim
│   ├── entrypoint.sh             # Renders .tmpl + materializes secrets from env
│   ├── alertmanager.yml.tmpl     # Template — ${SMTP_*}, ${ALERT_EMAIL_TO}, ${TELEGRAM_CHAT_ID}, ...
│   └── secrets/                  # (gitignored) legacy file-based secrets path — superseded by env vars
│
├── agent/
│   ├── agent.py                  # LangChain AgentExecutor setup
│   ├── memory.py                 # Conversation memory setup
│   ├── prompts/
│   │   ├── system_prompt.j2      # Jinja template (rendered from stack.yaml)
│   │   └── render.py             # YAML → Jinja → prompt string
│   └── tools/
│       ├── __init__.py
│       ├── query_logs.py         # Tool: query_victoriaLogs
│       ├── error_summary.py      # Tool: get_error_summary
│       ├── log_timeline.py       # Tool: get_log_timeline
│       └── correlate.py          # Tool: correlate_logs
│
├── ui/
│   └── app.py                    # Streamlit ChatOps UI
│
└── mcp/                          # (Priority 3 — Future)
    └── server.py                 # MCP Server for VictoriaLogs
```

---

## 🧠 LLM Agent System Prompt (Templated)

The system prompt is **not a static text file**. It is a Jinja template at
`agent/prompts/system_prompt.j2` that is rendered at agent startup from
`stack.yaml`. This way, the LLM always knows exactly which hosts, runtimes,
and services exist in the current deployment — without code changes.

**Pipeline:**
```
stack.yaml ──► render.py (load YAML)
                    │
                    ▼
       system_prompt.j2 (Jinja render)
                    │
                    ▼
         rendered prompt → LangChain agent
```

**Render-time variables exposed to the template:**
- `deployment_name` — from `stack.yaml:deployment_name`
- `hosts` — list of `{name, role, services: [...]}` from `stack.yaml:hosts`
- `source_types` — auto-computed set of all `services[].type` values across hosts

**What the rendered prompt always contains** (the template's fixed scaffolding, with the inventory filled in):
1. Identity statement and read-only declaration
2. Per-host inventory (host name, role, services, runtimes, apps/domains/units)
3. LogsQL query guidance referencing the actual `host` / `source_type` values that exist
4. Capabilities + hard constraints (read-only, no execution)
5. RCA response format (5 sections: Summary, Timeline, Root Cause, Evidence, Recommendations)

**Customization paths, in order of preference:**
1. **Edit `stack.yaml`** — the normal path. Add hosts/services/runtimes; the prompt updates automatically on next agent restart.
2. **Edit `system_prompt.j2`** — when you need to change the prompt's wording, structure, or add deployment-specific guidance that doesn't fit the inventory model.
3. **Add a new Jinja variable** — extend `render.py` to expose more fields from `stack.yaml`, then reference them in the template.

**Future:** Option B (plain editable prompt + README guidance) is on the backlog as an alternative for one-off deployments where the templating overhead isn't worth it.

---

## ⚡ Agent Thinking Guidelines (Brainstormer + Technician)

### When in Brainstorming Mode:
- Always weigh the resource trade-off (CPU/RAM) for every architectural decision
- Prioritize solutions that run on modest hardware (2–4 cores, 4–8 GB RAM)
- Constantly ask: "can this be replaced with something lighter?"
- Explore edge cases: what happens if log volume suddenly spikes 10×?

### When in Implementation Mode:
- Write production-ready code: include error handling, structured logging, and timeouts
- Vector configuration uses VRL (Vector Remap Language) — understand its syntax before writing transforms
- LogsQL is not SQL and not PromQL — always verify query syntax before suggesting it
- Streamlit has state management limitations — use `st.session_state` correctly and deliberately
- For Priority 2 subprocess: always handle SIGTERM and clean up child processes

### Guiding Questions (Always Relevant):
1. Is this solution resource-efficient for on-premise hardware?
2. Does this violate the Read-Only constraint in any way?
3. What is the fallback if this component fails?
4. Is any sensitive data being exposed?
5. What is the implementation time vs. value delivered?

---

## 🗓️ Status & Roadmap

| Phase | Component | Status |
|---|---|---|
| Phase 1 | Central `docker-compose.yml` (VictoriaLogs + Streamlit) with resource limits | ✅ Done |
| Phase 1 | Edge `vector/install.sh` + `conf.d/*.toml` templates (pm2, nginx, php-fpm, go-systemd, python) | ✅ Done |
| Phase 1 | VictoriaLogs schema validation (end-to-end ingest from edge) | ✅ Done |
| Phase 1 | `stack.yaml` + Jinja-templated system prompt (Option A) | ✅ Done |
| Phase 2 | LangChain tools for VictoriaLogs | ✅ Done |
| Phase 2 | Streamlit ChatOps UI (basic) | ✅ Done |
| Phase 2 | Groq / Gemini API integration (Priority 1) | ✅ Done |
| Phase 2 | Validate rolling-upgrade flow (build-all + `up -d`) | ✅ Done |
| Phase 2 | Reverse-proxy + auth (Nginx vhosts in `docs/nginx/`) | ✅ Done |
| Phase 2 | Dashboards: Grafana + 3 provisioned dashboards (overview, host-investigator, host-metrics) | ✅ Done |
| Phase 2 | Alerting: vmalert (logs) + Alertmanager (email + Telegram) | ✅ Done |
| Phase 2 | Metrics: node_exporter + vmagent + VictoriaMetrics + vmalert-metrics (CPU/mem/disk/up) | ✅ Done |
| Phase 2 | Edge metrics rollout: `node-exporter/install.sh` + `scripts/render-prometheus.py` | ✅ Done |
| Phase 2 | PM2 process metrics: `pm2-exporter/` (textfile collector add-on) + alert rules | ✅ Done |
| Phase 2 | QA tooling: `scripts/qa-check.sh` + `docs/qa-testing.md` | ✅ Done |
| Phase 2 | CI/CD: `.github/workflows/deploy.yml` (SSH auto-deploy to native host) | ✅ Done |
| Phase 2 | S3 synthetic probe: `rustfs-probe/` (upload/download/list canary, textfile add-on) + alert rules + dashboard | ✅ Done |
| Phase 3 | Subprocess wrapper CLI Agent (Priority 2) | 🔲 Future |
| Phase 3 | Docker Swarm compatibility test (`docker stack deploy`) | 🔲 Future |
| Phase 3 | Auto-generate Vector configs per host from `stack.yaml` (counterpart to render-prometheus.py) | 🔲 Future |
| Phase 3 | cAdvisor for container-level metrics (complements node_exporter) | 🔲 Future |
| Phase 3 | Plain editable prompt + README (Option B) as alternative to Jinja | 🔲 Future |
| Phase 4 | MCP Server for VictoriaLogs (Priority 3) | 🔲 Future |

---

*This document must be updated whenever a new architectural decision is made or the stack changes.*
*Last updated: 2026-07-14 — RustFS S3 synthetic probe (`rustfs-probe/` textfile-collector add-on, template timer per endpoint, `curl --aws-sigv4`): upload/download+checksum/list/cleanup canary against e.g. assets.example.com; alert rules (`rustfs-probe.yml` → critical Telegram) + `rustfs-probe.json` dashboard. Runs on S3-consumer hosts to measure the real network vantage.*
*Prior (2026-06-24) — PM2 process metrics (`pm2-exporter/` textfile-collector add-on, multi-user template units) + dashboard; branded Grafana home dashboard (`welcome.json`); pinned all image tags to verified latest stable (see "Image-version pinning rules"): victoria-logs v1.51.0, VM trio v1.146.0, grafana 13.0.2, node-exporter v1.11.1, alertmanager v0.33.0, python held at 3.13.*
*Prior (2026-05-22) — added metrics pipeline (node_exporter + vmagent + VictoriaMetrics + second vmalert), Grafana dashboards + Alertmanager (email/Telegram), QA script, Nginx reverse-proxy vhosts, and CI/CD auto-deploy workflow. Deployment note: automation must `docker compose build` ALL services (not just streamlit) — dashboards/rules/configs are baked into per-service images.*
