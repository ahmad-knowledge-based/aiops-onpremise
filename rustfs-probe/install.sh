#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# AIOps rustfs-probe installer (edge host) — MULTI-ENDPOINT capable
#
# Installs a synthetic S3 probe (upload / download / list / cleanup) against
# a RustFS (or any S3-compatible) endpoint, exported via node_exporter's
# textfile collector — same pattern as pm2-exporter:
#
#   systemd timer  rustfs-probe@<name>.timer  (every 60s, User=rustfs-probe)
#     → rustfs-probe.sh → /var/lib/node_exporter/textfile/rustfs-probe-<name>.prom
#       → node_exporter serves it on its existing /metrics
#         → vmagent scrapes it (no new target) → VictoriaMetrics
#           → vmalert-metrics (rustfs-probe.yml) → Alertmanager → Telegram
#
# One timer instance per endpoint. Run this installer on the host whose
# NETWORK VANTAGE you want to measure (e.g. the app server that actually
# consumes the S3 domain), NOT necessarily on the RustFS host itself.
#
# PREREQUISITE: node_exporter already installed (node-exporter/install.sh).
# This script ensures node_exporter has --collector.textfile.directory,
# patching its unit if missing (idempotent — skips if present).
#
# SECURITY: the probe PUTs/DELETEs one small canary object per run. Use
# credentials scoped to a DEDICATED canary bucket. The env file holding
# them is root-only (0600); systemd reads it before dropping to the
# unprivileged rustfs-probe user.
#
# Usage:
#   sudo bash rustfs-probe/install.sh                          # prompts
#   sudo PROBE_NAME=assets S3_ENDPOINT=https://assets.example.com \
#        S3_BUCKET=aiops-canary S3_ACCESS_KEY=... S3_SECRET_KEY=... \
#        bash rustfs-probe/install.sh
# Add a second endpoint later: re-run with a different PROBE_NAME.
# ══════════════════════════════════════════════════════════════════════════
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Error: must run as root — try: sudo bash $0" >&2
    exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Tunables ──────────────────────────────────────────────────────────────
PROBE_NAME=${PROBE_NAME:-}                           # blank → prompt
S3_ENDPOINT=${S3_ENDPOINT:-}
S3_BUCKET=${S3_BUCKET:-}
S3_ACCESS_KEY=${S3_ACCESS_KEY:-}
S3_SECRET_KEY=${S3_SECRET_KEY:-}
S3_REGION=${S3_REGION:-us-east-1}
CANARY_PREFIX=${CANARY_PREFIX:-aiops-canary}
INTERVAL=${INTERVAL:-60}                             # probe cadence (s)
TEXTFILE_DIR=${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}
# Shared writers group for the textfile dir. Named pm2-metrics for
# compatibility with pm2-exporter, which chgrps the dir to this group
# unconditionally — using the same group means the two add-ons can be
# installed in either order without breaking each other's write access.
TEXTFILE_GROUP=${TEXTFILE_GROUP:-pm2-metrics}
PROBE_USER=rustfs-probe
NODE_EXPORTER_UNIT=/etc/systemd/system/node_exporter.service
INSTALL_BIN=/usr/local/bin/rustfs-probe.sh
SVC_TEMPLATE=/etc/systemd/system/rustfs-probe@.service
TIMER_TEMPLATE=/etc/systemd/system/rustfs-probe@.timer

