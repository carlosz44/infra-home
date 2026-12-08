#!/usr/bin/env bash
# Sets up deploys on an app guest: the deploy user, home-deploy and a /srv/<app> folder
# for every registry row whose guest is this host's name. Run as root from a checkout of
# infra-home, after install-docker.sh. Safe to re-run after a git pull.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
guest=$(hostname -s)
command -v docker >/dev/null || { echo "Docker is missing: run host/install-docker.sh first" >&2; exit 1; }

apt-get install -y -qq jq curl

if ! id deploy >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash deploy
fi
passwd -l deploy >/dev/null

install -d -m 755 /usr/local/lib/home-deploy /etc/home-deploy
install -m 755 "$here/host/home-deploy" /usr/local/sbin/home-deploy
install -m 644 "$here/host/policy.jq" /usr/local/lib/home-deploy/policy.jq
install -m 644 "$here/apps/registry.conf" /etc/home-deploy/registry.conf

install -m 440 "$here/host/sudoers" /etc/sudoers.d/home-deploy.tmp
visudo -cqf /etc/sudoers.d/home-deploy.tmp
mv /etc/sudoers.d/home-deploy.tmp /etc/sudoers.d/home-deploy

install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
touch /home/deploy/.ssh/authorized_keys
chown deploy:deploy /home/deploy/.ssh/authorized_keys
chmod 600 /home/deploy/.ssh/authorized_keys

while read -r app g _; do
  [[ -z $app || $app == \#* || $g != "$guest" ]] && continue
  install -d -m 750 "/srv/$app"
  echo "/srv/$app ready"
done <"$here/apps/registry.conf"
