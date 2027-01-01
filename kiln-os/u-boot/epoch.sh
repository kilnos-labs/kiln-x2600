#!/bin/sh
# Print the boot loader's build time (SOURCE_DATE_EPOCH, seconds): the SPL's
# banner and the uImage header carry it, and printers offer a boot loader
# update when it differs from theirs. u-boot/build.sh, Buildroot's
# package/ad5x-bootloader and kiln-yocto's ad5x-bootloader recipe all take
# it from here, so every build of the same boot loader has the same date.
#
# It is the date in boot-date next to this script, which changes with the
# boot loader's content only (the patches, build.sh, the tools it runs, the
# build container), not with README or USB-BOOT.md edits. After a change of
# those files: tools/boot_dates.py new u-boot/boot-date. With --keep-date
# when the binaries stay as they were (a comment), or when only the rescue
# pair changed (CONFIG_AD5X_USB_RESCUE: spl-usb2.bin and u-boot-usb2.bin,
# sent over USB and never installed): build before and after and compare
# spl-mmc.img and u-boot-emmc.img first. tools/test_bootloader_epoch.py
# fails while the files and the date don't fit.
#
# usage: u-boot/epoch.sh  (from anywhere; the date is the script's own)
here=$(cd "$(dirname "$0")" && pwd)
t=$(sed -n 's/^date \([0-9]\{10\}\)$/\1/p' "$here/boot-date")
[ -n "$t" ] || { echo "epoch.sh: no date in $here/boot-date" >&2; exit 1; }
echo "$t"
