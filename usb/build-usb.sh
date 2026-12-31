#!/bin/bash
# Build a bootable CMP 170HX test stick as an image file. Writes no drive: usb/write-usb.sh does that.
#
#   sudo usb/build-usb.sh --kit ~/cmp-quick-kit --out ~/cmp-usb.img [--cache DIR] [--work DIR]
#
#   --kit    a built quick kit (quick/build.sh): cmp-quick.run plus extras/
#   --out    the image to create, about 6 GB
#   --cache  where the NVIDIA downloads are kept (default: usb/cache)
#   --work   build here instead of in RAM (needs a Linux filesystem with 25 GB free)
#
# Needs: root, Ubuntu/Debian/Mint host with internet, and debootstrap (or DEBOOTSTRAP_DIR pointing at an
# unpacked debootstrap .deb). The stick gets Ubuntu 24.04, the kernel and driver below, the cmpunlocker
# memory unlock at a fixed commit, and the quick kit. Nothing on this machine is installed or loaded.
# The image contains NVIDIA's files: build your own, don't pass the image around.
set -euo pipefail

KVER=7.0.0-31-generic
NV=610.57.04
RUN=NVIDIA-Linux-x86_64-$NV.run
RUN_SHA=b2e935c66b83bb00c0c857bc8e0ee0fd52de9286b40c9cc1eec29a7ce7eb116d
RUN_URL=https://us.download.nvidia.com/XFree86/Linux-x86_64/$NV/$RUN
SRC=open-gpu-kernel-modules-$NV.tar.gz
SRC_SHA=619d7b5ce1f79c3211afdbf87d02b2174d268b10d005c5b8f994be22299be681
SRC_URL=https://github.com/NVIDIA/open-gpu-kernel-modules/archive/refs/tags/$NV.tar.gz
UNLOCK_REPO=https://github.com/amoghmunikote/cmpunlocker
UNLOCK_COMMIT=6c442ee
MIRROR=${MIRROR:-http://archive.ubuntu.com/ubuntu}
MAX_MB=7300       # fits any stick sold as 8 GB

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd); REPO=$(dirname "$HERE")
die() { echo "STOPPED: $*" >&2; exit 1; }
say() { printf '\n== %s  (%dm%02ds)\n' "$*" $((SECONDS / 60)) $((SECONDS % 60)); }

KIT="" OUT="" CACHE=$HERE/cache WORKDIR=""
ARGS=("$@")
while (( $# )); do
    case $1 in
        --kit) KIT=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --cache) CACHE=$2; shift 2 ;;
        --work) WORKDIR=$2; shift 2 ;;
        -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option $1" ;;
    esac
done
[[ $EUID == 0 ]] || die "run with sudo"
[[ -n $KIT && -n $OUT ]] || die "need --kit and --out (see --help)"
KIT=$(readlink -f "$KIT") OUT=$(readlink -m "$OUT") CACHE=$(readlink -m "$CACHE")
[[ ! -b $OUT ]] || die "--out must be a file, not a drive"
for f in "$KIT/cmp-quick.run" "$KIT/extras/cmp-quick-extras.tgz" "$KIT/extras/SHA256SUMS"; do
    [[ -s $f ]] || die "not a built quick kit, missing $f"
done

# Everything runs in private mount and process namespaces: whatever is mounted vanishes on exit.
if [[ -z ${CMP_INNS:-} ]]; then
    CMP_INNS=1 exec unshare --mount --pid --fork --mount-proc --kill-child bash "$(readlink -f "$0")" "${ARGS[@]}"
fi

if [[ -n ${DEBOOTSTRAP_DIR:-} ]]; then
    DEBOOTSTRAP=("$DEBOOTSTRAP_DIR/usr/sbin/debootstrap"); export DEBOOTSTRAP_DIR=$DEBOOTSTRAP_DIR/usr/share/debootstrap
else
    command -v debootstrap >/dev/null || die "debootstrap is missing: sudo apt install debootstrap"; DEBOOTSTRAP=(debootstrap)
