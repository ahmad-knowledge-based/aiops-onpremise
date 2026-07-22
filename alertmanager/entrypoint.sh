#!/bin/sh
# ──────────────────────────────────────────────────────────────────────
# Alertmanager startup shim.
#
# 1) Materializes SECRET env vars into the file paths referenced by
#    alertmanager.yml's *_file: directives.
# 2) Renders alertmanager.yml.tmpl into alertmanager.yml by substituting
#    ${VAR} placeholders with env-var values. Alertmanager does NOT
#    expand env vars in its YAML — this shim is the only way to keep
#    per-deployment settings (SMTP host, chat_id, recipients) out of
#    the committed config.
#
# Env vars consumed (all optional; sensible defaults applied):
#   SECRETS
#     TELEGRAM_BOT_TOKEN          → /etc/alertmanager/secrets/telegram_token
#     SMTP_PASSWORD               → /etc/alertmanager/secrets/smtp_password
#   TEMPLATE VALUES (substituted into alertmanager.yml.tmpl)
#     SMTP_SMARTHOST              (default: smtp.gmail.com:587)
#     SMTP_FROM                   (default: aiops-alerts@example.com)
#     SMTP_AUTH_USERNAME          (default: same as SMTP_FROM)
#     ALERT_EMAIL_TO              (default: ops@example.com)
#     ALERT_EMAIL_TO_CRITICAL     (default: same as ALERT_EMAIL_TO)
#     TELEGRAM_CHAT_ID            (default: 0 — sends will fail loudly)
#     TELEGRAM_CHAT_ID_CRITICAL   (default: same as TELEGRAM_CHAT_ID)
# ──────────────────────────────────────────────────────────────────────
set -eu

SECRETS_DIR=/etc/alertmanager/secrets
TMPL=/etc/alertmanager/alertmanager.yml.tmpl
CONFIG=/etc/alertmanager/alertmanager.yml

# ── 1. Materialize secret files from env vars. ────────────────────────
write_secret() {
  # $1 = env var name, $2 = target filename under SECRETS_DIR
  eval "value=\${$1:-}"
  if [ -n "${value}" ]; then
    # printf '%s' avoids the trailing newline that `echo` would add —
    # alertmanager would treat that newline as part of the secret.
    printf '%s' "${value}" > "${SECRETS_DIR}/$2"
    chmod 600 "${SECRETS_DIR}/$2"
  fi
}
write_secret TELEGRAM_BOT_TOKEN telegram_token
write_secret SMTP_PASSWORD      smtp_password

# ── 2. Apply defaults for template values. ────────────────────────────
# Parameter expansion ${VAR:=default} sets VAR if unset/empty.
: "${SMTP_SMARTHOST:=smtp.gmail.com:587}"
: "${SMTP_FROM:=aiops-alerts@example.com}"
: "${SMTP_AUTH_USERNAME:=${SMTP_FROM}}"
: "${ALERT_EMAIL_TO:=ops@example.com}"
: "${ALERT_EMAIL_TO_CRITICAL:=${ALERT_EMAIL_TO}}"
# Default chat_id is 1 (a clearly-bogus placeholder, NOT zero) because
# alertmanager treats chat_id:0 as "missing" and refuses to load. With 1,
# alertmanager starts fine and Telegram sends fail loudly at notify time
# with a chat-not-found API error — email keeps working in the meantime.
: "${TELEGRAM_CHAT_ID:=1}"
: "${TELEGRAM_CHAT_ID_CRITICAL:=${TELEGRAM_CHAT_ID}}"

# ── 3. Render template → config. ──────────────────────────────────────
# sed with `|` delimiter avoids escaping `/` in emails/hosts. The shell
# does the variable expansion on the right side before sed sees it.
# busybox sed treats `${VAR}` in the search pattern as a literal string
# (BRE: `$` and `{}` are not metacharacters here).
sed \
  -e "s|\${SMTP_SMARTHOST}|${SMTP_SMARTHOST}|g" \
  -e "s|\${SMTP_FROM}|${SMTP_FROM}|g" \
  -e "s|\${SMTP_AUTH_USERNAME}|${SMTP_AUTH_USERNAME}|g" \
  -e "s|\${ALERT_EMAIL_TO_CRITICAL}|${ALERT_EMAIL_TO_CRITICAL}|g" \
  -e "s|\${ALERT_EMAIL_TO}|${ALERT_EMAIL_TO}|g" \
  -e "s|\${TELEGRAM_CHAT_ID_CRITICAL}|${TELEGRAM_CHAT_ID_CRITICAL}|g" \
  -e "s|\${TELEGRAM_CHAT_ID}|${TELEGRAM_CHAT_ID}|g" \
  "${TMPL}" > "${CONFIG}"
# Note: the *_CRITICAL substitutions MUST come before their non-critical
# counterparts so the suffix doesn't get partially replaced.

# ── 4. Hand off to alertmanager. ──────────────────────────────────────
exec /bin/alertmanager "$@"
