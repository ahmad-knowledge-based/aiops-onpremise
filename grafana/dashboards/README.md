# Grafana dashboard cookbook

This directory holds dashboard JSON that Grafana auto-loads on every
restart (provisioned via `../provisioning/dashboards/default.yml`).
Anything you drop in here shows up under the **AIOps** folder.

This README is the **query reference** — the LogsQL patterns and Grafana
variable definitions used across our dashboards. Build your dashboards
in Grafana's UI using these queries (live results), then export the JSON
back into this directory and commit.

> **The one rule that bites everyone:** always wrap variable
> interpolations in `^(...)$` — `field:~"^(${var:pipe})$"` for LogsQL,
> `field=~"^($var)$"` for PromQL. Without anchoring, `~` is a substring
> match and your filters silently let everything through. See
> **[Common gotchas](#common-gotchas)** below.

---

## The data model (recap)

Every log line in VictoriaLogs carries this canonical schema (set by
Vector's `normalize_*` transforms). The dashboard queries below assume
these field names exist on every event:

| Field         | Type   | Example                       | Notes                                |
|---------------|--------|-------------------------------|--------------------------------------|
| `_time`       | time   | `2026-05-19T10:30:00Z`        | Reserved — VictoriaLogs primary axis |
| `_msg`        | string | raw log line                  | Reserved — primary message field     |
| `source_type` | string | `pm2 / nginx / php-fpm / ...` | Free-form per Vector template        |
| `app_name`    | string | `api-gateway`                 | Service / process name               |
| `domain`      | string | `api.example.com / -`         | Only meaningful for nginx            |
| `log_level`   | string | `INFO / WARN / ERROR / DEBUG` | Heuristically extracted by Vector    |
| `host`        | string | `app01`                       | Edge host name                       |
| `log_stream`  | string | `stdout / stderr / access`    | —                                    |

---

## LogsQL essentials for dashboards

The VictoriaLogs Grafana plugin maps Grafana's "query type" dropdown to
three LogsQL endpoints. Match the type to what you need:

| Plugin query type | When to use                                       | Returns                       |
|-------------------|---------------------------------------------------|-------------------------------|
| **Stats**         | Stat / Timeseries / Table panels — anything numeric | rows from `\| stats ...`     |
| **Range**         | Time series of log volume without `\| stats`      | bucketed counts on a timeline |
| **Instant**       | Logs panel — show actual log lines                | raw events                    |

Almost every numeric panel in this stack is a **Stats** query of the form:

```
<filter>            # narrow what to count
| stats by (...) <agg> as <metric>   # group + aggregate
| filter <metric>:>N                 # optional threshold
```

Filter examples worth memorizing:

```
log_level:ERROR                       # ERROR only
log_level:(ERROR OR WARN)             # ERROR or WARN
host:app01                            # one host
host:(app01 OR app02)                 # several hosts
source_type:nginx log_stream:access   # nginx access log only
_msg:~"(?i)fatal"                     # case-insensitive substring
_time:5m                              # last 5 minutes (relative)
```

Combine with AND (implicit between two terms):

```
_time:5m host:app01 log_level:ERROR
```

---

## Grafana variable definitions

Drop these in **Dashboard settings → Variables → New variable** (type:
"Query", datasource: VictoriaLogs). The plugin returns the grouping
column from `| stats by (...)` as the list of selectable values.

| Variable        | Type            | Query                                                       | Notes                                  |
|-----------------|-----------------|-------------------------------------------------------------|----------------------------------------|
| `$host`         | Query           | `_time:24h \| stats by (host) count()`                      | Multi-value + Include All recommended  |
| `$app`          | Query           | `host:$host \| stats by (app_name) count()`                 | Dependent on `$host`                   |
| `$source_type`  | Query           | `host:$host \| stats by (source_type) count()`              | Dependent on `$host`                   |
| `$domain`       | Query           | `source_type:nginx \| stats by (domain) count()`            | For HTTP dashboard                     |
| `$level`        | Custom          | `INFO,WARN,ERROR,DEBUG`                                     | Fixed list                             |
| `$component`    | Query           | `source_type:aiops-stack \| stats by (app_name) count()`    | For Stack Health dashboard             |
| `$search`       | Text box        | (no query — free-text input)                                | Empty = no-op. Use in `_msg:~"(?i).*$search.*"` |

Use them in panel queries with the `:pipe` formatter inside an
**anchored regex**:

```
host:~"^(${host:pipe})$" AND app_name:~"^(${app:pipe})$"
```

> ⚠️ **Always wrap variable interpolations in `^(...)$`.** The `~"..."`
> operator is a regex match, so `app_name:~"-"` is a SUBSTRING match
> against `app_name` — it matches `-` AND `frontend-loket` AND
> `checkout-api` (every name containing a hyphen). Anchoring with
> `^(...)$` forces exact match. For multi-select, `:pipe` joins values
> with `|`, so `app1|app2` becomes `^(app1|app2)$` — exact alternation,
> still fast.
>
> The same trap applies to Prometheus (`instance=~"$instance"`) — wrap
> with `^($instance)$` in PromQL too.
>
> "All" with `allValue: ".*"` becomes `^(.*)$` — still matches
> everything, so the anchor is harmless.

> 💡 **Text box variables** (e.g. `$search`) follow a different idiom
> because the input can be empty. Use the wrapping form
> `_msg:~"(?i).*$search.*"` so empty input is a no-op (`.*.*` matches
> everything) and non-empty input is a case-insensitive substring
> match. Apply text-box filters ONLY to content-heavy panels (logs
> tables, live tail) — never to count/timeseries panels, where the
> filter would distort the trend.

---

## Dashboard 1 — AIOps Overview (shipped: `aiops-overview.json`)

**Purpose:** fleet-wide pulse — "is anything on fire?" Read-only,
no variables, one screen.

| Panel              | Type        | Query                                                                |
|--------------------|-------------|----------------------------------------------------------------------|
| Errors (last 1h)   | Stat        | `_time:1h log_level:ERROR \| stats count() as errors`                |
| Total volume (1h)  | Stat        | `_time:1h \| stats count() as logs`                                  |
| Volume by source   | Time series | `* \| stats by (source_type) count() as logs`                        |
| Errors by app      | Time series | `log_level:ERROR \| stats by (app_name) count() as errors`           |
| Recent errors      | Logs        | `log_level:ERROR` (queryType: instant)                               |

---

## Dashboard 2 — Host Investigator (shipped: `host-investigator.json`)

**Purpose:** drill-down when one host looks unhealthy. Drives every
panel from `$host` + `$app` + `$level` variables, plus an optional
free-text `$search` that filters the **content-heavy** panels (Top
error messages + Live log stream).

| Panel                    | Type        | Search applied? | Query                                                                                                                                |
|--------------------------|-------------|----------------:|--------------------------------------------------------------------------------------------------------------------------------------|
| Total logs (in range)    | Stat        | —               | `host:~"^(${host:pipe})$" AND app_name:~"^(${app:pipe})$" \| stats count() as logs`                                                          |
| Error count              | Stat        | —               | `host:~"^(${host:pipe})$" AND app_name:~"^(${app:pipe})$" AND log_level:ERROR \| stats count() as errors`                                    |
| Warning count            | Stat        | —               | `host:~"^(${host:pipe})$" AND app_name:~"^(${app:pipe})$" AND log_level:WARN \| stats count() as warns`                                      |
| Heartbeat (last 5m)      | Stat        | —               | `_time:5m AND host:~"^(${host:pipe})$" \| stats count() as recent`  (0 → host silent → red threshold)                                    |
| Volume by source_type    | Time series | —               | `host:~"^(${host:pipe})$" AND app_name:~"^(${app:pipe})$" \| stats by (source_type) count() as logs`                                         |
| Error / Warn rate        | Time series | —               | `host:~"^(${host:pipe})$" AND app_name:~"^(${app:pipe})$" AND log_level:(ERROR OR WARN) \| stats by (log_level) count() as count`            |
| Top error messages       | Table       | ✅              | `host:~"^(${host:pipe})$" AND log_level:ERROR AND _msg:~"(?i).*$search.*" \| stats by (_msg) count() as occurrences \| sort by (occurrences) desc \| limit 20` |
| Live log stream          | Logs        | ✅              | `host:~"^(${host:pipe})$" AND app_name:~"^(${app:pipe})$" AND log_level:~"^(${level:pipe})$" AND _msg:~"(?i).*$search.*"` (queryType: instant) |

> 💡 **Why search is only on two panels:** count/timeseries panels measure
> volume — text-filtering them would distort the trend (sudden "drop" if
> you type a term that doesn't match much). Search lives on the
> content-heavy panels where filtering is the whole point.

---

## Dashboard 3 — HTTP Traffic (suggested — build in UI)

**Purpose:** nginx-tier visibility. Driven by `$domain`.

**Catch:** status codes / URLs aren't stored as their own fields — they
live in `_msg`. Use VictoriaLogs `extract` pipe to pull them out:

```
source_type:nginx log_stream:access AND domain:~"^(${domain:pipe})$"
| extract 'HTTP/[\d.]+" (?P<status>\d{3}) '
| stats by (status) count() as requests
```

Suggested panels:

| Panel                  | Type        | Query                                                                                                                                 |
|------------------------|-------------|---------------------------------------------------------------------------------------------------------------------------------------|
| Requests (range)       | Stat        | `source_type:nginx log_stream:access AND domain:~"^(${domain:pipe})$" \| stats count() as requests`                                       |
| 5xx count              | Stat        | `source_type:nginx log_stream:access AND domain:~"^(${domain:pipe})$" AND _msg:~" 5\\d{2} " \| stats count() as fivexx`                   |
| 4xx count              | Stat        | `source_type:nginx log_stream:access AND domain:~"^(${domain:pipe})$" AND _msg:~" 4\\d{2} " \| stats count() as fourxx`                   |
| Status code over time  | Time series | `source_type:nginx log_stream:access AND domain:~"^(${domain:pipe})$" \| extract 'HTTP/[\d.]+" (?P<status>\d{3}) ' \| stats by (status) count() as requests` |
| Top URLs               | Table       | `source_type:nginx log_stream:access AND domain:~"^(${domain:pipe})$" \| extract '"\w+ (?P<url>[^ ]+) HTTP' \| stats by (url) count() as hits \| sort by (hits) desc \| limit 25` |
| Nginx error log        | Logs        | `source_type:nginx log_stream:error AND domain:~"^(${domain:pipe})$"` (queryType: instant)                                                |

> 📝 The regex assumes nginx's default `combined` log format. Tune
> the `extract` patterns if your client uses a custom `log_format`.

---

## Dashboard 4 — Stack Health (suggested — build in UI)

**Purpose:** is the AIOps stack itself healthy? Uses logs from the
`aiops-stack` Vector template installed on the central host.

| Panel                            | Type        | Query                                                                                                                    |
|----------------------------------|-------------|--------------------------------------------------------------------------------------------------------------------------|
| AIOps container error count (1h) | Stat        | `_time:1h source_type:aiops-stack AND log_level:ERROR \| stats count() as errors`                                        |
| Errors by component              | Table       | `source_type:aiops-stack AND log_level:ERROR \| stats by (app_name) count() as errors \| sort by (errors) desc`          |
| Ingest rate by host              | Time series | `* \| stats by (host) count() as ingested`                                                                               |
| Alertmanager send failures       | Time series | `source_type:aiops-stack AND app_name:alertmanager AND _msg:~"(?i)(failed\|error)" \| stats count() as fails`            |
| Recent stack errors              | Logs        | `source_type:aiops-stack AND log_level:ERROR` (queryType: instant)                                                       |

---

## Dashboard 5 — Alert Triage (suggested — build in UI)

**Purpose:** dropped in from an alertmanager notification link.
The dashboard accepts `?var-alertname=...&var-host=...&from=...&to=...`
URL parameters, so panels render the context of the firing alert
without manual filtering.

Setup:

1. Variables `$alertname` (Custom, blank default) and `$host` (Query,
   same as global).
2. In alertmanager templates (if you customize them), include a link
   like `https://grafana.your-client.com/d/aiops-alert-triage?var-host={{ .Labels.host }}&from=now-30m&to=now`.

Panels (all narrow to `$host`):

| Panel                  | Type        | Query                                                                                                            |
|------------------------|-------------|------------------------------------------------------------------------------------------------------------------|
| Log volume in window   | Time series | `host:~"^(${host:pipe})$" \| stats by (log_level) count() as logs`                                                   |
| ERRORs in window       | Logs        | `host:~"^(${host:pipe})$" AND log_level:ERROR` (queryType: instant)                                                  |
| Top ERROR messages     | Table       | `host:~"^(${host:pipe})$" AND log_level:ERROR \| stats by (_msg) count() as occurrences \| sort by (occurrences) desc \| limit 10` |
| Per-source breakdown   | Stat (multi)| `host:~"^(${host:pipe})$" AND log_level:ERROR \| stats by (source_type) count() as errors`                           |

---

## Workflow: building / editing dashboards

1. **Build in UI.** Open Grafana, create a new dashboard, drop in
   panels using the queries above. You see results immediately — much
   faster than guessing JSON.
2. **Save inside Grafana.** UI saves are stored in the named volume
   (`grafana_data`) — they survive restarts but are NOT in git.
3. **Export to JSON.** Dashboard settings (gear icon) → JSON Model →
   copy entire JSON.
4. **Commit.** Paste into a new file in this directory, e.g.
   `grafana/dashboards/http-traffic.json`. Make sure the `"uid"`
   field is unique (e.g. `aiops-http-traffic`).
5. **Redeploy.**
   - Native: `docker compose restart grafana` — provisioner re-reads
     the dir within 30 s.
   - Dokploy: commit + push the JSON to your client branch — Dokploy
     rebuilds the grafana image with the file baked in.

> ⚠️ When a dashboard is provisioned from JSON, edits made through the
> UI are **not persisted** — the next provisioner sweep overwrites
> them. The fix is to enable `allowUiUpdates: true` in
> `provisioning/dashboards/default.yml` (already set), which lets you
> save UI edits, then re-export to git when you're happy.

---

## Dashboard 6 — PM2 Processes (shipped: `pm2-processes.json`)

**Datasource: VictoriaMetrics (Prometheus), not VictoriaLogs.** Source
metrics come from `pm2-exporter` via node_exporter's textfile collector.
Variables `$instance` (host) → `$user` (PM2 user) → `$app`, all anchored.

| Panel               | Type        | Query                                                                                                  |
|---------------------|-------------|--------------------------------------------------------------------------------------------------------|
| Processes online    | Stat        | `sum(pm2_up{instance=~"^($instance)$",user=~"^($user)$",app=~"^($app)$"})`                              |
| Processes DOWN      | Stat        | `sum(pm2_up{…} == bool 0)`  (red if ≥1)                                                                 |
| Restarts (last 1h)  | Stat        | `sum(increase(pm2_restarts_total{…}[1h]))`                                                              |
| Total processes     | Stat        | `count(pm2_up{…})`                                                                                      |
| Process status      | Table       | `pm2_up{…}` (instant) → value-map 1→UP(green)/0→DOWN(red)                                               |
| CPU % per process   | Time series | `pm2_cpu_percent{…}` legend `{{user}}/{{app}}`                                                          |
| Memory per process  | Time series | `pm2_memory_bytes{…}` (unit: bytes)                                                                     |
| Restart activity    | Time series | `increase(pm2_restarts_total{…}[5m])` (bars; sustained nonzero = crash loop)                            |
| Uptime per process  | Table       | `pm2_uptime_seconds{…}` (instant; unit: s → duration)                                                   |

> **Reminder (PromQL):** `pm2_up` is per-process; the `user` label is what
> keeps identically-named apps from different PM2 users distinct. Always
> anchor: `instance=~"^($instance)$"`, etc.

---

## Dashboard 7 — RustFS S3 Probe (shipped: `rustfs-probe.json`)

**Datasource: VictoriaMetrics (Prometheus).** Source metrics come from
`rustfs-probe/` (synthetic upload/download/list/cleanup canary) via
node_exporter's textfile collector. Variables `$endpoint` (the S3 URL
being probed) and `$source` (the host probing FROM — the `instance`
label), both anchored.

| Panel                        | Type        | Query                                                                                              |
|------------------------------|-------------|-----------------------------------------------------------------------------------------------------|
| Upload / Download / List / Delete | Stat   | `min(rustfs_probe_success{check="upload",endpoint=~"^($endpoint)$",instance=~"^($source)$"})` → value-map 1→OK(green)/0→FAIL(red) |
| Availability (24h)           | Stat        | `100 * avg(avg_over_time(rustfs_probe_success{…}[24h]))`                                              |
| Slowest check now            | Stat        | `max(rustfs_probe_duration_seconds{…})`                                                               |
| Check status over time       | Time series | `rustfs_probe_success{…}` (stepAfter, 0–1; dips = failed runs)                                        |
| Probe latency per check      | Time series | `rustfs_probe_duration_seconds{…}` legend `{{endpoint}} {{check}} (from {{instance}})`               |
| Current status table         | Table       | success + http_code + duration (3 instant queries → filterFieldsByName drops `__name__`/`Time` → merge → organize) |

> **Reading the table:** HTTP code `0` = timeout/connection refused;
> download FAIL with HTTP `200` = checksum mismatch (data corruption).
> The `min()` on the stat tiles makes them show FAIL if ANY selected
> endpoint × source combination fails — deliberate "worst case wins".

> **Multi-frame table joins:** Grafana's `merge` transform only merges
> rows whose non-value fields ALL match — `__name__` differs per metric,
> so drop it (`filterFieldsByName`) BEFORE `merge`, or you get 3 rows per
> combo instead of 1. (`joinByField` is no alternative: it joins on a
> single field only.)

---

## Common gotchas

Bugs that have actually happened in this project. Read this section once
when you're stuck.

| Symptom                                                              | Cause                                                                                                                                                                  | Fix                                                                                                                          |
|----------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------|
| Selecting one value in a multi-select dropdown filters NOTHING out (panels show everything) | `field:~"${var:pipe}"` is a substring regex match. `"-"` matches every value containing `-` (most app names). | Wrap with `^(...)$`: `field:~"^(${var:pipe})$"`. Same fix on the Prometheus side: `instance=~"^($instance)$"`.                |
| Variable dropdown shows raw `<addr>:<port>` instead of friendly host names | Prometheus defaults `instance = __address__`. We set a `host:` label but never told Prom to use it.                                                                | Add `relabel_configs: [{source_labels: [host], target_label: instance, action: replace}]` to the scrape job. Existing stale series still appear until VM retention expires — wipe `victoriaMetrics/data` for an immediate clean dropdown. |
| "VictoriaLogs return 400: missing 'field' query arg"                | Variable query was a plain LogsQL string. The plugin's variable mode expects a structured query object with `type: fieldValue` + `field`.                              | Open the variable in the UI, switch Query Type to "Field values", set `field` to the field name. Re-export the JSON.          |
| Live log panel hangs after 30 s with "context canceled"             | Datasource `timeout` setting is too low for the Live tail streaming endpoint.                                                                                          | Bump `timeout: 30` → `timeout: 3600` in `grafana/provisioning/datasources/victorialogs.yml`. Tail keeps streaming cleanly.    |
| Panels show "No data" but VictoriaLogs has the logs                  | Most often: the panel's query type doesn't match the request (e.g., `range` instead of `stats`). Less often: time range doesn't cover ingested data.                  | Open the panel → Edit → set Query Type to `Stats` (for numeric panels) or `Instant`/`Range` (for logs). Re-export.            |
| Dashboard variable lists stale instance / app names                  | VictoriaLogs returns all values seen in the dashboard time range — old (now-removed) hosts still appear.                                                              | Constrain variable query to currently-active targets: `_time:5m \| stats by (host) count()` instead of `_time:24h`. Or wait for retention to roll over. |
| nginx `[warn]` lines bucketed as ERROR                               | `vector/conf.d/nginx.toml` used to hardcode `log_level=ERROR` for every error.log entry, ignoring nginx's own `[warn]`/`[error]`/etc. severity token.                  | Already fixed — current template parses the severity bracket via VRL regex. Pull the latest `nginx.toml` and Vector hot-reloads. |
| Text-box search returns "No data" the moment the box is cleared      | The interpolated query becomes `_msg:~""` — an invalid regex that VL rejects.                                                                                          | Always wrap textbox vars in `(?i).*$search.*` (or similar). When empty, that becomes `(?i).*.*` — valid regex matching everything. |

---

## Tips that save time

- **Set an explicit line limit on logs panels.** The VictoriaLogs "Line
  limit" field maps to `maxLines` on the query target in the panel JSON
  (e.g. `"maxLines": 1000` on the Host Investigator *Live log stream*
  panel). Without it the panel falls back to the plugin default; a fixed
  ceiling caps how many lines the browser renders (newest first for
  `queryType: instant`) and keeps the tab responsive on chatty hosts. It's
  independent of the dashboard time range — within the range you still get
  at most `maxLines` lines. Set it in the JSON (provisioned dashboards
  ignore UI edits unless `allowUiUpdates: true`), then rebuild grafana.
- **`includeAll` on `$host` and `$app`** dropdowns lets one dashboard
  serve both fleet-wide and per-host investigation. Pick "All" → see
  everything; pick a specific host → drill in.
- **Stack the `Heartbeat` stat panel** at the top-left of every
  per-host dashboard — value of 0 means "edge agent died" and is the
  fastest "is anyone home" signal.
- **`limit 20` on table queries** before counting/sorting keeps the
  panel responsive even on large windows.
- **Use Grafana annotations** to overlay alert firing times onto time
  series. Annotation query against Alertmanager API:
  `http://alertmanager:9093/api/v2/alerts` (only works if Grafana can
  reach Alertmanager — fine on the internal `aiops_net`).
- **Color thresholds matter.** Error stats should go green / yellow /
  red at thresholds matched to your alert rules (`HighAppErrorRate`
  fires at 50/5m → make the panel turn red at 50).