fi
for c in sgdisk:gdisk mke2fs:e2fsprogs mkfs.vfat:dosfstools mcopy:mtools curl:curl git:git setpriv:util-linux; do
    command -v "${c%%:*}" >/dev/null || die "${c%%:*} is missing: sudo apt install ${c##*:}"
done

mkdir -p "$CACHE" "$(dirname "$OUT")"
if [[ -n $WORKDIR ]]; then
    W=$(mktemp -d "$WORKDIR/cmpusb.XXXXXX")
    trap 'umount -R "${W:?}/root/proc" "${W:?}/root/sys" "${W:?}/root/dev" 2>/dev/null; rm -rf --one-file-system "${W:?}"' EXIT
else
    avail=$(awk '/MemAvailable/ { print int($2 / 1048576) }' /proc/meminfo)
    (( avail >= 24 )) || die "only ${avail} GB of RAM free, building in RAM needs 24: use --work DIR"
    W=$(mktemp -d /tmp/cmpusb.XXXXXX); mount -t tmpfs -o size=24G,mode=755 cmpusb "$W"
fi
R=${W:?}/root; mkdir -p "$R"

say "Downloads"
fetch() {   # name url sha256
    if ! echo "$3  $CACHE/$1" | sha256sum -c --status 2>/dev/null; then
        curl -fL --retry 3 -o "$CACHE/$1" "$2" || die "download failed: $2"
        echo "$3  $CACHE/$1" | sha256sum -c --quiet || die "download is damaged: $1"
    fi
    echo "ok $1"
}
fetch "$RUN" "$RUN_URL" "$RUN_SHA"
fetch "$SRC" "$SRC_URL" "$SRC_SHA"
git clone -q "$UNLOCK_REPO" "$W/cmpunlocker"
git -C "$W/cmpunlocker" checkout -q "$UNLOCK_COMMIT" || die "cmpunlocker commit $UNLOCK_COMMIT not found"

say "Base system (Ubuntu 24.04)"
"${DEBOOTSTRAP[@]}" --arch=amd64 --variant=minbase --components=main,universe noble "$R" "$MIRROR"

# Chroot with its own /dev (no host disks or GPUs in it), read-only /sys, and no right to load kernel
# modules: the driver build scripts would otherwise act on the running kernel of this machine.
for m in proc sys dev; do umount -R "$R/$m" 2>/dev/null || true; done
mount -t proc proc "$R/proc"
mount -t sysfs -o ro,nosuid,nodev,noexec sysfs "$R/sys"
mount -t tmpfs -o mode=755 dev "$R/dev"
for n in "null 1 3" "zero 1 5" "full 1 7" "random 1 8" "urandom 1 9" "tty 5 0"; do
    read -r name major minor <<< "$n"; mknod -m 666 "$R/dev/$name" c "$major" "$minor"
