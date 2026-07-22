#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# AIOps node_exporter Edge-Host Installer
#
# Installs node_exporter as a systemd service on a log-producing host so the
# central vmagent can scrape host metrics (CPU / memory / disk / network).
#
# Mirror of vector/install.sh — same systemd-binary philosophy, no Docker on
# the edge.
#
# Install method: official upstream tar.gz from the Prometheus GitHub
# releases (no distro repo dependency, single static binary).
#
# Usage:
#   sudo bash node-exporter/install.sh
#   sudo NODE_EXPORTER_BIND='10.0.0.21:9100' bash node-exporter/install.sh
# ══════════════════════════════════════════════════════════════════════════
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Error: must run as root — try: sudo bash $0" >&2
    exit 1
fi

# ── Tunables (override via env) ───────────────────────────────────────────
NODE_EXPORTER_VERSION=${NODE_EXPORTER_VERSION:-1.8.2}
NODE_EXPORTER_BIND=${NODE_EXPORTER_BIND:-}          # blank → prompt
NODE_EXPORTER_USER=${NODE_EXPORTER_USER:-node-exporter}
INSTALL_BIN=/usr/local/bin/node_exporter
SYSTEMD_UNIT=/etc/systemd/system/node_exporter.service
# Textfile collector directory — node_exporter reads *.prom files here and
# serves them on /metrics. Custom collectors (e.g. pm2-exporter) write into
# it. Lives OUTSIDE /home so the ProtectHome=read-only sandbox can read it.
TEXTFILE_DIR=${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}

# ── [1/5] Detect architecture ─────────────────────────────────────────────
echo "[1/5] Detecting architecture..."
case "$(uname -m)" in
    x86_64)  ARCH=amd64 ;;
    aarch64) ARCH=arm64 ;;
    armv7l)  ARCH=armv7 ;;
    *)
        echo "Error: unsupported architecture $(uname -m)" >&2
        exit 1
        ;;
esac
echo "      ✓ arch: $ARCH"

# ── [2/5] Choose bind address ─────────────────────────────────────────────
if [[ -z "$NODE_EXPORTER_BIND" ]]; then
    echo
    cat <<'EOF'
[2/5] Bind address.

  node_exporter has NO authentication. The bind address determines who can
  reach it. Pick ONE:

    • A private interface IP   (e.g. 10.0.0.21:9100 on your VLAN/Tailscale)
    • 127.0.0.1:9100           if you'll SSH-tunnel from the central host
    • 0.0.0.0:9100             ONLY if there's a firewall in front of it

  Examples:
    10.0.0.21:9100    →  Tailscale / WireGuard / private VLAN interface
    127.0.0.1:9100    →  loopback only (vmagent reaches via SSH tunnel)
EOF
    read -r -p "      Bind address [127.0.0.1:9100]: " NODE_EXPORTER_BIND
    NODE_EXPORTER_BIND=${NODE_EXPORTER_BIND:-127.0.0.1:9100}
fi
echo "      ✓ binding to: $NODE_EXPORTER_BIND"

# ── [3/5] Fetch binary ────────────────────────────────────────────────────
echo
echo "[3/5] Installing node_exporter v$NODE_EXPORTER_VERSION..."
if [[ -x $INSTALL_BIN ]] && \
   "$INSTALL_BIN" --version 2>&1 | grep -q "$NODE_EXPORTER_VERSION"; then
    echo "      Already installed: $($INSTALL_BIN --version 2>&1 | head -n1)"
else
    TARBALL="node_exporter-${NODE_EXPORTER_VERSION}.linux-${ARCH}.tar.gz"
    URL="https://github.com/prometheus/node_exporter/releases/download/v${NODE_EXPORTER_VERSION}/${TARBALL}"
    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT

    echo "      Downloading $URL ..."
    curl -fsSL "$URL" -o "$TMP/$TARBALL"

    echo "      Extracting + installing to $INSTALL_BIN ..."
    tar -C "$TMP" -xzf "$TMP/$TARBALL"
    install -m 0755 "$TMP"/node_exporter-*/node_exporter "$INSTALL_BIN"
fi
echo "      ✓ binary: $INSTALL_BIN"

