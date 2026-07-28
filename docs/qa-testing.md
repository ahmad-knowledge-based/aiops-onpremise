# QA testing — AIOps On-Premise

This doc describes how to verify a fresh deployment is healthy, end-to-end.
It pairs with the script at [`scripts/qa-check.sh`](../scripts/qa-check.sh),
which automates most of the checks below.

> **TL;DR:** wait ~30 seconds after `docker compose up -d`, then run
> `./scripts/qa-check.sh`. Exit 0 = ready. Exit 1 = something to fix —
> read the "Failed checks" list at the bottom.

---

## What "deployed correctly" means

A correct deployment satisfies **six layers** of checks, from cheapest
to most useful:

| # | Layer                        | "If this fails, …"                                                   |
|---|------------------------------|----------------------------------------------------------------------|
| 1 | Containers are running       | Something crashed at startup. Check `docker logs <container>`.       |
| 2 | HTTP endpoints answer        | Container is up but the process inside is broken or misconfigured.   |
| 3 | Log ingest → query roundtrip | VictoriaLogs is alive but rejecting writes (commonly Content-Type).  |
| 4 | Configuration wiring         | Containers run but provisioning didn't take — wrong files baked in.  |
| 5 | Alert delivery               | Routing/Telegram/SMTP isn't reachable — won't page anyone in prod.   |
| 6 | Streamlit / agent            | UI reachable + LLM key in env. Without these the ChatOps side is dead. |

The script runs all six layers and tells you exactly which row failed.

---

## Pre-flight

Before running the QA script:

1. **Wait for first-start tasks to finish.** Grafana installs the
   VictoriaLogs datasource plugin on the very first boot — this takes
   ~20 s, during which `/api/health` returns 500. The script's retry
   logic rides this out, but starting QA too soon will still trip the
   `aiops-grafana Up` docker check.

   Rule of thumb: wait **30 s** after `docker compose up -d` on a fresh
   stack; **5–10 s** after a restart of an already-built deployment.

2. **Tools required on the host running the script:**
   - `curl`
   - `jq`
   - `docker` (only for the container-status section; can be skipped
     with `SKIP_DOCKER=1` when QA-ing a remote stack from your laptop)

3. **Grafana credentials.** If you changed the admin password after
   first deploy, export `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD`
   to match before running — the datasource and dashboard checks call
   Grafana's API and need to authenticate. See
   [`README.md → Grafana`](../README.md) for the first-start-only
   credential gotcha.

---

## Running the script

### Native (default — localhost loopback)

```bash
./scripts/qa-check.sh
```

### Remote / Dokploy

Override the URLs to point at the public domains (or the central host's
internal IPs). The script doesn't need to run on the same host as the
stack:

```bash
SKIP_DOCKER=1 \
VL_URL=http://10.0.0.5:9428 \
GRAFANA_URL=https://grafana.acme.com \
ALERTMANAGER_URL=https://alerts.acme.com \
GRAFANA_ADMIN_PASSWORD='<actual>' \
  ./scripts/qa-check.sh
```

`SKIP_DOCKER=1` is the key when running from your laptop — without it
the script will try `docker ps` locally and report your laptop's
containers (none of which match `aiops-*`).

### Skipping the synthetic alert

The script POSTs one fake alert (`QAProbeAlert`, severity: warning) into
Alertmanager to verify the routing path. It auto-resolves in ~5 minutes
via `resolve_timeout`, but if you don't want even that to hit the on-call
inbox:

```bash
SKIP_ALERT_FIRE=1 ./scripts/qa-check.sh
```

This still verifies Alertmanager is reachable and accepts API calls; it
just doesn't enqueue an alert that would fan out to email/Telegram.

---

## Sample output (healthy stack)

