# infra-home

Infrastructure and the deploy pipeline for a Proxmox home server. Apps build their image in GitHub Actions, push it to GHCR, and a GitHub-hosted runner joins the tailnet to tell the target guest to pull and start it.

```
app repo ──calls──► .github/workflows/deploy.yml (this repo)
                     build job: docker build ─► ghcr.io/<owner>/<app>:<build tag>
                     deploy job: join tailnet as tag:ci (OIDC, no stored secret)
                                 ssh deploy@<guest> ─► forced command: home-deploy <app> "<request>"
                                                        check compose ─► pull ─► backup ─► migrate ─► up ─► health ─► clean-up
browser ──► edge (Caddy, *.home.<domain>) ──► <guest>:<port> (Proxmox firewall: edge only)
```

## Layout

- `.github/workflows/deploy.yml`: the reusable build and deploy workflow every app calls
- `.github/workflows/check.yml`: shellcheck, actionlint, `tests/run.sh` and `tests/edge.sh`
- `apps/`: the registry of apps, guests and ports, and the conventions every app follows
- `host/`: what an app guest runs: `home-deploy`, its compose policy, the install scripts, and `data-disk.sh` for a guest whose data lives on its own disk
- `proxmox/`: the Debian 13 cloud-init template, `new-vm.sh`, which creates a guest from it with an optional data disk, and each guest's firewall (`apps.fw`, `hestia.fw`)
- `.github/dependabot.yml`: weekly updates for edge's images
- `edge/`: what edge runs from a clone: Caddy built with the Cloudflare DNS module, cloudflared and Pocket ID, every outside address and name in `edge/.env`
- `tailscale/policy.hujson`: the tags and grants the pipeline needs

## Calling the workflow

```yaml
jobs:
  test:
    uses: ./.github/workflows/ci.yml

  deploy:
    needs: test
    uses: carlosz44/infra-home/.github/workflows/deploy.yml@main
    permissions:
      contents: read
      packages: write
      id-token: write
    with:
      app: my-app                       # its row in apps/registry.conf
      compose-file: deploy/compose.yaml
      deploy: ${{ vars.DEPLOY_ENABLED == 'true' }}
      config: |
        NODE_ENV=production
    secrets:
      TS_CLIENT_ID: ${{ secrets.TS_CLIENT_ID }}               # the Tailscale trust credential's client ID
      TS_AUDIENCE: ${{ secrets.TS_AUDIENCE }}                 # and its audience
      DEPLOY_HOST: ${{ secrets.DEPLOY_HOST }}                 # the guest's MagicDNS name
      DEPLOY_SSH_KEY: ${{ secrets.DEPLOY_SSH_KEY }}           # the app's deploy key
      DEPLOY_KNOWN_HOSTS: ${{ secrets.DEPLOY_KNOWN_HOSTS }}   # the guest's host key
      APP_URL: ${{ secrets.APP_URL }}                         # https://<app-host>.home.<domain>, checked through edge
      ENV_FILE: ${{ secrets.ENV_FILE }}                       # the app's secret .env lines
      DOCKERHUB_USERNAME: ${{ secrets.DOCKERHUB_USERNAME }}   # optional: the Docker Hub account pulls go through
      DOCKERHUB_TOKEN: ${{ secrets.DOCKERHUB_TOKEN }}         # and its read-only token
```

Inputs: `app` (required), `compose-file`, `context`, `dockerfile`, `image` (default `ghcr.io/<calling repo>`), `platforms`, `config` (non-secret `.env` lines) and `deploy`. Secrets are passed by name. The image is pushed with its build tag, `<sha>-<run_number>-<run_attempt>`, and `latest`, so a re-run never replaces an image. The compose file should use `${IMAGE_TAG}`, which the deploy sets to the build tag. Re-running only the deploy job deploys the same build again. The workflow outputs `image` and `tag`.

