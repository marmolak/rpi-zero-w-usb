#!/usr/bin/env bash
#
# Build a Raspberry Pi OS (Trixie, Lite) image that turns a Pi Zero W (armhf)
# or a Pi Zero 2 W (arm64, -m zero2) into a USB mass storage device.
#
# Everything is done offline on a Linux PC, directly on the image file
# (debugfs for ext4, mtools for FAT), so no mounting and no root is needed:
#   1. download the latest Raspberry Pi OS Lite (armhf or arm64) and verify
#      its sha256
#   2. disable the first-boot auto-resize (the root partition would otherwise
#      take the whole SD card)
#   3. install the USB storage setup (dwc2 overlay, services, scripts), the
#      user, hostname, SSH and Wi-Fi client, and optionally a Wi-Fi access
#      point and a read-only root overlay
#   4. optionally preinstall packages in a qemu chroot (needs root)
#   5. optionally (-z) compress the result to .img.xz (small to transfer,
#      Imager flashes it directly)
#
# On first boot the Pi grows the root partition to a fixed size (default 3G)
# and creates a separate FAT32 partition (p3) in the rest of the card, which
# it exports via g_mass_storage. Growing ext4 and appending a partition are
# both safe on a running system, only shrinking is not.
#
# The result can be written with dd, it needs no Raspberry Pi Imager
# customisation (default user usbpi/usbpi, SSH on). Imager ("Use custom") with
# OS customisation works too and replaces the user/hostname/SSH settings.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Latest Lite image per architecture: the Pi Zero W (ARMv6) only runs armhf,
# the Pi Zero 2 W (Cortex-A53) runs arm64.
LATEST_URL_ARMHF="https://downloads.raspberrypi.com/raspios_lite_armhf_latest"
LATEST_URL_ARM64="https://downloads.raspberrypi.com/raspios_lite_arm64_latest"
# Packages the Pi needs. Installed into the image via chroot if run as root
# with qemu-arm/qemu-aarch64 binfmt available, otherwise on first boot (needs network).
PACKAGES="samba wsdd-server inotify-tools dosfstools"

MODEL="zero"
ROOT_SIZE="3G"
WORK_DIR="${SCRIPT_DIR}/work"
OUTPUT=""
SOURCE_IMAGE=""
SOURCE_URL=""
SOURCE_SHA256=""
USE_CHROOT=1
COMPRESS=0
AP_SSID=""
AP_PASSWORD=""
AP_ADDRESS="192.168.4.1/24"
WIFI_SSID=""
WIFI_PASSWORD=""
WIFI_PASSWORD_SET=0
WIFI_HIDDEN=0
USER_NAME="usbpi"
USER_PASSWORD="usbpi"
SSH_KEY_FILE=""
HOST_NAME="usbpi"
WIFI_COUNTRY="CZ"
OVERLAY=0
USB_FS="fat32"

