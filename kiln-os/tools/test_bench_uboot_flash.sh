#!/bin/bash
# Test tools/bench/ad5x-uboot-flash against a fake root (AD5X_BENCH_ROOT):
# a 2 MiB file for /dev/mmcblk0 whose first MiB is a step-3 printer's
# (first-mib.img: Kiln's SPL, Flashforge's raw U-Boot at 0xA400), files for
# the partitions (ota with the flag, U-Boot's state, records and settings)
# and sysfs, a fake Moonraker (wget) and devmem (CPSPR), and a dd wrapper
# that can fail part-way, garble what it wrote, or kill the script mid-write
# (a power cut). first-mib.img and first-mib-uboot.img are made by
# u-boot/tools/ad5x_spl_image.py from a stock-like boot.img, a made-up
# spl-mmc.img and u-boot-emmc.img, as u-boot/build.sh makes them.
# Covers every refusal (nothing written), the write ranges and order byte
# for byte (U-Boot's body, then its header sector; the restore the other
# way round), U-Boot's state zeroed first, the read-back, the automatic
# restore, --restore, --status (with and without the candidate), the
# fallback drills, and power cuts at each step.
#
# AD5X_TEST_BB=DIR: run the script and its tools under BusyBox (DIR holds
# its applet links, e.g. made with "busybox --install -s DIR").
#
# usage: tools/test_bench_uboot_flash.sh
# check() evaluates its condition, so rc, want and the rest are read there
# shellcheck disable=SC2016,SC2034
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$REPO/tools/bench/ad5x-uboot-flash
PLIB=$REPO/buildroot/package/flashforge-x2600/lib
BB=${AD5X_TEST_BB:-}
if [ -n "$BB" ]; then
	BB=$(cd "$BB" && pwd)
	SH=$BB/sh TOOLS=$BB REALDD=$BB/dd
	echo "under $("$BB/sh" --help 2>&1 | head -1)"
else
	SH=$(command -v dash || echo /bin/sh) TOOLS=/usr/bin:/bin REALDD=$(command -v dd)
fi
SETSID=$(command -v setsid) || { echo "test_bench_uboot_flash: needs setsid" >&2; exit 1; }
pass=0 fail=0
check() {	# NAME CONDITION
	if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1))
	else echo "  FAIL $1"; fail=$((fail + 1)); [ -n "${out:-}" ] && echo "$out" | sed 's/^/       | /' | tail -n 30; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
F=$T/fix S=$T/stub R=$T/root D=$T/dist L=$T/lib
mkdir -p "$F" "$S" "$T/tmp"

# ------------------------------------------------------------ fixtures
python3 -I - "$F" "$REPO" <<'PY'
import os, random, struct, subprocess, sys, zlib
F, REPO = sys.argv[1], sys.argv[2]
rnd = random.Random(4)
def rb(n): return bytes(rnd.getrandbits(8) for _ in range(n))
def put(n, d): open(os.path.join(F, n), "wb").write(d)
def params(length):
    return b"INGE" + struct.pack("<I", length) + bytes(range(8, 256))
def gpt(m):
    starts = [2048, 18432, 223232, 239616, 444416, 446464, 2543616]
    names = ["kernel", "rootfs", "kernel2", "rootfs2", "ota", "usershare", "userdata"]
    m[0x1fe:0x200] = b"\x55\xaa"
    h = bytearray(92)
    h[0:8] = b"EFI PART"; h[8:12] = b"\0\0\1\0"; h[12:16] = struct.pack("<I", 92)
    struct.pack_into("<QQQQ", h, 24, 1, 15065087, 34, 15065087)
    struct.pack_into("<QII", h, 72, 2, 8, 128)
    m[0x200:0x200 + 92] = h
    for i, (s, n) in enumerate(zip(starts, names)):
        e = bytearray(128)
        e[0:16] = rb(16); e[16:32] = rb(16)
        struct.pack_into("<QQ", e, 32, s, s + 999)
        nm = n.encode("utf-16le"); e[56:56 + len(nm)] = nm
        m[0x400 + i * 128:0x400 + (i + 1) * 128] = e
# Flashforge's first MiB: INGE, GPT, its SPL, its raw U-Boot from 0xA400
boot = bytearray(rb(1 << 20))
boot[0:256] = params(0x4600)
boot[0x200:0x4400] = bytes(0x4200)
gpt(boot)
spl = bytearray(b"\xff" * 0x6000)
spl[0:8] = b"LPSM" + struct.pack("<I", 0x23)
spl[8:0x100] = bytes(0xf8)
spl[0x100:0x200] = params(0x4600)[:8] + bytes(reversed(range(8, 256)))
spl[0x200:0x800] = bytes(0x600)
spl[0x800:0x4500] = rb(0x3d00)
b = b"\0U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)\0"
spl[0x3e00:0x3e00 + len(b)] = b
boot[0x4400:0xa400] = spl
assert boot[0xa400:0xa404] != b"\x27\x05\x19\x56"
put("boot.img", bytes(boot))
# Kiln's SPL, as ad5x-spl-flash wrote it in step 3
kspl = bytearray(27 * 512)
kspl[0:8] = b"LPSM" + struct.pack("<I", 27)
kspl[0x100:0x200] = params(27 * 512)
kspl[0x800:] = rb(27 * 512 - 0x800)
kspl[0x900:0x920] = b"U-Boot SPL 2026.10-kiln-test\0\0\0\0"
put("spl-mmc.img", bytes(kspl))
kspl2 = bytearray(kspl); kspl2[0x1000:0x1010] = b"another build..."
put("spl-other.img", bytes(kspl2))
T = os.path.join(REPO, "u-boot", "tools", "ad5x_spl_image.py")
def tool(*a):
    subprocess.run([sys.executable, "-I", T] + list(a), cwd=F, check=True,
                   stdout=subprocess.DEVNULL)
tool("first-mib", "boot.img", "spl-mmc.img", "first-mib.img")
tool("first-mib", "boot.img", "spl-other.img", "first-mib-other.img")
def uimage(body, os_=17, arch=5, load=0x80100000, name=b"Kiln U-Boot 2026.10-test"):
    h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1791504000, len(body),
                    load, load, zlib.crc32(body), os_, arch, 5, 0, name)
    return h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:] + body
