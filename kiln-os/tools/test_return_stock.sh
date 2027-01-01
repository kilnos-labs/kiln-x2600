#!/bin/bash
# Tests the recovery OS's ad5x-return-stock (Return to Flashforge firmware)
# on the laptop, as a normal user, against a fake eMMC: sysfs with the seven
# GPT partitions as on the printer, files for the partitions, a file for
# the disk's first MiB (Kiln's SPL with Kiln's U-Boot at 0xA400, or
# Flashforge's SPL), the boot flag and U-Boot's sectors in a fake ota, a
# fake /data, a fake usershare, USB sticks (folders in a fake mount table).
# mount, umount, unsquashfs, pidof, id, ad5x-usb and ad5x-bootlog are stubs;
# dd is the real one, with a stub that can stop the script in the middle of
# a write (a power cut: killed by SIGKILL) or fail.
#
# Covered: every refusal (nothing written: not root, not the recovery OS,
# another job, the start-up actions still running, a partition moved, the
# disk read-only or mounted, no boot loader known, slot A broken, no source,
# damaged sources, a Kiln image as "stock", --flashforge-spl without a
# matching boot.img); the three sources (the stock copy on /data, its copy
# on usershare, a stock copy and an installer backup on a stick, a
# Flashforge AD5X-*.tgz: decrypted, its md5 lists checked, chunks put
# together; a wrong password, a damaged chunk, no kernel part); the plan
# and the writes byte for byte (U-Boot's header zeroed first, then its
# body, or boot.img's bytes back; ota 0x80000-0x903FF zeroed and the boot
# traces kept; rootfs2, kernel2 with its header last; the flag last; the
# board update armed; the install state); a stop after every step
# (--stop-after) and a power cut inside a write, each resumed by a second
# run to the same end state; Flashforge's SPL (length and SPL range from
# boot.img, p1 stock first, a failing write puts Kiln's SPL back): back by
# default whenever a matching boot.img is found (on /data, usershare or a
# stick), kept out with --keep-kiln-spl, required with --flashforge-spl
# (refused without boot.img), Kiln's SPL staying without boot.img and said
# plainly (spl_missing), an unfinished return going on with the choice it
# started with (also one an older recovery OS started) unless an option
# changes it (never in the middle of the SPL write), boot.img gone after
# step 1 of an unfinished return; ad5x-restore-stock passing the options;
# Flashforge's SPL in the first MiB (only slot B, the flag, the boards);
# --status, --forget, nothing to do when done; the screen's fixed codes
# next to the English lines (source_kind, source_file, target_kind,
# config_kind, config_lines); boot.img from usershare's
# or a stick's kiln-stock-backup/ and copied to usershare at step 7 (nothing
# else on usershare written but stock's IFS step switched off, IFSCommand
# renamed, issue #124; a failed copy, or a stop between arming the
# boards and the copy, doesn't hold the return and a later run copies it);
# stock's printer.cfg: zMod's leftover includes and missing ones switched
# off, the old file kept, SAVE_CONFIG and every other line byte for byte, a
# fully stock one untouched, idempotent; one that can't be written left as
# it was, the return going on (said, recorded, tried again later);
# Kiln's variables.cfg: the IFS slot record dropped at step 7 (only those
# [Variables] lines, mode kept, idempotent, after a stop, unwritable: left
# as it was), the installer's copy of that code the same (BUSYBOX=path
# also runs it with BusyBox's sh and awk);
# ad5x-stock-copy keeping an old boot.img, writing only inside
# kiln-stock-backup/, and its room test (--space-check, the old copy's big
# files out first when short, never the only good boot.img).
# Kiln's data (--remove-kiln-data, --remove-prints, step 9): kept by
# default; removed only after the whole return, never after a refusal, a
# failed write, a stop or a power cut (and then on the next run); the stock
# copy, vendor/, bootloader/, recovery/touch-cal, the return's log and the
# print files kept (the print files gone too with --remove-prints); links
# never followed (outside targets untouched); nothing outside /data/ad5x,
# usershare untouched; refused with something mounted inside, /data not
# mounted, or print files kept behind a link; a part that can't be removed
# doesn't undo the return and a later run removes it; a leftover
# .kiln-removed removed.
#
# The .tgz is a small fake package encrypted with openssl and a test
# password; AD5X_FF_DECRYPT points at the real decryptor built for this
# machine (tools/test_ff_decrypt.sh builds it; FF_DECRYPT_BIN=PATH) with
# that password, else at an openssl stand-in.
#
# usage: tools/test_return_stock.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
TOOL=$REPO/buildroot/package/flashforge-x2600-recovery/bin/ad5x-return-stock
RLIB=$REPO/buildroot/package/flashforge-x2600-recovery/lib
SLIB=$REPO/buildroot/package/flashforge-x2600/lib
SH=$(command -v dash || echo /bin/sh)
SETSID=$(command -v setsid) || { echo "test_return_stock: needs setsid" >&2; exit 1; }
command -v openssl >/dev/null || { echo "test_return_stock: needs openssl" >&2; exit 1; }

T=$(mktemp -d)
# RS_KEEP=1 keeps the temp folder (debugging)
[ -n "${RS_KEEP:-}" ] && echo "test_return_stock: keeping $T" || trap 'rm -rf "$T"' EXIT
F=$T/fix S=$T/stub
mkdir -p "$F" "$S"

pass=0 fail=0
out=
check() {	# NAME CONDITION
	if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1))
	else echo "  FAIL $1"; fail=$((fail + 1)); [ -n "$out" ] && echo "$out" | sed 's/^/       | /' | tail -n 30; fi
}

# ------------------------------------------------------------ fixtures
python3 -I - "$F" <<'PY'
import hashlib, os, random, struct, sys, zlib
F = sys.argv[1]
rnd = random.Random(7)
def rb(n): return bytes(rnd.getrandbits(8) for _ in range(n))
def put(n, d):
    p = os.path.join(F, n); os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "wb").write(d)
parts = [("kernel", 2048, 16384), ("rootfs", 18432, 204800), ("kernel2", 223232, 16384),
         ("rootfs2", 239616, 204800), ("ota", 444416, 2048), ("usershare", 446464, 2097152),
         ("userdata", 2543616, 12238848)]
DDR = b"W634GU6QG-11" + rb(176)		# the stock DDR table, 188 bytes from its name
def gpt_crcs(m):	# the GPT's entries CRC, then its header CRC, as the header lays them out
    lba, n, esz = struct.unpack_from("<QII", m, 0x248)
    struct.pack_into("<I", m, 0x258, zlib.crc32(bytes(m[lba * 512:lba * 512 + n * esz])))
    hsz = struct.unpack_from("<I", m, 0x20c)[0]
    struct.pack_into("<I", m, 0x210, 0)
    struct.pack_into("<I", m, 0x210, zlib.crc32(bytes(m[0x200:0x200 + hsz])))
def first_mib(spl, length, ub):
    m = bytearray(rb(1 << 20))
    m[0:4] = b"INGE"; m[4:8] = struct.pack("<I", length); m[8:256] = rb(248)
    m[0x1fe:0x200] = b"\x55\xaa"
    m[0x200:0x4400] = bytes(0x4200)
    h = b"EFI PART" + struct.pack("<IIIIQQQQ16sQII", 0x10000, 92, 0, 0, 1,
        15269887, 34, 15269854, rb(16), 2, 128, 128)
    m[0x200:0x200 + len(h)] = h
    for i, (n, s, z) in enumerate(parts):
        e = rb(32) + struct.pack("<QQQ", s, s + z - 1, 0) + n.encode("utf-16-le").ljust(72, b"\0")
        m[0x400 + i * 128:0x400 + (i + 1) * 128] = e
    gpt_crcs(m)
    m[0x4400:0xa400] = spl
    m[0xa400:0xa400 + len(ub)] = ub
    assert len(m) == 1 << 20
    return m
def spl_img(kiln):
    s = bytearray(b"\xff" * 0x6000)
    s[0:8] = b"LPSM" + struct.pack("<I", 27 if kiln else 0x23)
    s[0x800:0x3000] = rb(0x2800)
    if kiln: s[0x3000:0x5800] = rb(0x2800)	# its code past half the range: a half write is mixed
    if kiln:
        s[0x900:0x920] = b"U-Boot SPL 2026.10-kiln (test)\0\0"
        s[0x1000:0x1008] = b"KILNCLK\0"
        s[0x1200:0x1200 + 188] = DDR
    else:
        b = b"\0U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)\0"
        s[0x2e00:0x2e00 + len(b)] = b
        s[0x2400:0x2400 + 188] = DDR
    return bytes(s)
def uimage(body, name, load=0x80F00000, os_=5):
    h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1700000000, len(body), load, load,
                    zlib.crc32(body), os_, 5, 2, 0, name)
    return h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:] + body
ffub = rb(0x2ae40)			# Flashforge's raw U-Boot (no uImage)
ffub = b"\x00\x00\x00\x10" + ffub[4:]
boot = first_mib(spl_img(False), 0x4600, ffub)
put("boot.img", bytes(boot))
kub = uimage(rb(20000), b"Kiln U-Boot 2026.10 test", load=0x80100000, os_=17)
kiln = bytearray(boot)
kiln[4:8] = struct.pack("<I", 0x3600)
kiln[0x4400:0xa400] = spl_img(True)
put("kiln-spl.img", bytes(kiln))		# Kiln's SPL, Flashforge's U-Boot bytes behind it
kiln[0xa400:0xa400 + len(kub)] = kub
put("kiln-uboot.img", bytes(kiln))		# Kiln's SPL and Kiln's U-Boot (step 4/5)
put("kub.img", kub)
# another printer's first MiB (other GPT GUIDs: differs outside Kiln's ranges)
other = bytearray(boot); other[0x400:0x410] = rb(16); gpt_crcs(other); put("boot-other.img", bytes(other))
# the same printer, its GPT entries at LBA 32 (0x4000-0x43FF) with a copy
# left at LBA 2, as a board restored over USB has them (#68), and a dump
# whose entries no longer match the header's CRC
lba32 = bytearray(boot); struct.pack_into("<QI", lba32, 0x248, 32, 8)
lba32[0x4000:0x4400] = lba32[0x400:0x800]; gpt_crcs(lba32); put("boot-lba32.img", bytes(lba32))
k32 = bytearray(lba32); k32[4:8] = struct.pack("<I", 0x3600); k32[0x4400:0xa400] = spl_img(True)
k32[0xa400:0xa400 + len(kub)] = kub; put("kiln-lba32.img", bytes(k32))
bad = bytearray(boot); bad[0x420] ^= 1; put("boot-ecrc.img", bytes(bad))
# the same printer, another DDR table (a board built otherwise)
odd = bytearray(boot); odd[0x4400 + 0x2400 + 20] ^= 0xff; put("boot-ddr.img", bytes(odd))
# a printer with the 2025 00437 SPL (made up: no Flashforge bytes): one DDR
# table per chip by name at 0x8FA8/0x9080/0x9158/0x9230, none called
# W634GU6QG-11; and that printer after Kiln's boot loader
s437 = bytearray(spl_img(False))
s437[0x2400:0x2400 + 188] = rb(188)
b437 = b"\0U-Boot SPL 2013.07-00437-gtest-dirty (Nov 11 2025 - 18:29:19)\0"
s437[0x2e00:0x2e00 + len(b437)] = b437
T437 = {}
for o, n in ((0x8FA8, b"X2600M-DDR2"), (0x9080, b"X2600E-DDR3"), (0x9158, b"X2600H-DDR3L"), (0x9230, b"X2600N-DDR3")):
    T437[n] = n.ljust(32, b"\0") + rb(184)
    s437[o - 0x4400:o - 0x4400 + 216] = T437[n]
assert b"W634GU6QG-11" not in s437
b437m = bytearray(boot); b437m[0x4400:0xa400] = s437
put("boot-437.img", bytes(b437m))
k437 = bytearray(b437m); k437[4:8] = struct.pack("<I", 0x3600); k437[0x4400:0xa400] = spl_img(True)
k437[0xa400:0xa400 + len(kub)] = kub
put("kiln437-uboot.img", bytes(k437))
# Kiln's SPL carrying a table called X2600H-DDR3L too: the same bytes as
# the 00437 SPL's, or other ones
for name, tab in (("kiln437-h-same.img", T437[b"X2600H-DDR3L"][:188]), ("kiln437-h-other.img", b"X2600H-DDR3L".ljust(32, b"\0") + rb(156))):
    k = bytearray(k437); k[0x4400 + 0x1400:0x4400 + 0x1400 + 188] = tab; put(name, bytes(k))
o437 = bytearray(b437m); o437[0x400:0x410] = rb(16); gpt_crcs(o437); put("boot-437-other.img", bytes(o437))
def sqfs(marker, n):
    d = bytearray(rb(n)); d[0:4] = b"hsqs"; d[40:48] = struct.pack("<Q", n - 333)
    d[100:100 + len(marker)] = marker
    return bytes(d)
put("stock-root.img", sqfs(b"STOCKROOT", 300000))
put("stock-root2.img", sqfs(b"STOCKROOT", 280000))	# another stock version
put("kiln-root.img", sqfs(b"KILNROOT", 400000))
put("recovery-root.img", sqfs(b"RECOVERYROOT", 200000))
sk = uimage(rb(60000), b"Linux-5.10.186+")
put("stock-kernel.uimg", sk)
put("stock-kernel-part.img", sk + bytes(8 * 1048576 - len(sk)))	# a whole p1 copy
put("stock-kernel2.uimg", uimage(rb(64000), b"Linux-5.10.186+"))
put("k66.uimg", uimage(rb(70000), b"Linux-6.6-ad5x"))
bk = bytearray(sk); bk[30000] ^= 1; put("bad-kernel.uimg", bytes(bk))
# ota: the flag on slot A, U-Boot's settings/state/records, the boot traces
o = bytearray(1 << 20)
o[0:11] = b"ota:kernel\n"
o[0x10000:0x10010] = b"main boot trace\n"; o[0x20000:0x20014] = b"recovery boot trace\n"
o[0x80000:0x80100] = rb(256); o[0x88000:0x88100] = rb(256)
st = b"kiln-uboot-state 1\ntries 0\n"; o[0x90000:0x90000 + len(st)] = st
rc = b"kiln-uboot-records 1\nx 1\n"; o[0x90200:0x90200 + len(rc)] = rc
assert len(o) == 1 << 20
put("ota.img", bytes(o))
# after a boot loader upgrade from a longer U-Boot: kub over the old one,
# its tail cleared to boot.img's (what ad5x-bootloader-install leaves: the
# same as kiln-uboot.img), or left there (what it must not leave)
kold = uimage(rb(60000), b"Kiln U-Boot 2026.10 old", load=0x80100000, os_=17)
lo = bytearray(kiln); lo[0xa400:0xa400 + len(kold)] = kold; lo[0xa400:0xa400 + len(kub)] = kub
put("kiln-leftover.img", bytes(lo))
PY
[ -f "$F/ota.img" ] || { echo "test_return_stock: fixtures failed" >&2; exit 1; }
cd "$F" && sha256sum boot.img > boot.img.sha256 && cd - >/dev/null || exit 1

