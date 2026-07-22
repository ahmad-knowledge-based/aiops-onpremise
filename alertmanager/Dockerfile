# Bakes Alertmanager with the AIOps config inside, and adds a small shim
# entrypoint that materializes secrets from env vars into the file paths
# referenced by alertmanager.yml's *_file: directives.
#
# Why the entrypoint shim:
#   Alertmanager does NOT expand env vars in its config file. The
#   canonical way to inject secrets is via `bot_token_file:` and
#   `smtp_auth_password_file:`. In native dev we mount real files. On
#   Dokploy 0.27.x neither bind mounts nor File Mount-into-arbitrary-paths
#   work, so the only path left is: env vars (Dokploy Environment tab) →
#   entrypoint writes them to /etc/alertmanager/secrets/ at start → the
#   baked-in alertmanager.yml reads them via *_file: as usual.
FROM prom/alertmanager:v0.33.0

USER root

# The secrets dir must be writable by the runtime user (nobody, uid 65534).
RUN mkdir -p /etc/alertmanager/secrets \
 && chown -R nobody:nobody /etc/alertmanager/secrets

COPY --chown=nobody:nobody alertmanager.yml.tmpl /etc/alertmanager/alertmanager.yml.tmpl
COPY --chown=nobody:nobody entrypoint.sh /entrypoint.sh
# Explicit chmod (instead of COPY --chmod=…) to keep the build BuildKit-free
# — Dokploy's bundled builder doesn't always have BuildKit enabled.
RUN chmod 755 /entrypoint.sh

# /etc/alertmanager must be writable by `nobody` so the entrypoint can
# render the .tmpl → alertmanager.yml at every container start.
RUN chown nobody:nobody /etc/alertmanager

USER nobody

ENTRYPOINT ["/entrypoint.sh"]
CMD ["--config.file=/etc/alertmanager/alertmanager.yml", \
     "--storage.path=/alertmanager", \
     "--web.listen-address=:9093"]
