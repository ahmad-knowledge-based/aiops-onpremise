#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# AIOps pm2-exporter installer (edge host) — MULTI-USER capable
#
# Exposes PM2 process state (online/restarts/cpu/mem/uptime) as Prometheus
# metrics WITHOUT a separate exporter daemon. It feeds node_exporter via its
# textfile collector:
#
#   systemd timer  pm2-metrics@<user>.timer  (User=<user>, every 15s)
#     → pm2-metrics.sh → /var/lib/node_exporter/textfile/pm2-<user>.prom
#       → node_exporter serves it on the SAME /metrics it already exposes
#         → vmagent scrapes it (no new target) → VictoriaMetrics → vmalert
#
# PM2 is per-user, so you get ONE timer instance per PM2 user. Pass one or
# more users; each is monitored independently with a `user` label.
#
# PREREQUISITE: node_exporter already installed (node-exporter/install.sh).
# This script ensures node_exporter has --collector.textfile.directory,
# patching its unit if missing.
#
# Usage:
#   sudo bash pm2-exporter/install.sh                      # prompts
#   sudo PM2_USER=developer bash pm2-exporter/install.sh
#   sudo PM2_USER="developer deploy" bash pm2-exporter/install.sh   # multi-user
#   sudo PM2_USER=developer,deploy INTERVAL=30 bash pm2-exporter/install.sh
# ══════════════════════════════════════════════════════════════════════════
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Error: must run as root — try: sudo bash $0" >&2
    exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Tunables ──────────────────────────────────────────────────────────────
PM2_USER=${PM2_USER:-}                               # blank → prompt; list ok
INTERVAL=${INTERVAL:-15}                             # collect cadence (s)
TEXTFILE_DIR=${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}
TEXTFILE_GROUP=${TEXTFILE_GROUP:-pm2-metrics}        # shared group for writers
NODE_EXPORTER_UNIT=/etc/systemd/system/node_exporter.service
INSTALL_BIN=/usr/local/bin/pm2-metrics.sh
SVC_TEMPLATE=/etc/systemd/system/pm2-metrics@.service
TIMER_TEMPLATE=/etc/systemd/system/pm2-metrics@.timer

# ── [1/6] Resolve the PM2 user list ────────────────────────────────────────
if [[ -z "$PM2_USER" ]]; then
    echo "[1/6] PM2 runs per-user — each user has its own daemon (\$HOME/.pm2)."
    echo "      List ALL users whose PM2 processes you want to monitor on this host."
    read -r -p "      PM2 user(s), space-separated [developer]: " PM2_USER
    PM2_USER=${PM2_USER:-developer}
fi
# Accept comma OR space separated.
read -r -a PM2_USERS <<< "${PM2_USER//,/ }"
echo "[1/6] Monitoring PM2 for user(s): ${PM2_USERS[*]}"

for u in "${PM2_USERS[@]}"; do
    if ! id -u "$u" >/dev/null 2>&1; then
        echo "Error: user '$u' does not exist on this host." >&2
        exit 1
    fi
    home="$(getent passwd "$u" | cut -d: -f6)"
    if [[ ! -d "$home/.pm2" ]]; then
        echo "      ⚠  $home/.pm2 not found — is PM2 running as '$u'? Metrics"
        echo "         for this user will be empty until it has live processes."
    fi
done

# ── [2/6] Dependencies (jq) ────────────────────────────────────────────────
echo
echo "[2/6] Checking dependencies (jq)..."
if ! command -v jq >/dev/null 2>&1; then
    echo "      Installing jq..."
    if   command -v apt-get >/dev/null 2>&1; then apt-get update -y && apt-get install -y jq
    elif command -v dnf     >/dev/null 2>&1; then dnf install -y jq
    elif command -v yum     >/dev/null 2>&1; then yum install -y jq
    else echo "Error: install 'jq' manually, then re-run." >&2; exit 1
    fi
fi
echo "      ✓ jq present"

# Resolve each user's pm2 binary via a LOGIN shell (so nvm initializes) and
# bake the absolute path into a per-user env file. The systemd timer runs a
# NON-login shell that wouldn't find an nvm-installed pm2 otherwise.
mkdir -p /etc/pm2-exporter
for u in "${PM2_USERS[@]}"; do
    pm2_path="$(sudo -u "$u" -H bash -lc 'command -v pm2' 2>/dev/null || true)"
    envf="/etc/pm2-exporter/$u.env"
    if [[ -n "$pm2_path" ]]; then
        printf 'PM2_BIN=%s\n' "$pm2_path" > "$envf"
        chmod 0644 "$envf"
        echo "      ✓ $u: pm2 at $pm2_path  (→ $envf)"
    else
        # No login-shell pm2 — leave a hint file. The collector still tries
        # PATH + an ~/.nvm glob at runtime, so nvm installs usually work even
        # without this; set PM2_BIN here manually if it doesn't.
        printf '# pm2 not found via login shell for %s.\n# If the collector cannot find it, set the absolute path:\n# PM2_BIN=/home/%s/.nvm/versions/node/<ver>/bin/pm2\n' "$u" "$u" > "$envf"
        chmod 0644 "$envf"
        echo "      ⚠  $u: could not resolve pm2 via login shell — collector will"
        echo "         try PATH + ~/.nvm glob at runtime. If it fails, set PM2_BIN"
        echo "         in $envf and: systemctl restart pm2-metrics@$u.service"
    fi
