#!/usr/bin/env bash
#
# Boots an image built by build-image.sh in QEMU (machine raspi0 = Pi Zero,
# or raspi3ap = Pi 3A+ for the Pi Zero 2 W, same BCM2837 SoC) and checks the SD card layout created by the first-boot setup:
#
#   p1 boot unchanged, p2 root grown to ROOT_SIZE, p3 FAT32 'USBDISK' in the
#   rest of the card, ext4 consistent, fstab entry, setup marked done, and on
#   a second boot p3 is mounted and the setup does not run again.
#   Also checks that cloud-init created the user from build-image.sh (default
#   usbpi/usbpi), set the hostname and enabled SSH with password login.
#
# Not covered (QEMU does not emulate it): USB gadget, Wi-Fi/AP, packages
# (no network), read-only overlay (needs the overlayroot package).
# See tests/README.md.
#
#   tests/qemu-layout-test.sh                    # build from the latest Lite image
#   tests/qemu-layout-test.sh -i raspios.img.xz  # build from a local stock image
#   tests/qemu-layout-test.sh -b built.img       # test an already built image (.img or .img.xz)
#   tests/qemu-layout-test.sh -m zero2           # Pi Zero 2 W (arm64) image

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(dirname "$SCRIPT_DIR")
WORK_DIR="${SCRIPT_DIR}/work"
CARD_SIZE="8G"
BOOT_TIMEOUT=1800
SOURCE_IMAGE=""
BUILT_IMAGE=""
MODEL="zero"
USB_FS_ARG=""

usage() {
    cat <<EOF
Usage: $0 [-m MODEL] [-F FS] [-i STOCK.img.xz | -b BUILT.img[.xz]] [-c CARD_SIZE] [-t SECONDS] [-w DIR]

  -m MODEL  zero (Pi Zero W, armhf, default) or zero2 (Pi Zero 2 W, arm64),
            passed to build-image.sh
  -F FS     file system of the USB drive, fat32 (default) or exfat, passed
            to build-image.sh (with -b it is read from the image)
  -i FILE   build the test image from this stock Raspberry Pi OS image
            (default: build-image.sh downloads the latest Lite armhf)
  -b FILE   skip the build, test this image made by build-image.sh
  -c SIZE   emulated SD card size, a power of two (default: ${CARD_SIZE})
  -t SEC    timeout for each boot (default: ${BOOT_TIMEOUT})
  -w DIR    work directory (default: ${WORK_DIR})

Environment: QEMU (default: qemu-system-arm, with -m zero2
qemu-system-aarch64), QEMU_ARGS (extra arguments).
EOF
    exit "${1:-0}"
}

while getopts "m:F:i:b:c:t:w:h" opt; do
    case "$opt" in
        m) MODEL="$OPTARG" ;;
        F) USB_FS_ARG="$OPTARG" ;;
        i) SOURCE_IMAGE="$OPTARG" ;;
        b) BUILT_IMAGE="$OPTARG" ;;
        c) CARD_SIZE="$OPTARG" ;;
        t) BOOT_TIMEOUT="$OPTARG" ;;
        w) WORK_DIR="$OPTARG" ;;
        h) usage 0 ;;
        *) usage 1 ;;
    esac
done

log()  { echo -e "\n==> $*"; }
die()  { echo "ERROR: $*" >&2; exit 2; }

# QEMU does not run the Pi firmware, so kernel, initramfs and device tree are
# passed directly. The device trees used have the PL011 UART free for the
# console (on the Zero W / Zero 2 W trees it belongs to Bluetooth, and the
# mini UART does not work in QEMU).
case "$MODEL" in
    zero|zerow|zero-w)
        MODEL=zero; QEMU="${QEMU:-qemu-system-arm}"; MACHINE=raspi0
        KERNEL=kernel.img; INITRD=initramfs; DTB=bcm2708-rpi-zero.dtb; UART=0x20201000 ;;
    zero2|zero2w|zero2-w)
        MODEL=zero2; QEMU="${QEMU:-qemu-system-aarch64}"; MACHINE=raspi3ap
        KERNEL=kernel8.img; INITRD=initramfs8; DTB=bcm2710-rpi-cm3.dtb; UART=0x3f201000 ;;
    *) die "Unknown model '${MODEL}', use -m zero or -m zero2." ;;
