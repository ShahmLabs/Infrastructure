# Infrastructure

Docker Compose stacks and service configuration for the homelab, including Dashboarr and Open WebUI.

Each directory under [Compose](Compose) contains a service definition, overrides or supporting files. Start with the README for [Dashboarr](Compose/dashboarr). Other stacks include [Open WebUI](Compose/open-webui), [Uptime Kuma](Compose/uptime-kuma) and [WUD](Compose/wud).

Review host paths, external networks and required environment variables before running a stack. Validate the chosen configuration with `docker compose config --quiet`. Keep local environment files and generated Dockge stacks outside Git. The public snapshot excludes protected WUD overlays.

## Dockge Compose plugin

Dockge needs Docker Compose v5.7.1 to preserve the PostgreSQL DNS settings when it imports the database stack. Place the [Linux x86-64 plugin](https://github.com/docker/compose/releases/download/v5.7.1/docker-compose-linux-x86_64) at `Compose/dockge/cli-plugins/docker-compose-v5.7.1` on the host. Verify SHA-256 `af426722a8af5de812fcee30cc1c39f0639f5f723cbadefb25e5d4db054064cf` before starting Dockge. The container mounts the executable read-only.

## Check a stack before deployment

Select the base file first and supply overlays in deployment order. For example, to validate the WhisperSubs worker with its optional chunk proxy, run this from the checkout root.

~~~powershell
cd Compose/whispersubs-worker
docker compose -f compose.yaml -f compose.chunk.yaml config --quiet
~~~

This checks the merged configuration without starting containers. Review bind mounts and the [admission policy](Compose/whispersubs-worker/whisper_admission.py) on the target machine before deploying.

Configure the proxy bind address in [the proxy environment file](Compose/nginx-proxy-manager/.env.example) before running Compose. WUD keeps its Compose overlays together, with [operations](Compose/wud/operations), [checks and reporting](Compose/wud/monitoring) and [task launchers](Compose/wud/launchers) alongside them.