# ── [4/5] Create user + systemd unit ──────────────────────────────────────
echo
echo "[4/5] Configuring systemd..."

# Dedicated unprivileged user — node_exporter only needs to read /proc, /sys
if ! id -u "$NODE_EXPORTER_USER" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "$NODE_EXPORTER_USER"
    echo "      Created user: $NODE_EXPORTER_USER"
fi

cat > "$SYSTEMD_UNIT" <<EOF
[Unit]
Description=Prometheus node_exporter (AIOps edge metrics)
Documentation=https://github.com/prometheus/node_exporter
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$NODE_EXPORTER_USER
Group=$NODE_EXPORTER_USER
ExecStart=$INSTALL_BIN \\
    --web.listen-address=$NODE_EXPORTER_BIND \\
    --collector.textfile.directory=$TEXTFILE_DIR \\
    --collector.filesystem.mount-points-exclude='^/(sys|proc|dev|run|var/lib/docker)($|/)' \\
    --collector.filesystem.fs-types-exclude='^(autofs|binfmt_misc|bpf|cgroup2?|configfs|debugfs|devpts|devtmpfs|fusectl|hugetlbfs|iso9660|mqueue|nsfs|overlay|proc|procfs|pstore|rpc_pipefs|securityfs|selinuxfs|squashfs|sysfs|tracefs)\$'
Restart=on-failure
RestartSec=5s

# Hardening — node_exporter only needs READ access to /proc + /sys + the
# filesystem mount table.
#
# ProtectHome=read-only (NOT yes) so node_exporter can statfs disks
# mounted under /home (e.g. application data volumes at /home/<user>/...).
# Setting it to 'yes' would HIDE /home from the service and silently
# skip those mounts.
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=read-only
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
PrivateTmp=yes
PrivateDevices=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
MemoryDenyWriteExecute=yes
LockPersonality=yes
SystemCallArchitectures=native

[Install]
WantedBy=multi-user.target
EOF
echo "      Installed unit: $SYSTEMD_UNIT"

# Textfile collector dir. Group-readable so custom collectors (pm2-exporter)
# can be configured to write here while node_exporter (a different user) reads.
mkdir -p "$TEXTFILE_DIR"
chmod 0755 "$TEXTFILE_DIR"
echo "      Textfile collector dir: $TEXTFILE_DIR"

# ── [5/5] Start service ───────────────────────────────────────────────────
echo
echo "[5/5] Starting node_exporter..."
systemctl daemon-reload
systemctl enable --now node_exporter
sleep 1
systemctl --no-pager --lines=0 status node_exporter || true

# Smoke-test the local endpoint
sleep 1
if curl -fsS "http://${NODE_EXPORTER_BIND}/metrics" -o /dev/null 2>&1; then
    echo "      ✓ /metrics endpoint reachable"
elif curl -fsS "http://127.0.0.1:${NODE_EXPORTER_BIND##*:}/metrics" -o /dev/null 2>&1; then
    echo "      ✓ /metrics endpoint reachable (from loopback)"
else
    echo "      ⚠ couldn't curl /metrics — check 'journalctl -u node_exporter'"
fi

HOST_NAME=$(hostname)
cat <<EOF

────────────────────────────────────────────────────────────────
✓ node_exporter installed on $HOST_NAME, bound to $NODE_EXPORTER_BIND

  Status:        systemctl status node_exporter
  Tail logs:     journalctl -u node_exporter -f
  Test scrape:   curl http://${NODE_EXPORTER_BIND}/metrics | head -20
  Uninstall:     systemctl stop node_exporter
                 systemctl disable node_exporter
                 rm $SYSTEMD_UNIT $INSTALL_BIN

NEXT STEP — register this host with the central vmagent:
  1. On the central host, edit stack.yaml and add this host's metrics:
       - name: $HOST_NAME
         metrics:
           node_exporter:
             address: ${NODE_EXPORTER_BIND%:*}
             port: ${NODE_EXPORTER_BIND##*:}
  2. Regenerate vmagent's scrape config:
       python3 scripts/render-prometheus.py
  3. Commit + push (or restart vmagent locally).
────────────────────────────────────────────────────────────────
EOF
