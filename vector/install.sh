#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# AIOps Vector Edge-Host Installer
#
# Installs Vector as a systemd service on a log-producing host and configures
# it to ship logs to a central VictoriaLogs endpoint over the private network.
#
# Why systemd binary (not Docker): minimal overhead on client app servers.
# Vector is a single Rust binary (~30 MB) — no daemon, no container runtime.
#
# Install method: APT/YUM repo (setup.vector.dev) — this installs the binary
# AT /usr/bin/vector AND a working systemd unit at
# /lib/systemd/system/vector.service. We then override the unit to launch
# Vector with `--config-dir /etc/vector/conf.d`.
#
# Why NOT sh.vector.dev: that script installs to ~/.vector/bin/ for
# interactive/dev use; it does NOT create a systemd unit, so `systemctl`
# can't manage the service.
#
# Usage:
#   sudo bash vector/install.sh
# ══════════════════════════════════════════════════════════════════════════
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Error: must run as root — try: sudo bash $0" >&2
    exit 1
fi

REPO_VECTOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_D="/etc/vector/conf.d"
SYSTEMD_UNIT="/lib/systemd/system/vector.service"
SYSTEMD_OVERRIDE_DIR="/etc/systemd/system/vector.service.d"
SYSTEMD_OVERRIDE_FILE="$SYSTEMD_OVERRIDE_DIR/override.conf"

# ── Detect package manager ───────────────────────────────────────────────
if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
elif command -v yum >/dev/null 2>&1; then
    PKG_MGR="yum"
else
    cat >&2 <<EOF
Error: no supported package manager found (apt/dnf/yum).

For Alpine / Arch / other distros, install Vector manually so that:
  • binary is at /usr/bin/vector
  • systemd unit exists at $SYSTEMD_UNIT
then re-run this script — it will skip the install step and only
configure conf.d/ + the override.
EOF
    exit 1
fi

# ── [1/5] Install Vector via the OFFICIAL APT/YUM repo ───────────────────
echo "[1/5] Installing Vector via official $PKG_MGR repo..."

# Warn about an orphan ~/.vector install left over from sh.vector.dev runs
for home_install in /root/.vector ~/.vector; do
    if [[ -d $home_install ]]; then
        echo "      ⚠  Found legacy install at $home_install — this was created"
        echo "         by sh.vector.dev and is NOT used by systemd. You can"
        echo "         remove it after this installer finishes:"
        echo "           rm -rf $home_install"
        echo
    fi
done

if [[ -x /usr/bin/vector ]] && [[ -f $SYSTEMD_UNIT ]]; then
    echo "      Already installed: $(/usr/bin/vector --version 2>&1 | head -n1)"
else
    # setup.vector.dev configures the apt/yum repo for the detected distro.
    # We pipe through bash because the script is interactive otherwise.
    echo "      Adding Vector package repository..."
    bash -c "$(curl -fsSL https://setup.vector.dev)"

    # ─── Prevent the noisy "vector.yaml missing" crash ────────────────
    #
    # The Vector package's postinst hook auto-enables and starts the
    # service with the default ExecStart `/usr/bin/vector --config
    # /etc/vector/vector.yaml`. The package does NOT ship that file, so
    # the first start ALWAYS fails with status=78/CONFIG and dumps an
    # alarming ERROR into the user's terminal — even though we're about
    # to overwrite ExecStart with --config-dir in step [4/5].
    #
    # Fix: write a placeholder /etc/vector/vector.yaml so Vector finds
    # a valid config and starts cleanly. Our override later switches
    # it to --config-dir so this placeholder is never loaded in
    # production. (We previously tried `systemctl mask` here too, but
    # it caused "Unit is masked" errors when subsequent restarts
    # raced ahead of the unmask step. The placeholder alone is enough.)
    echo "      Writing placeholder /etc/vector/vector.yaml..."
    mkdir -p /etc/vector
    if [[ ! -f /etc/vector/vector.yaml ]]; then
        cat > /etc/vector/vector.yaml <<'YAML'
# Placeholder — the real configuration lives in /etc/vector/conf.d/.
# This file exists only so Vector doesn't crash if launched with the
# package's default `--config /etc/vector/vector.yaml` flag (during
# package post-install or if someone runs `systemctl start vector`
# before this installer's systemd override is in place).
#
# In normal operation, /etc/systemd/system/vector.service.d/override.conf
# replaces ExecStart with `--config-dir /etc/vector/conf.d` and this
# file is never loaded.

data_dir: /var/lib/vector