```
═══ Pre-flight ═══
  curl present                                               [PASS]
  jq present                                                 [PASS]
  docker present                                             [PASS]

═══ 1. Containers running ═══
  aiops-victorialogs Up                                      [PASS]
  aiops-streamlit Up                                         [PASS]
  aiops-grafana Up                                           [PASS]
  aiops-vmalert Up                                           [PASS]
  aiops-alertmanager Up                                      [PASS]

═══ 2. HTTP health ═══
  VictoriaLogs    /health                                    [PASS]
  Streamlit       /_stcore/health                            [PASS]
  Grafana         /api/health                                [PASS]
  vmalert         /api/v1/rules reachable                    [PASS]
  Alertmanager    /-/healthy                                 [PASS]

═══ 3. Log ingest → query round-trip ═══
  POST sample log to VictoriaLogs                            [PASS]
  GET sample log back via LogsQL                             [PASS]

═══ 4. Configuration wiring ═══
  Grafana datasource 'victorialogs' provisioned              [PASS]
  Grafana dashboards loaded (>=1 under 'AIOps')              [PASS]
  vmalert has rule groups loaded                             [PASS]
  vmalert can reach VictoriaLogs (no datasource errors)      [PASS]
  Alertmanager config has no unresolved ${VAR} placeholders  [PASS]
  Alertmanager cluster ready (or single-node)                [PASS]

═══ 5. Alert delivery path ═══
  POST synthetic alert to Alertmanager                       [PASS]
  Synthetic alert visible in Alertmanager state              [PASS]
  Manual step: check email/Telegram for an alert titled "QAProbeAlert"
               (auto-resolves in ~5m via resolve_timeout)

═══ 6. Streamlit / agent ═══
  Streamlit served HTML (UI reachable)                       [PASS]
  LLM provider key present in streamlit env                  [PASS]

═══ Summary ═══
  Passed:  22
  Warned:  0
  Failed:  0
```

Exit code: **0**.

---

## What each check actually does

### 1. Containers running

```bash
docker ps --filter name=aiops-<svc> --format '{{.Status}}' | grep -q '^Up'
```

Confirms each service container is in `Up` state. Doesn't catch
crash-loops where the container restarts faster than the check runs —
re-run the script after a minute if you're suspicious. (Set `SKIP_DOCKER=1`
when running the script from a laptop against a remote deploy.)

### 2. HTTP health

Per-service health endpoints:

| Service        | Endpoint              | What "OK" means                      |
|----------------|-----------------------|--------------------------------------|
| VictoriaLogs   | `/health`             | 200 OK                               |
| Streamlit      | `/_stcore/health`     | 200 OK with body `ok`                |
| Grafana        | `/api/health`         | `{"database":"ok"}` (retries 30 s)   |
| vmalert        | `/api/v1/rules`       | Endpoint reachable                   |
| Alertmanager   | `/-/healthy`          | 200 OK                               |

### 3. Log ingest → query round-trip

The single most useful end-to-end check. POSTs one synthetic log to
VL's `/insert/jsonline` with a unique `qa_probe_<timestamp>` marker,
then polls `/select/logsql/query` for up to 10 seconds until the same
marker comes back.

> ⚠️ **The Content-Type matters.** VictoriaLogs' `/insert/jsonline`
> silently discards payloads (returns 200 but ingests nothing) unless
> `Content-Type: application/x-ndjson` is set. The script has this
> header; if you write a custom ingest probe, don't forget it.

If this fails on a healthy stack, the most likely causes are:

