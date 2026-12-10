#!/usr/bin/env bash
# Builds the Debian 13 cloud-init template. Run as root on the Proxmox host.
# Needs: STORAGE (VM disk storage), ADMIN_USER, SSH_KEYS (file of public keys), LAN_GATEWAY.
# Pins netplan or networkd and the resolved stub: cloud-init's ifupdown output puts DNS on lo, where it never applies.
# Host keys survive cloud-init edits, which Proxmox treats as a new instance, because deploys pin them.
set -euo pipefail

: "${STORAGE:?set STORAGE}" "${ADMIN_USER:?set ADMIN_USER}" "${SSH_KEYS:?set SSH_KEYS}" "${LAN_GATEWAY:?set LAN_GATEWAY}"
TEMPLATE_ID=${TEMPLATE_ID:-9000}
WORK_DIR=${WORK_DIR:-/var/tmp/debian-13-template}
BASE_URL=https://cloud.debian.org/images/cloud/trixie/latest
IMAGE=debian-13-genericcloud-amd64.qcow2
here=$(cd "$(dirname "$0")" && pwd)

if qm status "$TEMPLATE_ID" >/dev/null 2>&1; then
  echo "VM $TEMPLATE_ID already exists. Remove it or set TEMPLATE_ID" >&2
  exit 1
fi
command -v virt-customize >/dev/null || { echo "install libguestfs-tools first" >&2; exit 1; }
[[ -s $SSH_KEYS ]] || { echo "$SSH_KEYS is empty" >&2; exit 1; }

mkdir -p "$WORK_DIR"
cd "$WORK_DIR"
curl -fsSLO "$BASE_URL/$IMAGE"
curl -fsSLO "$BASE_URL/SHA512SUMS"
grep " $IMAGE\$" SHA512SUMS | sha512sum -c -

cp "$IMAGE" debian-13-home.qcow2
virt-customize -a debian-13-home.qcow2 \
  --install qemu-guest-agent,systemd-resolved \
  --upload "$here/99-home-network.cfg:/etc/cloud/cloud.cfg.d/99-home-network.cfg" \
  --upload "$here/99-home-ssh.cfg:/etc/cloud/cloud.cfg.d/99-home-ssh.cfg" \
  --link /run/systemd/resolve/stub-resolv.conf:/etc/resolv.conf \
  --delete '/etc/ssh/ssh_host_*' \
  --truncate /etc/machine-id

qm create "$TEMPLATE_ID" --name debian-13-template --ostype l26 --cpu host --cores 2 --memory 2048 \
  --scsihw virtio-scsi-single --net0 virtio,bridge=vmbr0,firewall=1 --agent enabled=1 \
  --serial0 socket --vga serial0
qm set "$TEMPLATE_ID" --scsi0 "$STORAGE:0,import-from=$WORK_DIR/debian-13-home.qcow2,discard=on,ssd=1,iothread=1"
qm set "$TEMPLATE_ID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0
qm set "$TEMPLATE_ID" --ciuser "$ADMIN_USER" --sshkeys "$SSH_KEYS" --nameserver "$LAN_GATEWAY"
qm template "$TEMPLATE_ID"
echo "template $TEMPLATE_ID ready"