sources:
  internal_placeholder:
    type: internal_logs

sinks:
  blackhole_placeholder:
    type: blackhole
    inputs: [internal_placeholder]
YAML
        echo "        wrote /etc/vector/vector.yaml (placeholder, never loaded under our override)"
    else
        echo "        /etc/vector/vector.yaml already exists — leaving it untouched"
    fi

    echo "      Installing vector package..."
    case "$PKG_MGR" in
        apt)
            apt-get update -y
            apt-get install -y vector
            ;;
        dnf)
            dnf install -y vector
            ;;
        yum)
            yum install -y vector
            ;;
    esac
fi

# Verify the install
if [[ ! -x /usr/bin/vector ]]; then
    echo "Error: /usr/bin/vector was not installed. Check the $PKG_MGR output above." >&2
    exit 1
fi
if [[ ! -f $SYSTEMD_UNIT ]]; then
    echo "Error: $SYSTEMD_UNIT missing — Vector package may be malformed." >&2
    exit 1
fi
echo "      ✓ Vector binary: /usr/bin/vector"
echo "      ✓ Systemd unit:  $SYSTEMD_UNIT"

# ── [2/5] Pick templates ─────────────────────────────────────────────────
echo
echo "[2/5] Available stack templates:"
mapfile -t AVAILABLE < <(
    find "$REPO_VECTOR_DIR/conf.d" -maxdepth 1 -name '*.toml' \
        ! -name '00-output*' -printf '%f\n' | sed 's/\.toml$//' | sort
)
for t in "${AVAILABLE[@]}"; do echo "      - $t"; done
echo
read -r -p "      Which templates to enable on this host? (space-separated): " SELECTED
if [[ -z "${SELECTED// }" ]]; then
    echo "Error: no templates selected" >&2
    exit 1
fi

# ── [3/5] Central endpoint ───────────────────────────────────────────────
echo
read -r -p "[3/5] VictoriaLogs endpoint URL (e.g. http://obs01.internal:9428): " VL_URL
if [[ -z "${VL_URL// }" ]]; then
    echo "Error: endpoint URL is required" >&2
    exit 1
fi

# ── [4/5] Install configs ────────────────────────────────────────────────
echo
echo "[4/5] Writing config to $CONF_D ..."
mkdir -p "$CONF_D"

# Sink template — substitute the VL endpoint
sed "s|__VICTORIALOGS_URL__|$VL_URL|g" \
    "$REPO_VECTOR_DIR/conf.d/00-output.toml.template" \
    > "$CONF_D/00-output.toml"
echo "      Installed 00-output.toml (sink → $VL_URL)"

# Selected source/transform templates
for t in $SELECTED; do
    src="$REPO_VECTOR_DIR/conf.d/$t.toml"
    if [[ ! -f $src ]]; then
        echo "      Warning: template '$t' not found, skipping" >&2
        continue
    fi
    cp "$src" "$CONF_D/$t.toml"
    echo "      Installed $t.toml"
done

# systemd override: switch the package's default ExecStart to --config-dir
mkdir -p "$SYSTEMD_OVERRIDE_DIR"
cat > "$SYSTEMD_OVERRIDE_FILE" <<'EOF'
[Service]
# Override Vector's default ExecStart — load every .toml in conf.d
ExecStart=
ExecStart=/usr/bin/vector --config-dir /etc/vector/conf.d --watch-config
EOF
echo "      Installed systemd override: $SYSTEMD_OVERRIDE_FILE"

# Self-heal: if a prior version of this script left vector.service masked
# (the old belt+suspenders trick), unmask it now so the start in [5/5]
# doesn't fail with "Unit vector.service is masked".
if systemctl is-enabled vector 2>&1 | grep -q '^masked$'; then
    echo "      Detected leftover mask — clearing it..."
    systemctl unmask vector >/dev/null 2>&1 || true
fi

# ── [5/5] Start service ──────────────────────────────────────────────────
echo
echo "[5/5] Starting Vector via systemd..."
systemctl daemon-reload
systemctl enable --now vector
sleep 2
systemctl --no-pager --lines=0 status vector || true

cat <<EOF

────────────────────────────────────────────────────────────────
✓ Vector installed and shipping logs to $VL_URL

  Status:      systemctl status vector
  Tail logs:   journalctl -u vector -f
  Edit config: \$EDITOR $CONF_D/*.toml
               (--watch-config auto-reloads on save)
  Reset:       systemctl stop vector && rm -rf $CONF_D
────────────────────────────────────────────────────────────────
EOF
