#!/bin/bash
# Write a test-stick image to a USB drive and read it back. ERASES THAT DRIVE.
#   usb/write-usb.sh                              lists USB drives
#   sudo usb/write-usb.sh cmp-usb.img /dev/sdX    writes, after you type ERASE
set -euo pipefail
die() { echo "STOPPED: $*" >&2; exit 1; }
list() { echo "USB drives:"; lsblk -dpno NAME,SIZE,TRAN,VENDOR,MODEL | awk '$3 == "usb"' | sed 's/^/  /'; }
(( $# == 2 )) || { list; echo; sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }
img=$1 dev=$(readlink -f "$2")
[[ $EUID == 0 ]] || die "run with sudo"
[[ -f $img ]] || die "no image file $img"
[[ -b $dev && $(lsblk -dno TYPE "$dev") == disk ]] || die "$dev is not a whole drive"
[[ $(lsblk -dno TRAN "$dev") == usb ]] || die "$dev is not a USB drive"
if lsblk -nro MOUNTPOINT "$dev" | grep -qE '^(/|/boot.*|/home|\[SWAP\])$'; then die "$dev is part of this system"; fi
size=$(stat -c %s "$img")
(( $(blockdev --getsize64 "$dev") >= size )) || die "the drive is too small for the image ($((size / 1000000000 + 1)) GB)"
echo "EVERYTHING on this drive will be ERASED:"
lsblk -po NAME,SIZE,VENDOR,MODEL,LABEL,MOUNTPOINT "$dev" | sed 's/^/  /'
read -r -p "Type ERASE to go on: " a; [[ $a == ERASE ]] || die "nothing was changed"
for p in $(lsblk -nrpo NAME "$dev" | tail -n +2); do umount "$p" 2>/dev/null || true; done
! lsblk -nro MOUNTPOINT "$dev" | grep -q . || die "a partition on $dev is still in use"
dd if="$img" of="$dev" bs=4M oflag=direct conv=fsync status=progress
echo "Reading it back..."
a=$(sha256sum "$img" | cut -d' ' -f1)
b=$(dd if="$dev" bs=4M iflag=direct,count_bytes count="$size" status=none | sha256sum | cut -d' ' -f1)
[[ $a == "$b" ]] || die "the drive does not match the image: try another stick or port"
blockdev --rereadpt "$dev" 2>/dev/null || true
echo "Done. The stick is ready."
