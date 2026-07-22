# Alertmanager secrets

> **Heads-up:** This directory is **no longer the active path** for
> getting secrets into Alertmanager. It's kept (gitignored) for legacy /
> debugging use only. New deployments use env vars instead.

## How secrets actually flow now

Both native (`docker-compose.yml`) and Dokploy
(`docker-compose.dokploy.yml`) deployments inject Telegram and SMTP
credentials via **env vars**:

| Env var              | Source on native           | Source on Dokploy             |
| -------------------- | -------------------------- | ----------------------------- |
| `TELEGRAM_BOT_TOKEN` | `.env` (loaded by compose) | Environment tab (mark masked) |
| `SMTP_PASSWORD`      | `.env`                     | Environment tab (mark masked) |

The custom alertmanager image's `entrypoint.sh` reads these at container
start, writes them with mode 600 to:

```
/etc/alertmanager/secrets/telegram_token
/etc/alertmanager/secrets/smtp_password
```

…and the rendered `alertmanager.yml` references those file paths via
`bot_token_file:` and `smtp_auth_password_file:`.

## Why env vars instead of files in this directory

- One pattern across native + Dokploy (Dokploy 0.27.x can't bind-mount
  or place files at arbitrary container paths).
- No leftover plaintext files on the host filesystem — secrets live only
  in `.env` (gitignored) and as in-container files written by the
  entrypoint.
- Easy to rotate: edit `.env` / Dokploy Environment → restart container.

## Setup

**Native:** populate `.env`, no files needed in this directory.

```bash
cp .env.example .env
$EDITOR .env        # set TELEGRAM_BOT_TOKEN, SMTP_PASSWORD, plus
                    # SMTP_SMARTHOST, SMTP_FROM, ALERT_EMAIL_TO,
                    # TELEGRAM_CHAT_ID, etc.
docker compose up -d alertmanager
```

**Dokploy:** Service → Environment tab → add the same variables → mark
the two secrets masked → save.

## Telegram chat_id

Add the bot to the target group, send any message, then:

```bash
curl -s "https://api.telegram.org/bot<TOKEN>/getUpdates" | jq '.result[].message.chat.id'
```

Group/channel IDs are **negative** integers (e.g. `-1001234567890`). Set
`TELEGRAM_CHAT_ID` to that value.