usage() {
    cat <<EOF
Usage: $0 [options]

  -m MODEL  zero  = Raspberry Pi Zero W, 32-bit image (default)
            zero2 = Raspberry Pi Zero 2 W, 64-bit image
  -r SIZE   size of the root partition, applied on first boot (default:
            ${ROOT_SIZE}); the rest of the SD card becomes USB storage
  -o FILE   output image (default: WORK_DIR/<name>-usb-storage.img, with -z
            .img.xz); a name ending with .xz implies -z
  -z        compress the output with xz (slow, but ~4x smaller)
  -u URL    download this Raspberry Pi OS image (raw or compressed with
            xz, gzip, zstd, bzip2 or zip) instead of
            the latest Lite for the model (zero: ${LATEST_URL_ARMHF},
            zero2: ${LATEST_URL_ARM64})
  -s HASH   expected sha256 of the downloaded/local image; without it the
            checksum is taken from URL.sha256 (if the server provides one)
  -i FILE   use a local Raspberry Pi OS image (raw or compressed, as -u)
  -w DIR    work/download directory (default: ${WORK_DIR})
  -n        do not install packages via chroot, install them on first boot
            (the chroot needs root and qemu-user-static)

  -U USER   user name (default: ${USER_NAME}), with sudo
  -K PASS   password of the user (default: ${USER_PASSWORD}), also for Samba; only
            its hashes are stored in the image
  -k FILE   SSH public key file for the user (e.g. ~/.ssh/id_ed25519.pub)
  -H NAME   hostname (default: ${HOST_NAME}, reachable as NAME.local)
            SSH is always enabled, with password login.

  -W SSID   connect to this Wi-Fi network (needed on first boot to install
            the packages, unless they were installed via chroot)
  -P PASS   password of the Wi-Fi network (8-63 characters), required with
            -W; -P '' for an open network. WPA2 personal, also WPA2/WPA3
            mixed networks; WPA3-only networks are not supported
  -X        the Wi-Fi network from -W is hidden (does not broadcast its name)

  -a SSID   run a Wi-Fi access point with this SSID (enabled after first-boot
            setup; Samba is then reachable at ${AP_ADDRESS%/*})
  -p PASS   WPA2 password of the access point (8-63 characters)
  -c CC     Wi-Fi country code (default: ${WIFI_COUNTRY})

  -F FS     file system of the USB drive: fat32 (default, what TVs, car
            radios etc. read) or exfat (files over 4 GiB; Windows, macOS,
            Linux and newer devices)
  -O        read-only root with a RAM overlay (overlayroot), enabled after
            first-boot setup, so the Pi can be unplugged at any time;
            toggle later with 'sudo usb-storage-overlay on|off'
EOF
    exit "${1:-0}"
}

while getopts "m:r:o:u:s:i:w:nzU:K:k:H:W:P:Xa:p:c:F:Oh" opt; do
    case "$opt" in
        m) MODEL="$OPTARG" ;;
        r) ROOT_SIZE="$OPTARG" ;;
        o) OUTPUT="$OPTARG" ;;
        u) SOURCE_URL="$OPTARG" ;;
        s) SOURCE_SHA256="$OPTARG" ;;
        i) SOURCE_IMAGE="$OPTARG" ;;
        w) WORK_DIR="$OPTARG" ;;
        n) USE_CHROOT=0 ;;
        z) COMPRESS=1 ;;
        U) USER_NAME="$OPTARG" ;;
        K) USER_PASSWORD="$OPTARG" ;;
        k) SSH_KEY_FILE="$OPTARG" ;;
        H) HOST_NAME="$OPTARG" ;;
        W) WIFI_SSID="$OPTARG" ;;
        P) WIFI_PASSWORD="$OPTARG"; WIFI_PASSWORD_SET=1 ;;
        X) WIFI_HIDDEN=1 ;;
        a) AP_SSID="$OPTARG" ;;
        p) AP_PASSWORD="$OPTARG" ;;
        c) WIFI_COUNTRY="$OPTARG" ;;
        O) OVERLAY=1 ;;
        F) USB_FS="$OPTARG" ;;
        h) usage 0 ;;
        *) usage 1 ;;
    esac
done

# --- Helpers -----------------------------------------------------------------

log() { echo -e "\n==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# hex_at FILE OFFSET COUNT: bytes of FILE as one hex string, e.g. "55aa".
hex_at() { od -An -tx1 -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n'; }

# Field (start, size) of partition N, in sectors, from the partition table of
# the working image.
part_field() {
    sfdisk -d "$IMAGE" | awk -v n="$1" -v key="$2" '
        $1 ~ n"$" && $2 == ":" {
            for (i = 3; i <= NF; i++) if ($i ~ "^"key"=") { gsub(/[^0-9]/, "", $(i+1)); print $(i+1) }
        }'
}

# Files inside the ext4 root filesystem are written with debugfs. Writing
# commands are only queued (ext_cmd, ext_mkdir, ext_put, ext_symlink) and run
# together by ext_flush, which is much faster than one debugfs run per
# command. Reading (ext_get, debugfs -R) goes to the image directly, so it
# does NOT see queued changes: read everything needed before changing it, or
# call ext_flush first.
ext_cmd() { printf '%s\n' "$*" >> "$DEBUGFS_SCRIPT"; }

ext_flush() {
    [ -s "$DEBUGFS_SCRIPT" ] || return 0
    local out
    out=$(debugfs -w -f "$DEBUGFS_SCRIPT" "$EXT" 2>&1)
    # 'rm'/'mkdir' of missing/existing entries are expected, anything else is not.
    if echo "$out" | grep -v -e '^debugfs ' -e '^debugfs: ' -e '^Allocated inode: ' \
            -e 'File not found by ext2_lookup' -e 'Ext2 directory already exists' \
            -e 'ext2fs_mkdir: Ext2 directory already exists' | grep -q .; then
        echo "$out" >&2
        die "debugfs failed."
    fi
    : > "$DEBUGFS_SCRIPT"
}

ext_get() { debugfs -R "dump -p $1 $2" "$EXT" 2>/dev/null; [ -f "$2" ] || die "Not found in image: $1"; }

# ext_mkdir /a/b/c  (like mkdir -p, owned by root)
# A new directory gets room in its parent first: when the parent is full,
# debugfs (e2fsprogs 1.47) writes the new inode and block, then expands the
# parent and creates the directory again with the same block; the first
# inode stays behind and e2fsck finds the block claimed twice.
ext_mkdir() {
    local path="" part
    local IFS=/
    for part in ${1#/}; do
        path="${path}/${part}"
        if ! debugfs -R "stat ${path}" "$EXT" 2>&1 | grep '^Inode:' >/dev/null; then
            ext_cmd "expand_dir $(dirname "$path")"
            ext_cmd "mkdir ${path}"
        fi
    done
}

# ext_put LOCAL_FILE IMAGE_PATH MODE  (owned by root)
ext_put() {
    ext_cmd "rm $2"
    # 'write' only takes a name in the current directory.
    ext_cmd "cd $(dirname "$2")"
    ext_cmd "write $1 $(basename "$2")"
    ext_cmd "cd /"
    ext_cmd "sif $2 mode 0100$3"
    ext_cmd "sif $2 uid 0"
    ext_cmd "sif $2 gid 0"
}

# ext_symlink IMAGE_PATH TARGET
ext_symlink() {
    ext_cmd "rm $1"
    ext_cmd "symlink $1 $2"
    ext_cmd "sif $1 uid 0"
    ext_cmd "sif $1 gid 0"
}

fat_get() { mcopy -n -i "$FAT" "::/$1" "$2"; }
fat_put() { mcopy -o -i "$FAT" "$1" "::/$2"; }

# YAML double-quoted string.
yaml_quote() {
    local v=${1//\\/\\\\}
    printf '"%s"' "${v//\"/\\\"}"
}

# NetworkManager keyfile (GKeyFile) string value.
kf_escape() {
    local v=${1//\\/\\\\}
    [ "${v# }" = "$v" ] || v="\\s${v# }"
    printf '%s' "$v"
}

# --- Argument checks ---------------------------------------------------------

case "$MODEL" in
    zero|zerow|zero-w)    MODEL=zero;  MODEL_NAME="Raspberry Pi Zero W";   LATEST_URL="$LATEST_URL_ARMHF" ;;
    zero2|zero2w|zero2-w) MODEL=zero2; MODEL_NAME="Raspberry Pi Zero 2 W"; LATEST_URL="$LATEST_URL_ARM64" ;;
    *) die "Unknown model '${MODEL}', use -m zero or -m zero2." ;;
esac
case "$USB_FS" in
    fat32|exfat) ;;
    *) die "Invalid -F '${USB_FS}': fat32 or exfat." ;;
esac
[ -z "$SOURCE_URL" ] || [ -z "$SOURCE_IMAGE" ] || die "Use either -u URL or -i FILE, not both."
if [ -n "$SOURCE_SHA256" ]; then
    SOURCE_SHA256=$(tr 'A-F' 'a-f' <<< "$SOURCE_SHA256")
    [[ "$SOURCE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "Invalid sha256: $SOURCE_SHA256"
fi

# Same rules as the Raspberry Pi OS first-boot user dialog.
[[ "$USER_NAME" =~ ^[a-z][a-z0-9-]{0,31}$ ]] && [ "$USER_NAME" != root ] \
    || die "Invalid user name '${USER_NAME}': lower-case letters, digits and hyphens, starting with a letter."
[ -n "$USER_PASSWORD" ] || die "The user password (-K) must not be empty."
[[ "$HOST_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] \
    || die "Invalid hostname '${HOST_NAME}': letters, digits and hyphens."
SSH_KEY=""
if [ -n "$SSH_KEY_FILE" ]; then
    [ -f "$SSH_KEY_FILE" ] || die "SSH key file not found: $SSH_KEY_FILE"
    SSH_KEY=$(grep -m1 -E '^(ssh-|ecdsa-|sk-)' "$SSH_KEY_FILE") || die "No SSH public key in $SSH_KEY_FILE"
fi

case "$USER_PASSWORD$WIFI_SSID$WIFI_PASSWORD$AP_SSID$AP_PASSWORD" in
    *$'\n'*) die "Passwords and SSIDs must not contain newlines." ;;
esac
if [ -n "$WIFI_SSID$AP_SSID" ]; then
    [[ "$WIFI_COUNTRY" =~ ^[A-Z]{2}$ ]] || die "Invalid country code: $WIFI_COUNTRY"
fi
[ -n "$WIFI_SSID" ] || [ "$WIFI_PASSWORD_SET" -eq 0 ] || die "-P needs -W SSID."
# Without a password the network would silently be treated as open, so an
# open network has to be asked for explicitly.
[ -z "$WIFI_SSID" ] || [ "$WIFI_PASSWORD_SET" -eq 1 ] \
    || die "Wi-Fi network needs a password (-P), use -P '' for an open network."
[ -n "$WIFI_SSID" ] || [ "$WIFI_HIDDEN" -eq 0 ] || die "-X needs -W SSID."
if [ -n "$WIFI_SSID" ]; then
    [ ${#WIFI_SSID} -le 32 ] || die "Wi-Fi SSID is longer than 32 characters."
    if [ -n "$WIFI_PASSWORD" ]; then
        [ ${#WIFI_PASSWORD} -ge 8 ] && [ ${#WIFI_PASSWORD} -le 63 ] || die "Wi-Fi password (-P) must have 8-63 characters."
    fi
fi

AP_ENABLE=0
[ -n "$AP_SSID" ] || [ -z "$AP_PASSWORD" ] || die "-p needs -a SSID."
if [ -n "$AP_SSID" ]; then
    AP_ENABLE=1
    [ ${#AP_SSID} -le 32 ] || die "SSID is longer than 32 characters."
    [ ${#AP_PASSWORD} -ge 8 ] && [ ${#AP_PASSWORD} -le 63 ] || die "Access point needs -p PASSWORD with 8-63 characters."
    # The access point uses dnsmasq for DHCP (already in the stock image).
    PACKAGES="$PACKAGES dnsmasq-base"
fi
if [ "$OVERLAY" -eq 1 ]; then
    PACKAGES="$PACKAGES overlayroot"
fi

# The chroot needs root and loop devices; qemu binfmt is checked once the
# image architecture is known.
if [ "$USE_CHROOT" -eq 1 ] && [ "$(id -u)" -ne 0 ]; then
    USE_CHROOT=0
fi

for cmd in curl sha256sum sfdisk e2fsck resize2fs debugfs mcopy mtype truncate numfmt openssl iconv; do
    command -v "$cmd" >/dev/null || die "Missing tool: $cmd (packages: curl xz-utils fdisk e2fsprogs mtools openssl)"
done

ROOT_BYTES=$(numfmt --from=iec "$ROOT_SIZE") || die "Invalid root size: $ROOT_SIZE"
mkdir -p "$WORK_DIR"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
DEBUGFS_SCRIPT="${TMP}/debugfs.cmds"
: > "$DEBUGFS_SCRIPT"

# --- 1. Download -------------------------------------------------------------

VERIFIED=0
if [ -z "$SOURCE_IMAGE" ]; then
    SRC_URL="${SOURCE_URL:-$LATEST_URL}"
    log "Resolving ${SRC_URL}"
    # Only the redirect target is needed (the *_latest links point to the real
    # file), so ask with a HEAD request and download nothing. A server that
    # does not answer HEAD gets the URL as given.
    if ! URL=$(curl -fsSIL -o /dev/null -w '%{url_effective}' "$SRC_URL"); then
        curl -fsSL -r 0-0 -o /dev/null "$SRC_URL" || die "Cannot reach ${SRC_URL}"
        URL="$SRC_URL"
    fi
    NAME=$(basename "${URL%%[?#]*}")
    [ -n "$NAME" ] && [ "$NAME" != / ] || NAME=image
    echo "$URL"

    # Raspberry Pi publishes '<image>.sha256' next to every image.
    if [ -z "$SOURCE_SHA256" ] && curl -fsSL -o "${TMP}/source.sha256" "${URL%%[?#]*}.sha256" 2>/dev/null; then
        SOURCE_SHA256=$(awk 'NR == 1 { print tolower($1) }' "${TMP}/source.sha256")
        [[ "$SOURCE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "Unexpected content of ${URL%%[?#]*}.sha256"
    fi

    # Reuse an earlier download if it matches the checksum; a broken or
    # incomplete one is downloaded again.
    SOURCE_IMAGE="${WORK_DIR}/${NAME}"
    if [ -f "$SOURCE_IMAGE" ]; then
        if [ -z "$SOURCE_SHA256" ]; then
            echo "Using already downloaded ${SOURCE_IMAGE}"
        elif [ "$(sha256sum "$SOURCE_IMAGE" | awk '{ print $1 }')" = "$SOURCE_SHA256" ]; then
            echo "Using already downloaded ${SOURCE_IMAGE} (checksum OK)"
            VERIFIED=1
        else
            echo "Already downloaded ${SOURCE_IMAGE} does not match the checksum, downloading it again."
            rm -f "$SOURCE_IMAGE"
        fi
    fi
    if [ ! -f "$SOURCE_IMAGE" ]; then
        log "Downloading ${NAME}"
        curl -fL --retry 3 -o "${SOURCE_IMAGE}.part" "$URL"
        mv "${SOURCE_IMAGE}.part" "$SOURCE_IMAGE"
    fi
fi

[ -f "$SOURCE_IMAGE" ] || die "Image not found: $SOURCE_IMAGE"

if [ "$VERIFIED" -eq 1 ]; then
    :
elif [ -n "$SOURCE_SHA256" ]; then
    log "Verifying checksum"
    ACTUAL=$(sha256sum "$SOURCE_IMAGE" | awk '{ print $1 }')
    if [ "$ACTUAL" != "$SOURCE_SHA256" ]; then
        die "Checksum mismatch for ${SOURCE_IMAGE}: expected ${SOURCE_SHA256}, got ${ACTUAL}. Delete the file and try again."
    fi
    echo "${SOURCE_IMAGE}: OK"
else
    echo "WARNING: no checksum available, the image is not verified (use -s SHA256)."
fi

# The format is detected from the content (magic bytes, like file(1)), not
# from the file name.
FORMAT=""
case "$(hex_at "$SOURCE_IMAGE" 0 6)" in
    fd377a585a00) FORMAT=xz ;;
    1f8b*)        FORMAT=gzip ;;
    28b52ffd*)    FORMAT=zstd ;;
    425a68*)      FORMAT=bzip2 ;;
    504b0304*)    FORMAT=zip ;;
esac
# A raw disk image has an MBR (boot signature 55 aa at byte 510).
[ -n "$FORMAT" ] || [ "$(hex_at "$SOURCE_IMAGE" 510 2)" != 55aa ] || FORMAT=raw
[ -n "$FORMAT" ] || die "${SOURCE_IMAGE} is neither a disk image nor a supported compressed file (xz, gzip, zstd, bzip2, zip)."
case "$FORMAT" in
    raw) ;;
    zip) command -v unzip >/dev/null || die "Missing tool: unzip (needed for ${SOURCE_IMAGE})" ;;
    *)   command -v "$FORMAT" >/dev/null || die "Missing tool: ${FORMAT} (needed for ${SOURCE_IMAGE})" ;;
esac

BASE=$(basename "$SOURCE_IMAGE")
for ext in .xz .gz .zst .bz2 .zip .img; do BASE=${BASE%"$ext"}; done
case "$OUTPUT" in
    "")       [ "$COMPRESS" -eq 1 ] && OUTPUT="${WORK_DIR}/${BASE}-usb-storage.img.xz" \
                                    || OUTPUT="${WORK_DIR}/${BASE}-usb-storage.img" ;;
    *.xz)     COMPRESS=1 ;;
    *)        [ "$COMPRESS" -eq 0 ] || die "With -z the output must end with .xz: $OUTPUT" ;;
esac
[ "$COMPRESS" -eq 0 ] || command -v xz >/dev/null || die "Missing tool: xz (needed for -z, package xz-utils)"
# Uncompressed working image; with -z compressed into OUTPUT at the end.
IMAGE="${OUTPUT%.xz}"
[ "$(cd "$(dirname "$IMAGE")" 2>/dev/null && pwd)/$(basename "$IMAGE")" != "$(cd "$(dirname "$SOURCE_IMAGE")" && pwd)/$(basename "$SOURCE_IMAGE")" ] \
    || die "The output would overwrite the source image ${SOURCE_IMAGE}, use -o."

log "Creating ${IMAGE} (source: ${FORMAT})"
case "$FORMAT" in
    raw) cp "$SOURCE_IMAGE" "$IMAGE" ;;
    zip) unzip -p "$SOURCE_IMAGE" > "$IMAGE" ;;
    *)   "$FORMAT" -dc "$SOURCE_IMAGE" > "$IMAGE" ;;
esac
[ "$(hex_at "$IMAGE" 510 2)" = 55aa ] || die "${SOURCE_IMAGE} does not contain a disk image (no partition table)."

# --- 2. Partitions -----------------------------------------------------------

P1_START=$(part_field 1 start)
P2_START=$(part_field 2 start)
P2_SIZE=$(part_field 2 size)
[ -n "$P1_START" ] && [ -n "$P2_START" ] && [ -n "$P2_SIZE" ] || die "Could not read partitions from image."
# Filesystems are accessed in place: e2fsprogs via '?offset=', mtools via '@@'.
EXT="${IMAGE}?offset=$((P2_START * 512))"
FAT="${IMAGE}@@$((P1_START * 512))"

log "Checking root filesystem"
e2fsck -fp "$EXT" || [ $? -le 1 ] || die "e2fsck failed."

# Image architecture from the ELF header of bash (e_machine at byte 18).
debugfs -R "dump /usr/bin/bash ${TMP}/bash" "$EXT" 2>/dev/null
case "$(od -An -tx1 -j18 -N1 "${TMP}/bash" 2>/dev/null | tr -d ' ')" in
    28) ARCH=armhf; QEMU_BINFMT=qemu-arm ;;
    b7) ARCH=arm64; QEMU_BINFMT=qemu-aarch64 ;;
    *)  die "Unknown architecture of the image, not a Raspberry Pi OS image?" ;;
esac
rm -f "${TMP}/bash"
echo "Image architecture: ${ARCH}, model: ${MODEL_NAME}"
if [ "$MODEL" = zero ] && [ "$ARCH" = arm64 ]; then
    die "A 64-bit (arm64) image does not boot on the ${MODEL_NAME} (ARMv6), use an armhf image or -m zero2."
fi

# The chroot runs the image's binaries via qemu-user (binfmt with the F flag)
# or natively on an ARM host.
if [ "$USE_CHROOT" -eq 1 ]; then
    case "$ARCH:$(uname -m)" in
        armhf:armv7l|armhf:aarch64|arm64:aarch64) ;;
        *) grep -qs '^flags:.*F' "/proc/sys/fs/binfmt_misc/${QEMU_BINFMT}" || USE_CHROOT=0 ;;
    esac
fi

# A root smaller than the stock one is shrunk here, offline (shrinking a
# mounted ext4 is not possible). A bigger one is grown on first boot.
ROOT_TARGET=$(( ROOT_BYTES / 512 / 2048 * 2048 ))
if [ "$ROOT_TARGET" -lt "$P2_SIZE" ]; then
    log "Shrinking root partition to ${ROOT_SIZE}"
    # resize2fs truncates a regular file to the new size and ignores the
    # offset, so shrink a separate copy of the partition and put it back.
    ROOT_IMG="${IMAGE}.root"
    dd if="$IMAGE" of="$ROOT_IMG" bs=4M iflag=skip_bytes,count_bytes \
        skip=$((P2_START * 512)) count=$((P2_SIZE * 512)) status=none
    # -f: the minimum size estimate of resize2fs is very conservative (it
    # refuses anything below the stock size); if the data really does not
    # fit, resize2fs fails and the e2fsck below catches any damage.
    resize2fs -f "$ROOT_IMG" "${ROOT_TARGET}s" || { rm -f "$ROOT_IMG"; die "Cannot shrink root to ${ROOT_SIZE}, use a bigger -r."; }
    e2fsck -fn "$ROOT_IMG" >/dev/null || { rm -f "$ROOT_IMG"; die "Root filesystem check failed after shrinking, use a bigger -r."; }
    truncate -s $((P2_START * 512)) "$IMAGE"
    cat "$ROOT_IMG" >> "$IMAGE"
    rm -f "$ROOT_IMG"
    [ "$(stat -c %s "$IMAGE")" -eq $(( (P2_START + ROOT_TARGET) * 512 )) ] || die "Unexpected image size after shrinking."
    echo ", ${ROOT_TARGET}" | sfdisk --no-reread --no-tell-kernel -q -N 2 "$IMAGE"
fi

# Every card flashed from the stock image has the same disk id; give this
# image its own one (the stock first-boot resize normally does this).
OLD_DISKID=$(sfdisk --disk-id "$IMAGE")
OLD_DISKID=${OLD_DISKID#0x}
NEW_DISKID=$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')
sfdisk --disk-id "$IMAGE" "0x${NEW_DISKID}" >/dev/null

# --- 3. System configuration -------------------------------------------------

# Each step edits the copies of cmdline.txt/config.txt in TMP (written back
# at the end) or queues changes of the root filesystem (see ext_cmd).

disable_auto_resize() {
    log "Disabling first-boot auto-resize"
    # Trixie triggers the resize with a 'resize' token on the kernel command
    # line (handled by rpi-resize.service); cloud-init has its own
    # growpart/resizefs.
    sed -i -E 's/(^| )resize( |$)/\1/; s/ +$//' "${TMP}/cmdline.txt"
    ext_symlink /etc/systemd/system/rpi-resize.service /dev/null
    cat > "${TMP}/99-usb-storage.cfg" <<'EOF'
# Keep the root partition at its fixed size, the rest of the card is USB storage.
growpart:
  mode: "off"
resize_rootfs: false
EOF
    ext_mkdir /etc/cloud/cloud.cfg.d
    ext_put "${TMP}/99-usb-storage.cfg" /etc/cloud/cloud.cfg.d/99-usb-storage.cfg 644
}

# Point cmdline.txt and fstab to the new disk id (set in section 2).
update_disk_id() {
    log "Updating disk id ${OLD_DISKID} -> ${NEW_DISKID}"
    ext_get /etc/fstab "${TMP}/fstab"
    sed -i "s/${OLD_DISKID}/${NEW_DISKID}/g" "${TMP}/cmdline.txt" "${TMP}/fstab"
    grep -q "PARTUUID=${NEW_DISKID}-02" "${TMP}/cmdline.txt" || die "cmdline.txt does not use the expected PARTUUID."
    ext_put "${TMP}/fstab" /etc/fstab 644
}

enable_usb_gadget() {
    log "Enabling USB gadget mode (dwc2)"
    printf '\n[all]\ndtoverlay=dwc2,dr_mode=peripheral\n' >> "${TMP}/config.txt"
    echo "dwc2" > "${TMP}/modules-usb-storage.conf"
    ext_put "${TMP}/modules-usb-storage.conf" /etc/modules-load.d/usb-storage.conf 644
}

# Copy the rootfs/ tree (scripts, services, settings) into the image and
# enable the services. /etc/usb-storage.conf gets the build options.
install_rootfs_files() {
    local dir file src mode unit
    log "Installing USB storage files"
    while IFS= read -r -d '' dir; do
        ext_mkdir "/${dir#./}"
    done < <(cd "${SCRIPT_DIR}/rootfs" && find . -mindepth 1 -type d -print0)
    while IFS= read -r -d '' file; do
        src="${SCRIPT_DIR}/rootfs/${file#./}"
        if [ "$file" = ./etc/usb-storage.conf ]; then
            # The values contain no '/', '&' or '"' (checked or fixed above).
            sed -e "s/^PACKAGES=.*/PACKAGES=\"${PACKAGES}\"/" \
                -e "s/^ROOT_SIZE=.*/ROOT_SIZE=\"${ROOT_SIZE}\"/" \
                -e "s/^AP_ENABLE=.*/AP_ENABLE=${AP_ENABLE}/" \
                -e "s/^OVERLAY_ENABLE=.*/OVERLAY_ENABLE=${OVERLAY}/" \
                -e "s/^SAMBA_USER=.*/SAMBA_USER=\"${USER_NAME}\"/" \
                -e "s|^AP_ADDRESS=.*|AP_ADDRESS=\"${AP_ADDRESS}\"|" \
                -e "s/^USB_FS=.*/USB_FS=\"${USB_FS}\"/" \
                "$src" > "${TMP}/usb-storage.conf"
            src="${TMP}/usb-storage.conf"
        fi
        case "$file" in
            ./usr/local/sbin/*) mode=755 ;;
            *)                  mode=644 ;;
        esac
        ext_put "$src" "/${file#./}" "$mode"
    done < <(cd "${SCRIPT_DIR}/rootfs" && find . -type f -print0)
    # usb-storage-ap.service is enabled only with -a (configure_access_point):
    # it waits for wlan0, which delays the boot when there is no Wi-Fi.
    for unit in usb-storage-setup.service usb-share.service; do
        ext_symlink "/etc/systemd/system/multi-user.target.wants/${unit}" "/etc/systemd/system/${unit}"
    done
}

# The user is created by cloud-init on first boot (NoCloud seed on the boot
# partition), the same way Raspberry Pi Imager does it: the Raspberry Pi OS
# cloud-init distro renames the default user and disables the interactive
# user dialog. Imager's OS customisation overwrites this file.
configure_user() {
    local password_hash
    log "Configuring user '${USER_NAME}', hostname '${HOST_NAME}', SSH"
    password_hash=$(printf '%s' "$USER_PASSWORD" | openssl passwd -6 -stdin) || die "openssl passwd failed."
    {
        cat <<EOF
#cloud-config
# Written by rpi-zero-w-usb build-image.sh.
hostname: ${HOST_NAME}
manage_etc_hosts: true

users:
- name: ${USER_NAME}
  groups: users,adm,dialout,audio,netdev,video,plugdev,cdrom,games,input,gpio,spi,i2c,render,sudo
  shell: /bin/bash
  sudo: ALL=(ALL) NOPASSWD:ALL
  lock_passwd: false
  passwd: $(yaml_quote "$password_hash")
EOF
        if [ -n "$SSH_KEY" ]; then
            cat <<EOF
  ssh_authorized_keys:
  - $(yaml_quote "$SSH_KEY")
EOF
        fi
        cat <<EOF

enable_ssh: true
ssh_pwauth: true
EOF
    } > "${TMP}/user-data"
    fat_put "${TMP}/user-data" user-data

    # Samba cannot use the system password hash, it needs the NT hash (MD4 of
    # the UTF-16LE password). The setup imports it with pdbedit and deletes
    # the file.
    local nt_hash
    nt_hash=$(printf '%s' "$USER_PASSWORD" | iconv -f UTF-8 -t UTF-16LE \
        | openssl dgst -md4 -provider legacy -provider default -r 2>/dev/null | cut -d' ' -f1)
    [[ "$nt_hash" =~ ^[0-9a-f]{32}$ ]] \
        || die "Cannot compute the Samba password hash (openssl MD4 needs the legacy provider)."
    printf '%s:%s\n' "$USER_NAME" "${nt_hash^^}" > "${TMP}/samba-user"
    ext_mkdir /var/lib/usb-storage
    ext_put "${TMP}/samba-user" /var/lib/usb-storage/samba-user 600
}

# Needed for both the Wi-Fi client and the access point.
configure_wifi_country() {
    local name
    log "Setting Wi-Fi country ${WIFI_COUNTRY}"
    # Regulatory domain.
    sed -i -E "s/ ?cfg80211\.ieee80211_regdom=[A-Z]{2}//; 1 s/\$/ cfg80211.ieee80211_regdom=${WIFI_COUNTRY}/" "${TMP}/cmdline.txt"
    # Raspberry Pi OS blocks every radio until a country is set
    # (/etc/modprobe.d/rfkill_default.conf: default_state=0) and the stock
    # image has no saved rfkill state for Wi-Fi. The country is set, start
    # unblocked; this file is read after rfkill_default.conf, so it wins.
    echo "options rfkill default_state=1" > "${TMP}/rfkill.conf"
    ext_put "${TMP}/rfkill.conf" /etc/modprobe.d/usb-storage-rfkill.conf 644
    # NetworkManager has Wi-Fi switched off as well (WirelessEnabled=false in
    # its state file, like 'nmcli radio wifi off').
    rm -f "${TMP}/nm.state"
    debugfs -R "dump /var/lib/NetworkManager/NetworkManager.state ${TMP}/nm.state" "$EXT" >/dev/null 2>&1 || true
    if [ -s "${TMP}/nm.state" ]; then
        sed -i 's/^WirelessEnabled=.*/WirelessEnabled=true/' "${TMP}/nm.state"
        grep -q '^WirelessEnabled=' "${TMP}/nm.state" || echo "WirelessEnabled=true" >> "${TMP}/nm.state"
    else
        printf '[main]\nWirelessEnabled=true\n' > "${TMP}/nm.state"
    fi
    ext_mkdir /var/lib/NetworkManager
    ext_put "${TMP}/nm.state" /var/lib/NetworkManager/NetworkManager.state 644
    # A saved blocked state would still be restored by systemd-rfkill.
    echo 0 > "${TMP}/rfkill-0"
    while read -r name; do
        ext_put "${TMP}/rfkill-0" "/var/lib/systemd/rfkill/${name}" 644
    done < <(debugfs -R "ls -p /var/lib/systemd/rfkill" "$EXT" 2>/dev/null | awk -F/ '$6 ~ /wlan$/ { print $6 }')
    ext_mkdir /etc/NetworkManager/system-connections
}

# NetworkManager connection to the -W network.
configure_wifi_client() {
    log "Configuring Wi-Fi network '${WIFI_SSID}'"
    {
        cat <<EOF
[connection]
id=usb-storage-wifi
uuid=$(cat /proc/sys/kernel/random/uuid)
type=wifi
interface-name=wlan0
autoconnect=true

[wifi]
mode=infrastructure
ssid=$(kf_escape "$WIFI_SSID")
EOF
        # A hidden network is not found by scanning, it has to be probed
        # for by name.
        [ "$WIFI_HIDDEN" -eq 0 ] || echo "hidden=true"
        if [ -n "$WIFI_PASSWORD" ]; then
            cat <<EOF

[wifi-security]
key-mgmt=wpa-psk
psk=$(kf_escape "$WIFI_PASSWORD")
EOF
        fi
        cat <<EOF

[ipv4]
method=auto

[ipv6]
method=auto
EOF
    } > "${TMP}/wifi.nmconnection"
    ext_put "${TMP}/wifi.nmconnection" /etc/NetworkManager/system-connections/usb-storage-wifi.nmconnection 600
}

# Access point (-a), run by usb-storage-ap.service. The service does nothing
# until usb-storage-setup switches Wi-Fi to the AP at the end of the first
# boot: that boot may still need the Wi-Fi client (-W or from Imager) to
# install packages.
configure_access_point() {
    local ssid_hex psk_hex
    log "Configuring Wi-Fi access point '${AP_SSID}'"
    # wpa_supplicant config for usb-storage-ap (not a NetworkManager profile,
    # see rootfs/usr/local/sbin/usb-storage-ap). SSID in hex and the PSK
    # (PBKDF2 of password and SSID, like wpa_passphrase) instead of the
    # password: no quoting problems and the password is not in the image.
    ssid_hex=$(printf '%s' "$AP_SSID" | od -An -tx1 | tr -d ' \n')
    psk_hex=$(openssl kdf -keylen 32 -kdfopt digest:SHA1 \
        -kdfopt "hexpass:$(printf '%s' "$AP_PASSWORD" | od -An -tx1 | tr -d ' \n')" \
        -kdfopt "hexsalt:${ssid_hex}" -kdfopt iter:4096 PBKDF2 2>/dev/null | tr -d ':' | tr 'A-F' 'a-f')
    [[ "$psk_hex" =~ ^[0-9a-f]{64}$ ]] || die "Cannot compute the access point key (openssl kdf PBKDF2)."
    cat > "${TMP}/ap.conf" <<EOF
# Access point of the USB drive (usb-storage-ap), written by build-image.sh -a.
country=${WIFI_COUNTRY}
network={
    ssid=${ssid_hex}
    mode=2
    frequency=2437
    key_mgmt=WPA-PSK
    proto=RSN
    pairwise=CCMP
    group=CCMP
    # No protected management frames (802.11w): brcmfmac cannot set their
    # key in AP mode ("key setting validation failed").
    ieee80211w=0
    psk=${psk_hex}
}
EOF
    ext_put "${TMP}/ap.conf" /etc/usb-storage-ap.conf 600
    ext_symlink /etc/systemd/system/multi-user.target.wants/usb-storage-ap.service \
        /etc/systemd/system/usb-storage-ap.service
}

fat_get cmdline.txt "${TMP}/cmdline.txt"
fat_get config.txt "${TMP}/config.txt"

disable_auto_resize
update_disk_id
enable_usb_gadget
install_rootfs_files
configure_user
[ -z "$WIFI_SSID$AP_SSID" ] || configure_wifi_country
[ -z "$WIFI_SSID" ]         || configure_wifi_client
[ "$AP_ENABLE" -eq 0 ]      || configure_access_point

fat_put "${TMP}/cmdline.txt" cmdline.txt
fat_put "${TMP}/config.txt" config.txt
ext_flush

log "Checking filesystem"
e2fsck -fn "$EXT" >/dev/null || die "Root filesystem check failed after editing."

# --- 4. Packages (optional, needs root + qemu-user binfmt) -------------------

if [ "$USE_CHROOT" -eq 1 ]; then
    log "Installing packages in chroot: ${PACKAGES}"
    MNT="${TMP}/mnt"
    mkdir -p "$MNT"
    LOOP=$(losetup --show -f -P "$IMAGE")
    chroot_cleanup() {
        set +e
        rm -f "${MNT}/usr/sbin/policy-rc.d"
        [ -e "${MNT}/etc/resolv.conf.usb-storage" ] && mv -f "${MNT}/etc/resolv.conf.usb-storage" "${MNT}/etc/resolv.conf"
        umount -R "$MNT"
        losetup -d "$LOOP"
        rm -rf "$TMP"
    }
    trap chroot_cleanup EXIT

    for _ in 1 2 3 4 5; do [ -b "${LOOP}p2" ] && break; sleep 1; done
    mount "${LOOP}p2" "$MNT"
    mount "${LOOP}p1" "${MNT}/boot/firmware"
    mount --bind /dev "${MNT}/dev"
    mount --bind /dev/pts "${MNT}/dev/pts"
    mount -t proc proc "${MNT}/proc"
    mount -t sysfs sysfs "${MNT}/sys"
    mv "${MNT}/etc/resolv.conf" "${MNT}/etc/resolv.conf.usb-storage"
    cp -L /etc/resolv.conf "${MNT}/etc/resolv.conf"
    # Do not start services inside the chroot.
    printf '#!/bin/sh\nexit 101\n' > "${MNT}/usr/sbin/policy-rc.d"
    chmod 755 "${MNT}/usr/sbin/policy-rc.d"

    chroot "$MNT" /usr/bin/env DEBIAN_FRONTEND=noninteractive sh -c \
        "apt-get update && apt-get install -y --no-install-recommends ${PACKAGES} && apt-get clean"

    chroot_cleanup
    trap - EXIT
else
    log "Packages will be installed on first boot (network required): ${PACKAGES}"
    if [ -z "$WIFI_SSID" ]; then
        echo "NOTE: no Wi-Fi network given (-W SSID -P PASS): the first boot needs internet,"
        echo "      set up Wi-Fi in Raspberry Pi Imager or rebuild with -W/-P."
    fi
fi

# --- 5. Compress (optional) --------------------------------------------------

if [ "$COMPRESS" -eq 1 ]; then
    log "Compressing to ${OUTPUT}"
    xz -T0 -6 -f -c "$IMAGE" > "${OUTPUT}.part"
    mv "${OUTPUT}.part" "$OUTPUT"
    rm -f "$IMAGE"
    WRITE_CMD="xz -dc '${OUTPUT}' | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync"
else
    WRITE_CMD="sudo dd if='${OUTPUT}' of=/dev/sdX bs=4M status=progress conv=fsync"
fi
(cd "$(dirname "$OUTPUT")" && sha256sum "$(basename "$OUTPUT")" > "$(basename "$OUTPUT").sha256")

log "Done: ${OUTPUT} ($(du -h "$OUTPUT" | cut -f1))"
echo "Write it to the SD card: ${WRITE_CMD}"
echo "(or Raspberry Pi Imager -> 'Use custom') and boot the Pi."
echo "On first boot the root grows to ${ROOT_SIZE} and the rest of the card becomes USB storage."
echo "Login: ssh ${USER_NAME}@${HOST_NAME}.local (password set with -K, default: usbpi)."
