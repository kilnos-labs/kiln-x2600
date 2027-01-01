#!/bin/sh
# Test the main OS's boot loader notice (ad5x-bootloader-notice, read by
# HelixScreen patch 0094) on the laptop: the repository's script with the
# real lib/bootloader.sh and lib/slot.sh. The eMMC's first MiB is a file
# (AD5X_DISK), slot A's root a folder (AD5X_SLOT_A_DIR: nothing mounted),
# /sys, the command line and meminfo are files. Fixtures are made with
# u-boot/tools/ad5x_spl_image.py as tools/test_bootloader_install.sh makes
# them (a made-up Flashforge SPL with the stock DDR table, Kiln's SPL and
# U-Boot with build dates).
#
# Cases: update notice: a newer build in slot A (key, both dates), not for
# the same build, an older one, a date missing, a mixed SPL/U-Boot pair
# that is as new as its newer half, zones; once seen (update-seen) not
# written again, a newer one after it is. Install notice: Flashforge's
# boot loader on an allowlisted X2600H with images in slot A, only from
# the 3rd complete start (--start counts; a plain check doesn't), not once
# dismissed, not on a board off the allowlist, an X2600E, SD-NAND (sysfs
# type or dev_type=SDNAND), slot A without images or without a recovery OS;
# never with Kiln's boot loader there (only its SPL: none either); the
# update notice wins when both could apply. The notice file goes when
# nothing applies; --print writes nothing. After a wiped /data the saved
# stock first MiB comes from usershare's kiln-stock-backup/ (mounted
# read-only at a folder of its own when it isn't mounted yet, nothing
# written; read where it is when it is) or a mounted USB stick's, and only
# when it is this printer's.
#
# Shell: dash when there is one, else /bin/sh; AD5X_TEST_BB=DIR runs it
# under that BusyBox (as tools/test_bootloader_install.sh).
#
# usage: tools/test_bootloader_notice.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
TOOL=$REPO/buildroot/package/flashforge-x2600/bin/ad5x-bootloader-notice
SLIB=$REPO/buildroot/package/flashforge-x2600/lib
BB=${AD5X_TEST_BB:-}
if [ -n "$BB" ]; then
	BB=$(cd "$BB" && pwd)
	SH=$BB/sh TP=$BB
else
	SH=$(command -v dash || echo /bin/sh) TP=$PATH
fi
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
F=$T/fix R=$T/root
mkdir -p "$F" "$R"

pass=0 fail=0 out=
check() {	# NAME CONDITION
	if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1))
	else echo "  FAIL $1"; fail=$((fail + 1)); [ -n "$out" ] && echo "$out" | sed 's/^/       | /' | tail -n 20; fi
}

python3 -I - "$F" "$REPO/u-boot/tools" <<'PY' || { echo "test_bootloader_notice: fixtures failed" >&2; exit 1; }
import os, random, struct, sys, zlib
F, TOOLS = sys.argv[1], sys.argv[2]
sys.path.insert(0, TOOLS)
import ad5x_spl_image as asi
rnd = random.Random(7)
def rb(n): return bytes(rnd.getrandbits(8) for _ in range(n))
def put(n, d):
    p = os.path.join(F, n); os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "wb").write(d)
DDR = b"W634GU6QG-11" + rb(176)
def ff_spl(ddr=DDR):
    s = bytearray(b"\xff" * 0x6000)
    s[0:8] = b"LPSM" + struct.pack("<I", 0x23); s[8:0x100] = bytes(0xf8)
    s[0x100:0x104] = b"INGE"; s[0x104:0x108] = struct.pack("<I", 0x4600); s[0x108:0x200] = rb(248)
    s[0x800:0x4600] = rb(0x3e00)
    b = b"\0U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)\0"
    s[0x2e00:0x2e00 + len(b)] = b
    o = 34872 - 0x4400
    s[o:o + 188] = ddr
    return bytes(s)
