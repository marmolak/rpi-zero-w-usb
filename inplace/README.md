# inplace: previous version (deprecated)

> **Deprecated.** This is the previous version of the project, kept for
> reference only. It is no longer maintained. Use
> [`build-image.sh`](../README.md) instead.

`rpi-usb.sh` is run **directly on the Raspberry Pi** (as root, on an already
installed Raspberry Pi OS) and turns the running system into a USB mass
storage device:

- creates a 20 GB file `/usbdisk.img` on the root filesystem with its own
  partition table and a FAT32 partition, and exports this file via
  `g_mass_storage`,
- mounts it at `/mnt/usb_share` and shares it via Samba as `[usb]`,
- installs a watchdog service that re-attaches the USB drive after files
  change, so the computer sees the new content,
- runs `apt dist-upgrade` and installs a few tools (tmux, mosh, vim, mc, ...).

```sh
sudo ./rpi-usb.sh
sudo reboot
```

## Why it is deprecated

- **It does not work on current Raspberry Pi OS (Trixie, also Bookworm):**
  it appends `dtoverlay=dwc2` to `/boot/config.txt`, but the firmware reads
  `/boot/firmware/config.txt`; and `pip3 install watchdog` is refused
  (externally managed Python environment).
- **FAT on a file on ext4:** every write goes through two filesystems, which
  is slower and wears the SD card more than a separate partition.
- **Fixed 20 GB size** regardless of the SD card size, and the root
  partition has to have the space for it.
- **Everything is done on the slow Pi Zero**, including a full system
  upgrade, instead of preparing the image on a PC.

`build-image.sh` replaces it: the image is prepared offline on a PC, the USB
drive is a separate partition that uses the rest of the card, and it adds an
optional Wi-Fi access point and a read-only system.
