#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════
# AIOps On-Premise — End-to-end QA probe.
#
# Verifies the central stack is up and wired correctly after a deploy.
# Safe to run repeatedly — only writes one synthetic log line (TTL'd by
# VictoriaLogs retention) and one synthetic alert (auto-resolves).
#
# Usage:
#   ./scripts/qa-check.sh                       # native, loopback URLs
#   GRAFANA_URL=https://grafana.acme.com \
#   GRAFANA_ADMIN_PASSWORD=xxx \
#     ./scripts/qa-check.sh                     # remote / Dokploy
#
# Env vars (all optional):
#   VL_URL                  default http://127.0.0.1:9428
#   STREAMLIT_URL           default http://127.0.0.1:8501
#   GRAFANA_URL             default http://127.0.0.1:3000
#   VMALERT_URL             default http://127.0.0.1:8880
#   ALERTMANAGER_URL        default http://127.0.0.1:9093
#   GRAFANA_ADMIN_USER      default admin
#   GRAFANA_ADMIN_PASSWORD  default admin
#   SKIP_DOCKER             set =1 to skip `docker ps` checks (remote host)
#   SKIP_ALERT_FIRE         set =1 to skip the synthetic alert injection
#
# Exit status: 0 if all checks pass, 1 if any FAIL (WARNs do not fail).
# ══════════════════════════════════════════════════════════════════════

set -uo pipefail