# A fake Flashforge package: kernel-2.0.1.tar.xz (a plain tar, as Flashforge
# ships it) with md5sum.list, ota_kernel/ota_config.in, ota_v1 (ota_update.in,
# the kernel in one chunk, the root in two, their md5 lists), the SD-NAND
# folder, other parts; encrypted as Flashforge does (openssl des3, MD5 key
# derivation, salt) with a test password. mkpkg OUT [damage]
echo "kiln-test-password" > "$T/testpw"
echo "another-password" > "$T/otherpw"
mkpkg() {
	local w=$T/pkg.$$ k r km rm1 rm2
	rm -rf "$w"; mkdir -p "$w/k/ota_kernel/ota_v1" "$w/k/ota_kernel_sd/ota_v1" "$w/o"
	k=$F/stock-kernel2.uimg r=$F/stock-root2.img
	km=$(md5sum < "$k" | cut -d' ' -f1); rm1=$(md5sum < "$r" | cut -d' ' -f1)
	cp "$k" "$w/k/ota_kernel/ota_v1/xImage.0000.$km"
	head -c 131072 "$r" > "$w/k/ota_kernel/ota_v1/rootfs.squashfs.0000.$rm1"
	tail -c +131073 "$r" > "$w/k/ota_kernel/ota_v1/rootfs.squashfs.0001.$rm1"
	md5sum < "$k" | cut -d' ' -f1 > "$w/k/ota_kernel/ota_v1/ota_md5_xImage.$km"
	{ md5sum < "$w/k/ota_kernel/ota_v1/rootfs.squashfs.0000.$rm1" | cut -d' ' -f1
	  md5sum < "$w/k/ota_kernel/ota_v1/rootfs.squashfs.0001.$rm1" | cut -d' ' -f1; } > "$w/k/ota_kernel/ota_v1/ota_md5_rootfs.squashfs.$rm1"
	printf 'ota_version=1\n\nimg_type=kernel\nimg_name=xImage\nimg_size=%s\nimg_md5=%s\n\nimg_type=rootfs\nimg_name=rootfs.squashfs\nimg_size=%s\nimg_md5=%s\n' \
		"$(wc -c < "$k")" "$km" "$(wc -c < "$r")" "$rm1" > "$w/k/ota_kernel/ota_v1/ota_update.in"
	: > "$w/k/ota_kernel/ota_v1/ota_v1.ok"
	printf 'current_version=1\n' > "$w/k/ota_kernel/ota_config.in"
	cp "$F/stock-kernel.uimg" "$w/k/ota_kernel_sd/ota_v1/xImage.0000.sd"
	printf 'current_version=1\n' > "$w/k/ota_kernel_sd/ota_config.in"
	echo 'echo run' > "$w/k/run.sh"
	case "${2:-}" in
	badchunk) printf 'XX' | dd of="$w/k/ota_kernel/ota_v1/rootfs.squashfs.0001.$rm1" bs=1 seek=500 conv=notrunc 2>/dev/null ;;
	esac
	(cd "$w/k" && find . -type f ! -name md5sum.list | sort | xargs md5sum > md5sum.list)
	case "${2:-}" in
	badchunk) # the list made after the damage: the per-chunk md5 list catches it
		;;
	badlist) printf 'X' | dd of="$w/k/ota_kernel/ota_v1/xImage.0000.$km" bs=1 seek=300 conv=notrunc 2>/dev/null ;;
	esac
	(cd "$w/k" && tar -cf "$w/o/kernel-2.0.1.tar.xz" .)
	# a package whose kernel part really is xz-compressed
	[ "${2:-}" = xz ] && xz -c "$w/o/kernel-2.0.1.tar.xz" > "$w/x" && mv "$w/x" "$w/o/kernel-2.0.1.tar.xz"
	head -c 5000 /dev/urandom > "$w/o/software-3.1.0.tar.xz"
	echo '#!/bin/sh' > "$w/o/flashforge_init.sh"
	[ "${2:-}" = nokernel ] && rm "$w/o/kernel-2.0.1.tar.xz"
	(cd "$w/o" && tar -cf "$w/pkg.tar" .)
	pw=$T/testpw; [ "${2:-}" = otherpw ] && pw=$T/otherpw
	openssl des3 -md md5 -salt -pass "file:$pw" -in "$w/pkg.tar" -out "$1" 2>/dev/null
	rm -rf "$w"
}
mkpkg "$F/AD5X-9.9.9-test.tgz"
for d in badchunk badlist nokernel otherpw xz; do mkpkg "$F/AD5X-$d.tgz" $d; done
[ "$(head -c 8 "$F/AD5X-9.9.9-test.tgz")" = Salted__ ] || { echo "test_return_stock: package fixture failed" >&2; exit 1; }

# The decryptor: the real one (FF_DECRYPT_BIN) with the test password, else openssl
if [ -n "${FF_DECRYPT_BIN:-}" ] && [ -x "$FF_DECRYPT_BIN" ]; then
	printf '#!/bin/sh\nexec %s -p %s\n' "$FF_DECRYPT_BIN" "$T/testpw" > "$S/ffdec"
	echo "decryptor: $FF_DECRYPT_BIN"
else
	printf '#!/bin/sh\nexec openssl des3 -d -md md5 -salt -pass file:%s 2>/dev/null\n' "$T/testpw" > "$S/ffdec"
	echo "decryptor: openssl stand-in (FF_DECRYPT_BIN unset)"
fi
chmod 755 "$S/ffdec"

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
exit 0
EOF
# mv: the real one; one whose arguments contain STUB_MV_FAIL fails (a part
# of Kiln's data that can't be removed, even as root)
stub mv <<'EOF'
[ -n "${STUB_MV_FAIL:-}" ] && case "$*" in *"$STUB_MV_FAIL"*) echo "mv: test failure" >&2; exit 1 ;; esac
exec "$STUB_REALMV" "$@"
EOF
# unsquashfs -l FILE: a stock root lists /etc/ota_bin, a Kiln image its release file
stub unsquashfs <<'EOF'
f=; for a in "$@"; do f=$a; done
[ -n "${STUB_UNSQ_ANY:-}" ] && { printf 'squashfs-root\nsquashfs-root/etc/ota_bin/ota_local_method.sh\n'; exit 0; }
if grep -q STOCKROOT "$f"; then printf 'squashfs-root\nsquashfs-root/etc\nsquashfs-root/etc/ota_bin\nsquashfs-root/etc/ota_bin/ota_local_method.sh\n'
elif grep -q KILNROOT "$f"; then printf 'squashfs-root\nsquashfs-root/etc\nsquashfs-root/etc/ota_bin\nsquashfs-root/etc/ad5x-release\n'
else printf 'squashfs-root\n'; fi
EOF
# mount [-t T] [-o O] DEV DIR: DIR becomes a link to what DEV shows
stub mount <<'EOF'
dev= dir=
case " $* " in *" remount,"*) echo "mount $*" >> "$STUB_LOG.mount"; exit 0 ;; esac
for a in "$@"; do dev=$dir; dir=$a; done
[ -n "${STUB_MOUNT_FAIL:-}" ] && case "$dev" in *$STUB_MOUNT_FAIL) exit 32 ;; esac
case "$dev" in
*p6) tgt=$STUB_USERSHARE ;;
*p2|*p4) tgt=$STUB_ROOT/view.${dev##*/}; rm -rf "$tgt"; mkdir -p "$tgt/etc"
	if grep -q STOCKROOT "$dev"; then mkdir -p "$tgt/etc/ota_bin"; : > "$tgt/etc/ota_bin/ota_local_method.sh"
	elif grep -q RECOVERYROOT "$dev"; then echo rec > "$tgt/etc/ad5x-release"; : > "$tgt/etc/ad5x-recovery"
	elif grep -q KILNROOT "$dev"; then echo "Kiln OS test" > "$tgt/etc/ad5x-release"; fi ;;
*) exit 32 ;;
esac
rmdir "$dir" 2>/dev/null || rm -f "$dir"
ln -s "$tgt" "$dir"
echo "mount $dev" >> "$STUB_LOG.mount"
EOF
stub umount <<'EOF'
[ -L "$1" ] && rm -f "$1" && mkdir -p "$1"
exit 0
EOF
# df: the real one, or with STUB_DF_KB that many KiB free wherever asked
stub df <<'EOF'
[ -z "${STUB_DF_KB:-}" ] && exec "$STUB_REALDF" "$@"
echo "Filesystem 1K-blocks Used Available Use% Mounted on"
echo "/dev/fake 99999999 0 $STUB_DF_KB 0% /"
EOF
# dd: the real one; for writes to the fake eMMC (of= under the fake /dev)
# whose arguments contain the text:
#   STUB_DD_KILL  half of it, then SIGKILL to the process group (power cut)
#   STUB_DD_FAIL  nothing, exit 1
#   STUB_DD_CORRUPT  write, then garble 16 bytes at the start of the write
#   STUB_DD_CORRUPT_ONCE  the same, the first such write only
stub dd <<'EOF'
dev=0 args=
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
c=
[ -n "${STUB_DD_CORRUPT:-}" ] && m "$STUB_DD_CORRUPT" && c=1
if [ -n "${STUB_DD_CORRUPT_ONCE:-}" ] && m "$STUB_DD_CORRUPT_ONCE" && [ ! -f "$STUB_LOG.once" ]; then
	c=1; : > "$STUB_LOG.once"
fi
if [ -n "$c" ]; then
	o= s=0 b=512
	for a in "$@"; do case "$a" in of=*) o=${a#of=} ;; seek=*) s=${a#seek=} ;; bs=*) b=${a#bs=} ;; esac; done
	printf 'GARBLED-GARBLED!' | "$STUB_REALDD" of="$o" bs=1 seek=$((s * b)) conv=notrunc 2>/dev/null
fi
exit 0
EOF

# ------------------------------------------------------------ the fake printer
R=$T/root
export STUB_ROOT=$R STUB_LOG=$T/dd.log STUB_REALDD=$(command -v dd) STUB_REALMV=$(command -v mv) STUB_USERSHARE=$R/usershare STUB_REALDF=$(command -v df)
export AD5X_RECOVERY_LIB=$RLIB AD5X_LIB=$SLIB AD5X_FF_DECRYPT=$S/ffdec AD5X_TEST=1
export AD5X_SYS=$R/sys AD5X_DEV=$R/dev AD5X_CMDLINE=$R/cmdline AD5X_MOUNTS=$R/mounts AD5X_MEMINFO=$R/meminfo
export AD5X_DATA=$R/data AD5X_RUN=$R/run AD5X_ROOT=$R/rootfs TMPDIR=$T/tmp
export PATH=$S:$PATH
mkdir -p "$T/tmp"
fresh() {	# DISK [ub]: a printer on the recovery OS, Kiln OS in slot B
	rm -rf "$R" "$STUB_LOG"*
	mkdir -p "$R/sys/devices/mmcblk0" "$R/sys/class/block" "$R/dev" "$R/run" "$R/rootfs/etc" \
		"$R/data/ad5x/stock" "$R/data/ad5x/install" "$R/data/ad5x/mcu" "$R/usershare/PROGRAM/control/1.1.1" \
		"$R/usershare/PROGRAM/control/1.0.9"
	: > "$R/rootfs/etc/ad5x-recovery"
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
	ln -s ../../devices/mmcblk0 "$R/sys/class/block/mmcblk0"
	cp "$F/${1:-kiln-uboot.img}" "$R/dev/mmcblk0"
	truncate -s 2M "$R/dev/mmcblk0"
	"$STUB_REALDD" if="$F/k66.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/recovery-root.img" of="$R/dev/mmcblk0p2" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/k66.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/kiln-root.img" of="$R/dev/mmcblk0p4" conv=notrunc 2>/dev/null
	"$STUB_REALDD" if="$F/ota.img" of="$R/dev/mmcblk0p5" conv=notrunc 2>/dev/null
	echo "console=ttyS0,115200n8 root=/dev/mmcblk0p2 rootwait ro ad5x.uboot=1 ad5x.kernel=own" > "$R/cmdline"
	printf '/dev/root / squashfs ro 0 0\n/dev/mmcblk0p7 %s/data ext4 rw 0 0\n' "$R" > "$R/mounts"
	# the stock copy the installer saved, and this printer's first MiB
	cp "$F/stock-root.img" "$R/data/ad5x/stock/rootfs.squashfs"
	cp "$F/stock-kernel-part.img" "$R/data/ad5x/stock/kernel.img"
	(cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS)
	echo "stock system saved by ad5x-install.sh (test)" > "$R/data/ad5x/stock/MANIFEST.txt"
	cp "$F/boot.img" "$F/boot.img.sha256" "$R/data/ad5x/stock/"
	echo "Flashforge's boot loader: U-Boot SPL 2013.07-00190-gtest-dirty" > "$R/data/ad5x/stock/boot.img.info"
	echo "state=done" > "$R/data/ad5x/install/state"
	echo 1 > "$R/data/ad5x/mcu/eboard"
	: > "$R/usershare/PROGRAM/control/1.1.1/AD5X.bin"; : > "$R/usershare/PROGRAM/control/1.0.9/AD5X.bin"
	echo ifscommand > "$R/usershare/PROGRAM/control/1.1.1/IFSCommand"; echo ifscommand > "$R/usershare/PROGRAM/control/1.0.9/IFSCommand"
}
nostock() { rm -rf "$R/data/ad5x/stock"; }
stick() {	# a USB stick at run/usb/sda1, with ... (DIR or FILE from $F, or a made folder)
	mkdir -p "$R/run/usb/sda1"
	grep -q ' /run/usb/sda1\| '"$R"'/run/usb/sda1 ' "$R/mounts" ||
		echo "/dev/sda1 $R/run/usb/sda1 vfat rw 0 0" >> "$R/mounts"
}
# The boot flag is written as stock writes it (echo > the ota partition),
# which truncates a file standing in for it: its size is put back after
# each run (zeros: the boot traces are checked before the flag is written)
regrow() { [ -f "$R/dev/mmcblk0p5" ] && truncate -s 1048576 "$R/dev/mmcblk0p5"; }
# Flashforge's boot loader goes back by default when boot.img is found
# (fresh has one). The sections about the rest of the return test it with
# Kiln's SPL staying, as before that default: run and runk add
# --keep-kiln-spl unless the call names a boot loader option, or KEEP is
# empty ("KEEP= run ...", the sections on the default and the choice)
KEEP=1
spl_opt() {
	case " $* " in
	*" --flashforge-spl "*|*" --keep-kiln-spl "*|*" --status "*|*" --forget "*) ;;
	*) [ -n "$KEEP" ] && echo --keep-kiln-spl ;;
	esac
	return 0
}
run() { out=$("$SH" "$TOOL" $(spl_opt "$@") "$@" 2>&1); rc=$?; regrow; }
# runk: in its own process group (a power cut kills it there); after it, as
# after a power cut, /run is empty again (the lock)
runk() { out=$("$SETSID" -w "$SH" "$TOOL" $(spl_opt "$@") "$@" 2>&1); rc=$?; regrow; rm -rf "$R/run/return-stock.lock"; }
sha() { sha256sum < "$1" | cut -d' ' -f1; }
sha_n() { head -c "$2" "$1" | sha256sum | cut -d' ' -f1; }
range() { tail -c +$(($2 + 1)) "$1" | head -c "$3"; }
flag() { head -c 11 "$R/dev/mmcblk0p5" | tr -d '\0\n'; }
zero() { [ -z "$(range "$1" "$2" "$3" | tr -d '\000' | head -c 1)" ]; }
same() { cmp -s <(range "$1" "$3" "$4") <(range "$2" "$3" "$4"); }
SR=$F/stock-root.img SK=$F/stock-kernel.uimg
RLEN=$(( ( $(od -An -t u8 -j 40 -N 8 "$SR" | tr -d ' ') + 4095) / 4096 * 4096 ))
[ "$RLEN" -le "$(wc -c < "$SR")" ] || RLEN=$(wc -c < "$SR")
KLEN=$(wc -c < "$SK")
UBEND=$(( 41984 + ($(wc -c < "$F/kub.img") + 511) / 512 * 512 ))
# the end state of a return on Kiln's SPL without boot.img's U-Boot bytes
end_zeroed() {	# NAME
	check "$1: U-Boot's sectors zeroed" "zero '$R/dev/mmcblk0' 41984 $((UBEND - 41984))"
	check "$1: nothing else of the first MiB changed" "same '$R/dev/mmcblk0' '$F/kiln-uboot.img' 0 41984 && same '$R/dev/mmcblk0' '$F/kiln-uboot.img' $UBEND $((1048576 - UBEND))"
	end_common "$1"
}
end_common() {
	check "$1: rootfs2 holds the stock root" "[ \$(sha_n '$R/dev/mmcblk0p4' $RLEN) = \$(sha_n '$SR' $RLEN) ]"
	check "$1: kernel2 holds the stock kernel" "cmp -s -n $KLEN '$SK' '$R/dev/mmcblk0p3'"
	check "$1: kernel (p1) keeps Kiln's 6.6" "cmp -s -n \$(wc -c < '$F/k66.uimg') '$F/k66.uimg' '$R/dev/mmcblk0p1'"
	check "$1: ota 0x80000-0x903FF zeroed" "zero '$R/dev/mmcblk0p5' 524288 66560"
	check "$1: boot flag on slot B" "[ \"\$(flag)\" = ota:kernel2 ]"
	check "$1: board update armed (newest control folder)" "[ -f '$R/usershare/PROGRAM/control/1.1.1/Update' ] && [ -f '$R/usershare/PROGRAM/control/1.1.1/UpdateM' ] && [ ! -f '$R/usershare/PROGRAM/control/1.0.9/Update' ]"
	check "$1: stock's IFS step off there (IFSCommand renamed, issue #124)" "[ ! -e '$R/usershare/PROGRAM/control/1.1.1/IFSCommand' ] && grep -qx ifscommand '$R/usershare/PROGRAM/control/1.1.1/IFSCommand.kiln-skip' && [ -f '$R/usershare/PROGRAM/control/1.0.9/IFSCommand' ]"
	check "$1: eboard record dropped, install state returned" "[ ! -f '$R/data/ad5x/mcu/eboard' ] && grep -qx state=returned '$R/data/ad5x/install/state'"
	check "$1: record done" "grep -qx state=done '$R/data/ad5x/return-stock/state'"
	check "$1: usershare unmounted" "[ ! -L '$R/run/return-stock-usershare' ] && [ ! -L '$R/run/return-stock-us-rw' ]"
}
nothing_written() {	# NAME
	check "$1: nothing written" "[ ! -s '$STUB_LOG' ] && cmp -s '$R/dev/mmcblk0p5' '$F/ota.img' && [ ! -e '$R/data/ad5x/return-stock/state' ]"
}

