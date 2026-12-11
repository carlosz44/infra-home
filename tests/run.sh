#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# Tests for the compose policy, home-deploy, new-vm.sh, data-disk.sh and the guests' firewalls.
# Needs bash, jq and the docker compose CLI.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
fixtures=$root/tests/fixtures
failures=0

pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

policy() {
  docker compose --project-directory "/srv/$1" -f "$2" --profile deploy config --format json |
    jq -r --arg app "$1" --arg port "$3" --arg dir "/srv/$1" -f "$root/host/policy.jq"
}

good=$(policy demo "$fixtures/good.yaml" 3001)
check "policy: a file that follows the conventions passes" '[[ -z $good ]]'

wrong_port=$(policy demo "$fixtures/good.yaml" 3002)
check "policy: a port other than the registry's fails" '[[ $wrong_port == *"port 3001 is not demo'"'"'s registry port (3002)"* ]]'

no_port=$(policy demo "$fixtures/good.yaml" -)
check "policy: an app without a registry port publishes nothing" '[[ $no_port == *"port 3001 is not"* ]]'

bad=$(policy demo "$fixtures/bad.yaml" 3001)
for expected in \
  "project name must be demo, not other" \
  "api: set mem_limit" \
  "api: build is not allowed" \
  "api: privileged is not allowed" \
  "api: cap_add is not allowed" \
  "api: pid host is not allowed" \
  "api: bind mount /var/run/docker.sock is outside /srv/demo" \
  "api: bind mount /srv/demo-evil is outside /srv/demo" \
  "worker: network_mode host is not allowed" \
  "worker: use the json-file logging driver" \
  "only the web entry point publishes a port, found 2" \
  "port 8080 is not demo's registry port (3001)" \
  "volume shared: external volumes are not allowed" \
  "volume hostdir: device /etc is outside /srv/demo" \
  "network outside: external networks are not allowed" \
  "shadow: file /etc/shadow is outside /srv/demo"; do
  check "policy: rejects '$expected'" '[[ $bad == *"$expected"* ]]'
done

# shellcheck source=../host/home-deploy
source "$root/host/home-deploy"
set +e

check "app names: lowercase with dashes" 'valid_app guitar-tracker && ! valid_app "../etc" && ! valid_app "a b" && ! valid_app ""'
check "tags: a commit SHA passes, shell syntax fails" 'valid_tag 2917e59f0c1d && ! valid_tag "x;rm" && ! valid_tag "-v"'
check "tags: a build tag passes" 'valid_tag 2917e59f0c1d4b8a96e3f5d7c0b1a2e4f6d8c9b0-41-2'
check "registry users: accounts and bots" 'valid_user carlosz44 && valid_user "dependabot[bot]" && ! valid_user "a b"'
check "urls: https host only" 'valid_url https://shed.example.com && ! valid_url http://x.example.com && ! valid_url "https://x.example.com/path" && ! valid_url "https://x;y"'

tmp=$(mktemp -d)

REGISTRY=$root/apps/registry.conf
check "registry: finds guitar-tracker on apps, port 3001" 'lookup guitar-tracker && [[ $GUEST == apps && $PORT == 3001 && $HEALTH == /api/health ]]'
check "registry: finds hestia on hestia, port 8080" 'lookup hestia && [[ $GUEST == hestia && $PORT == 8080 && $HEALTH == /api/health ]]'
check "registry: unknown apps are rejected" '! lookup nope'
check "registry: comment lines are not apps" '! lookup "#"'

printf 'A=1\nIMAGE_TAG=old\nB=2\n' >"$tmp/env"
set_tag "$tmp/env" new
check "set_tag: replaces the tag and keeps the rest" '[[ $(cat "$tmp/env") == $'"'"'A=1\nB=2\nIMAGE_TAG=new'"'"' ]]'

MAX_UPLOAD=10
check "receive: refuses uploads over the limit" '! ( printf "%020d" 0 | receive "$tmp/big" 644 ) 2>/dev/null && [[ ! -e $tmp/big ]]'
check "receive: refuses empty uploads" '! ( : | receive "$tmp/empty" 644 ) 2>/dev/null && [[ ! -e $tmp/empty ]]'
check "receive: stores small uploads" '( printf "x=1" | receive "$tmp/small" 600 ) && [[ $(cat "$tmp/small") == x=1 ]]'

