#!/bin/bash
# Tests the recovery OS's ad5x-bootloader-install (Install Kiln's boot
# loader, opt-in) and lib/bootloader.sh on the laptop, as a normal user,
# against a fake eMMC: sysfs with the seven GPT partitions as on the
# printer (an eMMC: device/type MMC), files for the disk's first MiB
# (Flashforge's SPL and U-Boot, made up) and the partitions, the boot flag
# and U-Boot's sectors in a fake ota, a fake /data with the stock copy, a
# fake usershare and a fake main OS root in slot B (mount stub). The
# boot loader images are made up too (an SPL image and a U-Boot uImage
# that pass the same checks as the real ones); the expected first MiB is
# made by u-boot/tools/ad5x_spl_image.py's own first_mib and uboot_mib.
# id, pidof, mount, umount, ad5x-bootlog, devmem are stubs; dd is the
# real one, with a stub that can stop the script in the middle of a write
# (a power cut: SIGKILL), fail, or garble what it wrote.
#
# Covered: the plan and the writes byte for byte (the SPL range before
# the length, U-Boot's body before its header, Kiln's 6.6 into p3 then p1
# with the header last, ota 0x80000-0x903FF zeroed and the boot traces
# kept, the boot flag untouched, nothing else of the first MiB); the
# board gate (allowlist match and mismatch, --offer, --fingerprint in
# #68's format) and the expert override (the typed phrase, a terminal,
# never without the flag); the stock first MiB saved when missing, and
# its usershare copy (the real ad5x-stock-copy; its room test in the
# check); every refusal (nothing written); a stop after every step and a
# power cut inside every write,
# each resumed by a second run to the same end state; failed writes (Kiln's
# SPL or U-Boot taken out again: exit 3; neither: exit 4); --verify-start;
# Return to Flashforge firmware's check afterwards (it finds boot.img and
# offers Flashforge's SPL); with BL_REAL_DIST (a u-boot/build.sh dist
# with first-mib-uboot.img) and BL_REAL_BOOT (that unit's boot.img), the
# real images put together as build.sh's first-mib-uboot.img.
# The upgrade from Kiln's boot loader of an older build (longer and shorter
# U-Boot, only the SPL or only U-Boot to do, the same build: nothing to
# do; a tail left behind, the SPL alone, no boot.img, another printer's,
# an X2600E, a board not on the list: refused or the typed phrase as for
# an install): the write order, ota kept, the old first MiB kept, never
# Flashforge's SPL as the way back, a stop and a power cut in every write
# (each state starts; resumed as an upgrade), failed writes, --status,
# --offer, then Return to Flashforge. --upgrade (the recovery screen's
# Update): an upgrade, a stopped one and nothing to do go on; an install
# (Flashforge's SPL there, or an install stopped part-way) is refused. With BL_REAL_OLD (a first MiB with
# an older Kiln boot loader), BL_REAL_BOOT and BL_REAL_DIST: the upgrade
# with those real images, both ways.
# --offer and --fingerprint after a wiped /data: boot.img from usershare's
# kiln-stock-backup/ or a mounted stick (checked, this printer's), usershare
# mounted read-only only when needed, never a mount left (a SIGTERM too).
# The chip (bl_variant): MemTotal and the bank at 0x30000000 as before, and
# Kiln's ad5x.ram= first (an X2600H in standard memory, no bank and about
# 240000 kB, stays H; ad5x.ram=256 with 480000 kB, or two values: unknown;
# without lib/memory.sh the rule from before).
# A fresh install is not a stopped one (rc6): a saved boot.img and a blank
# ota area with no record say "ready to install", --offer doesn't count it
# as stopped; a record lost after Kiln's SPL, or a record "started", still
# goes on. This build there already (verified, unverified): "already
# installed (this build)", exit 0, also while the start-up actions or
# another job run; a real install while they run is still refused.
#
# AD5X_TEST_BB=DIR: run the tool, the library and their commands under
# BusyBox (DIR holds its applet links, e.g. "busybox --install -s DIR"; the
# recovery OS's own BusyBox under qemu-user works with QEMU_LD_PREFIX).
#
# usage: tools/test_bootloader_install.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
TOOL=$REPO/buildroot/package/flashforge-x2600-recovery/bin/ad5x-bootloader-install
RS_TOOL=$REPO/buildroot/package/flashforge-x2600-recovery/bin/ad5x-return-stock
COPY=$REPO/buildroot/package/ad5x-system/bin/ad5x-stock-copy
RLIB=$REPO/buildroot/package/flashforge-x2600-recovery/lib
SLIB=$REPO/buildroot/package/flashforge-x2600/lib
BB=${AD5X_TEST_BB:-}
if [ -n "$BB" ]; then
	BB=$(cd "$BB" && pwd)
	SH=$BB/sh TOOLS=$BB REALDD=$BB/dd REALDF=$BB/df
	echo "under $("$BB/sh" --help 2>&1 | head -1)"
else
	SH=$(command -v dash || echo /bin/sh) TOOLS=$PATH REALDD=$(command -v dd) REALDF=$(command -v df)
fi
SETSID=$(command -v setsid) || { echo "test_bootloader_install: needs setsid" >&2; exit 1; }

T=$(mktemp -d)
# BL_KEEP=1 keeps the temp folder (debugging)
[ -n "${BL_KEEP:-}" ] && echo "test_bootloader_install: keeping $T" || trap 'rm -rf "$T"' EXIT
F=$T/fix S=$T/stub
mkdir -p "$F" "$S" "$F/bl"

pass=0 fail=0
out=
check() {	# NAME CONDITION
	if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1))
	else echo "  FAIL $1"; fail=$((fail + 1)); [ -n "$out" ] && echo "$out" | sed 's/^/       | /' | tail -n 30; fi
}

# ------------------------------------------------------------ fixtures
python3 -I - "$F" "$REPO/u-boot/tools" <<'PY'
import hashlib, os, random, struct, sys, zlib
F, TOOLS = sys.argv[1], sys.argv[2]
sys.path.insert(0, TOOLS)
import ad5x_spl_image as asi
rnd = random.Random(11)
def rb(n): return bytes(rnd.getrandbits(8) for _ in range(n))
def put(n, d):
    p = os.path.join(F, n); os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "wb").write(d)
parts = [("kernel", 2048, 16384), ("rootfs", 18432, 204800), ("kernel2", 223232, 16384),
         ("rootfs2", 239616, 204800), ("ota", 444416, 2048), ("usershare", 446464, 2097152),
         ("userdata", 2543616, 12238848)]
DDR = b"W634GU6QG-11" + rb(176)
def gpt_crcs(m):	# the GPT's entries CRC, then its header CRC, as the header lays them out
    lba, n, esz = struct.unpack_from("<QII", m, 0x248)
    struct.pack_into("<I", m, 0x258, zlib.crc32(bytes(m[lba * 512:lba * 512 + n * esz])))
    hsz = struct.unpack_from("<I", m, 0x20c)[0]
    struct.pack_into("<I", m, 0x210, 0)
    struct.pack_into("<I", m, 0x210, zlib.crc32(bytes(m[0x200:0x200 + hsz])))
def ff_spl():
    s = bytearray(b"\xff" * 0x6000)
    s[0:8] = b"LPSM" + struct.pack("<I", 0x23); s[8:0x100] = bytes(0xf8)	# zeros, as on the boards
    s[0x100:0x104] = b"INGE"; s[0x104:0x108] = struct.pack("<I", 0x4600); s[0x108:0x200] = rb(248)
    s[0x800:0x4600] = rb(0x3e00)
    b = b"\0U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)\0"
    s[0x2e00:0x2e00 + len(b)] = b
    o = 34872 - 0x4400		# the DDR table where the fingerprint reads it
    s[o:o + 188] = DDR
    return bytes(s)
def first_mib(spl, length, ub, guid_seed=0, lba32=False):
    r = random.Random(100 + guid_seed)
    m = bytearray(rb(1 << 20))
    m[0:4] = b"INGE"; m[4:8] = struct.pack("<I", length); m[8:256] = asi.params_block(length)[8:]
    m[0x1fe:0x200] = b"\x55\xaa"
    m[0x200:0x4400] = bytes(0x4200)
    h = b"EFI PART" + struct.pack("<IIIIQQQQ16sQII", 0x10000, 92, 0, 0, 1,
        15269887, 34, 15269854, bytes(r.getrandbits(8) for _ in range(16)), 2, 128, 128)
    m[0x200:0x200 + len(h)] = h
    for i, (n, s, z) in enumerate(parts):
        e = bytes(r.getrandbits(8) for _ in range(32)) + struct.pack("<QQQ", s, s + z - 1, 0) + \
            n.encode("utf-16-le").ljust(72, b"\0")
        m[0x400 + i * 128:0x400 + (i + 1) * 128] = e
    if lba32:	# 8 entries at LBA 32 (0x4000-0x43FF), a copy left at LBA 2 (alexshev86's board, #68)
        struct.pack_into("<QI", m, 0x248, 32, 8)
        m[0x4000:0x4400] = m[0x400:0x800]
    gpt_crcs(m)
    m[0x4400:0xa400] = spl
    m[0xa400:0xa400 + len(ub)] = ub
    assert len(m) == 1 << 20
    return m
ffub = b"\x00\x00\x00\x10" + rb(0x2ae40)	# Flashforge's raw U-Boot (no uImage)
boot = first_mib(ff_spl(), 0x4600, ffub)
put("boot.img", bytes(boot))
other = first_mib(ff_spl(), 0x4600, ffub, guid_seed=1)	# another printer: other GPT GUIDs
put("boot-other.img", bytes(other))
odd = bytearray(boot); odd[34872 + 20] ^= 0xff	# another DDR table: another board
put("boot-odd.img", bytes(odd))
# a board with the 2025 00437 SPL (made up: no Flashforge bytes): one DDR
# table per chip by name at 0x8FA8/0x9080/0x9158/0x9230, no W634GU6QG-11,
# the same image on X2600H and X2600E boards
s437 = bytearray(ff_spl())
s437[34872 - 0x4400:34872 - 0x4400 + 188] = rb(188)
b437 = b"\0U-Boot SPL 2013.07-00437-gtest-dirty (Nov 11 2025 - 18:29:19)\0"
s437[0x2e00:0x2e00 + len(b437)] = b437.ljust(len(b"\0U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)\0"), b"\0")
for o, n in ((0x8FA8, b"X2600M-DDR2"), (0x9080, b"X2600E-DDR3"), (0x9158, b"X2600H-DDR3L"), (0x9230, b"X2600N-DDR3")):
    s437[o - 0x4400:o - 0x4400 + 216] = n.ljust(32, b"\0") + rb(184)
assert b"W634GU6QG-11" not in s437
put("boot-437.img", bytes(first_mib(bytes(s437), 0x4600, ffub)))
# the same board after a USBCloner write from block 0: its DDR type
# 0x00840084 at 0x4480, which neither SPL reads (#68)
stamped = bytearray(boot); stamped[0x4480:0x4484] = struct.pack("<I", 0x00840084)
put("boot-stamped.img", bytes(stamped))
# GPT entries at LBA 32 (0x4000-0x43FF), as on alexshev86's board
lba32 = first_mib(ff_spl(), 0x4600, ffub, lba32=True)
lba32[0x4400:0xa400] = boot[0x4400:0xa400]
put("boot-lba32.img", bytes(lba32))
# GPTs that are wrong: 9 entries at LBA 32 (into 0x4400); entries changed
# after their CRC; the header changed after its CRC
g = bytearray(lba32); struct.pack_into("<I", g, 0x250, 9); gpt_crcs(g); put("gpt-past.img", bytes(g))
g = bytearray(boot); g[0x420] ^= 1; put("gpt-ecrc.img", bytes(g))
g = bytearray(boot); g[0x230] ^= 1; put("gpt-hcrc.img", bytes(g))
# Kiln's SPL image: header (LPSM, block count, INGE params with its length),
# code with the banner and KILNCLK record, as ad5x_spl_image.spl_image makes it
code = bytearray(rb(0x3600 - 0x800))
bn = b"U-Boot SPL 2026.10 (Nov 17 2026 - 08:13:19 +0000)\0"; code[0x100:0x100 + len(bn)] = bn
code[0x200:0x208] = b"KILNCLK\0"; code[0x400:0x400 + 188] = DDR
spl = asi.spl_image(bytes(code))
assert len(spl) == 0x3600
put("bl/spl-mmc.img", spl)
usb = asi.usb_image(spl); put("spl-usb.bin", usb)
put("spl-usb2.bin", asi.usb_image(spl, asi.USB_TAG_STAGE2))
def uimage(body, name, load, os_):
    h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1700000000, len(body), load, load,
                    zlib.crc32(body), os_, 5, 2, 0, name)
    return h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:] + body
def ubody(n, date):	# a U-Boot's body with its version string, as U-Boot proper has it
    b = bytearray(rb(n)); v = b"U-Boot 2026.10 (" + date + b")\0"; b[2000:2000 + len(v)] = v
    return bytes(b)
ub = uimage(ubody(40000, b"Nov 17 2026 - 08:13:19 +0000"), b"Kiln U-Boot 2026.10 test", 0x80100000, 17)
put("bl/u-boot-emmc.img", ub)
ub2 = uimage(rb(30000), b"Kiln U-Boot 2026.10 other", 0x80100000, 17)
put("ub-other.img", ub2)
# a U-Boot with patch 0062 (its warning text in the image; issue #68)
ubg = bytearray(ubody(40000, b"Nov 17 2026 - 08:13:19 +0000"))
mk = b"GPT header written for a larger disk (last_usable_lba %llu, ...)\0"; ubg[6000:6000 + len(mk)] = mk
put("ub-gpt.img", uimage(bytes(ubg), b"Kiln U-Boot 2026.10 test", 0x80100000, 17))
final = asi.uboot_mib(asi.first_mib(bytes(boot), spl), ub)
put("final.img", final)
put("final-lba32.img", asi.uboot_mib(asi.first_mib(bytes(lba32), spl), ub))
assert asi.uboot_mib(asi.first_mib(bytes(stamped), spl), ub) == final	# the stamp goes with sector 34
# the same printer with another build's Kiln boot loader (the bench's)
benchspl = bytearray(spl); benchspl[0x900] ^= 1
put("bench.img", asi.uboot_mib(asi.first_mib(bytes(boot), bytes(benchspl)), ub2))
# an older build of Kiln's boot loader (an upgrade from it): its own SPL
# (shorter, other code, its banner) and a U-Boot longer or shorter than
# this build's
ocode = bytearray(code[:0x3400 - 0x800]); ocode[0x1000:0x1100] = rb(256)
ob = b"U-Boot SPL 2026.10 (Nov 15 2026 - 19:48:50 +0000)\0"; ocode[0x100:0x100 + len(ob)] = ob
ospl = asi.spl_image(bytes(ocode)); assert len(ospl) == 0x3400
put("old-spl-mmc.img", ospl)
olong = uimage(ubody(60000, b"Nov 15 2026 - 19:48:50 +0000"), b"Kiln U-Boot 2026.10", 0x80100000, 17)
oshort = uimage(ubody(20000, b"Nov 15 2026 - 19:48:50 +0000"), b"Kiln U-Boot 2026.10", 0x80100000, 17)
put("old-u-boot-long.img", olong)
ul = asi.uboot_mib(asi.first_mib(bytes(boot), ospl), olong); put("up-long.img", ul)
put("up-short.img", asi.uboot_mib(asi.first_mib(bytes(boot), ospl), oshort))
put("up-newspl.img", asi.uboot_mib(asi.first_mib(bytes(boot), spl), olong))	# this build's SPL, the old U-Boot
put("up-newub.img", asi.uboot_mib(asi.first_mib(bytes(boot), ospl), ub))	# the old SPL, this build's U-Boot
put("up-splonly.img", asi.first_mib(bytes(boot), ospl))			# the old SPL alone, no U-Boot
lo = bytearray(ul); lo[0xa400:0xa400 + len(oshort)] = oshort		# a shorter U-Boot over the long one, its tail left
put("up-leftover.img", bytes(lo))
# builds told apart by their dates (the screen offers only a newer one):
# whole Kiln boot loaders over boot.img with other SPL and U-Boot dates
# than the carried build's (Nov 17 2026 - 08:13:19 +0000, both)
def kbuild(sd, ud):
    c = bytearray(code); b = b"U-Boot SPL 2026.10 (" + sd + b")\0"
    assert len(b) == len(bn); c[0x100:0x100 + len(b)] = b
    return asi.uboot_mib(asi.first_mib(bytes(boot), asi.spl_image(bytes(c))),
                         uimage(ubody(40000, ud), b"Kiln U-Boot 2026.10", 0x80100000, 17))
