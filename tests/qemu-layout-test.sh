#!/usr/bin/env bash
#
# Boots an image built by build-image.sh in QEMU (machine raspi0 = Pi Zero)
# and checks the SD card layout created by the first-boot setup:
#
#   p1 boot unchanged, p2 root grown to ROOT_SIZE, p3 FAT32 'USBDISK' in the
#   rest of the card, ext4 consistent, fstab entry, setup marked done, and on
#   a second boot p3 is mounted and the setup does not run again.
#
# Not covered (QEMU does not emulate it): USB gadget, Wi-Fi/AP, packages
# (no network), read-only overlay (needs the overlayroot package).
# See tests/README.md.
#
#   tests/qemu-layout-test.sh                    # build from the latest Lite image
#   tests/qemu-layout-test.sh -i raspios.img.xz  # build from a local stock image
#   tests/qemu-layout-test.sh -b built.img.xz    # test an already built image

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(dirname "$SCRIPT_DIR")
WORK_DIR="${SCRIPT_DIR}/work"
CARD_SIZE="8G"
BOOT_TIMEOUT=1800
SOURCE_IMAGE=""
BUILT_IMAGE=""
QEMU="${QEMU:-qemu-system-arm}"

usage() {
    cat <<EOF
Usage: $0 [-i STOCK.img.xz | -b BUILT.img.xz] [-c CARD_SIZE] [-t SECONDS] [-w DIR]

  -i FILE   build the test image from this stock Raspberry Pi OS image
            (default: build-image.sh downloads the latest Lite armhf)
  -b FILE   skip the build, test this image made by build-image.sh
  -c SIZE   emulated SD card size, a power of two (default: ${CARD_SIZE})
  -t SEC    timeout for each boot (default: ${BOOT_TIMEOUT})
  -w DIR    work directory (default: ${WORK_DIR})

Environment: QEMU (default: qemu-system-arm), QEMU_ARGS (extra arguments).
EOF
    exit "${1:-0}"
}

while getopts "i:b:c:t:w:h" opt; do
    case "$opt" in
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

for cmd in "$QEMU" sfdisk debugfs e2fsck mcopy minfo xz truncate numfmt; do
    command -v "$cmd" >/dev/null || die "Missing tool: $cmd (packages: qemu-system-arm fdisk e2fsprogs mtools xz-utils)"
done
"$QEMU" -M help | grep -q '^raspi0 ' || die "${QEMU} does not support the raspi0 machine (QEMU >= 6.2 needed)."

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
    BUILT_IMAGE="${WORK_DIR}/test-usb-storage.img.xz"
    args=(-n -w "$WORK_DIR" -o "$BUILT_IMAGE")
    [ -n "$SOURCE_IMAGE" ] && args+=(-i "$SOURCE_IMAGE")
    "${REPO_DIR}/build-image.sh" "${args[@]}"
fi
[ -f "$BUILT_IMAGE" ] || die "Image not found: $BUILT_IMAGE"

log "Preparing emulated SD card (${CARD_SIZE})"
xz -dc "$BUILT_IMAGE" > "$SD"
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
for f in kernel.img initramfs bcm2708-rpi-zero.dtb cmdline.txt; do
    mcopy -n -i "$FAT" "::/$f" "${WORK_DIR}/$f"
done
ROOT_PARTUUID=$(grep -o 'root=PARTUUID=[^ ]*' "${WORK_DIR}/cmdline.txt" | cut -d= -f3)
[ -n "$ROOT_PARTUUID" ] || die "No root=PARTUUID in cmdline.txt."
ROOT_SIZE=$(debugfs -R "cat /etc/usb-storage.conf" "$EXT" 2>/dev/null | sed -n 's/^ROOT_SIZE="\(.*\)"/\1/p')
[ -n "$ROOT_SIZE" ] || die "No ROOT_SIZE in /etc/usb-storage.conf, not an image from build-image.sh?"

# Test-only changes inside the emulated card:
#  - no packages (no network in QEMU),
#  - setup output on the serial console, sync when done.
log "Applying test-only changes (no packages, setup log on console)"
debugfs -R "cat /etc/usb-storage.conf" "$EXT" 2>/dev/null | sed 's/^PACKAGES=.*/PACKAGES=""/' > "${WORK_DIR}/usb-storage.conf"
printf '[Service]\nStandardOutput=journal+console\nStandardError=journal+console\nExecStartPost=/bin/sync\n' > "${WORK_DIR}/test.conf"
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