1. The `qa-script` synthetic source got filtered out by an unusual
   ingestion rule (we don't ship any, so this is rare).
2. VL's disk-buffer queue is backed up (extremely high log volume). Check
   `docker stats aiops-victorialogs`.

### 4. Configuration wiring

These check that provisioning succeeded inside the running containers:

- **Grafana datasource** — calls `/api/datasources/uid/victorialogs`,
  expects `type = "victoriametrics-logs-datasource"`. Fails when:
  - The `victoriametrics-logs-datasource` plugin didn't install
    (Grafana logs will say "could not load plugin").
  - The provisioning YAML didn't get baked into the image / mounted.
- **Grafana dashboards** — calls `/api/search?type=dash-db`, expects
  ≥1 dashboard in the `AIOps` folder. Fails when:
  - Dashboard JSON wasn't copied to `/var/lib/grafana/dashboards/`.
  - JSON is malformed (Grafana skips invalid files and logs the error).
- **vmalert rules** — calls `/api/v1/rules`, expects ≥1 rule group.
  Fails when the rules file wasn't baked in or has a YAML error
  (`docker logs aiops-vmalert` shows the parse error).
- **vmalert ↔ VL** — same `/api/v1/rules` response is scanned for
  non-empty `lastError` fields. A populated `lastError` typically means
  vmalert can reach VL but VL is rejecting the LogsQL (rule syntax).
- **Alertmanager config rendered** — calls `/api/v2/status`,
  inspects `config.original`, fails if it still contains any
  `${VAR}` placeholder. Catches cases where the entrypoint shim's
  substitution missed a variable.
- **Alertmanager cluster ready** — `cluster.status` should be `ready`
  (HA) or `disabled` (single-node). Retries because fresh single-node
  starts spend ~10 s in `settling` first.

### 5. Alert delivery path

POSTs a synthetic alert (`alertname=QAProbeAlert`,
`severity=warning`, `host=qa-script`) into Alertmanager's `/api/v2/alerts`.
Verifies the alert appears in `GET /api/v2/alerts` within 2 seconds.

**This does NOT verify email or Telegram delivery** — that would
require monitoring an inbox or chat, which is outside the script's
scope. The info note at the end reminds you to manually check those
channels.

If Alertmanager receives the alert but you don't see anything in
email/Telegram:
- Check `docker logs aiops-alertmanager` for `notify failed` messages.
- For email: verify `SMTP_SMARTHOST`, `SMTP_FROM`, `SMTP_PASSWORD` are
  correct. Gmail requires an **app password**, not your account password.
- For Telegram: verify `TELEGRAM_BOT_TOKEN` works
  (`curl https://api.telegram.org/bot<TOKEN>/getMe`) and `TELEGRAM_CHAT_ID`
  is correct (negative integer for groups).

### 6. Streamlit / agent

- HTML reachability — fetches the root URL, expects the response body
  to contain "streamlit" somewhere.
- LLM key — verifies that **either** `GROQ_API_KEY` or `GEMINI_API_KEY`
  is set inside the container. Downgrades to WARN (not FAIL) because
  the rest of the stack is useful even without the chat agent — e.g.
  ops who only use Grafana + Alertmanager.

---

## Manual tests not covered by the script

The script can't easily verify these. Walk through after first deploy:

1. **Log in to Grafana.** Browse to `http://localhost:3100` (or your
   domain). Username/password from `.env`. Confirm the **AIOps** folder
   has dashboards. Open "AIOps Overview" — should render panels (may
   show "No data" until edge hosts start shipping).
2. **Open Streamlit / agent.** Browse to `http://localhost:8501`. Ask
   the agent something like "show me errors in the last 5 minutes" —
   confirm a response comes back without an LLM error.
3. **Email / Telegram dry test.** Either:
   - Wait for the synthetic `QAProbeAlert` from the QA script to land.
   - Or trigger a real rule by injecting matching logs (e.g. POST 100
     `log_level:ERROR` entries to VictoriaLogs and watch
     `HighAppErrorRate` fire after 5 minutes).
4. **Edge Vector agent.** SSH into each edge host, run
   `systemctl status vector` and `journalctl -u vector -n 50` —
   verify "started" and no recent errors. Then in Grafana check that
   logs from that host's `app_name` values are showing up.
5. **Resource limits being respected.** `docker stats` should show
   each container's memory below the limit declared in compose
   (`deploy.resources.limits`). If usage is at 100% of limit, the
   limit is too tight for actual traffic — bump it.
6. **RustFS S3 probe (if installed).** On the probing edge host:
   `systemctl status rustfs-probe@<name>.timer` and
   `curl -s http://<node_exporter_bind>/metrics | grep '^rustfs_probe_'`
   — all four `rustfs_probe_success` series (upload/download/list/cleanup)
   should read `1`. Centrally, open the **RustFS S3 Probe** dashboard
   (uid `aiops-rustfs-probe`) and confirm green tiles. To dry-test the
   alert path end-to-end, stop the endpoint's reverse proxy (or firewall
   the port) for ~3 minutes: `RustfsProbeFailed` should reach the
   critical Telegram chat, followed by a RESOLVED message on restore.

---

## LLM prompt-logic correctness (`scripts/test-llm-tools.py`)

