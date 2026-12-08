#!/usr/bin/env bash
# Installs Docker Engine from Docker's apt repo on a Debian guest. Run as root. Safe to re-run.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. /etc/os-release
[[ $ID == debian ]] || { echo "this script is for Debian, found $ID" >&2; exit 1; }

apt-get update -qq
apt-get install -y -qq ca-certificates curl
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $VERSION_CODENAME
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF
apt-get update -qq
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

install -d -m 755 /etc/docker
if ! cmp -s "$here/daemon.json" /etc/docker/daemon.json; then
  install -m 644 "$here/daemon.json" /etc/docker/daemon.json
  systemctl restart docker
fi
docker version --format 'Docker {{.Server.Version}}'