# Zero (not Zero W) device tree: on the Zero W the PL011 UART belongs to
# Bluetooth and the console stays silent. bcm2835_power is not emulated by
# QEMU and crashes the kernel, so it is skipped.
APPEND="earlycon=pl011,mmio32,0x20201000 console=ttyAMA0,115200 \
initcall_blacklist=bcm2835_power_driver_init,bcm2835_pm_driver_init \
root=PARTUUID=${ROOT_PARTUUID} rootfstype=ext4 fsck.repair=yes rootwait"

# boot LOG SUCCESS_REGEX FAILURE_REGEX [extra qemu args]
boot() {
    local log_file="$1" ok="$2" fail="$3"
    shift 3
    rm -f "$log_file"
    # shellcheck disable=SC2086
    "$QEMU" -M raspi0 -kernel "${WORK_DIR}/kernel.img" -initrd "${WORK_DIR}/initramfs" \
        -dtb "${WORK_DIR}/bcm2708-rpi-zero.dtb" -drive "file=${SD},if=sd,format=raw" \
        -append "$APPEND" -display none -serial "file:${log_file}" -monitor none \
        "$@" ${QEMU_ARGS:-} &
    QEMU_PID=$!

    local start=$SECONDS result=timeout
    while [ $((SECONDS - start)) -lt "$BOOT_TIMEOUT" ]; do
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then result="qemu exited"; break; fi
        if [ -f "$log_file" ]; then
            if grep -Eq "$fail" "$log_file"; then result=failure; break; fi
            if grep -Eq "$ok" "$log_file"; then result=ok; break; fi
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

log "First boot (emulation is slow, this takes several minutes)"
boot "${WORK_DIR}/boot1.log" 'usb-storage-setup: done' \
    'Kernel panic|Internal error|Failed to start.*usb-storage-setup|usb-storage-setup\.service: Main process exited' \
    || { grep 'usb-storage-setup' "${WORK_DIR}/boot1.log" | tail -20; die "First boot failed."; }
grep -a 'usb-storage-setup: ' "${WORK_DIR}/boot1.log" | sed 's/^.*usb-storage-setup: /  setup: /'

# --- Checks ------------------------------------------------------------------

log "Checking card layout"
FAILED=0
check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then echo "  PASS  $desc"; else echo "  FAIL  $desc"; FAILED=1; fi
}
eq() { [ "$1" = "$2" ]; }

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
    P3_FAT="${SD}@@$((P3_START * 512))"
    check "p3 is FAT32"                       sh -c "minfo -i '$P3_FAT' :: | grep -q 'disk type=\"FAT32'"
    check "p3 label is USBDISK"               sh -c "mlabel -s -i '$P3_FAT' :: | grep -q USBDISK"
fi
check "fstab mounts p3 at /mnt/usb_share"      sh -c "debugfs -R 'cat /etc/fstab' '$EXT' 2>/dev/null | grep -q 'PARTUUID=.*-03 /mnt/usb_share vfat'"
check "setup is marked done"                  sh -c "debugfs -R 'stat /var/lib/usb-storage/setup-done' '$EXT' 2>&1 | grep -q '^Inode:'"
check "stock resize did not run"              sh -c "! grep -Eq 'rpi-resize|growpart' '${WORK_DIR}/boot1.log'"

# --- Second boot (snapshot, the card is not changed) --------------------------

log "Second boot (p3 mounted, setup skipped)"
if boot "${WORK_DIR}/boot2.log" 'login:' 'Kernel panic|Internal error' -snapshot; then
    # The console output has colour codes between the words.
    check "p3 is mounted on second boot"      grep -aq 'Mounted.*mnt-usb_share\.mount' "${WORK_DIR}/boot2.log"
    check "setup does not run again"          sh -c "! grep -q 'usb-storage-setup: ' '${WORK_DIR}/boot2.log'"
else
    echo "  FAIL  second boot"; FAILED=1
fi

echo
if [ "$FAILED" -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
exit "$FAILED"