def first_mib(spl):
    m = bytearray(rb(1 << 20))
    m[0:4] = b"INGE"; m[4:8] = struct.pack("<I", 0x4600); m[8:256] = asi.params_block(0x4600)[8:]
    m[0x200:0x4400] = bytes(0x4200); m[0x200:0x208] = b"EFI PART"
    m[0x4400:0xa400] = spl
    m[0xa400:0xa400 + 0x20000] = b"\x00\x00\x00\x10" + rb(0x20000 - 4)	# Flashforge's raw U-Boot
    return m
boot = first_mib(ff_spl())
put("boot.img", bytes(boot))
odd = bytearray(boot); odd[34872 + 20] ^= 0xff	# another DDR table: another board
put("boot-odd.img", bytes(odd))
other = bytearray(boot); other[0x400:0x420] = rb(32)	# another printer: other GPT bytes
put("boot-other.img", bytes(other))
def uimage(body, name):
    h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1700000000, len(body), 0x80100000, 0x80100000,
                    zlib.crc32(body), 17, 5, 2, 0, name)
    return h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:] + body
def kspl(date):
    code = bytearray(rb(0x3600 - 0x800))
    bn = b"U-Boot SPL 2026.10 (" + date + b")\0"; code[0x100:0x100 + len(bn)] = bn
    code[0x200:0x208] = b"KILNCLK\0"; code[0x400:0x400 + 188] = DDR
    return asi.spl_image(bytes(code))
def kub(date):
    b = bytearray(rb(40000))
    if date:
        v = b"U-Boot 2026.10 (" + date + b")\0"; b[2000:2000 + len(v)] = v
    return uimage(bytes(b), b"Kiln U-Boot 2026.10")
def kiln(sd, ud):
    return asi.uboot_mib(asi.first_mib(bytes(boot), kspl(sd)), kub(ud))
D17 = b"Nov 17 2026 - 08:13:19 +0000"
put("kiln-17.img", kiln(D17, D17))
put("kiln-15.img", kiln(b"Nov 15 2026 - 19:48:50 +0000", b"Nov 15 2026 - 19:48:50 +0000"))
put("kiln-20.img", kiln(b"Nov 20 2026 - 10:00:00 +0000", b"Nov 20 2026 - 10:00:00 +0000"))
put("kiln-mixed.img", kiln(b"Nov 20 2026 - 10:00:00 +0000", b"Nov 10 2026 - 10:00:00 +0000"))
put("kiln-zone.img", kiln(b"Nov 17 2026 - 09:00:00 +0100", b"Nov 17 2026 - 09:00:00 +0100"))
put("kiln-nodate.img", kiln(D17, None))	# its U-Boot without a version string
put("kiln-splonly.img", asi.first_mib(bytes(boot), kspl(D17)))
# the images a recovery OS in slot A carries: this build (Nov 17), and a
# later one (Nov 19)
for n, d in (("a17", D17), ("a19", b"Nov 19 2026 - 10:02:11 +0000")):
    put(n + "/usr/share/ad5x/bootloader/spl-mmc.img", kspl(d))
    put(n + "/usr/share/ad5x/bootloader/u-boot-emmc.img", kub(d))
    put(n + "/etc/ad5x-recovery", b"")
PY
# kiln-17 is the a17 build by its dates only (other bytes): the main OS
# compares build times

