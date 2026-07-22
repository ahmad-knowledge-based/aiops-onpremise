# Nginx reverse proxy — Streamlit + Grafana

Reference vhost configs for fronting the AIOps stack with **Nginx +
Let's Encrypt** on a host that already runs the Compose stack on
loopback. Adapt to your distro / certbot setup.

## What's in this directory

| File             | Purpose                                                    |
|------------------|------------------------------------------------------------|
| `streamlit.conf` | Vhost for the ChatOps UI (port 8501) with WebSocket upgrade |
| `grafana.conf`   | Vhost for Grafana (port 3100) with Live/WS support          |

## Install

```bash
# 1. Drop the configs into Nginx sites-available
sudo cp docs/nginx/streamlit.conf /etc/nginx/sites-available/aiops-streamlit.conf
sudo cp docs/nginx/grafana.conf   /etc/nginx/sites-available/aiops-grafana.conf

# 2. Edit each — replace example hostnames + cert paths
sudo $EDITOR /etc/nginx/sites-available/aiops-streamlit.conf
sudo $EDITOR /etc/nginx/sites-available/aiops-grafana.conf

# 3. Enable
sudo ln -s /etc/nginx/sites-available/aiops-streamlit.conf /etc/nginx/sites-enabled/
sudo ln -s /etc/nginx/sites-available/aiops-grafana.conf   /etc/nginx/sites-enabled/

# 4. Issue certs (interactive — picks up the vhost above)
sudo certbot --nginx -d aiops.example.com -d grafana.example.com

# 5. Validate + reload
sudo nginx -t && sudo systemctl reload nginx
```

## Required Grafana env changes

When fronting Grafana with Nginx on a different hostname, two env vars
need to match the public URL. Add them to `.env` (native) or the
Dokploy Environment tab:

```bash
GF_SERVER_ROOT_URL=https://grafana.example.com/
GF_SERVER_DOMAIN=grafana.example.com
```

Then expose them to the Grafana container — in `docker-compose.yml`'s
`grafana.environment:` block add:

```yaml
GF_SERVER_ROOT_URL: ${GF_SERVER_ROOT_URL}
GF_SERVER_DOMAIN:   ${GF_SERVER_DOMAIN}
```

Restart Grafana. Without these, **share links and the Live feature
will use the wrong hostname/port** (e.g. construct `localhost:3000` URLs
even though Grafana is served from `grafana.example.com`).

## Required port assumption

The configs `proxy_pass http://127.0.0.1:8501;` (Streamlit) and
`http://127.0.0.1:3100;` (Grafana). These match the host-side ports
published by `docker-compose.yml`:

```yaml
streamlit: ports: ["127.0.0.1:8501:8501"]
grafana:   ports: ["127.0.0.1:3100:3000"]
```

If you've changed those, update the `proxy_pass` lines to match.

## Why both files include `map $http_upgrade $connection_upgrade`

Both Streamlit and Grafana use WebSockets and need
`Connection: upgrade` set on WS routes. The `map` directive must appear
at `http {}` scope, exactly once. If you enable both vhosts:

- The first one loaded by Nginx defines the map.
- The second one would error with `duplicate "map" directive` on
  reload.

**Fix:** move the `map` to its own file once, then delete it from both
vhosts:

```bash
cat <<'EOF' | sudo tee /etc/nginx/conf.d/upgrade.conf
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
EOF
# Then edit both vhosts to remove their own copy of the map block.
sudo nginx -t && sudo systemctl reload nginx
```

## Optional — protect Streamlit with HTTP basic auth

Streamlit has **no built-in authentication**. If you can't put Streamlit
behind an SSO / OAuth proxy, the cheap option is HTTP basic-auth at the
Nginx layer. The block is commented in `streamlit.conf` — uncomment
the `auth_basic` lines and create the htpasswd file:

```bash
sudo apt install apache2-utils    # on Debian/Ubuntu
sudo htpasswd -c /etc/nginx/htpasswd-aiops alice
# Add more users without -c:
sudo htpasswd /etc/nginx/htpasswd-aiops bob
sudo systemctl reload nginx
```

For Grafana the basic-auth wrapper is unnecessary — Grafana already
has its own login (the admin user seeded by `GF_SECURITY_ADMIN_*`).

## Why not put TLS termination on Caddy / Traefik instead?

If your host already runs Caddy or Traefik (e.g. Dokploy's bundled
Traefik), use that — it'll be simpler. These Nginx configs are for the
case where you're running the Compose stack on a vanilla VM that has
Nginx as its incumbent web server.

Dokploy users in particular should **not** install Nginx — the platform
provisions Traefik routes via the Domains UI per service. See
[`../../README.md` → Dokploy section](../../README.md#part-1-alternative--deploying-via-dokploy).

## Verify the proxy from the QA script

After enabling the vhosts, point the QA script at the public hostnames:

```bash
SKIP_DOCKER=1 \
  STREAMLIT_URL=https://aiops.example.com \
  GRAFANA_URL=https://grafana.example.com \
  GRAFANA_ADMIN_PASSWORD='<actual>' \
  ./scripts/qa-check.sh
```

The `Streamlit /_stcore/health` and `Grafana /api/health` checks will
go through Nginx — if either is misconfigured (wrong port, missing
WebSocket upgrade, cert problem) you'll see it immediately.

## Common failure modes

| Symptom                                            | Cause                                                    |
|----------------------------------------------------|----------------------------------------------------------|
| Streamlit UI loads HTML then "Please wait…" forever | Missing `proxy_set_header Upgrade $http_upgrade;`        |
| Grafana share links use `localhost:3000`           | `GF_SERVER_ROOT_URL` not set / Grafana not restarted     |
| 502 Bad Gateway after deploy                       | Container down OR `proxy_pass` port doesn't match compose |
| `duplicate "map" directive` on `nginx -t`          | Same `map` block in both vhosts — see section above       |
| Cert renewal fails                                 | `/var/www/certbot` not writable by certbot user           |
| Slow dashboard renders time out                    | `proxy_read_timeout` too low for heavy LogsQL queries     |