flow=$(mktemp -d)
trap 'rm -rf "$tmp" "$flow"' EXIT
mkdir -p "$flow/srv/demo"
printf 'demo apps 3001 /api/health\n' >"$flow/registry"
printf 'SECRET=1\n' >"$flow/env.in"
REAL_DOCKER=$(command -v docker)
FAKE_LOG=$flow/docker.log
export REAL_DOCKER FAKE_LOG

# Runs the real home-deploy with docker, curl, hostname, flock and sleep stubbed.
deploy_cmd() {
  env PATH="$root/tests/stubs:$PATH" HOME_DEPLOY_SRV="$flow/srv" HOME_DEPLOY_REGISTRY="$flow/registry" \
    HOME_DEPLOY_POLICY="$root/host/policy.jq" HOME_DEPLOY_HEALTH_TRIES=2 \
    FAKE_HEALTH_EXIT="${FAKE_HEALTH_EXIT:-0}" FAKE_PROXY_EXIT="${FAKE_PROXY_EXIT:-0}" \
    FAKE_BACKUP_EXIT="${FAKE_BACKUP_EXIT:-0}" FAKE_MIGRATE_EXIT="${FAKE_MIGRATE_EXIT:-0}" \
    FAKE_HOSTNAME="${FAKE_HOSTNAME:-apps}" FAKE_IMAGES="${FAKE_IMAGES:-}" FAKE_RM_FAIL="${FAKE_RM_FAIL:-}" \
    bash "$root/host/home-deploy" demo "$1" <"${2:-/dev/null}" >"$flow/out" 2>&1
}
tag_now() { sed -n 's/^IMAGE_TAG=//p' "$flow/srv/demo/.env" | tail -n 1; }
line_in() { grep -n -m 1 -e "$2" "$1" | cut -d: -f1; }
line_of() { line_in "$FAKE_LOG" "$1"; }
last_history() { tail -n 1 "$flow/srv/demo/.deploy/history"; }

deploy_cmd status; status=$?
check "status: before the first deploy it says so and succeeds" '((status == 0)) && grep -qx "demo is not deployed yet" "$flow/out" && ! grep -q " ps " "$FAKE_LOG"'

deploy_cmd upload-compose "$fixtures/good.yaml"
deploy_cmd upload-env "$flow/env.in"
: >"$FAKE_LOG"
deploy_cmd "deploy tag1 carlos"; status=$?
check "flow: the first deploy succeeds" '((status == 0))'
deploy_cmd status; status=$?
check "status: after a deploy it shows the tag and the containers" '((status == 0)) && grep -qx "tag: tag1" "$flow/out" && grep -q " ps " "$FAKE_LOG"'
check "flow: the first deploy migrates and skips the backup" 'grep -q "run --rm migrate" "$FAKE_LOG" && ! grep -q "run --rm backup" "$FAKE_LOG"'
check "flow: .env keeps the uploaded lines and gets IMAGE_TAG" '[[ $(tag_now) == tag1 ]] && grep -qx SECRET=1 "$flow/srv/demo/.env"'
check "flow: the staging folder is removed" '[[ ! -e $flow/srv/demo/.deploy/next ]]'

deploy_cmd upload-compose "$fixtures/good.yaml"
: >"$FAKE_LOG"
deploy_cmd "deploy tag2 carlos"; status=$?
check "flow: a later deploy pulls, backs up, migrates, then starts" '((status == 0)) && (($(line_of " pull ") < $(line_of "run --rm backup") && $(line_of "run --rm backup") < $(line_of "run --rm migrate") && $(line_of "run --rm migrate") < $(line_of " up -d")))'
check "flow: the previous version is kept" '[[ $(tag_now) == tag2 ]] && grep -qx IMAGE_TAG=tag1 "$flow/srv/demo/.deploy/prev/.env"'

: >"$FAKE_LOG"
FAKE_HEALTH_EXIT=22 deploy_cmd "deploy tag3 carlos"; status=$?
check "flow: a failed health check fails the deploy and puts the previous version back" '((status != 0)) && [[ $(tag_now) == tag2 ]]'
check "flow: the rollback says the migration already ran" 'grep -q "migration already ran" "$flow/out" && [[ $(last_history) == *"tag3 rolled back"* ]]'
check "flow: a deploy that rolls back removes no image" '! grep -q "^image " "$FAKE_LOG"'

