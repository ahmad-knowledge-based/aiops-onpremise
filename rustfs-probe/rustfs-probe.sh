#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# rustfs-probe.sh — synthetic S3 functionality probe for RustFS (or any
# S3-compatible endpoint), exported as Prometheus textfile metrics.
#
# Exercises the FULL client path (DNS → TLS → reverse proxy → RustFS) that
# real applications use, per run:
#   upload    PUT a 64 KiB random canary object
#   download  GET it back and verify the SHA-256 round-trip checksum
#   list      ListObjectsV2 on the canary prefix
#   cleanup   DELETE the canary object
#
# Results go to the node_exporter textfile-collector directory (same pattern
# as pm2-exporter): node_exporter serves them on its existing /metrics, the
# central vmagent scrapes them (no new target), vmalert-metrics alerts on
# them (vmalert/rules/metrics/rustfs-probe.yml) → Alertmanager → Telegram.
#
# MULTI-ENDPOINT: one systemd template instance per endpoint —
# rustfs-probe@<name>.timer reads /etc/rustfs-probe/<name>.env and writes
# rustfs-probe-<name>.prom. Each metric carries endpoint= + probe= labels;
# vmagent adds instance= (the probing host), so alerts distinguish "RustFS
# is down" from "only this host's path to it is broken".
#
# Requires: curl ≥ 7.75 (native --aws-sigv4 request signing), sha256sum.
# The canary write/delete is the ONLY mutation — use credentials scoped to
# a dedicated canary bucket (see rustfs-probe/config.env.example).
#
# Env (from EnvironmentFile, systemd reads it as root before User= drop):
#   PROBE_NAME     instance name (systemd passes %i; default "default")
#   S3_ENDPOINT    e.g. https://assets.example.com   (required)
#   S3_BUCKET      canary bucket name                      (required)
#   S3_ACCESS_KEY / S3_SECRET_KEY                          (required)
#   S3_REGION      SigV4 region string (default us-east-1)
#   CANARY_PREFIX  object key prefix   (default aiops-canary)
#   TEXTFILE_DIR   default /var/lib/node_exporter/textfile
#   PROBE_TIMEOUT  per-request curl --max-time seconds (default 15)
#
# Metrics (labels: endpoint, probe, check ∈ upload|download|list|cleanup):
#   rustfs_probe_success            1 = check passed, 0 = failed
#   rustfs_probe_duration_seconds   request wall time
#   rustfs_probe_http_code          HTTP status (000 = timeout/conn refused)
# ══════════════════════════════════════════════════════════════════════════
set -uo pipefail   # deliberately NOT -e: a failed check must still be reported

PROBE_NAME="${PROBE_NAME:-default}"
: "${S3_ENDPOINT:?S3_ENDPOINT is required (set it in /etc/rustfs-probe/${PROBE_NAME}.env)}"
: "${S3_BUCKET:?S3_BUCKET is required}"
: "${S3_ACCESS_KEY:?S3_ACCESS_KEY is required}"
: "${S3_SECRET_KEY:?S3_SECRET_KEY is required}"
S3_REGION="${S3_REGION:-us-east-1}"
CANARY_PREFIX="${CANARY_PREFIX:-aiops-canary}"
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-15}"

S3_ENDPOINT="${S3_ENDPOINT%/}"                       # tolerate trailing slash
OUT="$TEXTFILE_DIR/rustfs-probe-${PROBE_NAME}.prom"
# Fixed key per probe instance+host: overwritten every run, so a failing
# cleanup never accumulates objects in the bucket.
CANARY_KEY="${CANARY_PREFIX}/${PROBE_NAME}-$(hostname -s).bin"

TMPDIR_PROBE="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_PROBE"' EXIT

# Signed S3 request. Prints "<http_code> <seconds>". curl writes the -w
# format even on connection failure (code 000), so only normalize the
# output when it doesn't look like "NNN <float>" (e.g. curl died early).
s3req() {
    local method="$1" path="$2" outfile="${3:-/dev/null}" datafile="${4:-}"
    local extra=() out
    [[ -n "$datafile" ]] && extra=(--data-binary "@$datafile")
    out="$(curl -sS -o "$outfile" -w '%{http_code} %{time_total}' \
        --connect-timeout 5 --max-time "$PROBE_TIMEOUT" \
        --aws-sigv4 "aws:amz:${S3_REGION}:s3" \
        --user "${S3_ACCESS_KEY}:${S3_SECRET_KEY}" \
        -X "$method" "${extra[@]}" \
        "${S3_ENDPOINT}${path}" 2>/dev/null)" || true
    [[ "$out" =~ ^[0-9]{3}\ [0-9.]+$ ]] || out="000 0"
    printf '%s\n' "$out"
}