esac

for cmd in "$QEMU" sfdisk debugfs e2fsck mcopy minfo xz truncate numfmt; do
    command -v "$cmd" >/dev/null || die "Missing tool: $cmd (packages: qemu-system-arm fdisk e2fsprogs mtools xz-utils)"
done
"$QEMU" -M help | grep -q "^${MACHINE} " || die "${QEMU} does not support the ${MACHINE} machine (QEMU >= 6.2 needed)."

CARD_BYTES=$(numfmt --from=iec "$CARD_SIZE")
[ $((CARD_BYTES & (CARD_BYTES - 1))) -eq 0 ] || die "Card size must be a power of two (QEMU SD card limitation)."

mkdir -p "$WORK_DIR"
SD="${WORK_DIR}/sd.img"
QEMU_PID=""
cleanup() {
    if [ -n "$QEMU_PID" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
        kill "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# --- Build -------------------------------------------------------------------

if [ -z "$BUILT_IMAGE" ]; then
    log "Building image with build-image.sh"
    BUILT_IMAGE="${WORK_DIR}/test-usb-storage.img"
    args=(-m "$MODEL" -n -w "$WORK_DIR" -o "$BUILT_IMAGE")
    [ -n "$USB_FS_ARG" ] && args+=(-F "$USB_FS_ARG")
    [ -n "$SOURCE_IMAGE" ] && args+=(-i "$SOURCE_IMAGE")
    "${REPO_DIR}/build-image.sh" "${args[@]}"
fi
[ -f "$BUILT_IMAGE" ] || die "Image not found: $BUILT_IMAGE"

log "Preparing emulated SD card (${CARD_SIZE})"
# Sparse copy: blocks of zeros (most of the free space in the image) take
# no disk space; the 8 GB card is extended with a hole below as well.
case "$BUILT_IMAGE" in
    *.xz) xz -dc "$BUILT_IMAGE" | dd of="$SD" bs=4M iflag=fullblock conv=sparse status=none ;;
    *)    cp --sparse=always "$BUILT_IMAGE" "$SD" ;;
esac
[ "$(stat -c %s "$SD")" -le "$CARD_BYTES" ] || die "Image is bigger than the card size ${CARD_SIZE}."

# Field of partition N from 'sfdisk -d': "start=     1064960," (value in the
# next word) or "type=c" (value in the same word).
part_field() {
    sfdisk -d "$SD" | awk -v n="$1" -v key="$2" '
        $1 ~ n"$" && $2 == ":" {
            for (i = 3; i <= NF; i++) if ($i ~ "^"key"=") {
                v = substr($i, length(key) + 2)
                if (v == "") v = $(i+1)
                gsub(/[^0-9a-zA-Z]/, "", v); print v
            }
        }'
}
P1_START=$(part_field 1 start); P1_SIZE=$(part_field 1 size)
P2_START=$(part_field 2 start)
EXT="${SD}?offset=$((P2_START * 512))"
FAT="${SD}@@$((P1_START * 512))"
[ -z "$(part_field 3 start)" ] || die "The image already has a third partition."

# Kernel, initramfs and device tree, QEMU does not run the Pi firmware.
for f in "$KERNEL" "$INITRD" "$DTB" cmdline.txt; do
    mcopy -n -i "$FAT" "::/$f" "${WORK_DIR}/$f"