echo "== checks and the plan"
fresh
run --check
[ -n "${RS_FIRST_ONLY:-}" ] && { echo "$out"; exit 0; }
check "dry run: exit 2" "[ $rc = 2 ]"
check "dry run: source is the stock copy" "echo \"\$out\" | grep -q '^source: the stock copy saved on this printer'"
check "dry run: target names Kiln's SPL" "echo \"\$out\" | grep -q '^target: Flashforge.s firmware in the main slot, started by Kiln.s boot loader'"
check "dry run: codes for the screen: source_kind stock, no source_file, target_kind kiln-spl" "echo \"\$out\" | grep -qx 'source_kind: stock' && ! echo \"\$out\" | grep -q '^source_file:' && echo \"\$out\" | grep -qx 'target_kind: kiln-spl'"
check "dry run: Flashforge's SPL offered" "echo \"\$out\" | grep -q '^spl_option: yes'"
check "dry run: plan lists the steps" "echo \"\$out\" | grep -q '1. Kiln.s U-Boot out of 0xA400' && echo \"\$out\" | grep -q '8. boot flag -> slot B' && ! echo \"\$out\" | grep -q '5. kernel (p1)'"
nothing_written "dry run"
run
check "no option = --check" "[ $rc = 2 ]"
run --yes --dry-run
check "--dry-run wins over --yes" "[ $rc = 2 ] && ! grep -q . '$STUB_LOG' 2>/dev/null"

echo "== refusals (nothing written)"
fresh; STUB_UID=1000 run --yes
check "not root: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  not root'"; nothing_written "not root"
fresh; rm "$R/rootfs/etc/ad5x-recovery"; run --yes
check "not the recovery OS: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'not the recovery OS'"; nothing_written "main OS"
fresh; sed -i 's/mmcblk0p2/mmcblk0p4/' "$R/cmdline"; run --yes
check "slot B: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'not the recovery OS in slot A'"
fresh; STUB_BUSY=ad5x-swu-apply run --yes
check "an update running: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'busy: ad5x-swu-apply'"; nothing_written "busy"
fresh; rm "$R/run/auto.done"; run --yes
check "start-up actions running: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'start-up-actions'"
fresh; rm "$R/run/auto.done"; mkdir -p "$R/data/ad5x/recovery"; : > "$R/data/ad5x/recovery/noauto"; run --check
check "noauto: no start-up actions to wait for" "[ $rc = 2 ]"
fresh; echo 1 > "$R/sys/devices/mmcblk0/ro"; run --yes
check "disk read-only: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'read-only: mmcblk0'"
fresh; echo "$R/dev/mmcblk0p4 /mnt squashfs ro 0 0" >> "$R/mounts"; run --yes
check "rootfs2 mounted: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'mounted: mmcblk0p4'"
fresh; echo 223240 > "$R/sys/devices/mmcblk0/mmcblk0p3/start"; run --yes
check "kernel2 moved: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'kernel2 is at 223240'"; nothing_written "moved"
fresh; echo 12000000 > "$R/sys/devices/mmcblk0/mmcblk0p7/size"; run --check
check "userdata of another size: fine (only its start counts)" "[ $rc = 2 ]"
fresh; printf "NOTHING" | "$STUB_REALDD" of="$R/dev/mmcblk0" bs=1 seek=$((17408 + 0x1000)) conv=notrunc 2>/dev/null; run --yes
check "no known boot loader: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'neither Kiln.s nor Flashforge.s boot loader'"
fresh; "$STUB_REALDD" if=/dev/zero of="$R/dev/mmcblk0p1" bs=4096 count=1 conv=notrunc 2>/dev/null; run --yes
check "slot A's kernel broken: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'fix the recovery OS first'"; nothing_written "slot A broken"
fresh; nostock; run --yes
check "no source: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no Flashforge stock files found' && echo \"\$out\" | grep -q 'AD5X-\*.tgz'"; nothing_written "no source"
fresh; echo damaged >> "$R/data/ad5x/stock/rootfs.squashfs"; run --yes
check "damaged stock copy: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'rootfs.squashfs is damaged'"
fresh; cp "$F/kiln-root.img" "$R/data/ad5x/stock/rootfs.squashfs"; (cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS); run --yes
check "a Kiln OS root as stock: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'Kiln OS image, not stock'"
fresh; cp "$F/k66.uimg" "$R/data/ad5x/stock/kernel.img"; (cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS); run --yes
check "Kiln's kernel as stock: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'not Flashforge.s Linux-5.10'"
fresh; cp "$F/bad-kernel.uimg" "$R/data/ad5x/stock/kernel.img"; (cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS); run --yes
check "a kernel with a bad data CRC: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'header or data CRC'"
fresh; cp "$F/boot-other.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); run --yes --flashforge-spl
check "--flashforge-spl, another printer's boot.img: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no matching boot.img' && echo \"\$out\" | grep -q '^spl_option: no'"; nothing_written "other boot.img"
fresh; cp "$F/boot-ddr.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); run --check --flashforge-spl
check "--flashforge-spl, another DDR table: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no matching boot.img'"
fresh; cp "$F/boot-ecrc.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); run --check --flashforge-spl
check "--flashforge-spl, boot.img's GPT entries not matching its CRC: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no matching boot.img'"
fresh; echo bad > "$R/data/ad5x/stock/boot.img.sha256"; run --check
check "boot.img not matching its sha256: not offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: no'"
fresh; run --bogus
check "unknown option: exit 1" "[ $rc = 1 ]"

echo "== Flashforge's SPL back on a board with the 00437 SPL (DDR tables by name)"
x2600h() { echo "console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p2 rootwait ro ad5x.uboot=1 ad5x.kernel=own" > "$R/cmdline"; printf 'MemTotal:         480160 kB\n' > "$R/meminfo"; }
fresh437() {	# DISK: that disk, this printer's 00437 boot.img saved
	fresh "${1:-kiln437-uboot.img}"
	cp "$F/boot-437.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256)
	echo "Flashforge's boot loader: U-Boot SPL 2013.07-00437-gtest-dirty" > "$R/data/ad5x/stock/boot.img.info"
}
fresh437; x2600h; run --check
check "00437, X2600H: its X2600H-DDR3L table found by name, Flashforge's SPL offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
run --yes --flashforge-spl
check "00437, X2600H: --flashforge-spl puts the printer's own first MiB back byte for byte" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot-437.img' && [ \"\$(flag)\" = ota:kernel2 ]"
fresh437; x2600h; rm "$R/data/ad5x/stock/boot.img.sha256"; run --check --flashforge-spl
check "00437 boot.img without its sha256 file: not offered (only its own copy counts)" "[ $rc = 1 ] && echo \"\$out\" | grep -q '^spl_option: no' && echo \"\$out\" | grep -q 'no matching boot.img'"
fresh437; run --check
check "00437, chip unknown (no MemTotal): not offered, nothing to pick a table by" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: no'"
fresh437; echo "console=ttyS0,115200n8 mem=236M@0x0 root=/dev/mmcblk0p2 rootwait ro ad5x.uboot=1" > "$R/cmdline"; printf 'MemTotal:         226304 kB\n' > "$R/meminfo"; run --check
check "00437, X2600E: its X2600E-DDR3 table found, offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
fresh437; x2600h; cp "$F/boot-437-other.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); run --check --flashforge-spl
check "00437, another printer's boot.img: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no matching boot.img'"
nothing_written "00437, other boot.img"
fresh437 kiln437-h-same.img; x2600h; run --check
check "00437, Kiln's SPL with an X2600H-DDR3L table of the same bytes: offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
fresh437 kiln437-h-other.img; x2600h; run --check
check "00437, Kiln's SPL with an X2600H-DDR3L table of other bytes: not offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: no'"
# an X2600H in Kiln OS's standard memory (no bank, about 240000 kB):
# Kiln's U-Boot says ad5x.ram=512, and it stays an X2600H
x2600h_std() { echo "console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p2 rootwait ro ad5x.uboot=1 ad5x.kernel=own ad5x.ram=512 ad5x.memmode=standard" > "$R/cmdline"; printf 'MemTotal:         240500 kB\n' > "$R/meminfo"; }
fresh437; x2600h_std; run --check
check "00437, X2600H in standard memory (ad5x.ram=512): its X2600H-DDR3L table, offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
fresh437 kiln437-h-other.img; x2600h_std; run --check
check "00437, X2600H in standard memory, Kiln's SPL's X2600H-DDR3L table of other bytes: not offered (the H table compared)" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: no'"
fresh437 kiln437-h-other.img; x2600h_std; sed -i 's/ ad5x.ram=512//' "$R/cmdline"; run --check
check "  the same without ad5x.ram= (the rule from before): taken for an X2600E, offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
fresh; x2600h; run --check
check "00190 with the chip known: offered as before" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
fresh; x2600h; cp "$F/boot-ddr.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); run --check
check "00190, another W634GU6QG-11 table, chip known: still not offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: no'"

echo "== the return (stock copy on /data, Kiln's U-Boot at 0xA400, boot.img)"
fresh
run --yes
check "--yes: done" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done. Switch the printer off and on'"
check "U-Boot range is boot.img's again (Flashforge's unused bytes)" "same '$R/dev/mmcblk0' '$F/boot.img' 41984 $((1048576 - 41984))"
check "Kiln's SPL kept, GPT never written" "same '$R/dev/mmcblk0' '$F/kiln-uboot.img' 0 41984"
end_common "boot.img"
check "U-Boot's header sector written first" "[ \"\$(grep -m1 'of=/dev/mmcblk0 ' '$STUB_LOG')\" = 'dd if=/data/ad5x/stock/boot.img of=/dev/mmcblk0 bs=512 skip=82 seek=82 count=1 conv=notrunc,fsync' ]"
check "kernel2: zeroed, body, header last" "grep 'of=/dev/mmcblk0p3' '$STUB_LOG' | sed 's/ conv.*//' | tr '\n' '|' | grep -qx 'dd if=/dev/zero of=/dev/mmcblk0p3 bs=4096 count=1|dd if=/data/ad5x/stock/kernel.img of=/dev/mmcblk0p3 bs=4096 skip=1 seek=1 count=[0-9]*|dd if=/data/ad5x/stock/kernel.img of=/dev/mmcblk0p3 bs=4096 count=1|'"
check "order: 0xA400, ota, rootfs2, kernel2" "grep -o 'of=/dev/mmcblk0p*[0-9]* ' '$STUB_LOG' | uniq | tr -d ' ' | tr '\n' ' ' | grep -qx 'of=/dev/mmcblk0 of=/dev/mmcblk0p5 of=/dev/mmcblk0p4 of=/dev/mmcblk0p3 '"
check "boot trace lines" "grep -q 'return-stock: started' '$STUB_LOG.boot' && grep -q 'return-stock: done' '$STUB_LOG.boot'"
check "progress lines for the screen, with their codes (recovery-ui/src/progress.c)" "echo \"\$out\" | grep -qx '@progress 100 \\[done\\] Done' && echo \"\$out\" | grep -qx '@progress 2 \\[checking\\] Checking' && echo \"\$out\" | grep -q '^@progress [0-9]* \\[rs_step3\\] Step 3: rootfs2' && echo \"\$out\" | grep -qx \"@progress 30 \\\\[rs_root\\\\] Writing Flashforge's root (slot B)\""
check "progress lines stay out of the log" "! grep -q '@progress' '$R/data/ad5x/return-stock/log'"
check "log on /data" "grep -q 'result: done' '$R/data/ad5x/return-stock/log'"
run --yes
check "again: nothing to do" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'result: done: Flashforge.s stock system is in slot B'"
run --status
check "--status: stock on Kiln's boot loader" "echo \"\$out\" | grep -q '^state: stock on kiln.s boot loader' && echo \"\$out\" | grep -q 'slot B: kernel2 stock, rootfs2 stock'"

echo "== without boot.img: U-Boot zeroed, header first"
fresh; rm "$R/data/ad5x/stock/boot.img"
run --yes
check "done" "[ $rc = 0 ]"
end_zeroed "no boot.img"
check "header sector zeroed before the body" "grep 'of=/dev/mmcblk0 ' '$STUB_LOG' | head -n 2 | tr '\n' '|' | grep -qx 'dd if=/dev/zero of=/dev/mmcblk0 bs=512 seek=82 count=1 conv=notrunc,fsync|dd if=/dev/zero of=/dev/mmcblk0 bs=512 seek=83 count=$(( (UBEND - 41984) / 512 - 1 )) conv=notrunc,fsync|'"
check "spl_option no" "echo \"\$out\" | grep -q '^spl_option: no'"

echo "== after a boot loader upgrade (a shorter U-Boot over a longer one)"
fresh kiln-leftover.img; run --check
check "the old U-Boot's tail left behind it: boot.img doesn't match, Flashforge's SPL not offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: no'"
fresh; run --yes --flashforge-spl
check "the tail cleared (as the upgrade leaves it): Flashforge's SPL back, the first MiB boot.img" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"

echo "== Kiln's SPL alone (no U-Boot at 0xA400)"
fresh kiln-spl.img
run --yes
check "done" "[ $rc = 0 ]"
check "first MiB untouched" "cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/kiln-spl.img'"
end_common "SPL alone"

echo "== a stop after every step, then a second run"
for n in 1 2 3 4 7; do
	fresh; rm "$R/data/ad5x/stock/boot.img"
	run --yes --stop-after $n
	check "stop after $n: exit 9" "[ $rc = 9 ]"
	check "stop after $n: flag still on slot A" "[ \"\$(flag)\" = ota:kernel ]"
	check "stop after $n: record started" "grep -qx state=started '$R/data/ad5x/return-stock/state'"
	run --status
	check "stop after $n: --status unfinished" "echo \"\$out\" | grep -q '^state: unfinished'"
	run --check
	check "stop after $n: check says go on, steps done" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'ready to go on' && echo \"\$out\" | grep -q '  $n\. .*: done'"
	[ $n = 7 ] && check "stop after 7: ota cleared, flag and boot traces kept" "zero '$R/dev/mmcblk0p5' 524288 66560 && [ \"\$(flag)\" = ota:kernel ] && [ \"\$(range '$R/dev/mmcblk0p5' 65536 16)\" = 'main boot trace' ] && grep -q 'recovery boot trace' <(range '$R/dev/mmcblk0p5' 131072 32)"
	: > "$STUB_LOG"
	run --yes
	check "stop after $n: second run done" "[ $rc = 0 ]"
	end_zeroed "stop after $n"
done

echo "== a power cut inside a write, then a second run"
for w in "seek=82 count=1" "seek=83" "of=/dev/mmcblk0p5" "of=/dev/mmcblk0p4" "of=/dev/mmcblk0p3 bs=4096 skip=1"; do
	fresh; rm "$R/data/ad5x/stock/boot.img"
	STUB_DD_KILL=$w runk --yes
	check "cut in '$w': killed, flag on slot A" "[ $rc -ne 0 ] && [ \"\$(flag)\" = ota:kernel ]"
	run --yes
	check "cut in '$w': second run done" "[ $rc = 0 ]"
	end_zeroed "cut in '$w'"
done
fresh
STUB_DD_KILL="seek=82 count=1" runk --yes
run --yes
check "cut in boot.img's header sector: second run done, boot.img's bytes" "[ $rc = 0 ] && same '$R/dev/mmcblk0' '$F/boot.img' 41984 $((1048576 - 41984))"

echo "== a write that fails"
fresh; STUB_DD_FAIL=of=/dev/mmcblk0p4 run --yes
check "rootfs2 write fails: exit 3, flag on slot A" "[ $rc = 3 ] && [ \"\$(flag)\" = ota:kernel ] && echo \"\$out\" | grep -q 'this recovery OS starts again'"
run --yes
check "then a second run: done" "[ $rc = 0 ]"
end_common "after a failed write"
fresh; STUB_DD_CORRUPT="of=/dev/mmcblk0p3 bs=4096 count=1" run --yes
check "kernel2 header reads back wrong: exit 3" "[ $rc = 3 ] && [ \"\$(flag)\" = ota:kernel ]"

echo "== --forget"
fresh; run --yes --stop-after 3
run --forget
check "--forget: record dropped" "[ $rc = 0 ] && grep -qx state=forgotten '$R/data/ad5x/return-stock/state'"
run --forget
check "--forget again: nothing recorded" "echo \"\$out\" | grep -q 'no unfinished return'"