fp() { python3 -I -c 'import hashlib,sys; d=open(sys.argv[1],"rb").read(); print(hashlib.sha256(d[0x4400:0x4480]+bytes(4)+d[0x4484:0xa400]).hexdigest()[:16], hashlib.sha256(d[34872:34872+188]).hexdigest()[:16])' "$1"; }
export AD5X_TEST=1 AD5X_TEST_ALLOWLIST="$(fp "$F/boot.img") W634GU6QG-11; the test board"
export AD5X_LIB=$SLIB AD5X_DISK=$R/dev/mmcblk0 AD5X_SYS=$R/sys AD5X_CMDLINE=$R/cmdline AD5X_MEMINFO=$R/meminfo
export AD5X_USERSHARE_DEV=/dev/mmcblk0p6 AD5X_MOUNTS=$R/mounts AD5X_RUN=$R/run
# mount and umount: stand-ins that log what they are asked; mounting the
# usershare device puts the fake usershare's files at the folder (a copy:
# whatever the tool did there could not reach the fake partition, which
# the cases check stays unchanged), unmounting empties the folder
S=$T/stub
mkdir -p "$S"
cat > "$S/mount" <<'EOS'
#!/bin/sh
echo "mount $*" >> "$STUB_ROOT/mount.log"
for a in "$@"; do last=$a; prev2=$prev; prev=$a; done
[ "$prev2" = /dev/mmcblk0p6 ] && [ -d "$STUB_ROOT/usershare" ] || exit 32
cp -a "$STUB_ROOT/usershare/." "$last/"
EOS
cat > "$S/umount" <<'EOS'
#!/bin/sh
echo "umount $*" >> "$STUB_ROOT/mount.log"
rm -rf "$1"/* 2>/dev/null
exit 0
EOS
chmod +x "$S/mount" "$S/umount"
export STUB_ROOT=$R
TP=$S:$TP
# save NAME DIR: NAME as S99ad5x-booted saves it, into DIR (boot.img,
# .sha256, .info)
save() {
	mkdir -p "$2"
	cp "$F/$1" "$2/boot.img"
	(cd "$2" && sha256sum boot.img > boot.img.sha256)
	echo "Flashforge's boot loader: U-Boot SPL 2013.07-00190-gtest-dirty" > "$2/boot.img.info"
}
export AD5X_DATA=$R/data AD5X_RUN_NOTICE=$R/run/notice TMPDIR=$T/tmp
N=$R/run/notice ND=$R/data/ad5x/bootloader-notice
mkdir -p "$T/tmp"

# fresh DISK [SLOT-A]: the printer (X2600H, eMMC), this first MiB, slot A
# with that recovery OS (a17, a19, none), the saved stock first MiB, no
# notice state
fresh() {
	rm -rf "$R"
	mkdir -p "$R/dev" "$R/sys/class/block/mmcblk0/device" "$R/run" "$R/data/ad5x/stock"
	cp "$F/$1" "$R/dev/mmcblk0"
	echo MMC > "$R/sys/class/block/mmcblk0/device/type"
	echo "console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p4 rootwait ro" > "$R/cmdline"
	printf 'MemTotal:         480160 kB\nMemFree:          400000 kB\n' > "$R/meminfo"
	save boot.img "$R/data/ad5x/stock"
	: > "$R/mounts"
	case "${2:-a17}" in
	none) A=$R/slota; mkdir -p "$A" ;;
	*) A=$F/${2:-a17} ;;
	esac
	export AD5X_SLOT_A_DIR=$A
}
starts() { mkdir -p "$ND"; echo "$1" > "$ND/starts"; }
run() { out=$(PATH=$TP "$SH" "$TOOL" "$@" 2>&1 </dev/null); rc=$?; }
has() { grep -qx "$1" "$N" 2>/dev/null; }
x2600e() { echo "console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p4 rootwait ro" > "$R/cmdline"; printf 'MemTotal:         226304 kB\n' > "$R/meminfo"; }

echo "== update: Kiln's boot loader there, slot A's newer"
fresh kiln-15.img a17; run
check "a newer build in slot A: the update notice, its key and both builds" "[ $rc = 0 ] && has kind=update && has 'installed=Nov 15 2026 - 19:48:50 +0000' && has 'carries=Nov 17 2026 - 08:13:19 +0000' && grep -q '^key=update [0-9][0-9]*\$' '$N' && echo \"\$out\" | grep -q '^bootloader-notice: update'"
key=$(sed -n 's/^key=//p' "$N" 2>/dev/null)
check "  the key is the carried build's time" "[ \"\$key\" = 'update 1794903199' ]"
mkdir -p "$ND"; echo "$key" > "$ND/update-seen"; run
check "  seen (update-seen = the key): no notice, the file gone" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'shown already'"
AD5X_SLOT_A_DIR=$F/a19 run
check "  a newer build again after it was seen: the notice again, a new key" "has kind=update && has 'carries=Nov 19 2026 - 10:02:11 +0000' && ! grep -qx \"key=\$key\" '$N'"
fresh kiln-17.img a17; run
check "the same build time in slot A: no notice, says up to date" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'same build as the disk.*up to date' && ! echo \"\$out\" | grep -q unknown"
fresh kiln-20.img a17; run
check "an older build in slot A (an older release went on): no notice" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'not newer.*older'"
fresh kiln-mixed.img a19; run
check "disk SPL Nov 20, U-Boot Nov 10 against Nov 19: as new as its SPL, no notice" "[ ! -e '$N' ]"
fresh kiln-mixed.img a17; AD5X_SLOT_A_DIR=$F/a19 run --print
check "  --print says why" "echo \"\$out\" | grep -q '^none: .*older' && echo \"\$out\" | grep -q '^starts=0'"
fresh kiln-zone.img a17; run
check "disk 09:00 +0100 (08:00 UTC) against 08:13:19 UTC: the notice" "has kind=update"
fresh kiln-nodate.img a19; run
check "disk U-Boot without a date, its SPL earlier: as new as its SPL, the notice" "has kind=update && has 'installed=Nov 17 2026 - 08:13:19 +0000'"
fresh kiln-15.img a19; touch "$N"; run --print
check "--print: prints the notice, writes nothing" "echo \"\$out\" | grep -qx kind=update && [ ! -s '$N' ] && [ ! -e '$ND/starts' ]"
fresh kiln-15.img a19; rm -f "$R/data/ad5x/stock/boot.img"; run
check "update without the saved stock first MiB (the recovery wouldn't offer it): none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'no saved stock first MiB'"
fresh kiln-15.img a19; save boot-odd.img "$R/data/ad5x/stock"; run
check "update, the saved first MiB's board not on the allowlist: none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'not on the allowlist'"

echo "== update after a wiped /data: the saved first MiB found as the recovery's --offer finds it"
US=$R/usershare/kiln-stock-backup
ussum() { (cd "$R/usershare" && find . -type f -exec sha256sum {} + | sort) 2>/dev/null; }
fresh kiln-15.img a19; rm -rf "$R/data/ad5x/stock"; save boot.img "$US"; before=$(ussum); run
check "/data's gone, usershare's kiln-stock-backup/ has it, usershare not mounted: the update notice" "has kind=update"
check "  usershare mounted read-only for it, at a folder of its own, and unmounted" "grep -q '^mount -t ext4 -o ro /dev/mmcblk0p6 $R/run/ad5x-bl-notice-us\.[0-9]' '$R/mount.log' && grep -q '^umount $R/run/ad5x-bl-notice-us\.' '$R/mount.log' && [ -z \"\$(ls -d '$R'/run/ad5x-bl-notice-us.* 2>/dev/null)\" ]"
check "  nothing written to usershare" "[ \"\$(ussum)\" = \"\$before\" ]"
fresh kiln-15.img a19; rm -rf "$R/data/ad5x/stock"; mkdir -p "$R/usmnt/kiln-stock-backup"; save boot.img "$R/usmnt/kiln-stock-backup"
echo "/dev/mmcblk0p6 $R/usmnt ext4 ro,relatime 0 0" > "$R/mounts"; run
check "usershare mounted already (S05's /tmp/usershare): read there, not mounted or unmounted again" "has kind=update && [ ! -e '$R/mount.log' ]"
fresh kiln-15.img a19; echo x >> "$R/data/ad5x/stock/boot.img.sha256"; sed -i '1s/^/0/' "$R/data/ad5x/stock/boot.img.sha256"; save boot.img "$US"; run
check "/data's boot.img doesn't check (its sha256): usershare's copy instead" "has kind=update && grep -q '^mount ' '$R/mount.log'"
fresh kiln-15.img a19; rm -rf "$R/data/ad5x/stock"; save boot-other.img "$US"; run
check "usershare's copy is another printer's (other GPT): none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'no saved stock first MiB of this printer'"
fresh kiln-15.img a19; rm -rf "$R/data/ad5x/stock"; save boot.img "$US"; echo 0 > "$US/boot.img.sha256"; run
check "usershare's copy doesn't check, no stick: none" "[ ! -e '$N' ]"
mkdir -p "$R/stick/kiln-stock-backup"; save boot.img "$R/stick/kiln-stock-backup"; echo "/dev/sda1 $R/stick vfat rw 0 0" > "$R/mounts"; run
check "  then a USB stick mounted already with kiln-stock-backup/: the notice from it" "has kind=update"
fresh kiln-15.img a19; rm -rf "$R/data/ad5x/stock"; run
check "no copy anywhere (no usershare copy, no stick): none, says why" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'no saved stock first MiB of this printer'"

fresh kiln-15.img none; run
check "update, slot A without a recovery OS: none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'no recovery OS'"
fresh kiln-15.img a19; starts 0; run
check "update needs no start count (the first start after an update)" "has kind=update"

echo "== install: Flashforge's boot loader on a known board"
fresh boot.img a17; run --start
check "1st complete start: counted, no install notice yet" "[ ! -e '$N' ] && [ \"\$(cat '$ND/starts')\" = 1 ] && echo \"\$out\" | grep -q '1 complete start(s), the install notice after 3'"
run --start
check "2nd: none yet" "[ ! -e '$N' ] && [ \"\$(cat '$ND/starts')\" = 2 ]"
run
check "  a plain check doesn't count" "[ ! -e '$N' ] && [ \"\$(cat '$ND/starts')\" = 2 ]"
run --start
check "3rd complete start: the install notice" "[ \"\$(cat '$ND/starts')\" = 3 ] && has kind=install && has key=install && has 'carries=Nov 17 2026 - 08:13:19 +0000' && ! grep -q '^installed=' '$N'"
touch "$ND/install-dismissed"; run --start
check "  dismissed: never again (the file gone)" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'install notice dismissed'"
echo junk > "$ND/starts"; rm -f "$ND/install-dismissed"; run --start
check "  a broken count starts again at 1" "[ \"\$(cat '$ND/starts')\" = 1 ] && [ ! -e '$N' ]"
fresh boot-odd.img a17; starts 5; run
check "a board not on the allowlist: none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'not on the allowlist'"
fresh boot.img a17; starts 5; x2600e; run
check "an X2600E: none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'not an X2600H'"
fresh boot.img a17; starts 5; echo SD > "$R/sys/class/block/mmcblk0/device/type"; run
check "SD-NAND (sysfs type SD): none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'SD-NAND'"
fresh boot.img a17; starts 5; echo "console=ttyS0 dev_type=SDNAND mem=256M@0x30000000" >> "$R/cmdline"; run
check "SD-NAND (dev_type=SDNAND): none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'SD-NAND'"
fresh boot.img none; starts 5; run
check "slot A without a recovery OS: none" "[ ! -e '$N' ]"
fresh boot.img none; starts 5; mkdir -p "$R/slota/etc"; touch "$R/slota/etc/ad5x-recovery"; run
check "slot A's recovery OS without boot loader images: none" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'carries no boot loader images'"
fresh kiln-17.img a17; starts 5; run
check "Kiln's boot loader there (the same build): no install notice, no update" "[ ! -e '$N' ]"
fresh kiln-splonly.img a17; starts 5; run
check "only Kiln's SPL there: no install notice" "[ ! -e '$N' ] && echo \"\$out\" | grep -q 'only Kiln.s SPL'"
fresh kiln-15.img a17; starts 5; run
check "Kiln's boot loader, slot A newer, 5 starts: the update notice, never the install one" "has kind=update && ! has kind=install"
fresh boot.img a17; starts 5; touch "$N"; rm -f "$R/data/ad5x/stock/boot.img"; run
check "install: Flashforge's SPL on the disk is the fingerprint (no saved boot.img needed)" "has kind=install"
fresh boot.img a17; starts 5; run; mv "$F/a17/usr/share/ad5x/bootloader/u-boot-emmc.img" "$T/ub.keep"; run
check "a notice there, then nothing applies: the file goes" "[ ! -e '$N' ]"
mv "$T/ub.keep" "$F/a17/usr/share/ad5x/bootloader/u-boot-emmc.img"

echo "bootloader-notice: $pass passed, $fail failed"
[ "$fail" = 0 ]
