# Infrastructure

Docker Compose stacks and service configuration for the homelab, including Dashboarr and PocketRisu.

Each directory under [Compose](Compose) contains a service definition, overrides or supporting files. Start with the README for [Dashboarr](Compose/dashboarr) or [PocketRisu](Compose/pocketrisu). Other stacks include [Open WebUI](Compose/open-webui), [Uptime Kuma](Compose/uptime-kuma) and [WUD](Compose/wud).

Review host paths, external networks and required environment variables before running a stack. Validate the chosen configuration with `docker compose config --quiet`. Keep local environment files and generated Dockge stacks outside Git. The public snapshot excludes protected WUD overlays.

## Check a stack before deployment

Select the base file first and supply overlays in deployment order. For example, to validate the WhisperSubs worker with its optional chunk proxy, run this from the checkout root.

~~~powershell
cd Compose/whispersubs-worker
docker compose -f compose.yaml -f compose.chunk.yaml config --quiet
~~~

This checks the merged configuration without starting containers. Review bind mounts and the [admission policy](Compose/whispersubs-worker/whisper_admission.py) on the target machine before deploying.
