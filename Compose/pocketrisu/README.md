# PocketRisu

This stack runs PocketRisu with two startup patches for scene memory and WebView scrolling.

Keep [scene-memory.cjs](scene-memory.cjs) and [webview-scroll.cjs](webview-scroll.cjs) beside [compose.yaml](compose.yaml). Compose mounts both scripts read-only and runs them before starting the server.

The stack requires the external Docker network `homelab-network` and binds to `127.0.0.1:6001`. Run `docker compose config --quiet` here to validate the stack. The [Android client](https://github.com/ShahmLabs/PocketRisu-Android) is maintained separately.