put("dn-newer.img", kbuild(b"Nov 20 2026 - 10:00:00 +0000", b"Nov 20 2026 - 10:00:05 +0000"))
# the SPL later than the carried build, its U-Boot earlier: as new as its newer half
put("dn-mixed-newer.img", kbuild(b"Nov 20 2026 - 10:00:00 +0000", b"Nov 10 2026 - 10:00:00 +0000"))
# both halves earlier, a day apart: the carried build is newer
put("dn-mixed-older.img", kbuild(b"Nov 10 2026 - 10:00:00 +0000", b"Nov 16 2026 - 23:59:59 +0000"))
# 09:00 at +0100 is 08:00 UTC: earlier than 08:13:19 UTC, though its clock reads later
put("dn-zone.img", kbuild(b"Nov 17 2026 - 09:00:00 +0100", b"Nov 17 2026 - 09:00:00 +0100"))
# the carried build's time, other U-Boot bytes: can't tell which is newer
put("dn-same-time.img", kbuild(b"Nov 17 2026 - 08:13:19 +0000", b"Nov 17 2026 - 08:13:19 +0000"))
put("k66.uimg", uimage(rb(70000), b"Linux-6.6-ad5x", 0x80F00000, 5))
put("k66-old.uimg", uimage(rb(66000), b"Linux-6.6-ad5x", 0x80F00000, 5))
sk = uimage(rb(60000), b"Linux-5.10.186+", 0x80F00000, 5)
put("stock-kernel.uimg", sk)
put("stock-kernel-part.img", sk + bytes(8 * 1048576 - len(sk)))
put("kub-slot.uimg", uimage(rb(30000), b"Kiln U-Boot 2026.10 slot", 0x80100000, 5))
def sqfs(marker, n):
    d = bytearray(rb(n)); d[0:4] = b"hsqs"; d[40:48] = struct.pack("<Q", n - 333)
    d[100:100 + len(marker)] = marker
    return bytes(d)
put("stock-root.img", sqfs(b"STOCKROOT", 300000))
put("kiln-root.img", sqfs(b"KILNROOT", 400000))
put("recovery-root.img", sqfs(b"RECOVERYROOT", 200000))
o = bytearray(1 << 20)
o[0:11] = b"ota:kernel\n"
o[0x10000:0x10010] = b"main boot trace\n"; o[0x20000:0x20014] = b"recovery boot trace\n"
o[0x80000:0x80100] = rb(256); o[0x88000:0x88100] = rb(256)
st = b"kiln-uboot-state 1\ntries 0\n"; o[0x90000:0x90000 + len(st)] = st
put("ota.img", bytes(o))
# a network rescue record in the last sector (u-boot 0045-0046), as one
# that gave up leaves it, over: this build's first MiB, an older build's,
# the stock one
rec = b"KILN-RESCUE 1\nserver=192.168.1.10\nport=8000\nsha256=" + b"ab" * 32 + b"\ntries=3\n"
def with_rec(mib):
    m = bytearray(mib); m[2047 * 512:2047 * 512 + len(rec)] = rec; return bytes(m)
put("final-rescue.img", with_rec(final))
put("up-long-rescue.img", with_rec(ul))
put("boot-rescue.img", with_rec(boot))
# this build's U-Boot one byte into the record's sector
put("ub-toolong.img", uimage(rb((1 << 20) - 512 - 0xa400 - 63), b"Kiln U-Boot 2026.10 test", 0x80100000, 17))
PY
[ -f "$F/ota.img" ] || { echo "test_bootloader_install: fixtures failed" >&2; exit 1; }
(cd "$F/bl" && sha256sum spl-mmc.img u-boot-emmc.img > SHA256SUMS)
echo "u-boot test report" > "$F/bl/report.txt"
cd "$F" && sha256sum boot.img > boot.img.sha256 && cd - >/dev/null || exit 1
# the fingerprint as docs/own-boot-loader.md prints it: the SPL range with
# 0x4480-0x4483 (USBCloner's DDR type stamp) read as zeros, the DDR table
fp() { python3 -I -c 'import hashlib,sys; d=open(sys.argv[1],"rb").read(); print(hashlib.sha256(d[0x4400:0x4480]+bytes(4)+d[0x4484:0xa400]).hexdigest()[:16], hashlib.sha256(d[34872:34872+188]).hexdigest()[:16])' "$1"; }
ALLOW="$(fp "$F/boot.img") W634GU6QG-11; the test board"

# ------------------------------------------------------------ stubs
stub() { { echo "#!/bin/sh"; cat; } > "$S/$1"; chmod 755 "$S/$1"; }
stub id <<'EOF'
echo "${STUB_UID:-0}"
EOF
stub pidof <<'EOF'
for p in "$@"; do case " ${STUB_BUSY:-} " in *" $p "*) echo 123; exit 0 ;; esac; done
exit 1
EOF
stub ad5x-bootlog <<'EOF'
echo "$*" >> "$STUB_LOG.boot"
EOF
stub ad5x-usb <<'EOF'
echo "ad5x-usb $*" >> "$STUB_LOG.usb"
exit 0
EOF
stub devmem <<'EOF'
echo "${STUB_CPSPR:-0x00005503}"
EOF
stub unsquashfs <<'EOF'
f=; for a in "$@"; do f=$a; done
if grep -q STOCKROOT "$f"; then printf 'squashfs-root\nsquashfs-root/etc\nsquashfs-root/etc/ota_bin\nsquashfs-root/etc/ota_bin/ota_local_method.sh\n'
else printf 'squashfs-root\n'; fi
EOF
# mount [-t T] [-o O] DEV DIR: DIR becomes a link to what DEV shows (p4:
# the main OS's root, $STUB_MAIN; p6: usershare; p2: the recovery root)
stub mount <<'EOF'
dev= dir=
case " $* " in *" remount,"*) exit 0 ;; esac
for a in "$@"; do dev=$dir; dir=$a; done
[ -n "${STUB_MOUNT_FAIL:-}" ] && case "$dev" in *$STUB_MOUNT_FAIL) exit 32 ;; esac
case "$dev" in
*p6) tgt=$STUB_USERSHARE ;;
*p4) tgt=$STUB_MAIN ;;
*p2) tgt=$STUB_ROOT/view.p2; rm -rf "$tgt"; mkdir -p "$tgt/etc"; echo rec > "$tgt/etc/ad5x-release"; : > "$tgt/etc/ad5x-recovery" ;;
*) exit 32 ;;
esac
rmdir "$dir" 2>/dev/null || rm -f "$dir"
ln -s "$tgt" "$dir"
echo "mount $dev $dir" >> "$STUB_LOG.mount"
# STUB_MOUNT_TERM: a SIGTERM to the tool right after this mount
[ -n "${STUB_MOUNT_TERM:-}" ] && case "$dev" in *$STUB_MOUNT_TERM) kill -TERM $PPID ;; esac
exit 0
EOF
stub umount <<'EOF'
[ -L "$1" ] && rm -f "$1" && mkdir -p "$1"
echo "umount $1" >> "$STUB_LOG.mount"
exit 0
EOF
# dd: the real one; for writes to the fake eMMC (of= under the fake /dev)
# whose arguments contain the text:
#   STUB_DD_KILL  half of it, then SIGKILL to the process group (power cut)
#   STUB_DD_FAIL  nothing, exit 1
#   STUB_DD_CORRUPT_ONCE  write, then garble 16 bytes at its start, once
stub dd <<'EOF'
dev=0
for a in "$@"; do case "$a" in of=$STUB_ROOT/dev/*) dev=1 ;; esac; done
[ $dev = 1 ] || exec "$STUB_REALDD" "$@"
args=$(echo "$*" | sed "s#$STUB_ROOT##g")
echo "dd $args" >> "$STUB_LOG"
m() { case "$args" in *"$1"*) return 0 ;; esac; return 1; }
if [ -n "${STUB_DD_KILL:-}" ] && m "$STUB_DD_KILL"; then
	n=; for a in "$@"; do case "$a" in count=*) c=${a#count=}; a=count=$(( (c + 1) / 2 )) ;; esac; n="$n $a"; done
	case " $n " in *" count="*) ;; *) n="$n count=1" ;; esac
	"$STUB_REALDD" $n 2>/dev/null
	kill -9 0
fi
if [ -n "${STUB_DD_FAIL:-}" ] && m "$STUB_DD_FAIL"; then echo "dd: I/O error" >&2; exit 1; fi
"$STUB_REALDD" "$@" || exit
if [ -n "${STUB_DD_CORRUPT_ONCE:-}" ] && m "$STUB_DD_CORRUPT_ONCE" && [ ! -f "$STUB_LOG.once" ]; then
	: > "$STUB_LOG.once"
	o= s=0 b=512
	for a in "$@"; do case "$a" in of=*) o=${a#of=} ;; seek=*) s=${a#seek=} ;; bs=*) b=${a#bs=} ;; esac; done
	printf 'GARBLED-GARBLED!' | "$STUB_REALDD" of="$o" bs=1 seek=$((s * b)) conv=notrunc 2>/dev/null
fi
exit 0
EOF
# df: the real one, or with STUB_DF_KB that many KiB free wherever asked
stub df <<'EOF'
[ -z "${STUB_DF_KB:-}" ] && exec "$STUB_REALDF" "$@"
echo "Filesystem 1K-blocks Used Available Use% Mounted on"
echo "/dev/fake 99999999 0 $STUB_DF_KB 0% /"
EOF
ln -s "$COPY" "$S/ad5x-stock-copy"

# ------------------------------------------------------------ the fake printer
R=$T/root
export STUB_ROOT=$R STUB_LOG=$T/dd.log STUB_REALDD=$REALDD STUB_REALDF=$REALDF STUB_USERSHARE=$R/usershare STUB_MAIN=$R/mainroot
export AD5X_RECOVERY_LIB=$RLIB AD5X_LIB=$SLIB AD5X_TEST=1 AD5X_TEST_ALLOWLIST="$ALLOW"
export AD5X_SYS=$R/sys AD5X_DEV=$R/dev AD5X_CMDLINE=$R/cmdline AD5X_MOUNTS=$R/mounts AD5X_MEMINFO=$R/meminfo
export AD5X_DATA=$R/data AD5X_RUN=$R/run AD5X_ROOT=$R/rootfs AD5X_BOOTLOADER_FILES=$R/bl TMPDIR=$T/tmp
TP=$S:$TOOLS		# the tool's PATH: the stubs, then BusyBox or this system's
mkdir -p "$T/tmp"
fresh() {	# [FIRST-MIB]: a printer on the recovery OS (Flashforge's SPL), Kiln OS in slot B
	rm -rf "$R" "$STUB_LOG"*
	mkdir -p "$R/sys/devices/mmcblk0/device" "$R/sys/class/block" "$R/dev" "$R/run" "$R/rootfs/etc" \
		"$R/data/ad5x/stock" "$R/data/ad5x/install" "$R/usershare" \
		"$R/mainroot/etc/init.d" "$R/mainroot/usr/lib/ad5x/kernel66" "$R/mainroot/usr/share/ad5x/recovery"
	: > "$R/rootfs/etc/ad5x-recovery"
	echo "rid-1234567890abcdef" > "$R/rootfs/etc/ad5x-recovery-id"
	date > "$R/run/auto.done"
	local i=0 p name start size d
	for p in kernel:2048:16384 rootfs:18432:204800 kernel2:223232:16384 rootfs2:239616:204800 \
		 ota:444416:2048 usershare:446464:2097152 userdata:2543616:12238848; do
		i=$((i + 1)); IFS=: read -r name start size <<<"$p"
		d=$R/sys/devices/mmcblk0/mmcblk0p$i
		mkdir -p "$d"
		printf 'DEVNAME=mmcblk0p%d\nDEVTYPE=partition\nPARTN=%d\nPARTNAME=%s\n' $i $i "$name" > "$d/uevent"
		echo "$start" > "$d/start"; echo "$size" > "$d/size"; echo 0 > "$d/ro"
		ln -s ../../devices/mmcblk0/mmcblk0p$i "$R/sys/class/block/mmcblk0p$i"
		[ $i -le 5 ] && truncate -s $((size * 512)) "$R/dev/mmcblk0p$i"
	done
	printf 'DEVNAME=mmcblk0\nDEVTYPE=disk\n' > "$R/sys/devices/mmcblk0/uevent"; echo 0 > "$R/sys/devices/mmcblk0/ro"
	echo MMC > "$R/sys/devices/mmcblk0/device/type"; echo 58A398 > "$R/sys/devices/mmcblk0/device/name"
	echo 15269888 > "$R/sys/devices/mmcblk0/size"
	ln -s ../../devices/mmcblk0 "$R/sys/class/block/mmcblk0"
	cp "$F/${1:-boot.img}" "$R/dev/mmcblk0"
	truncate -s 2M "$R/dev/mmcblk0"
	"$STUB_REALDD" if="$F/stock-kernel.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/recovery-root.img" of="$R/dev/mmcblk0p2" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/stock-kernel.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/kiln-root.img" of="$R/dev/mmcblk0p4" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/ota.img" of="$R/dev/mmcblk0p5" conv=notrunc 2>/dev/null
	# an X2600H: 512 MiB, its upper 256 MiB a bank at 0x30000000 (as stock U-Boot and Kiln's give it)
	echo "console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p2 rootwait ro" > "$R/cmdline"
	printf 'MemTotal:         480160 kB\nMemFree:          400000 kB\n' > "$R/meminfo"
	printf '/dev/root / squashfs ro 0 0\n/dev/mmcblk0p7 /data ext4 rw 0 0\n' > "$R/mounts"
	# the stock copy the installer saved, this printer's first MiB, and its usershare copy
	cp "$F/stock-root.img" "$R/data/ad5x/stock/rootfs.squashfs"
	cp "$F/stock-kernel-part.img" "$R/data/ad5x/stock/kernel.img"
	(cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS)
	cp "$F/boot.img" "$F/boot.img.sha256" "$R/data/ad5x/stock/"
	echo "Flashforge's boot loader: U-Boot SPL 2013.07-00190-gtest-dirty" > "$R/data/ad5x/stock/boot.img.info"
	mkdir -p "$R/usershare/kiln-stock-backup"
	cp "$R/data/ad5x/stock/"* "$R/usershare/kiln-stock-backup/"
	# the main OS in slot B
	echo "Kiln OS v1.0.0-test" > "$R/mainroot/etc/ad5x-release"
	echo ': uboot' > "$R/mainroot/usr/lib/ad5x/uboot.sh"
	printf '#!/bin/sh\n\t\t\t[ -f "$UB" ] && uboot_started && uboot_booted\n' > "$R/mainroot/etc/init.d/S99ad5x-booted"
	cp "$F/k66.uimg" "$R/mainroot/usr/lib/ad5x/kernel66/xImage"
	echo "6.6.0-ad5x-test" > "$R/mainroot/usr/lib/ad5x/kernel66/release"
	cp "$R/rootfs/etc/ad5x-recovery-id" "$R/mainroot/usr/share/ad5x/recovery/rootfs.id"
	# the images this recovery OS carries
	cp -r "$F/bl" "$R/bl"
}
board() {	# FIRST-MIB: fresh, that first MiB the disk's and the saved boot.img (and its usershare copy)
	fresh "$1"
	cp "$F/$1" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256)
	cp "$R/data/ad5x/stock/boot.img" "$R/data/ad5x/stock/boot.img.sha256" "$R/usershare/kiln-stock-backup/"
}
# the recovery screen's button is opt-in for now: this file turns it on
# the opt-in file of rc6 and before; it does nothing since rc7, kept in the
# tests to show a left-over one changes nothing
offer_on() { touch "$R/data/ad5x/bootloader-offer.enable"; }
regrow() { [ -f "$R/dev/mmcblk0p5" ] && truncate -s 1048576 "$R/dev/mmcblk0p5"; }
run() { out=$(PATH=$TP "$SH" "$TOOL" "$@" 2>&1 </dev/null); rc=$?; regrow; }
runin() { local i=$1; shift; out=$(printf '%s\n' "$i" | PATH=$TP "$SH" "$TOOL" "$@" 2>&1); rc=$?; regrow; }
lsh() { PATH=$TP "$SH" -c "$@"; }	# the library under the same shell and tools
# runk: in its own process group (a power cut kills it there); after it, as
# after a power cut, /run's lock is gone
runk() { out=$(PATH=$TP "$SETSID" -w "$SH" "$TOOL" "$@" 2>&1 </dev/null); rc=$?; regrow; rm -rf "$R/run/bootloader-install.lock"; }
sha() { sha256sum < "$1" | cut -d' ' -f1; }
range() { tail -c +$(($2 + 1)) "$1" | head -c "$3"; }
flag() { head -c 11 "$R/dev/mmcblk0p5" | tr -d '\0\n'; }
zero() { [ -z "$(range "$1" "$2" "$3" | tr -d '\000' | head -c 1)" ]; }
same() { cmp -s <(range "$1" "$3" "$4") <(range "$2" "$3" "$4"); }
K66N=$(wc -c < "$F/k66.uimg")
mib_is() { cmp -s -n 1048576 "$R/dev/mmcblk0" "$1"; }
# the three lines (with Kiln's boot loader seven: its build, the one
# carried, the same?, the carried one newer?) and nothing else (bash as sh warns of a null byte in
# bl_spl_image_ok's command substitution: not the tool's own output)
only3() {
	local o k
	o=$(echo "$out" | grep -v 'warning: command substitution: ignored null byte')
	k=$(echo "$o" | sed 's/=.*//' | tr '\n' ' ')	# not cut: cut() below is a power cut
	if echo "$o" | grep -qx bootloader=kiln; then
		[ "$k" = 'bootloader bootloader_build bootloader_carries bootloader_same bootloader_carries_newer bootloader_upgrade bootloader_offer ' ]
	else
		[ "$k" = 'bootloader bootloader_upgrade bootloader_offer ' ]
	fi
}
installed() {	# NAME: the end state of an install
	check "$1: first MiB is the expected one (ad5x_spl_image.py's first-mib + uboot-mib)" "mib_is '$F/final.img'"
	check "$1: kernel2 (p3) holds Kiln's 6.6" "cmp -s -n $K66N '$F/k66.uimg' '$R/dev/mmcblk0p3'"
	check "$1: kernel (p1) holds Kiln's 6.6" "cmp -s -n $K66N '$F/k66.uimg' '$R/dev/mmcblk0p1'"
	check "$1: ota 0x80000-0x903FF zeroed, boot traces kept" "zero '$R/dev/mmcblk0p5' 524288 66560 && [ \"\$(range '$R/dev/mmcblk0p5' 65536 16)\" = 'main boot trace' ]"
	check "$1: boot flag still on slot A" "[ \"\$(flag)\" = ota:kernel ]"
	check "$1: record installed" "grep -qx state=installed '$R/data/ad5x/bootloader/state'"
	check "$1: slots unmounted" "[ ! -L '$R/run/bootloader-main' ] && [ ! -L '$R/run/bootloader-usershare' ]"
}
nothing_written() {	# NAME
	check "$1: nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/boot.img' && cmp -s '$R/dev/mmcblk0p5' '$F/ota.img' && [ ! -e '$R/data/ad5x/bootloader/state' ]"
}