done
mkdir "$R/dev/pts" "$R/dev/shm"; mount -t devpts -o newinstance,ptmxmode=0666 devpts "$R/dev/pts"
ln -s pts/ptmx "$R/dev/ptmx"; ln -s /proc/self/fd "$R/dev/fd"
inroot() {
    setpriv --bounding-set=-sys_module,-sys_rawio,-sys_boot --inh-caps=-all -- \
        chroot "$R" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive "$@"
}
caps=$(inroot sh -c 'sed -n "s/^CapBnd:[[:space:]]*//p" /proc/self/status')
[[ -n $caps ]] && (( (16#$caps >> 16 & 1) == 0 )) || die "could not drop the right to load kernel modules"

printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"; chmod +x "$R/usr/sbin/policy-rc.d"
printf 'deb %s noble main universe\ndeb %s noble-updates main universe\ndeb %s noble-security main universe\n' \
    "$MIRROR" "$MIRROR" "$MIRROR" > "$R/etc/apt/sources.list"
rm -f "${R:?}/etc/resolv.conf"; cp -L /etc/resolv.conf "$R/etc/resolv.conf"

say "Kernel $KVER and tools"
inroot apt-get update -q
inroot apt-get install -y -q --no-install-recommends systemd-sysv udev kmod initramfs-tools zstd \
    "linux-image-$KVER" "linux-modules-$KVER" \
    python3 pciutils procps xz-utils less nano libx11-6 libxext6 grub-efi-amd64-bin grub-common
BUILD_PKGS=("linux-headers-$KVER" gcc g++ make patch libc6-dev python3-yaml curl ca-certificates)
before=$(inroot dpkg-query -W -f '${Package}\n' | sort)
inroot apt-get install -y -q --no-install-recommends "${BUILD_PKGS[@]}"

say "Unlocked driver $NV (cmpunlocker $UNLOCK_COMMIT)"
B=$R/build; mkdir -p "$B/shim" "$B/drv" "$B/tmp"
cp -r "$W/cmpunlocker" "$B/"; cp "$CACHE/$SRC" "$B/drv/"
# cmpunlocker's build.sh expects to run on the target machine: give it the target's kernel version,
# and stubs for the commands that would load the driver.
printf '#!/bin/sh\n[ "$1" = -r ] && { echo %s; exit 0; }\nexec /usr/bin/uname "$@"\n' "$KVER" > "$B/shim/uname"
for c in modprobe systemctl update-initramfs; do printf '#!/bin/sh\nexit 0\n' > "$B/shim/$c"; done
chmod +x "$B"/shim/*
inroot env PATH=/build/shim:/usr/sbin:/usr/bin:/sbin:/bin CMPUNLOCKER_DRIVER_VERSION="$NV" CMPUNLOCKER_CARD_PROFILE=mixed \
    CMPUNLOCKER_BUILD_DIR=/build/drv bash /build/cmpunlocker/driver/build.sh > "$W/driver.log" 2>&1 \
    || { tail -30 "$W/driver.log"; cp "$W/driver.log" "$OUT.driver.log"; die "the driver did not build, see $OUT.driver.log"; }
cp "$W/driver.log" "$OUT.driver.log"
D=$R/lib/modules/$KVER/updates/cmpunlocker
for m in nvidia nvidia-uvm nvidia-modeset; do [[ -s $D/$m.ko ]] || die "$m.ko was not built"; done
inroot sh -c "strip --strip-debug /lib/modules/$KVER/updates/cmpunlocker/*.ko"

say "NVIDIA user-space files"
cp "$CACHE/$RUN" "$B/"
inroot env TMPDIR=/build/tmp sh "/build/$RUN" --silent --no-kernel-modules --no-x-check --no-nouveau-check \
    --no-systemd --no-install-compat32-libs \
    || { tail -30 "$R/var/log/nvidia-installer.log"; die "the NVIDIA files did not install"; }
for f in usr/bin/nvidia-smi usr/bin/nvidia-modprobe "lib/firmware/nvidia/$NV/gsp_tu10x.bin"; do
    [[ -e $R/$f ]] || die "missing after the NVIDIA install: $f"
done
# Only the driver's own modules: the kernel also ships unrelated nvidia* ones (framebuffer, laptop backlight).
other=$(find "$R/lib/modules" \( -name 'nvidia.ko*' -o -name 'nvidia-uvm.ko*' -o -name 'nvidia-modeset.ko*' -o -name 'nvidia-drm.ko*' \
    -o -name 'nvidia-peermem.ko*' \) ! -path '*/updates/cmpunlocker/*')
[[ -z $other ]] || die "a second NVIDIA driver is present: $other"

say "Removing the build tools"
added=$(comm -13 <(echo "$before") <(inroot dpkg-query -W -f '${Package}\n' | sort))
# shellcheck disable=SC2086
inroot apt-get purge -y -q $added
rm -rf "${B:?}" "${R:?}/usr/sbin/policy-rc.d" "${R:?}/var/cache/apt/archives" "${R:?}/var/lib/apt/lists" \
    "${R:?}/etc/resolv.conf" "${R:?}/var/log/nvidia-installer.log"
mkdir -p "$R/var/cache/apt/archives/partial" "$R/var/lib/apt/lists/partial"
inroot depmod -a "$KVER"
[[ $(inroot modinfo -k "$KVER" -F version nvidia) == "$NV" ]] || die "wrong driver version installed"

say "Quick kit and the start-up script"
payload_line=$(awk '/^__PAYLOAD_BELOW__$/ { print NR + 1; exit }' "$KIT/cmp-quick.run")
want=$(sed -n 's/^want=//p;/^__PAYLOAD_BELOW__$/q' "$KIT/cmp-quick.run")
have=$(tail -n +"$payload_line" "$KIT/cmp-quick.run" | sha256sum | cut -d' ' -f1)
[[ $want == "$have" ]] || die "$KIT/cmp-quick.run is damaged"
mkdir -p "$R/opt/cmp-extras"
tail -n +"$payload_line" "$KIT/cmp-quick.run" | tar xzf - --no-same-owner -C "$R/opt"
# Scripts come from this checkout, programs from the kit.
install -m 755 "$REPO/quick/cmp-quick" "$REPO/quick/run-tool" "$REPO/quick/run-memtest" "$R/opt/cmp-quick/"
install -m 755 "$REPO/quick/cmp-telemetry.sh" "$R/opt/cmp-quick/"
install -m 644 "$REPO/scripts/probe_cmp.py" "$R/opt/cmp-quick/"
cp "$KIT/extras/cmp-quick-extras.tgz" "$KIT/extras/SHA256SUMS" "$KIT"/extras/*.gguf "$R/opt/cmp-extras/"
(cd "$R/opt/cmp-extras" && sha256sum -c --quiet SHA256SUMS) || die "the model file did not copy correctly"
install -m 755 "$HERE/cmp-usb" "$R/usr/local/sbin/cmp-usb"
install -m 644 "$HERE/cmp-usb.service" "$R/etc/systemd/system/cmp-usb.service"

uuid=$(cat /proc/sys/kernel/random/uuid)
results_id=$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n' | tr a-f A-F)
cat > "$R/etc/fstab" <<EOT
UUID=$uuid / ext4 noatime,errors=remount-ro 0 1
UUID=${results_id:0:4}-${results_id:4} /results vfat umask=0022,nofail 0 0
tmpfs /tmp tmpfs size=6G,mode=1777 0 0
EOT
mkdir -p "$R/results" "$R/etc/systemd/journald.conf.d"
echo cmp-test > "$R/etc/hostname"; : > "$R/etc/machine-id"
printf '[Journal]\nStorage=volatile\n' > "$R/etc/systemd/journald.conf.d/cmp.conf"
echo 'kernel.printk = 3 4 1 3' > "$R/etc/sysctl.d/99-cmp.conf"
# cmp-usb loads the driver itself, so a bad card can't freeze the start-up.
cat > "$R/etc/modprobe.d/cmp-usb.conf" <<'EOT'
blacklist nouveau
options nouveau modeset=0
blacklist nvidiafb
blacklist nvidia
blacklist nvidia_drm
blacklist nvidia_modeset
blacklist nvidia_uvm
options nvidia NVreg_RegistryDwords="RmForceEnableGen2=1;RMPcieLinkSpeed=0x1"
EOT
inroot systemctl enable cmp-usb.service >/dev/null
inroot systemctl mask getty@tty1.service apt-daily.timer apt-daily-upgrade.timer >/dev/null

say "Boot files"
mkdir -p "$R/etc/initramfs-tools/conf.d"; echo RESUME=none > "$R/etc/initramfs-tools/conf.d/resume"
inroot update-initramfs -u -k "$KVER"
mkdir -p "$R/boot/grub"; cp -r "$R/usr/lib/grub/x86_64-efi" "$R/boot/grub/"
cat > "$R/boot/grub/grub.cfg" <<EOT
set timeout=2
set default=0
insmod all_video
menuentry "CMP 170HX test" {
    search --no-floppy --fs-uuid --set=root $uuid
    linux /boot/vmlinuz-$KVER root=UUID=$uuid ro quiet loglevel=3 modprobe.blacklist=nouveau iommu=pt ${EXTRA_CMDLINE:-}
    initrd /boot/initrd.img-$KVER
}
EOT
printf 'search --no-floppy --fs-uuid --set=root %s\nset prefix=($root)/boot/grub\nconfigfile $prefix/grub.cfg\n' "$uuid" > "$R/root/early.cfg"
inroot grub-mkimage -O x86_64-efi -p /boot/grub -c /root/early.cfg -o /root/BOOTX64.EFI \
    part_gpt part_msdos fat ext2 search search_fs_uuid normal configfile linux echo all_video
mv "$R/root/BOOTX64.EFI" "$W/BOOTX64.EFI"; rm -f "${R:?}/root/early.cfg"

say "Making the image"
for m in proc sys dev; do   # private to this namespace, so a lazy unmount is safe
    if mountpoint -q "$R/$m"; then umount -R "$R/$m" 2>/dev/null || umount -R -l "$R/$m"; fi
done
used=$(du -sxm "$R" | cut -f1)
root_mb=$(( used + used / 10 + 500 ))
total_mb=$(( 1 + 300 + 512 + root_mb + 2 ))
echo "system $used MB, image $total_mb MB"
(( total_mb <= MAX_MB )) || die "image would be $total_mb MB, more than $MAX_MB"
truncate -s 300M "$W/efi.img"; mkfs.vfat -F32 -n CMPBOOT "$W/efi.img" >/dev/null
MTOOLS_SKIP_CHECK=1 mmd -i "$W/efi.img" ::/EFI ::/EFI/BOOT
MTOOLS_SKIP_CHECK=1 mcopy -i "$W/efi.img" "$W/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI
truncate -s 512M "$W/res.img"; mkfs.vfat -F32 -n CMPRESULTS -i "$results_id" "$W/res.img" >/dev/null
printf 'Results of the CMP 170HX test are saved in cmp-quick-results here.\r\nThe reports hold card serial numbers: remove them before sharing.\r\n' > "$W/README.TXT"
MTOOLS_SKIP_CHECK=1 mcopy -i "$W/res.img" "$W/README.TXT" ::/README.TXT
mke2fs -q -t ext4 -L cmproot -U "$uuid" -O '^orphan_file,^metadata_csum_seed' -d "$R" "$W/root.img" "${root_mb}M"
img=$W/disk.img; truncate -s "${total_mb}M" "$img"
sgdisk -n1:2048:+300M -t1:ef00 -c1:CMPBOOT -n2:0:+512M -t2:0700 -c2:CMPRESULTS -n3:0:+"${root_mb}"M -t3:8300 -c3:cmproot "$img" >/dev/null
for part in "1 efi.img" "2 res.img" "3 root.img"; do
    read -r n file <<< "$part"
    start=$(sgdisk -i "$n" "$img" | awk '/^First sector:/ { print $3 }')
    dd if="$W/$file" of="$img" bs=1M seek=$(( start / 2048 )) conv=notrunc,sparse status=none
done

say "Writing $OUT and reading it back"
cp "$img" "$OUT"; sync "$OUT"
a=$(sha256sum "$img" | cut -d' ' -f1)
b=$(dd if="$OUT" bs=4M iflag=direct status=none 2>/dev/null | sha256sum | cut -d' ' -f1) || b=""
if [[ $a != "$b" ]]; then echo 3 > /proc/sys/vm/drop_caches; b=$(sha256sum "$OUT" | cut -d' ' -f1); fi
[[ $a == "$b" ]] || die "the written image differs from the build (RAM or disk fault): build again"
echo "$a  $(basename "$OUT")" > "$OUT.sha256"
owner=${SUDO_UID:-${PKEXEC_UID:-}}
[[ -z $owner ]] || chown "$owner" "$OUT" "$OUT.sha256" "$OUT.driver.log" 2>/dev/null || true
say "Done: $OUT ($total_mb MB)"