: >"$FAKE_LOG"
FAKE_BACKUP_EXIT=1 deploy_cmd "deploy tag4 carlos"; status=$?
check "flow: a failed backup stops before migrating or starting" '((status != 0)) && [[ $(tag_now) == tag2 ]] && ! grep -q "run --rm migrate" "$FAKE_LOG" && ! grep -q " up -d" "$FAKE_LOG"'

: >"$FAKE_LOG"
FAKE_MIGRATE_EXIT=1 deploy_cmd "deploy tag4 carlos"; status=$?
check "flow: a failed migration keeps the running version" '((status != 0)) && [[ $(tag_now) == tag2 ]] && ! grep -q " up -d" "$FAKE_LOG"'
check "flow: a deploy that stops before starting removes no image" '! grep -q "^image " "$FAKE_LOG"'

deploy_cmd upload-compose "$fixtures/bad.yaml"
: >"$FAKE_LOG"
deploy_cmd "deploy tag5 carlos"; status=$?
check "flow: a compose file that breaks the conventions is refused before pulling" '((status != 0)) && grep -q "breaks the conventions" "$flow/out" && ! grep -q " pull " "$FAKE_LOG" && [[ $(tag_now) == tag2 ]]'

FAKE_PROXY_EXIT=22 deploy_cmd "deploy tag6 carlos https://demo.example.com"; status=$?
check "flow: a proxy failure fails the run but keeps the healthy version" '((status != 0)) && grep -q "not through the proxy" "$flow/out" && [[ $(tag_now) == tag6 ]]'

deploy_cmd rollback; status=$?
check "flow: rollback swaps back to the previous version" '((status == 0)) && [[ $(tag_now) == tag2 ]] && grep -qx IMAGE_TAG=tag6 "$flow/srv/demo/.deploy/prev/.env"'

FAKE_HOSTNAME=hestia deploy_cmd status; status=$?
check "flow: an app is refused on another guest" '((status != 0)) && grep -q "runs on apps, not on hestia" "$flow/out"'

deploy_cmd "deploy x;rm carlos"; status=$?
check "flow: a bad tag is refused" '((status != 0)) && grep -q "bad image tag" "$flow/out"'

deploy_cmd "shell"; status=$?
check "flow: unknown requests are refused" '((status != 0)) && grep -q "unknown request" "$flow/out"'

images=$'ghcr.io/example/demo:tag0\nghcr.io/example/demo:tag2\nghcr.io/example/demo:tag6\nghcr.io/example/demo:tag7\nghcr.io/example/demo:latest\nghcr.io/example/other:tag0\npostgres:16-alpine'
removed() { sed -n 's/^image rm //p' "$FAKE_LOG" | sort | tr '\n' ' '; }

: >"$FAKE_LOG"
FAKE_IMAGES=$images deploy_cmd "deploy tag7 carlos"; status=$?
check "clean-up: a healthy deploy removes the app's builds except the running and previous ones" '((status == 0)) && [[ $(removed) == "ghcr.io/example/demo:latest ghcr.io/example/demo:tag0 ghcr.io/example/demo:tag6 " ]]'
check "clean-up: dangling images go after the old builds" '(($(line_of "^image prune") > $(grep -n "^image rm " "$FAKE_LOG" | tail -n 1 | cut -d: -f1)))'
check "clean-up: other apps' images and third-party images stay" '! grep -q -e "^image rm ghcr.io/example/other" -e "^image rm postgres" "$FAKE_LOG"'

: >"$FAKE_LOG"
FAKE_IMAGES=$images FAKE_RM_FAIL=ghcr.io/example/demo:tag2 deploy_cmd "deploy tag8 carlos"; status=$?
check "clean-up: a failed removal still deploys and names the image it kept" '((status == 0)) && grep -q "deployed tag8" "$flow/out" && grep -q "kept ghcr.io/example/demo:tag2" "$flow/out" && grep -q "^image rm ghcr.io/example/demo:tag0" "$FAKE_LOG" && grep -q "^image prune" "$FAKE_LOG"'

