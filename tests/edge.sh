#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# Tests for edge: builds its image and checks the pins. Needs Docker.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
edge=$root/edge
image="edge-test-caddy"
failures=0

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

docker build --quiet --tag "$image" "$edge" >/dev/null

semver='^v?[0-9]+\.[0-9]+\.[0-9]+$'
builder=$(sed -n 's/^FROM caddy:\(.*\)-builder AS builder$/\1/p' "$edge/Dockerfile")
runtime=$(sed -n 's/^FROM caddy:\(.*\)-alpine$/\1/p' "$edge/Dockerfile")
module=$(sed -n 's|.*--with github.com/caddy-dns/cloudflare@\(.*\)$|\1|p' "$edge/Dockerfile")
modules=$(docker run --rm "$image" caddy list-modules --skip-standard)

check "pins: the builder names an exact Caddy version" '[[ $builder =~ $semver ]]'
check "pins: the runtime image names the builder's version" '[[ $runtime == "$builder" ]]'
check "pins: the Cloudflare DNS module names an exact version" '[[ $module =~ $semver ]]'
check "modules: the only module added is Cloudflare's DNS provider" '[[ $(grep -E "^[a-z0-9_]+(\.[a-z0-9_]+)+$" <<<"$modules") == dns.providers.cloudflare ]]'

if ((failures)); then
  printf '%d failed\n' "$failures"
  exit 1
fi
echo "all passed"
