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
  table=$(sed -n 's/^PTTYPE=//p' <<<"$out")
  uuid=$(sed -n 's/^UUID=//p' <<<"$out")
}
fstab_line() { echo "UUID=$uuid $target ext4 defaults,nofail 0 2"; }

[[ -e $device ]] || fail "no data disk at $device: add it to the VM as scsi1"
read_disk
[[ -z $table ]] || fail "$device holds a $table partition table: refusing to touch it"
[[ -z $fs_type || $fs_type == ext4 ]] || fail "$device holds $fs_type, not ext4: refusing to touch it"
if ! mountpoint -q "$target" && [[ -d $target && -n $(ls -A "$target") ]]; then
  fail "$target already holds files on the system disk: move them away first"
fi
listed=$(awk -v target="$target" '$1 !~ /^#/ && $2 == target' "$fstab")
if [[ -n $listed && (-z $fs_type || $listed != "$(fstab_line)") ]]; then
  fail "$fstab already mounts something else at $target"
fi

if [[ -z $fs_type ]]; then
  mkfs.ext4 -q -L "$label" "$device"
  read_disk
  [[ $fs_type == ext4 && -n $uuid ]] || fail "mkfs.ext4 left no ext4 filesystem on $device"
  echo "formatted $device as ext4"
else
  echo "kept the ext4 filesystem on $device and its data"
fi

[[ -n $listed ]] || fstab_line >>"$fstab"
mkdir -p "$target"
if mountpoint -q "$target"; then
  echo "$target is already mounted"
else
  # Only the empty mount point is locked, so nothing can land on the system disk without the data disk.
  chattr +i "$target"
  mount "$target"
  echo "mounted $device at $target"
fi

dropin=$dropin_dir/$app-data-disk.conf
wanted=$(printf '[Unit]\nRequiresMountsFor=%s' "$target")
if [[ ! -f $dropin || $(<"$dropin") != "$wanted" ]]; then
  mkdir -p "$dropin_dir"
  printf '%s\n' "$wanted" >"$dropin"
  systemctl daemon-reload
fi