echo "== sources"
fresh; nostock; mkdir -p "$R/usershare/kiln-stock-backup"
cp "$SR" "$R/usershare/kiln-stock-backup/rootfs.squashfs"; cp "$F/stock-kernel-part.img" "$R/usershare/kiln-stock-backup/kernel.img"
(cd "$R/usershare/kiln-stock-backup" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS)
run --yes
check "usershare copy: used" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^source: the stock copy on the usershare partition'"
check "  source_kind usershare, no source_file" "echo \"\$out\" | grep -qx 'source_kind: usershare' && ! echo \"\$out\" | grep -q '^source_file:'"
end_zeroed "usershare"
fresh; nostock; stick; mkdir -p "$R/run/usb/sda1/kiln-stock-backup"
cp "$SR" "$R/run/usb/sda1/kiln-stock-backup/rootfs.squashfs"; cp "$SK" "$R/run/usb/sda1/kiln-stock-backup/kernel.img"
(cd "$R/run/usb/sda1/kiln-stock-backup" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS)
cp "$F/boot.img" "$F/boot.img.sha256" "$R/run/usb/sda1/kiln-stock-backup/"
run --yes
check "stock copy on a stick (with boot.img): used" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'stock copy in .*/usb/sda1/kiln-stock-backup' && same '$R/dev/mmcblk0' '$F/boot.img' 41984 $((1048576 - 41984))"
check "  source_kind copy, source_file its folder" "echo \"\$out\" | grep -qx 'source_kind: copy' && echo \"\$out\" | grep -qx 'source_file: $R/run/usb/sda1/kiln-stock-backup'"
end_common "stick copy"
# the installer's backup: stock ran from slot B there
fresh; nostock; stick; B=$R/run/usb/sda1/ad5x-backup-install-2; mkdir -p "$B"
cp "$F/stock-root.img" "$B/rootfs2.img"; truncate -s 2M "$B/rootfs2.img"; cp "$F/stock-kernel-part.img" "$B/kernel2.img"
cp "$F/kiln-root.img" "$B/rootfs.img"; cp "$F/k66.uimg" "$B/kernel.img"; cp "$F/boot.img" "$B/boot.img"
(cd "$B" && sha256sum boot.img kernel.img rootfs.img kernel2.img rootfs2.img > SHA256SUMS)
printf 'AD5X eMMC backup (ad5x-install.sh), date\nrunning root: /dev/mmcblk0p4, slot B\nboot flag: ota:kernel2\n' > "$B/MANIFEST.txt"
run --yes
check "installer backup (slot B images): used" "[ $rc = 0 ] && echo \"\$out\" | grep -q \"install stick's backup ad5x-backup-install-2 (stock from slot B)\""
check "  source_kind backup, source_file its name" "echo \"\$out\" | grep -qx 'source_kind: backup' && echo \"\$out\" | grep -qx 'source_file: ad5x-backup-install-2'"
end_common "installer backup"
check "installer backup: its boot.img used for 0xA400" "same '$R/dev/mmcblk0' '$F/boot.img' 41984 $((1048576 - 41984))"
fresh; nostock; stick; B=$R/run/usb/sda1/ad5x-backup-install-1; mkdir -p "$B"
cp "$SR" "$B/rootfs.img"; cp "$SK" "$B/kernel.img"; (cd "$B" && sha256sum kernel.img rootfs.img > SHA256SUMS)
printf 'running root: /dev/mmcblk0p2, slot A\n' > "$B/MANIFEST.txt"; echo x >> "$B/rootfs.img"
run --check
check "damaged installer backup: refused, says why" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'ad5x-backup-install-1: rootfs.img is damaged'"
# a backup a PC made over USB (tools/ad5x_emmc_repair.py backup): its
# MANIFEST.txt names the boot flag's slot as ad5x-backup's names the running one
fresh; nostock; stick; B=$R/run/usb/sda1/ad5x-backup-20261117-120000-1; mkdir -p "$B"
cp "$F/stock-root.img" "$B/rootfs2.img"; cp "$F/stock-kernel-part.img" "$B/kernel2.img"; cp "$F/boot.img" "$B/boot.img"
(cd "$B" && sha256sum boot.img kernel2.img rootfs2.img > SHA256SUMS)
printf "AD5X eMMC backup (ad5x_emmc_repair.py, over USB), date\nmade by: ad5x_emmc_repair.py on a PC\nrunning root: none (read over USB; the boot flag's slot), slot B\nboot flag: ota:kernel2\n" > "$B/MANIFEST.txt"
run --check --source "$B"
check "a PC backup (ad5x_emmc_repair.py's MANIFEST.txt): a stock source" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'ad5x-backup-20261117-120000-1 (stock from slot B)'"
# a usershare made by ad5x_usershare.py: warned about, still offered
fresh; echo "made by ad5x_usershare.py (test)" > "$R/usershare/KILN-GENERATED.txt"; run --check
check "a generated usershare (KILN-GENERATED.txt): warned, the return still offered" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'usershare: generated' && echo \"\$out\" | grep -q 'is not the factory.s'"
nothing_written "generated usershare"
fresh; run --check
check "the factory's usershare: no such warning" "[ $rc = 2 ] && ! echo \"\$out\" | grep -q 'usershare: generated'"
# the Flashforge package
fresh; nostock; stick; cp "$F/AD5X-9.9.9-test.tgz" "$R/run/usb/sda1/"
run --check
check "package: checked, offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"^source: Flashforge's update package AD5X-9.9.9-test.tgz\""
check "  source_kind package, source_file the package's name" "echo \"\$out\" | grep -qx 'source_kind: package' && echo \"\$out\" | grep -qx 'source_file: AD5X-9.9.9-test.tgz'"
check "package: check: the unpack progress line carries the file name for the screen" "echo \"\$out\" | grep -qx '@progress 4 \\[rs_unpack:AD5X-9.9.9-test.tgz\\] Unpacking AD5X-9.9.9-test.tgz'"
check "package: cached unpacked" "ls '$R/data/ad5x/return-stock/work'/tgz-*/ok >/dev/null 2>&1"
check "package: the password never in the output or the log" "! echo \"\$out\" | grep -q kiln-test-password && ! grep -q kiln-test-password '$R/data/ad5x/return-stock/log'"
run --yes
check "package: done" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'result: done'"
K2=$F/stock-kernel2.uimg R2=$F/stock-root2.img
check "package: kernel2 holds the package's kernel" "cmp -s -n \$(wc -c < '$K2') '$K2' '$R/dev/mmcblk0p3'"
check "package: rootfs2 holds the package's root (both chunks)" "cmp -s -n \$(wc -c < '$R2') '$R2' '$R/dev/mmcblk0p4'"
check "package: flag on slot B" "[ \"\$(flag)\" = ota:kernel2 ]"
check "package: unpacked again from the cache (no second decrypt line)" "! echo \"\$out\" | grep -q 'decrypting'"
for d in badchunk badlist nokernel otherpw; do
	fresh; nostock; stick; cp "$F/AD5X-$d.tgz" "$R/run/usb/sda1/"
	run --check
	case $d in
	badchunk) why="chunk rootfs.squashfs.0001.* doesn't match" ;;
	badlist) why="doesn't match its md5sum.list" ;;
	nokernel) why="no kernel part" ;;
	otherpw) why="AD5X-otherpw.tgz: " ;;
	esac
	check "package $d: refused ($why)" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"$why\""
	nothing_written "package $d"
done
fresh; nostock; stick; cp "$F/AD5X-xz.tgz" "$R/run/usb/sda1/"
run --yes
check "package with an xz-compressed kernel part: done" "[ $rc = 0 ] && cmp -s -n \$(wc -c < '$K2') '$K2' '$R/dev/mmcblk0p3'"
# FF_REAL_PKG=AD5X-....tgz FF_REAL_DEC=ad5x-ff-decrypt (built in password):
# Flashforge's real package through the tool (its root isn't listed: no
# unsquashfs here, the stand-in takes any root as stock)
if [ -n "${FF_REAL_PKG:-}" ] && [ -x "${FF_REAL_DEC:-}" ]; then
	fresh; nostock; stick; cp "$FF_REAL_PKG" "$R/run/usb/sda1/"
	out=$(AD5X_FF_DECRYPT=$FF_REAL_DEC STUB_UNSQ_ANY=1 "$SH" "$TOOL" --yes 2>&1); rc=$?; regrow
	C=$(ls -d "$R"/data/ad5x/return-stock/work/tgz-* | head -n 1)
	check "Flashforge's real package: done" "[ $rc = 0 ] && echo \"\$out\" | grep -q \"^source: Flashforge's update package ${FF_REAL_PKG##*/}\""
	check "  kernel2: the package's kernel, Linux-5.10.186+" "cmp -s -n \$(wc -c < '$C/kernel.img') '$C/kernel.img' '$R/dev/mmcblk0p3' && head -c 64 '$R/dev/mmcblk0p3' | grep -q Linux-5.10.186+"
	check "  rootfs2 holds the package's root" "cmp -s -n \$(wc -c < '$C/rootfs.squashfs') '$C/rootfs.squashfs' '$R/dev/mmcblk0p4'"
fi
fresh; stick; cp "$F/AD5X-9.9.9-test.tgz" "$R/run/usb/sda1/"
run --check --source "$R/run/usb/sda1/AD5X-9.9.9-test.tgz"
check "--source FILE: only that one" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"^source: Flashforge's update package\""
run --check --source usershare
check "--source usershare without a copy: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q -- '- usershare: no kernel.img'"
fresh; STUB_MOUNT_FAIL=p6 run --check --source usershare
check "usershare that doesn't mount: says so" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"usershare doesn't mount\""