With `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`, the build logs in to Docker Hub before setting up buildx, whose own image comes from there, so every pull goes through that account. Without them, pulls use the runner's own Docker Hub login. The token needs only the "Repo Public Read-only" permission. This repo's Check workflow logs in the same way, from its own secrets.

The deploy job runs only on the caller's `main`: the Tailscale trust credential accepts GitHub tokens whose subject is `repo:carlosz44/*:ref:refs/heads/main` and whose `job_workflow_ref` is this workflow on `main`. Each caller passes the credential's client ID and audience as the `TS_CLIENT_ID` and `TS_AUDIENCE` secrets. Tailscale doesn't treat them as secret, but kept out of this public workflow, a stranger who calls it has no credential to try, and public logs mask them.

## On a guest

```sh
git clone https://github.com/carlosz44/infra-home /opt/infra-home
/opt/infra-home/host/install-docker.sh
/opt/infra-home/host/install-deploy.sh
/opt/infra-home/host/add-deploy-key.sh <app> <public-key-file>
```

A guest whose data lives on its own disk, like `hestia`, is created with `new-vm.sh`'s sixth argument, the data disk's size in GiB, which Proxmox adds as `scsi1` with the system disk's options. On the guest, `data-disk.sh <app>` runs after `install-docker.sh` and before `install-deploy.sh`. It formats a blank disk as ext4 or keeps an ext4 one, mounts it at `/srv/<app>` by UUID with `nofail`, locks the empty mount point, and makes Docker require the mount. A guest that boots without the disk still answers SSH, but Docker stays down and nothing lands on the system disk. It refuses anything it would have to overwrite, and a second run changes nothing.

`qm destroy` deletes every disk attached to the VM. To rebuild such a guest and keep its data, first move its data disk to a stopped placeholder VM with `qm disk move <id> scsi1 --target-vmid <placeholder> --target-disk scsi1`. Recreate the guest without the sixth argument, stop it, move the disk back the same way, start it and run `data-disk.sh <app>` again.

`home-deploy` runs as root through `sudo`, and only through the deploy user's forced command, one key per app. It keeps the previous compose file and `.env` in `/srv/<app>/.deploy/prev`, rolls back when the new version fails its health check, and `sudo home-deploy <app> rollback` swaps back by hand. Once the new version is healthy on the guest, it removes the app's other builds, keeping the running and previous ones, then dangling images. A removal that fails is named in the output and doesn't fail the deploy. Other apps' images and third-party images stay. `sudo home-deploy <app> status` shows the running tag and the last deploys, or says the app is not deployed yet.

## On edge

```
LAN ──────────────────────────────────► Caddy :443  ─┬─► *.home.<domain>  ─► jellyfin, atlas, shed
                                                      ├─► familia.<domain> ─► <hestia-ip>:8080
                                                      └─► auth.<domain>    ─► pocket-id:1411
internet ─► Cloudflare ─► cloudflared ─► Caddy :8443 ─┬─► familia.<domain> ─► <hestia-ip>:8080
                                                      └─► auth.<domain>    ─► pocket-id:1411
```

Edge runs three containers from `edge/`:

- `caddy` publishes 80 and 443 to the LAN. Its `:8443` listener exists only on edge's Docker network, for cloudflared.
- `cloudflared` runs the remotely managed tunnel from `TUNNEL_TOKEN`, with no ports. Each of the tunnel's public hostnames points at `https://caddy:8443`, with that hostname as its Origin Server Name and TLS verification on. Without the name, cloudflared asks Caddy for a certificate for `caddy`, which it doesn't have.
- `pocket-id` is the passkey sign-in for Hestia and Cloudflare Access. Its data lives in the named volume `pocket_id_data`, which Proxmox's nightly backup of edge covers. Its encryption key lives in `edge/.env`, never in git. Keep a copy of the key outside edge, because a restored volume can't be read without it.

