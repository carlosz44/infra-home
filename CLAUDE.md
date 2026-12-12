# infra-home

Infrastructure for Carlos's Proxmox home server "Atlas", and the build and deploy pipeline every home app calls. Guests are named by their job, and a guest's Proxmox ID is 100 plus the last octet of its address: edge (131, Caddy), dns (132), hestia (140), jellyfin (141), apps (142, small apps), arr (143), lab (160).

Adds to `~/Dev/CLAUDE.md` and never contradicts it.

## Before any work

- Read `infra-home-decisions.md` in `~/Dev/dev-workspace/projects/infra-home/`. It says why the pipeline looks the way it does. Flag a conflict instead of re-arguing it.
- Real addresses, hostnames and the setup runbook live in `~/Dev/private-docs/infra-home/setup.md` and `~/Dev/private-docs/reference/servers.md`. The runbook says which steps are done.
- `README.md` has the picture, the workflow's inputs and secrets, and the guest commands. `apps/README.md` has the app conventions that `home-deploy` enforces.

## Commands

- `tests/run.sh`: the compose policy against real `docker compose config` output, `home-deploy`'s helpers and its whole flow, `new-vm.sh`, `data-disk.sh` and the guests' firewall files, with every outside command stubbed (`tests/stubs/`). Needs jq and the docker compose CLI, not the daemon.
- `tests/edge.sh`: edge's image pins, rendered compose file and Caddyfile, then its running stack with stand-ins, as the README's "Tests" describes. Needs Docker and jq.
- Lint, as CI runs it: `docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:v0.12.0 host/home-deploy host/*.sh proxmox/*.sh tests/*.sh tests/stubs/*` and `docker run --rm -v "$PWD:/repo" -w /repo rhysd/actionlint:1.7.12`.

## How it fits together

- An app repo calls `.github/workflows/deploy.yml@main`. Build pushes `ghcr.io/<owner>/<app>:<sha>-<run_number>-<run_attempt>`, the build tag, which deploy hands to `home-deploy`. Deploy joins the tailnet as an ephemeral `tag:ci` node through OIDC, then SSHes to the guest as `deploy`.
- Each app has its own deploy key, bound by a forced command to `sudo home-deploy <app> "<request>"`. That script is the only way from `deploy` to root.
- `home-deploy` checks the compose file with `host/policy.jq`, pulls with the job's short-lived token, runs the `backup` and `migrate` hooks, starts the stack, checks health on the local port, removes the app's builds except the running and previous ones, checks health through edge, and rolls back the containers on failure.
- Edge's Caddy routes each app's hostname to `<guest-ip>:<port>`. The Proxmox VM firewall lets only edge reach the app ports, because Docker bypasses ufw.
- Edge runs `edge/` from a read-only clone at `/opt/infra-home`, with real values only in `edge/.env` there. A merged change reaches it by hand: `git pull`, then the compose commands in the README's "On edge".
- A guest whose data lives on its own disk, like hestia, gets it as `scsi1` from `new-vm.sh`'s sixth argument, and `host/data-disk.sh` mounts it at `/srv/<app>` before `install-deploy.sh`. A rebuild parks that disk on a placeholder VM first, because `qm destroy` deletes every attached disk.
- Edge also runs cloudflared and Pocket ID. The tunnel reaches Caddy only on `:8443`, which trusts `Cf-Connecting-Ip` from cloudflared's fixed address alone, and serves only `familia` and `auth`.

## Guardrails

- **This repo is public.** Commit no IPs, hostnames, tailnet names, GitHub ids or keys. Use `<apps-ip>`, `home.<domain>` and `.env` placeholders. Real values come in through `.env` files on the hosts and GitHub secrets.
- Ask Carlos before running any command on Atlas or a guest, and say which containers restart. Never change the MikroTik router.
- No CI runner and no deploy key ever lives on edge. Edge changes are applied by hand.
- Docker runs as root through `sudo -i`, and nobody joins the `docker` group.
- Never print secrets: don't read `.env` files, and run `docker inspect` only with a `--format` that leaves out the environment. `home-deploy` runs `docker compose config` internally and prints only policy violations, so keep it that way.
- Every caller pins `@main`, so a change to the workflow's inputs or to `home-deploy`'s requests reaches every app on its next push. Keep both backward compatible, or change every caller in the same piece of work.
- A new rule in `policy.jq` gets a case in `tests/fixtures/bad.yaml` and a line in `tests/run.sh`. A new convention gets a line in `apps/README.md`.

## Definition of done

- `tests/run.sh`, shellcheck and actionlint pass.
- `apps/registry.conf`, `apps/README.md` and the runbook in `private-docs/infra-home/setup.md` match the change.