declare -A OK DUR CODE

record() {   # check http_code duration success(0|1)
    CODE[$1]="$2"; DUR[$1]="$3"; OK[$1]="$4"
}

# ── upload: PUT canary ─────────────────────────────────────────────────────
head -c 65536 /dev/urandom > "$TMPDIR_PROBE/up.bin"
UP_SHA="$(sha256sum "$TMPDIR_PROBE/up.bin" | cut -d' ' -f1)"
read -r code dur <<< "$(s3req PUT "/${S3_BUCKET}/${CANARY_KEY}" /dev/null "$TMPDIR_PROBE/up.bin")"
[[ "$code" == 200 ]] && up_ok=1 || up_ok=0
record upload "$code" "$dur" "$up_ok"

# ── download: GET canary + checksum round-trip ─────────────────────────────
if [[ "$up_ok" == 1 ]]; then
    read -r code dur <<< "$(s3req GET "/${S3_BUCKET}/${CANARY_KEY}" "$TMPDIR_PROBE/down.bin")"
    dl_ok=0
    if [[ "$code" == 200 ]]; then
        DOWN_SHA="$(sha256sum "$TMPDIR_PROBE/down.bin" | cut -d' ' -f1)"
        [[ "$DOWN_SHA" == "$UP_SHA" ]] && dl_ok=1
    fi
    record download "$code" "$dur" "$dl_ok"
else
    # Upload never landed — download is untestable, report it down rather
    # than omitting the series (a gap would read as "no data" in Grafana).
    record download "000" "0" 0
fi

# ── list: ListObjectsV2 on the canary prefix ───────────────────────────────
read -r code dur <<< "$(s3req GET "/${S3_BUCKET}?list-type=2&max-keys=1&prefix=${CANARY_PREFIX}/")"
[[ "$code" == 200 ]] && ls_ok=1 || ls_ok=0
record list "$code" "$dur" "$ls_ok"

# ── cleanup: DELETE canary ─────────────────────────────────────────────────
read -r code dur <<< "$(s3req DELETE "/${S3_BUCKET}/${CANARY_KEY}")"
# 204/200 = deleted; 404 = nothing to delete (upload failed) — still a
# working DELETE path, so only treat transport/5xx/auth errors as failure.
case "$code" in 204|200|404) del_ok=1 ;; *) del_ok=0 ;; esac
record cleanup "$code" "$dur" "$del_ok"

# ── emit Prometheus text format, atomically ────────────────────────────────
TMP="$(mktemp "${OUT}.XXXXXX")"
{
    echo "# HELP rustfs_probe_success Whether the S3 synthetic check passed (1) or failed (0)."
    echo "# TYPE rustfs_probe_success gauge"
    for c in upload download list cleanup; do
        echo "rustfs_probe_success{endpoint=\"${S3_ENDPOINT}\",probe=\"${PROBE_NAME}\",check=\"${c}\"} ${OK[$c]}"
    done
    echo "# HELP rustfs_probe_duration_seconds Wall time of the S3 synthetic check request."
    echo "# TYPE rustfs_probe_duration_seconds gauge"
    for c in upload download list cleanup; do
        echo "rustfs_probe_duration_seconds{endpoint=\"${S3_ENDPOINT}\",probe=\"${PROBE_NAME}\",check=\"${c}\"} ${DUR[$c]}"
    done
    echo "# HELP rustfs_probe_http_code HTTP status of the S3 synthetic check (0 = timeout/connection failure)."
    echo "# TYPE rustfs_probe_http_code gauge"
    for c in upload download list cleanup; do
        echo "rustfs_probe_http_code{endpoint=\"${S3_ENDPOINT}\",probe=\"${PROBE_NAME}\",check=\"${c}\"} ${CODE[$c]}"
    done
} > "$TMP"
chmod 0644 "$TMP"
mv -f "$TMP" "$OUT"

# Non-zero exit surfaces in journalctl for on-host debugging; the alerting
# path is the metrics themselves, not this exit code.
[[ "${OK[upload]}${OK[download]}${OK[list]}${OK[cleanup]}" == "1111" ]]
