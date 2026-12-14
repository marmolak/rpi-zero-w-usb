# Build environment for build-image.sh and tests/qemu-layout-test.sh (Linux).
#
#   nix-shell                          # build + QEMU test tools
#   nix-shell --arg withQemu false     # build tools only (QEMU is big)
#   nix-shell --run './build-image.sh -W MyWifi -P secret'
{ pkgs ? import <nixpkgs> { }, withQemu ? true }:

pkgs.mkShell {
  packages = with pkgs; [
    # The scripts use GNU options of these.
    bash coreutils findutils gawk gnugrep gnused
    curl openssl
    # iconv (Samba password hash)
    glibc.bin
    # sfdisk (util-linux), debugfs/e2fsck/resize2fs, mcopy/mtype/minfo
    util-linux e2fsprogs mtools
    # Formats of the source image; xz also for -z.
    xz gzip zstd bzip2 unzip
  ] ++ pkgs.lib.optionals withQemu [
    # qemu-system-arm (-m zero) and qemu-system-aarch64 (-m zero2)
    qemu
  ];
}
