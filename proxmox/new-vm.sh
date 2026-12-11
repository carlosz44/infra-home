#!/usr/bin/env bash
# Usage: new-vm.sh <name> <last-octet> <cores> <memory-MiB> <disk-GiB> [data-disk-GiB]
# Clones the template into VM 100 + <last-octet> with a static address, and adds a data disk as
# scsi1 when its size is given. Run as root on the Proxmox host.
# Needs: STORAGE, LAN_PREFIX (the first three octets), LAN_GATEWAY.
set -euo pipefail

: "${STORAGE:?set STORAGE}" "${LAN_PREFIX:?set LAN_PREFIX}" "${LAN_GATEWAY:?set LAN_GATEWAY}"
TEMPLATE_ID=${TEMPLATE_ID:-9000}
name=${1:?name} octet=${2:?last octet} cores=${3:?cores} memory=${4:?memory MiB} disk=${5:?disk GiB} data_disk=${6:-}

[[ $name =~ ^[a-z][a-z0-9-]*$ ]] || { echo "name the VM by its job: lowercase, digits, dashes" >&2; exit 1; }
if ! [[ $octet =~ ^[0-9]+$ ]] || ((octet < 2 || octet > 254)); then
  echo "bad last octet" >&2
  exit 1
fi
if [[ -n $data_disk && ! $data_disk =~ ^[1-9][0-9]*$ ]]; then
  echo "bad data disk size: GiB as a whole number" >&2
  exit 1
fi
id=$((100 + octet))
if qm status "$id" >/dev/null 2>&1; then
  echo "VM $id already exists" >&2
  exit 1
fi

qm clone "$TEMPLATE_ID" "$id" --name "$name" --full 1 --storage "$STORAGE"
trap 'echo "a step failed: removing VM $id" >&2; qm destroy "$id"' ERR
qm set "$id" --cores "$cores" --memory "$memory" --onboot 1 \
  --ipconfig0 "ip=$LAN_PREFIX.$octet/24,gw=$LAN_GATEWAY" --nameserver "$LAN_GATEWAY"
qm resize "$id" scsi0 "${disk}G"
if [[ -n $data_disk ]]; then
  qm set "$id" --scsi1 "$STORAGE:$data_disk,discard=on,ssd=1,iothread=1"
fi
trap - ERR
qm start "$id"
echo "VM $id ($name) is booting at $LAN_PREFIX.$octet"
