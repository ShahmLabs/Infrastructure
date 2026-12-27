# Dashboarr

This Compose file runs the Dashboarr backend with a persistent data volume.

Set `CONFIG_ENCRYPTION_KEY` and `WEB_UI_PASSWORD` in your local environment. Keep the encryption key stable across deployments. Update `PUBLIC_URL` and the certificate mount in [compose.yaml](compose.yaml) for your host.

The stack expects the external Docker network `homelab-network`. Run `docker compose config --quiet` in this folder to validate the configuration without starting the service.
