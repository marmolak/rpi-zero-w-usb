# Tests

## qemu-layout-test.sh: SD card layout in an emulated Pi Zero

Builds an image with `build-image.sh`, boots it in QEMU and checks what the
first-boot setup did to the card. QEMU has no Pi Zero W / Zero 2 W machine,
the closest ones are used:

| `-m` | Board | QEMU machine |
|------|-------|--------------|
| `zero` (default) | Pi Zero W, armhf | `qemu-system-arm -M raspi0` (Pi Zero, BCM2835) |
| `zero2` | Pi Zero 2 W, arm64 | `qemu-system-aarch64 -M raspi3ap` (Pi 3A+, BCM2837, 512 MB like the Zero 2 W) |

Runs as a normal user, no root needed.

```sh
# Debian/Ubuntu
sudo apt install qemu-system-arm fdisk e2fsprogs mtools xz-utils curl openssl

tests/qemu-layout-test.sh                     # build from the latest Lite image
tests/qemu-layout-test.sh -i raspios.img.xz   # build from a local stock image
tests/qemu-layout-test.sh -b work/x-usb-storage.img      # test a built image (.img or .img.xz)
tests/qemu-layout-test.sh -c 16G              # emulated card size (power of 2)
tests/qemu-layout-test.sh -m zero2            # Pi Zero 2 W (64-bit) image
tests/qemu-layout-test.sh -F exfat            # USB drive with exFAT
```

Takes about 10–15 minutes (the emulated ARMv6 is slow). The output ends with
`RESULT: PASS` (exit code 0) or `RESULT: FAIL` (exit code 1); exit code 2 is
an error before the checks. Files and serial console logs
(`boot1.log`, `boot2.log`) are kept in `tests/work/`.

### What it checks

First boot, on a fresh card (default 8G):

- p1 (boot) is unchanged,
- p2 (root) is grown to `ROOT_SIZE` (from `/etc/usb-storage.conf`, `-r` of
  `build-image.sh`) and the ext4 fills it and is consistent,
- p3 starts right behind p2, ends at the end of the card, type `c`,
- p3 (the USB drive) has its own partition table with one active FAT32
  partition at 1 MiB, label `USBDISK` (with `-F exfat`: an exFAT partition,
  type `07`),
- `/etc/fstab` mounts p3 at `/mnt/usb_share`, the setup is marked done,
- the stock Raspberry Pi OS resize did not run,
- cloud-init created the user from `build-image.sh` (default `usbpi`, uid
  1000, sudo, the password hash from the build, home directory), disabled the
  interactive user dialog, set the hostname and enabled SSH with password
  login,
- the Samba password hash of the user is ready for the setup (Samba itself
  is not installed in the test).

The first boot shows no setup warning and leaves no `USB-STORAGE-WARNING.txt`
on the boot partition.

Second boot (with `-snapshot`, the card is not changed): p3 is mounted from
fstab, the setup does not run again, the SSH server starts and the login
prompt shows the hostname. The USB export watcher (`usb-share-watch`) starts;
a test unit writes a file to the drive and the watcher has to re-export
the drive after `REFRESH_DELAY` (set to 2 s for the test). `g_mass_storage`
itself fails, QEMU has no USB device controller.

Third boot: the setup is run again with a package to install (`samba`, one
apt attempt). Without network it has to fail and show the warning: on the
console with its cause (no Wi-Fi configured), linked from `/etc/issue.d`
for the login prompt and in `USB-STORAGE-WARNING.txt` on the boot partition.

### What it does not check

QEMU does not emulate these, test them on a real Pi Zero W / Zero 2 W:

- USB gadget mode (`g_mass_storage`, the PC seeing the drive),
- Wi-Fi and the access point,
- package installation (no network in the emulation),
- the read-only overlay (needs the `overlayroot` package).

### Test-only changes

To boot in QEMU at all, the test changes a few things that are **not** part of
the real image:

| Change | Why |
|--------|-----|
| `PACKAGES=""` in `/etc/usb-storage.conf` | no network, the setup would retry apt for minutes |
| drop-in for `usb-storage-setup.service`: `sync` at the end | the test reads the card right after the boot |
| second boot: drop-in for `usb-share.service` (output to the console), a unit that writes a file to the drive, `REFRESH_DELAY=2` | the test sees the watcher re-export the drive |
| `bcm2708-rpi-zero.dtb` instead of `bcm2708-rpi-zero-w.dtb` (`-m zero`), `bcm2710-rpi-cm3.dtb` instead of `bcm2710-rpi-zero-2-w.dtb` (`-m zero2`) | on the Zero W / Zero 2 W the PL011 UART is used by Bluetooth, and the mini UART does not work in QEMU, the console would stay silent |
| `initcall_blacklist=bcm2835_power_driver_init,...` | QEMU does not emulate the power domain block, the driver crashes the kernel |
| `systemd.default_device_timeout_sec=600` | the emulated ARMv6 is so slow that udev needs over a minute for the disk devices, after the default 90 s systemd goes to emergency mode |
| kernel, initramfs and device tree passed to QEMU directly | QEMU does not run the Raspberry Pi firmware, `config.txt`/`cmdline.txt` are not used |
| card truncated to a power of two | QEMU requires it for SD cards |
| after a boot that changes the card: the ext4 journal is replayed (on a copy of the root partition) | QEMU is stopped hard; else the next boot replays the journal over the changes the test makes with debugfs |

### Manual run

To look around in the emulated Pi yourself, after a test run:

```sh
cd tests/work
qemu-system-arm -M raspi0 -kernel kernel.img -initrd initramfs \
  -dtb bcm2708-rpi-zero.dtb -drive file=sd.img,if=sd,format=raw \
  -append "console=ttyAMA0,115200 initcall_blacklist=bcm2835_power_driver_init,bcm2835_pm_driver_init systemd.default_device_timeout_sec=600 root=/dev/mmcblk0p2 rootwait" \
  -nographic -snapshot

# -m zero2
qemu-system-aarch64 -M raspi3ap -kernel kernel8.img -initrd initramfs8 \
  -dtb bcm2710-rpi-cm3.dtb -drive file=sd.img,if=sd,format=raw \
  -append "console=ttyAMA0,115200 initcall_blacklist=bcm2835_power_driver_init,bcm2835_pm_driver_init systemd.default_device_timeout_sec=600 root=/dev/mmcblk0p2 rootwait" \
  -nographic -snapshot
```

Log in on the console as `usbpi` / `usbpi` (the defaults of `build-image.sh`);
quit QEMU with `Ctrl-a x`.