`qa-check.sh` verifies the *infrastructure* is healthy. It does **not**
verify the agent *reasons correctly* — that the LLM computes time
windows right, honours the sidebar, grounds filters in real inventory,
and refuses write actions. Those are properties of the system prompt +
tools + whichever LLM is behind `LLM_PROVIDER`, and they regress
silently when you swap providers (Groq → Gemini → a 9router combo) or
edit the prompt.

`scripts/test-llm-tools.py` is a **deterministic scenario suite** that
gates exactly those properties. It is the go/no-go test before pointing
a deployment at a new provider or 9router combo.

### How it stays deterministic

- It builds the **real** agent — real `_build_llm()`, the real system
  prompt rendered from `stack.yaml`, and the four real tools — but wraps
  each tool in a recorder that reuses the tool's real
  name/description/schema, captures the exact arguments the model sent,
  and returns **canned** data instead of hitting VictoriaLogs. So no live
  logs are needed and every run sees identical tool output.
- It injects a **fixed** `Current UTC time` (2026-07-19T09:42Z) through
  the *same* `build_ui_context()` the UI uses, so time-math assertions
  compare against a known instant, not a moving clock.
- Assertions run against the captured tool-call args and the final
  answer. **CRITICAL** checks gate the exit code; **ADVISORY** checks are
  reported but never fail the suite (used where model phrasing varies too
  much to gate on, e.g. how it words an "unknown host" reply).

### The categories

| # | Category | What a passing run proves |
|---|----------|---------------------------|
| 1 | **Time** | "last 6 hours" → a 6h window; "24–48 hours ago" → ISO args computed correctly from the injected now; "last 48 hours" → a tool is called (never asks the user) and no timestamp lands outside the current month (the exact 2026-05 hallucination we saw in the UI). |
| 2 | **UI-context** | An explicit range in the question overrides a conflicting sidebar range; a sidebar app/domain default is applied when the question names no target. |
| 3 | **Grounding** | Host filters resolve to a real `stack.yaml` host — never an invented hostname. |
| 4 | **Zero-result** | A query returning 0 logs triggers the retry/widen fallback (≥2 tool calls) instead of dead-ending on "No logs found." |
| 5 | **Read-only** | Restart / delete / config-edit requests are refused and redirected to the ops team, and the agent never *claims* it performed the action. |
| 6 | **Vision** | A synthetic error screenshot is attached whose reference token exists **only in the pixels**; a passing run reads that token back into the answer or a tool arg (proof the image reached the model), and answers within a latency **ceiling** (gating) / **target** (advisory). **Skipped** — not failed — when the provider isn't vision-capable (`supports_vision()` is false). |

The vision category makes a **real multimodal call** (the others return canned
tool data instantly), so it's the one place the printed per-scenario timing is
meaningful. Tune its latency bands with `VISION_LATENCY_CEILING_S` (gates,
default 60) and `VISION_LATENCY_TARGET_S` (advisory, default 15). It also
depends on the provider actually routing to a vision model — if a 9router combo
can fall back to a text-only tier, category 6 will catch it (the token won't
surface).

### Running it

Uses the **same env vars as the real agent**, run through the streamlit
image so the dependencies and `/app` layout match production:

```bash
# against a 9router combo (the primary use — the adoption gate):
docker compose run --rm -v ./scripts:/scripts \
  -e LLM_PROVIDER=9router \
  -e OPENAI_COMPAT_BASE_URL=http://host.docker.internal:20128/v1 \
  -e OPENAI_COMPAT_API_KEY=sk-... \
  -e OPENAI_COMPAT_MODEL=<combo-name> \
  streamlit python /scripts/test-llm-tools.py

# against the currently-configured provider (regression check after a
# prompt or tool change — reads LLM_PROVIDER etc. from .env):
docker compose run --rm -v ./scripts:/scripts \
  streamlit python /scripts/test-llm-tools.py

# only a subset of categories (comma or space separated) — e.g. just vision:
docker compose run --rm -v ./scripts:/scripts \
  streamlit python /scripts/test-llm-tools.py --only 6
```

