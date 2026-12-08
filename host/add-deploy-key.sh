#!/usr/bin/env bash
# Usage: add-deploy-key.sh <app> <public-key-file>
# Gives the key the right to run home-deploy for that one app and nothing else. Run as root.
set -euo pipefail

app=${1:?app}
key_file=${2:?public key file}
keys=/home/deploy/.ssh/authorized_keys

[[ $app =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || { echo "bad app name" >&2; exit 1; }
key=$(head -n 1 "$key_file")
[[ $key =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || { echo "expected one ssh-ed25519 public key" >&2; exit 1; }

# shellcheck disable=SC2016
line=$(printf 'restrict,command="sudo -n /usr/local/sbin/home-deploy %s \\"$SSH_ORIGINAL_COMMAND\\"" %s' "$app" "$key")
if grep -qxF "$line" "$keys"; then
  echo "key already present for $app"
else
  printf '%s\n' "$line" >>"$keys"
  echo "key added for $app"
fi
