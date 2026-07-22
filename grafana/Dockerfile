# Bakes Grafana with the AIOps provisioning + dashboard files inside.
#
# Why this exists:
#   Native `docker-compose.yml` bind-mounts ./grafana/provisioning and
#   ./grafana/dashboards into the upstream image, which is fast for local
#   iteration. Dokploy 0.27.x can't honor those bind mounts (no Mount
#   Path field), so for Dokploy we bake the same files into a custom
#   image. Per-client customization happens by editing the JSON on the
#   client's git branch → push → Dokploy rebuilds.
#
# The VictoriaLogs datasource plugin is pulled at runtime by Grafana
# itself via GF_INSTALL_PLUGINS (set in docker-compose.dokploy.yml).
FROM grafana/grafana-oss:13.0.2

# Provisioning runs at every container start; dashboards are loaded from
# /var/lib/grafana/dashboards per provisioning/dashboards/default.yml.
COPY --chown=472:0 provisioning /etc/grafana/provisioning
COPY --chown=472:0 dashboards   /var/lib/grafana/dashboards

# ─── White-label (OSS): FAVICON ONLY ──────────────────────────────────────
# Grafana 13 compiles the login/nav LOGO and the "Welcome to Grafana" text
# into its frontend JS bundle, so overlaying public/img/grafana_icon.svg etc.
# is a NO-OP for the UI logo — that's why first-class logo branding is a
# Grafana Enterprise feature. What OSS *does* honor via file overlay is the
# favicon, served through the [[.FavIcon]] / [[.AppleTouchIcon]] templates →
# public/img/. The home page is rebranded separately by welcome.json (a
# dashboard), not here. So we overlay ONLY the favicon.
#
# Regenerate after editing branding/icon.svg for your own brand:
#   rsvg-convert -w 32  -h 32  grafana/branding/icon.svg -o grafana/branding/fav32.png
#   rsvg-convert -w 180 -h 180 grafana/branding/icon.svg -o grafana/branding/apple-touch-icon.png
COPY --chown=472:0 branding/fav32.png             /usr/share/grafana/public/img/fav32.png
COPY --chown=472:0 branding/apple-touch-icon.png  /usr/share/grafana/public/img/apple-touch-icon.png