VL_URL=${VL_URL:-http://127.0.0.1:9428}
VM_URL=${VM_URL:-http://127.0.0.1:8428}
VMAGENT_URL=${VMAGENT_URL:-http://127.0.0.1:8429}
STREAMLIT_URL=${STREAMLIT_URL:-http://127.0.0.1:8501}
GRAFANA_URL=${GRAFANA_URL:-http://127.0.0.1:3100}
VMALERT_URL=${VMALERT_URL:-http://127.0.0.1:8880}
VMALERT_METRICS_URL=${VMALERT_METRICS_URL:-http://127.0.0.1:8881}
ALERTMANAGER_URL=${ALERTMANAGER_URL:-http://127.0.0.1:9093}
GRAFANA_ADMIN_USER=${GRAFANA_ADMIN_USER:-admin}
GRAFANA_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD:-admin}
SKIP_DOCKER=${SKIP_DOCKER:-0}
SKIP_ALERT_FIRE=${SKIP_ALERT_FIRE:-0}

# ── Output helpers ────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  c_red=$'\033[31m'; c_grn=$'\033[32m'; c_ylw=$'\033[33m'
  c_blu=$'\033[34m'; c_bold=$'\033[1m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
else
  c_red=''; c_grn=''; c_ylw=''; c_blu=''; c_bold=''; c_dim=''; c_off=''
fi

pass=0; warn=0; fail=0
fail_names=()

section() { printf '\n%s%s═══ %s ═══%s\n' "$c_bold" "$c_blu" "$1" "$c_off"; }

# Internal: record a result + render the row.
# $1 = name, $2 = pass|warn|fail, $3 = optional detail line
record() {
  local name=$1 status=$2 detail=${3:-}
  local label
  case $status in
    pass) label="${c_grn}PASS${c_off}"; ((pass++)) ;;
    warn) label="${c_ylw}WARN${c_off}"; ((warn++)) ;;
    fail) label="${c_red}FAIL${c_off}"; ((fail++)); fail_names+=("$name") ;;
  esac
  printf '  %-58s [%s]\n' "$name" "$label"
  [[ -n $detail ]] && printf '    %s%s%s\n' "$c_dim" "$detail" "$c_off"
}

# Run a check command. Captures stdout/stderr. PASS if exit 0, FAIL otherwise.
check() {
  local name=$1 cmd=$2
  local out exitcode
  out=$(eval "$cmd" 2>&1); exitcode=$?
  if [[ $exitcode -eq 0 ]]; then
    record "$name" pass
  else
    record "$name" fail "$(echo "$out" | head -2 | tr '\n' ' ')"
  fi
}

# Same as `check` but downgrades a failure to WARN.
check_warn() {
  local name=$1 cmd=$2
  local out exitcode
  out=$(eval "$cmd" 2>&1); exitcode=$?
  if [[ $exitcode -eq 0 ]]; then
    record "$name" pass
  else
    record "$name" warn "$(echo "$out" | head -2 | tr '\n' ' ')"
  fi
}

# Retry a check up to N times before declaring failure. Use for
# eventually-consistent things — Grafana plugin install on first boot,
# VictoriaLogs index propagation, vmalert first evaluation cycle.
retry_check() {
  local name=$1 cmd=$2 attempts=${3:-6} delay=${4:-2}
  local out exitcode i
  for ((i=1; i<=attempts; i++)); do
    out=$(eval "$cmd" 2>&1); exitcode=$?
    [[ $exitcode -eq 0 ]] && { record "$name" pass; return; }
    [[ $i -lt $attempts ]] && sleep "$delay"
  done
  record "$name" fail "after $attempts attempts: $(echo "$out" | head -2 | tr '\n' ' ')"
}

# Print an informational note that's NOT a pass/fail (no counter bump).
info_note() {
  printf '  %s%s%s\n' "$c_dim" "$1" "$c_off"
}

# ── Pre-flight ────────────────────────────────────────────────────────
section "Pre-flight"
for tool in curl jq; do
  if command -v "$tool" >/dev/null 2>&1; then
    record "$tool present" pass
  else
    record "$tool present" fail "install '$tool' to continue"
    exit 1
  fi
done
if [[ $SKIP_DOCKER == 0 ]]; then
  if command -v docker >/dev/null 2>&1; then
    record "docker present" pass
  else
    record "docker present" warn "skipping container checks (set SKIP_DOCKER=1 to silence)"
    SKIP_DOCKER=1
  fi
fi

# ── 1. Container status (only if docker available locally) ────────────
if [[ $SKIP_DOCKER == 0 ]]; then
  section "1. Containers running"
  for svc in victorialogs victoriametrics node-exporter streamlit grafana vmagent vmalert vmalert-metrics alertmanager; do
    check "aiops-$svc Up" \
      "docker ps --filter name=aiops-$svc --format '{{.Status}}' | grep -q '^Up'"
  done
fi

# ── 2. HTTP health endpoints ──────────────────────────────────────────
section "2. HTTP health"
check "VictoriaLogs    /health" \
  "curl -fsS --max-time 5 '$VL_URL/health' -o /dev/null"
check "Streamlit       /_stcore/health" \
  "curl -fsS --max-time 5 '$STREAMLIT_URL/_stcore/health' -o /dev/null"
# Grafana takes ~20s on first boot while installing the VictoriaLogs
# datasource plugin — retry to ride out that window.
retry_check "Grafana         /api/health" \
  "curl -fsS --max-time 5 '$GRAFANA_URL/api/health' | jq -e '.database==\"ok\"' >/dev/null" \
  15 2
check "VictoriaMetrics /health" \
  "curl -fsS --max-time 5 '$VM_URL/health' -o /dev/null"
check "vmagent         /-/healthy" \
  "curl -fsS --max-time 5 '$VMAGENT_URL/-/healthy' -o /dev/null"
check "vmalert (logs)  /api/v1/rules reachable" \
  "curl -fsS --max-time 5 '$VMALERT_URL/api/v1/rules' -o /dev/null"
check "vmalert (metrics) /api/v1/rules reachable" \
  "curl -fsS --max-time 5 '$VMALERT_METRICS_URL/api/v1/rules' -o /dev/null"
check "Alertmanager    /-/healthy" \
  "curl -fsS --max-time 5 '$ALERTMANAGER_URL/-/healthy' -o /dev/null"

# ── 3. Ingest + query round-trip ──────────────────────────────────────
section "3. Log ingest → query round-trip"
QA_ID="qa-$(date +%s)-$$"
ingest_payload=$(printf '{"_time":"%s","_msg":"qa_probe_%s","host":"qa-script","app_name":"qa-probe","source_type":"qa","log_level":"INFO"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$QA_ID")

# IMPORTANT: VL's /insert/jsonline silently discards payloads (returns
# 200 but ingests nothing) unless Content-Type: application/x-ndjson is
# set. Found out the hard way — keep this header.
check "POST sample log to VictoriaLogs" \
  "printf '%s\n' '$ingest_payload' | curl -fsS --max-time 5 -X POST -H 'Content-Type: application/x-ndjson' '$VL_URL/insert/jsonline?_stream_fields=host,source_type' --data-binary @- -o /dev/null"

# VL ingest is async — poll the query until the log appears (or give up).
retry_check "GET sample log back via LogsQL" \
  "curl -fsS --max-time 5 --data-urlencode 'query=qa_probe_$QA_ID' --data-urlencode 'limit=10' '$VL_URL/select/logsql/query' | grep -q 'qa_probe_$QA_ID'" \
  10 1

# ── 3b. Metrics scrape → query round-trip ─────────────────────────────
section "3b. Metrics scrape → query round-trip"

# vmagent's first scrape lands ~15s after start. Poll until at least one
# `up` series exists for the node job. This proves the WHOLE pipeline:
# node_exporter exposes /metrics, vmagent scrapes it, VictoriaMetrics
# stores it, and the PromQL query endpoint returns it.
retry_check "node_exporter scrape reached VictoriaMetrics" \
  "curl -fsS --max-time 5 --data-urlencode 'query=up{job=\"node\"}' '$VM_URL/api/v1/query' | jq -e '.data.result | length > 0' >/dev/null" \
  20 2

check "central node_exporter target is UP (up{}=1)" \
  "curl -fsS --max-time 5 --data-urlencode 'query=up{job=\"node\"}' '$VM_URL/api/v1/query' | jq -e '[.data.result[] | select(.value[1] == \"1\")] | length > 0' >/dev/null"

check "disk metrics present (node_filesystem_size_bytes)" \
  "curl -fsS --max-time 5 --data-urlencode 'query=node_filesystem_size_bytes{mountpoint=\"/\"}' '$VM_URL/api/v1/query' | jq -e '.data.result | length > 0' >/dev/null"

check "memory metrics present (node_memory_MemAvailable_bytes)" \
  "curl -fsS --max-time 5 --data-urlencode 'query=node_memory_MemAvailable_bytes' '$VM_URL/api/v1/query' | jq -e '.data.result | length > 0' >/dev/null"

# ── 4. Configuration wiring ───────────────────────────────────────────
section "4. Configuration wiring"

retry_check "Grafana datasource 'victorialogs' provisioned" \
  "curl -fsS --max-time 5 -u '$GRAFANA_ADMIN_USER:$GRAFANA_ADMIN_PASSWORD' '$GRAFANA_URL/api/datasources/uid/victorialogs' | jq -e '.type==\"victoriametrics-logs-datasource\"' >/dev/null" \
  10 2

retry_check "Grafana datasource 'victoriametrics' provisioned" \
  "curl -fsS --max-time 5 -u '$GRAFANA_ADMIN_USER:$GRAFANA_ADMIN_PASSWORD' '$GRAFANA_URL/api/datasources/uid/victoriametrics' | jq -e '.type==\"prometheus\"' >/dev/null" \
  10 2

retry_check "Grafana dashboards loaded (>=1 under 'AIOps')" \
  "curl -fsS --max-time 5 -u '$GRAFANA_ADMIN_USER:$GRAFANA_ADMIN_PASSWORD' '$GRAFANA_URL/api/search?type=dash-db' | jq -e '[.[] | select(.folderTitle==\"AIOps\")] | length > 0' >/dev/null" \
  10 2

check "vmalert (logs) has rule groups loaded" \
  "curl -fsS --max-time 5 '$VMALERT_URL/api/v1/rules' | jq -e '.data.groups | length > 0' >/dev/null"

check "vmalert (metrics) has rule groups loaded" \
  "curl -fsS --max-time 5 '$VMALERT_METRICS_URL/api/v1/rules' | jq -e '.data.groups | length > 0' >/dev/null"

check "vmalert (logs) can reach VictoriaLogs (no datasource errors)" \
  "! curl -fsS --max-time 5 '$VMALERT_URL/api/v1/rules' | jq -e '[.data.groups[].rules[] | select(.lastError != \"\" and .lastError != null)] | length > 0' >/dev/null"

check "vmalert (metrics) can reach VictoriaMetrics (no datasource errors)" \
  "! curl -fsS --max-time 5 '$VMALERT_METRICS_URL/api/v1/rules' | jq -e '[.data.groups[].rules[] | select(.lastError != \"\" and .lastError != null)] | length > 0' >/dev/null"

check "Alertmanager config has no unresolved \${VAR} placeholders" \
  "! curl -fsS --max-time 5 '$ALERTMANAGER_URL/api/v2/status' | jq -r '.config.original' | grep -q '\${[A-Z_]\\+}'"

# `settling` is the transient state during gossip handshake on a fresh
# single-node start; it transitions to `ready` within ~10s. We retry to
# avoid flapping on the boot window.
retry_check "Alertmanager cluster ready (or single-node)" \
  "curl -fsS --max-time 5 '$ALERTMANAGER_URL/api/v2/status' | jq -e '.cluster.status==\"ready\" or .cluster.status==\"disabled\"' >/dev/null" \
  10 2

# ── 5. Alert delivery path (best-effort) ──────────────────────────────
section "5. Alert delivery path"
if [[ $SKIP_ALERT_FIRE == 1 ]]; then
  record "alert injection (skipped)" warn "set SKIP_ALERT_FIRE=0 to enable"
else
  ALERT_NAME="QAProbeAlert"
  alert_payload=$(jq -cn --arg name "$ALERT_NAME" --arg qa "$QA_ID" '[{
    labels:      {alertname: $name, severity: "warning", host: "qa-script", qa_id: $qa},
    annotations: {summary: "QA probe — safe to ignore. Auto-resolves in 5 minutes."}
  }]')

  check "POST synthetic alert to Alertmanager" \
    "curl -fsS --max-time 5 -X POST -H 'Content-Type: application/json' -d '$alert_payload' '$ALERTMANAGER_URL/api/v2/alerts' -o /dev/null"

  sleep 2

  check "Synthetic alert visible in Alertmanager state" \
    "curl -fsS --max-time 5 '$ALERTMANAGER_URL/api/v2/alerts' | jq -e --arg q '$QA_ID' '[.[] | select(.labels.qa_id == \$q)] | length > 0' >/dev/null"

  # A "real" send check would require monitoring an inbox / Telegram chat
  # so we settle for "Alertmanager accepted it and is routing it" plus a
  # human-eye reminder to check the channel.
  info_note "Manual step: check email/Telegram for an alert titled \"$ALERT_NAME\""
  info_note "             (auto-resolves in ~5m via resolve_timeout)"
fi

# ── 6. Streamlit/agent liveness (best-effort) ─────────────────────────
section "6. Streamlit / agent"
check "Streamlit served HTML (UI reachable)" \
  "curl -fsS --max-time 5 '$STREAMLIT_URL/' | grep -qi 'streamlit'"

# Some deployments may not have set an LLM key yet; downgrade to WARN.
check_warn "LLM provider key present in streamlit env" \
  "[[ \$SKIP_DOCKER == 1 ]] || docker exec aiops-streamlit sh -c 'test -n \"\$GROQ_API_KEY\" -o -n \"\$GEMINI_API_KEY\"'"

# ── Summary ───────────────────────────────────────────────────────────
section "Summary"
printf '  %sPassed:%s  %d\n' "$c_grn" "$c_off" "$pass"
printf '  %sWarned:%s  %d\n' "$c_ylw" "$c_off" "$warn"
printf '  %sFailed:%s  %d\n' "$c_red" "$c_off" "$fail"

if [[ $fail -gt 0 ]]; then
  printf '\n  %sFailed checks:%s\n' "$c_red" "$c_off"
  for n in "${fail_names[@]}"; do
    printf '    • %s\n' "$n"
  done
  echo
  exit 1
fi

echo
exit 0