# ── [1/6] Gather endpoint config ───────────────────────────────────────────
echo "[1/6] Probe endpoint configuration"
if [[ -z "$S3_ENDPOINT" ]]; then
    read -r -p "      S3 endpoint URL [https://assets.example.com]: " S3_ENDPOINT
    S3_ENDPOINT=${S3_ENDPOINT:-https://assets.example.com}
fi
S3_ENDPOINT=${S3_ENDPOINT%/}
if [[ -z "$PROBE_NAME" ]]; then
    # Default instance name: first DNS label of the endpoint host.
    default_name="$(sed -E 's|^[a-z]+://||; s|[:/].*$||; s|\..*$||' <<< "$S3_ENDPOINT")"
    read -r -p "      Probe instance name [$default_name]: " PROBE_NAME
    PROBE_NAME=${PROBE_NAME:-$default_name}
fi
if [[ ! "$PROBE_NAME" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "Error: PROBE_NAME must be alphanumeric/dash/underscore (it names systemd units and files)." >&2
    exit 1
fi
if [[ -z "$S3_BUCKET" ]]; then
    read -r -p "      Canary bucket name [aiops-canary]: " S3_BUCKET
    S3_BUCKET=${S3_BUCKET:-aiops-canary}
fi
if [[ -z "$S3_ACCESS_KEY" ]]; then
    read -r -p "      S3 access key (scoped to the canary bucket): " S3_ACCESS_KEY
fi
if [[ -z "$S3_SECRET_KEY" ]]; then
    read -r -s -p "      S3 secret key: " S3_SECRET_KEY; echo
fi
[[ -n "$S3_ACCESS_KEY" && -n "$S3_SECRET_KEY" ]] || {
    echo "Error: access + secret key are required." >&2; exit 1; }
echo "      ✓ probe '$PROBE_NAME' → $S3_ENDPOINT (bucket: $S3_BUCKET, every ${INTERVAL}s)"

# ── [2/6] Dependencies (curl ≥ 7.75 for --aws-sigv4, sha256sum) ────────────
echo
echo "[2/6] Checking dependencies..."
command -v sha256sum >/dev/null 2>&1 || { echo "Error: sha256sum not found (coreutils)." >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "Error: curl not found." >&2; exit 1; }
curl_ver="$(curl --version | head -1 | awk '{print $2}')"
if [[ "$(printf '%s\n' "7.75.0" "$curl_ver" | sort -V | head -1)" != "7.75.0" ]]; then
    echo "Error: curl $curl_ver is too old — --aws-sigv4 needs ≥ 7.75.0." >&2
    echo "       Upgrade curl (Debian 12+ / Ubuntu 22.04+ ship a new enough one)." >&2
    exit 1
fi
echo "      ✓ curl $curl_ver (--aws-sigv4 capable), sha256sum present"

# ── [3/6] Ensure node_exporter exposes the textfile collector ──────────────
echo
echo "[3/6] Ensuring node_exporter exposes the textfile collector..."
if [[ ! -f "$NODE_EXPORTER_UNIT" ]]; then
    echo "Error: $NODE_EXPORTER_UNIT not found. Install node_exporter first:" >&2
    echo "       sudo bash node-exporter/install.sh" >&2
    exit 1
fi

getent group "$TEXTFILE_GROUP" >/dev/null 2>&1 || groupadd --system "$TEXTFILE_GROUP"
mkdir -p "$TEXTFILE_DIR"
chgrp "$TEXTFILE_GROUP" "$TEXTFILE_DIR"
chmod 2775 "$TEXTFILE_DIR"

# Dedicated unprivileged user for the probe, member of the writers group.
id -u "$PROBE_USER" >/dev/null 2>&1 || \
    useradd --system --no-create-home --shell /usr/sbin/nologin \
            --gid "$TEXTFILE_GROUP" "$PROBE_USER"
usermod -aG "$TEXTFILE_GROUP" "$PROBE_USER"
echo "      ✓ $TEXTFILE_DIR group-writable ($TEXTFILE_GROUP); user $PROBE_USER ready"

if grep -q -- '--collector.textfile.directory' "$NODE_EXPORTER_UNIT"; then
    echo "      ✓ textfile flag already present in node_exporter unit"
else
    echo "      Flag missing — patching node_exporter unit (one-time)..."
    if grep -q -- '--web.listen-address' "$NODE_EXPORTER_UNIT"; then
        sed -i "\|--web.listen-address|a\\    --collector.textfile.directory=$TEXTFILE_DIR \\\\" "$NODE_EXPORTER_UNIT"
    else
        echo "Error: couldn't find --web.listen-address to anchor the patch." >&2
        echo "       Add manually to $NODE_EXPORTER_UNIT:" >&2
        echo "         --collector.textfile.directory=$TEXTFILE_DIR" >&2
        exit 1
    fi
    grep -q -- '--collector.textfile.directory' "$NODE_EXPORTER_UNIT" || {
        echo "Error: patch did not apply. Edit $NODE_EXPORTER_UNIT manually." >&2; exit 1; }
    systemctl daemon-reload
    systemctl restart node_exporter
    echo "      ✓ patched + restarted node_exporter (≈1s metrics gap)"
fi

# ── [4/6] Install probe script + per-endpoint env file ─────────────────────
echo
echo "[4/6] Installing probe to $INSTALL_BIN + env file..."
install -m 0755 "$REPO_DIR/rustfs-probe.sh" "$INSTALL_BIN"

mkdir -p /etc/rustfs-probe
envf="/etc/rustfs-probe/${PROBE_NAME}.env"
cat > "$envf" <<EOF
# rustfs-probe endpoint config — instance '${PROBE_NAME}'
# Read by systemd (as root) for rustfs-probe@${PROBE_NAME}.service.
# Contains S3 credentials: keep mode 0600, root-owned.
S3_ENDPOINT=${S3_ENDPOINT}
S3_BUCKET=${S3_BUCKET}
S3_ACCESS_KEY=${S3_ACCESS_KEY}
S3_SECRET_KEY=${S3_SECRET_KEY}
S3_REGION=${S3_REGION}
CANARY_PREFIX=${CANARY_PREFIX}
EOF
chown root:root "$envf"
chmod 0600 "$envf"
echo "      ✓ $INSTALL_BIN installed; credentials in $envf (0600 root)"

# ── [5/6] systemd TEMPLATE service + timer (one instance per endpoint) ─────
echo
echo "[5/6] Writing systemd template units (instance = endpoint name)..."

cat > "$SVC_TEMPLATE" <<EOF
[Unit]
Description=AIOps RustFS S3 synthetic probe (%i)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=$PROBE_USER
Group=$TEXTFILE_GROUP
Environment=TEXTFILE_DIR=$TEXTFILE_DIR
Environment=PROBE_NAME=%i
# Per-endpoint env file (endpoint URL, bucket, credentials). systemd reads
# it as root before dropping to User=, so 0600 root-only perms are correct.
EnvironmentFile=/etc/rustfs-probe/%i.env
ExecStart=$INSTALL_BIN
# Hardening — the probe only needs the network and the textfile dir.
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=$TEXTFILE_DIR
EOF

cat > "$TIMER_TEMPLATE" <<EOF
[Unit]
Description=Run AIOps RustFS S3 probe '%i' every ${INTERVAL}s

[Timer]
OnBootSec=45s
OnUnitActiveSec=${INTERVAL}s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
echo "      ✓ rustfs-probe@.service + rustfs-probe@.timer"

# ── [6/6] Enable the timer for this endpoint ───────────────────────────────
echo
echo "[6/6] Starting timer for '$PROBE_NAME'..."
systemctl daemon-reload
systemctl enable --now "rustfs-probe@${PROBE_NAME}.timer"
systemctl start "rustfs-probe@${PROBE_NAME}.service" || true   # immediate first run
sleep 2

echo
echo "── Verification"
f="$TEXTFILE_DIR/rustfs-probe-${PROBE_NAME}.prom"
if [[ -f "$f" ]]; then
    echo "      ✓ $f:"
    grep '^rustfs_probe_success' "$f" | sed 's/^/        /'
    if grep -q '} 0$' <(grep '^rustfs_probe_success' "$f"); then
        echo "      ⚠  one or more checks FAILED — inspect:"
        echo "         journalctl -u rustfs-probe@${PROBE_NAME}.service -n 30"
    fi
else
    echo "      ⚠  $f not written — check: journalctl -u rustfs-probe@${PROBE_NAME}.service -n 30"
fi

cat <<EOF

────────────────────────────────────────────────────────────────
✓ rustfs-probe installed — instance '${PROBE_NAME}' → ${S3_ENDPOINT}

  Timer:        systemctl status rustfs-probe@${PROBE_NAME}.timer
  Log:          journalctl -u rustfs-probe@${PROBE_NAME}.service -n 30
  Output file:  $f
  In /metrics:  curl -s http://<node_exporter_bind>/metrics | grep '^rustfs_probe_'

The central vmagent already scrapes this host's node_exporter, so the
rustfs_probe_* series appear in VictoriaMetrics within one scrape cycle
(~15s) — no central config change. Alert rules live in
vmalert/rules/metrics/rustfs-probe.yml; dashboard is 'RustFS S3 Probe'.

Add another endpoint later (re-run with a new name):
  sudo PROBE_NAME=<name> S3_ENDPOINT=https://... S3_BUCKET=... \\
       S3_ACCESS_KEY=... S3_SECRET_KEY=... bash rustfs-probe/install.sh

Uninstall (all endpoints):
  systemctl disable --now 'rustfs-probe@*.timer'
  rm $SVC_TEMPLATE $TIMER_TEMPLATE $INSTALL_BIN
  rm -rf /etc/rustfs-probe $TEXTFILE_DIR/rustfs-probe-*.prom
  systemctl daemon-reload
────────────────────────────────────────────────────────────────
EOF
