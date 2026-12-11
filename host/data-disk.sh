#!/usr/bin/env bash
# Usage: data-disk.sh <app>
# Formats the guest's data disk (scsi1) when it is blank, mounts it at /srv/<app> by UUID and
# makes Docker wait for it. Run as root on the guest, before install-deploy.sh.
set -euo pipefail

app=${1:?app}
[[ $app =~ ^[a-z][a-z0-9-]*$ ]] || { echo "bad app name" >&2; exit 1; }
device=${DATA_DISK_DEVICE:-/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1}
target=${DATA_DISK_SRV:-/srv}/$app
fstab=${DATA_DISK_FSTAB:-/etc/fstab}
dropin_dir=${DATA_DISK_DROPIN_DIR:-/etc/systemd/system/docker.service.d}
# An ext4 label holds 16 bytes.
label=${app:0:11}-data

fail() { echo "$*" >&2; exit 1; }

read_disk() {
  local out status=0
  out=$(blkid -p -o export "$device") || status=$?
  ((status == 0 || status == 2)) || fail "blkid could not read $device"
  fs_type=$(sed -n 's/^TYPE=//p' <<<"$out")
  uuid=$(sed -n 's/^UUID=//p' <<<"$out")
}

read_disk
mkfs.ext4 -q -L "$label" "$device"
read_disk
[[ $fs_type == ext4 && -n $uuid ]] || fail "mkfs.ext4 left no ext4 filesystem on $device"
echo "formatted $device as ext4"

echo "UUID=$uuid $target ext4 defaults,nofail 0 2" >>"$fstab"
mkdir -p "$target"
chattr +i "$target"
mount "$target"
echo "mounted $device at $target"

mkdir -p "$dropin_dir"
printf '[Unit]\nRequiresMountsFor=%s\n' "$target" >"$dropin_dir/$app-data-disk.conf"
systemctl daemon-reload
