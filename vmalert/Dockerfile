# Bakes vmalert with the AIOps rule files inside.
# See ../grafana/Dockerfile for the rationale (Dokploy 0.27.x bind-mount
# incompatibility). Per-client rule tweaks happen on the client branch.
FROM victoriametrics/vmalert:v1.146.0

COPY rules /etc/vmalert/rules
