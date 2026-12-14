#!/usr/bin/env bash
#
# Run build-image.sh in a small Alpine container with podman, so the needed
# tools (sfdisk, debugfs, mtools, ...) do not have to be installed on the host.
# Works on Linux and macOS.
#
#   docker/build.sh [build-image.sh options]
#   docker/build.sh -a pi-usb -p 'secret123' -O
#
# The repository is mounted into the container at the same path as on the
# host, so the result ends up in work/ as usual and the paths printed by the
# build are the real ones. Paths given to -i/-o/-w/-k must be inside the
# repository (absolute, or relative to the current directory when it is
# inside the repository).
#
# Environment: CONTAINER_ENGINE (default: podman), IMAGE_NAME.

set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ENGINE="${CONTAINER_ENGINE:-podman}"
IMAGE_NAME="${IMAGE_NAME:-localhost/rpi-zero-w-usb-builder}"

command -v "$ENGINE" >/dev/null || {
    echo "ERROR: ${ENGINE} not found. Install podman (Debian/Ubuntu: 'sudo apt install podman'," >&2
    echo "       macOS: 'brew install podman', then 'podman machine init && podman machine start')." >&2
    exit 1
}

# Rebuilds only when the Containerfile changed (layer cache).
echo "==> Preparing build container (${IMAGE_NAME})"
"$ENGINE" build -q -t "$IMAGE_NAME" -f "${REPO_DIR}/docker/Containerfile" "${REPO_DIR}/docker" >/dev/null

# Same path inside the container as on the host. SELinux hosts (Fedora, ...)
# need the volume relabelled; macOS does not.
VOLUME="${REPO_DIR}:${REPO_DIR}"
if [ "$(uname -s)" = Linux ] && command -v selinuxenabled >/dev/null && selinuxenabled; then
    VOLUME="${VOLUME}:Z"
fi

# A plain string, not an array: macOS ships bash 3.2, where an empty array
# is an unbound variable under 'set -u'.
TTY="-i"
if [ -t 0 ] && [ -t 1 ]; then TTY="-it"; fi

# -n: the qemu chroot needs loop devices, which the container does not have;
# packages are installed on the Pi's first boot instead.
# Rootless podman maps root in the container to your user, so the files in
# work/ belong to you.
# Keep the current directory when it is inside the repository, so relative
# paths work as on the host.
case "$PWD/" in
    "$REPO_DIR"/*) RUN_DIR="$PWD" ;;
    *)             RUN_DIR="$REPO_DIR" ;;
esac

exec "$ENGINE" run --rm "$TTY" \
    -v "$VOLUME" -w "$RUN_DIR" \
    "$IMAGE_NAME" "${REPO_DIR}/build-image.sh" -n "$@"