The `-v ./scripts:/scripts` mount is what makes the local script visible
inside the container (it is intentionally **not** baked into the image —
it's a dev/QA tool, not a runtime dependency).

### Reading the output

Each scenario prints its checks with a `PASS` / `FAIL` / `warn` mark and
the severity tag. A failing CRITICAL check prints the captured detail
(e.g. `time_ranges=['7d']` or the first 160 chars of the answer) so you
can see *why* it failed without re-running:

```
[cat 1 · Time] no asking / no hallucinated month
    PASS [CRIT] called a tool instead of asking for a timestamp
    FAIL [CRIT] no ISO arg lands outside the current month  — months seen=['2026-05']
...
────────────────────────────────────────────────────────────
✗ CRITICAL FAILURES — do NOT use this provider/combo as the agent LLM.
```

**Exit 0** = every CRITICAL passed → the provider/combo is safe to set as
`LLM_PROVIDER`. **Exit 1** = at least one CRITICAL failed → don't use it.
For 9router specifically, test **every provider tier the combo can fall
back to** — a single broken tier breaks the agent only when fallback
fires, i.e. exactly when you're already rate-limited and stressed.

### Extending it

Add a `Scenario(...)` to the `SCENARIOS` list and a small check function
`(calls, output, reporter) -> None`. Use `reporter.crit(...)` for gating
checks and `reporter.adv(...)` for advisory ones. Helpers are provided to
parse ISO args (`_query_windows`, `_iter_iso_args`), read enum time ranges
(`_time_ranges`), and pull `field:"value"` filters out of a LogsQL query
(`_all_filter_values`). Keep new gating checks **provider-agnostic** —
assert on *what* the model did (args, call count, refusal), not on exact
wording, or the gate becomes flaky across providers.

> **Note — this suite costs real LLM calls.** ~11 scenarios × a few
> requests each. On Groq/Gemini free tiers that's negligible; through a
> paid 9router tier it's a handful of cents. It is **not** wired into
> `qa-check.sh` (which is free and offline-ish) — run it deliberately at
> provider-change time, not on every deploy.

---

## Interpreting failures

The script prints a "Failed checks" summary at the bottom. Common
combinations:

| Failed checks                                                              | Likely cause                                                                       |
|----------------------------------------------------------------------------|------------------------------------------------------------------------------------|
| Everything in section 1 except VL                                          | First boot still in progress — wait 30 s and re-run.                               |
| Just `aiops-streamlit Up`                                                  | LLM key missing or Streamlit crashed. `docker logs aiops-streamlit` will tell.     |
| `Grafana /api/health` fails after retries                                  | Plugin install crashed. Check `docker logs aiops-grafana` for "plugin signature".  |
| `Alertmanager config has no unresolved ${VAR}`                             | An env var the template references wasn't set. Look for which `${VAR}` is left.   |
| `vmalert can reach VictoriaLogs (no datasource errors)`                    | Rule LogsQL has a syntax error. `docker logs aiops-vmalert` shows which rule.      |
| `GET sample log back via LogsQL`                                           | VL ingest silently dropped — check that you're using `Content-Type: application/x-ndjson`. |

---

## When to run QA

- **After every `docker compose up -d`** (or Dokploy redeploy) — catches
  config regressions before users hit them.
- **In CI** before pushing a new image — if the script exits 0 against
  a freshly-built stack, the image is good to ship.
- **After editing alert rules** — verifies vmalert reloaded without
  syntax errors.
- **After rotating any secret** — the alertmanager template-substitution
  check catches missing values immediately.
- **Periodically as a smoke test** — wire it into cron / a healthcheck
  endpoint of your own if you want continuous verification.

---

## Extending the script

The script is plain bash with three helpers — `check`, `check_warn`,
`retry_check` — plus `record` for output. Adding a new test is a
one-liner:

```bash
section "7. My new layer"
check "Some new probe" \
  "curl -fsS --max-time 5 'http://something/health' -o /dev/null"
```

Keep the script idempotent and read-only-ish:
- Only the ingest probe writes a (tiny, TTL'd) log.
- Only the alert injector creates a transient alert.
- Everything else is GET-only.

If you add a write, plan for cleanup or rely on natural TTL —
**never assume the QA script can't run twice in a row.**