done
ROOT_PARTUUID=$(grep -o 'root=PARTUUID=[^ ]*' "${WORK_DIR}/cmdline.txt" | cut -d= -f3)
[ -n "$ROOT_PARTUUID" ] || die "No root=PARTUUID in cmdline.txt."
ROOT_SIZE=$(debugfs -R "cat /etc/usb-storage.conf" "$EXT" 2>/dev/null | sed -n 's/^ROOT_SIZE="\(.*\)"/\1/p')
[ -n "$ROOT_SIZE" ] || die "No ROOT_SIZE in /etc/usb-storage.conf, not an image from build-image.sh?"
USB_FS=$(debugfs -R "cat /etc/usb-storage.conf" "$EXT" 2>/dev/null | sed -n 's/^USB_FS="\(.*\)"/\1/p')
USB_FS=${USB_FS:-fat32}
case "$USB_FS" in
    exfat) FS_NAME=exFAT; FS_PART_TYPE=07; FS_MOUNT=exfat ;;
    *)     FS_NAME=FAT32; FS_PART_TYPE=0c; FS_MOUNT=vfat ;;
esac
# User, password hash and hostname from the cloud-init seed of build-image.sh.
mcopy -n -i "$FAT" ::/user-data "${WORK_DIR}/user-data"
USER_NAME=$(sed -n 's/^- name: //p' "${WORK_DIR}/user-data" | head -1)
PASSWORD_HASH=$(sed -n 's/^  passwd: "\(.*\)"$/\1/p' "${WORK_DIR}/user-data" | head -1)
HOST_NAME=$(sed -n 's/^hostname: //p' "${WORK_DIR}/user-data")
[ -n "$USER_NAME" ] && [ -n "$PASSWORD_HASH" ] && [ -n "$HOST_NAME" ] \
    || die "No user/hostname in user-data, not an image from build-image.sh?"

# Test-only changes inside the emulated card:
#  - no packages (no network in QEMU),
#  - sync when the setup is done.
log "Applying test-only changes (no packages, sync after setup)"
debugfs -R "cat /etc/usb-storage.conf" "$EXT" 2>/dev/null | sed 's/^PACKAGES=.*/PACKAGES=""/' > "${WORK_DIR}/usb-storage.conf"
printf '[Service]\nExecStartPost=/bin/sync\n' > "${WORK_DIR}/test.conf"
DROPIN=/etc/systemd/system/usb-storage-setup.service.d
cat > "${WORK_DIR}/debugfs.cmds" <<EOF
rm /etc/usb-storage.conf
cd /etc
write ${WORK_DIR}/usb-storage.conf usb-storage.conf
sif /etc/usb-storage.conf uid 0
sif /etc/usb-storage.conf gid 0
mkdir ${DROPIN}
cd ${DROPIN}
write ${WORK_DIR}/test.conf test.conf
sif ${DROPIN}/test.conf uid 0
sif ${DROPIN}/test.conf gid 0
EOF
debugfs -w -f "${WORK_DIR}/debugfs.cmds" "$EXT" >/dev/null 2>&1
debugfs -R "cat ${DROPIN}/test.conf" "$EXT" 2>/dev/null | grep -q ExecStartPost || die "Could not apply test changes."

truncate -s "$CARD_BYTES" "$SD"

# --- Boot --------------------------------------------------------------------

# bcm2835_power is not emulated by QEMU and crashes the kernel, so it is
# skipped. The emulated ARMv6 is so slow that udev needs over a minute to
# create the disk devices; systemd waits 90 s for them by default and then
# goes to emergency mode, so it waits longer here.
APPEND="earlycon=pl011,mmio32,${UART} console=ttyAMA0,115200 \
initcall_blacklist=bcm2835_power_driver_init,bcm2835_pm_driver_init \
systemd.default_device_timeout_sec=600 \
root=PARTUUID=${ROOT_PARTUUID} rootfstype=ext4 fsck.repair=yes rootwait"