ubody = rb(351580)
put("u-boot-emmc.img", uimage(ubody))
tool("uboot-mib", "first-mib.img", "u-boot-emmc.img", "first-mib-uboot.img")
put("u-boot-other.img", uimage(rb(351580)))
tool("uboot-mib", "first-mib.img", "u-boot-other.img", "first-mib-uboot-other.img")
# u-boot-emmc.img's that Kiln's SPL or this tool would refuse
put("ub-linux.img", uimage(ubody, os_=5))
put("ub-name.img", uimage(ubody, name=b"U-Boot 2026.10"))
put("ub-load.img", uimage(ubody, load=0x80200000))
bad = bytearray(uimage(ubody)); bad[200000] ^= 1; put("ub-badbody.img", bytes(bad))
fm = open(os.path.join(F, "first-mib.img"), "rb").read()
for n in ("ub-linux", "ub-name", "ub-load", "ub-badbody"):
    u = open(os.path.join(F, n + ".img"), "rb").read()
    c = bytearray(fm); c[0xa400:0xa400 + len(u)] = u
    put(n + "-mib.img", bytes(c))
# the disk after step 3: first-mib.img, then more
put("disk.img", fm + rb(1 << 20))
# Flashforge's first MiB with Kiln's U-Boot at 0xA400 (no Kiln SPL)
c = bytearray(boot); u = uimage(ubody); c[0xa400:0xa400 + len(u)] = u
put("boot-uboot.img", bytes(c))
# the slots hold Kiln's 6.6 once Kiln's SPL is in (the main OS puts it
# there); kernel510.uimg: Flashforge's 5.10 still in one
def kimage(body, name=b"Linux-6.6-ad5x"):
    h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1700000000, len(body),
                    0x80F00000, 0x80F00000, zlib.crc32(body), 5, 5, 2, 0, name)
    return h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:] + body
k = kimage(rb(50000))
put("kernel.uimg", k + bytes(4096))
put("kernel510.uimg", kimage(rb(50000), b"Linux-5.10.186+") + bytes(4096))
bad = bytearray(k); bad[30000] ^= 1; put("badbody.uimg", bytes(bad))
# ota: U-Boot's sectors (bootlogic.c's format) and settings
def sector(magic, lines):
    t = ("%s\n" % magic + "".join(l + "\n" for l in lines)).encode()
    t += b"crc32 %08x\n" % zlib.crc32(t)
    return t + bytes(512 - len(t))
put("state73.sec", sector("kiln-uboot-state 1", ["tries 1", "kernel 73", "release 7.3.3-ad5x"]))
put("drill73.sec", sector("kiln-uboot-state 1", ["tries 1", "kernel 73", "release 7.3.3-ad5x"]))
put("drill66.sec", sector("kiln-uboot-state 1", ["tries 2", "kernel 66", "release 6.6.18-rt23-ad5x"]))
r = lambda own, ml: sector("kiln-uboot-records 1", ["failed-own " + own, "failed-mainline " + ml,
                           "fallbacks 1", "reason mainline kernel did not finish starting"])
put("rec73.sec", r("-", "7.3.3-ad5x"))
put("rec66.sec", r("6.6.18-rt23-ad5x", "-"))
put("recold.sec", r("-", "7.3.1-ad5x"))
def env(bootcmd):
    d = b"\0".join([b"ad5x_build=U-Boot 2026.10 (Nov 15 2026 - 19:48:50 +0000)",
                    b"ad5x_delay=2", b"bootcmd=" + bootcmd, b"wdt_os=30"]) + b"\0\0"
    d = d + bytes(0x8000 - 5 - len(d))
    return struct.pack("<I", zlib.crc32(d)) + b"\x01" + d
put("env.bin", env(b"ad5x_boot"))
put("env-other.bin", env(b"run something"))
PY
[ -f "$F/first-mib-uboot-other.img" ] || { echo "test_bench_uboot_flash: fixtures failed" >&2; exit 1; }
sums() { (cd "$1" && sha256sum first-mib.img first-mib-uboot.img u-boot-emmc.img > SHA256SUMS); }

# ------------------------------------------------------------ stubs
stub() { { echo "#!/bin/sh"; cat; } > "$S/$1"; chmod 755 "$S/$1"; }
stub id <<'EOF'
echo "${STUB_UID:-0}"
EOF
stub pidof <<'EOF'
for p in "$@"; do case " ${STUB_BUSY:-} " in *" $p "*) echo 123; exit 0 ;; esac; done
exit 1
EOF
stub wget <<'EOF'
[ -n "${STUB_MR_DOWN:-}" ] && exit 4
printf '{"result": {"eventtime": 1.5, "status": {"print_stats": {"filename": "", "state": "%s", "message": ""}}}}\n' "${STUB_STATE:-standby}"
EOF
# devmem: CPSPR (STUB_CPSPR, default Kiln's SPL started slot B's kernel);
# STUB_NO_DEVMEM: not there
stub devmem <<'EOF'
[ -n "${STUB_NO_DEVMEM:-}" ] && exit 127
[ "$1" = 0x10000034 ] && [ "$2" = 32 ] && [ $# = 2 ] || { echo "devmem: unexpected $*" >&2; exit 1; }
echo "${STUB_CPSPR:-0x00004B68}"
EOF
stub df <<'EOF'
if [ -n "${STUB_DF_AVAIL:-}" ]; then
	echo "Filesystem 1K-blocks Used Available Use% Mounted on"
	echo "/dev/mmcblk0p7 5000000 4999000 $STUB_DF_AVAIL 99% /data"
	exit 0
fi
PATH=$STUB_TOOLS exec df "$@"
EOF
# dd: the real one; writes to the disk or ota logged in $STUB_LOG. For such
# writes whose arguments contain the text:
#   STUB_DD_FAIL       writes 20 sectors (bs=512, count > 20) or nothing, exit 1
#   STUB_DD_FAIL_ONCE  the same, the first such write only
#   STUB_DD_CORRUPT    writes, then garbles 16 bytes at STUB_DD_AT (default
#                      0x20000, inside U-Boot's body), the first such only
#   STUB_DD_CORRUPT_ALL  the same, every such write
#   STUB_DD_KILL       as STUB_DD_FAIL, then kills its process group (the
#                      script started by setsid: a power cut)
stub dd <<'EOF'
dev=0
for a in "$@"; do case "$a" in of=*mmcblk0|of=*mmcblk0p5) dev=1 ;; esac; done
[ $dev = 1 ] || exec "$STUB_REALDD" "$@"
args=$(echo "$*" | sed "s#${AD5X_BENCH_ROOT:-//}##g")
echo "dd $args" >> "$STUB_LOG"
m() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
part() {
	case "$args" in
	*bs=512*count=1\ *|*bs=512*count=1) ;;
	*bs=512*) n=; for a in "$@"; do case "$a" in count=*) a=count=20 ;; esac; n="$n $a"; done
	          "$STUB_REALDD" $n 2>/dev/null ;;
	esac
}
if [ -n "${STUB_DD_KILL:-}" ] && m "$STUB_DD_KILL" "$args"; then part "$@"; kill -9 0; fi
if [ -n "${STUB_DD_FAIL:-}" ] && m "$STUB_DD_FAIL" "$args"; then part "$@"; echo "dd: error writing: Input/output error" >&2; exit 1; fi
if [ -n "${STUB_DD_FAIL_ONCE:-}" ] && m "$STUB_DD_FAIL_ONCE" "$args" && [ ! -f "$STUB_LOG.once" ]; then
	: > "$STUB_LOG.once"; part "$@"; echo "dd: error writing: Input/output error" >&2; exit 1
