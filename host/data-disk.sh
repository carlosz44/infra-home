#!/usr/bin/env bash
# Usage: data-disk.sh <app>
# Formats the guest's data disk (scsi1) when it is blank, mounts it at /srv/<app> by UUID and
# makes Docker wait for it. Run as root on the guest, before install-deploy.sh. Safe to re-run.
set -euo pipefail

app=${1:?app}
[[ $app =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || { echo "bad app name" >&2; exit 1; }
device=${DATA_DISK_DEVICE:-/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1}
target=${DATA_DISK_SRV:-/srv}/$app
fstab=${DATA_DISK_FSTAB:-/etc/fstab}
dropin=${DATA_DISK_DROPIN_DIR:-/etc/systemd/system/docker.service.d}/$app-data-disk.conf
# An ext4 label holds 16 bytes.
label=${app:0:11}-data

die() { echo "$*" >&2; exit 1; }

read_disk() {
  local out status=0
  out=$(blkid -p -o export "$device") || status=$?
  ((status == 0 || status == 2)) || die "blkid could not read $device"
  fs_type=$(sed -n 's/^TYPE=//p' <<<"$out")
  table=$(sed -n 's/^PTTYPE=//p' <<<"$out")
  uuid=$(sed -n 's/^UUID=//p' <<<"$out")
}
fstab_line() { echo "UUID=$uuid $target ext4 defaults,nofail 0 2"; }

[[ -e $device ]] || die "no data disk at $device: add it to the VM as scsi1"
# blkid also answers "nothing found" for a disk it can't open, so read it first.
head -c 4096 "$device" >/dev/null 2>&1 || die "can't read $device: run as root, and check the disk"
read_disk
[[ -z $table ]] || die "$device holds a $table partition table: refusing to touch it"
[[ -z $fs_type || $fs_type == ext4 ]] || die "$device holds $fs_type, not ext4: refusing to touch it"
[[ ! -e $target || -d $target ]] || die "$target exists and isn't a folder"
fstab_entry=$(awk -v target="$target" '$1 !~ /^#/ && $2 == target' "$fstab")
if [[ -n $fstab_entry && (-z $fs_type || $fstab_entry != "$(fstab_line)") ]]; then
  die "$fstab already mounts something else at $target"
fi
if mountpoint -q "$target"; then
  if [[ -z $fstab_entry || $(findmnt -n -o UUID "$target") != "$uuid" ]]; then
    die "something is mounted at $target already: unmount it, then run this again"
  fi
elif [[ -d $target && -n $(ls -A "$target") ]]; then
  die "$target already holds files on the system disk: move them away first"
fi

if [[ -z $fs_type ]]; then
  mkfs.ext4 -q -L "$label" "$device"
  read_disk
  [[ $fs_type == ext4 && -n $uuid ]] || die "mkfs.ext4 left no ext4 filesystem on $device"
  echo "formatted $device as ext4"
else
  echo "kept the ext4 filesystem on $device and its data"
fi

reload=
if [[ -z $fstab_entry ]]; then
  fstab_line >>"$fstab"
  reload=1
fi
wanted=$(printf '[Unit]\nRequiresMountsFor=%s' "$target")
if [[ ! -f $dropin || $(<"$dropin") != "$wanted" ]]; then
  mkdir -p "${dropin%/*}"
  printf '%s\n' "$wanted" >"$dropin"
  reload=1
fi
# systemd reads fstab and drop-ins only on a reload, and mount warns until it has.
[[ -z $reload ]] || systemctl daemon-reload

mkdir -p "$target"
if mountpoint -q "$target"; then
  echo "$target is already mounted"
else
  # Only the empty mount point is locked, so nothing can land on the system disk without the data disk.
  chattr +i "$target"
  mount "$target"
  echo "mounted $device at $target"
fi
