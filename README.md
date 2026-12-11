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
- `host/`: what an app guest runs: `home-deploy`, its compose policy, and the install scripts
- `proxmox/`: the Debian 13 cloud-init template, a script that creates a guest from it, and the apps guest's firewall
- `edge/`: edge's Caddy, built with the Cloudflare DNS module and run from a clone on edge, every address and name in `edge/.env`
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
```

Inputs: `app` (required), `compose-file`, `context`, `dockerfile`, `image` (default `ghcr.io/<calling repo>`), `platforms`, `config` (non-secret `.env` lines) and `deploy`. Secrets are passed by name. The image is pushed with its build tag, `<sha>-<run_number>-<run_attempt>`, and `latest`, so a re-run never replaces an image. The compose file should use `${IMAGE_TAG}`, which the deploy sets to the build tag. Re-running only the deploy job deploys the same build again. The workflow outputs `image` and `tag`.

The deploy job runs only on the caller's `main`: the Tailscale trust credential accepts GitHub tokens whose subject is `repo:carlosz44/*:ref:refs/heads/main` and whose `job_workflow_ref` is this workflow on `main`. Each caller passes the credential's client ID and audience as the `TS_CLIENT_ID` and `TS_AUDIENCE` secrets. Tailscale doesn't treat them as secret, but kept out of this public workflow, a stranger who calls it has no credential to try, and public logs mask them.

## On a guest

```sh
git clone https://github.com/carlosz44/infra-home /opt/infra-home
/opt/infra-home/host/install-docker.sh
/opt/infra-home/host/install-deploy.sh
/opt/infra-home/host/add-deploy-key.sh <app> <public-key-file>
```

`home-deploy` runs as root through `sudo`, and only through the deploy user's forced command, one key per app. It keeps the previous compose file and `.env` in `/srv/<app>/.deploy/prev`, rolls back when the new version fails its health check, and `sudo home-deploy <app> rollback` swaps back by hand. Once the new version is healthy on the guest, it removes the app's other builds, keeping the running and previous ones, then dangling images. A removal that fails is named in the output and doesn't fail the deploy. Other apps' images and third-party images stay. `sudo home-deploy <app> status` shows the running tag and the last deploys.

## On edge

Edge runs `edge/` from a read-only clone at `/opt/infra-home`. Real values live only in `edge/.env` there, which git ignores. Copy it from `edge/.env.example`, fill it in and `chmod 600` it. No key and no runner live on edge, so a merged change reaches it by hand, as root in `/opt/infra-home/edge`:

```sh
git -C /opt/infra-home pull
docker compose up -d --build
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

`up` rebuilds and restarts only what changed. The reload makes Caddy read a changed Caddyfile without a restart, and keeps the running config if the new one doesn't load. Compose mounts the whole `edge/caddy/` folder, because a single bind-mounted file keeps showing the old file after `git pull` replaces it.

## Tests

`tests/run.sh` needs bash, jq and the docker compose CLI (no daemon). `tests/edge.sh` needs Docker and jq: it builds edge's image, checks its pins, validates the Caddyfile with the test values in `tests/edge/env` and checks the rendered compose file. Then it runs edge's stack as project `edge-test` with the override `tests/edge/compose.yaml`, which publishes no ports, has Caddy use its internal CA (`EDGE_TLS=tls_internal`), runs the real Pocket ID, puts a curl stand-in at cloudflared's address, and adds a stand-in upstream and a LAN client. Production leaves `EDGE_TLS` unset, so every site gets its certificate through the DNS challenge.