new_vm() {
  : >"$tmp/qm.log"
  env PATH="$root/tests/stubs:$PATH" FAKE_LOG="$tmp/qm.log" STORAGE=store LAN_PREFIX=192.0.2 LAN_GATEWAY=192.0.2.1 \
    "$root/proxmox/new-vm.sh" "$@" >/dev/null 2>&1
}
disk_options=$(sed -n 's/.*debian-13-home\.qcow2,\([^"]*\)".*/\1/p' "$root/proxmox/make-template.sh")

new_vm hestia 40 2 4096 32 64; status=$?
check "new-vm: a sixth argument adds a data disk as scsi1, on the same storage with the system disk's options" '((status == 0)) && [[ -n $disk_options ]] && grep -qx -- "set 140 --scsi1 store:64,$disk_options" "$tmp/qm.log"'
check "new-vm: the data disk is added after the resize and before the start" '(($(line_in "$tmp/qm.log" "^resize 140") < $(line_in "$tmp/qm.log" scsi1) && $(line_in "$tmp/qm.log" scsi1) < $(line_in "$tmp/qm.log" "^start 140")))'

export FAKE_QM_FAIL=--scsi1
new_vm hestia 40 2 4096 32 64; status=$?
unset FAKE_QM_FAIL
check "new-vm: a step that fails after the clone removes the half-built VM" '((status != 0)) && (($(line_in "$tmp/qm.log" "^clone ") < $(line_in "$tmp/qm.log" "^destroy 140"))) && ! grep -q "^start 140" "$tmp/qm.log"'

new_vm shed 42 1 1024 16; status=$?
check "new-vm: without a sixth argument it adds no data disk" '((status == 0)) && grep -q "^start 142" "$tmp/qm.log" && ! grep -q scsi1 "$tmp/qm.log"'

for size in 64G 0 -1 x; do
  new_vm hestia 40 2 4096 32 "$size"; status=$?
  check "new-vm: data disk size '$size' fails before any VM is created" '((status != 0)) && ! grep -q "^clone" "$tmp/qm.log"'
done

disk=$tmp/disk
new_uuid=00000000-0000-4000-8000-000000000001
kept_uuid=11111111-1111-4111-8111-111111111111
fresh_disk() {
  unset FAKE_BLKID_EXIT
  rm -rf "$disk"
  mkdir -p "$disk/srv"
  : >"$disk/fstab"
  : >"$disk/probe"
  touch "$disk/device"
}
data_disk() {
  : >"$tmp/disk.log"
  env PATH="$root/tests/stubs:$PATH" FAKE_LOG="$tmp/disk.log" FAKE_DISK="$disk" FAKE_NEW_UUID="$new_uuid" DATA_DISK_DEVICE="$disk/device" \
    DATA_DISK_SRV="$disk/srv" DATA_DISK_FSTAB="$disk/fstab" DATA_DISK_DROPIN_DIR="$disk/dropins" \
    "$root/host/data-disk.sh" "$@" >"$tmp/disk.out" 2>&1
}

fresh_disk
data_disk hestia; status=$?
check "data-disk: a blank disk gets ext4, labelled for the app" '((status == 0)) && grep -qx "mkfs.ext4 -q -L hestia-data $disk/device" "$tmp/disk.log"'
check "data-disk: fstab mounts it by UUID with nofail" '[[ $(cat "$disk/fstab") == "UUID=$new_uuid $disk/srv/hestia ext4 defaults,nofail 0 2" ]]'
check "data-disk: the empty mount point is made unwritable, then the disk is mounted" '[[ -d $disk/srv/hestia ]] && (($(line_in "$tmp/disk.log" "^chattr +i $disk/srv/hestia$") < $(line_in "$tmp/disk.log" "^mount $disk/srv/hestia$")))'
check "data-disk: Docker requires the mount" '[[ $(cat "$disk/dropins/hestia-data-disk.conf") == $'"'"'[Unit]\nRequiresMountsFor='"'"'"$disk/srv/hestia" ]] && grep -qx "systemctl daemon-reload" "$tmp/disk.log"'

