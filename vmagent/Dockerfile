# Bakes vmagent with the AIOps scrape config inside.
# See ../grafana/Dockerfile for the rationale (Dokploy 0.27.x bind-mount
# incompatibility). Per-client scrape-target edits happen on the client
# branch.
FROM victoriametrics/vmagent:v1.146.0

COPY prometheus.yml /etc/vmagent/prometheus.yml
