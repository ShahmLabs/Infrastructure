# Infrastructure

Docker Compose stacks and service configuration for the homelab, including Dashboarr and PocketRisu.

Each directory under [Compose](Compose) contains a service definition, overrides or supporting files. Start with the README for [Dashboarr](Compose/dashboarr) or [PocketRisu](Compose/pocketrisu). Other stacks include [Open WebUI](Compose/open-webui), [Uptime Kuma](Compose/uptime-kuma) and [WUD](Compose/wud).

Review host paths, external networks and required environment variables before running a stack. Validate the chosen configuration with `docker compose config --quiet`. Keep local environment files and generated Dockge stacks outside Git. The public snapshot excludes protected WUD overlays.