fresh_disk
printf 'UUID=%s\nTYPE=ext4\n' "$kept_uuid" >"$disk/probe"
data_disk hestia; status=$?
check "data-disk: an ext4 disk is kept, mounted by its UUID, and the script says so" '((status == 0)) && ! grep -q "^mkfs.ext4" "$tmp/disk.log" && grep -q "kept" "$tmp/disk.out" && [[ $(cat "$disk/fstab") == "UUID=$kept_uuid $disk/srv/hestia ext4 defaults,nofail 0 2" ]] && grep -qx "mount $disk/srv/hestia" "$tmp/disk.log"'

refused() {
  fresh_disk
  eval "$2"
  cp "$disk/fstab" "$tmp/fstab.before"
  find "$disk/srv" | sort >"$tmp/srv.before"
  data_disk hestia; status=$?
  check "data-disk: refuses $1, changing nothing" '((status != 0)) && [[ -s $tmp/disk.out ]] && cmp -s "$disk/fstab" "$tmp/fstab.before" && [[ $(find "$disk/srv" | sort) == "$(cat "$tmp/srv.before")" && ! -e $disk/dropins ]] && ! grep -qE "^(mkfs.ext4|chattr|mount|systemctl) " "$tmp/disk.log"'
}
refused "a disk with a partition table" 'printf "PTUUID=x\nPTTYPE=gpt\n" >"$disk/probe"'
refused "a disk with another filesystem" 'printf "UUID=x\nTYPE=xfs\n" >"$disk/probe"'
refused "a missing disk" 'rm "$disk/device"'
refused "files already in the folder on the system disk" 'mkdir "$disk/srv/hestia" && touch "$disk/srv/hestia/stray"'
refused "another fstab line for the folder" 'printf "UUID=x %s/srv/hestia ext4 defaults 0 2\n" "$disk" >"$disk/fstab"'
refused "a file where the folder should be" 'touch "$disk/srv/hestia"'
refused "a disk it can't read" 'chmod 000 "$disk/device"'
refused "a disk blkid can't make sense of" 'export FAKE_BLKID_EXIT=8'
refused "the data disk mounted by hand, with the folder underneath never locked" 'printf "UUID=%s\nTYPE=ext4\n" "$kept_uuid" >"$disk/probe" && echo "$kept_uuid" >"$disk/mounted"'
refused "another disk mounted at the folder" 'printf "UUID=%s\nTYPE=ext4\n" "$kept_uuid" >"$disk/probe" && printf "UUID=%s %s/srv/hestia ext4 defaults,nofail 0 2\n" "$kept_uuid" "$disk" >"$disk/fstab" && echo other >"$disk/mounted"'
unset FAKE_BLKID_EXIT

fresh_disk
data_disk hestia
cp "$disk/fstab" "$tmp/fstab.before"
data_disk hestia; status=$?
check "data-disk: a second run keeps one fstab line and one drop-in" '((status == 0)) && cmp -s "$disk/fstab" "$tmp/fstab.before" && [[ $(wc -l <"$disk/fstab") -eq 1 && $(ls "$disk/dropins") == hestia-data-disk.conf ]]'
check "data-disk: a second run formats, mounts, locks and reloads nothing" '! grep -qE "^(mkfs.ext4|chattr|mount|systemctl) " "$tmp/disk.log" && grep -q "kept" "$tmp/disk.out"'

rm "$disk/mounted"
: >"$disk/fstab"
data_disk hestia; status=$?
check "data-disk: a run that adds the fstab line back reloads systemd before mounting" '((status == 0)) && [[ $(wc -l <"$disk/fstab") -eq 1 ]] && (($(line_in "$tmp/disk.log" "^systemctl daemon-reload") < $(line_in "$tmp/disk.log" "^mount ")))'

check "firewall: hestia's guest opens only 8080, to edge, and otherwise matches the apps guest" '[[ -f $root/proxmox/hestia.fw ]] && grep -qx "IN ACCEPT -source edge -p tcp -dport 8080 -log nolog" "$root/proxmox/hestia.fw" && [[ $(sed "s/-dport 8080 /-dport 3001:3010 /" "$root/proxmox/hestia.fw") == "$(cat "$root/proxmox/apps.fw")" ]]'

if ((failures)); then
  printf '%d failed\n' "$failures"
  exit 1
fi
echo "all passed"