# boot LOG SUCCESS_REGEXES FAILURE_REGEX [extra qemu args]
# SUCCESS_REGEXES: one or more regexes separated by newlines, all must match.
boot() {
    local log_file="$1" ok="$2" fail="$3" pattern all
    shift 3
    rm -f "$log_file"
    # shellcheck disable=SC2086
    "$QEMU" -M "$MACHINE" -kernel "${WORK_DIR}/${KERNEL}" -initrd "${WORK_DIR}/${INITRD}" \
        -dtb "${WORK_DIR}/${DTB}" -drive "file=${SD},if=sd,format=raw" \
        -append "$APPEND" -display none -serial "file:${log_file}" -monitor none \
        "$@" ${QEMU_ARGS:-} &
    QEMU_PID=$!

    local start=$SECONDS result=timeout
    while [ $((SECONDS - start)) -lt "$BOOT_TIMEOUT" ]; do
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then result="qemu exited"; break; fi
        if [ -f "$log_file" ]; then
            if grep -Eq "$fail" "$log_file"; then result=failure; break; fi
            all=1
            while IFS= read -r pattern; do
                grep -aEq "$pattern" "$log_file" || { all=0; break; }
            done <<< "$ok"
            if [ "$all" -eq 1 ]; then result=ok; break; fi
        fi
        sleep 5
    done
    [ "$result" = ok ] && sleep 10   # let the final sync finish

    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    echo "boot finished: ${result} after $((SECONDS - start)) s (log: ${log_file})"
    [ "$result" = ok ]
}

# QEMU is stopped hard after a boot, the ext4 journal of the card is not
# replayed. Replay it before the card is read or changed with debugfs: else
# the kernel replays it on the next boot over the debugfs changes (the units
# for the second boot never showed up). Only the journal, no repairs, so the
# consistency check below still means something. e2fsck cannot replay it
# through "file?offset=", the root partition is copied out and back.
ext_replay_journal() {
    local root="${WORK_DIR}/root-journal.img" off size rc=0
    # -c: with stale bitmap checksums debugfs would not open it and the
    # replay would be skipped.
    debugfs -c -R stats "$EXT" 2>/dev/null | grep needs_recovery >/dev/null || return 0
    off=$(( $(part_field 2 start) * 512 )); size=$(( $(part_field 2 size) * 512 ))
    dd if="$SD" of="$root" bs=4M iflag=skip_bytes,count_bytes skip="$off" count="$size" conv=sparse status=none
    e2fsck -E journal_only -y "$root" >/dev/null 2>&1 || rc=$?
    [ "$rc" -le 1 ] || { rm -f "$root"; die "Replaying the ext4 journal of the card failed (e2fsck exit ${rc})."; }
    dd if="$root" of="$SD" bs=4M oflag=seek_bytes seek="$off" conv=notrunc status=none
    rm -f "$root"
}

log "First boot (emulation is slow, this takes several minutes)"
# cloud-init creates the user and enables SSH, wait for its last stage too.
boot "${WORK_DIR}/boot1.log" $'usb-storage-setup: done\nFinished.*cloud-final\\.service' \
    'Kernel panic|Internal error|Failed to start.*usb-storage-setup|usb-storage-setup\.service: Main process exited' \
    || { grep 'usb-storage-setup' "${WORK_DIR}/boot1.log" | tail -20; die "First boot failed."; }
grep -a 'usb-storage-setup: ' "${WORK_DIR}/boot1.log" | sed 's/^.*usb-storage-setup: /  setup: /'
ext_replay_journal

# --- Checks ------------------------------------------------------------------

log "Checking card layout"
FAILED=0
# check DESCRIPTION COMMAND...: PASS when COMMAND succeeds.
check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then echo "  PASS  $desc"; else echo "  FAIL  $desc"; FAILED=1; fi
}

# Conditions for check. Regular expressions are extended (grep -E) and
# match per line.
eq()         { [ "$1" = "$2" ]; }                       # eq A B
has()        { grep -Eq -- "$1" <<< "$2"; }             # has REGEX TEXT
in_log()     { grep -aEq -- "$1" "$2"; }                # in_log REGEX FILE
not_in_log() { ! grep -aEq -- "$1" "$2"; }              # not_in_log REGEX FILE
not()        { ! "$@"; }                                # not COMMAND...

