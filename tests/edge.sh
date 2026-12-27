#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# Tests for edge: builds its image, checks the pins, the rendered compose file and the Caddyfile, then runs the stack with stand-ins. Needs Docker and jq.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
edge=$root/edge
image="edge-test-caddy"
export EDGE_TEST_IMAGE=$image
env_file=$root/tests/edge/env
value() { sed -n "s/^$1=//p" "$env_file"; }
home=$(value HOME_DOMAIN)
familia=$(value FAMILIA_NAME)
auth=$(value AUTH_NAME)
failures=0

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

compose() {
  docker compose -p edge-test -f "$edge/compose.yaml" -f "$root/tests/edge/compose.yaml" \
    --env-file "$env_file" "$@"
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

docker compose -f "$edge/compose.yaml" --env-file "$env_file" config --format json >"$tmp/rendered.json"
rendered() { jq -r "$1" "$tmp/rendered.json"; }
rendered '.services.caddy.environment | to_entries[] | "\(.key)=\(.value)"' >"$tmp/caddy.env"

published=$(rendered '[.services | to_entries[] | .key as $service | .value.ports[]? | "\($service) \(.published)->\(.target)/\(.protocol)"] | sort | join(", ")')
check "compose: only Caddy publishes ports, 80 and 443" '[[ $published == "caddy 443->443/tcp, caddy 80->80/tcp" ]]'
check "compose: cloudflared's image names an exact version" '[[ $(rendered .services.cloudflared.image) =~ ^cloudflare/cloudflared:[0-9]+\.[0-9]+\.[0-9]+$ ]]'
check "compose: cloudflared runs the tunnel from its token" '[[ $(rendered ".services.cloudflared.command | join(\" \")") == "tunnel --no-autoupdate run" && $(rendered .services.cloudflared.environment.TUNNEL_TOKEN) == "$(value TUNNEL_TOKEN)" ]]'
check "compose: Caddy trusts cloudflared's own address" '[[ $(rendered .services.caddy.environment.CLOUDFLARED_ADDRESS) == "$(rendered .services.cloudflared.networks.default.ipv4_address)" ]]'

pocket() { rendered ".services[\"pocket-id\"].$1"; }
check "compose: Pocket ID's image names an exact v3 release" '[[ $(pocket image) =~ ^ghcr\.io/pocket-id/pocket-id:v3\.[0-9]+\.[0-9]+$ ]]'
check "compose: Pocket ID's address is https on AUTH_NAME, with analytics off" '[[ $(pocket environment.APP_URL) == "https://$auth" && $(pocket environment.ANALYTICS_DISABLED) == true ]]'
check "compose: Pocket ID takes its encryption key from .env" '[[ $(pocket environment.ENCRYPTION_KEY) == "$(value POCKET_ID_ENCRYPTION_KEY)" ]]'
check "compose: Pocket ID trusts only Caddy's address as a proxy" '[[ $(pocket environment.TRUST_PROXY) == "$(rendered .services.caddy.networks.default.ipv4_address)" ]]'
check "compose: Pocket ID keeps its rate limits and trusts no platform header" '[[ $(pocket "environment | type == \"object\" and (has(\"TRUSTED_PLATFORM\") or has(\"DISABLE_RATE_LIMITING\") | not)") == true ]]'
check "compose: Pocket ID's data and cache are named volumes" '[[ $(pocket "volumes | map(select(.type == \"volume\") | .target) | sort | join(\" \")") == "/app/cache /app/data" ]]'

# Caddy reads the environment compose gives it in production, with the test values.
caddy_run() {
  local folder=$1
  shift
  docker run --rm --env-file "$tmp/caddy.env" -v "$folder:/etc/caddy:ro" "$image" \
    caddy "$@" --config /etc/caddy/Caddyfile --adapter caddyfile
}

if caddy_run "$edge/caddy" validate >"$tmp/validate.log" 2>&1; then
  pass "caddyfile: validates with the test values"
else
  fail "caddyfile: validates with the test values"
  cat "$tmp/validate.log"
fi

caddy_run "$edge/caddy" adapt >"$tmp/adapted.json" 2>"$tmp/adapt.log" || true
check "caddyfile: without EDGE_TLS, certificates come only from the DNS challenge" 'grep -q "\"name\":\"cloudflare\"" "$tmp/adapted.json" && ! grep -q "\"module\":\"internal\"" "$tmp/adapted.json"'

mkdir "$tmp/broken"
cp "$edge/caddy/Caddyfile" "$tmp/broken/Caddyfile"
printf '\nbroken.example.test {\n\tno_such_directive\n}\n' >>"$tmp/broken/Caddyfile"
check "caddyfile: an unknown directive fails validation" '! caddy_run "$tmp/broken" validate >"$tmp/validate.log" 2>&1 && grep -q no_such_directive "$tmp/validate.log"'

# Each request reaches Caddy by its service name, on the URL's own port.
from() {
  local client=$1
  shift
  compose exec -T "$client" curl -sk --max-time 5 --connect-to ::caddy: "$@"
}

# Reads curl -i output to the end, so pipefail never sees a SIGPIPE.
field() {
  tr -d '\r' <"$2" | awk -v part="$1" -v name="$3" 'NF == 0 { body = 1; next } (part == "body") == (body == 1) && tolower($1) == tolower(name) ":" { sub(/^[^:]*: */, ""); print }'
}
header() { field head "$@"; }
# The stand-in upstream writes the request headers it received into its body.
seen() { field body "$@"; }
from_upstream() { grep -q "^x-via-tunnel:" "$1"; }
security_headers() {
  [[ $(header "$1" Strict-Transport-Security) == "max-age=31536000" && $(header "$1" X-Content-Type-Options) == nosniff &&
    $(header "$1" X-Frame-Options) == DENY && $(header "$1" Referrer-Policy) == strict-origin-when-cross-origin ]]
}

compose down --volumes --remove-orphans >/dev/null 2>&1
if ! compose up --detach --no-build --quiet-pull >"$tmp/up.log" 2>&1; then
  cat "$tmp/up.log"
  fail "stack: starts"
  exit 1
fi

for url in "https://shed.$home/" "https://$familia/" "https://$familia:8443/" "https://$auth/" "https://$auth:8443/"; do
  for _ in $(seq 30); do
    from lan --fail --output /dev/null "$url" && break
    sleep 1
  done
done

tunnel_address=$(compose exec -T cloudflared hostname -i | tr -d '\r') || true
lan_address=$(compose exec -T lan hostname -i | tr -d '\r') || true
check "stack: the tunnel's stand-in runs at cloudflared's address" '[[ -n $tunnel_address && $tunnel_address == "$(rendered .services.cloudflared.networks.default.ipv4_address)" ]]'

from lan -i "https://shed.$home/" >"$tmp/shed" || true
check "shed: answers through :443 from its upstream" 'from_upstream "$tmp/shed"'
check "shed: edge adds no security headers and keeps the upstream's X-Frame-Options" '[[ -z $(header "$tmp/shed" Strict-Transport-Security)$(header "$tmp/shed" X-Content-Type-Options)$(header "$tmp/shed" Referrer-Policy) && $(header "$tmp/shed" X-Frame-Options) == SAMEORIGIN ]]'

visitor_ip=203.0.113.7
spoofed=(-H "X-Forwarded-For: 198.51.100.9" -H "Cf-Connecting-Ip: $visitor_ip" -H "X-Forwarded-Host: evil.example"
  -H "X-Forwarded-Proto: http" -H "X-Forwarded-Port: 8080" -H "X-Forwarded-Prefix: /evil" -H "X-Real-IP: 198.51.100.9"
  -H "Forwarded: for=198.51.100.9;host=evil.example")
from lan -i "${spoofed[@]}" -H "X-Via-Tunnel: 1" "https://$familia/" >"$tmp/familia-lan" || true
from cloudflared -i "${spoofed[@]}" -H "X-Via-Tunnel: 0" "https://$familia:8443/" >"$tmp/familia-tunnel" || true
from lan -i "${spoofed[@]}" "https://$familia:8443/" >"$tmp/familia-tunnel-from-lan" || true

check "familia: answers from its upstream on :443 and :8443" 'from_upstream "$tmp/familia-lan" && from_upstream "$tmp/familia-tunnel"'
check "familia :443: the upstream gets no tunnel mark, even when the client sends one" '[[ $(seen "$tmp/familia-lan" X-Via-Tunnel) == absent ]]'
check "familia :8443: the upstream sees the tunnel mark 1, whatever the client sends" '[[ $(seen "$tmp/familia-tunnel" X-Via-Tunnel) == 1 ]]'
check "familia :443: X-Forwarded-For is the LAN client's address, ignoring what it sends" '[[ -n $lan_address && $(seen "$tmp/familia-lan" X-Forwarded-For) == "$lan_address" ]]'
check "familia :8443: X-Forwarded-For is the visitor's address from cloudflared" '[[ $(seen "$tmp/familia-tunnel" X-Forwarded-For) == "$visitor_ip" ]]'
check "familia :8443: Cf-Connecting-Ip counts only from cloudflared's address" '[[ -n $lan_address && $(seen "$tmp/familia-tunnel-from-lan" X-Forwarded-For) == "$lan_address" ]]'

for listener in lan tunnel; do
  check "familia via $listener: edge sets the four security headers, with one X-Frame-Options" 'security_headers "$tmp/familia-$listener"'
  check "familia via $listener: the upstream gets edge's host and https, and none of the client's other forwarding headers" '[[ $(seen "$tmp/familia-$listener" X-Forwarded-Host) == "$familia" && $(seen "$tmp/familia-$listener" X-Forwarded-Proto) == https && -z $(seen "$tmp/familia-$listener" X-Forwarded-Port)$(seen "$tmp/familia-$listener" X-Forwarded-Prefix)$(seen "$tmp/familia-$listener" X-Real-IP)$(seen "$tmp/familia-$listener" Forwarded)$(seen "$tmp/familia-$listener" Cf-Connecting-Ip) ]]'
done

redirect=$(from lan --output /dev/null --write-out '%{http_code} %{redirect_url}' "http://$familia/") || true
check "familia: plain HTTP redirects to https on 443" '[[ $redirect == "308 https://$familia/" ]]'

status() { from "$@" --output /dev/null --write-out '%{http_code}' || true; }
visitor=(-H "Cf-Connecting-Ip: $visitor_ip")

from lan -i "https://$auth/login" >"$tmp/auth-lan" || true
from cloudflared -i "${visitor[@]}" "https://$auth:8443/login" >"$tmp/auth-tunnel" || true
page=$(from cloudflared --location "${visitor[@]}" --output /dev/null --write-out '%{http_code} %{content_type}' "https://$auth:8443/login") || true
check "auth :8443: the sign-in page loads" '[[ $page == "200 text/html"* ]]'
for listener in lan tunnel; do
  check "auth via $listener: edge sets the four security headers, with one X-Frame-Options" 'security_headers "$tmp/auth-$listener"'
done

# Compared byte by byte, because a setting Pocket ID doesn't know leaves its own logo and font, without an error.
asset() { from cloudflared "${visitor[@]}" --fail "https://$auth:8443/api/application-assets/$1" | cmp -s - "$edge/pocket-id/$2"; }
check "auth :8443: the sign-in page gets edge's logo, favicon, background and title font" 'asset "logo?light=true" logo.svg && asset "logo?light=false" logo.svg && asset favicon logo.svg && asset background background.png && asset font press-start-2p.woff2'
look=$(from cloudflared "${visitor[@]}" "https://$auth:8443/api/application-configuration" | jq -c 'map({(.key): .value}) | add | .appearance |= fromjson') || true
check "auth :8443: Pocket ID takes the name and the look compose gives it" '[[ $(jq -r .appName <<<"$look") == "$(pocket environment.APP_NAME)" ]] && jq -e --argjson look "$(pocket environment.APPEARANCE)" ".appearance | contains(\$look)" <<<"$look" >/dev/null'

check "auth :443: the admin API reaches Pocket ID, which asks for a session" '[[ $(status lan "https://$auth/api/admin/users") == 401 ]]'
# Caddy's own 404 has no body, so no Content-Type, unlike Pocket ID's.
blocked() { [[ $(from cloudflared "${visitor[@]}" --output /dev/null --write-out '%{http_code} %{content_type}' "https://$auth:8443$1") == "404 " ]]; }
check "auth :8443: edge answers 404 for the admin API" 'blocked /api/admin/users'
check "auth :8443: an encoded admin path gets the same 404" 'blocked /api/%61dmin/users'
check "auth :8443: the bare admin path gets the same 404" 'blocked /api/admin && blocked "/api/admin?x=1"'

from cloudflared -X POST "${visitor[@]}" --output /dev/null --write-out '%{stderr}%{http_code}\n' \
  "https://$auth:8443/api/webauthn/login/finish?try=[1-15]" 2>"$tmp/limited" >/dev/null || true
check "auth :8443: one visitor's passkey sign-ins hit Pocket ID's limit" 'grep -qx 429 "$tmp/limited"'
other=$(status cloudflared -X POST -H "Cf-Connecting-Ip: 203.0.113.8" "https://$auth:8443/api/webauthn/login/finish")
check "auth :8443: another visitor reaches Pocket ID, which refuses the empty sign-in instead of limiting it" '[[ $other == 400 ]]'

if ((failures)); then
  printf '%d failed\n' "$failures"
  compose logs caddy | tail -20
  exit 1
fi
echo "all passed"