echo "== Flashforge's SPL back (--flashforge-spl)"
KEEP=
fresh
run --check --flashforge-spl
check "check: target says Flashforge's boot loader, plan has p1 and the SPL" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"^target: .*Flashforge's own boot loader back\" && echo \"\$out\" | grep -q '5. kernel (p1)' && echo \"\$out\" | grep -q '6. Flashforge.s boot loader'"
check "  target_kind flashforge-spl" "echo \"\$out\" | grep -qx 'target_kind: flashforge-spl' && [ \"\$(echo \"\$out\" | grep -c '^target_kind:')\" = 1 ]"
run --yes --flashforge-spl
check "done" "[ $rc = 0 ]"
check "the first MiB is boot.img byte for byte" "cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"
check "kernel (p1) holds the stock kernel" "cmp -s -n $KLEN '$SK' '$R/dev/mmcblk0p1'"
check "the SPL's header zeroed, its body, the length, its header last" "[ \"\$(grep 'of=/dev/mmcblk0 bs=[54]' '$STUB_LOG' | grep -e 'seek=34' -e 'seek=35' -e 'seek=1 ' | sed 's/ conv=.*//; s/^dd if=[^ ]*boot.img/dd if=BOOT/' | tr '\n' '|')\" = 'dd if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34 count=1|dd if=BOOT of=/dev/mmcblk0 bs=512 skip=35 seek=35 count=47|dd if=BOOT of=/dev/mmcblk0 bs=4 skip=1 seek=1 count=1|dd if=BOOT of=/dev/mmcblk0 bs=512 skip=34 seek=34 count=1|' ]"
check "p1 written before the SPL" "[ \$(grep -n 'of=/dev/mmcblk0p1' '$STUB_LOG' | tail -n 1 | cut -d: -f1) -lt \$(grep -n 'seek=34' '$STUB_LOG' | head -n 1 | cut -d: -f1) ]"
check "flag on slot B" "[ \"\$(flag)\" = ota:kernel2 ]"
run --check
check "afterwards: Flashforge's boot loader, done" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'boot loader: Flashforge.s SPL'"
fresh; run --yes --flashforge-spl --stop-after 5
run --yes
check "stopped after p1, second run without the option goes on with it" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'chose Flashforge.s boot loader too' && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"
# a cut in the SPL write leaves Kiln's SPL whole, no SPL header (the boot
# ROM goes to USB boot mode by itself), or Flashforge's whole: never a
# header in front of a body cut short
hdr_zero() { [ -z "$(tail -c +17409 "$R/dev/mmcblk0" | head -c 512 | tr -d '\000' | head -c 1)" ]; }
for w in "zeroing the header:if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34" "the body:boot.img of=/dev/mmcblk0 bs=512 skip=35 seek=35" \
         "the length:boot.img of=/dev/mmcblk0 bs=4 skip=1 seek=1"; do
	fresh; STUB_DD_KILL="${w#*:}" runk --yes --flashforge-spl
	check "cut in the SPL write (${w%%:*}): no SPL header (USB boot mode), the range mixed" "[ $rc != 0 ] && hdr_zero && ! cmp -s -n 41984 '$R/dev/mmcblk0' '$F/boot.img' && ! cmp -s -n 41984 '$R/dev/mmcblk0' '$F/kiln-uboot.img'"
	run --yes
	check "  the second run finishes it from boot.img" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'was cut short: it is finished from boot.img' && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && [ \"\$(flag)\" = ota:kernel2 ]"
	check "  the saved first MiB from before the SPL write removed when done" "[ ! -f '$R/data/ad5x/return-stock/before-spl.img' ]"
done
fresh; STUB_DD_KILL="boot.img of=/dev/mmcblk0 bs=512 skip=34 seek=34 count=1" runk --yes --flashforge-spl
check "cut after the SPL's header: Flashforge's SPL whole" "[ $rc != 0 ] && cmp -s -n 41984 '$R/dev/mmcblk0' '$F/boot.img'"
run --yes
check "  the second run finishes the return" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && [ \"\$(flag)\" = ota:kernel2 ]"
fresh; STUB_DD_KILL="boot.img of=/dev/mmcblk0 bs=512 skip=35 seek=35" runk --yes --flashforge-spl; rm "$R/data/ad5x/stock/boot.img"
run --yes
check "cut inside the SPL write, boot.img gone: refused loudly, nothing more written" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"Don't switch the printer off\" && [ \"\$(flag)\" = ota:kernel ]"
fresh; STUB_DD_CORRUPT_ONCE="boot.img of=/dev/mmcblk0 bs=512 skip=35 seek=35" run --yes --flashforge-spl
check "SPL body reads back wrong: Kiln's SPL back, exit 3, flag on slot A" "[ $rc = 3 ] && echo \"\$out\" | grep -q \"Kiln's is back\" && same '$R/dev/mmcblk0' '$F/kiln-uboot.img' 0 41984 && [ \"\$(flag)\" = ota:kernel ]"
fresh; STUB_DD_CORRUPT_ONCE="skip=34 seek=34" run --yes --flashforge-spl
check "SPL header reads back wrong: Kiln's SPL back, exit 3, flag on slot A" "[ $rc = 3 ] && echo \"\$out\" | grep -q \"Kiln's is back\" && same '$R/dev/mmcblk0' '$F/kiln-uboot.img' 0 41984 && [ \"\$(flag)\" = ota:kernel ]"
run --yes --flashforge-spl
check "then a second run: Flashforge's boot loader" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"
fresh; STUB_DD_CORRUPT="skip=34 seek=34" run --yes --flashforge-spl
check "SPL writes keep reading back wrong: exit 4, don't switch off" "[ $rc = 4 ] && echo \"\$out\" | grep -q 'NOT AS BEFORE' && [ \"\$(flag)\" = ota:kernel ]"


echo "== the default: Flashforge's boot loader back whenever boot.img is found"
st() { sed -n "s/^$1=//p" "$R/data/ad5x/return-stock/state" 2>/dev/null | head -n 1; }
rslog() { grep -q "$1" "$R/data/ad5x/return-stock/log"; }
kiln_spl_kept() { same "$R/dev/mmcblk0" "$F/kiln-uboot.img" 0 41984; }
p1_k66() { cmp -s -n "$(wc -c < "$F/k66.uimg")" "$F/k66.uimg" "$R/dev/mmcblk0p1"; }
fresh
run --check
check "default check: Flashforge's boot loader goes back (target_kind flashforge-spl, box offered)" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'target_kind: flashforge-spl' && echo \"\$out\" | grep -qx 'spl_option: yes' && ! echo \"\$out\" | grep -q '^spl_missing:'"
check "  the plan has p1 and the SPL, the note says it is the default" "echo \"\$out\" | grep -q '5. kernel (p1)' && echo \"\$out\" | grep -q '6. Flashforge.s boot loader' && echo \"\$out\" | grep -q 'goes back (the default; --keep-kiln-spl keeps'"
nothing_written "default check"
run --yes
check "default return: done, the first MiB is boot.img byte for byte, p1 stock, flag B" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && cmp -s -n $KLEN '$SK' '$R/dev/mmcblk0p1' && [ \"\$(flag)\" = ota:kernel2 ]"
check "  recorded spl=flashforge; no boot.img copy to usershare (none needed)" "[ \"\$(st spl)\" = flashforge ] && [ ! -e '$R/usershare/kiln-stock-backup/boot.img' ]"
run --check
check "  afterwards: nothing to do" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done'"

echo "== --keep-kiln-spl: Kiln's SPL stays although boot.img is there"
fresh
run --check --keep-kiln-spl
check "check: target_kind kiln-spl, the box still offered, no p1 or SPL step" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'target_kind: kiln-spl' && echo \"\$out\" | grep -qx 'spl_option: yes' && ! echo \"\$out\" | grep -q '5. kernel (p1)' && ! echo \"\$out\" | grep -q '^spl_missing:'"
run --yes --keep-kiln-spl
check "return: Kiln's SPL kept, U-Boot's range boot.img's, p1 keeps 6.6, flag B" "[ $rc = 0 ] && kiln_spl_kept && same '$R/dev/mmcblk0' '$F/boot.img' 41984 $((1048576 - 41984)) && p1_k66 && [ \"\$(flag)\" = ota:kernel2 ]"
check "  recorded spl=kiln; boot.img copied to usershare (the way back later)" "[ \"\$(st spl)\" = kiln ] && cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img'"
run --check --keep-kiln-spl
check "  again with --keep-kiln-spl: done" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done'"
run --check
check "  then the default: only Flashforge's boot loader left to put back (steps 5 and 6)" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'only Flashforge.s own boot loader to put back' && echo \"\$out\" | grep -q '5. kernel (p1)' && echo \"\$out\" | grep -q '3. rootfs2 (p4) <- stock root: done'"
run --yes
check "  and --yes puts it back: the first MiB is boot.img" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && [ \"\$(flag)\" = ota:kernel2 ]"
run --check --keep-kiln-spl --flashforge-spl
check "both options: refused (usage)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'not both'"

echo "== no boot.img: Kiln's SPL stays, said plainly"
fresh; rm "$R/data/ad5x/stock/boot.img"*
run --check
check "check: target_kind kiln-spl, no box, spl_missing, the plain note" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'target_kind: kiln-spl' && echo \"\$out\" | grep -qx 'spl_option: no' && echo \"\$out\" | grep -qx 'spl_missing: yes' && echo \"\$out\" | grep -q \"boot loader can't be put back: this printer's saved copy (boot.img) wasn't found; Flashforge's firmware works all the same\""
run --yes
check "return: done, Kiln's SPL kept, U-Boot zeroed" "[ $rc = 0 ] && kiln_spl_kept && zero '$R/dev/mmcblk0' 41984 $((UBEND - 41984)) && [ \"\$(flag)\" = ota:kernel2 ] && [ \"\$(st spl)\" = kiln ]"
check "  the log says it too" "rslog \"boot loader can't be put back\""
fresh; rm "$R/data/ad5x/stock/boot.img"*
run --check --keep-kiln-spl
check "no boot.img, --keep-kiln-spl: no spl_missing (nothing asked for)" "[ $rc = 2 ] && ! echo \"\$out\" | grep -q '^spl_missing:' && echo \"\$out\" | grep -qx 'target_kind: kiln-spl'"
run --yes --flashforge-spl
check "no boot.img, --flashforge-spl (required): refused, nothing written" "[ $rc = 1 ] && echo \"\$out\" | grep -q '^  FAIL  --flashforge-spl: no matching boot.img' && echo \"\$out\" | grep -qx 'spl_missing: yes'"
nothing_written "no boot.img, required"
fresh; cp "$F/boot-other.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256)
run --check
check "another printer's boot.img, default: not refused, Kiln's SPL stays, spl_missing" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'spl_missing: yes' && echo \"\$out\" | grep -qx 'target_kind: kiln-spl'"

echo "== the default with boot.img only on usershare or a stick"
fresh; rm "$R/data/ad5x/stock/boot.img"*; mkdir -p "$R/usershare/kiln-stock-backup"
cp "$F/boot.img" "$F/boot.img.sha256" "$R/usershare/kiln-stock-backup/"
run --yes
check "usershare's copy: Flashforge's boot loader back by default (read from /tmp)" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && ! grep -q 'if=[^ ]*usershare' '$STUB_LOG' && echo \"\$out\" | grep -qx 'target_kind: flashforge-spl'"
fresh; rm "$R/data/ad5x/stock/boot.img"*; stick; mkdir -p "$R/run/usb/sda1/kiln-stock-backup"
cp "$F/boot.img" "$F/boot.img.sha256" "$R/run/usb/sda1/kiln-stock-backup/"
run --yes
check "a stick's copy: Flashforge's boot loader back by default (read from /tmp)" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && ! grep -q 'if=[^ ]*usb/sda1' '$STUB_LOG'"

echo "== an unfinished return goes on with the choice it started with"
fresh; run --yes --stop-after 4
check "default return stopped after step 4: recorded spl=flashforge" "[ $rc = 9 ] && [ \"\$(st spl)\" = flashforge ]"
run --check
check "  check: goes on with Flashforge's boot loader, no box" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready to go on' && echo \"\$out\" | grep -qx 'target_kind: flashforge-spl' && echo \"\$out\" | grep -qx 'spl_option: no' && echo \"\$out\" | grep -q 'chose Flashforge.s boot loader too'"
run --yes
check "  resumed: the first MiB is boot.img" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && [ \"\$(flag)\" = ota:kernel2 ]"
fresh; run --yes --keep-kiln-spl --stop-after 4
check "--keep-kiln-spl return stopped after step 4: recorded spl=kiln" "[ $rc = 9 ] && [ \"\$(st spl)\" = kiln ]"
run --check
check "  check without an option: goes on keeping Kiln's SPL, no box" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'target_kind: kiln-spl' && echo \"\$out\" | grep -qx 'spl_option: no' && echo \"\$out\" | grep -q 'kept Kiln.s SPL: going on with it' && ! echo \"\$out\" | grep -q '^spl_missing:'"
run --yes
check "  resumed: Kiln's SPL kept, p1 keeps 6.6, spl=kiln still" "[ $rc = 0 ] && kiln_spl_kept && p1_k66 && [ \"\$(flag)\" = ota:kernel2 ] && [ \"\$(st spl)\" = kiln ]"
# what an older recovery OS leaves (its default kept Kiln's SPL): the same
# record, spl=kiln; and one with no spl= at all
for v in kiln none; do
	fresh; run --yes --keep-kiln-spl --stop-after 3
	[ $v = none ] && sed -i '/^spl=/d' "$R/data/ad5x/return-stock/state"
	run --yes
	check "a return an older recovery OS started (spl=$v): resumed keeping Kiln's SPL" "[ $rc = 0 ] && kiln_spl_kept && p1_k66 && [ \"\$(flag)\" = ota:kernel2 ] && echo \"\$out\" | grep -qx 'target_kind: kiln-spl'"
done
fresh; run --yes --stop-after 5
run --yes --keep-kiln-spl
check "started with Flashforge's boot loader, stopped after p1, then --keep-kiln-spl: changed, said; Kiln's SPL kept" "[ $rc = 0 ] && echo \"\$out\" | grep -q '\\-\\-keep-kiln-spl changes that' && kiln_spl_kept && cmp -s -n $KLEN '$SK' '$R/dev/mmcblk0p1' && [ \"\$(flag)\" = ota:kernel2 ] && [ \"\$(st spl)\" = kiln ]"
fresh; run --yes --keep-kiln-spl --stop-after 4
run --yes --flashforge-spl
check "started keeping Kiln's SPL, then --flashforge-spl: changed; the first MiB is boot.img" "[ $rc = 0 ] && echo \"\$out\" | grep -q '\\-\\-flashforge-spl changes that' && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"
fresh; STUB_DD_KILL="boot.img of=/dev/mmcblk0 bs=512 skip=35 seek=35" runk --yes
check "default return cut inside the SPL write" "[ $rc != 0 ] && [ \"\$(st spl)\" = flashforge ]"
run --yes --keep-kiln-spl
check "  then --keep-kiln-spl: refused (the write is finished first), flag on A" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"Kiln's SPL can't be kept now\" && [ \"\$(flag)\" = ota:kernel ]"
run --yes
check "  then without an option: finished from boot.img" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && [ \"\$(flag)\" = ota:kernel2 ]"
fresh; run --yes --stop-after 4; rm "$R/data/ad5x/stock/boot.img"*
run --check
check "started with Flashforge's boot loader, boot.img gone since: Kiln's SPL stays, spl_missing" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'spl_missing: yes' && echo \"\$out\" | grep -qx 'target_kind: kiln-spl'"
run --yes
check "  resumed: done with Kiln's SPL, boot.img's bytes at 0xA400 zeroed up to U-Boot's recorded end" "[ $rc = 0 ] && kiln_spl_kept && zero '$R/dev/mmcblk0' 41984 $((UBEND - 41984)) && [ \"\$(flag)\" = ota:kernel2 ]"
fresh; run --yes --keep-kiln-spl --stop-after 1; rm "$R/data/ad5x/stock/boot.img"*
run --yes
check "kept Kiln's SPL, stopped after step 1, boot.img gone since: resumed (header sector zeroed too)" "[ $rc = 0 ] && kiln_spl_kept && zero '$R/dev/mmcblk0' 41984 $((UBEND - 41984)) && [ \"\$(flag)\" = ota:kernel2 ]"

echo "== Flashforge's boot loader there already: nothing changes"
fresh boot.img
"$STUB_REALDD" if="$F/stock-kernel.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null
sed -i 's/ ad5x.uboot=1//' "$R/cmdline"
run --check
check "default: target_kind flashforge, no box, no spl_missing" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'target_kind: flashforge' && ! echo \"\$out\" | grep -q '^spl_option:' && ! echo \"\$out\" | grep -q '^spl_missing:'"
run --check --keep-kiln-spl
check "--keep-kiln-spl: nothing to do, said" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'keep-kiln-spl has nothing to do' && echo \"\$out\" | grep -qx 'target_kind: flashforge'"
run --yes
check "the return: first MiB untouched" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && [ \"\$(flag)\" = ota:kernel2 ]"

KEEP=1
echo "== GPT entries at LBA 32 (a board restored over USB, #68)"
fresh kiln-lba32.img; cp "$F/boot-lba32.img" "$R/data/ad5x/stock/boot.img"; (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256)
run --check
check "its own boot.img (entries at LBA 32): Flashforge's SPL offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes'"
run --yes --flashforge-spl
check "  --flashforge-spl: done, the first MiB is boot.img, the GPT untouched" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot-lba32.img'"

echo "== Flashforge's SPL in the first MiB (no Kiln boot loader)"
fresh boot.img
"$STUB_REALDD" if="$F/stock-kernel.uimg" of="$R/dev/mmcblk0p1" conv=notrunc 2>/dev/null
"$STUB_REALDD" if="$F/stock-kernel.uimg" of="$R/dev/mmcblk0p3" conv=notrunc 2>/dev/null
sed -i 's/ ad5x.uboot=1//' "$R/cmdline"
run --check
check "check: only slot B, no U-Boot step" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'Flashforge.s boot loader stays' && ! echo \"\$out\" | grep -q '1. Kiln.s U-Boot' && echo \"\$out\" | grep -q '4. kernel2 (p3) <- stock kernel: done'"
check "  target_kind flashforge" "echo \"\$out\" | grep -qx 'target_kind: flashforge'"
run --yes
check "done" "[ $rc = 0 ]"
check "first MiB untouched" "cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"
check "slot B stock, flag B" "[ \$(sha_n '$R/dev/mmcblk0p4' $RLEN) = \$(sha_n '$SR' $RLEN) ] && [ \"\$(flag)\" = ota:kernel2 ]"



echo "== ad5x-stock-copy: the stock files to usershare or a stick, then a return from there"
COPY=$REPO/buildroot/package/ad5x-system/bin/ad5x-stock-copy
fresh
out=$("$SH" "$COPY" usershare 2>&1); rc=$?
check "copy to usershare" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'stock-copy: OK .*/kiln-stock-backup (7 files'"
check "  the copy checks, boot.img with it" "(cd '$R/usershare/kiln-stock-backup' && sha256sum -c SHA256SUMS >/dev/null && sha256sum -c boot.img.sha256 >/dev/null)"
check "  usershare unmounted after it" "[ ! -L '$R/run/stock-copy-usershare' ]"
out=$("$SH" "$COPY" usershare --if-changed 2>&1); rc=$?
check "again with --if-changed: nothing to do" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'nothing to do'"
echo x >> "$R/data/ad5x/stock/MANIFEST.txt" 2>/dev/null; cp "$F/stock-root2.img" "$R/data/ad5x/stock/rootfs.squashfs"
(cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS)
out=$("$SH" "$COPY" usershare --if-changed 2>&1); rc=$?
check "--if-changed after the stock copy changed: copied again" "[ $rc = 0 ] && cmp -s '$F/stock-root2.img' '$R/usershare/kiln-stock-backup/rootfs.squashfs'"
fresh; (cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS); "$SH" "$COPY" usershare >/dev/null 2>&1
nostock
run --yes
check "a return after /data/ad5x/stock is gone: from the usershare copy, with its boot.img" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^source: the stock copy on the usershare partition' && same '$R/dev/mmcblk0' '$F/boot.img' 41984 $((1048576 - 41984))"
fresh; echo damaged >> "$R/data/ad5x/stock/kernel.img"
out=$("$SH" "$COPY" usershare 2>&1); rc=$?
check "a damaged stock copy is not copied" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"doesn't match its SHA256SUMS\" && [ ! -d '$R/usershare/kiln-stock-backup' ]"
fresh; stick
out=$("$SH" "$COPY" usb 2>&1); rc=$?
check "Save files to USB (the mounted stick)" "[ $rc = 0 ] && (cd '$R/run/usb/sda1/kiln-stock-backup' && sha256sum -c SHA256SUMS >/dev/null)"
nostock; rm -rf "$R/usershare/kiln-stock-backup"
run --yes
check "a return from the stick's copy" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'stock copy in .*/usb/sda1/kiln-stock-backup'"
fresh
out=$("$SH" "$COPY" usb 2>&1); rc=$?
check "no stick: says so" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'no USB stick mounted'"
echo "== boot.img found elsewhere: usershare's kiln-stock-backup, a stick's"
fresh; rm "$R/data/ad5x/stock/boot.img"*; mkdir -p "$R/usershare/kiln-stock-backup"
cp "$F/boot.img" "$F/boot.img.sha256" "$R/usershare/kiln-stock-backup/"
run --check
check "no boot.img on /data, usershare's copy matches: Flashforge's SPL offered, source still /data" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes' && echo \"\$out\" | grep -q 'usershare\.[0-9]*/kiln-stock-backup/boot.img): matches the disk' && echo \"\$out\" | grep -q '^source: the stock copy saved on this printer'"
nothing_written "boot.img on usershare"
run --yes --flashforge-spl
check "  --flashforge-spl: the first MiB is boot.img (from usershare's copy, read from /tmp)" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && ! grep -q 'if=[^ ]*usershare' '$STUB_LOG'"
fresh; rm "$R/data/ad5x/stock/boot.img"*; stick; mkdir -p "$R/run/usb/sda1/kiln-stock-backup"
cp "$F/boot.img" "$F/boot.img.sha256" "$R/run/usb/sda1/kiln-stock-backup/"
run --check
check "no boot.img on /data or usershare, a stick's kiln-stock-backup has it: offered" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^spl_option: yes' && echo \"\$out\" | grep -q 'usb/sda1/kiln-stock-backup/boot.img): matches the disk'"
run --yes
check "  the return with --keep-kiln-spl: U-Boot's range from that boot.img, and boot.img onto usershare" "[ $rc = 0 ] && same '$R/dev/mmcblk0' '$F/boot.img' 41984 $((1048576 - 41984)) && cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img'"
fresh; mkdir -p "$R/usershare/kiln-stock-backup"; cp "$F/boot-other.img" "$R/usershare/kiln-stock-backup/boot.img"
(cd "$R/usershare/kiln-stock-backup" && sha256sum boot.img > boot.img.sha256)
run --yes --flashforge-spl
check "/data's boot.img first (usershare's another printer's): taken from /data" "[ $rc = 0 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img' && grep -q 'dd if=/data/ad5x/stock/boot.img of=/dev/mmcblk0 bs=512 skip=35' '$STUB_LOG'"
check "  usershare's boot.img left alone (Flashforge's boot loader goes back: no copy needed)" "cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot-other.img'"

echo "== boot.img onto usershare at step 7 (Kiln's SPL stays)"
# a factory-like usershare: its files must stay as they are
factory() {
	mkdir -p "$R/usershare/config" "$R/usershare/PROGRAM/bin"
	echo "00:11:22:33:44:55" > "$R/usershare/MAC"; echo '{"a":1}' > "$R/usershare/config/Adventurer5M.json"
	echo prog > "$R/usershare/PROGRAM/bin/firmwareExe"
}
us_list() {	# every file on usershare but kiln-stock-backup/ and stock's Update/UpdateM marks, with sums
	(cd "$R/usershare" && find . -path ./kiln-stock-backup -prune -o -type f ! -name Update ! -name UpdateM -print | sort | xargs sha256sum) |
		sed 's/IFSCommand\.kiln-skip$/IFSCommand/'	# stock's IFS step off (#124): same file
}
fresh; factory; before=$(us_list)
run --check
check "check: boot.img not on usershare yet, step 7 copies it" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'boot.img: not on usershare yet; step 7 copies it' && echo \"\$out\" | grep -q '7. stock.s board update armed, install state set, boot.img to usershare'"
run --yes
check "--yes: boot.img, its sha256 and .info in usershare's kiln-stock-backup" "[ $rc = 0 ] && cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img' && (cd '$R/usershare/kiln-stock-backup' && sha256sum -c boot.img.sha256 >/dev/null) && grep -q \"^Flashforge's boot loader: U-Boot SPL 2013.07\" '$R/usershare/kiln-stock-backup/boot.img.info' && echo \"\$out\" | grep -q 'boot.img copied to usershare'"
check "  nothing else on usershare changed (MAC, config, programs)" "[ \"\$(us_list)\" = \"\$before\" ] && [ -z \"\$(ls -A '$R/usershare/kiln-stock-backup' | grep -v '^boot.img')\" ]"
end_common "boot.img to usershare"
fresh; mkdir -p "$R/usershare/kiln-stock-backup"; cp "$F/boot.img" "$F/boot.img.sha256" "$R/usershare/kiln-stock-backup/"
run --check
check "usershare has this boot.img already: said so, nothing to copy" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'usershare.s kiln-stock-backup has it too' && ! echo \"\$out\" | grep -q 'boot.img to usershare'"
fresh; run --yes --flashforge-spl
check "Flashforge's boot loader back: boot.img not copied to usershare" "[ $rc = 0 ] && [ ! -e '$R/usershare/kiln-stock-backup' ]"
# the copy fails (kiln-stock-backup a link: never written through): the
# return goes on, the state says so, a later run copies it
fresh; factory; mkdir -p "$T/elsewhere"; ln -s "$T/elsewhere" "$R/usershare/kiln-stock-backup"
run --yes
check "boot.img can't go to usershare: the return still done, said, recorded" "[ $rc = 0 ] && [ \"\$(flag)\" = ota:kernel2 ] && echo \"\$out\" | grep -q \"boot.img couldn't be copied to usershare's kiln-stock-backup/\" && grep -qx usboot=failed '$R/data/ad5x/return-stock/state' && [ -z \"\$(ls -A '$T/elsewhere')\" ]"
end_common "boot.img copy failed"
rm -f "$R/usershare/kiln-stock-backup"; rmdir "$T/elsewhere"
run --check
check "  --check then: step 7 done, the copy named as left" "[ $rc = 0 ] && echo \"\$out\" | grep -q '7\. .*: done (boot.img not copied to usershare; --yes tries again)' && echo \"\$out\" | grep -q 'the last try to copy it there failed'"
run --yes
check "  a second --yes: boot.img copied, recorded" "[ $rc = 0 ] && cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img' && (cd '$R/usershare/kiln-stock-backup' && sha256sum -c boot.img.sha256 >/dev/null) && grep -qx usboot=done '$R/data/ad5x/return-stock/state' && [ \"\$(flag)\" = ota:kernel2 ]"
# a stop after the boards were armed, before the copy (a power cut there):
# the record says armed, usershare has no boot.img yet
fresh; factory; run --yes --stop-after 4; echo boards=armed >> "$R/data/ad5x/return-stock/state"
run --check
check "boards armed, boot.img not on usershare: step 7 still to do" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^  7\. ' && ! echo \"\$out\" | grep -q '^  7\. .*: done'"
run --yes
check "  --yes: boot.img copied, the return done" "[ $rc = 0 ] && cmp -s '$R/usershare/kiln-stock-backup/boot.img' '$F/boot.img' && [ \"\$(flag)\" = ota:kernel2 ] && echo \"\$out\" | grep -q 'boot.img copied to usershare'"

echo "== Kiln's variables.cfg: the IFS slot record dropped"
# The owner's printer (2026-11-19): ifs_loaded = 1 saved by Kiln, kept on
# /data through the return and the next install, while stock ran. Only
# the IFS slot lines of [Variables] go (with a continuation line and an
# upper-case name, as configparser reads them); a same-named line in
# another section, CRLF lines and a last line without a newline stay
V=$R/data/ad5x/printer_data/config/variables.cfg
kvars() {
	mkdir -p "${V%/*}"
	printf '[Variables]\r\nad5x_center_z = -4.144\r\nifs_loaded = 1\r\nifs_loaded_source = %s\r\n' "'adopted'" > "$V"
	printf 'IFS_FIND_OPEN = True\n\tcontinued\nifs_materials = [{%s: %s}]\nifs_tube_blocked: None\n' "'type'" "'PLA'" >> "$V"
	printf 'ifs_speed = 1500.0\nzoffset = {%s: 0.0}\n[other]\nifs_loaded = 2\nlast = 1' "'z'" >> "$V"
	chmod 640 "$V"
	printf '[Variables]\r\nad5x_center_z = -4.144\r\nifs_materials = [{%s: %s}]\nifs_speed = 1500.0\nzoffset = {%s: 0.0}\n[other]\nifs_loaded = 2\nlast = 1\n' "'type'" "'PLA'" "'z'" > "$T/kv.want"
	cp -p "$V" "$T/kv.orig"
}
fresh; kvars
run --check
check "check: the IFS slot record named, nothing written" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"Kiln's variables.cfg names the IFS slot in the toolhead (ifs_loaded ifs_loaded_source ifs_find_open ifs_tube_blocked): step 7 drops it\" && cmp -s '$V' '$T/kv.orig'"
run --yes
check "--yes: only those lines out, the rest byte for byte, mode kept" "[ $rc = 0 ] && cmp -s '$V' '$T/kv.want' && [ \"\$(stat -c %a '$V')\" = 640 ] && [ ! -e '$V.kiln-new' ] && echo \"\$out\" | grep -q \"Kiln's variables.cfg: the IFS slot record dropped (ifs_loaded ifs_loaded_source ifs_find_open ifs_tube_blocked)\""
end_common "variables.cfg"
cp "$V" "$T/kv.after"; run --check
check "  again: nothing named" "[ $rc = 0 ] && ! echo \"\$out\" | grep -q 'variables.cfg' && cmp -s '$V' '$T/kv.after'"
fresh; kvars; run --yes --stop-after 6; run --yes
check "a stop before step 7: dropped by the resumed run" "[ $rc = 0 ] && cmp -s '$V' '$T/kv.want'"
fresh; kvars; mkdir "$V.kiln-new"; run --yes
check "variables.cfg can't be changed: left as it was, the return goes on" "[ $rc = 0 ] && cmp -s '$V' '$T/kv.orig' && [ -z \"\$(ls -A '$V.kiln-new')\" ] && [ \"\$(flag)\" = ota:kernel2 ] && echo \"\$out\" | grep -q \"Kiln's variables.cfg couldn't be changed (left as it was)\""
rm -rf "$V.kiln-new"
fresh; mkdir -p "${V%/*}"; printf '[Variables]\nzoffset = 0.1\n' > "$V"; cp "$V" "$T/kv.orig"; run --yes
check "no IFS slot record: variables.cfg untouched" "[ $rc = 0 ] && cmp -s '$V' '$T/kv.orig' && ! echo \"\$out\" | grep -q 'variables.cfg'"

echo "== the IFS on Kiln's Klipper firmware: noted (issue #124)"
fresh; : > "$R/data/ad5x/ifs-klipper.enable"; run --check
check "check: the Klipper IFS named, with the way back" "[ $rc = 2 ] && echo \"\$out\" | grep -q 'the IFS is set to Kiln.s Klipper firmware' && echo \"\$out\" | grep -q 'Settings > Devices > IFS firmware'"
rm -f "$R/data/ad5x/ifs-klipper.enable"
fresh; run --check
check "check: no Klipper IFS, nothing said" "! echo \"\$out\" | grep -q 'IFS firmware'"
fresh; mv "$R/usershare/PROGRAM/control/1.1.1/IFSCommand" "$R/usershare/PROGRAM/control/1.1.1/IFSCommand.kiln-skip"; run --yes
check "IFS step already off: the return goes on, says so" "[ $rc = 0 ] && echo \"\$out\" | grep -q \"stock's IFS step already off (1.1.1)\" && [ ! -e '$R/usershare/PROGRAM/control/1.1.1/IFSCommand' ]"

# The installer drops it too (Kiln's data found from before, stock running):
# tools/install/ad5x-install.sh has the same ifs_forget, run here on the
# same file (with BusyBox sh and awk too when the laptop has BusyBox)
IN=$REPO/tools/install/ad5x-install.sh
fbody() { sed -n '/^ifs_forget() {/,/^}/p' "$1" | sed 1d; }
check "the installer's ifs_forget is the recovery's, the same names" "[ -n \"\$(fbody '$IN')\" ] && [ \"\$(fbody '$IN')\" = \"\$(fbody '$TOOL')\" ] && [ \"\$(grep '^IFS_FORGET=' '$IN')\" = \"\$(grep '^IFS_FORGET=' '$TOOL')\" ]"
{ grep '^IFS_FORGET=' "$IN"; sed -n '/^ifs_forget() {/,/^}/p' "$IN"; echo 'T=$2; ifs_forget "$1"'; } > "$T/kvf.sh"
for kvsh in "$SH" ${BUSYBOX:-$(command -v busybox)}; do
	case "$kvsh" in
	*/busybox) kvrun="$kvsh sh" PATH_KV=$T/bbin; mkdir -p "$PATH_KV"
		for a in awk sed grep tr cat cp cmp mv rm sync; do ln -sf "$kvsh" "$PATH_KV/$a"; done ;;
	*) kvrun=$kvsh PATH_KV= ;;
	esac
	fresh; kvars; mkdir -p "$T/kvt"
	out=$(PATH="${PATH_KV:+$PATH_KV:}$PATH" $kvrun "$T/kvf.sh" "$V" "$T/kvt" 2>&1); rc=$?
	check "the installer's copy ($kvrun): the same lines dropped" "[ $rc = 0 ] && cmp -s '$V' '$T/kv.want' && [ \"\$out\" = 'ifs_loaded ifs_loaded_source ifs_find_open ifs_tube_blocked' ] && [ -z \"\$(ls -A '$T/kvt')\" ]"
done

echo "== stock's printer.cfg: zMod leftovers"
# stock's config folder as a printer that had zMod has it (zMod's folder
# gone): its mod/ links into /usr/data/zmod dead, mod_data/ real files with
# zMod-only sections, the user's settings and a SAVE_CONFIG block
zcfg() {
	local C=$R/data/config
	mkdir -p "$C/mod" "$C/mod_data/plugins/nopoop"
	printf '[printer]\nkinematics: corexy\n' > "$C/printer.base.cfg"
	ln -s /usr/data/zmod/zmod/translate/en/ad5x_display_off.cfg "$C/mod/display_off.cfg"
	ln -s /usr/data/zmod/zmod/translate/en/ad5x_mod.cfg "$C/mod/mod.cfg"
	printf '\n[include plugins/nopoop/nopoop.cfg]\n' > "$C/mod_data/plugins.cfg"
	echo '[gcode_macro NOPOOP]' > "$C/mod_data/plugins/nopoop/nopoop.cfg"
	printf '[zmod_ifs]\nstall_count: 15\n[extruder]\nnozzle_diameter: 0.6\n' > "$C/mod_data/user.cfg"
	{ printf '[include printer.base.cfg]\n[include ./mod/display_off.cfg]\n[include ./mod_data/plugins.cfg]\n\n'
	  printf '[heater_bed]\nheater_pin: PB9\n#[include ./mod/old.cfg]\n\n[extruder]\nrotation_distance: 21.9\n\n'
	  printf '[include ./mod_data/user.cfg]\n\n#*# <---------------------- SAVE_CONFIG ---------------------->\n'
	  printf '#*# DO NOT EDIT THIS BLOCK OR BELOW. The contents are auto-generated.\n#*#\n#*# [heater_bed]\n#*# control = pid\n#*# pid_kp = 44.061\n'; } > "$C/printer.cfg"
	cp "$C/printer.cfg" "$T/printer.cfg.orig"
}
P=$R/data/config/printer.cfg
saveblock() { sed -n '/^#\*# <-* SAVE_CONFIG/,$p' "$1"; }
fresh; zcfg
run --check
check "check: the three zMod lines listed, a config: line for the screen, step 7 names them" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^          line 2: \[include ./mod/display_off.cfg\] (zMod is gone)' && echo \"\$out\" | grep -q '^          line 3: \[include ./mod_data/plugins.cfg\] (zMod is gone)' && echo \"\$out\" | grep -q '^          line 12: \[include ./mod_data/user.cfg\] (zMod is gone)' && echo \"\$out\" | grep -qx 'config: 3 zMod include line(s) to switch off (zMod is gone; the old file is kept)' && echo \"\$out\" | grep -q '7. stock.s board update armed, install state set, boot.img to usershare, 3 line(s) of stock.s printer.cfg switched off'"
check "  printer.base.cfg's line and the comment not listed" "! echo \"\$out\" | grep -q 'line 1:' && ! echo \"\$out\" | grep -q 'old.cfg'"
check "  codes for the screen: config_kind zmod, config_lines 3" "echo \"\$out\" | grep -qx 'config_kind: zmod' && echo \"\$out\" | grep -qx 'config_lines: 3'"
check "  nothing written to printer.cfg" "cmp -s '$P' '$T/printer.cfg.orig' && [ ! -e '$P.before-kiln-return' ]"
run --yes
check "--yes: done" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done. Switch the printer off and on'"
check "  the three lines switched off with the mark, nothing else changed" "[ \"\$(diff '$T/printer.cfg.orig' '$P' | grep '^>' | tr '\n' '|')\" = '> #kiln-off (Return to Flashforge: zMod is gone) [include ./mod/display_off.cfg]|> #kiln-off (Return to Flashforge: zMod is gone) [include ./mod_data/plugins.cfg]|> #kiln-off (Return to Flashforge: zMod is gone) [include ./mod_data/user.cfg]|' ] && [ \$(wc -l < '$P') = \$(wc -l < '$T/printer.cfg.orig') ]"
check "  the SAVE_CONFIG block byte for byte" "[ \"\$(saveblock '$P')\" = \"\$(saveblock '$T/printer.cfg.orig')\" ] && [ -n \"\$(saveblock '$P')\" ]"
check "  printer.base.cfg's include kept" "head -n 1 '$P' | grep -qx '\[include printer.base.cfg\]'"
check "  the old file kept next to it, byte for byte" "cmp -s '$P.before-kiln-return' '$T/printer.cfg.orig'"
check "  said and logged" "echo \"\$out\" | grep -q \"stock's printer.cfg, line 2 switched off (zMod is gone): \[include ./mod/display_off.cfg\]\" && grep -q 'the old printer.cfg kept as config/printer.cfg.before-kiln-return' '$R/data/ad5x/return-stock/log' && grep -q 'printer.cfg: 3 include line(s) switched off' '$STUB_LOG.boot'"
check "  zMod's files themselves untouched" "[ -L '$R/data/config/mod/display_off.cfg' ] && grep -q zmod_ifs '$R/data/config/mod_data/user.cfg'"
end_common "zMod leftovers"
cp "$P" "$T/printer.cfg.after"
run --yes
check "again: nothing to do, printer.cfg as it was, no second copy" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'result: done: Flashforge.s stock system is in slot B' && cmp -s '$P' '$T/printer.cfg.after' && [ ! -e '$P.before-kiln-return-2' ] && echo \"\$out\" | grep -q \"stock's printer.cfg: every \[include\] there loads\""
run --check
check "  and --check has no config: line" "! echo \"\$out\" | grep -q '^config:'"
check "  nor config_kind: or config_lines:" "! echo \"\$out\" | grep -q '^config_kind:' && ! echo \"\$out\" | grep -q '^config_lines:'"
# zMod's leftovers and a missing include of the owner's: config_kind mixed
fresh; zcfg; { printf '[include missing.cfg]\n'; cat "$T/printer.cfg.orig"; } > "$P"; cp "$P" "$T/printer.cfg.orig"
run --check
check "zMod's lines and a missing one: config: says both, config_kind mixed, config_lines 4" "[ $rc = 2 ] && echo \"\$out\" | grep -qx \"config: 4 include line(s) to switch off (zMod's, or their files are missing; the old file is kept)\" && echo \"\$out\" | grep -qx 'config_kind: mixed' && echo \"\$out\" | grep -qx 'config_lines: 4'"

fresh; mkdir -p "$R/data/config"; printf '[include printer.base.cfg]\n[printer]\nkinematics: corexy\n\n#*# <---------------------- SAVE_CONFIG ---------------------->\n#*# [extruder]\n' > "$P"
printf '[mcu]\n' > "$R/data/config/printer.base.cfg"; cp "$P" "$T/printer.cfg.orig"
run --yes
check "a fully stock printer.cfg: untouched, no copy, no config: line" "[ $rc = 0 ] && cmp -s '$P' '$T/printer.cfg.orig' && [ ! -e '$P.before-kiln-return' ] && ! echo \"\$out\" | grep -q '^config:' && echo \"\$out\" | grep -q \"stock's printer.cfg: every \[include\] there loads\""
fresh; rm -rf "$R/data/config"; run --yes
check "no stock printer.cfg at all (a wiped /data): nothing to do about it" "[ $rc = 0 ] && [ ! -e '$P' ] && ! echo \"\$out\" | grep -qi 'printer.cfg'"

# zMod's folder still there: its lines stay unless their file is missing;
# other includes: a missing one off, a wildcard, a path outside /usr/data
# and a link into /usr/prog (can't tell here) left alone
fresh; zcfg; Z=$R/data/zmod/zmod/translate/en; mkdir -p "$Z"; echo '[gcode_macro X]' > "$Z/ad5x_display_off.cfg"
{ printf '[include missing.cfg]  # mine\n[include macros/*.cfg]\n[include /usr/prog/config/x.cfg]\n[include rw/y.cfg]\n'; cat "$T/printer.cfg.orig"; } > "$P"
ln -s /usr/prog/config/ "$R/data/config/rw"
cp "$P" "$T/printer.cfg.orig"
run --check
check "zMod there: its lines left alone (noted), a missing include switched off" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"zMod's folder is still on the data partition\" && echo \"\$out\" | grep -q '^          line 1: \[include missing.cfg\]  # mine (its file is missing)' && echo \"\$out\" | grep -qx 'config: 1 include line(s) to switch off (their files are missing; the old file is kept)'"
check "  config_kind missing, config_lines 1" "echo \"\$out\" | grep -qx 'config_kind: missing' && echo \"\$out\" | grep -qx 'config_lines: 1'"
check "  a wildcard, /usr/prog and a link into /usr/prog not listed; zMod's lines whose files are there only in the note" "! echo \"\$out\" | grep -q 'line [234]: ' && echo \"\$out\" | grep -qx '          line 6: \[include ./mod/display_off.cfg\]' && ! echo \"\$out\" | grep -q 'line 6: .*(its file'"
run --yes
check "  --yes: only that line off" "[ $rc = 0 ] && [ \"\$(diff '$T/printer.cfg.orig' '$P' | grep '^[<>]' | tr '\n' '|')\" = '< [include missing.cfg]  # mine|> #kiln-off (Return to Flashforge: its file is missing) [include missing.cfg]  # mine|' ]"
fresh; zcfg; mkdir -p "$R/data/zmod"; run --check
check "zMod's folder there, a mod/ link's file gone in it: that line off as missing, mod_data lines kept" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^          line 2: \[include ./mod/display_off.cfg\] (its file is missing)' && ! echo \"\$out\" | grep -q '^          line 3: .*(' && echo \"\$out\" | grep -qx 'config: 1 include line(s) to switch off (their files are missing; the old file is kept)'"

fresh; zcfg; printf '[include ./mod/display_off.cfg]\r\n[extruder]\r\nx: 1' > "$P"; cp "$P" "$T/printer.cfg.orig"
run --yes
check "CRLF lines and no newline at the end: kept as they were" "[ $rc = 0 ] && [ \"\$(od -An -c '$P' | tr -d ' \n')\" = \"\$(printf '#kiln-off (Return to Flashforge: zMod is gone) [include ./mod/display_off.cfg]\r\n[extruder]\r\nx: 1' | od -An -c | tr -d ' \n')\" ]"
fresh; zcfg; : > "$P.before-kiln-return"; run --yes
check "an older copy there: kept, the new one -2" "[ $rc = 0 ] && [ ! -s '$P.before-kiln-return' ] && cmp -s '$P.before-kiln-return-2' '$T/printer.cfg.orig'"
fresh; zcfg; ln -sf "$T/printer.cfg.orig" "$P"; run --check
check "printer.cfg a link: not followed, not changed" "[ $rc = 2 ] && ! echo \"\$out\" | grep -q '^config:' && [ -L '$P' ]"
# a directory where the new file goes: the write fails, even as root (the builder)
fresh; zcfg; mkdir "$P.kiln-new"; run --yes
check "printer.cfg can't be changed: the return goes on, flag on slot B, printer.cfg as it was" "[ $rc = 0 ] && [ \"\$(flag)\" = ota:kernel2 ] && cmp -s '$P' '$T/printer.cfg.orig' && [ ! -e '$P.before-kiln-return' ] && grep -qx state=done '$R/data/ad5x/return-stock/state'"
check "  said loudly, the lines named, logged, recorded" "echo \"\$out\" | grep -q \"^!! stock's printer.cfg couldn't be changed (.*printer.cfg): it is left as it was\" && echo \"\$out\" | grep -q '^!!   line 2: \[include ./mod/display_off.cfg\] (zMod is gone)' && echo \"\$out\" | grep -qx 'config_failed: yes' && echo \"\$out\" | grep -q \"^result: done. Switch the printer off and on: Flashforge's firmware starts. Stock's printer.cfg couldn't be changed\" && grep -q \"stock's printer.cfg couldn't be changed\" '$R/data/ad5x/return-stock/log' && grep -q \"printer.cfg couldn't be changed (left as it was)\" '$STUB_LOG.boot' && grep -qx cfg=failed '$R/data/ad5x/return-stock/state'"
end_common "printer.cfg can't be changed"
run --check
check "  --check: done, step 7 done with the note, config_failed: for the screen" "[ $rc = 0 ] && echo \"\$out\" | grep -q \"7\. .*: done (stock's printer.cfg couldn't be changed (left as it was); --yes tries again)\" && echo \"\$out\" | grep -qx 'config_failed: yes' && echo \"\$out\" | grep -q '^result: done: '"
run --status
check "  --status: says it" "echo \"\$out\" | grep -qx \"printer.cfg: couldn't be changed at the return (left as it was)\""
run --yes
check "  --yes again, still unwritable: done, no loop, printer.cfg as it was" "[ $rc = 0 ] && [ \"\$(flag)\" = ota:kernel2 ] && cmp -s '$P' '$T/printer.cfg.orig' && echo \"\$out\" | grep -qx 'config_failed: yes'"
rm -rf "$P.kiln-new"
run --yes
check "  then writable: --yes tries again, the lines off, recorded" "[ $rc = 0 ] && [ \"\$(grep -c '^#kiln-off' '$P')\" = 3 ] && [ \"\$(flag)\" = ota:kernel2 ] && grep -qx cfg=done '$R/data/ad5x/return-stock/state' && ! echo \"\$out\" | grep -q 'config_failed'"
# a data partition that takes neither printer.cfg nor the state (full):
# the return still ends, from what this run did itself
fresh; zcfg; mkdir "$P.kiln-new"; mkdir -p "$R/data/ad5x/return-stock/state.new"; run --yes; rm -rf "$P.kiln-new" "$R/data/ad5x/return-stock/state.new"
check "neither printer.cfg nor the state writable: the return still ends, flag on slot B" "[ $rc = 0 ] && [ \"\$(flag)\" = ota:kernel2 ] && cmp -s '$P' '$T/printer.cfg.orig' && echo \"\$out\" | grep -qx 'config_failed: yes'"
# unwritable while a return is resumed after a stop: it still ends
fresh; zcfg; run --yes --stop-after 4; mkdir "$P.kiln-new"; run --yes; rm -rf "$P.kiln-new"
check "printer.cfg unwritable in a resumed return: done, flag on slot B" "[ $rc = 0 ] && [ \"\$(flag)\" = ota:kernel2 ] && cmp -s '$P' '$T/printer.cfg.orig' && grep -qx cfg=failed '$R/data/ad5x/return-stock/state'"
# a return finished by an older Kiln OS (no printer.cfg step): only that is left
fresh; zcfg; run --yes; cp "$T/printer.cfg.orig" "$P"; rm -f "$P.before-kiln-return" "$R/usershare/PROGRAM/control/1.1.1/Update"
run --check
check "a finished return with zMod's lines still there: step 7 to do, nothing else" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^  7\. ' && ! echo \"\$out\" | grep -q '^  7\. .*: done' && echo \"\$out\" | grep -q '^  8\. .*: done'"
run --yes
check "  --yes: the lines off, stock's board update not armed again" "[ $rc = 0 ] && [ \"\$(grep -c '^#kiln-off' '$P')\" = 3 ] && [ ! -e '$R/usershare/PROGRAM/control/1.1.1/Update' ]"

echo "== ad5x-stock-copy: boot.img kept, only kiln-stock-backup/ written"
KB=$R/usershare/kiln-stock-backup
fresh; factory; "$SH" "$COPY" usershare >/dev/null 2>&1; before=$(us_list)
check "usershare copy with boot.img, its sha256 and .info" "cmp -s '$KB/boot.img' '$F/boot.img' && (cd '$KB' && sha256sum -c boot.img.sha256 >/dev/null) && [ -f '$KB/boot.img.info' ]"
# /data wiped and stock saved again after Kiln's boot loader went in: no boot.img any more
rm "$R/data/ad5x/stock/boot.img"*
out=$("$SH" "$COPY" usershare --if-changed 2>&1); rc=$?
check "source without boot.img: copied again, the old boot.img kept (Flashforge's, its sha256 checks)" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'the source has no boot.img that checks; the one in .* is kept' && echo \"\$out\" | grep -q 'the old boot.img kept' && cmp -s '$KB/boot.img' '$F/boot.img' && (cd '$KB' && sha256sum -c boot.img.sha256 >/dev/null && sha256sum -c SHA256SUMS >/dev/null) && [ -f '$KB/boot.img.info' ]"
check "  nothing else on usershare changed, nothing left in the way" "[ \"\$(us_list)\" = \"\$before\" ] && [ ! -e '$KB/.new' ] && [ \"\$(LC_ALL=C ls -A '$KB' | tr '\n' ' ')\" = 'MANIFEST.txt SHA256SUMS boot.img boot.img.info boot.img.sha256 kernel.img rootfs.squashfs ' ]"
out=$("$SH" "$COPY" usershare --if-changed 2>&1); rc=$?
check "  again with --if-changed: nothing to do" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'nothing to do'"
nostock; run --yes --flashforge-spl
check "  then /data/ad5x/stock gone: the return from usershare, Flashforge's boot loader from the kept boot.img" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^source: the stock copy on the usershare partition' && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"
fresh; mkdir -p "$KB"; cp "$F/boot.img" "$KB/"; echo "0000000000000000000000000000000000000000000000000000000000000000  boot.img" > "$KB/boot.img.sha256"
rm "$R/data/ad5x/stock/boot.img"*; out=$("$SH" "$COPY" usershare 2>&1); rc=$?
check "the old boot.img not matching its sha256: dropped" "[ $rc = 0 ] && echo \"\$out\" | grep -q \"doesn't check or isn't Flashforge's: dropped\" && [ ! -e '$KB/boot.img' ] && [ ! -e '$KB/boot.img.sha256' ]"
fresh; mkdir -p "$KB"; cp "$F/kiln-spl.img" "$KB/boot.img"; (cd "$KB" && sha256sum boot.img > boot.img.sha256)
rm "$R/data/ad5x/stock/boot.img"*; out=$("$SH" "$COPY" usershare 2>&1); rc=$?
check "the old boot.img with Kiln's SPL: dropped" "[ $rc = 0 ] && [ ! -e '$KB/boot.img' ]"
fresh; mkdir -p "$KB"; cp "$F/boot-other.img" "$KB/boot.img"; (cd "$KB" && sha256sum boot.img > boot.img.sha256)
out=$("$SH" "$COPY" usershare 2>&1); rc=$?
check "the source's boot.img replaces another old one" "[ $rc = 0 ] && cmp -s '$KB/boot.img' '$F/boot.img' && (cd '$KB' && sha256sum -c boot.img.sha256 >/dev/null)"
fresh; mkdir -p "$KB/.new" "$R/usershare/kiln-stock-backup.new"; echo x > "$KB/.new/junk"; echo y > "$R/usershare/kiln-stock-backup.new/old"; echo mine > "$KB/notes.txt"
out=$("$SH" "$COPY" usershare 2>&1); rc=$?
check "a .new left inside from a cut: replaced; other files in kiln-stock-backup and anything outside it untouched" "[ $rc = 0 ] && [ ! -e '$KB/.new' ] && [ -f '$R/usershare/kiln-stock-backup.new/old' ] && grep -qx mine '$KB/notes.txt'"
echo "== ad5x-stock-copy: room"
fresh; out=$("$SH" "$COPY" usershare --space-check 2>&1); rc=$?
check "--space-check: room, nothing written" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^stock-copy: room OK ([0-9]* KiB, next to the old copy)' && [ ! -e '$KB' ] && [ ! -e '$R/data/ad5x/stock/.usershare-copy' ] && [ -z \"\$(ls -A '$R/run' | grep stock-copy)\" ]"
out=$(STUB_DF_KB=100 "$SH" "$COPY" usershare --space-check 2>&1); rc=$?
check "--space-check without room: FAILED, says how much" "[ $rc = 1 ] && echo \"\$out\" | grep -q '^stock-copy: FAILED .* has 100 KiB free, the copy needs [0-9]* KiB and 65536 KiB stay free for stock'"
# a folder target (nothing kept free for stock): room for the new copy only
# once the old copy's big files are out
DT=$T/dirtarget
fresh; rm -rf "$DT"; mkdir -p "$DT"; "$SH" "$COPY" "$DT" >/dev/null 2>&1
cp "$F/stock-root2.img" "$R/data/ad5x/stock/rootfs.squashfs"; (cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS)
NEED=$(( $(cd "$R/data/ad5x/stock" && cat kernel.img rootfs.squashfs SHA256SUMS boot.img boot.img.sha256 boot.img.info $(ls MANIFEST.txt 2>/dev/null) | wc -c) / 1024 + 1 ))
out=$(STUB_DF_KB=$((NEED - 1)) "$SH" "$COPY" "$DT" --space-check 2>&1); rc=$?
check "short of room next to the old copy: --space-check OK once the old big files go" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'once the old copy.s kernel.img and rootfs.squashfs are removed first'"
out=$(STUB_DF_KB=$((NEED - 1)) "$SH" "$COPY" "$DT" 2>&1); rc=$?
check "  the copy: the old big files out first, the new copy whole, boot.img with it" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'the old kernel.img and rootfs.squashfs removed first (boot.img stays)' && cmp -s '$F/stock-root2.img' '$DT/kiln-stock-backup/rootfs.squashfs' && (cd '$DT/kiln-stock-backup' && sha256sum -c SHA256SUMS >/dev/null && sha256sum -c boot.img.sha256 >/dev/null) && [ ! -e '$DT/kiln-stock-backup/.new' ]"
# the old copy holds the only good boot.img (the source has none): left whole
cp "$SR" "$R/data/ad5x/stock/rootfs.squashfs"; (cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS); rm "$R/data/ad5x/stock/boot.img"*
(cd "$DT/kiln-stock-backup" && sha256sum *) > "$T/dt.before"
NEED2=$(( $(cd "$R/data/ad5x/stock" && cat kernel.img rootfs.squashfs SHA256SUMS $(ls MANIFEST.txt 2>/dev/null) | wc -c) / 1024 + 1 ))
out=$(STUB_DF_KB=$((NEED2 - 1)) "$SH" "$COPY" "$DT" 2>&1); rc=$?
check "  the old copy has the only good boot.img: refused, the old copy whole" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'the old copy holds the only boot.img that checks: it is left whole' && [ \"\$(cd '$DT/kiln-stock-backup' && sha256sum *)\" = \"\$(cat '$T/dt.before')\" ]"
out=$(STUB_DF_KB=$((NEED2 + 100)) "$SH" "$COPY" "$DT" --space-check --with-boot 2>&1); rc=$?
check "  --with-boot (a boot.img to come): counted, and the old big files may go" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'once the old copy'"
out=$(STUB_DF_KB=10 "$SH" "$COPY" "$DT" 2>&1); rc=$?
check "  no room even with the old files out: FAILED, nothing removed" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAILED' && [ \"\$(cd '$DT/kiln-stock-backup' && sha256sum *)\" = \"\$(cat '$T/dt.before')\" ]"
rm -rf "$DT"
fresh; mkdir -p "$T/elsewhere"; rm -rf "$KB"; ln -s "$T/elsewhere" "$KB"
out=$("$SH" "$COPY" usershare 2>&1); rc=$?
check "kiln-stock-backup a link: refused, nothing written through it" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'is a link' && [ -z \"\$(ls -A '$T/elsewhere')\" ]"
rm -f "$KB"; rmdir "$T/elsewhere"
echo "== Kiln's data: kept by default, removed with --remove-kiln-data (step 9)"
KD=$R/data/ad5x
OUT=$T/outside
kdata() {	# Kiln's data as a printer has it, links out of it, stock's own files
	local d
	for d in printer_data/config printer_data/database printer_data/logs printer_data/comms \
		 printer_data/gcodes/.thumbs printer_data/gcodes/sub helixscreen/config NetworkManager \
		 plugins/kiln-spoolman plugins-root/init.d ssh/hostkeys kiln-log update web/fluidd \
		 kernel recovery vendor/module_driver bootloader stock.prev-1; do mkdir -p "$KD/$d"; done
	echo "[printer]" > "$KD/printer_data/config/printer.cfg"
	printf '[Variables]\nz_offset = -1.25\n' > "$KD/printer_data/config/variables.cfg"
	head -c 40000 /dev/urandom > "$KD/printer_data/database/moonraker-sql.db"
	echo log > "$KD/printer_data/logs/klippy.log"; : > "$KD/printer_data/comms/log-mode"
	head -c 30000 /dev/urandom > "$KD/printer_data/gcodes/cube.gcode"
	echo g > "$KD/printer_data/gcodes/sub/part.gcode"; echo png > "$KD/printer_data/gcodes/.thumbs/cube.png"
	echo '{"language":"en","wizard_completed":true}' > "$KD/helixscreen/config/settings.json"
	echo nm > "$KD/NetworkManager/secret_key"
	printf 'network={\n ssid="home"\n}\n' > "$KD/wpa_supplicant.conf"; echo MODE=dhcp > "$KD/network.conf"
	echo p > "$KD/plugins/kiln-spoolman/plugin.cfg"; echo s > "$KD/plugins-root/init.d/S90x"
	echo key > "$KD/ssh/authorized_keys"; echo hk > "$KD/ssh/hostkeys/dropbear_ed25519_host_key"
	echo a > "$KD/kiln-log/agent.log"; echo u > "$KD/update/last.log"; echo f > "$KD/web/fluidd/index.html"
	echo ok > "$KD/kernel/last-ok"; echo "10 20 790 470" > "$KD/recovery/touch-cal"; echo l > "$KD/recovery/update.log"
	echo v > "$KD/vendor/MANIFEST"; echo m > "$KD/vendor/module_driver/x.ko"
	echo state=installed > "$KD/bootloader/state"; echo old > "$KD/stock.prev-1/kernel.img"
	: > "$KD/klipper.enable"; echo h > "$KD/.hidden"; echo 123 > "$KD/clock"
	# links out of /data/ad5x: never followed
	rm -rf "$OUT"; mkdir -p "$OUT/dir"; echo keep > "$OUT/dir/file"; echo keep > "$OUT/file"
	ln -s "$OUT/dir" "$KD/outlink"; ln -s "$OUT/file" "$KD/printer_data/config/outfile.cfg"
	ln -s "$OUT/dir" "$KD/printer_data/config/outdir"
	# stock's own files on the data partition
	mkdir -p "$R/data/config" "$R/data/zmod"; echo "[stock]" > "$R/data/config/printer.cfg"; echo z > "$R/data/zmod/x"
	# a factory usershare
	mkdir -p "$R/usershare/etc"; echo factory > "$R/usershare/etc/wpa.conf"; echo cal > "$R/usershare/calib.txt"
}
# the stock copy, vendor, touch-cal, stock.prev, stock's own files, the
# outside targets (bootloader/state: step 1 writes "removed" there)
kept_sums() {
	( cd "$R/data" && find ad5x/stock ad5x/stock.prev-1 ad5x/vendor ad5x/recovery/touch-cal \
		config zmod -type f -exec sha256sum {} + | sort
	  cd "$OUT" && find . -type f -exec sha256sum {} + | sort )
}
us_sums() { ( cd "$R/usershare" && find . -type f ! -name Update ! -name UpdateM ! -path './kiln-stock-backup/*' -exec sha256sum {} + | sed 's/IFSCommand\.kiln-skip$/IFSCommand/' | sort ); }
kiln_all() { ( cd "$KD" && find . ! -path './return-stock*' ! -path './install*' ! -path './mcu*' | sort ); }
gone() { local p; for p in "$@"; do if [ -e "$KD/$p" ] || [ -L "$KD/$p" ]; then return 1; fi; done; return 0; }
there() { local p; for p in "$@"; do [ -e "$KD/$p" ] || [ -L "$KD/$p" ] || return 1; done; return 0; }
KILN_PARTS="printer_data/config printer_data/database printer_data/logs printer_data/comms helixscreen NetworkManager wpa_supplicant.conf network.conf plugins plugins-root ssh kiln-log update web kernel mcu install recovery/update.log klipper.enable .hidden clock outlink"
PRINTS="printer_data/gcodes/cube.gcode printer_data/gcodes/sub/part.gcode printer_data/gcodes/.thumbs/cube.png"

fresh; kdata; kiln_all > "$T/kd.before"
run --check
check "check: the boxes' lines (Kiln's data offered, its size, the print files)" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'wipe_option: yes' && [ \"\$(echo \"\$out\" | sed -n 's/^kiln_data_kb: //p')\" -ge 39 ] && echo \"\$out\" | grep -qx 'prints_files: 2' && [ \"\$(echo \"\$out\" | sed -n 's/^prints_kb: //p')\" -gt 20 ]"
check "check without --remove-kiln-data: no step 9 in the plan" "! echo \"\$out\" | grep -q '^  9\\. '"
run --yes
check "default: the return done" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'result: done'"
check "default: every bit of Kiln's data kept" "kiln_all | cmp -s - '$T/kd.before' && ! echo \"\$out\" | grep -q '^wipe_removed_kb'"

fresh; kdata; kiln_all > "$T/kd.before"; kept_sums > "$T/kept.before"; us_sums > "$T/us.before"
run --check --remove-kiln-data
check "box 1 check: step 9 planned last, with its size" "[ $rc = 2 ] && echo \"\$out\" | grep -q \"^  9\\. Kiln OS's settings and files removed ([0-9.]* [KM]iB)\" && echo \"\$out\" | grep '^  [0-9]\\. ' | tail -n 1 | grep -q '^  9\\. '"
check "box 1 check: lists what goes, with sizes, and what stays" "echo \"\$out\" | grep -q '^          printer_data/config  [0-9]' && echo \"\$out\" | grep -q '^          ssh  ' && echo \"\$out\" | grep -q 'kept: stock/ (Flashforge.s files), vendor/, recovery/touch-cal, bootloader/, return-stock/, printer_data/gcodes (print files: 2'"
check "box 1 check: the stock copy and the print files not in the list" "! echo \"\$out\" | grep -q '^          stock' && ! echo \"\$out\" | grep -q '^          printer_data/gcodes  '"
check "box 1 check: nothing removed" "kiln_all | cmp -s - '$T/kd.before'"
nothing_written "box 1 check"
run --yes --remove-kiln-data
check "box 1: the return done, then step 9 (its progress code last before done)" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'result: done.*Kiln OS.s settings and files were removed' && [ \"\$(echo \"\$out\" | grep '^@progress' | tail -n 2 | head -n 1 | cut -d' ' -f3)\" = '[rs_step9]' ]"
check "box 1: the return's end state (rootfs2, kernel2, boot flag on slot B)" "[ \$(sha_n '$R/dev/mmcblk0p4' $RLEN) = \$(sha_n '$SR' $RLEN) ] && cmp -s -n $KLEN '$SK' '$R/dev/mmcblk0p3' && [ \"\$(flag)\" = ota:kernel2 ]"
check "box 1: Kiln's settings and files gone" "gone $KILN_PARTS"
check "box 1: kept: stock copy, stock.prev, vendor, touch-cal, stock's own files (byte for byte), bootloader's record" "kept_sums | cmp -s - '$T/kept.before' && grep -qx state=removed '$KD/bootloader/state'"
check "box 1: kept: the print files and the return's log and record" "there $PRINTS return-stock/log return-stock/state && grep -qx state=done '$KD/return-stock/state'"
check "box 1: links not followed (their targets untouched)" "[ -f '$OUT/file' ] && [ -f '$OUT/dir/file' ]"
check "box 1: usershare untouched (but stock's update marks)" "us_sums | cmp -s - '$T/us.before'"
check "box 1: no .kiln-removed left" "gone .kiln-removed"
check "box 1: each part in the return's log, with its size" "grep -q '^  removed: printer_data/config ([0-9.]* [KM]iB)' '$KD/return-stock/log' && grep -q '^  removed: outlink (' '$KD/return-stock/log'"
check "box 1: the screen's lines (removed size, print files kept), record done" "echo \"\$out\" | grep -q '^wipe_removed_kb: [1-9]' && echo \"\$out\" | grep -qx 'wipe_prints: kept' && grep -qx wipe=done '$KD/return-stock/state'"
run --status
check "box 1: --status says so" "echo \"\$out\" | grep -q \"^Kiln's data: removed at the return (print files kept)\""
run --check --remove-kiln-data
check "box 1: a second run has nothing to do" "[ $rc = 0 ] && echo \"\$out\" | grep -q '^result: done'"

fresh; kdata; kept_sums > "$T/kept.before"; us_sums > "$T/us.before"
run --yes --remove-kiln-data --remove-prints
check "box 1+2: done, the print files gone too, printer_data with them" "[ $rc = 0 ] && gone $KILN_PARTS printer_data && echo \"\$out\" | grep -qx 'wipe_prints: removed'"
check "box 1+2: kept as with box 1" "kept_sums | cmp -s - '$T/kept.before' && there bootloader/state && us_sums | cmp -s - '$T/us.before' && there return-stock/log && [ -f '$OUT/dir/file' ]"
run --check --remove-prints
check "--remove-prints alone: refused (usage)" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'only with --remove-kiln-data'"

echo "== Kiln's data: nothing removed when the return doesn't finish"
fresh; kdata; kiln_all > "$T/kd.before"
STUB_UID=1000 run --yes --remove-kiln-data
check "refused (not root): nothing removed" "[ $rc = 1 ] && kiln_all | cmp -s - '$T/kd.before'"
STUB_DD_FAIL=of=/dev/mmcblk0p4 run --yes --remove-kiln-data
check "a failed write: exit 3, nothing removed" "[ $rc = 3 ] && kiln_all | cmp -s - '$T/kd.before'"
run --check
check "  the unfinished return remembers box 1 for the screen" "echo \"\$out\" | grep -qx 'wipe_asked: kiln'"
run --yes --remove-kiln-data --stop-after 7
check "a stop after step 7: nothing removed" "[ $rc = 9 ] && kiln_all | cmp -s - '$T/kd.before'"
fresh; kdata; kiln_all > "$T/kd.before"
STUB_DD_KILL="of=/dev/mmcblk0p3 bs=4096 skip=1" runk --yes --remove-kiln-data --remove-prints
check "a power cut in a write: nothing removed" "[ $rc -ne 0 ] && kiln_all | cmp -s - '$T/kd.before'"
run --check
check "  box 2 remembered too" "echo \"\$out\" | grep -qx 'wipe_asked: prints'"
run --yes --remove-kiln-data
check "then a run with box 1: the return finished, Kiln's data removed, print files kept" "[ $rc = 0 ] && gone $KILN_PARTS && there $PRINTS && [ \"\$(flag)\" = ota:kernel2 ]"
fresh; kdata; kiln_all > "$T/kd.before"
run --yes --remove-kiln-data --stop-after 8
check "a stop after the boot flag (step 8), before step 9: nothing removed" "[ $rc = 9 ] && kiln_all | cmp -s - '$T/kd.before'"
run --check --remove-kiln-data
check "  then the check: only step 9 left" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^result: ready: Flashforge.s firmware is back already; only Kiln OS.s settings and files'"
run --yes --remove-kiln-data
check "  and --yes removes it" "[ $rc = 0 ] && gone $KILN_PARTS && there $PRINTS"

echo "== Kiln's data: refusals and links"
fresh; kdata; kiln_all > "$T/kd.before"
echo "/dev/sda1 $KD/plugins vfat rw 0 0" >> "$R/mounts"
run --check
check "something mounted inside /data/ad5x: no box offered" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'wipe_option: no'"
run --yes --remove-kiln-data
check "  --remove-kiln-data refused, nothing written, nothing removed" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'FAIL  --remove-kiln-data: something is mounted inside' && kiln_all | cmp -s - '$T/kd.before' && [ \"\$(flag)\" = ota:kernel ]"
fresh; kdata; kiln_all > "$T/kd.before"
printf '/dev/root / squashfs ro 0 0\n' > "$R/mounts"
run --yes --remove-kiln-data
check "/data not mounted: refused, nothing removed" "[ $rc = 1 ] && echo \"\$out\" | grep -q \"data partition isn't mounted\" && kiln_all | cmp -s - '$T/kd.before'"
fresh; kdata; mkdir -p "$KD/gc-real"; mv "$KD/printer_data/gcodes"/* "$KD/gc-real/"; rm -rf "$KD/printer_data/gcodes"
ln -s "$KD/gc-real" "$KD/printer_data/gcodes"; kiln_all > "$T/kd.before"
run --yes --remove-kiln-data
check "print files kept but gcodes a link into /data/ad5x: refused, nothing removed" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'gcodes is a link into' && kiln_all | cmp -s - '$T/kd.before'"
fresh; kdata; rm -rf "$KD/printer_data/gcodes"; mkdir -p "$OUT/gcodes"; echo g > "$OUT/gcodes/x.gcode"
ln -s "$OUT/gcodes" "$KD/printer_data/gcodes"
run --yes --remove-kiln-data
check "gcodes a link out of /data/ad5x: kept, its files untouched" "[ $rc = 0 ] && [ -L '$KD/printer_data/gcodes' ] && [ -f '$OUT/gcodes/x.gcode' ] && gone printer_data/config"
fresh; kdata; rm -rf "$KD/printer_data/gcodes"; mkdir -p "$OUT/gcodes"; echo g > "$OUT/gcodes/x.gcode"
ln -s "$OUT/gcodes" "$KD/printer_data/gcodes"
run --yes --remove-kiln-data --remove-prints
check "  with --remove-prints: the link goes, not what it points to" "[ $rc = 0 ] && gone printer_data && [ -f '$OUT/gcodes/x.gcode' ]"
fresh; kdata; mv "$KD/printer_data" "$OUT/pd"; ln -s "$OUT/pd" "$KD/printer_data"
run --yes --remove-kiln-data
check "printer_data a link, print files kept: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'printer_data is a link' && [ -L '$KD/printer_data' ]"

echo "== Kiln's data: a part that can't be removed, a leftover .kiln-removed"
fresh; kdata; mkdir -p "$KD/.kiln-removed/7"; echo x > "$KD/.kiln-removed/7/old"
STUB_MV_FAIL=printer_data/config run --yes --remove-kiln-data
check "one part can't go: the return still done, said for the screen, recorded" "[ $rc = 0 ] && echo \"\$out\" | grep -qx 'wipe_failed: yes' && echo \"\$out\" | grep -q 'result: done.*couldn.t be removed' && grep -qx wipe=failed '$KD/return-stock/state' && [ \"\$(flag)\" = ota:kernel2 ]"
check "  the rest gone, that part still there, the leftover .kiln-removed gone" "there printer_data/config/printer.cfg && gone printer_data/logs helixscreen ssh .kiln-removed"
check "  logged" "grep -q 'FAIL  couldn.t remove printer_data/config' '$KD/return-stock/log'"
run --yes --remove-kiln-data
check "  a later run removes it" "[ $rc = 0 ] && gone printer_data/config && grep -qx wipe=done '$KD/return-stock/state'"
fresh; kdata; mkdir -p "$KD/.kiln-removed/3"; echo x > "$KD/.kiln-removed/3/old"
run --check --remove-kiln-data
check "a leftover .kiln-removed: listed for removal" "[ $rc = 2 ] && echo \"\$out\" | grep -q '^          \\.kiln-removed  '"

echo "== the recovery OS's other tools while a return is unfinished, and restore-stock"
RB=$REPO/buildroot/package/flashforge-x2600-recovery
ln -sf "$TOOL" "$S/ad5x-return-stock"
fresh; run --yes --stop-after 3
out=$("$SH" "$RB/bin/ad5x-boot-main" --no-reboot 2>&1); rc=$?; regrow
check "Boot main OS refused while unfinished" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'Return to Flashforge firmware is not finished' && [ \"\$(flag)\" = ota:kernel ]"
out=$("$SH" "$RB/bin/ad5x-boot-main" --no-reboot --force 2>&1); rc=$?; regrow
check "Boot main OS --force refused too" "[ $rc = 1 ] && [ \"\$(flag)\" = ota:kernel ]"
out=$("$SH" "$RB/swupdate/ad5x-slot-b.sh" preinst rootfs_size=1 rootfs_sha256=x 2>&1); rc=$?; regrow
check "an install (.swu preinst) refused while unfinished" "[ $rc = 1 ] && echo \"\$out\" | grep -q 'Return to Flashforge firmware is not finished'"
run --forget
out=$("$SH" "$RB/bin/ad5x-boot-main" --no-reboot --force 2>&1); rc=$?; regrow
check "after --forget: Boot main OS allowed" "[ $rc = 0 ] && [ \"\$(flag)\" = ota:kernel2 ]"
fresh
out=$("$SH" "$(dirname "$TOOL")/ad5x-restore-stock" --dry-run 2>&1); rc=$?
check "restore-stock under Kiln's boot loader: runs the return's check" "[ $rc = 2 ] && echo \"\$out\" | grep -q '== ad5x-return-stock' && echo \"\$out\" | grep -q 'result: ready'"
out=$("$SH" "$(dirname "$TOOL")/ad5x-restore-stock" --no-flag 2>&1); rc=$?
check "restore-stock --no-flag under Kiln's boot loader: refused" "[ $rc = 1 ] && echo \"\$out\" | grep -q -- '--no-flag: not here'"
out=$("$SH" "$(dirname "$TOOL")/ad5x-restore-stock" --dry-run --keep-kiln-spl 2>&1); rc=$?
check "restore-stock --keep-kiln-spl under Kiln's boot loader: passed on" "[ $rc = 2 ] && echo \"\$out\" | grep -qx 'target_kind: kiln-spl'"
out=$("$SH" "$(dirname "$TOOL")/ad5x-restore-stock" 2>&1); rc=$?; regrow
check "restore-stock under Kiln's boot loader: the return, done, Flashforge's boot loader back (the default)" "[ $rc = 0 ] && echo \"\$out\" | grep -q 'result: done' && [ \"\$(flag)\" = ota:kernel2 ] && cmp -s -n 1048576 '$R/dev/mmcblk0' '$F/boot.img'"
sed -i 's/ ad5x.uboot=1//' "$R/cmdline"
out=$("$SH" "$(dirname "$TOOL")/ad5x-restore-stock" --keep-kiln-spl 2>&1); rc=$?
check "restore-stock --keep-kiln-spl under Flashforge's boot loader: refused" "[ $rc != 0 ] && echo \"\$out\" | grep -q 'only with Kiln.s boot loader'"
echo "return-stock: $pass passed, $fail failed"
[ "$fail" = 0 ]