# Files in the root filesystem of the emulated card. Read with -c (no
# bitmaps): after QEMU is stopped hard their checksums can be stale and
# debugfs would not open the file system at all.
ext_cat()    { debugfs -c -R "cat $1" "$EXT" 2>/dev/null; }
ext_exists() { debugfs -c -R "stat $1" "$EXT" 2>&1 | grep -q '^Inode:'; }
ext_link()   { debugfs -c -R "stat $1" "$EXT" 2>/dev/null | sed -n 's/^Fast link dest: "\(.*\)"$/\1/p'; }
ext_has()    { has "$2" "$(ext_cat "$1")"; }            # ext_has FILE REGEX

# hex_at OFFSET COUNT: bytes of the emulated card as one hex string.
hex_at()     { od -An -tx1 -j "$1" -N "$2" "$SD" | tr -d ' \n'; }

sfdisk -l "$SD" | grep -E "^${SD}[0-9]" | sed "s|${SD}|  sd.img|"

CARD_SECTORS=$((CARD_BYTES / 512))
ROOT_SECTORS=$(( $(numfmt --from=iec "$ROOT_SIZE") / 512 / 2048 * 2048 ))
P2_SIZE=$(part_field 2 size)
P3_START=$(part_field 3 start); P3_SIZE=$(part_field 3 size); P3_TYPE=$(part_field 3 type)
P3_EXPECTED_START=$(( (P2_START + ROOT_SECTORS + 2047) / 2048 * 2048 ))

check "p1 boot unchanged"                      eq "$(part_field 1 start):$(part_field 1 size)" "${P1_START}:${P1_SIZE}"
check "p2 root is ${ROOT_SIZE}"               eq "$P2_SIZE" "$ROOT_SECTORS"
check "p3 exists"                             test -n "$P3_START"
check "p3 starts right behind root"           eq "${P3_START:-}" "$P3_EXPECTED_START"
check "p3 ends at the end of the card"        eq "$(( ${P3_START:-0} + ${P3_SIZE:-0} ))" "$CARD_SECTORS"
check "p3 type is FAT32 (c)"                  eq "${P3_TYPE:-}" "c"
check "root ext4 is consistent"               e2fsck -fn "$EXT"
EXT_BLOCKS=$(debugfs -R stats "$EXT" 2>/dev/null | awk -F: '/^Block count/ { gsub(/ /, "", $2); print $2 }')
check "root ext4 fills its partition"         eq "$((EXT_BLOCKS * 8))" "$P2_SIZE"
if [ -n "$P3_START" ]; then
    # The USB drive (p3) has its own partition table: one active FAT32 (LBA)
    # partition at 1 MiB. MBR entry 1 is at byte 446: flag, ..., type at +4,
    # start sector (little endian) at +8.
    P3_MBR=$((P3_START * 512))
    P3_FAT="${SD}@@$(( (P3_START + 2048) * 512 ))"
    check "USB drive has a partition table"   eq "$(hex_at $((P3_MBR + 510)) 2)" "55aa"
    check "USB drive partition is active"     eq "$(hex_at $((P3_MBR + 446)) 1)" "80"
    check "USB drive partition type ${FS_PART_TYPE} (${FS_NAME})" eq "$(hex_at $((P3_MBR + 450)) 1)" "$FS_PART_TYPE"
    check "USB drive partition starts at 1 MiB" eq "$(hex_at $((P3_MBR + 454)) 4)" "00080000"
    check "setup formatted it as ${FS_NAME}"  in_log "usb-storage-setup: formatting the USB drive as ${FS_NAME}" "${WORK_DIR}/boot1.log"
    if [ "$USB_FS" = exfat ]; then
        # exFAT boot sector: "EXFAT   " at byte 3.
        check "USB drive file system is exFAT" eq "$(hex_at $(( (P3_START + 2048) * 512 + 3 )) 8)" "4558464154202020"
    else
        check "USB drive file system is FAT32" has 'disk type="FAT32' "$(minfo -i "$P3_FAT" ::)"
        check "USB drive label is USBDISK"    has 'USBDISK' "$(mlabel -s -i "$P3_FAT" ::)"
    fi