| Site | Listeners | Upstream | What edge adds |
|---|---|---|---|
| `*.home.<domain>` | 443 | jellyfin, atlas, shed | nothing |
| `familia.<domain>` | 443, 8443 | `<hestia-ip>:8080` | security headers. `X-Via-Tunnel: 1` on 8443, removed on 443 |
| `auth.<domain>` | 443, 8443 | `pocket-id:1411` | security headers. `/api/admin` and below answer 404 on 8443 |

Caddy and cloudflared have fixed addresses on edge's Docker network, set once at the top of `edge/compose.yaml`. On `:8443`, Caddy takes the visitor's address from `Cf-Connecting-Ip` only when the request comes from cloudflared's address. `:443` trusts no proxy. Every `familia` and `auth` proxy sends that address as `X-Forwarded-For`, the site's name as `X-Forwarded-Host` and `https` as `X-Forwarded-Proto`, and drops the client's `X-Forwarded-Port`, `X-Forwarded-Prefix`, `X-Real-IP`, `Forwarded` and `Cf-Connecting-Ip`, since Hestia and Pocket ID trust what Caddy sends. Pocket ID trusts only Caddy's address. The security headers are HSTS, `nosniff`, `X-Frame-Options: DENY` and `Referrer-Policy: strict-origin-when-cross-origin`, and they replace the upstream's own.

Pocket ID makes its first visitor the admin. Start it with no tunnel route for `auth.<domain>`, create the admin over the LAN in the same sitting, and add the route after. Starting it again from empty means stopping cloudflared first, for the same reason. An admin locked out of every passkey gets a one-time sign-in link from `docker compose exec pocket-id /app/pocket-id one-time-access-token <username>`.

Pocket ID's look is in this repo, so one started from empty keeps it: `APP_NAME` and `APPEARANCE` in `edge/compose.yaml`, and the logo, background and title font in `edge/pocket-id/`. The Appearance tab in its admin pages only previews changes, and its copy button gives the JSON for `APPEARANCE`. An app's own logo has no such setting. It is uploaded by hand to the app's client, for light and dark, and Hestia's is `edge/pocket-id/hestia.svg`.

Edge runs `edge/` from a read-only clone at `/opt/infra-home`. Real values live only in `edge/.env` there, which git ignores. Copy it from `edge/.env.example`, fill it in and `chmod 600` it. No key and no runner live on edge, so a merged change reaches it by hand, as root in `/opt/infra-home/edge`, naming the services to apply:

```sh
git -C /opt/infra-home pull
docker compose up -d --build caddy pocket-id
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

Add `cloudflared` to the `up` line once `edge/.env` has its token. Without it, cloudflared would restart over and over. `up` rebuilds and restarts only what changed. A change to a service's environment recreates it, and recreating Caddy blinks every site. The reload makes Caddy read a changed Caddyfile without a restart, and keeps the running config if the new one doesn't load. Compose mounts the whole `edge/caddy/` folder, because a single bind-mounted file keeps showing the old file after `git pull` replaces it.

A new Pocket ID version can mark its data so that an older one won't start on it, and neither `ALLOW_DOWNGRADE` nor importing an export undoes that. So a version change starts with a copy of the stopped volume:

```sh
git -C /opt/infra-home pull
docker compose pull pocket-id
docker compose stop pocket-id
tar -C "$(docker volume inspect --format '{{.Mountpoint}}' edge_pocket_id_data)" -czf /root/pocket-id-data.tgz .
docker compose up -d pocket-id
```

Going back means the old image with that copy in an emptied volume.

## Tests

`tests/run.sh` needs bash, jq and the docker compose CLI (no daemon). `tests/edge.sh` needs Docker and jq: it builds edge's image, checks its pins, validates the Caddyfile with the test values in `tests/edge/env` and checks the rendered compose file. Then it runs edge's stack as project `edge-test` with the override `tests/edge/compose.yaml`, which publishes no ports, has Caddy use its internal CA (`EDGE_TLS=tls_internal`), runs the real Pocket ID, puts a curl stand-in at cloudflared's address, and adds a stand-in upstream and a LAN client. Production leaves `EDGE_TLS` unset, so every site gets its certificate through the DNS challenge.
