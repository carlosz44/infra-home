# Apps

`registry.conf` lists every app on the home server: the guest it runs on, the host port its web entry point publishes, and its health path. `home-deploy` refuses an app that isn't listed, a guest that doesn't match, and a port that isn't the app's. A `-` means not set yet, and such an app can't deploy.

Ports on the apps guest: 3001 to 3005 for apps, 3006 to 3010 spare. The Proxmox firewall lets only edge reach 3001 to 3010.

Hestia runs alone on the `hestia` guest, on port 8080, which the Proxmox firewall opens to edge only. Its data lives on a data disk mounted at `/srv/hestia` by `host/data-disk.sh`, so a rebuild can keep the data (the README's "On a guest" says how), and Docker starts only once the disk is mounted.

## Conventions

`home-deploy` checks these against `docker compose config` before every deploy, and refuses the deploy when one breaks.

- One Compose project per app in `/srv/<app>`, with `name: <app>` in the file.
- Only the web entry point publishes a port, the registry's. Databases and workers publish nothing.
- Every service has a `mem_limit` (or `deploy.resources.limits.memory`) and json-file logging with `max-size` and `max-file`.
- Images come from the registry. No `build`. The app's own images use `${IMAGE_TAG}`, which is how `home-deploy` tells them from third-party images when it removes old builds.
- No `privileged`, `cap_add`, `devices`, `security_opt`, host namespaces, `volumes_from` or `external_links`.
- Bind mounts and file secrets stay inside `/srv/<app>`. Named volumes and networks belong to the project, never `external`.
- Each app brings its own database container. No Caddy inside the app: edge's Caddy routes `<app-host>.home.<domain>` to `<apps-ip>:<port>`.

## Deploy hooks

Two optional services under `profiles: [deploy]`. A plain `docker compose up` never starts them.

- `backup`: runs before every deploy except the first. A failure stops the deploy before anything changes.
- `migrate`: runs after the backup, with the new image. A failure stops the deploy and the old containers keep serving.

Write migrations so the previous version still runs against the new schema (expand, then contract in a later deploy). A rollback restores containers, never data.

## Adding an app

1. Add a row to `registry.conf` and merge it.
2. On the guest, as root: `git -C /opt/infra-home pull && /opt/infra-home/host/install-deploy.sh`.
3. Add a deploy key for the app with `host/add-deploy-key.sh`.
4. Add the app's host block to `edge/caddy/Caddyfile`, merge it, and apply it on edge as the README's "On edge" says.
5. In the app repo, call `.github/workflows/deploy.yml` from this repo (see the README) and set the secrets.