fi
check "fstab mounts p3 at /mnt/usb_share"      ext_has /etc/fstab "PARTUUID=.*-03 /mnt/usb_share ${FS_MOUNT} loop,offset=1048576,"
check "setup is marked done"                  ext_exists /var/lib/usb-storage/setup-done
check "stock resize did not run"              not_in_log 'rpi-resize|growpart' "${WORK_DIR}/boot1.log"
check "no setup warning"                      not_in_log '!!! USB storage setup' "${WORK_DIR}/boot1.log"
check "no warning file on boot partition"     not mdir -i "$FAT" ::/USB-STORAGE-WARNING.txt

log "Checking user, hostname and SSH (cloud-init)"
check "user ${USER_NAME} exists (uid 1000)"   ext_has /etc/passwd "^${USER_NAME}:x:1000:1000:.*:/home/${USER_NAME}:/bin/bash\$"
check "user has the password from the build"  eq "$(ext_cat /etc/shadow | awk -F: -v u="$USER_NAME" '$1 == u { print $2 }')" "$PASSWORD_HASH"
check "user is in the sudo group"             ext_has /etc/group "^sudo:.*[:,]${USER_NAME}(,|\$)"
check "home directory exists"                 ext_exists "/home/${USER_NAME}"
check "interactive user dialog disabled"      eq "$(ext_link /etc/systemd/system/userconfig.service)" "/dev/null"
check "hostname is ${HOST_NAME}"              eq "$(ext_cat /etc/hostname)" "$HOST_NAME"
check "SSH service enabled"                   ext_exists /etc/systemd/system/multi-user.target.wants/ssh.service
check "SSH password login enabled"            ext_has /etc/ssh/sshd_config.d/50-cloud-init.conf '^PasswordAuthentication yes$'
# Samba is not installed in the test, the setup keeps the hash for later.
check "Samba user and password hash ready"    ext_has /var/lib/usb-storage/samba-user "^${USER_NAME}:[0-9A-F]{32}\$"

# --- Second boot (snapshot, the card is not changed) --------------------------

# Test-only: the USB export watcher logs to the console, a separate unit
# writes a file to the drive 20 s after the watcher started (a background
# process of ExecStartPost= would not survive) and the re-export has to
# come 2 s after the change (g_mass_storage itself fails, QEMU has no USB
# device controller).
ext_cat /etc/usb-storage.conf | sed 's/^REFRESH_DELAY=.*/REFRESH_DELAY=2/' > "${WORK_DIR}/usb-storage.conf"
printf '%s\n' '[Service]' 'StandardOutput=journal+console' 'StandardError=journal+console' \
    > "${WORK_DIR}/share-test.conf"
printf '%s\n' '[Unit]' 'Description=QEMU test: write a file to the USB drive' \
    'After=usb-share.service' 'Requires=usb-share.service' \
    '[Service]' 'Type=oneshot' 'StandardOutput=journal+console' \
    "ExecStart=/bin/sh -c 'sleep 20; echo test > /mnt/usb_share/qemu-test.txt && echo \"qemu-test: file written\"'" \
    > "${WORK_DIR}/qemu-test-write.service"
SHARE_DROPIN=/etc/systemd/system/usb-share.service.d
cat > "${WORK_DIR}/debugfs.cmds" <<EOF
rm /etc/usb-storage.conf
cd /etc
write ${WORK_DIR}/usb-storage.conf usb-storage.conf
sif /etc/usb-storage.conf uid 0
sif /etc/usb-storage.conf gid 0
mkdir ${SHARE_DROPIN}
cd ${SHARE_DROPIN}
write ${WORK_DIR}/share-test.conf test.conf
sif ${SHARE_DROPIN}/test.conf uid 0
sif ${SHARE_DROPIN}/test.conf gid 0
cd /etc/systemd/system
write ${WORK_DIR}/qemu-test-write.service qemu-test-write.service
sif /etc/systemd/system/qemu-test-write.service uid 0
sif /etc/systemd/system/qemu-test-write.service gid 0
symlink /etc/systemd/system/multi-user.target.wants/qemu-test-write.service /etc/systemd/system/qemu-test-write.service
EOF
debugfs -w -f "${WORK_DIR}/debugfs.cmds" "$EXT" >/dev/null 2>&1
ext_exists "${SHARE_DROPIN}/test.conf" && ext_exists /etc/systemd/system/multi-user.target.wants/qemu-test-write.service \
    || die "Could not prepare the second boot."