done

# ── [3/6] Ensure node_exporter exposes the textfile collector ──────────────
echo
echo "[3/6] Ensuring node_exporter exposes the textfile collector..."
if [[ ! -f "$NODE_EXPORTER_UNIT" ]]; then
    echo "Error: $NODE_EXPORTER_UNIT not found. Install node_exporter first:" >&2
    echo "       sudo bash node-exporter/install.sh" >&2
    exit 1
fi

# Shared, group-writable textfile dir so multiple PM2 users can each drop
# their own pm2-<user>.prom. setgid (2775) makes new files inherit the group;
# node_exporter (a non-member) still reads via the dir's o+rx + files' o+r.
getent group "$TEXTFILE_GROUP" >/dev/null 2>&1 || groupadd --system "$TEXTFILE_GROUP"
mkdir -p "$TEXTFILE_DIR"
chgrp "$TEXTFILE_GROUP" "$TEXTFILE_DIR"
chmod 2775 "$TEXTFILE_DIR"
for u in "${PM2_USERS[@]}"; do
    usermod -aG "$TEXTFILE_GROUP" "$u"
done
echo "      ✓ $TEXTFILE_DIR is group-writable ($TEXTFILE_GROUP), world-readable"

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

# ── [4/6] Install the collector script ─────────────────────────────────────
echo
echo "[4/6] Installing collector to $INSTALL_BIN..."
install -m 0755 "$REPO_DIR/pm2-metrics.sh" "$INSTALL_BIN"
echo "      ✓ installed"

# ── [5/6] systemd TEMPLATE service + timer (one instance per user) ─────────
echo
echo "[5/6] Writing systemd template units (instance = PM2 user)..."

cat > "$SVC_TEMPLATE" <<EOF
[Unit]
Description=AIOps PM2 metrics collector for user %i
After=network.target

[Service]
Type=oneshot
User=%i
# systemd sets \$HOME from %i's account; the script falls back to the passwd
# db for older systemd. PM2 reads \$HOME/.pm2 (or \$PM2_HOME if you set it).
Environment=TEXTFILE_DIR=$TEXTFILE_DIR
# Per-user env file (optional, leading '-'): carries PM2_BIN for nvm-based
# installs where pm2 isn't on the non-login-shell PATH. Written per user by
# this installer; the collector also self-resolves at runtime as a fallback.
EnvironmentFile=-/etc/pm2-exporter/%i.env
ExecStart=$INSTALL_BIN
EOF

cat > "$TIMER_TEMPLATE" <<EOF
[Unit]
Description=Run AIOps PM2 metrics collector for user %i every ${INTERVAL}s

[Timer]
OnBootSec=30s
OnUnitActiveSec=${INTERVAL}s
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
echo "      ✓ pm2-metrics@.service + pm2-metrics@.timer"

# ── [6/6] Enable one timer per user ────────────────────────────────────────
echo
echo "[6/6] Starting one timer per user..."
systemctl daemon-reload
for u in "${PM2_USERS[@]}"; do
    systemctl enable --now "pm2-metrics@${u}.timer"
    systemctl start "pm2-metrics@${u}.service" || true   # immediate first run
done
sleep 2

echo
echo "── Verification"
for u in "${PM2_USERS[@]}"; do
    f="$TEXTFILE_DIR/pm2-${u}.prom"
    if [[ -f "$f" ]]; then
        echo "      ✓ $f ($(grep -c '^pm2_up' "$f" 2>/dev/null || echo 0) processes)"
    else
        echo "      ⚠  $f not written — check: journalctl -u pm2-metrics@${u}.service -n 30"
    fi
done

cat <<EOF

────────────────────────────────────────────────────────────────
✓ pm2-exporter installed for user(s): ${PM2_USERS[*]}

  Per-user timer:  systemctl status pm2-metrics@<user>.timer
  Per-user log:    journalctl -u pm2-metrics@<user>.service -n 30
  Output files:    ls $TEXTFILE_DIR/pm2-*.prom
  In /metrics:     curl -s http://<node_exporter_bind>/metrics | grep '^pm2_'
                   (each series carries a user="<user>" label)

The central vmagent already scrapes node_exporter, so pm2_* series appear
in VictoriaMetrics within one scrape cycle (~15s). No central config change.

Add another PM2 user later:
  sudo systemctl enable --now pm2-metrics@<newuser>.timer
  sudo usermod -aG $TEXTFILE_GROUP <newuser>   # so it can write the textfile

Uninstall (all users):
  systemctl disable --now pm2-metrics@*.timer
  rm $SVC_TEMPLATE $TIMER_TEMPLATE $INSTALL_BIN
  rm -rf /etc/pm2-exporter
  systemctl daemon-reload
────────────────────────────────────────────────────────────────
EOF
