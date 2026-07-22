#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# pm2-metrics.sh — export PM2 process state as Prometheus textfile metrics.
#
# Runs `pm2 jlist` (READ-ONLY — lists processes, never mutates them), converts
# the JSON to Prometheus text format, and atomically writes it to the
# node_exporter textfile-collector directory. node_exporter then serves these
# metrics on its existing /metrics endpoint — no separate exporter process.
#
# MULTI-USER SAFE: PM2 is per-user (state in $HOME/.pm2). This script
# self-identifies the user it runs as and:
#   • writes a per-user file   pm2-<user>.prom   (so concurrent users don't
#     clobber each other's file in the shared textfile dir)
#   • stamps a  user="<user>"  label on every metric (so identically-named
#     apps under different users don't collide into duplicate series, which
#     node_exporter would reject)
#
# The systemd template unit sets User=%i; this script reads whoever it is.
#
# Env:
#   TEXTFILE_DIR   default /var/lib/node_exporter/textfile
#   PM2_HOME       optional — overrides $HOME/.pm2 (rare custom installs)
#
# Metrics emitted (labels: app, pm_id, user):
#   pm2_up, pm2_restarts_total, pm2_unstable_restarts,
#   pm2_cpu_percent, pm2_memory_bytes, pm2_uptime_seconds
# ══════════════════════════════════════════════════════════════════════════
set -euo pipefail

WHO="$(id -un)"
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}"
OUT="$TEXTFILE_DIR/pm2-${WHO}.prom"

# PM2 finds its daemon via $HOME/.pm2 (or $PM2_HOME). Modern systemd sets
# $HOME from the User= account, but fall back to the passwd db for older
# systemd or odd setups so this works regardless of how it's invoked.
if [[ -z "${HOME:-}" ]]; then
    HOME="$(getent passwd "$WHO" | cut -d: -f6)"
    export HOME
fi

command -v jq >/dev/null 2>&1 || { echo "jq not found in PATH" >&2; exit 1; }

# Resolve the pm2 binary. The systemd timer runs a NON-login shell, so nvm
# never initializes and `pm2` isn't on PATH for nvm-based installs. Resolve
# in priority order:
#   1. $PM2_BIN  — explicit, baked per-user by install.sh (fast path)
#   2. PATH      — global `npm i -g pm2` installs
#   3. nvm glob  — ~/.nvm/versions/node/*/bin/pm2, highest version
# If $PM2_BIN is stale (user ran `nvm install`), it fails the -x test and we
# fall through to the glob → self-healing across node upgrades.
resolve_pm2() {
    if [[ -n "${PM2_BIN:-}" && -x "${PM2_BIN}" ]]; then printf '%s\n' "$PM2_BIN"; return 0; fi
    if command -v pm2 >/dev/null 2>&1; then command -v pm2; return 0; fi
    # Bash glob (not ls) into an array; if no match the array holds the
    # literal pattern, which fails the -x test below — handled.
    local matches=( "$HOME"/.nvm/versions/node/*/bin/pm2 )
    local cand
    cand="$(printf '%s\n' "${matches[@]}" | sort -V | tail -n1)"
    if [[ -n "$cand" && -x "$cand" ]]; then printf '%s\n' "$cand"; return 0; fi
    return 1
}
PM2_BIN="$(resolve_pm2)" || {
    echo "pm2 not found for user $WHO (checked \$PM2_BIN, PATH, ~/.nvm). " \
         "Set PM2_BIN in /etc/pm2-exporter/$WHO.env" >&2
    exit 1
}

# nvm's pm2 has a `#!/usr/bin/env node` shebang, so `node` must be on PATH —
# it lives in the same bin dir as pm2. Prepend that dir so pm2 can launch.
PM2_DIR="$(dirname "$PM2_BIN")"
export PATH="$PM2_DIR:$PATH"

# Write to a temp file in the SAME directory, then atomically rename, so
# node_exporter never reads a half-written file.
TMP="$(mktemp "${OUT}.XXXXXX")"
trap 'rm -f "$TMP"' EXIT

# `pm2 jlist` prints a JSON array (or [] if no processes). The user label
# is passed in via --arg so identically-named apps across users stay distinct.
"$PM2_BIN" jlist 2>/dev/null | jq -r --arg user "$WHO" '
  "# HELP pm2_up Whether the PM2 process is online (1) or not (0).",
  "# TYPE pm2_up gauge",
  (.[] | "pm2_up{app=\"\(.name)\",pm_id=\"\(.pm_id)\",user=\"\($user)\"} \(if .pm2_env.status == "online" then 1 else 0 end)"),

  "# HELP pm2_restarts_total Total PM2 restarts since process add.",
  "# TYPE pm2_restarts_total counter",
  (.[] | "pm2_restarts_total{app=\"\(.name)\",pm_id=\"\(.pm_id)\",user=\"\($user)\"} \(.pm2_env.restart_time // 0)"),

  "# HELP pm2_unstable_restarts PM2 unstable (rapid) restart count.",
  "# TYPE pm2_unstable_restarts gauge",
  (.[] | "pm2_unstable_restarts{app=\"\(.name)\",pm_id=\"\(.pm_id)\",user=\"\($user)\"} \(.pm2_env.unstable_restarts // 0)"),

  "# HELP pm2_cpu_percent PM2 process CPU usage percent.",
  "# TYPE pm2_cpu_percent gauge",
  (.[] | "pm2_cpu_percent{app=\"\(.name)\",pm_id=\"\(.pm_id)\",user=\"\($user)\"} \(.monit.cpu // 0)"),

  "# HELP pm2_memory_bytes PM2 process resident memory in bytes.",
  "# TYPE pm2_memory_bytes gauge",
  (.[] | "pm2_memory_bytes{app=\"\(.name)\",pm_id=\"\(.pm_id)\",user=\"\($user)\"} \(.monit.memory // 0)"),

  "# HELP pm2_uptime_seconds PM2 process uptime in seconds.",
  "# TYPE pm2_uptime_seconds gauge",
  (.[] | "pm2_uptime_seconds{app=\"\(.name)\",pm_id=\"\(.pm_id)\",user=\"\($user)\"} \( (((now * 1000) - (.pm2_env.pm_uptime // (now * 1000))) / 1000) | floor )")
' > "$TMP"

# node_exporter must be able to read it (it runs as a different user).
chmod 0644 "$TMP"
mv -f "$TMP" "$OUT"
trap - EXIT