log "Second boot (p3 mounted, setup skipped, USB export watcher)"
if boot "${WORK_DIR}/boot2.log" "${HOST_NAME} login:"$'\n''usb-share-watch: files changed, re-exporting' \
        'Kernel panic|Internal error' -snapshot; then
    # The console output has colour codes between the words.
    check "p3 is mounted on second boot"      in_log 'Mounted.*mnt-usb_share\.mount' "${WORK_DIR}/boot2.log"
    check "setup does not run again"          not_in_log 'usb-storage-setup: ' "${WORK_DIR}/boot2.log"
    check "SSH server started"                in_log 'Started.*(ssh\.service|OpenBSD Secure Shell)' "${WORK_DIR}/boot2.log"
    check "USB export watcher started"        in_log 'Started.*usb-share\.service' "${WORK_DIR}/boot2.log"
    check "test file written to the drive"    in_log 'qemu-test: file written' "${WORK_DIR}/boot2.log"
    check "drive re-exported after a change"  in_log 'usb-share-watch: files changed, re-exporting' "${WORK_DIR}/boot2.log"
    check "watcher keeps running"             not_in_log 'usb-share-watch: (inotifywait|.*not found)' "${WORK_DIR}/boot2.log"
else
    echo "  FAIL  second boot"; FAILED=1
fi

# --- Third boot: packages cannot be installed ---------------------------------

# The setup runs again with a package to install. There is no network in
# QEMU, so it has to fail and show the warning. Changes the card, the checks
# above are done.
log "Third boot (no network for the packages, setup shows a warning)"
ext_cat /etc/usb-storage.conf | sed 's/^PACKAGES=.*/PACKAGES="samba"/' > "${WORK_DIR}/usb-storage.conf"
printf 'APT_ATTEMPTS=1\nAPT_RETRY_DELAY=1\n' >> "${WORK_DIR}/usb-storage.conf"
cat > "${WORK_DIR}/debugfs.cmds" <<EOF
rm /var/lib/usb-storage/setup-done
rm /etc/usb-storage.conf
cd /etc
write ${WORK_DIR}/usb-storage.conf usb-storage.conf
sif /etc/usb-storage.conf uid 0
sif /etc/usb-storage.conf gid 0
EOF
debugfs -w -f "${WORK_DIR}/debugfs.cmds" "$EXT" >/dev/null 2>&1
ext_exists /var/lib/usb-storage/setup-done && die "Could not prepare the third boot."
WARNING='!!! USB storage setup: Packages not installed \(samba\)'
# apt builds its package cache first, which takes many minutes in the
# emulation (8+ on the Zero 2 W): this boot gets twice the time.
if BOOT_TIMEOUT=$((BOOT_TIMEOUT * 2)) boot "${WORK_DIR}/boot3.log" "${WARNING}"$'\n'"${HOST_NAME} login:" 'Kernel panic|Internal error'; then
    ext_replay_journal
    check "warning on the console"            in_log "$WARNING" "${WORK_DIR}/boot3.log"
    check "warning names the cause"           in_log 'No Wi-Fi network is configured' "${WORK_DIR}/boot3.log"
    check "warning above the login prompt"    eq "$(ext_link /etc/issue.d/usb-storage.issue)" "/run/usb-storage/warning.issue"
    check "warning file on boot partition"    has 'Packages not installed' "$(mtype -i "$FAT" ::/USB-STORAGE-WARNING.txt)"
    check "setup is not marked done"          not ext_exists /var/lib/usb-storage/setup-done
else
    echo "  FAIL  third boot"; FAILED=1
fi

echo
if [ "$FAILED" -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
exit "$FAILED"