fi
"$STUB_REALDD" "$@" || exit
for a in "$@"; do case "$a" in of=*) o=${a#of=} ;; esac; done
c=
if [ -n "${STUB_DD_CORRUPT:-}" ] && m "$STUB_DD_CORRUPT" "$args" && [ ! -f "$STUB_LOG.corrupt" ]; then c=1; : > "$STUB_LOG.corrupt"; fi
[ -n "${STUB_DD_CORRUPT_ALL:-}" ] && m "$STUB_DD_CORRUPT_ALL" "$args" && c=1
[ -n "$c" ] && printf 'GARBLED-GARBLED!' | "$STUB_REALDD" of="$o" bs=1 seek=$((${STUB_DD_AT:-131072})) conv=notrunc 2>/dev/null
exit 0
EOF

# ------------------------------------------------------------ the fake root
UBCMD="console=ttyS0,115200n8 loglevel=8 mem=236M@0x0 init=/linuxrc root=/dev/mmcblk0p4 rootwait rootfstype=squashfs ro lpj=11935744 ad5x.uboot=1 ad5x.kernel=own panic=10 loglevel=5 ad5x.wdt=30"
fresh() {	# a printer after step 3, ready for step 4
	rm -rf "$R" "$D" "$L" "$T/dd.log"*
	mkdir -p "$R/etc/init.d" "$R/proc/sys/vm" "$R/run" "$R/dev" "$R/data/ad5x/stock" "$R/data/ad5x/kernel" \
		"$R/sys/class/block/mmcblk0" "$D" "$L/kernel66" "$L/kernel-mainline"
	echo "VERSION=v1.0.0-rc3" > "$R/etc/kiln-version"
	cp "$REPO/buildroot/package/flashforge-x2600/init.d/S99ad5x-booted" "$R/etc/init.d/"
	cp "$PLIB/slot.sh" "$PLIB/uboot.sh" "$L/"
	echo 6.6.18-rt23-ad5x > "$L/kernel66/release"
	echo 7.3.3-ad5x > "$L/kernel-mainline/release"
	echo "console=ttyS0,115200n8 loglevel=8 init=/linuxrc root=/dev/mmcblk0p4 rootwait rootfstype=squashfs ro lpj=11935744 ad5x.kernel=own panic=10 loglevel=5" > "$R/proc/cmdline"
	printf '/dev/root / squashfs ro,relatime 0 0\n/dev/mmcblk0p7 /data ext4 rw,noatime 0 0\n' > "$R/proc/mounts"
	: > "$R/proc/sys/vm/drop_caches"
	: > "$R/run/ad5x-booted"
	echo 0 > "$R/sys/class/block/mmcblk0/ro"
	i=1
	for p in kernel:2048 rootfs:18432 kernel2:223232 rootfs2:239616 ota:444416 usershare:446464 userdata:2543616; do
		d=$R/sys/class/block/mmcblk0p$i; mkdir -p "$d"
		printf 'MAJOR=179\nMINOR=%s\nDEVNAME=mmcblk0p%s\nDEVTYPE=partition\nPARTN=%s\nPARTNAME=%s\n' $i $i $i "${p%%:*}" > "$d/uevent"
		echo "${p#*:}" > "$d/start"
		: > "$R/dev/mmcblk0p$i"
		i=$((i + 1))
	done
	cp "$F/disk.img" "$R/dev/mmcblk0"
	cp "$F/kernel.uimg" "$R/dev/mmcblk0p1"; cp "$F/kernel.uimg" "$R/dev/mmcblk0p3"
	{ printf 'ota:kernel2\n'; head -c $((1048576 - 12)) /dev/zero; } > "$R/dev/mmcblk0p5"
	cp "$F/boot.img" "$R/data/ad5x/stock/boot.img"
	(cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256)
	echo "Flashforge's boot loader: U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)" > "$R/data/ad5x/stock/boot.img.info"
	cp "$F/first-mib.img" "$F/first-mib-uboot.img" "$F/u-boot-emmc.img" "$D/"
	sums "$D"
	unset STUB_UID STUB_BUSY STUB_MR_DOWN STUB_STATE STUB_DF_AVAIL STUB_DD_FAIL STUB_DD_FAIL_ONCE \
		STUB_DD_CORRUPT STUB_DD_CORRUPT_ALL STUB_DD_KILL STUB_DD_AT STUB_CPSPR STUB_NO_DEVMEM \
		AD5X_BENCH_NEED_BLOCK
}
reboot_sum() { (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); }
ota_put() { "$REALDD" if="$1" of="$R/dev/mmcblk0p5" bs=512 seek="$2" conv=notrunc 2>/dev/null; }
ota_is() {	# SECTOR FILE|zero
	if [ "$2" = zero ]; then
		[ "$("$REALDD" if="$R/dev/mmcblk0p5" bs=512 skip="$1" count=1 2>/dev/null | tr -d '\000' | wc -c | tr -d ' ')" = 0 ]
	else
		"$REALDD" if="$R/dev/mmcblk0p5" bs=512 skip="$1" count=1 2>/dev/null | cmp -s - "$2"
	fi
}
disk_put() { { head -c 1048576 "$1"; tail -c +1048577 "$F/disk.img"; } > "$R/dev/mmcblk0"; }
export STUB_LOG=$T/dd.log STUB_REALDD=$REALDD STUB_TOOLS=$TOOLS
run() {	# ARGS: the script; sets out and rc
	out=$(PATH="$S:$TOOLS" AD5X_BENCH_ROOT=$R AD5X_LIB=$L TMPDIR=$T/tmp \
		"$SH" "${RUN_SCRIPT:-$SCRIPT}" "$@" 2>&1); rc=$?
}
run_cut() {	# ARGS: as run, in its own process group (STUB_DD_KILL)
	out=$(PATH="$S:$TOOLS" AD5X_BENCH_ROOT=$R AD5X_LIB=$L TMPDIR=$T/tmp \
		"$SETSID" -w "$SH" "$SCRIPT" "$@" 2>&1); rc=$?
	rmdir "$R/run/ad5x-uboot-flash.lock" 2>/dev/null
}
has() { printf '%s\n' "$out" | grep -q -e "$1"; }	# a regex
disk1() { head -c 1048576 "$R/dev/mmcblk0"; }
is() { disk1 | cmp -s - "$F/$1"; }			# FIXTURE
tail_ok() { [ "$(tail -c +1048577 "$R/dev/mmcblk0" | sha256sum)" = "$(tail -c +1048577 "$F/disk.img" | sha256sum)" ]; }
writes() { grep -c . "$T/dd.log" 2>/dev/null || echo 0; }
untouched() { is first-mib.img && tail_ok && [ "$(writes)" = 0 ]; }
refused() {	# NAME TEXT: refused with TEXT (a regex), nothing written
	want=$2
	check "$1" '[ $rc = 1 ] && has "$want" && untouched'
}
ub_boot() {	# the start after the flash: U-Boot started it (6.6, start 1)
	echo "$UBCMD" > "$R/proc/cmdline"; export STUB_CPSPR=0x00005511
}

# ------------------------------------------------------------ dry run
echo "== dry run"
fresh; run "$D"
check "checks pass, exit 2, nothing written" '[ $rc = 2 ] && untouched && has "dry run; nothing written"'
check "no FAIL line" '! has "FAIL"'
check "says every check" '[ $(printf "%s\n" "$out" | grep -c "^  ok ") -ge 22 ]'
check "first MiB now: Kiln's SPL, Flashforge's U-Boot" 'has "first MiB now: 0-0xA3FF Kiln.s SPL (first-mib.img); from 0xA400 Flashforge.s U-Boot (boot.img)"'
check "CPSPR: Kiln's SPL, phase 6, slot B" 'has "CPSPR (0x10000034): 0x00004B68 (Kiln.s SPL: phase 6, attempt 0, slot B)" && has "ok    CPSPR 0x00004B68: Kiln.s SPL started this boot.s kernel from slot B, first attempt"'
check "the range: sectors 82-768, before the first partition" 'has "U-Boot.s range: sectors 82-768 (0xa400-0x601ff), before the first partition (0x100000)"'
check "this system confirms U-Boot's starts" 'has "ok    this system confirms U-Boot.s starts"'
check "the plan: body first, header last, no state write" 'printf "%s\n" "$out" | grep -q "^  1\. sectors 83-768 (0xa600-0x601ff) of /dev/mmcblk0, U-Boot.s body" && printf "%s\n" "$out" | grep -q "^  2\. sector 82 (0xa400-0xa5ff, U-Boot.s header): .* -> .Kiln U-Boot 2026.10-test.*, last: until then 0xA400 holds no uImage" && ! has "ota sector 1152"'
check "U-Boot should start 6.6" 'has "U-Boot should start the main OS on 6.6 (6.6.18-rt23-ad5x)"'
check "logged" 'grep -q "dry run; nothing written" "$R/data/ad5x/bench/uboot-flash.log"'
fresh; : > "$R/data/ad5x/kernel/mainline"; run "$D"
check "mainline on: 7.3" '[ $rc = 2 ] && has "U-Boot should start the main OS on 7.3 (7.3.3-ad5x, mainline is on)"'
fresh; run --dry-run --yes "$D"
check "--dry-run wins over --yes" '[ $rc = 2 ] && untouched'
fresh; ota_put "$F/state73.sec" 1152; run "$D"
check "a state from step 2: shown, zeroed first in the plan" '[ $rc = 2 ] && has "U-Boot.s state (ota 0x90000): 1 unconfirmed start(s), last kernel 73 (7.3.3-ad5x)" && printf "%s\n" "$out" | grep -q "^  1\. ota sector 1152 (0x90000, U-Boot.s state): zeros" && printf "%s\n" "$out" | grep -q "^  3\. sector 82" && untouched'
fresh; ota_put "$F/env.bin" 1024; ota_put "$F/recold.sec" 1153; run "$D"
check "U-Boot's settings and another release's records: shown, go on" '[ $rc = 2 ] && has "U-Boot.s settings (ota 0x80000): from .U-Boot 2026.10 (Nov 15 2026 - 19:48:50 +0000).; bootcmd=ad5x_boot, ad5x_delay=2, wdt_os=30" && has "failed mainline 7.3.1-ad5x"'
fresh; mkdir -p "$R/data/ad5x/bench"; cp "$SCRIPT" "$D"/* "$R/data/ad5x/bench/"; RUN_SCRIPT=$R/data/ad5x/bench/ad5x-uboot-flash run
check "no DIR: the script's own directory" '[ $rc = 2 ] && has "ok    first-mib-uboot.img: sha256"'
fresh; mkdir -p "$R/data/ad5x/bench"; cp "$D"/* "$R/data/ad5x/bench/"; run
check "no DIR, nothing next to the script: /data/ad5x/bench" '[ $rc = 2 ] && has "ok    first-mib-uboot.img: sha256"'

# ------------------------------------------------------------ refusals
echo "== refusals (exit 1, nothing written)"
fresh; export STUB_UID=1000; run "$D"; refused "not root" "FAIL  not root"
fresh; rm "$R/etc/kiln-version"; run "$D"; refused "not Kiln OS" "not Kiln OS's main OS"
fresh; echo x > "$R/etc/ad5x-recovery"; run "$D"; refused "the recovery OS" "not Kiln OS's main OS"
fresh; sed -i 's#root=/dev/mmcblk0p4#root=/dev/mmcblk0p2#' "$R/proc/cmdline"; run "$D"; refused "slot A" "not started from slot B (root=/dev/mmcblk0p2)"
fresh; sed -i 's#$# ad5x.noslot#' "$R/proc/cmdline"; run "$D"; refused "ad5x.noslot" "not started from slot B"
fresh; rm "$R/run/ad5x-booted"; run "$D"; refused "start-up not finished" "start-up not finished (/run/ad5x-booted missing"
fresh; printf 'ota:kernel\n' | "$REALDD" of="$R/dev/mmcblk0p5" conv=notrunc 2>/dev/null; run "$D"; refused "flag on slot A" "flag 'ota:kernel')"
fresh; export STUB_STATE=printing; run "$D"; refused "printing" "Klipper is printing"
fresh; export STUB_STATE=paused; run "$D"; refused "paused" "Klipper is paused"
fresh; export STUB_MR_DOWN=1; run "$D"; refused "Moonraker silent" "no print state from Moonraker"
fresh; export STUB_MR_DOWN=1; run --moonraker-down-ok "$D"
check "Moonraker silent, --moonraker-down-ok: goes on" '[ $rc = 2 ] && has "going on (--moonraker-down-ok)"'
fresh; export STUB_BUSY=ad5x-update; run "$D"; refused "an update running" "running: ad5x-update"
fresh; export STUB_BUSY=ad5x-spl-flash; run "$D"; refused "ad5x-spl-flash running" "running: ad5x-spl-flash"
fresh; rm "$L/uboot.sh"; run "$D"; refused "no lib/uboot.sh" "this system doesn't confirm U-Boot's starts"
fresh; sed -i '/uboot_started && uboot_booted/d' "$R/etc/init.d/S99ad5x-booted"; run "$D"; refused "S99 without the confirmation" "this system doesn't confirm U-Boot's starts"
fresh; rm "$R/data/ad5x/stock/boot.img"; run "$D"; refused "no boot.img" "no $R/data/ad5x/stock/boot.img"
fresh; echo "0000  boot.img" > "$R/data/ad5x/stock/boot.img.sha256"; run "$D"; refused "boot.img's sha256 wrong" "differs from boot.img.sha256"
fresh; cp "$F/boot-uboot.img" "$R/data/ad5x/stock/boot.img"; reboot_sum; run "$D"; refused "boot.img with a uImage at 0xA400" "boot.img holds a uImage at 0xA400"
fresh; export AD5X_BENCH_NEED_BLOCK=1; run "$D"; refused "the disk not a block device" "is not a block device"
fresh; echo 1 > "$R/sys/class/block/mmcblk0/ro"; run "$D"; refused "the disk read-only" "mmcblk0 is read-only"
fresh; echo "/dev/mmcblk0 /mnt vfat rw 0 0" >> "$R/proc/mounts"; run "$D"; refused "the disk mounted whole" "/dev/mmcblk0 itself is mounted"
fresh; echo 2000 > "$R/sys/class/block/mmcblk0p1/start"; run "$D"; refused "a partition inside the first MiB (sysfs)" "mmcblk0p1 starts at sector 2000, inside the first MiB"
fresh; printf 'X' | "$REALDD" of="$R/dev/mmcblk0" bs=1 seek=1500 conv=notrunc 2>/dev/null; run "$D"
check "the disk differs outside the SPL (GPT): refused" '[ $rc = 1 ] && has "differs from boot.img outside the SPL (offset 0x5dc)" && [ "$(writes)" = 0 ]'
fresh; disk_put "$F/boot.img"; run "$D"
check "Flashforge's SPL (step 3 not done): refused" '[ $rc = 1 ] && has "first MiB now: 0-0xA3FF Flashforge.s SPL (boot.img)" && has "write Kiln.s first (ad5x-spl-flash, step 3)" && [ "$(writes)" = 0 ]'
fresh; cp "$F/first-mib-other.img" "$D/first-mib.img"; sums "$D"; run "$D"
refused "first-mib.img of another build (not the SPL on the disk)" "0-0xA3FF: not first-mib.img (U-Boot SPL 2026.10-kiln-test)"
fresh; export STUB_CPSPR=0x00001A1A; run "$D"; refused "CPSPR not Kiln's (a reboot's value)" "CPSPR 0x00001A1A (not Kiln's): not a start by Kiln's SPL"
fresh; export STUB_CPSPR=0x00004B48; run "$D"; refused "CPSPR phase 4" "CPSPR 0x00004B48"
fresh; export STUB_CPSPR=0x00004B60; run "$D"; refused "CPSPR phase 6 slot A" "CPSPR 0x00004B60 (Kiln's SPL: phase 6, attempt 0, slot A)"
fresh; export STUB_NO_DEVMEM=1; run "$D"; refused "no devmem" "CPSPR  (not read (no devmem))"
fresh; export STUB_CPSPR=0x00004B69; run "$D"
check "CPSPR attempt 1: noted, goes on" '[ $rc = 2 ] && has "note  CPSPR 0x00004B69: Kiln.s SPL started this boot.s kernel, but not at its first try"'
fresh; cp "$F/badbody.uimg" "$R/dev/mmcblk0p3"; run "$D"; refused "kernel2 data CRC wrong" "kernel2 (/dev/mmcblk0p3): uImage header or data CRC wrong"
fresh; cp "$F/kernel510.uimg" "$R/dev/mmcblk0p1"; run "$D"; refused "Flashforge's 5.10 still in p1" "kernel holds .Linux-5.10.186+., not Kiln.s 6.6"
fresh; cp "$F/kernel510.uimg" "$R/dev/mmcblk0p3"; run "$D"; refused "Flashforge's 5.10 still in p3" "kernel2 holds .Linux-5.10.186+., not Kiln.s 6.6"
fresh; export STUB_DF_AVAIL=500; run "$D"; refused "/data almost full" "/data: 500 KiB free"
for f in first-mib.img first-mib-uboot.img u-boot-emmc.img; do
	fresh; rm "$D/$f"; run "$D"; refused "no $f" "no $D/$f"
	fresh; printf 'X' >> "$D/$f"; run "$D"; refused "$f not as SHA256SUMS" "$f: sha256 .*, SHA256SUMS says"
done
fresh; grep -v u-boot-emmc.img "$D/SHA256SUMS" > "$D/s" && mv "$D/s" "$D/SHA256SUMS"; run "$D"; refused "SHA256SUMS without u-boot-emmc.img" "has no single line for u-boot-emmc.img"
fresh; cp "$F/first-mib-uboot-other.img" "$D/first-mib-uboot.img"; sums "$D"; run "$D"
refused "first-mib-uboot.img with another U-Boot" "first-mib-uboot.img isn't first-mib.img with u-boot-emmc.img at 0xA400"
for u in linux:"not a MIPS U-Boot uImage (OS 5, arch 5)" name:"its name isn't Kiln U-Boot" load:"load 0x80200000, entry 0x80200000" badbody:"data CRC wrong"; do
	fresh; cp "$F/ub-${u%%:*}.img" "$D/u-boot-emmc.img"; cp "$F/ub-${u%%:*}-mib.img" "$D/first-mib-uboot.img"; sums "$D"; run "$D"
	refused "u-boot-emmc.img ${u%%:*}" "u-boot-emmc.img: ${u#*:}"
done
fresh; printf 'Y' | "$REALDD" of="$D/first-mib-uboot.img" bs=1 seek=$((0x70000)) conv=notrunc 2>/dev/null; sums "$D"; run "$D"
refused "first-mib-uboot.img differs after U-Boot's range" "first-mib-uboot.img isn't first-mib.img with u-boot-emmc.img"
fresh; ota_put "$F/rec73.sec" 1153; run "$D"; refused "records: the installed 7.3 failed" "name the installed 7.3 (7.3.3-ad5x) as failed: U-Boot would skip it; ad5x-kernel retry first"
fresh; ota_put "$F/rec66.sec" 1153; run "$D"; refused "records: the installed 6.6 failed" "name the installed 6.6 (6.6.18-rt23-ad5x) as failed"
fresh; ota_put "$F/env-other.bin" 1024; run "$D"; refused "settings with another bootcmd" "bootcmd 'run something', not ad5x_boot"
fresh; mkdir "$R/run/ad5x-uboot-flash.lock"; run --yes "$D"; check "another run holds the lock" '[ $rc = 1 ] && has "another ad5x-uboot-flash runs" && untouched'
fresh; run --frobnicate; check "unknown option" '[ $rc = 1 ] && has "unknown option --frobnicate" && untouched'
fresh; run "$D" "$D"; check "two directories" '[ $rc = 1 ] && has "one directory only" && untouched'

# ------------------------------------------------------------ the write
echo "== --yes"
fresh; run --yes "$D"
check "exit 0, done" '[ $rc = 0 ] && has "done: the first MiB reads back" && has "Kiln.s U-Boot is in place"'
check "the first MiB is first-mib-uboot.img byte for byte" 'is first-mib-uboot.img'
check "only sectors 82-768 differ from first-mib.img" '[ "$(disk1 | cmp -l "$F/first-mib.img" - | awk "{o=\$1-1; if (o<41984||o>=393728) b++} END{print b+0}")" = 0 ]'
check "nothing after the first MiB touched" 'tail_ok'
check "two writes: U-Boot's body, then its header sector" '[ "$(writes)" = 2 ] && sed -n 1p "$T/dd.log" | grep -q "first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=83 seek=83 count=686 conv=notrunc,fsync" && sed -n 2p "$T/dd.log" | grep -q "first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=82 seek=82 count=1 conv=notrunc,fsync"'
check "each range read back" 'has "read back (.*): body right" && has "read back (.*): hdr right"'
check "the lock is gone" '[ ! -d "$R/run/ad5x-uboot-flash.lock" ]'
check "logged" 'grep -q "Kiln.s U-Boot is in place" "$R/data/ad5x/bench/uboot-flash.log"'
ub_boot; rm -f "$T/dd.log"; run --yes "$D"
check "again (U-Boot started this boot): nothing to do, no write" '[ $rc = 0 ] && has "nothing to do: from 0xA400 the first MiB is first-mib-uboot.img.s already" && [ "$(writes)" = 0 ]'
run --status "$D"
check "--status: Kiln's U-Boot, its CPSPR value, ad5x.uboot=1" '[ $rc = 0 ] && has "from 0xA400 Kiln.s U-Boot (first-mib-uboot.img)" && has "CPSPR (0x10000034): 0x00005511 (Kiln.s U-Boot started the main OS on 6.6, start 1)" && has "command line: ad5x.uboot=1"'
for c in "0x00005522 the main OS on 7.3, start 2" "0x00005503 the recovery OS)" "0x00005500 a kernel by a bootm typed at its prompt)" "0x000055F1 the main OS on 6.6, start 15"; do
	export STUB_CPSPR=${c%% *}; run --status
	check "--status: CPSPR ${c%% *} decoded" 'has "CPSPR (0x10000034): ${c%% *} (Kiln.s U-Boot started ${c#* }"'
done
export STUB_CPSPR=0x00000000; run --status
check "--status: CPSPR 0 (an older U-Boot)" 'has "(0: a U-Boot proper before patch 0026 started the kernel"'
export STUB_CPSPR=0x00005511
mkdir -p "$T/empty"; run --status "$T/empty"
check "--status without a candidate: Kiln's SPL and Kiln's U-Boot by their content" '[ $rc = 0 ] && has "0-0xA3FF Kiln.s SPL (.U-Boot SPL 2026.10-kiln-test.; no first-mib.img in" && has "from 0xA400 Kiln.s U-Boot, a uImage with good CRCs, 351580 bytes (.Kiln U-Boot 2026.10-test.; no first-mib-uboot.img in"'
check "  read only" '[ "$(writes)" = 0 ] && is first-mib-uboot.img'
fresh; ota_put "$F/state73.sec" 1152; run --yes "$D"
check "a state from step 2: zeroed first, then U-Boot" '[ $rc = 0 ] && is first-mib-uboot.img && ota_is 1152 zero && [ "$(writes)" = 3 ] && sed -n 1p "$T/dd.log" | grep -q "if=/dev/zero of=/dev/mmcblk0p5 bs=512 seek=1152 count=1 conv=notrunc,fsync" && has "read back: U-Boot.s state empty"'
fresh; ota_put "$F/state73.sec" 1152; export STUB_DD_FAIL="of=/dev/mmcblk0p5 bs=512 seek=1152"; run --yes "$D"
check "the state can't be zeroed: exit 3, the first MiB untouched" '[ $rc = 3 ] && has "Nothing was written to the first MiB" && is first-mib.img && [ "$(writes)" = 1 ]'

echo "== --restore"
fresh; run --yes "$D"; rm -f "$T/dd.log"; ub_boot; run --restore
check "dry run: the header sector first, then the rest; exit 2" '[ $rc = 2 ] && printf "%s\n" "$out" | grep -q "^  1\. sector 82 (0xa400-0xa5ff, U-Boot.s header): .Kiln U-Boot 2026.10-test.* first: from then on Kiln.s SPL finds no uImage there" && printf "%s\n" "$out" | grep -q "^  2\. sectors 83-768 (0xa600-0x601ff)" && [ "$(writes)" = 0 ] && is first-mib-uboot.img'
check "dry run: doesn't need the candidate" '! has "first-mib-uboot.img: sha256" && ! has "FAIL"'
run --restore --yes
check "--restore --yes: exit 0, first-mib.img again (Kiln's SPL, Flashforge's U-Boot)" '[ $rc = 0 ] && has "Flashforge.s U-Boot is back at 0xA400" && is first-mib.img && tail_ok'
check "  the header sector, then the rest, from boot.img" '[ "$(writes)" = 2 ] && sed -n 1p "$T/dd.log" | grep -q "stock/boot.img of=/dev/mmcblk0 bs=512 skip=82 seek=82 count=1 conv" && sed -n 2p "$T/dd.log" | grep -q "stock/boot.img of=/dev/mmcblk0 bs=512 skip=83 seek=83 count=686 conv"'
rm -f "$T/dd.log"; run --restore --yes
check "--restore on boot.img's bytes: nothing to do" '[ $rc = 0 ] && has "nothing to do: from 0xA400 the first MiB is boot.img.s already" && [ "$(writes)" = 0 ]'
fresh; disk_put "$F/boot-uboot.img"; run --restore --yes
check "--restore with Flashforge's SPL in front: boot.img" '[ $rc = 0 ] && is boot.img'
fresh; run --yes "$D"; printf 'X' | "$REALDD" of="$R/dev/mmcblk0" bs=1 seek=1500 conv=notrunc 2>/dev/null; rm -f "$T/dd.log"; run --restore --yes
check "--restore refuses a disk that differs elsewhere" '[ $rc = 1 ] && has "differs from boot.img outside the SPL and U-Boot" && [ "$(writes)" = 0 ]'
fresh; run --yes "$D"; export STUB_STATE=printing; rm -f "$T/dd.log"; run --restore --yes
check "--restore refuses while printing" '[ $rc = 1 ] && has "Klipper is printing" && [ "$(writes)" = 0 ] && is first-mib-uboot.img'
fresh; cp "$F/first-mib-uboot.img" "$T/big.img"; printf 'Z' | "$REALDD" of="$T/big.img" bs=1 seek=$((0xF0000)) conv=notrunc 2>/dev/null
disk_put "$T/big.img"; run --restore --yes
check "--restore covers every sector that differs (here to 0xF01FF)" '[ $rc = 0 ] && is first-mib.img && grep -q "skip=83 seek=83 count=1838 " "$T/dd.log"'

echo "== failures while writing"
fresh; export STUB_DD_FAIL="first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=83"; run --yes "$D"
check "the body write fails part-way: boot.img's bytes back, exit 3" '[ $rc = 3 ] && has "writing U-Boot.s body failed" && has "boot.img.s bytes are back from 0xA400" && is first-mib.img && tail_ok'
check "  the header was never written; the restore wrote header, then the rest" '! grep -q "first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=82" "$T/dd.log" && grep stock/boot.img "$T/dd.log" | sed -n 1p | grep -q "skip=82 seek=82 count=1" && grep stock/boot.img "$T/dd.log" | sed -n 2p | grep -q "skip=83 seek=83"'
fresh; export STUB_DD_FAIL="first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=82"; run --yes "$D"
check "the header write fails after the body: boot.img's bytes back, exit 3" '[ $rc = 3 ] && has "writing U-Boot.s header sector failed" && is first-mib.img'
fresh; export STUB_DD_CORRUPT="first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=83"; run --yes "$D"
check "the body reads back wrong: header never written, boot.img back, exit 3" '[ $rc = 3 ] && has "body DIFFERS" && has "U-Boot.s body read back wrong" && is first-mib.img && ! grep -q "first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=82" "$T/dd.log"'
fresh; export STUB_DD_CORRUPT="first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=82"; run --yes "$D"
check "the body garbled after its own read-back: the whole read-back finds it, exit 3" '[ $rc = 3 ] && has "body right" && has "hdr right" && has "the first MiB read back differs" && is first-mib.img'
fresh; export STUB_DD_CORRUPT="first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=82" STUB_DD_AT=$((0xA410)); run --yes "$D"
check "the header sector reads back wrong: exit 3" '[ $rc = 3 ] && has "hdr DIFFERS" && is first-mib.img'
fresh; export STUB_DD_CORRUPT_ALL="of=/dev/mmcblk0 bs=512 skip=83"; run --yes "$D"
check "the restore can't take either: exit 4, loud" '[ $rc = 4 ] && has "THE FIRST MiB IS NOT AS BEFORE. Do not power off" && has "--restore --yes" && ! is first-mib.img'
check "  tried the restore twice" '[ "$(grep -c "stock/boot.img of=/dev/mmcblk0 bs=512 skip=83" "$T/dd.log")" = 2 ]'
unset STUB_DD_CORRUPT_ALL; rm -f "$T/dd.log"; run --status "$D"
check "  --status then: an interrupted write" 'has "from 0xA400 neither boot.img.s nor a whole Kiln U-Boot (no uImage magic): an interrupted write"'
run --yes "$D"; check "  a write is refused then" '[ $rc = 1 ] && has "0xA400: an interrupted write (no uImage magic): --restore first"'
run --restore --yes; check "  --restore --yes then: first-mib.img, exit 0" '[ $rc = 0 ] && is first-mib.img && tail_ok'
fresh; run --yes "$D"; ub_boot; rm -f "$T/dd.log"; export STUB_DD_FAIL_ONCE="stock/boot.img of=/dev/mmcblk0 bs=512 skip=83"; run --restore --yes
check "--restore fails once, the second try takes: exit 0" '[ $rc = 0 ] && has "done on a second try" && is first-mib.img'

echo "== power cut (the script killed mid-write)"
fresh; export STUB_DD_KILL="first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=83"; run_cut --yes "$D"
check "killed during the body write: part of the body, no header" '[ $rc = 137 ] && ! is first-mib.img && ! is first-mib-uboot.img && tail_ok && disk1 | cmp -s -n 512 - "$F/first-mib.img" 41984 41984'
unset STUB_DD_KILL; run --status "$D"
check "  --status: an interrupted write, no uImage magic (Kiln's SPL boots the slot)" 'has "from 0xA400 neither boot.img.s nor a whole Kiln U-Boot (no uImage magic)"'
run --yes "$D"; check "  write refused: --restore first" '[ $rc = 1 ] && has "--restore first"'
run --restore --yes; check "  --restore --yes: first-mib.img" '[ $rc = 0 ] && is first-mib.img && tail_ok'
run --yes "$D"; check "  then the write works" '[ $rc = 0 ] && is first-mib-uboot.img'
fresh; export STUB_DD_KILL="first-mib-uboot.img of=/dev/mmcblk0 bs=512 skip=82"; run_cut --yes "$D"
unset STUB_DD_KILL
check "killed before the header: the body new, the header sector Flashforge's" '[ $rc = 137 ] && disk1 | cmp -s -n $((393728 - 42496)) - "$F/first-mib-uboot.img" 42496 42496 && disk1 | cmp -s -n 512 - "$F/first-mib.img" 41984 41984'
run --status "$D"; check "  --status: no uImage magic" 'has "(no uImage magic): an interrupted write"'
run --restore --yes; check "  --restore --yes: first-mib.img" '[ $rc = 0 ] && is first-mib.img'
fresh; run --yes "$D"; ub_boot; export STUB_DD_KILL="stock/boot.img of=/dev/mmcblk0 bs=512 skip=83"; run_cut --restore --yes
unset STUB_DD_KILL
check "restore killed after the header sector: no uImage magic any more" '[ $rc = 137 ] && disk1 | cmp -s -n 512 - "$F/first-mib.img" 41984 41984 && ! is first-mib.img'
run --restore --yes; check "  --restore --yes again: first-mib.img" '[ $rc = 0 ] && is first-mib.img'

echo "== fallback drills (--drill)"
drill_setup() { fresh; run --yes "$D"; ub_boot; rm -f "$T/dd.log"; }
drill_setup; : > "$R/data/ad5x/kernel/mainline"; run --drill 73
check "73: dry run shows the state and what follows; exit 2" '[ $rc = 2 ] && has "^    kiln-uboot-state 1$" && has "^    tries 1$" && has "^    kernel 73$" && has "^    release 7.3.3-ad5x$" && has "U-Boot records 7.3 (7.3.3-ad5x) as failed" && [ "$(writes)" = 0 ] && ota_is 1152 zero'
run --drill 73 --yes
check "73 --yes: the state sector as U-Boot writes it, nothing else" '[ $rc = 0 ] && ota_is 1152 "$F/drill73.sec" && [ "$(writes)" = 1 ] && grep -q "of=/dev/mmcblk0p5 bs=512 seek=1152 count=1 conv=notrunc,fsync" "$T/dd.log" && is first-mib-uboot.img && has "reads back as written"'
run --status; check "  --status reads it back" 'has "U-Boot.s state (ota 0x90000): 1 unconfirmed start(s), last kernel 73 (7.3.3-ad5x)"'
run --drill 73; check "  a second drill is refused: the state counts a start" '[ $rc = 1 ] && has "already counts a start: --drill clear first"'
rm -f "$T/dd.log"; run --drill clear --yes
check "  --drill clear: zeros" '[ $rc = 0 ] && ota_is 1152 zero && [ "$(writes)" = 1 ]'
drill_setup; run --drill 73; check "73 without mainline on: refused" '[ $rc = 1 ] && has "mainline 7.3 isn.t on" && ota_is 1152 zero'
drill_setup; run --drill 66 --yes
check "66 (mainline off): tries 2; says the recovery OS follows" '[ $rc = 0 ] && ota_is 1152 "$F/drill66.sec" && has "points the flag at slot A (ota:kernel), clears its state and starts the recovery OS" && ! has "stock kernel"'
drill_setup; : > "$R/data/ad5x/kernel/mainline"; run --drill 66
check "66 with mainline on: says 7.3 follows" '[ $rc = 2 ] && has "then starts 7.3 (7.3.3-ad5x)"'
drill_setup; run --drill stock --yes
check "stock: refused (no stock-kernel rung any more), nothing written" '[ $rc = 1 ] && has "no stock-kernel rung since patch 0026; --drill 66 ends in the recovery OS" && ota_is 1152 zero'
fresh; ub_boot; run --drill 73; check "no U-Boot at 0xA400: refused" '[ $rc = 1 ] && has "no whole Kiln U-Boot at 0xA400" && ota_is 1152 zero'
drill_setup; sed -i 's/ ad5x.uboot=1//' "$R/proc/cmdline"; run --drill 66 --yes
check "not started by U-Boot: refused" '[ $rc = 1 ] && has "wasn.t started by Kiln.s U-Boot" && ota_is 1152 zero'
drill_setup; export STUB_STATE=printing; run --drill 66 --yes; check "printing: refused" '[ $rc = 1 ] && ota_is 1152 zero'
drill_setup; rm "$L/uboot.sh"; run --drill 66 --yes; check "a system that doesn't confirm: refused" '[ $rc = 1 ] && ota_is 1152 zero'
drill_setup; export STUB_DD_FAIL="seek=1152"; run --drill 66 --yes; check "the write fails: exit 3" '[ $rc = 3 ] && has "the first MiB untouched"'
fresh; run --drill; check "--drill without a kernel: refused" '[ $rc = 1 ] && has "--drill needs 73, 66 or clear"'
fresh; run --drill 5.10; check "--drill 5.10: refused" '[ $rc = 1 ] && has "--drill 5.10: 73, 66 or clear"'

echo "test_bench_uboot_flash: $pass passed, $fail failed"
[ $fail = 0 ]
