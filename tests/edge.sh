#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# Tests for edge: builds its image, checks the pins, validates the Caddyfile, then runs the stack with stand-ins. Needs Docker.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
edge=$root/edge
image="edge-test-caddy"
home=$(sed -n 's/^HOME_DOMAIN=//p' "$root/tests/edge/env")
failures=0

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

compose() {
  docker compose -p edge-test -f "$edge/compose.yaml" -f "$root/tests/edge/compose.yaml" \
    --env-file "$root/tests/edge/env" "$@"
}

tmp=$(mktemp -d)
trap 'compose down --volumes --remove-orphans >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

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

validate() {
  docker run --rm --env-file "$root/tests/edge/env" -v "$1:/etc/caddy:ro" "$image" \
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >"$tmp/validate.log" 2>&1
}

if validate "$edge/caddy"; then
  pass "caddyfile: validates with the test values"
else
  fail "caddyfile: validates with the test values"
  cat "$tmp/validate.log"
fi

docker run --rm --env-file "$root/tests/edge/env" -v "$edge/caddy:/etc/caddy:ro" "$image" \
  caddy adapt --config /etc/caddy/Caddyfile --adapter caddyfile >"$tmp/adapted.json" 2>/dev/null
check "caddyfile: without EDGE_TLS, certificates come only from the DNS challenge" 'grep -q "\"name\":\"cloudflare\"" "$tmp/adapted.json" && ! grep -q "\"module\":\"internal\"" "$tmp/adapted.json"'

mkdir "$tmp/broken"
cp "$edge/caddy/Caddyfile" "$tmp/broken/Caddyfile"
printf '\nbroken.example.test {\n\tno_such_directive\n}\n' >>"$tmp/broken/Caddyfile"
check "caddyfile: an unknown directive fails validation" '! validate "$tmp/broken" && grep -q no_such_directive "$tmp/validate.log"'

docker compose -f "$edge/compose.yaml" --env-file "$root/tests/edge/env" config --format json >"$tmp/rendered.json"
rendered() { jq -r "$1" "$tmp/rendered.json"; }
published=$(rendered '[.services | to_entries[] | .key as $service | .value.ports[]? | "\($service) \(.published)->\(.target)/\(.protocol)"] | sort | join(", ")')
check "compose: only Caddy publishes ports, 80 and 443" '[[ $published == "caddy 443->443/tcp, caddy 80->80/tcp" ]]'
check "compose: cloudflared's image names an exact version" '[[ $(rendered .services.cloudflared.image) =~ ^cloudflare/cloudflared:[0-9]+\.[0-9]+\.[0-9]+$ ]]'
check "compose: cloudflared runs the tunnel from its token" '[[ $(rendered ".services.cloudflared.command | join(\" \")") == "tunnel --no-autoupdate run" && $(rendered .services.cloudflared.environment.TUNNEL_TOKEN) == "$(sed -n "s/^TUNNEL_TOKEN=//p" "$root/tests/edge/env")" ]]'

# Each request reaches Caddy by its service name, on the URL's own port.
lan_curl() { compose exec -T lan curl -sk --max-time 5 --connect-to ::caddy: "$@"; }

header() {
  tr -d '\r' <"$1" | awk -v name="$2" 'NF == 0 { exit } tolower($1) == tolower(name) ":" { sub(/^[^:]*: */, ""); print }'
}

compose down --volumes --remove-orphans >/dev/null 2>&1
if ! compose up --detach --no-build --quiet-pull >"$tmp/up.log" 2>&1; then
  cat "$tmp/up.log"
  fail "stack: starts"
  exit 1
fi

for _ in $(seq 30); do
  lan_curl --fail --output /dev/null "https://shed.$home/" && break
  sleep 1
done

tunnel_address=$(compose exec -T cloudflared hostname -i | tr -d '\r') || true
check "stack: the tunnel's stand-in runs at cloudflared's address" '[[ -n $tunnel_address && $tunnel_address == "$(rendered .services.cloudflared.networks.default.ipv4_address)" ]]'

lan_curl -i "https://shed.$home/" >"$tmp/shed" || true
check "shed: answers through :443 from its upstream" 'grep -q "^x-via-tunnel:" "$tmp/shed"'
check "shed: edge adds no security headers and keeps the upstream's X-Frame-Options" '[[ -z $(header "$tmp/shed" Strict-Transport-Security)$(header "$tmp/shed" X-Content-Type-Options)$(header "$tmp/shed" Referrer-Policy) && $(header "$tmp/shed" X-Frame-Options) == SAMEORIGIN ]]'

if ((failures)); then
  printf '%d failed\n' "$failures"
  compose logs caddy | tail -20
  exit 1
fi
echo "all passed"
