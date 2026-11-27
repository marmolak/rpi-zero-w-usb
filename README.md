# rpi-zero-w-usb

Turns a Raspberry Pi Zero W or Zero 2 W into a USB flash drive that you can also fill
over Wi-Fi (Samba).

`build-image.sh` takes an official Raspberry Pi OS Lite image, prepares it on
your Linux PC and produces a ready-to-flash `.img` (or a small `.img.xz`
with `-z`). The rest of the setup
happens automatically on the Pi's first boot.

- [Quick start](#quick-start)
- [Where the images come from](#where-the-images-come-from)
- [Models](#models)
- [Options](#options)
- [Flashing and first boot](#flashing-and-first-boot)
- [Using the device](#using-the-device)
- [How it works](#how-it-works)
- [Troubleshooting](#troubleshooting)

## Quick start

```sh
# Debian/Ubuntu: tools needed on the PC (no root needed for the build itself)
sudo apt install curl xz-utils fdisk e2fsprogs mtools openssl

git clone <this repo> && cd rpi-zero-w-usb
./build-image.sh -a pi-usb -p 'my-ap-password' -W 'MyWifi' -P 'my-wifi-password' -c CZ -O
sudo dd if=work/2026-10-06-raspios-trixie-armhf-lite-usb-storage.img of=/dev/sdX bs=4M status=progress conv=fsync
```

The result is `work/<image>-usb-storage.img` (about 2.7 GB) with a `.sha256`
next to it. With `-z` it is compressed to `.img.xz` (about 600 MB, to copy
or share it; compressing takes several minutes). For a **Pi Zero 2 W** add
`-m zero2` (64-bit image, see [Models](#models)). The Pi then looks like a USB flash drive with its own
Wi-Fi access point `pi-usb`: join it and copy files to `smb://192.168.4.1/USBDISK`,
or log in with `ssh usbpi@192.168.4.1`, password `usbpi`.

`-W`/`-P` is your home Wi-Fi, used on the first boot to install the packages;
after that the Pi switches to the access point. No Raspberry Pi Imager
settings are needed (see [Flashing and first boot](#flashing-and-first-boot)).

### With podman

Instead of installing the tools on the PC, you can run the script in a small
Alpine container (~20 MB) with [podman](https://podman.io/). This works the
same on Linux and macOS. `docker/build.sh` builds the container from
`docker/Containerfile` and passes all options through:

```sh
# Linux (Debian/Ubuntu)
sudo apt install podman
# macOS
brew install podman
podman machine init && podman machine start   # once

docker/build.sh -a pi-usb -p 'my-ap-password' -W 'MyWifi' -P 'my-wifi-password' -c CZ -O
```

- The repository is mounted into the container and the result lands in
  `work/` as usual (at the same path as on the host, so the paths the build
  prints are the real ones). Paths for `-i`/`-o`/`-w`/`-k` must be inside the
  repository, e.g. `docker/build.sh -i work/my-image.img.xz`.
- Packages are always installed on the Pi's first boot (`-n`), the chroot
  does not work in a container, so give the Wi-Fi network with `-W`/`-P`.
- For `-k` (SSH key) copy the key into the repository first:
  `cp ~/.ssh/id_ed25519.pub work/ && docker/build.sh -k work/id_ed25519.pub ...`.
- `CONTAINER_ENGINE=docker docker/build.sh ...` uses Docker instead.

### With nix-shell

On NixOS or with Nix installed, `shell.nix` provides all tools for the build
and the QEMU test:

```sh
nix-shell --run './build-image.sh -a pi-usb -p my-ap-password -W MyWifi -P my-wifi-password -O'
nix-shell --arg withQemu false     # without QEMU (it is big), build only
```

The build runs as a normal user, as without Nix. Linux only (the script reads
`/proc`); on macOS use podman.

## Models

| `-m` | Board | Image | CPU |
|------|-------|-------|-----|
| `zero` (default) | Raspberry Pi Zero W | Lite 32-bit (armhf) | ARMv6, single core |
| `zero2` | Raspberry Pi Zero 2 W | Lite 64-bit (arm64) | Cortex-A53, 4 cores |

```sh
./build-image.sh -m zero2 -a pi-usb -p 'my-ap-password' -W 'MyWifi' -P 'my-wifi-password' -O
```

Everything else (partitions, USB gadget, Wi-Fi, access point, overlay) is the
same for both. The data micro-USB port is the one marked *USB* on both
boards.

- A 64-bit image does not boot on the Zero W (ARMv6), the script refuses to
  build it with `-m zero`.
- The 32-bit image also boots on the Zero 2 W, so a `-m zero` image works on
  both boards; `-m zero2` is faster on the Zero 2 W.

## Where the images come from

By default the script downloads the **latest Raspberry Pi OS Lite** for the
model from the official Raspberry Pi server:

| What | URL |
|------|-----|
| Latest Lite 32-bit (`-m zero`, default) | <https://downloads.raspberrypi.com/raspios_lite_armhf_latest> (redirects to the newest image) |
| Latest Lite 64-bit (`-m zero2`) | <https://downloads.raspberrypi.com/raspios_lite_arm64_latest> |
| All Lite 32-bit releases | <https://downloads.raspberrypi.com/raspios_lite_armhf/images/> |
| All Lite 64-bit releases | <https://downloads.raspberrypi.com/raspios_lite_arm64/images/> |
| Overview of all Raspberry Pi OS variants | <https://www.raspberrypi.com/software/operating-systems/> |

Every image on the server has a `<image>.sha256` file next to it; the script
downloads it and verifies the image automatically.

Use the **Lite** variant, the Desktop variants are much bigger and not needed
for a USB stick. The script is written and tested for the Trixie based
release `2026-10-06` (`raspios-trixie-armhf-lite` and
`raspios-trixie-arm64-lite`).

To build from a specific release, pass its URL with `-u`:

```sh
./build-image.sh -u https://downloads.raspberrypi.com/raspios_lite_armhf/images/raspios_lite_armhf-2026-10-06/2026-10-06-raspios-trixie-armhf-lite.img.xz
```

Any URL to a Raspberry Pi OS image works, raw or compressed with xz, gzip,
zstd, bzip2 or zip. The format is detected from the file content, not from
its name. If the server does not publish a
`.sha256` file, give the checksum with `-s <sha256>`, otherwise the script
warns that the image is not verified. An image you already have locally can
be used with `-i FILE` (optionally with `-s`).

Downloads are kept in `work/` and reused by later builds: the script only
asks the server where the latest image is and compares the file in `work/`
with its `.sha256`; a broken or incomplete download is fetched again.

## Options

```
./build-image.sh [options]
```

| Option | Meaning | Default |
|--------|---------|---------|
| `-m MODEL` | `zero` = Pi Zero W (32-bit), `zero2` = Pi Zero 2 W (64-bit), see [Models](#models) | `zero` |
| `-u URL` | download this image instead of the latest Lite for the model | latest Lite armhf / arm64 |
| `-i FILE` | use a local image (raw or compressed, as `-u`) | |
| `-s HASH` | expected sha256 of the image | taken from `URL.sha256` |
| `-r SIZE` | size of the system (root) partition, the rest of the card becomes the USB drive | `3G` |
| `-U USER` | user name (with sudo) | `usbpi` |
| `-K PASS` | password of the user, only its hash is stored in the image | `usbpi` |
| `-k FILE` | SSH public key for the user, e.g. `~/.ssh/id_ed25519.pub` | |
| `-H NAME` | hostname, the Pi is reachable as `NAME.local` | `usbpi` |
| `-W SSID` | Wi-Fi network to connect to | |
| `-P PASS` | password of that Wi-Fi network (8–63 characters), required with `-W`; `-P ''` for an open network. WPA2 personal, also WPA2/WPA3 mixed networks; WPA3-only networks are not supported | |
| `-X` | the `-W` network is hidden (does not broadcast its name) | |
| `-a SSID` | run a Wi-Fi access point with this name | off |
| `-p PASS` | WPA2 password of the access point (8–63 characters) | |
| `-c CC` | Wi-Fi country code (for `-W` and `-a`) | `CZ` |
| `-F FS` | file system of the USB drive: `fat32` (read by TVs, car radios, printers, ...) or `exfat` (files over 4 GiB; Windows, macOS, Linux and newer devices) | `fat32` |
| `-O` | read-only system with a RAM overlay and a read-only boot partition, so the Pi can be unplugged at any time | off |
| `-o FILE` | output file; a name ending with `.xz` implies `-z` | `work/<image>-usb-storage.img` (`.img.xz` with `-z`) |
| `-z` | compress the output with xz (several minutes, about 4× smaller) | off |
| `-w DIR` | work/download directory | `work/` |
| `-n` | never install packages via chroot (see below) | |
| `-h` | help | |

SSH is always enabled, with password login. The default password `usbpi`
is the same for every image, change it with `-K` (or `passwd` on the Pi) if
the Pi is reachable by others, e.g. over the access point.

Examples:

```sh
./build-image.sh -W 'MyWifi' -P 'wifi-pass'                  # USB drive + Samba over your Wi-Fi
./build-image.sh -W 'MyWifi' -P 'wifi-pass' -K 'secret' -k ~/.ssh/id_ed25519.pub
./build-image.sh -W 'MyWifi' -P 'wifi-pass' -a pi-usb -p 'secret123'      # + own access point
./build-image.sh -W 'MyWifi' -P 'wifi-pass' -a pi-usb -p 'secret123' -O   # + read-only system
./build-image.sh -r 4G -i ~/Downloads/raspios.img.xz          # Wi-Fi set up in Imager
```

### Packages: on the PC or on the Pi

The Pi needs a few extra packages (Samba, wsdd-server, and with `-O` overlayroot;
inotify-tools, dosfstools and dnsmasq-base (DHCP of the access point) are already in the
stock image and are only checked). There are two ways to get them:

- **On the Pi on first boot (default).** Needs internet on the first boot, so
  give the Wi-Fi network with `-W`/`-P` (or set it up in Raspberry Pi
  Imager). Takes a while on a Zero W, the Zero 2 W is faster.
- **In the image on the PC.** Run the script with `sudo` and have qemu
  installed (`sudo apt install qemu-user-static binfmt-support`); the packages
  are then installed in a chroot during the build and the first boot needs
  no internet. Skip with `-n`.

## Flashing and first boot

1. Write the image to the SD card, either
   - with `dd` (replace `/dev/sdX` with the SD card, check with `lsblk`,
     everything on it is overwritten):
     `sudo dd if=work/<image>-usb-storage.img of=/dev/sdX bs=4M status=progress conv=fsync`
     (with `-z`: `xz -dc work/<image>-usb-storage.img.xz | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync`),
   - or with Raspberry Pi Imager: choose *Raspberry Pi Zero W* (or *Zero 2 W*), then
     *Choose OS → Use custom* and select the `.img` or `.img.xz`. *OS customisation*
     is not needed; if you use it, its user, hostname, SSH and Wi-Fi settings
     replace those from `build-image.sh` (the Wi-Fi from `-W` stays as well).
2. Put the card into the Pi and connect it to the computer with the
   **data micro-USB port** (the one marked *USB*, not *PWR*); it is powered
   through it.
3. Wait. The first boot takes several minutes (longer when packages are
   installed on the Pi). With `-O` the Pi reboots once at the end.
4. Log in: `ssh usbpi@usbpi.local` (password `usbpi`, or what you set with
   `-U`/`-K`/`-H`).

What the first boot does:

- cloud-init creates the user, sets the hostname and enables SSH,
- `usb-storage-setup.service`:
  1. grows the root partition to `-r` (default 3G),
  2. creates the USB drive partition in the rest of the card (with its own
     partition table and a FAT32 partition, or exFAT with `-F exfat`, label `USBDISK`) and mounts it
     at `/mnt/usb_share`,
  3. installs missing packages and shares the drive via Samba,
  4. with `-a`: switches Wi-Fi to the access point,
  5. with `-O`: enables the read-only overlay and reboots.

The setup shows its progress on the screen (HDMI). When a step fails (most often: no internet for the packages), the setup
says why, for example *Cannot connect to Wi-Fi 'MyNet': wrong password?*.
The warning is shown on the screen (HDMI), above the login prompt, after
logging in (console and SSH) and in `USB-STORAGE-WARNING.txt` on the boot
partition, which any computer can read from the SD card. The file is
removed when the setup succeeds.

## Using the device

- **USB:** the computer sees a USB drive `USBDISK`. It is **read-only** for
  the computer, so the Pi and the computer never write at the same time.
- **Samba:** write files to `\\<pi>\USBDISK` (Windows) or `smb://<pi>/USBDISK`
  (Linux/macOS), log in as `usbpi` with the password `usbpi` (`-U`/`-K`;
  Windows 11 does not allow guest access). About 30 s after the last change the Pi
  re-attaches the drive so the computer sees the new files. The Pi shows up
  under *Network* in Windows (WS-Discovery, `wsdd-server`) and in the Finder on
  macOS (mDNS, avahi).
- **Access point (`-a`):** join the Wi-Fi network you named, the Pi is at
  `192.168.4.1` (SSH and Samba), it gives addresses `.10`-`.100`. The Pi
  has no internet in this mode; for updates run
  `sudo systemctl stop usb-storage-ap && sudo nmcli device set wlan0 managed yes`
  (the SSH connection over the AP goes down with it): the Pi then joins the
  Wi-Fi network from `-W` (or Imager), and after a reboot it is an access
  point again. The access point runs without NetworkManager
  (`usb-storage-ap.service`, settings in `/etc/usb-storage-ap.conf`):
  NetworkManager's access point does not work with the Pi's Wi-Fi chip,
  clients get "wrong password".
- **Read-only system (`-O`):** everything written to the system lives in RAM
  and is gone after a reboot, so unplugging cannot break the system. The USB
  drive partition is not part of the overlay and keeps its data; a file being
  written at the moment of unplugging can still be lost. The boot partition
  (`config.txt`, `cmdline.txt`) is mounted read-only too (`BOOT_READONLY=0` in
  `/etc/usb-storage.conf` keeps it writable). To change the system:

  ```sh
  sudo usb-storage-overlay status
  sudo usb-storage-overlay off   # reboots writable (also boot): apt upgrade, edit configs, ...
  sudo usb-storage-overlay on    # reboots back to read-only
  ```

Settings live in `/etc/usb-storage.conf` (label, mount point, delay before
re-attaching, read-only USB, ...).

## How it works

SD card layout after the first boot:

```
| boot (FAT, 512M) | root (ext4, -r, default 3G) | USB drive (rest of the card)          |
                                                  | MBR | FAT32 'USBDISK' (from 1 MiB)    |
     mmcblk0p1              mmcblk0p2                       mmcblk0p3
```

The USB drive partition p3 is exported to the computer as a whole disk, so
it has its own partition table with one active FAT32 partition, like a
normal flash drive (some TVs, car radios etc. do not accept a FAT file
system without one). The Pi mounts that inner partition via a loop device
(`loop,offset=1048576` in `/etc/fstab`).

The script never shrinks a mounted filesystem (not possible with ext4). On the
PC it only edits the image file (no mounting, no root):

- disables the stock first-boot resize that would give the whole card to
  root: `resize` in `cmdline.txt`, `rpi-resize.service` (masked) and
  cloud-init `growpart`/`resize_rootfs`,
- gives the image a new random disk id (PARTUUID),
- writes the cloud-init `user-data` on the boot partition (user, password
  hash, SSH key, hostname, SSH on), the same mechanism Raspberry Pi Imager
  uses,
- with `-W`: adds a NetworkManager Wi-Fi connection and sets the country code,
- enables USB device mode (`dtoverlay=dwc2,dr_mode=peripheral`, `dwc2` module),
- installs the files from `rootfs/` and enables the services,
- with `-a`: writes the access point settings (`/etc/usb-storage-ap.conf`),
  enables `usb-storage-ap.service` and sets the country code,
- sets swap to zram only (the stock swap file would fill the small root and
  cannot work on the read-only overlay),
- if `-r` is smaller than the stock root partition (2.1G), shrinks it
  offline; a bigger size is grown on the Pi (growing a mounted ext4 is safe),
- with `-z`: compresses the result with xz.

The USB drive is exported by `g_mass_storage` from `usb-share.service`
(`/usr/local/sbin/usb-share-watch`). It watches the drive with `inotifywait`
and re-exports it `REFRESH_DELAY` seconds (default 30) after the last change
from the Pi (Samba), so the computer sees the new files.

Repository layout:

| Path | What |
|------|------|
| `build-image.sh` | builds the image on the PC |
| `docker/build.sh`, `docker/Containerfile` | runs `build-image.sh` in a podman container |
| `rootfs/` | files copied into the image |
| `rootfs/usr/local/sbin/usb-storage-setup` | first-boot setup |
| `rootfs/usr/local/sbin/usb-share-watch` | exports the drive via USB, re-attaches after changes |
| `rootfs/usr/local/sbin/usb-storage-overlay` | turns the read-only overlay on/off |
| `rootfs/etc/usb-storage.conf` | settings on the Pi |
| `tests/qemu-layout-test.sh` | boots the image in QEMU and checks the SD card layout, see [tests/README.md](tests/README.md) |
| `inplace/` | the previous version, run directly on the Pi (deprecated), see [inplace/README.md](inplace/README.md) |

## Troubleshooting

On the Pi:

```sh
lsblk                                   # p2 = root size, p3 = rest of the card
journalctl -u usb-storage-setup         # what the first boot did
systemctl status usb-share              # USB export
usb-storage-overlay status
nmcli connection show                   # Wi-Fi client
systemctl status usb-storage-ap         # access point (-a)
```

- **The setup did not finish** (e.g. no internet for packages): read
  `USB-STORAGE-WARNING.txt` on the boot partition of the SD card (or the
  screen), fix the cause and reboot, the setup runs again until it succeeds.
  The journal is kept in RAM only, it is gone after a power off.
- **Wrong Wi-Fi password or name:** edit `psk=` or `ssid=` in
  `/etc/NetworkManager/system-connections/usb-storage-wifi.nmconnection` on
  the root partition (keep the file mode 600) and boot again.
- **"not enough free space behind the root partition"**: the root partition
  took the whole card, the stock resize was not disabled. Rebuild the image
  and report the Raspberry Pi OS version.
- **The computer does not see the drive:** use the data port and a data
  cable (some cables only charge).

## Previous version (deprecated)

The original script that is run directly on the Pi lives in
[`inplace/`](inplace/README.md). It is deprecated and replaced by
`build-image.sh`.

## FAQ

**Why does the drive disappear for a moment after I write files over Samba?**

The computer does not expect a USB drive to change under it, it caches what
it has read. So the Pi detaches the drive and attaches it again
`REFRESH_DELAY` seconds (default 30) after the last change, and the computer
reads it fresh. A copy of many files causes one re-attach, after the copy.
Set a longer delay in `/etc/usb-storage.conf` if the copies are slow.

**Can the computer write to the drive over USB?**

No, it is read-only for the computer (`USB_READONLY=1`). The Pi has the same
file system mounted for Samba; two systems writing to it at once would
corrupt it. Write over Samba.

**Why does the drive show up as a SanDisk Cruzer?**

The Pi uses the USB IDs of a SanDisk Cruzer Switch, taken over from the
original script in `inplace/`. Most likely because some USB hosts (car
radios, TVs, printers, ...) only accept drives they know. Change them in
`rootfs/usr/local/sbin/usb-share-watch` if your host takes any USB drive.