echo "== lib/bootloader.sh: the first MiB as ad5x_spl_image.py makes it"
out=$(cd "$T" && lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_compose '$F/boot.img' '$F/bl/spl-mmc.img' '$F/bl/u-boot-emmc.img' '$T/c.img'" 2>&1)
check "bl_compose = first_mib + uboot_mib" "cmp -s '$T/c.img' '$F/final.img'"
out=$(lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_spl_image_ok '$F/spl-usb.bin' || echo \"no: \$BL_WHY\"" 2>&1)
check "the USB SPL image is refused for the eMMC" "echo \"\$out\" | grep -q 'USB image'"
out=$(lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_spl_image_ok '$F/spl-usb2.bin' || echo \"no: \$BL_WHY\"" 2>&1)
check "the stage-1-only USB SPL image (KILNUSB2) is refused for the eMMC" "echo \"\$out\" | grep -q 'no: this is the USB image'"
out=$(lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_uboot_image_ok '$F/k66.uimg' 999999 || echo \"no: \$BL_WHY\"" 2>&1)
check "a kernel is refused as U-Boot" "echo \"\$out\" | grep -q 'no: not a MIPS U-Boot uImage'"
out=$(AD5X_TEST= lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_allowed f7b9d763c1e83af8 61b7ee909c0baa50 && echo \"known: \$BL_BOARD\"" 2>&1)
check "the allowlist without the test hook has the tested boards" "echo \"\$out\" | grep -q 'known: W634GU6QG-11; two boards known'"
out=$(lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_fingerprint '$F/boot.img' | sed -n 2p; bl_fingerprint '$F/boot-stamped.img' | sed -n 2p; bl_fingerprint '$F/boot-stamped.img' >/dev/null; bl_allowed \$BL_FP_SPL \$BL_FP_DDR && echo allowed" 2>&1)
check "fingerprint: USBCloner's stamp at 0x4480 doesn't change it (still on the list)" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = \"spl:    \$(fp '$F/boot.img' | cut -d' ' -f1)\" ] && [ \"\$(echo \"\$out\" | sed -n 2p)\" = \"\$(echo \"\$out\" | sed -n 1p)\" ] && echo \"\$out\" | grep -qx allowed"
check "fingerprint: without the stamp the plain range's sha256 (the earlier fingerprint)" "[ \"\$(fp '$F/boot.img' | cut -d' ' -f1)\" = \"\$(range '$F/boot.img' 17408 24576 | sha256sum | cut -c1-16)\" ] && [ \"\$(range '$F/boot-stamped.img' 17408 24576 | sha256sum | cut -c1-16)\" != \"\$(fp '$F/boot.img' | cut -d' ' -f1)\" ]"
echo "== lib/bootloader.sh: the chip (bl_variant) and DDR tables by name"
mkdir -p "$T/v"
H_CMD="console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p2"
E_CMD="console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p2"
echo "$H_CMD" > "$T/v/cmd-h"; echo "$E_CMD" > "$T/v/cmd-e"
printf 'MemTotal:         480160 kB\n' > "$T/v/mem-h"; printf 'MemTotal:         226304 kB\n' > "$T/v/mem-e"
printf 'MemFree:          1000 kB\n' > "$T/v/mem-none"
variant() { AD5X_MEMINFO=$T/v/$1 AD5X_CMDLINE=$T/v/$2 lsh ". '$SLIB/bootloader.sh'; bl_variant; echo \"\$BL_VARIANT \$BL_MEM_KB\"; bl_variant_says"; }
out=$(variant mem-h cmd-h); check "bl_variant: 480160 kB and a bank at 0x30000000: H" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'H 480160' ] && echo \"\$out\" | grep -q '^X2600H (512 MiB'"
out=$(variant mem-e cmd-e); check "bl_variant: 226304 kB, no bank at 0x30000000: E" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'E 226304' ] && echo \"\$out\" | grep -q '^X2600E-class (256 MiB'"
out=$(variant mem-none cmd-h); check "bl_variant: no MemTotal: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown ' ] && echo \"\$out\" | grep -q 'MemTotal unreadable'"
out=$(variant mem-missing cmd-h); check "bl_variant: no meminfo at all: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown ' ]"
out=$(variant mem-h cmd-e); check "bl_variant: 480160 kB but no bank at 0x30000000: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown 480160' ]"
out=$(variant mem-e cmd-h); check "bl_variant: 226304 kB but a bank at 0x30000000: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown 226304' ]"
# Kiln's boot loaders say the board's RAM (ad5x.ram=, lib/memory.sh): an
# X2600H in standard memory has no bank and about 240000 kB
HS_CMD="console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p2 ad5x.uboot=1 ad5x.ram=512 ad5x.memmode=standard"
HX_CMD="console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p2 ad5x.uboot=1 ad5x.ram=512 ad5x.memmode=extended"
ES_CMD="console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p2 ad5x.uboot=1 ad5x.ram=256 ad5x.memmode=standard"
echo "$HS_CMD" > "$T/v/cmd-hs"; echo "$HX_CMD" > "$T/v/cmd-hx"; echo "$ES_CMD" > "$T/v/cmd-es"
echo "$HS_CMD ad5x.ram=256" > "$T/v/cmd-two"; echo "$ES_CMD mem=256M@0x30000000" > "$T/v/cmd-ebank"
echo "$HS_CMD" | sed 's/ad5x.ram=512/ad5x.ram=1024/' > "$T/v/cmd-odd"
printf 'MemTotal:         240500 kB\n' > "$T/v/mem-hs"; printf 'MemTotal:         486000 kB\n' > "$T/v/mem-hx"
out=$(variant mem-hs cmd-hs); check "bl_variant: ad5x.ram=512, standard memory (no bank, 240500 kB): H" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'H 240500' ] && echo \"\$out\" | grep -qx 'X2600H (512 MiB: ad5x.ram=512 from the boot loader; MemTotal 240500 kB, no RAM bank at 0x30000000: standard memory mode)'"
out=$(variant mem-hx cmd-hx); check "bl_variant: ad5x.ram=512, extended memory: H" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'H 486000' ] && echo \"\$out\" | grep -q 'MemTotal 486000 kB, a RAM bank at 0x30000000)$'"
out=$(variant mem-e cmd-es); check "bl_variant: ad5x.ram=256, 226304 kB: E" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'E 226304' ] && echo \"\$out\" | grep -q '^X2600E-class (256 MiB: ad5x.ram=256 from the boot loader'"
out=$(variant mem-h cmd-es); check "bl_variant: ad5x.ram=256 but 480160 kB: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown 480160' ] && echo \"\$out\" | grep -q ', ad5x.ram=256)$'"
out=$(variant mem-e cmd-ebank); check "bl_variant: ad5x.ram=256 but a bank at 0x30000000: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown 226304' ]"
out=$(variant mem-hs cmd-two); check "bl_variant: ad5x.ram=512 and ad5x.ram=256: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown 240500' ] && echo \"\$out\" | grep -q 'ad5x.ram=256 512)$'"
out=$(variant mem-hs cmd-odd); check "bl_variant: ad5x.ram=1024: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown 240500' ]"
out=$(variant mem-none cmd-hs); check "bl_variant: ad5x.ram=512 but no MemTotal: unknown" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'unknown ' ]"
out=$(AD5X_LIB=$T/nolib variant mem-hs cmd-hs); check "bl_variant without lib/memory.sh (an older recovery image): the rule from before (E here)" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'E 240500' ]"
out=$(AD5X_LIB=$T/nolib variant mem-h cmd-h); check "bl_variant without lib/memory.sh: H as before" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'H 480160' ]"
hexat() { od -An -v -t x1 -j "$2" -N 188 "$1" | tr -d ' \n'; }
out=$(lsh ". '$SLIB/bootloader.sh'; bl_ddr_tables '$F/boot.img'; echo; bl_ddr_table '$F/boot.img'")
check "00190: one table, W634GU6QG-11 at 34872, the same bytes as before" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'W634GU6QG-11 34872' ] && [ \"\$(echo \"\$out\" | sed -n 3p)\" = \"\$(hexat '$F/boot.img' 34872)\" ]"
out=$(lsh ". '$SLIB/bootloader.sh'; bl_ddr_tables '$F/boot-437.img' | tr '\n' ','; echo; bl_ddr_table '$F/boot-437.img' X2600E-DDR3; echo; bl_ddr_table '$F/boot-437.img'; echo end")
check "00437-like: four tables found by name where they are" "[ \"\$(echo \"\$out\" | sed -n 1p)\" = 'X2600H-DDR3L 37208,X2600E-DDR3 36992,X2600M-DDR2 36776,X2600N-DDR3 37424,' ]"
check "00437-like: bl_ddr_table by name; none called W634GU6QG-11" "[ \"\$(echo \"\$out\" | sed -n 2p)\" = \"\$(hexat '$F/boot-437.img' 36992)\" ] && [ \"\$(echo \"\$out\" | sed -n 3p)\" = end ]"
fpv() { AD5X_MEMINFO=$T/v/$1 AD5X_CMDLINE=$T/v/$2 lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_fingerprint '$3'; echo \"fp=\$BL_FP_SPL \$BL_FP_DDR\""; }
out=$(fpv mem-h cmd-h "$F/boot.img")
check "fingerprint 00190, X2600H: ddr by name = the fixed-offset hash, chip and ram lines, no tables line" "echo \"\$out\" | grep -qx \"ddr:    \$(fp '$F/boot.img' | cut -d' ' -f2) W634GU6QG-11\" && echo \"\$out\" | grep -q '^chip:   X2600H (512 MiB' && echo \"\$out\" | grep -qx 'ram:    MemTotal 480160 kB; mem=236M@0x0 mem=256M@0x30000000' && ! echo \"\$out\" | grep -q '^tables:' && [ \"\$(echo \"\$out\" | sed -n 1,7p | cut -c1-7 | tr '\n' ' ')\" = 'length: spl:    uboot:  ddr:    banner: chip:   ram:    ' ]"
out=$(fpv mem-h cmd-h "$F/boot-437.img")
h437=$(range "$F/boot-437.img" 37208 188 | sha256sum | cut -c1-16)
check "fingerprint 00437-like, X2600H: the X2600H-DDR3L table (found by name), all four listed" "echo \"\$out\" | grep -qx \"ddr:    $h437 X2600H-DDR3L\" && echo \"\$out\" | grep -qx 'tables: X2600H-DDR3L@0x9158 X2600E-DDR3@0x9080 X2600M-DDR2@0x8fa8 X2600N-DDR3@0x9230' && echo \"\$out\" | grep -q '^banner: U-Boot SPL 2013.07-00437'"
out=$(fpv mem-e cmd-e "$F/boot-437.img")
h437e=$(range "$F/boot-437.img" 36992 188 | sha256sum | cut -c1-16)
check "fingerprint 00437-like, X2600E: the X2600E-DDR3 table, chip X2600E-class" "echo \"\$out\" | grep -qx \"ddr:    $h437e X2600E-DDR3\" && echo \"\$out\" | grep -q '^chip:   X2600E-class'"
out=$(fpv mem-hs cmd-hs "$F/boot-437.img")
check "fingerprint 00437-like, X2600H in standard memory (ad5x.ram=512): still the X2600H-DDR3L table" "echo \"\$out\" | grep -qx \"ddr:    $h437 X2600H-DDR3L\" && echo \"\$out\" | grep -q '^chip:   X2600H (512 MiB: ad5x.ram=512'"
out=$(fpv mem-none cmd-h "$F/boot-437.img")
check "fingerprint 00437-like, chip unknown: no ddr table picked" "echo \"\$out\" | grep -q '^ddr:    none' && echo \"\$out\" | grep -q '^chip:   unknown' && echo \"\$out\" | grep -q '^fp=[0-9a-f]\{16\} \$'"
out=$(AD5X_TEST= AD5X_MEMINFO=$T/v/mem-h AD5X_CMDLINE=$T/v/cmd-h lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_fingerprint '$F/boot-437.img' >/dev/null; bl_allowed \$BL_FP_SPL \$BL_FP_DDR && echo allowed || echo refused")
check "00437-like board: not on the shipped allowlist" "[ \"\$out\" = refused ]"
if [ -n "${BL_REAL_DIST:-}" ] && [ -n "${BL_REAL_BOOT:-}" ] && [ -f "$BL_REAL_DIST/first-mib-uboot.img" ]; then
	lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_compose '$BL_REAL_BOOT' '$BL_REAL_DIST/spl-mmc.img' '$BL_REAL_DIST/u-boot-emmc.img' '$T/real.img'"
	check "real images: bl_compose = build.sh's first-mib-uboot.img" "cmp -s '$T/real.img' '$BL_REAL_DIST/first-mib-uboot.img'"
	out=$(AD5X_TEST= lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_spl_image_ok '$BL_REAL_DIST/spl-mmc.img' && bl_uboot_image_ok '$BL_REAL_DIST/u-boot-emmc.img' 1006592 && echo both-ok; bl_fingerprint '$BL_REAL_BOOT'; bl_allowed \$BL_FP_SPL \$BL_FP_DDR && echo allowed" 2>&1)
	check "real images pass the image checks; the real board is on the allowlist" "echo \"\$out\" | grep -qx both-ok && echo \"\$out\" | grep -q '^spl:    f7b9d763c1e83af8' && echo \"\$out\" | grep -qx allowed"
	cp "$BL_REAL_BOOT" "$T/real-stamped.img"; printf '\204\000\204\000' | "$REALDD" of="$T/real-stamped.img" bs=1 seek=17536 conv=notrunc 2>/dev/null
	out=$(AD5X_TEST= lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_fingerprint '$T/real-stamped.img'; bl_allowed \$BL_FP_SPL \$BL_FP_DDR && echo allowed" 2>&1)
	check "the real board after a USBCloner write (0x00840084 at 0x4480): still f7b9d763c1e83af8, on the allowlist" "echo \"\$out\" | grep -q '^spl:    f7b9d763c1e83af8' && echo \"\$out\" | grep -qx allowed"
else
	echo "  skip real images (BL_REAL_DIST, BL_REAL_BOOT unset)"
fi

echo "== checks and the plan"
fresh
run --check
[ -n "${BL_FIRST_ONLY:-}" ] && { echo "$out"; exit 0; }
check "dry run: exit 2" "[ $rc = 2 ]"
check "dry run: fingerprint lines as #68" "echo \"\$out\" | grep -q '^    spl:    [0-9a-f]\{16\}$' && echo \"\$out\" | grep -q '^    ddr:    [0-9a-f]\{16\} W634GU6QG-11$' && echo \"\$out\" | grep -q '^    parts:  2048 18432 223232 239616 444416 446464 2543616$' && echo \"\$out\" | grep -q '^    match:  yes'"
check "dry run: board known" "echo \"\$out\" | grep -qx 'board: known'"
check "dry run: plan, step 0 done" "echo \"\$out\" | grep -q '0. the stock first MiB saved.*: done' && echo \"\$out\" | grep -q '^  5. Kiln.s U-Boot at 0xA400 (body, then header)$'"
check "dry run: result ready to install" "echo \"\$out\" | grep -q '^result: ready to install: nothing written yet'"
nothing_written "dry run"
run --yes --dry-run
check "--dry-run wins over --yes" "[ $rc = 2 ] && [ ! -s '$STUB_LOG' ]"
run --fingerprint
check "--fingerprint: the snippet's lines" "[ $rc = 0 ] && [ \"\$(echo \"\$out\" | cut -c1-7 | tr '\n' ' ')\" = 'length: spl:    uboot:  ddr:    banner: chip:   ram:    parts:  emmc:   match:  ' ] && echo \"\$out\" | grep -qx 'length: 17920' && echo \"\$out\" | grep -qx 'emmc:   58A398 15269888'"
run --offer
check "--offer on a known board, no opt-in file needed (since rc7): offered" "echo \"\$out\" | grep -qx bootloader=flashforge && echo \"\$out\" | grep -qx bootloader_offer=yes"
offer_on; run --offer
check "--offer with the old bootloader-offer.enable left over: still offered (the file does nothing now)" "echo \"\$out\" | grep -qx bootloader=flashforge && echo \"\$out\" | grep -qx bootloader_offer=yes"
AD5X_TEST_ALLOWLIST="0000000000000000 1111111111111111 other" run --offer
check "--offer, board not on the list: not offered" "echo \"\$out\" | grep -qx bootloader_offer=no"

echo "== the install"
fresh
run --yes
check "install: exit 0" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done. Restart'"
check "install: the screen's progress lines carry their codes (recovery-ui/src/progress.c)" "[ \"\$(echo \"\$out\" | grep '^@progress ' | sed 's/^@progress [0-9]* \\[\\([a-z0-9_]*\\)\\] .*/\\1/' | tr '\\n' ' ')\" = 'checking bl_step1 bl_spl bl_step2 bl_kernel2 bl_step3 bl_kernel bl_step4 bl_step5 bl_uboot done ' ]"
check "install: progress lines stay out of the log" "! grep -q '@progress' '$R/data/ad5x/bootloader/log'"
installed "install"
check "install: the SPL's header zeroed, its body, the length, its header last" "[ \"\$(grep 'of=/dev/mmcblk0 bs=[54]' '$STUB_LOG' | sed -n '1,4p' | sed 's/ conv=.*//; s/^dd if=[^ ]*final.img/dd if=FINAL/' | tr '\n' '|')\" = 'dd if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34 count=1|dd if=FINAL of=/dev/mmcblk0 bs=512 skip=35 seek=35 count=47|dd if=FINAL of=/dev/mmcblk0 bs=4 skip=1 seek=1 count=1|dd if=FINAL of=/dev/mmcblk0 bs=512 skip=34 seek=34 count=1|' ]"
check "install: p3 before p1" "[ \"\$(grep -o 'of=/dev/mmcblk0p[13] ' '$STUB_LOG' | uniq | tr -d '\n')\" = 'of=/dev/mmcblk0p3 of=/dev/mmcblk0p1 ' ]"
for p in 1 3; do
	check "install: p$p: zeros first, the header last" "grep 'of=/dev/mmcblk0p$p ' '$STUB_LOG' | head -1 | grep -q '^dd if=/dev/zero ' && grep 'of=/dev/mmcblk0p$p ' '$STUB_LOG' | tail -1 | grep -q 'k66.img of=/dev/mmcblk0p$p bs=4096 count=1 conv'"
done
check "install: U-Boot's body before its header" "a=\$(grep -n 'seek=83 count=' '$STUB_LOG' | head -1 | cut -d: -f1); b=\$(grep -n 'seek=82 count=1 ' '$STUB_LOG' | head -1 | cut -d: -f1); [ -n \"\$a\" ] && [ \"\$a\" -lt \"\$b\" ]"
check "install: only the length, the SPL range and U-Boot's sectors written to the disk" "grep -q 'of=/dev/mmcblk0 ' '$STUB_LOG' && ! grep 'of=/dev/mmcblk0 ' '$STUB_LOG' | grep -v -e 'if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34 count=1 ' -e 'bs=512 skip=35 seek=35 count=47 ' -e 'bs=512 skip=34 seek=34 count=1 ' -e 'bs=4 skip=1 seek=1 count=1 ' -e 'bs=512 skip=83 seek=83 count=' -e 'bs=512 skip=82 seek=82 count=1 ' | grep -q ."
check "install: record names the board and the images" "grep -q '^board=[0-9a-f]\{16\} [0-9a-f]\{16\}$' '$R/data/ad5x/bootloader/state' && grep -qx \"spl=\$(sha '$F/bl/spl-mmc.img')\" '$R/data/ad5x/bootloader/state'"
check "install: boot trace lines" "grep -q 'bootloader: install started' '$STUB_LOG.boot' && grep -q 'bootloader: installed' '$STUB_LOG.boot'"
run --check
check "after: --check says already installed (exit 0)" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: already installed (this build): Kiln.s SPL and U-Boot are installed (installed)'"
offer_on; run --offer
check "after: --offer: Kiln's, not offered" "echo \"\$out\" | grep -qx bootloader=kiln && echo \"\$out\" | grep -qx bootloader_offer=no"
check "after: --offer: the screen's line, this build there (the same), no words in the dates" "only3 && echo \"\$out\" | grep -qx 'bootloader_build=Nov 17 2026 - 08:13:19 +0000' && echo \"\$out\" | grep -qx 'bootloader_carries=Nov 17 2026 - 08:13:19 +0000' && echo \"\$out\" | grep -qx bootloader_same=yes && echo \"\$out\" | grep -qx bootloader_carries_newer=no"
run --fingerprint
check "after: --fingerprint reads the saved boot.img" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^match:  yes' && echo \"\$out\" | grep -q 'of .*boot.img, the stock first MiB'"
cp "$R/data/ad5x/bootloader/state" "$T/state.installed"
echo "console=ttyS0 root=/dev/mmcblk0p2 ad5x.uboot=1 ad5x.kernel=own" > "$R/cmdline"
run --verify-start
check "verify-start by U-Boot: verified, the screen opens the result" "grep -qx state=verified '$R/data/ad5x/bootloader/state' && grep -q '^start=.*started by Kiln.s U-Boot (ad5x.uboot=1, CPSPR 0x00005503)' '$R/data/ad5x/bootloader/state' && [ \"\$(cat '$R/run/bootloader.open')\" = result ]"
run --verify-start
check "verify-start again: nothing new to show" "[ ! -e '$R/run/bootloader.open' ] && grep -qx state=verified '$R/data/ad5x/bootloader/state'"
cp "$T/state.installed" "$R/data/ad5x/bootloader/state"
echo "console=ttyS0 root=/dev/mmcblk0p2" > "$R/cmdline"
run --verify-start
check "verify-start without U-Boot: unverified" "grep -qx state=unverified '$R/data/ad5x/bootloader/state' && grep -q 'WITHOUT Kiln.s U-Boot' '$R/data/ad5x/bootloader/state'"
run --status
check "--status" "[ $rc = 0 ] && echo \"\$out\" | grep -q \"^boot loader: Kiln's SPL and U-Boot (Kiln U-Boot 2026.10 test)\" && echo \"\$out\" | grep -qx 'record: unverified'"
# the main OS notes its first start by U-Boot (S99ad5x-booted)
out=$(lsh ". '$SLIB/bootloader.sh'; bl_note_main_start; bl_note_main_start" 2>&1)
check "bl_note_main_start: once" "[ \$(grep -c '^main_start=' '$R/data/ad5x/bootloader/state') = 1 ]"
rm -rf "$R/data/ad5x/bootloader"
out=$(lsh ". '$SLIB/bootloader.sh'; bl_note_main_start" 2>&1)
check "bl_note_main_start: nothing without a record" "[ ! -e '$R/data/ad5x/bootloader/state' ]"
# Return to Flashforge firmware afterwards: it finds this boot.img
fresh final.img
"$STUB_REALDD" if="$F/k66.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null
out=$(PATH=$TP "$SH" "$RS_TOOL" --check 2>&1 </dev/null); rc=$?; regrow
check "Return to Flashforge after an install: Flashforge's SPL offered from boot.img" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
mkdir -p "$R/data/ad5x/bootloader"; echo state=verified > "$R/data/ad5x/bootloader/state"
out=$(PATH=$TP "$SH" "$RS_TOOL" --yes --flashforge-spl 2>&1 </dev/null); rc=$?; regrow
check "Return to Flashforge with its SPL: done, the first MiB is boot.img again" "[ $rc = 0 ] && mib_is '$F/boot.img'"
check "  and the install record says removed" "grep -qx state=removed '$R/data/ad5x/bootloader/state'"
run --offer
check "  and --offer sees Flashforge's boot loader again" "echo \"\$out\" | grep -qx bootloader=flashforge"

echo "== a fresh install is no stopped one; this build there already is no refusal (rc6)"
# U-Boot's area in ota (step 4's sectors) blank, as Flashforge's factory reset leaves it
blank_ota() { "$STUB_REALDD" if=/dev/zero of="$R/dev/mmcblk0p5" bs=512 seek=1024 count=130 conv=notrunc 2>/dev/null; }
# before the owner's install: boot.img saved earlier, its usershare copy,
# the ota area blank, no install record: steps 0 and 4 look done
fresh; blank_ota; run --check
check "boot.img saved, ota blank, no record: steps 0 and 4 done, but ready to install (not to go on)" "[ $rc = 2 ] && echo \"\$out\" | grep -q '0. the stock first MiB saved.*: done' && echo \"\$out\" | grep -q 'in ota cleared: done' && echo \"\$out\" | grep -q '^result: ready to install: nothing written yet' && ! echo \"\$out\" | grep -q 'ready to go on' && ! echo \"\$out\" | grep -q 'stopped'"
check "  no record written by the check" "[ ! -e '$R/data/ad5x/bootloader/state' ]"
run --offer
check "  --offer: offered as a fresh install, no opt-in file needed" "echo \"\$out\" | grep -qx bootloader=flashforge && echo \"\$out\" | grep -qx bootloader_offer=yes"
run --verify-start
check "  --verify-start: no page to open (no resume)" "[ ! -e '$R/run/bootloader.open' ]"
offer_on; run --offer
check "  with the old bootloader-offer.enable left over: the same" "echo \"\$out\" | grep -qx bootloader_offer=yes"
run --yes
check "  --yes installs it" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done. Restart'"
installed "fresh install over a blank ota"
# a real partial install with the record lost (a wiped /data): Kiln's SPL
# on the disk is the evidence, it goes on as before
fresh; run --yes --stop-after 1; rm -f "$R/data/ad5x/bootloader/state"; run --check
check "stopped after Kiln's SPL, the record lost: ready to go on (Kiln's SPL is there)" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready to go on: an earlier install stopped'"
run --yes
check "  --yes finishes it" "[ $rc = 0 ]"
installed "stopped after Kiln's SPL, the record lost"
# a stop after step 4 (the slots and ota done, the SPL range not even
# written: Flashforge's SPL still there): the record says started
fresh; run --yes --stop-after 4; run --check
check "stopped after step 4 (record started, Flashforge's SPL still there): ready to go on" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready to go on: an earlier install stopped'"
# already installed and verified, this build: the first start after the
# install, the start-up actions still running (no auto.done)
fresh; run --yes
# as Kiln's U-Boot starts it (its RAM size, the bank at 0x30000000)
echo "console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p2 rootwait ro ad5x.uboot=1 ad5x.ram=512 ad5x.memmode=extended" > "$R/cmdline"
run --verify-start
rm -f "$R/run/auto.done" "$STUB_LOG"
run --check
check "verified, this build, start-up actions running: already installed (this build), exit 0, not refused" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'FAIL  busy: start-up-actions' && echo \"\$out\" | grep -q '^result: already installed (this build): Kiln.s SPL and U-Boot are installed (verified), the ones this recovery OS carries (built Nov 17 2026 - 08:13:19 +0000) byte for byte: nothing to do' && ! echo \"\$out\" | grep -q '^result: refused'"
check "  record still verified, the page's request kept, nothing written" "grep -qx state=verified '$R/data/ad5x/bootloader/state' && [ \"\$(cat '$R/run/bootloader.open')\" = result ] && [ ! -s '$STUB_LOG' ] && mib_is '$F/final.img'"
date > "$R/run/auto.done"; run --check
check "  after auto.done: already installed (this build), no check failed" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: already installed (this build)' && ! echo \"\$out\" | grep -q 'FAIL'"
run --check --upgrade
check "  --check --upgrade: already installed (this build)" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: already installed (this build)'"
STUB_BUSY=ad5x-backup run --yes
check "  --yes with another job running: already installed, nothing written" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'FAIL  busy: ad5x-backup' && echo \"\$out\" | grep -q '^result: already installed (this build)' && [ ! -s '$STUB_LOG' ]"
echo state=unverified > "$T/st"; grep -v '^state=' "$R/data/ad5x/bootloader/state" >> "$T/st"; cp "$T/st" "$R/data/ad5x/bootloader/state"
rm -f "$R/run/auto.done"; run --check
check "unverified, this build, start-up actions running: already installed (unverified), exit 0" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: already installed (this build): Kiln.s SPL and U-Boot are installed (unverified)'"
# but a real install to do while busy: still refused
fresh; rm -f "$R/run/auto.done"; run --check
check "Flashforge's boot loader, start-up actions running: refused (busy)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  busy: start-up-actions' && echo \"\$out\" | grep -q '^result: refused'"
mkdir -p "$R/data/ad5x/recovery"; : > "$R/data/ad5x/recovery/noauto"; run --check
check "  with noauto (start-up actions skipped): not busy, ready to install" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready to install'"

echo "== boards restored over USB (#68): GPT entries at LBA 32, USBCloner's stamp at 0x4480"
board boot-lba32.img; run --check
check "GPT entries at LBA 32: accepted, board known" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'ok    first MiB: boot ROM block, GPT entries at LBA 32 end at 0x4400' && echo \"\$out\" | grep -qx 'board: known'"
run --yes
check "GPT entries at LBA 32: installed, the GPT untouched" "[ $rc = 0 ] && mib_is '$F/final-lba32.img' && same '$R/dev/mmcblk0' '$F/boot-lba32.img' 512 16896"
board boot-stamped.img; run --yes
check "stamped at 0x4480 (boot.img saved after the USB restore): board known, installed" "[ $rc = 0 ] && echo \"\$out\" | grep -qx 'board: known' && mib_is '$F/final.img'"
run --offer
check "  --offer then: Kiln's" "echo \"\$out\" | grep -qx bootloader=kiln"
fresh boot-stamped.img; offer_on; run --offer
check "stamped disk, boot.img saved before the USB restore: offered" "echo \"\$out\" | grep -qx bootloader_offer=yes"
run --check
check "  --check: boot.img is the disk's but the stamp; ready" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'ok    stock first MiB saved .*: the disk.s byte for byte but 0x4480-0x4483, USBCloner.s DDR type' && echo \"\$out\" | grep -q 'first MiB now: 0-0xA3FF stock'"
run --yes; installed "stamped disk, older boot.img"
fresh boot-stamped.img; printf 'X' | "$STUB_REALDD" of="$R/dev/mmcblk0" bs=1 seek=17540 conv=notrunc 2>/dev/null; run --yes
check "stamped disk with one more byte changed in the header: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'differs from the disk.s first MiB'"

echo "== the stock first MiB saved first"
fresh; rm -f "$R/data/ad5x/stock/boot.img"*; rm -rf "$R/usershare/kiln-stock-backup"
run --check
check "check: boot.img and usershare copy to be made" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'step 0 saves it from the disk' && echo \"\$out\" | grep -q 'step 0 makes it (ad5x-stock-copy usershare; room OK' && [ ! -e '$R/data/ad5x/stock/boot.img' ]"
export STUB_DF_KB=1000; run --check; unset STUB_DF_KB
check "  usershare without room for the copy: refused in the check, nothing written" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"FAIL  its copy on usershare: not there yet, and step 0 can't make it: .* has 1000 KiB free, the copy needs [0-9]* KiB and 65536 KiB stay free for stock\" && [ ! -e '$R/usershare/kiln-stock-backup' ] && [ ! -e '$R/data/ad5x/stock/boot.img' ]"
nothing_written "no room on usershare"
run --yes
check "install: step 0 on the screen with its code" "echo \"\$out\" | grep -qx '@progress 10 \\[bl_step0\\] Step 0: the stock first MiB saved (/data, usershare)'"
check "install: boot.img saved, checks, .info" "[ $rc = 0 ] && cmp -s '$R/data/ad5x/stock/boot.img' '$F/boot.img' && (cd '$R/data/ad5x/stock' && sha256sum -c boot.img.sha256 >/dev/null) && grep -q \"^Flashforge's boot loader: U-Boot SPL 2013.07\" '$R/data/ad5x/stock/boot.img.info'"
check "install: usershare copy with boot.img" "cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img' && (cd '$R/usershare/kiln-stock-backup' && sha256sum -c SHA256SUMS >/dev/null)"
installed "install after saving"

echo "== the board gate and the override"
fresh; AD5X_TEST_ALLOWLIST="0000000000000000 1111111111111111 other" run --yes
check "board not on the list: refused, asks for #68" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  board: not on the allowlist' && echo \"\$out\" | grep -q 'issues/68' && echo \"\$out\" | grep -q '^    match:  no, please post this'"
nothing_written "not on the list"
fresh; cp "$F/boot-odd.img" "$R/dev/mmcblk0"; truncate -s 2M "$R/dev/mmcblk0"; cp "$F/boot-odd.img" "$R/data/ad5x/stock/boot.img"
(cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); cp "$R/data/ad5x/stock/boot.img" "$R/usershare/kiln-stock-backup/"
run --yes
check "another DDR table: not on the list" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'board: not on the allowlist'"
AD5X_TEST_TTY=1 runin "I accept the risk" --yes --unsupported-board
check "override, wrong phrase: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'confirmation didn.t match' && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot-odd.img'"
runin "I accept the risk of an unsupported board" --yes --unsupported-board
check "override without a terminal: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'needs a terminal' && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot-odd.img'"
AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --check --unsupported-board
check "override with --check: no question, ready" "[ $rc = 2 ] && ! echo \"\$out\" | grep -q 'type exactly' && echo \"\$out\" | grep -qx 'board: unknown (override)'"
AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --yes --unsupported-board
check "override, the phrase typed: installed" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'NOT one Kiln.s SPL is known to fit' && grep -q 'not on the allowlist: --unsupported-board' '$R/data/ad5x/bootloader/state'"
fresh; AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --yes --unsupported-board
check "override on a known board: no question" "[ $rc = 0 ] && ! echo \"\$out\" | grep -q 'type exactly'"

echo "== the chip: an X2600H; an X2600E only with --unsupported-board; unknown never"
x2600e() { echo "console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p2 rootwait ro" > "$R/cmdline"; printf 'MemTotal:         226304 kB\n' > "$R/meminfo"; }
fresh; run --check
check "00190 X2600H: the chip ok, ready as before" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^  ok    chip: X2600H (512 MiB: MemTotal 480160 kB' && echo \"\$out\" | grep -qx 'board: known'"
fresh; echo "$HS_CMD" | sed 's/ ad5x.uboot=1//' > "$R/cmdline"; printf 'MemTotal:         240500 kB\n' > "$R/meminfo"; run --check
check "X2600H in standard memory (ad5x.ram=512, no bank): the chip ok, ready" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^  ok    chip: X2600H (512 MiB: ad5x.ram=512 from the boot loader; MemTotal 240500 kB' && echo \"\$out\" | grep -qx 'board: known'"
fresh; x2600e; run --yes
check "X2600E with a board on the allowlist, no override: refused, names the override" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  chip: X2600E-class (256 MiB: MemTotal 226304 kB, no RAM bank at 0x30000000): Kiln.s SPL has run from eMMC on one X2600E only so far; only with --unsupported-board'"
nothing_written "X2600E, known board, no override"
fresh; x2600e; AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --check --unsupported-board
check "X2600E, --unsupported-board --check: the chip a note, ready" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'chip: X2600E-class.*going on only because of --unsupported-board' && ! echo \"\$out\" | grep -q 'FAIL  chip'"
fresh; x2600e; AD5X_TEST_TTY=1 runin "I accept the risk" --yes --unsupported-board
check "X2600E, --unsupported-board, wrong phrase: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'confirmation didn.t match'"
nothing_written "X2600E, wrong phrase"
fresh; x2600e; AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --yes --unsupported-board
check "X2600E, --unsupported-board and the phrase: installed, the chip in the record" "[ $rc = 0 ] && mib_is '$F/final.img' && grep -qx 'chip=E, MemTotal 226304 kB' '$R/data/ad5x/bootloader/state'"
board boot-437.img; x2600e; AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --check --unsupported-board
check "X2600E with the 00437 SPL, --unsupported-board: ready, its X2600E-DDR3 table in the fingerprint" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'going on only because of --unsupported-board' && echo \"\$out\" | grep -q '^    ddr:    [0-9a-f]\{16\} X2600E-DDR3$' && echo \"\$out\" | grep -q '^    tables: X2600H-DDR3L@0x9158 X2600E-DDR3@0x9080'"
fresh; x2600e; offer_on; run --offer
check "X2600E: --offer, not offered" "echo \"\$out\" | grep -qx bootloader=flashforge && echo \"\$out\" | grep -qx bootloader_offer=no"
run --fingerprint
check "X2600E: --fingerprint names the chip" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^chip:   X2600E-class' && echo \"\$out\" | grep -qx 'ram:    MemTotal 226304 kB; mem=236M@0x0'"
run --status
check "X2600E: --status names the chip" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^chip: X2600E-class'"
fresh; rm "$R/meminfo"; AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --yes --unsupported-board
check "chip unknown (no MemTotal), --unsupported-board: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"FAIL  chip: unknown (MemTotal unreadable, mem= banks 'mem=236M@0x0 mem=256M@0x30000000'): can.t tell an X2600H from an X2600E\""
nothing_written "chip unknown"
fresh; printf 'MemTotal:         480160 kB\n' > "$R/meminfo"; echo "console=ttyS0,115200n8 root=/dev/mmcblk0p2 rootwait ro" > "$R/cmdline"; run --yes
check "chip unknown (512 MiB but no bank at 0x30000000): refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  chip: unknown (MemTotal 480160 kB'"
nothing_written "no bank"
offer_on; run --offer
check "chip unknown: not offered" "echo \"\$out\" | grep -qx bootloader_offer=no"
board boot-437.img; run --check
check "00437 SPL on an X2600H: not on the allowlist (its X2600H-DDR3L table in the fingerprint)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  board: not on the allowlist' && echo \"\$out\" | grep -q '^    ddr:    [0-9a-f]\{16\} X2600H-DDR3L$' && echo \"\$out\" | grep -q '^  ok    chip: X2600H'"
fresh; run --yes
check "00190 X2600H: installed as before, the chip in the record" "[ $rc = 0 ] && mib_is '$F/final.img' && grep -qx 'chip=H, MemTotal 480160 kB' '$R/data/ad5x/bootloader/state'"

echo "== refusals (nothing written)"
fresh; STUB_UID=1000 run --yes
check "not root" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  not root'"; nothing_written "not root"
fresh; rm "$R/rootfs/etc/ad5x-recovery"; run --yes
check "not the recovery OS" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'not the recovery OS'"; nothing_written "main OS"
fresh; sed -i 's/mmcblk0p2/mmcblk0p4/' "$R/cmdline"; run --yes
check "slot B" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'not the recovery OS in slot A'"
fresh; STUB_BUSY=ad5x-swu-apply run --yes
check "an update running" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'busy: ad5x-swu-apply'"; nothing_written "busy"
fresh; rm "$R/run/auto.done"; run --yes
check "start-up actions running" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'start-up-actions'"
fresh; mkdir -p "$R/data/ad5x/return-stock"; echo state=started > "$R/data/ad5x/return-stock/state"; run --yes
check "Return to Flashforge unfinished" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'Return to Flashforge firmware is unfinished'"
fresh; echo SD > "$R/sys/devices/mmcblk0/device/type"; run --yes
check "SD-NAND (device type SD)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'is SD-NAND'"; nothing_written "SD-NAND"
fresh; echo "console=ttyS0 root=/dev/mmcblk0p2 dev_type=SDNAND" > "$R/cmdline"; run --yes
check "SD-NAND (dev_type=SDNAND)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'is SD-NAND'"
offer_on; run --offer
check "SD-NAND: not offered" "echo \"\$out\" | grep -qx bootloader_offer=no"
fresh; echo 1 > "$R/sys/devices/mmcblk0/ro"; run --yes
check "disk read-only" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'read-only: mmcblk0'"
fresh; echo "$R/dev/mmcblk0p3 /mnt vfat rw 0 0" >> "$R/mounts"; run --yes
check "kernel2 mounted" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'mounted: mmcblk0p3'"
fresh; echo 223240 > "$R/sys/devices/mmcblk0/mmcblk0p3/start"; run --yes
check "kernel2 moved" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'kernel2 is at 223240'"; nothing_written "moved"
for g in gpt-past:"GPT: 9 entries at LBA 32 end at 0x4480, past 0x4400 (the SPL)" gpt-ecrc:"the CRC of its 128 entries at LBA 2 isn.t the header.s" \
         gpt-hcrc:"GPT header: its CRC is wrong"; do
	board "${g%%:*}.img"; run --yes
	check "GPT ${g%%:*}: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q '${g#*:}: refused (the SPL range must stay clear of the GPT)'"
	check "  and nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/${g%%:*}.img'"
done
# a GPT header written for a larger eMMC (#29, #68): the default first MiB
# (last usable LBA 15269854, alternate 15269887) on a 14942208-sector chip;
# Kiln's U-Boot would find no partitions there
fresh; echo 14942208 > "$R/sys/devices/mmcblk0/size"; run --yes
check "GPT header past the end, a U-Boot without patch 0062: refused, says why" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  eMMC GPT header written for a larger disk (last usable LBA 15269854, alternate LBA 15269887, eMMC 14942208 sectors): this U-Boot would find no partitions on it' && echo \"\$out\" | grep -q '^result: refused'"; nothing_written "GPT past the end"
fresh; echo 14942208 > "$R/sys/devices/mmcblk0/size"; cp "$F/ub-gpt.img" "$R/bl/u-boot-emmc.img"; (cd "$R/bl" && sha256sum spl-mmc.img u-boot-emmc.img > SHA256SUMS); run --check
check "GPT header past the end, U-Boot with patch 0062: a note, not a failure" "echo \"\$out\" | grep -q 'note  eMMC GPT header written for a larger disk (last usable LBA 15269854, alternate LBA 15269887, eMMC 14942208 sectors): Kiln.s U-Boot reads it' && ! echo \"\$out\" | grep -q 'FAIL.*larger disk' && ! echo \"\$out\" | grep -q '^result: refused'"
fresh; echo 15269855 > "$R/sys/devices/mmcblk0/size"; run --check
check "last usable LBA the disk's last sector: no GPT line" "! echo \"\$out\" | grep -q 'written for a larger disk'"
fresh; cp "$F/boot-other.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); run --yes
check "boot.img of another printer" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'differs from the disk.s first MiB'"; nothing_written "other boot.img"
fresh; echo x >> "$R/data/ad5x/stock/boot.img"; run --check
check "boot.img damaged: saved again from the disk (Flashforge's SPL there)" "[ $rc = 2 ] && echo \"\$out\" | grep -q '1048578 bytes, not 1 MiB: saved again'"
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img" "$R/usershare/kiln-stock-backup/boot.img"; run --yes
check "Kiln's SPL on the disk and no boot.img (none on usershare either): refused (no way back)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no way back to Flashforge.s boot loader'"
# a wiped /data: boot.img only in usershare's kiln-stock-backup/ (or on a stick)
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; run --check
check "Kiln's SPL on the disk, boot.img only on usershare: an upgrade, ready, boot.img to be put back" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"its copy in usershare's kiln-stock-backup/ is the disk's outside Kiln's ranges: step 0 puts it back\" && echo \"\$out\" | grep -q '^result: ready: an upgrade' && [ ! -e '$R/data/ad5x/stock/boot.img' ] && [ ! -L '$R/run/bootloader-usershare' ]"
check "  and nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/bench.img'"
run --yes
check "  --yes: upgraded, boot.img back in /data/ad5x/stock (checks, .info names Flashforge's SPL)" "[ $rc = 0 ] && echo \"\$out\" | grep -q \"/data/ad5x/stock/boot.img <- its copy in usershare's kiln-stock-backup/\" && cmp -s '$R/data/ad5x/stock/boot.img' '$F/boot.img' && (cd '$R/data/ad5x/stock' && sha256sum -c boot.img.sha256 >/dev/null) && grep -q \"^Flashforge's boot loader: U-Boot SPL 2013.07\" '$R/data/ad5x/stock/boot.img.info' && mib_is '$F/final.img'"
check "  --yes: an upgrade's steps 1, 4 and 5 have their own screen codes" "echo \"\$out\" | grep -q '^@progress [0-9]* \\[bl_step1_up\\] Step 1: this build' && echo \"\$out\" | grep -q '^@progress [0-9]* \\[bl_step5_up\\] Step 5: this build' && ! echo \"\$out\" | grep -q '^@progress [0-9]* \\[bl_step[15]\\] '"
check "  usershare's copy unchanged" "cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img'"
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; rm -rf "$R/usershare/kiln-stock-backup"
mkdir -p "$R/run/usb/sda1/kiln-stock-backup"; echo "/dev/sda1 $R/run/usb/sda1 vfat rw 0 0" >> "$R/mounts"
cp "$F/boot.img" "$F/boot.img.sha256" "$R/run/usb/sda1/kiln-stock-backup/"
echo "Flashforge's boot loader: U-Boot SPL 2013.07-00190-gtest-dirty" > "$R/run/usb/sda1/kiln-stock-backup/boot.img.info"
run --check
check "Kiln's SPL on the disk, boot.img only on a USB stick: found there, ready" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"its copy in the USB stick's kiln-stock-backup/ (sda1) is the disk's outside Kiln's ranges\" && echo \"\$out\" | grep -q 'step 0 makes it (ad5x-stock-copy usershare; room OK'"
run --yes
check "  --yes: upgraded, boot.img back in /data/ad5x/stock and on usershare (ad5x-stock-copy)" "[ $rc = 0 ] && cmp -s '$R/data/ad5x/stock/boot.img' '$F/boot.img' && cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img' && (cd '$R/usershare/kiln-stock-backup' && sha256sum -c boot.img.sha256 >/dev/null && sha256sum -c SHA256SUMS >/dev/null) && mib_is '$F/final.img'"
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; cp "$F/boot-other.img" "$R/usershare/kiln-stock-backup/boot.img"
(cd "$R/usershare/kiln-stock-backup" && sha256sum boot.img > boot.img.sha256); run --check
check "Kiln's SPL on the disk, usershare's boot.img another printer's: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"its copy in usershare's kiln-stock-backup/ differs from the disk outside Kiln's ranges\""
check "  and nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/bench.img' && [ ! -e '$R/data/ad5x/stock/boot.img' ]"
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; echo x >> "$R/usershare/kiln-stock-backup/boot.img"; run --check
check "Kiln's SPL on the disk, usershare's boot.img damaged: not taken, refused (no way back)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no way back to Flashforge.s boot loader'"
fresh bench.img; run --check
check "another build's Kiln boot loader (the bench's), whole over boot.img: an upgrade, ready" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready: an upgrade' && echo \"\$out\" | grep -qx 'upgrade: Kiln boot loader SPL built ?, U-Boot built ? -> built Nov 17 2026 - 08:13:19 +0000'"
check "  and nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/bench.img'"
offer_on; run --offer
check "another build's Kiln boot loader: an upgrade, not the install button" "echo \"\$out\" | grep -qx bootloader=kiln && echo \"\$out\" | grep -qx bootloader_upgrade=yes && echo \"\$out\" | grep -qx bootloader_offer=no"

echo "== --offer and --fingerprint after a wiped /data (boot.img only on usershare or a stick)"
# every mount the tool made is gone again, no mount folder left in /run
unmounted() {
	local m u
	m=$(cat "$STUB_LOG.mount" 2>/dev/null | grep -c '^mount ') u=$(cat "$STUB_LOG.mount" 2>/dev/null | grep -c '^umount ')
	[ "$m" = "$u" ] && [ -z "$(find "$R/run" -maxdepth 1 -name 'bootloader-*' 2>/dev/null)" ]
}
us_mounted() { grep -q 'mmcblk0p6 ' "$STUB_LOG.mount" 2>/dev/null; }
ro_kept() {	# NAME FIRST-MIB: nothing written: the disk, ota, /data's stock folder and records
	check "$1: nothing written, nothing left mounted" "[ ! -s '$STUB_LOG' ] && mib_is '$F/$2' && cmp -s '$R/dev/mmcblk0p5' '$F/ota.img' && [ ! -e '$R/data/ad5x/stock/boot.img' ] && [ ! -e '$R/data/ad5x/bootloader' ] && unmounted"
}
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; run --offer
check "Kiln's boot loader of another build, /data wiped, boot.img on usershare: upgrade=yes" "[ $rc = 0 ] && only3 && echo \"\$out\" | grep -qx bootloader=kiln && echo \"\$out\" | grep -qx bootloader_upgrade=yes && echo \"\$out\" | grep -qx bootloader_offer=no"
check "  usershare mounted for it (read-only, at a folder of its own)" "grep -q 'mmcblk0p6 $R/run/bootloader-usershare\.[0-9]' '$STUB_LOG.mount' && [ ! -s '$STUB_LOG.usb' ]"
ro_kept "  --offer" bench.img
offer_on; run --offer
check "  with bootloader-offer.enable too: the upgrade, not the install button" "echo \"\$out\" | grep -qx bootloader_upgrade=yes && echo \"\$out\" | grep -qx bootloader_offer=no"
rm -f "$R/data/ad5x/bootloader-offer.enable"
run --fingerprint
check "--fingerprint, /data wiped: reads usershare's boot.img (on the allowlist)" "[ $rc = 0 ] && echo \"\$out\" | grep -qx \"spl:    \$(fp '$F/boot.img' | cut -d' ' -f1)\" && echo \"\$out\" | grep -q '^match:  yes' && echo \"\$out\" | grep -qx \"(of boot.img in usershare's kiln-stock-backup/, the stock first MiB saved before Kiln's boot loader)\""
ro_kept "  --fingerprint" bench.img
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; rm -rf "$R/usershare/kiln-stock-backup"; run --offer
check "Kiln's boot loader of another build, /data wiped, no copy anywhere: upgrade=no, no error" "[ $rc = 0 ] && only3 && echo \"\$out\" | grep -qx bootloader=kiln && echo \"\$out\" | grep -qx bootloader_upgrade=no && echo \"\$out\" | grep -qx bootloader_offer=no"
check "  no USB stick mounted for it (ad5x-usb not run)" "[ ! -s '$STUB_LOG.usb' ]"
ro_kept "  no copy" bench.img
run --fingerprint
check "--fingerprint, /data wiped, no copy anywhere: exit 1, says where it looked" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no saved boot.img to read instead (/data/ad5x/stock, usershare.s or a USB stick.s kiln-stock-backup/)' && unmounted"
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; echo "0000000000000000000000000000000000000000000000000000000000000000  boot.img" > "$R/usershare/kiln-stock-backup/boot.img.sha256"
run --offer
check "usershare's boot.img with a wrong sha256: not used, upgrade=no" "[ $rc = 0 ] && only3 && echo \"\$out\" | grep -qx bootloader_upgrade=no"
run --fingerprint
check "  --fingerprint: not used either (exit 1)" "[ $rc = 1 ] && ! echo \"\$out\" | grep -q '^spl:'"
ro_kept "  wrong sha256" bench.img
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; cp "$F/boot-other.img" "$R/usershare/kiln-stock-backup/boot.img"
(cd "$R/usershare/kiln-stock-backup" && sha256sum boot.img > boot.img.sha256); run --offer
check "usershare's boot.img another printer's (checks, other GPT): upgrade=no" "[ $rc = 0 ] && echo \"\$out\" | grep -qx bootloader_upgrade=no"
run --fingerprint
check "  --fingerprint: not read as this printer's (exit 1)" "[ $rc = 1 ] && ! echo \"\$out\" | grep -q '^spl:'"
ro_kept "  another printer's" bench.img
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; rm -rf "$R/usershare/kiln-stock-backup"
mkdir -p "$R/run/usb/sda1/kiln-stock-backup"; echo "/dev/sda1 $R/run/usb/sda1 vfat rw 0 0" >> "$R/mounts"
cp "$F/boot.img" "$F/boot.img.sha256" "$R/run/usb/sda1/kiln-stock-backup/"
echo "Flashforge's boot loader: U-Boot SPL 2013.07-00190-gtest-dirty" > "$R/run/usb/sda1/kiln-stock-backup/boot.img.info"
run --offer
check "/data wiped, boot.img only on a USB stick mounted already: upgrade=yes" "[ $rc = 0 ] && only3 && echo \"\$out\" | grep -qx bootloader_upgrade=yes && [ ! -s '$STUB_LOG.usb' ]"
run --fingerprint
check "  --fingerprint reads the stick's" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^match:  yes' && echo \"\$out\" | grep -q \"^(of boot.img in the USB stick's kiln-stock-backup/ (sda1), \""
ro_kept "  a stick's" bench.img
check "  the stick's copy unchanged" "cmp -s '$R/run/usb/sda1/kiln-stock-backup/boot.img' '$F/boot.img'"
fresh bench.img; run --offer
check "/data's boot.img there: usershare not mounted" "echo \"\$out\" | grep -qx bootloader_upgrade=yes && ! us_mounted"
fresh final.img; rm -f "$R/data/ad5x/stock/boot.img"*; run --offer
check "this build's boot loader already, /data wiped: upgrade=no, usershare not mounted (nothing to look up)" "[ $rc = 0 ] && only3 && echo \"\$out\" | grep -qx bootloader_upgrade=no && ! us_mounted"
fresh; rm -f "$R/data/ad5x/stock/boot.img"*; offer_on; run --offer
check "Flashforge's boot loader, /data's boot.img gone: offered from the disk, usershare not mounted" "echo \"\$out\" | grep -qx bootloader=flashforge && echo \"\$out\" | grep -qx bootloader_offer=yes && ! us_mounted"
fresh up-long-rescue.img; rm -f "$R/data/ad5x/stock/boot.img"*; run --offer
check "older build over a network rescue record, /data wiped: upgrade=yes (the record's sector from usershare's copy)" "echo \"\$out\" | grep -qx bootloader_upgrade=yes"
ro_kept "  rescue record" up-long-rescue.img
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; STUB_MOUNT_TERM=p6 run --offer
check "--offer stopped (SIGTERM) while usershare is mounted: unmounted on the way out" "[ $rc != 0 ] && us_mounted && unmounted"
fresh bench.img; rm -f "$R/data/ad5x/stock/boot.img"*; STUB_MOUNT_TERM=p6 run --fingerprint
check "--fingerprint stopped (SIGTERM) while usershare is mounted: unmounted on the way out" "[ $rc != 0 ] && us_mounted && unmounted"
# an install stopped part-way, then /data/ad5x/stock lost (the record kept)
fresh; STUB_DD_KILL="seek=83 count=" runk --yes; rm -f "$R/data/ad5x/stock/boot.img"*
rm -f "$STUB_LOG.mount"; run --offer
check "install cut in U-Boot, /data's boot.img gone, usershare's there: still offered" "[ \"\$(lsh \". '$SLIB/bootloader.sh'; bl_stval state\")\" = started ] && echo \"\$out\" | grep -qx bootloader=kiln-spl && echo \"\$out\" | grep -qx bootloader_offer=yes && us_mounted && unmounted"
rm -rf "$R/usershare/kiln-stock-backup"; run --offer
check "  and with no copy anywhere: not offered (no stock bytes to fall back to)" "echo \"\$out\" | grep -qx bootloader=kiln-spl && echo \"\$out\" | grep -qx bootloader_offer=no"
fresh; rm -rf "$R/usershare/kiln-stock-backup" "$R/data/ad5x/stock/kernel.img"; run --yes
check "no usershare copy and none can be made" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no copy of the stock files on usershare'"; nothing_written "no usershare"
fresh; rm "$R/bl/u-boot-emmc.img"; run --yes
check "no U-Boot image" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'carries no boot loader images'"
offer_on; run --offer
check "no images: not offered" "echo \"\$out\" | grep -qx bootloader_offer=no"
fresh; echo x >> "$R/bl/spl-mmc.img"; run --yes
check "SPL image damaged" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'spl-mmc.img: sha256 .* isn.t the one in SHA256SUMS'"
fresh; cp "$F/spl-usb.bin" "$R/bl/spl-mmc.img"; (cd "$R/bl" && sha256sum spl-mmc.img u-boot-emmc.img > SHA256SUMS); run --yes
check "the USB SPL as spl-mmc.img" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'spl-mmc.img: this is the USB image'"
fresh; cp "$F/k66.uimg" "$R/bl/u-boot-emmc.img"; (cd "$R/bl" && sha256sum spl-mmc.img u-boot-emmc.img > SHA256SUMS); run --yes
check "a kernel as u-boot-emmc.img" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'u-boot-emmc.img: not a MIPS U-Boot uImage'"
fresh; : > "$R/mainroot/usr/lib/ad5x/uboot.sh"; rm "$R/mainroot/usr/lib/ad5x/uboot.sh"; run --yes
check "main OS without U-Boot confirmation" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'doesn.t confirm Kiln.s U-Boot.s starts'"; nothing_written "no confirmation"
fresh; cp "$F/stock-kernel.uimg" "$R/mainroot/usr/lib/ad5x/kernel66/xImage"; run --yes
check "main OS without a Kiln 6.6" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no whole Kiln 6.6'"
fresh; echo other-id > "$R/mainroot/usr/share/ad5x/recovery/rootfs.id"; run --yes
check "recovery OS not the main OS's" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'start the main OS once'"
fresh; rm -rf "$R/mainroot"; mkdir -p "$R/mainroot/etc"; echo rec > "$R/mainroot/etc/ad5x-release"; : > "$R/mainroot/etc/ad5x-recovery"; run --yes
check "no Kiln OS in slot B" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'slot B holds no Kiln OS'"
fresh; STUB_MOUNT_FAIL=p4 run --yes
check "slot B doesn't mount" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'slot B.s root doesn.t mount'"
fresh; mkdir -p "$R/data/ad5x/kernel"; echo 6.6.0-ad5x-test > "$R/data/ad5x/kernel/failed"; run --yes
check "6.6 recorded as failed" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'recorded its 6.6 (6.6.0-ad5x-test) as failed'"
fresh; "$STUB_REALDD" if="$F/kub-slot.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null; run --yes
check "p1 holds something else" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'kernel (mmcblk0p1) holds .Kiln U-Boot 2026.10 slot. (uboot)'"
fresh; "$STUB_REALDD" if=/dev/zero of="$R/dev/mmcblk0p3" bs=4096 count=1 conv=notrunc 2>/dev/null; run --yes
check "p3 empty without a record" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'kernel2 (mmcblk0p3) holds no kernel'"
fresh; mkdir -p "$R/run/bootloader-install.lock"; run --yes
check "another run holds the lock" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'another ad5x-bootloader-install runs'"
check "  and the SPL is untouched" "mib_is '$F/boot.img'"
fresh; "$STUB_REALDD" if="$F/k66-old.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null; run --check
check "p3 with another Kiln 6.6: fine, rewritten" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'a Kiln 6.6 (.Linux-6.6-ad5x.); the main OS.s goes there'"

echo "== stopped after each step, then finished"
for n in 0 1 2 3 4; do
	fresh; rm -rf "$R/usershare/kiln-stock-backup"
	run --yes --stop-after $n
	r1=$rc
	run --check
	c=$rc co=$out
	run --yes
	check "stop after step $n: exit 9, then ready to go on, then done" "[ $r1 = 9 ] && [ $c = 2 ] && echo \"\$co\" | grep -q '^result: ready to go on: an earlier install stopped' && [ $rc = 0 ]"
	installed "after a stop at $n"
done

echo "== a power cut inside each write, then finished"
# what the boot ROM meets after a cut: the old SPL whole, no SPL header
# (it goes to USB boot mode by itself), or the new SPL whole; anything else
# (a header in front of an SPL body cut short) is "broken"
rom_sees() {
	if zero "$R/dev/mmcblk0" 17408 512; then echo usb
	elif same "$R/dev/mmcblk0" "$F/boot.img" 0 41984; then echo old
	elif same "$R/dev/mmcblk0" "$F/final.img" 0 41984; then echo new
	else echo broken; fi
}
cut() {	# NAME MATCH [WANT: what the boot ROM meets after the cut]
	fresh
	STUB_DD_KILL="$2" runk --yes
	local k=$rc
	local seen
	seen=$(rom_sees)
	check "$1: after the cut the boot ROM meets: $seen" "[ '$seen' != broken ] && { [ -z '${3:-}' ] || [ '$seen' = '${3:-}' ]; }"
	run --yes
	check "$1: cut (killed), then the second run finishes" "[ $k != 0 ] && [ $rc = 0 ]"
	installed "$1"
}
cut "zeroing the SPL's header" "if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34 count=1" usb
cut "inside the SPL's body" "skip=35 seek=35 count=47" usb
cut "inside the length" "bs=4 skip=1 seek=1 count=1" usb
cut "writing the SPL's header" "skip=34 seek=34 count=1" new
cut "inside kernel2" "of=/dev/mmcblk0p3 bs=4096 skip=1 seek=1"
cut "inside kernel" "of=/dev/mmcblk0p1 bs=4096 skip=1 seek=1"
cut "inside ota" "seek=1024 count=130"
cut "inside U-Boot's body" "seek=83 count="
cut "inside U-Boot's header" "seek=82 count=1"
fresh; STUB_DD_KILL="skip=35 seek=35 count=47" runk --yes
check "cut in the SPL: the record says started" "grep -qx state=started '$R/data/ad5x/bootloader/state'"
rm -f "$R/data/ad5x/bootloader/state"
run --yes
check "cut in the SPL and the record lost: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'neither Flashforge.s nor this build.s'"
fresh; STUB_DD_KILL="seek=83 count=" runk --yes
run --offer
check "cut in U-Boot: --offer offers to go on (without bootloader-offer.enable too)" "[ ! -e '$R/data/ad5x/bootloader-offer.enable' ] && echo \"\$out\" | grep -qx bootloader=kiln-spl && echo \"\$out\" | grep -qx bootloader_offer=yes"
run --verify-start
check "cut: verify-start opens the page to go on" "[ \"\$(cat '$R/run/bootloader.open')\" = resume ]"
run --check
check "cut: --check says ready to go on" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready to go on'"

echo "== failed writes"
fresh; STUB_DD_FAIL="final.img of=/dev/mmcblk0 bs=512 skip=35" run --yes
check "Kiln's SPL body write fails: exit 3, Flashforge's SPL back" "[ $rc = 3 ] && mib_is '$F/boot.img' && echo \"\$out\" | grep -q 'Flashforge.s is back'"
fresh; STUB_DD_FAIL="if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34" run --yes
check "the header can't be zeroed: exit 3, nothing changed" "[ $rc = 3 ] && mib_is '$F/boot.img'"
fresh; STUB_DD_FAIL="skip=35 seek=35 count=47" run --yes
check "no SPL body can be written at all: exit 4, the header stays zero (the boot ROM goes to USB mode)" "[ $rc = 4 ] && [ \"\$(rom_sees)\" = usb ] && echo \"\$out\" | grep -q 'Do not switch the printer off'"
fresh; STUB_DD_CORRUPT_ONCE="skip=35 seek=35 count=47" run --yes
check "SPL body garbled once: put back, exit 3, then a new run installs" "[ $rc = 3 ] && mib_is '$F/boot.img'"
run --yes; installed "after a garbled SPL body"
fresh; STUB_DD_CORRUPT_ONCE="skip=34 seek=34 count=1" run --yes
check "SPL header garbled once: put back, exit 3" "[ $rc = 3 ] && mib_is '$F/boot.img'"
run --yes; installed "after a garbled SPL header"
fresh; STUB_DD_CORRUPT_ONCE="seek=82 count=1" run --yes
check "U-Boot's header garbled once: stock bytes back at 0xA400, exit 3" "[ $rc = 3 ] && same '$R/dev/mmcblk0' '$F/boot.img' 41984 1006592 && same '$R/dev/mmcblk0' '$F/final.img' 0 41984"
run --yes; installed "after a garbled U-Boot header"
fresh; STUB_DD_FAIL="seek=82 count=1" run --yes
check "U-Boot's header can't be written nor put back: exit 4, don't switch off" "[ $rc = 4 ] && echo \"\$out\" | grep -q 'Do not switch the printer off'"
fresh; STUB_DD_FAIL="of=/dev/mmcblk0p1" run --yes
check "kernel write fails: exit 3, no U-Boot written" "[ $rc = 3 ] && same '$R/dev/mmcblk0' '$F/boot.img' 41984 1006592"
fresh; STUB_DD_FAIL="of=/dev/mmcblk0 bs=" run --yes
check "every first-MiB write fails: nothing changed, exit 3" "[ $rc = 3 ] && mib_is '$F/boot.img'"

echo "== upgrade: Kiln's boot loader of another build to this one"
OLDV="built Nov 15 2026 - 19:48:50 +0000" NEWV="built Nov 17 2026 - 08:13:19 +0000"
# a printer on Kiln's boot loader of an older build (no install record: the
# bench tools wrote it), the slots on the main OS's 6.6, U-Boot's settings,
# state and records in ota
ufresh() {	# FIRST-MIB
	fresh "$1"
	"$STUB_REALDD" if="$F/k66.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/k66.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null
}
upgraded() {	# NAME: the end state of an upgrade
	check "$1: first MiB is the expected one (nothing of the old U-Boot left)" "mib_is '$F/final.img'"
	check "$1: both slots hold Kiln's 6.6" "cmp -s -n $K66N '$F/k66.uimg' '$R/dev/mmcblk0p3' && cmp -s -n $K66N '$F/k66.uimg' '$R/dev/mmcblk0p1'"
	check "$1: ota untouched (U-Boot's settings, state, records kept; boot flag on slot A)" "cmp -s '$R/dev/mmcblk0p5' '$F/ota.img'"
	check "$1: record installed, kind upgrade" "grep -qx state=installed '$R/data/ad5x/bootloader/state' && grep -qx kind=upgrade '$R/data/ad5x/bootloader/state' && grep -qx \"to=$NEWV\" '$R/data/ad5x/bootloader/state'"
	check "$1: the first MiB from before kept" "(cd '$R/data/ad5x/bootloader' && sha256sum -c before-upgrade.img.sha256 >/dev/null)"
}
# what the boot ROM meets (an upgrade): the old Kiln SPL whole, no SPL
# header (USB boot mode), the new one whole; and Kiln's SPL at 0xA400: the
# old U-Boot whole, no header (it starts the slot itself), the new whole
urom_sees() {
	if zero "$R/dev/mmcblk0" 17408 512; then echo usb
	elif same "$R/dev/mmcblk0" "$F/up-long.img" 0 41984; then echo old
	elif same "$R/dev/mmcblk0" "$F/final.img" 0 41984; then echo new
	else echo broken; fi
}
OLDUBN=$(wc -c < "$F/old-u-boot-long.img")
ub_sees() {
	if [ "$(range "$R/dev/mmcblk0" 41984 4 | od -An -t x1 | tr -d ' \n')" != 27051956 ]; then echo none
	elif same "$R/dev/mmcblk0" "$F/up-long.img" 41984 $OLDUBN; then echo old
	elif same "$R/dev/mmcblk0" "$F/final.img" 41984 40064; then echo new
	else echo broken; fi
}

ufresh up-long.img; run --check
check "older build, longer U-Boot: --check: an upgrade, its builds, ready" "[ $rc = 2 ] && echo \"\$out\" | grep -qx \"upgrade: Kiln boot loader $OLDV -> $NEWV\" && echo \"\$out\" | grep -q '^result: ready: an upgrade of Kiln.s boot loader'"
check "  the plan: SPL and U-Boot; the slots done, ota kept" "echo \"\$out\" | grep -q '^  2. kernel2 (p3) <- Kiln.s 6.6: done' && echo \"\$out\" | grep -q '^  4. U-Boot.s settings, state and records in ota: kept (an upgrade): done' && echo \"\$out\" | grep -q '^  1. this build.s SPL' && ! echo \"\$out\" | grep -q '^  1. .*: done'"
check "  the old U-Boot longer: written up to its end" "echo \"\$out\" | grep -q 'the old U-Boot longer: written up to 0x19000'"
check "  nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/up-long.img' && cmp -s '$R/dev/mmcblk0p5' '$F/ota.img' && [ ! -e '$R/data/ad5x/bootloader/state' ]"
run --status
check "--status: both builds" "[ $rc = 0 ] && echo \"\$out\" | grep -qx \"on the disk: Kiln boot loader $OLDV\" && echo \"\$out\" | grep -q \"^this recovery OS carries: Kiln boot loader $NEWV (another build, newer\""
run --offer
check "--offer: an upgrade (without bootloader-offer.enable), not the install button" "echo \"\$out\" | grep -qx bootloader=kiln && echo \"\$out\" | grep -qx bootloader_upgrade=yes && echo \"\$out\" | grep -qx bootloader_offer=no"
check "--offer: the screen's line: the older build there, this one carried, not the same" "only3 && echo \"\$out\" | grep -qx \"bootloader_build=\${OLDV#built }\" && echo \"\$out\" | grep -qx \"bootloader_carries=\${NEWV#built }\" && echo \"\$out\" | grep -qx bootloader_same=no && echo \"\$out\" | grep -qx bootloader_carries_newer=yes"
run --yes
check "upgrade (longer U-Boot): exit 0, says from and to" "[ $rc = 0 ] && echo \"\$out\" | grep -qx \"result: done: Kiln's boot loader upgraded ($OLDV -> $NEWV). Restart: it starts this recovery OS, and the screen shows the result\""
upgraded "upgrade (longer U-Boot)"
check "  the SPL as an install writes it: header zeroed, body, length, header last" "[ \"\$(grep 'of=/dev/mmcblk0 bs=[54]' '$STUB_LOG' | sed -n '1,4p' | sed 's/ conv=.*//; s/^dd if=[^ ]*final.img/dd if=FINAL/' | tr '\n' '|')\" = 'dd if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34 count=1|dd if=FINAL of=/dev/mmcblk0 bs=512 skip=35 seek=35 count=47|dd if=FINAL of=/dev/mmcblk0 bs=4 skip=1 seek=1 count=1|dd if=FINAL of=/dev/mmcblk0 bs=512 skip=34 seek=34 count=1|' ]"
check "  then U-Boot: the old header zeroed, the body to the old end, the header last" "[ \"\$(grep 'of=/dev/mmcblk0 bs=512 .*seek=8[23] ' '$STUB_LOG' | sed 's/ conv=.*//; s/^dd if=[^ ]*final.img/dd if=FINAL/' | tr '\n' '|')\" = 'dd if=/dev/zero of=/dev/mmcblk0 bs=512 seek=82 count=1|dd if=FINAL of=/dev/mmcblk0 bs=512 skip=83 seek=83 count=117|dd if=FINAL of=/dev/mmcblk0 bs=512 skip=82 seek=82 count=1|' ]"
check "  no kernel or ota write, never Flashforge's SPL" "! grep -q 'of=/dev/mmcblk0p[135] ' '$STUB_LOG' && ! grep -q 'boot.img of=/dev/mmcblk0 ' '$STUB_LOG'"
check "  boot trace lines" "grep -q 'bootloader: upgrade started (built Nov 15' '$STUB_LOG.boot' && grep -q 'bootloader: upgraded' '$STUB_LOG.boot'"
check "  the kept first MiB is the old one" "cmp -s '$R/data/ad5x/bootloader/before-upgrade.img' '$F/up-long.img' && grep -qx \"from=$OLDV\" '$R/data/ad5x/bootloader/state'"
run --check
check "after: --check: nothing to do (exit 0)" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: already installed (this build): Kiln.s SPL and U-Boot are installed (installed), the ones this recovery OS carries .* byte for byte: nothing to do' && ! echo \"\$out\" | grep -q '^upgrade:'"
run --status
check "after: --status: the same build" "echo \"\$out\" | grep -qx \"on the disk: Kiln boot loader $NEWV\" && echo \"\$out\" | grep -qx \"this recovery OS carries: Kiln boot loader $NEWV (the same)\""
run --offer
check "after: --offer: no upgrade" "echo \"\$out\" | grep -qx bootloader_upgrade=no && echo \"\$out\" | grep -qx bootloader_offer=no"
check "after: --offer: the screen's line: this build there, up to date" "echo \"\$out\" | grep -qx \"bootloader_build=\${NEWV#built }\" && echo \"\$out\" | grep -qx bootloader_same=yes"
echo "console=ttyS0 root=/dev/mmcblk0p2 ad5x.uboot=1 ad5x.kernel=own" > "$R/cmdline"
run --verify-start
check "after: the first start by Kiln's U-Boot is recorded (verified), the screen opens the result" "grep -qx state=verified '$R/data/ad5x/bootloader/state' && [ \"\$(cat '$R/run/bootloader.open')\" = result ]"
echo "console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p2 rootwait ro" > "$R/cmdline"
out=$(PATH=$TP "$SH" "$RS_TOOL" --check 2>&1 </dev/null); rc=$?; regrow
check "Return to Flashforge after an upgrade: boot.img matches, its SPL offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
out=$(PATH=$TP "$SH" "$RS_TOOL" --yes --flashforge-spl 2>&1 </dev/null); rc=$?; regrow
check "Return to Flashforge with its SPL after an upgrade: the first MiB is boot.img again" "[ $rc = 0 ] && mib_is '$F/boot.img' && grep -qx state=removed '$R/data/ad5x/bootloader/state'"

ufresh up-short.img; run --yes
check "older build, shorter U-Boot: exit 0, written to this build's end" "[ $rc = 0 ] && grep -q 'skip=83 seek=83 count=78 ' '$STUB_LOG' && ! echo \"\$out\" | grep -q 'old U-Boot was longer'"
upgraded "upgrade (shorter U-Boot)"

# the same build already there (no record: the bench wrote it), the slots
# on an older 6.6: nothing to do, nothing written
ufresh final.img; "$STUB_REALDD" if="$F/k66-old.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null; run --yes
check "the same build, byte for byte: exit 0, nothing to do, nothing written" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'byte for byte: nothing to do' && [ ! -s '$STUB_LOG' ] && mib_is '$F/final.img' && cmp -s '$R/dev/mmcblk0p5' '$F/ota.img'"
check "  an install record written (Return to Flashforge, --verify-start)" "grep -qx state=installed '$R/data/ad5x/bootloader/state'"

ufresh up-newspl.img; run --yes
check "this build's SPL, an older U-Boot: only U-Boot written" "[ $rc = 0 ] && ! grep -q 'seek=34 ' '$STUB_LOG' && grep -q 'skip=82 seek=82 count=1 ' '$STUB_LOG'"
upgraded "only U-Boot"
ufresh up-newub.img; run --yes
check "an older SPL, this build's U-Boot: only the SPL written" "[ $rc = 0 ] && grep -q 'skip=34 seek=34 count=1 ' '$STUB_LOG' && ! grep -q 'seek=8[23] ' '$STUB_LOG'"
upgraded "only the SPL"

ufresh up-leftover.img; run --yes
check "a U-Boot with another one's tail behind it (not a whole Kiln boot loader over boot.img): refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'isn.t the saved stock first MiB with a whole Kiln boot loader in it'"
check "  and nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/up-leftover.img'"
ufresh up-splonly.img; run --yes
check "an older Kiln SPL alone (no U-Boot), no record: refused as before" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no Kiln U-Boot behind it'"
ufresh up-long.img; rm -f "$R/data/ad5x/stock/boot.img" "$R/usershare/kiln-stock-backup/boot.img"; run --yes
check "upgrade without boot.img: refused (no way back)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no way back to Flashforge.s boot loader' && [ ! -s '$STUB_LOG' ]"
offer_on; run --offer
check "  and no upgrade offered" "echo \"\$out\" | grep -qx bootloader_upgrade=no"
ufresh up-long.img; cp "$F/boot-other.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); run --yes
check "upgrade with another printer's boot.img: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'differs from the disk outside Kiln.s ranges' && [ ! -s '$STUB_LOG' ]"
ufresh up-long.img; x2600e; run --yes
check "upgrade on an X2600E, no override: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  chip: X2600E-class' && [ ! -s '$STUB_LOG' ]"
run --offer
check "  and no upgrade offered" "echo \"\$out\" | grep -qx bootloader_upgrade=no"
AD5X_TEST_TTY=1 runin "I accept the risk" --yes --unsupported-board
check "upgrade on an X2600E, wrong phrase: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'confirmation didn.t match' && [ ! -s '$STUB_LOG' ]"
AD5X_TEST_TTY=1 runin "I accept the risk of an unsupported board" --yes --unsupported-board
check "upgrade on an X2600E, --unsupported-board and the phrase: upgraded" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'This printer has the X2600E chip'"
upgraded "X2600E with the override"
ufresh up-long.img; AD5X_TEST_ALLOWLIST="0000000000000000 1111111111111111 other" run --yes
check "upgrade, board not on the list: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'board: not on the allowlist' && [ ! -s '$STUB_LOG' ]"
ufresh up-long.img; AD5X_TEST_TTY=1 runin "x" --yes --unsupported-board
check "upgrade on a known X2600H with --unsupported-board: no question" "[ $rc = 0 ] && ! echo \"\$out\" | grep -q 'type exactly'"

echo "== --upgrade (the recovery screen's Update Kiln's boot loader)"
ufresh up-long.img; run --check --upgrade
check "--check --upgrade, an older build: ready, an upgrade" "[ $rc = 2 ] && echo \"\$out\" | grep -qx \"upgrade: Kiln boot loader $OLDV -> $NEWV\" && echo \"\$out\" | grep -q '^result: ready: an upgrade of Kiln.s boot loader' && ! echo \"\$out\" | grep -q 'FAIL'"
check "  nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/up-long.img' && [ ! -e '$R/data/ad5x/bootloader/state' ]"
run --yes --upgrade
check "--yes --upgrade, an older build: upgraded" "[ $rc = 0 ] && echo \"\$out\" | grep -qx \"result: done: Kiln's boot loader upgraded ($OLDV -> $NEWV). Restart: it starts this recovery OS, and the screen shows the result\""
upgraded "--yes --upgrade"
run --check --upgrade
check "  then --check --upgrade: nothing to do (exit 0), not refused" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: already installed (this build): .* byte for byte: nothing to do' && ! echo \"\$out\" | grep -q 'FAIL'"
fresh; offer_on; run --check --upgrade
check "--check --upgrade on Flashforge's boot loader (an install, offered): refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  --upgrade: no Kiln boot loader of another build here to update' && echo \"\$out\" | grep -q '^result: refused'"
nothing_written "  --check --upgrade on Flashforge's"
run --yes --upgrade
check "--yes --upgrade on Flashforge's boot loader: refused, no install" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  --upgrade: no Kiln boot loader of another build here to update'"
nothing_written "  --yes --upgrade on Flashforge's"
rm -f "$R/data/ad5x/bootloader-offer.enable"
fresh; run --yes --stop-after 1; run --check --upgrade
check "--check --upgrade after an install stopped part-way: refused (an install to finish, not an upgrade)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  --upgrade: no Kiln boot loader of another build here'"
run --yes
check "  plain --yes still finishes the install" "[ $rc = 0 ]"
installed "  the install finished"
ufresh up-long.img; run --yes --stop-after 1; r1=$rc; run --check --upgrade; c=$rc; co=$out
run --yes --upgrade
check "--upgrade after an upgrade stopped after step 1: ready to go on, then finished" "[ $r1 = 9 ] && [ $c = 2 ] && echo \"\$co\" | grep -q '^result: ready to go on: an earlier upgrade stopped' && [ $rc = 0 ]"
upgraded "--upgrade after a stop"
ufresh up-long.img; STUB_DD_KILL="skip=83 seek=83 count=" runk --yes
run --offer
check "an upgrade cut inside U-Boot's body: the record says started, kind upgrade" "grep -qx state=started '$R/data/ad5x/bootloader/state' && grep -qx kind=upgrade '$R/data/ad5x/bootloader/state'"
run --yes --upgrade
check "  --yes --upgrade finishes it" "[ $rc = 0 ]"
upgraded "--upgrade after a cut in U-Boot"
ufresh up-long.img; AD5X_TEST_ALLOWLIST="0000000000000000 1111111111111111 other" run --yes --upgrade
check "--yes --upgrade, board not on the list: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'board: not on the allowlist' && [ ! -s '$STUB_LOG' ] && mib_is '$F/up-long.img'"
ufresh up-long.img; x2600e; run --yes --upgrade
check "--yes --upgrade on an X2600E: refused, no typed question" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  chip: X2600E-class' && ! echo \"\$out\" | grep -q 'type exactly' && [ ! -s '$STUB_LOG' ]"

echo "== which build is newer (build dates): Update only for a newer one"
ep() { lsh ". '$SLIB/bootloader.sh'; bl_epoch '$1'"; }
check "bl_epoch: UTC" "[ \"\$(ep 'Nov 19 2026 - 08:31:00 +0000')\" = 1795077060 ]"
check "bl_epoch: a leap day, no zone (UTC)" "[ \"\$(ep 'Feb 29 2028 - 23:59:59')\" = 1835481599 ]"
check "bl_epoch: zones east and west taken off, across a new year" "[ \"\$(ep 'Jan 01 2027 - 00:00:00 +0100')\" = 1798758000 ] && [ \"\$(ep 'Mar 01 2026 - 09:08:07 -0530')\" = 1772375887 ]"
check "bl_epoch: a day without its zero, 08 and 09 not octal" "[ \"\$(ep 'Nov 9 2026 - 08:09:09 +0000')\" = 1794211749 ]"
check "bl_epoch: no date, nothing" "[ -z \"\$(ep 'Xyz 19 2026 - 08:31:00 +0000')\" ] && [ -z \"\$(ep '?')\" ] && [ -z \"\$(ep '')\" ] && [ -z \"\$(ep 'Nov 19 2026 08:31:00 +0000')\" ]"
cb() { lsh ". '$SLIB/bootloader.sh'; bl_compare_builds '$1' '$2' '$3' '$4'"; }
D17="Nov 17 2026 - 08:13:19 +0000"
check "bl_compare_builds: carried later, earlier, the same time" "[ \"\$(cb \"$D17\" \"$D17\" 'Nov 15 2026 - 19:48:50 +0000' 'Nov 15 2026 - 19:48:50 +0000')\" = newer ] && [ \"\$(cb 'Nov 15 2026 - 19:48:50 +0000' '' \"$D17\" \"$D17\")\" = older ] && [ \"\$(cb \"$D17\" \"$D17\" \"$D17\" '')\" = unknown ]"
check "bl_compare_builds: SPL and U-Boot dates differing: each build as new as its later half" "[ \"\$(cb \"$D17\" \"$D17\" 'Nov 20 2026 - 10:00:00 +0000' 'Nov 10 2026 - 10:00:00 +0000')\" = older ] && [ \"\$(cb 'Nov 10 2026 - 10:00:00 +0000' 'Nov 20 2026 - 10:00:00 +0000' \"$D17\" \"$D17\")\" = newer ]"
check "bl_compare_builds: a date missing on one side: unknown" "[ \"\$(cb '' '' \"$D17\" \"$D17\")\" = unknown ] && [ \"\$(cb \"$D17\" \"$D17\" '?' '')\" = unknown ]"

ufresh dn-newer.img; run --offer
check "a newer Kiln build on the disk (this recovery's older): --offer: not newer, no Update" "[ $rc = 0 ] && only3 && echo \"\$out\" | grep -qx bootloader=kiln && echo \"\$out\" | grep -qx 'bootloader_build=Nov 20 2026 - 10:00:00 +0000 / Nov 20 2026 - 10:00:05 +0000' && echo \"\$out\" | grep -qx bootloader_same=no && echo \"\$out\" | grep -qx bootloader_carries_newer=no && echo \"\$out\" | grep -qx bootloader_upgrade=no && echo \"\$out\" | grep -qx bootloader_offer=no"
run --status
check "  --status: another build, older, not offered on the screen" "echo \"\$out\" | grep -q '^this recovery OS carries: Kiln boot loader built Nov 17 2026 - 08:13:19 +0000 (another build, older: not offered on the screen'"
run --check
check "  --check (SSH): a downgrade, said so, ready (exit 2)" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'note  this recovery OS carries an older build than the one on the disk: a downgrade' && echo \"\$out\" | grep -q '^result: ready: an upgrade of Kiln.s boot loader' && [ ! -s '$STUB_LOG' ]"
run --check --upgrade
check "  --check --upgrade (the screen's Update): the downgrade refused, nothing written" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  --upgrade: this recovery OS carries an older build than the one on the disk' && [ ! -s '$STUB_LOG' ] && mib_is '$F/dn-newer.img'"
run --yes --upgrade
check "  --yes --upgrade: refused too, nothing written" "[ $rc = 1 ] && [ ! -s '$STUB_LOG' ] && mib_is '$F/dn-newer.img'"
run --yes
check "  --yes (SSH): the downgrade done, this build's first MiB" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done: Kiln.s boot loader upgraded' && mib_is '$F/final.img'"
run --offer
check "  then --offer: the same build, not newer" "echo \"\$out\" | grep -qx bootloader_same=yes && echo \"\$out\" | grep -qx bootloader_carries_newer=no && echo \"\$out\" | grep -qx bootloader_upgrade=no"
ufresh dn-mixed-newer.img; run --offer
check "disk SPL later, its U-Boot earlier than the carried build: as new as its SPL, so not newer, no Update" "only3 && echo \"\$out\" | grep -qx bootloader_carries_newer=no && echo \"\$out\" | grep -qx bootloader_upgrade=no"
ufresh dn-mixed-older.img; run --offer
check "disk SPL and U-Boot dates differing, both earlier: the carried one newer, Update offered" "only3 && echo \"\$out\" | grep -qx bootloader_carries_newer=yes && echo \"\$out\" | grep -qx bootloader_upgrade=yes"
run --check --upgrade
check "  --check --upgrade: ready, no downgrade note" "[ $rc = 2 ] && ! echo \"\$out\" | grep -q 'a downgrade'"
ufresh dn-zone.img; run --offer
check "disk 09:00 at +0100 (08:00 UTC) against 08:13:19 UTC: the carried one newer" "only3 && echo \"\$out\" | grep -qx bootloader_carries_newer=yes && echo \"\$out\" | grep -qx bootloader_upgrade=yes"
ufresh dn-same-time.img; run --offer
check "the same build time, other bytes: unknown, Update offered as before" "only3 && echo \"\$out\" | grep -qx bootloader_same=no && echo \"\$out\" | grep -qx bootloader_carries_newer=unknown && echo \"\$out\" | grep -qx bootloader_upgrade=yes"
ufresh bench.img; run --offer
check "the bench's build without dates: unknown, Update offered as before" "only3 && echo \"\$out\" | grep -qx bootloader_carries_newer=unknown && echo \"\$out\" | grep -qx bootloader_upgrade=yes"

echo "== a network rescue record in LBA 2047 (u-boot 0045-0046)"
ufresh up-long-rescue.img; run --check
check "upgrade over a rescue record: --check: ready, the record noted and first in the plan" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'note  LBA 2047 holds a network rescue record (server 192.168.1.10:8000, 3 of 3 tries made)' && echo \"\$out\" | grep -q '^  first: LBA 2047 (a network rescue record)' && echo \"\$out\" | grep -qx \"upgrade: Kiln boot loader $OLDV -> $NEWV\""
check "  nothing written" "[ ! -s '$STUB_LOG' ] && mib_is '$F/up-long-rescue.img'"
run --status
check "  --status shows the record" "echo \"\$out\" | grep -q '^network rescue record in LBA 2047: server 192.168.1.10:8000, 3 of 3 tries made'"
run --offer
check "  --offer: the upgrade offered" "echo \"\$out\" | grep -qx bootloader_upgrade=yes"
run --yes
check "upgrade over a rescue record: exit 0" "[ $rc = 0 ]"
upgraded "upgrade over a rescue record"
check "  the record's sector written first, from boot.img's bytes" "[ \"\$(grep 'of=/dev/mmcblk0 ' '$STUB_LOG' | head -1 | sed 's/ conv=.*//; s/^dd if=[^ ]*final.img/dd if=FINAL/')\" = 'dd if=FINAL of=/dev/mmcblk0 bs=512 skip=2047 seek=2047 count=1' ]"
run --status
check "  --status: no record left" "! echo \"\$out\" | grep -q 'rescue record'"
ufresh final-rescue.img; run --check
check "this build's boot loader and a record: --check says --yes clears it" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^  nothing: the first MiB is the one this build leads to' && echo \"\$out\" | grep -q '^result: ready: the boot loader is this build.s; the network rescue record in LBA 2047 (--yes clears it)'"
run --yes
check "  --yes: only the record's sector, ota untouched" "[ $rc = 0 ] && mib_is '$F/final.img' && cmp -s '$R/dev/mmcblk0p5' '$F/ota.img' && [ \"\$(grep -c 'of=/dev/mmcblk0' '$STUB_LOG')\" = 1 ] && grep -q 'seek=2047 count=1' '$STUB_LOG'"
run --yes
check "  again: nothing to do" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'nothing to do' && [ \"\$(grep -c 'of=/dev/mmcblk0' '$STUB_LOG')\" = 1 ]"
fresh boot-rescue.img; run --yes
check "install over a rescue record (Flashforge's SPL, boot.img saved): exit 0" "[ $rc = 0 ]"
installed "install over a rescue record"
fresh boot-rescue.img; rm -f "$R/data/ad5x/stock/boot.img" "$R/data/ad5x/stock/boot.img.sha256" "$R/usershare/kiln-stock-backup/boot.img"; run --yes
check "a record and no saved boot.img: refused, nothing written (boot.img not saved from it)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  LBA 2047 holds a network rescue record .* no stock first MiB is saved' && [ ! -s '$STUB_LOG' ] && mib_is '$F/boot-rescue.img' && [ ! -e '$R/data/ad5x/stock/boot.img' ]"
fresh boot-rescue.img; rm -f "$R/data/ad5x/stock/boot.img" "$R/data/ad5x/stock/boot.img.sha256"; run --yes
check "a record, no saved boot.img, its copy on usershare: the record's sector from that copy, installed" "[ $rc = 0 ] && cmp -s '$R/data/ad5x/stock/boot.img' '$F/boot.img'"
installed "install over a rescue record, boot.img from usershare"
fresh boot-rescue.img; rm -f "$R/data/ad5x/stock/boot.img" "$R/data/ad5x/stock/boot.img.sha256"; cp "$F/boot-other.img" "$R/usershare/kiln-stock-backup/boot.img"
(cd "$R/usershare/kiln-stock-backup" && sha256sum boot.img > boot.img.sha256); run --yes
check "a record, no saved boot.img, usershare's copy another printer's: refused, nothing written" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'differs from the disk: the sector.s own bytes are unknown: refused' && [ ! -s '$STUB_LOG' ] && mib_is '$F/boot-rescue.img'"
fresh; cp "$F/ub-toolong.img" "$R/bl/u-boot-emmc.img"; (cd "$R/bl" && sha256sum spl-mmc.img u-boot-emmc.img > SHA256SUMS); run --check
check "this build's U-Boot reaching the record's sector: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'u-boot-emmc.img: .*more than the 1006080 .*LBA 2047'"

echo "== upgrade: stopped after each step, then finished"
for n in 1 2; do
	ufresh up-long.img; "$STUB_REALDD" if="$F/k66-old.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null
	run --yes --stop-after $n; r1=$rc; s1=$(urom_sees); u1=$(ub_sees)
	run --check; c=$rc; co=$out
	run --yes
	check "upgrade, stop after step $n: exit 9 (new SPL, old U-Boot: both start), then ready to go on as an upgrade, then done" "[ $r1 = 9 ] && [ $s1 = new ] && [ $u1 = old ] && [ $c = 2 ] && echo \"\$co\" | grep -q '^result: ready to go on: an earlier upgrade stopped' && [ $rc = 0 ]"
	upgraded "upgrade after a stop at $n"
done

echo "== upgrade: a power cut inside each write, then finished"
ucut() {	# NAME MATCH WANT-SPL WANT-UBOOT (what the boot ROM, then Kiln's SPL meet after the cut)
	ufresh up-long.img
	STUB_DD_KILL="$2" runk --yes
	local k=$rc s u
	s=$(urom_sees) u=$(ub_sees)
	check "upgrade, cut $1: the boot ROM meets $s (want $3), Kiln's SPL meets U-Boot $u (want $4)" "[ '$s' = '$3' ] && [ '$u' = '$4' ]"
	run --yes
	check "upgrade, cut $1: killed, then the second run finishes as an upgrade" "[ $k != 0 ] && [ $rc = 0 ]"
	upgraded "upgrade, cut $1"
}
ucut "zeroing the SPL's header" "if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34 count=1" usb old
ucut "inside the SPL's body" "skip=35 seek=35 count=47" usb old
ucut "inside the length" "bs=4 skip=1 seek=1 count=1" usb old
ucut "writing the SPL's header" "skip=34 seek=34 count=1" new old
ucut "zeroing the old U-Boot header" "if=/dev/zero of=/dev/mmcblk0 bs=512 seek=82 count=1" new none
ucut "inside U-Boot's body" "skip=83 seek=83 count=" new none
ucut "writing U-Boot's header" "skip=82 seek=82 count=1" new new
ufresh up-long.img; STUB_DD_KILL="skip=35 seek=35 count=47" runk --yes
run --offer
check "upgrade cut in the SPL: the record says started (the screen's entry to finish it)" "grep -qx state=started '$R/data/ad5x/bootloader/state' && grep -qx kind=upgrade '$R/data/ad5x/bootloader/state'"
run --check
check "  --check: ready to go on, as an upgrade, from the kept first MiB" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready to go on: an earlier upgrade stopped' && echo \"\$out\" | grep -q 'the SPL range holds an upgrade.s write cut short' && echo \"\$out\" | grep -qx \"upgrade: Kiln boot loader $OLDV -> $NEWV\""
: > "$STUB_LOG"; STUB_DD_FAIL="final.img of=/dev/mmcblk0 bs=512 skip=35" run --yes
check "  then this build's SPL can't be written: the old Kiln SPL back from the kept first MiB, exit 3" "[ $rc = 3 ] && mib_is '$F/up-long.img' && echo \"\$out\" | grep -q 'the old Kiln SPL is back' && ! grep -q 'boot.img of=/dev/mmcblk0 ' '$STUB_LOG'"
run --yes; upgraded "upgrade after a cut and a failed SPL write"

echo "== upgrade: failed writes"
ufresh up-long.img; STUB_DD_CORRUPT_ONCE="skip=35 seek=35 count=47" run --yes
check "upgrade, SPL body garbled once: the old Kiln SPL back (never Flashforge's), exit 3" "[ $rc = 3 ] && mib_is '$F/up-long.img' && echo \"\$out\" | grep -q 'the old Kiln SPL is back' && ! grep -q 'boot.img of=/dev/mmcblk0 ' '$STUB_LOG'"
run --yes; upgraded "upgrade after a garbled SPL body"
ufresh up-long.img; STUB_DD_FAIL="skip=35 seek=35 count=47" run --yes
check "upgrade, no SPL body can be written at all: exit 4, the header stays zero (USB boot mode)" "[ $rc = 4 ] && [ \"\$(urom_sees)\" = usb ] && echo \"\$out\" | grep -q 'Do not switch the printer off'"
ufresh up-long.img; STUB_DD_CORRUPT_ONCE="skip=82 seek=82 count=1" run --yes
check "upgrade, U-Boot's header garbled once: boot.img's bytes back at 0xA400 (Kiln's SPL starts the slot), exit 3" "[ $rc = 3 ] && same '$R/dev/mmcblk0' '$F/boot.img' 41984 1006592 && same '$R/dev/mmcblk0' '$F/final.img' 0 41984"
run --check
check "  --check then: ready to go on, still an upgrade (ota kept)" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'an earlier upgrade stopped' && echo \"\$out\" | grep -q 'in ota: kept (an upgrade): done'"
run --yes; upgraded "upgrade after a garbled U-Boot header"

# with real images (laptop only): BL_REAL_OLD, a first MiB with Kiln's
# boot loader of an older build), BL_REAL_BOOT (that printer's boot.img) and
# BL_REAL_DIST (a newer u-boot/build.sh dist): the upgrade to the dist's
# images, then back (the dist's U-Boot is longer or shorter: both ways)
if [ -n "${BL_REAL_OLD:-}" ] && [ -n "${BL_REAL_BOOT:-}" ] && [ -f "${BL_REAL_DIST:-}/spl-mmc.img" ]; then
	echo "== upgrade with real images"
	mkdir -p "$T/real/old" "$T/real/new"
	cp "$BL_REAL_OLD" "$F/real-old.img"; cp "$BL_REAL_BOOT" "$F/real-boot.img"
	cp "$BL_REAL_DIST/spl-mmc.img" "$BL_REAL_DIST/u-boot-emmc.img" "$T/real/new/"
	(cd "$T/real/new" && sha256sum spl-mmc.img u-boot-emmc.img > SHA256SUMS)
	python3 -I - "$F/real-old.img" "$T/real/old" <<'PY'
import struct, sys
d = open(sys.argv[1], "rb").read()
n = struct.unpack_from("<I", d, 0x4404)[0] * 512
open(sys.argv[2] + "/spl-mmc.img", "wb").write(d[0x4400:0x4400 + n])
u = struct.unpack_from(">I", d, 0xa40c)[0] + 64
open(sys.argv[2] + "/u-boot-emmc.img", "wb").write(d[0xa400:0xa400 + u])
PY
	(cd "$T/real/old" && sha256sum spl-mmc.img u-boot-emmc.img > SHA256SUMS)
	lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_compose '$F/real-boot.img' '$T/real/new/spl-mmc.img' '$T/real/new/u-boot-emmc.img' '$F/real-new.img'"
	lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_compose '$F/real-boot.img' '$T/real/old/spl-mmc.img' '$T/real/old/u-boot-emmc.img' '$T/real/old.img'"
	check "real: the old first MiB is boot.img with its own Kiln boot loader (as the installer composes it)" "cmp -s '$T/real/old.img' '$F/real-old.img'"
	[ -f "$BL_REAL_DIST/first-mib-uboot.img" ] && check "real: the expected first MiB = the dist's first-mib-uboot.img" "cmp -s '$F/real-new.img' '$BL_REAL_DIST/first-mib-uboot.img'"
	realrun() {	# DISK FILES
		fresh "$1"
		cp "$F/real-boot.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256)
		echo "Flashforge's boot loader: $(lsh ". '$SLIB/bootloader.sh'; bl_banner '$F/real-boot.img'")" > "$R/data/ad5x/stock/boot.img.info"
		cp "$R/data/ad5x/stock/boot.img" "$R/data/ad5x/stock/boot.img.sha256" "$R/usershare/kiln-stock-backup/"
		"$STUB_REALDD" if="$F/k66.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null
		"$STUB_REALDD" if="$F/k66.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null
		rm -rf "$R/bl"; cp -r "$2" "$R/bl"
		AD5X_TEST_ALLOWLIST= run --yes
	}
	ov=$(lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_banner '$F/real-old.img'" | sed 's/.*(\(.*\)).*/\1/')
	nv=$(lsh ". '$SLIB/slot.sh'; . '$SLIB/bootloader.sh'; bl_banner '$F/real-new.img'" | sed 's/.*(\(.*\)).*/\1/')
	realrun real-old.img "$T/real/new"
	check "real: upgrade $ov -> $nv on the real allowlist: done, the expected first MiB" "[ $rc = 0 ] && echo \"\$out\" | grep -qx \"upgrade: Kiln boot loader built $ov -> built $nv\" && echo \"\$out\" | grep -qx 'board: known' && mib_is '$F/real-new.img' && cmp -s '$R/dev/mmcblk0p5' '$F/ota.img'"
	out=$(PATH=$TP "$SH" "$RS_TOOL" --check 2>&1 </dev/null); rc=$?; regrow
	check "real: then Return to Flashforge finds the real boot.img and offers its SPL" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
	realrun real-new.img "$T/real/old"
	check "real: and back from $nv to $ov: done, the old first MiB byte for byte" "[ $rc = 0 ] && echo \"\$out\" | grep -qx \"upgrade: Kiln boot loader built $nv -> built $ov\" && mib_is '$F/real-old.img'"
else
	echo "  skip upgrade with real images (BL_REAL_OLD, BL_REAL_BOOT, BL_REAL_DIST unset)"
fi

echo "bootloader-install: $pass passed, $fail failed"
[ "$fail" = 0 ]
