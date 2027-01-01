#!/bin/bash
# Test tools/bench/ad5x-spl-flash against a fake root (AD5X_BENCH_ROOT): a
# 2 MiB file for /dev/mmcblk0 (a stock-like first MiB: INGE, GPT, LPSM and
# Flashforge's banner, then other data), files for the partitions and
# sysfs, a fake Moonraker (wget), and a dd wrapper that can fail part-way,
# corrupt what it wrote, or kill the script mid-write (a power cut). The
# candidate and the plan are made by u-boot/tools/ad5x_spl_image.py from
# that first MiB and a made-up spl-mmc.img, as u-boot/build.sh makes them.
# Covers every refusal (nothing written), the write ranges and order byte
# for byte, the read-back, the automatic restore, --restore and --status.
#
# AD5X_TEST_BB=DIR: run the script and its tools under BusyBox (DIR holds
# its applet links, e.g. made with "busybox --install -s DIR").
#
# usage: tools/test_bench_spl_flash.sh
# check() evaluates its condition, so rc, want and the rest are read there
# shellcheck disable=SC2016,SC2034
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$REPO/tools/bench/ad5x-spl-flash
LIB=$REPO/buildroot/package/flashforge-x2600/lib
BB=${AD5X_TEST_BB:-}
if [ -n "$BB" ]; then
	BB=$(cd "$BB" && pwd)
	SH=$BB/sh TOOLS=$BB REALDD=$BB/dd
	echo "under $("$BB/sh" --help 2>&1 | head -1)"
else
	SH=$(command -v dash || echo /bin/sh) TOOLS=/usr/bin:/bin REALDD=$(command -v dd)
fi
SETSID=$(command -v setsid) || { echo "test_bench_spl_flash: needs setsid" >&2; exit 1; }
pass=0 fail=0
check() {	# NAME CONDITION
	if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1))
	else echo "  FAIL $1"; fail=$((fail + 1)); [ -n "${out:-}" ] && echo "$out" | sed 's/^/       | /' | tail -n 25; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
F=$T/fix S=$T/stub R=$T/root D=$T/dist
mkdir -p "$F" "$S" "$T/tmp"

# ------------------------------------------------------------ fixtures
python3 -I - "$F" "$REPO" <<'PY'
import hashlib, os, random, struct, subprocess, sys, zlib
F, REPO = sys.argv[1], sys.argv[2]
rnd = random.Random(1)
def rb(n): return bytes(rnd.getrandbits(8) for _ in range(n))
def put(n, d): open(os.path.join(F, n), "wb").write(d)

def params(length):
    # INGE block: id, length, then made-up clock values (256 bytes)
    return b"INGE" + struct.pack("<I", length) + bytes(range(8, 256))

def gpt(m, nent=8, starts=None, size=128, first=34, lba=2):
    starts = starts or [2048, 18432, 223232, 239616, 444416, 446464, 2543616]
    names = ["kernel", "rootfs", "kernel2", "rootfs2", "ota", "usershare", "userdata"]
    m[0x1fe:0x200] = b"\x55\xaa"
    h = bytearray(92)
    h[0:8] = b"EFI PART"; h[8:12] = b"\0\0\1\0"; h[12:16] = struct.pack("<I", 92)
    struct.pack_into("<QQQQ", h, 24, 1, 15065087, first, 15065087)
    struct.pack_into("<QII", h, 72, lba, nent, size)
    m[0x200:0x200 + 92] = h
    for i, (s, n) in enumerate(zip(starts, names)):
        e = bytearray(128)
        e[0:16] = rb(16); e[16:32] = rb(16)
        struct.pack_into("<QQ", e, 32, s, s + 999)
        nm = n.encode("utf-16le"); e[56:56 + len(nm)] = nm
        m[lba * 512 + i * 128:lba * 512 + (i + 1) * 128] = e

def first_mib(**kw):
    m = bytearray(rb(1 << 20))
    m[0:256] = params(0x4600)
    m[0x200:0x4400] = bytes(0x4200)
    gpt(m, **kw)
    # Flashforge's SPL: LPSM, 35 blocks, the unit's params copy (its own
    # clock values: not spl-mmc.img's), code with the banner, 0xFF fill
    spl = bytearray(b"\xff" * 0x6000)
    spl[0:8] = b"LPSM" + struct.pack("<I", 0x23)
    spl[8:0x100] = bytes(0xf8)
    spl[0x100:0x200] = params(0x4600)[:8] + bytes(reversed(range(8, 256)))
    spl[0x200:0x800] = bytes(0x600)
    spl[0x800:0x4500] = rb(0x3d00)
    b = b"\0U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)\0"
    spl[0x3e00:0x3e00 + len(b)] = b
    m[0x4400:0xa400] = spl
    return m

boot = first_mib()
put("boot.img", bytes(boot))
put("disk.img", bytes(boot) + rb(1 << 20))
# a made-up spl-mmc.img: LPSM, 27 blocks, default params, code
spl = bytearray(27 * 512)
spl[0:8] = b"LPSM" + struct.pack("<I", 27)
spl[0x100:0x200] = params(27 * 512)
spl[0x800:] = rb(27 * 512 - 0x800)
spl[0x900:0x920] = b"U-Boot SPL 2026.10-kiln-test\0\0\0\0"
put("spl-mmc.img", bytes(spl))
T = os.path.join(REPO, "u-boot", "tools", "ad5x_spl_image.py")
for args in (["first-mib", "boot.img", "spl-mmc.img", "first-mib.img"],
             ["write-plan", "boot.img", "spl-mmc.img", "first-mib-plan.json"]):
    subprocess.run([sys.executable, "-I", T] + args, cwd=F, check=True,
                   stdout=subprocess.DEVNULL)
# another build's SPL (the same size, other code) for a plan that doesn't fit
spl2 = bytearray(spl); spl2[0x1000:0x1010] = b"another build..."
put("spl-other.img", bytes(spl2))
subprocess.run([sys.executable, "-I", T, "write-plan", "boot.img", "spl-other.img",
                "plan-other.json"], cwd=F, check=True, stdout=subprocess.DEVNULL)

def uimage(body, name=b"Linux-5.10.186"):
    h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1700000000, len(body),
                    0x80F00000, 0x80F00000, zlib.crc32(body), 5, 5, 2, 0, name)
    return h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:] + body
k = uimage(rb(50000))
put("kernel.uimg", k + bytes(4096))
bad = bytearray(k); bad[30000] ^= 1; put("badbody.uimg", bytes(bad))
bad = bytearray(k); bad[40] ^= 1; put("badhdr.uimg", bytes(bad))
# Kiln's 6.6 (what the slots hold under Kiln's boot loader) and the saved
# stock kernel (/data/ad5x/stock/kernel.img: a copy of the whole p1, so
# longer than its uImage)
put("k66.uimg", uimage(rb(40000), name=b"Linux-6.6-ad5x"))
put("stock-kernel.img", uimage(rb(60000), name=b"Linux-5.10.186+") + bytes(9000))
# first MiBs whose GPT is wrong (boot.img and the disk alike)
put("gpt-big.img", bytes(first_mib(nent=200)))
put("gpt-lba32.img", bytes(first_mib(lba=32)))		# entries at 0x4000-0x43FF (#68)
put("gpt-lba32-past.img", bytes(first_mib(lba=32, nent=9)))
put("gpt-low.img", bytes(first_mib(starts=[60, 18432, 223232, 239616, 444416, 446464, 2543616])))
PY
[ -f "$F/first-mib-plan.json" ] || { echo "test_bench_spl_flash: fixtures failed" >&2; exit 1; }
(cd "$F" && sha256sum first-mib.img spl-mmc.img first-mib-plan.json > SHA256SUMS)

# ------------------------------------------------------------ stubs
stub() { { echo "#!/bin/sh"; cat; } > "$S/$1"; chmod 755 "$S/$1"; }
stub id <<'EOF'
echo "${STUB_UID:-0}"
EOF
stub pidof <<'EOF'
for p in "$@"; do case " ${STUB_BUSY:-} " in *" $p "*) echo 123; exit 0 ;; esac; done
exit 1
EOF
# Moonraker: STUB_MR_DOWN no answer; STUB_STATE (default standby)
stub wget <<'EOF'
[ -n "${STUB_MR_DOWN:-}" ] && exit 4
printf '{"result": {"eventtime": 1.5, "status": {"print_stats": {"filename": "", "state": "%s", "message": ""}}}}\n' "${STUB_STATE:-standby}"
EOF
stub df <<'EOF'
if [ -n "${STUB_DF_AVAIL:-}" ]; then
	echo "Filesystem 1K-blocks Used Available Use% Mounted on"
	echo "/dev/mmcblk0p7 5000000 4999000 $STUB_DF_AVAIL 99% /data"
	exit 0
fi
PATH=$STUB_TOOLS exec df "$@"
EOF
# dd: the real one, logged (writes to the disk in $STUB_LOG). For writes to
# the disk whose arguments contain the text:
#   STUB_DD_FAIL      writes 20 sectors (bs=512; fewer if it had fewer) or
#                     nothing (bs=4), exit 1
#   STUB_DD_FAIL_ONCE the same, the first such write only
#   STUB_DD_CORRUPT   writes, then garbles 16 bytes at 0x5000 (first only)
#   STUB_DD_CORRUPT_ALL  the same, every such write
#   STUB_DD_KILL      as STUB_DD_FAIL, then kills its process group (the
#                     script started by setsid: a power cut)
#   STUB_DD_KFAIL     for writes to a kernel slot (p1, p3, logged in
#                     $STUB_LOG.k): fail at once when the arguments hold it
stub dd <<'EOF'
disk=0 kp=0
for a in "$@"; do case "$a" in of=*mmcblk0) disk=1 ;; of=*mmcblk0p[13]) kp=1 ;; esac; done
if [ $kp = 1 ]; then
	args=$(echo "$*" | sed "s#${AD5X_BENCH_ROOT:-//}##g")
	echo "dd $args" >> "$STUB_LOG.k"
	case "$args" in *"${STUB_DD_KFAIL:-NONE}"*) exit 1 ;; esac
fi
[ $disk = 1 ] || exec "$STUB_REALDD" "$@"
# the arguments as the script wrote them, without the fake root
args=$(echo "$*" | sed "s#${AD5X_BENCH_ROOT:-//}##g")
echo "dd $args" >> "$STUB_LOG"
m() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
part() {
	case "$args" in
	*bs=512*) n=; for a in "$@"; do case "$a" in count=*) [ "${a#count=}" -gt 20 ] && a=count=20 ;; esac; n="$n $a"; done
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
[ -n "$c" ] && printf 'GARBLED-GARBLED!' | "$STUB_REALDD" of="$o" bs=1 seek=20480 conv=notrunc 2>/dev/null
exit 0
EOF

# ------------------------------------------------------------ the fake root
fresh() {	# a printer ready for the flash
	rm -rf "$R" "$D" "$T/dd.log"*
	mkdir -p "$R/etc" "$R/proc/sys/vm" "$R/run" "$R/dev" "$R/data/ad5x/stock" "$R/sys/class/block/mmcblk0" "$D"
	echo "VERSION=v1.0.0-rc3" > "$R/etc/kiln-version"
	echo "console=ttyS0,115200n8 loglevel=8 init=/linuxrc root=/dev/mmcblk0p4 rootwait rootfstype=squashfs ro lpj=11935744 ad5x.kernel=own panic=10 loglevel=5" > "$R/proc/cmdline"
	printf '/dev/root / squashfs ro,relatime 0 0\n/dev/mmcblk0p7 /data ext4 rw,noatime 0 0\n' > "$R/proc/mounts"
	: > "$R/proc/sys/vm/drop_caches"
	: > "$R/run/ad5x-booted"
	echo 0 > "$R/sys/class/block/mmcblk0/ro"
	echo 30777344 > "$R/sys/class/block/mmcblk0/size"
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
	{ printf 'ota:kernel2\n'; head -c 4084 /dev/zero; } > "$R/dev/mmcblk0p5"
	cp "$F/boot.img" "$R/data/ad5x/stock/boot.img"
	(cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256)
	echo "Flashforge's boot loader: U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)" > "$R/data/ad5x/stock/boot.img.info"
	cp "$F/first-mib.img" "$F/spl-mmc.img" "$F/SHA256SUMS" "$F/first-mib-plan.json" "$D/"
	unset STUB_UID STUB_BUSY STUB_MR_DOWN STUB_STATE STUB_DF_AVAIL STUB_DD_FAIL STUB_DD_FAIL_ONCE \
		STUB_DD_CORRUPT STUB_DD_CORRUPT_ALL STUB_DD_KILL STUB_DD_KFAIL AD5X_BENCH_NEED_BLOCK
}
resum() { (cd "$D" && sha256sum first-mib.img spl-mmc.img first-mib-plan.json > SHA256SUMS); }
reboot_sum() { (cd "$R/data/ad5x/stock" && sha256sum boot.img > boot.img.sha256); }
export STUB_LOG=$T/dd.log STUB_REALDD=$REALDD STUB_TOOLS=$TOOLS
run() {	# ARGS: the script; sets out and rc
	out=$(PATH="$S:$TOOLS" AD5X_BENCH_ROOT=$R AD5X_LIB=$LIB TMPDIR=$T/tmp \
		"$SH" "$SCRIPT" "$@" 2>&1); rc=$?
}
run_cut() {	# ARGS: as run, in its own process group (STUB_DD_KILL)
	out=$(PATH="$S:$TOOLS" AD5X_BENCH_ROOT=$R AD5X_LIB=$LIB TMPDIR=$T/tmp \
		"$SETSID" -w "$SH" "$SCRIPT" "$@" 2>&1); rc=$?
}
has() { printf '%s\n' "$out" | grep -q -e "$1"; }	# a regex
disk1() { head -c 1048576 "$R/dev/mmcblk0"; }
is_boot() { disk1 | cmp -s - "$F/boot.img"; }
is_cand() { disk1 | cmp -s - "$F/first-mib.img"; }
tail_ok() { [ "$(tail -c +1048577 "$R/dev/mmcblk0" | sha256sum)" = "$(tail -c +1048577 "$F/disk.img" | sha256sum)" ]; }
writes() { grep -c . "$T/dd.log" 2>/dev/null || echo 0; }
untouched() { is_boot && tail_ok && [ "$(writes)" = 0 ]; }
refused() {	# NAME TEXT: refused with TEXT (a regex), nothing written
	want=$2
	check "$1" '[ $rc = 1 ] && has "$want" && untouched'
}

# ------------------------------------------------------------ dry run
echo "== dry run"
fresh; run "$D"
check "checks pass, exit 2, nothing written" '[ $rc = 2 ] && untouched && has "dry run; nothing written"'
check "says every check" '[ $(printf "%s\n" "$out" | grep -c "^  ok ") = 20 ]'
plan4() {	# LENGTH-CHANGE SOURCE: the plan's four writes in order, the header last
	printf "%s\n" "$out" | grep -q "^  1\. sector 34 (0x4400-0x45FF, the SPL.s header) zeroed" &&
		printf "%s\n" "$out" | grep -q "^  2\. bytes 0x4600-0xA3FF (sectors 35-81, the SPL.s body)" &&
		printf "%s\n" "$out" | grep -q "^  3\. bytes 0x4-0x7 (the boot ROM.s length): $1" &&
		printf "%s\n" "$out" | grep -q "^  4\. sector 34 (the SPL.s header) from $2, last"
}
check "the plan: the SPL's header zeroed, its body, 0x4-0x7, its header last" \
	'plan4 "00460000 -> 00360000 (17920 -> 13824)" first-mib.img'
check "names the SPLs" 'has "'"'"'U-Boot SPL 2013.07-00190-gtest-dirty (Sep 26 2024 - 23:34:47)'"'"' -> '"'"'U-Boot SPL 2026.10-kiln-test'"'"'"'
check "first MiB now: stock" 'has "first MiB now: stock (length 17920, SPL blocks 35"'
check "the GPT gap" 'has "GPT: entries at LBA 2 end at 0x800, first usable LBA 34, first partition at LBA 2048"'
check "the plan's hashes" 'has "first-mib-plan.json: its verify and write hashes match"'
check "the params copy rule" 'has "the params copy boot.img.s with spl-mmc.img.s length"'
check "logged" 'grep -q "dry run; nothing written" "$R/data/ad5x/bench/spl-flash.log" && grep -q "^  ok    root" "$R/data/ad5x/bench/spl-flash.log"'
fresh; run --dry-run --yes "$D"
check "--dry-run wins over --yes" '[ $rc = 2 ] && untouched'
fresh; rm "$D/first-mib-plan.json"; run "$D"
check "no plan file: fine (it is optional)" '[ $rc = 2 ] && ! has "first-mib-plan.json:"'

# ------------------------------------------------------------ refusals
echo "== refusals (exit 1, nothing written)"
fresh; STUB_UID=1000; export STUB_UID; run "$D"; refused "not root" "FAIL  not root"
fresh; rm "$R/etc/kiln-version"; run "$D"; refused "not Kiln OS" "not Kiln OS's main OS"
fresh; echo x > "$R/etc/ad5x-recovery"; run "$D"; refused "the recovery OS" "not Kiln OS's main OS"
fresh; sed -i 's#root=/dev/mmcblk0p4#root=/dev/mmcblk0p2#' "$R/proc/cmdline"; run "$D"; refused "slot A" "not started from slot B (root=/dev/mmcblk0p2)"
fresh; sed -i 's#$# ad5x.noslot#' "$R/proc/cmdline"; run "$D"; refused "ad5x.noslot (a test boot)" "not started from slot B"
fresh; sed -i 's#root=/dev/mmcblk0p4#root=PARTLABEL=rootfs2#' "$R/proc/cmdline"; run "$D"
check "root=PARTLABEL=rootfs2 is slot B" '[ $rc = 2 ] && has "ok    slot B (root=PARTLABEL=rootfs2)"'
fresh; rm "$R/run/ad5x-booted"; run "$D"; refused "start-up not finished (no marker)" "start-up not finished (/run/ad5x-booted missing"
fresh; printf 'ota:kernel\n' | dd of="$R/dev/mmcblk0p5" conv=notrunc 2>/dev/null; run "$D"; refused "flag on slot A" "flag 'ota:kernel')"
fresh; export STUB_STATE=printing; run "$D"; refused "printing" "Klipper is printing"
fresh; export STUB_STATE=paused; run "$D"; refused "paused" "Klipper is paused"
fresh; export STUB_MR_DOWN=1; run "$D"; refused "Moonraker silent" "no print state from Moonraker"
fresh; export STUB_MR_DOWN=1; run --moonraker-down-ok "$D"
check "Moonraker silent, --moonraker-down-ok: goes on" '[ $rc = 2 ] && has "going on (--moonraker-down-ok)"'
fresh; export STUB_BUSY=ad5x-update; run "$D"; refused "an update running" "running: ad5x-update"
fresh; rm "$R/data/ad5x/stock/boot.img"; run "$D"; refused "no boot.img" "no $R/data/ad5x/stock/boot.img"
fresh; head -c 1000 "$F/boot.img" > "$R/data/ad5x/stock/boot.img"; reboot_sum; run "$D"; refused "boot.img not 1 MiB" "boot.img is 1000 bytes"
fresh; echo "0000  boot.img" > "$R/data/ad5x/stock/boot.img.sha256"; run "$D"; refused "boot.img's sha256 wrong" "differs from boot.img.sha256"
fresh; echo "something else" > "$R/data/ad5x/stock/boot.img.info"; run "$D"; refused "boot.img.info not Flashforge's" "boot.img.info doesn't name Flashforge's SPL"
fresh; printf 'XXXX' | dd of="$R/data/ad5x/stock/boot.img" bs=1 seek=17408 conv=notrunc 2>/dev/null; reboot_sum; run "$D"
refused "boot.img without LPSM" "boot.img lacks INGE at 0"
fresh; export AD5X_BENCH_NEED_BLOCK=1; run "$D"; refused "the disk not a block device" "is not a block device"
fresh; echo 1 > "$R/sys/class/block/mmcblk0/ro"; run "$D"; refused "the disk read-only" "mmcblk0 is read-only"
fresh; echo "/dev/mmcblk0 /mnt vfat rw 0 0" >> "$R/proc/mounts"; run "$D"; refused "the disk mounted whole" "/dev/mmcblk0 itself is mounted"
fresh; echo 40 > "$R/sys/class/block/mmcblk0p1/start"; run "$D"; refused "a partition inside 0xA400 (sysfs)" "mmcblk0p1 starts at sector 40"
fresh; printf 'X' | dd of="$R/dev/mmcblk0" bs=1 seek=1500 conv=notrunc 2>/dev/null; run "$D"
check "the disk differs outside the ranges (GPT): refused, not written" '[ $rc = 1 ] && has "differs from boot.img outside the two ranges (first at offset 0x5dc)" && [ "$(writes)" = 0 ]'
for g in gpt-big:"its entries may reach 0x4400" gpt-low:"a partition starts at LBA 60" gpt-lba32-past:"9 entries of 128 bytes at LBA 32"; do
	fresh; cp "$F/${g%%:*}.img" "$R/data/ad5x/stock/boot.img"; reboot_sum
	{ cat "$F/${g%%:*}.img"; tail -c +1048577 "$F/disk.img"; } > "$R/dev/mmcblk0"
	run "$D"
	check "GPT ${g%%:*}: refused" '[ $rc = 1 ] && has "${g#*:}" && [ "$(writes)" = 0 ]'
done
fresh; cp "$F/gpt-lba32.img" "$R/data/ad5x/stock/boot.img"; reboot_sum
{ cat "$F/gpt-lba32.img"; tail -c +1048577 "$F/disk.img"; } > "$R/dev/mmcblk0"; run "$D"
check "GPT entries at LBA 32 (as on alexshev86's board): read from there" 'has "GPT: entries at LBA 32 end at 0x4400, first usable LBA 34, first partition at LBA 2048"'
fresh; printf 'NOPE' | dd of="$R/dev/mmcblk0" bs=1 seek=512 conv=notrunc 2>/dev/null
printf 'NOPE' | dd of="$R/data/ad5x/stock/boot.img" bs=1 seek=512 conv=notrunc 2>/dev/null; reboot_sum; run "$D"
check "no GPT: refused" '[ $rc = 1 ] && has "lacks INGE at 0, a GPT" && has "no GPT header on the disk" && [ "$(writes)" = 0 ]'
fresh; cp "$F/badbody.uimg" "$R/dev/mmcblk0p1"; run "$D"; refused "kernel (p1) data CRC wrong" "kernel (/dev/mmcblk0p1): uImage header or data CRC wrong"
fresh; cp "$F/badhdr.uimg" "$R/dev/mmcblk0p3"; run "$D"; refused "kernel2 (p3) header CRC wrong" "kernel2 (/dev/mmcblk0p3): uImage header or data CRC wrong"
fresh; export STUB_DF_AVAIL=500; run "$D"; refused "/data almost full" "/data: 500 KiB free"
fresh; rm "$D/first-mib.img"; run "$D"; refused "no first-mib.img" "no $D/first-mib.img"
fresh; printf 'X' >> "$D/spl-mmc.img"; run "$D"; refused "spl-mmc.img not as SHA256SUMS" "spl-mmc.img: sha256"
fresh; grep -v first-mib.img "$D/SHA256SUMS" > "$D/s" && mv "$D/s" "$D/SHA256SUMS"; run "$D"; refused "SHA256SUMS without first-mib.img" "has no single line for first-mib.img"
fresh; printf 'Y' | dd of="$D/first-mib.img" bs=1 seek=2000 conv=notrunc 2>/dev/null; resum; run "$D"
refused "first-mib.img differs outside the ranges" "first-mib.img differs from boot.img outside the two ranges (offset 0x7d0)"
fresh; cp "$F/boot.img" "$D/first-mib.img"; resum; run "$D"; refused "first-mib.img is boot.img" "nothing to write"
fresh; printf 'Z' | dd of="$D/spl-mmc.img" bs=1 seek=5000 conv=notrunc 2>/dev/null; resum; run "$D"
refused "first-mib.img's SPL range not spl-mmc.img" "first-mib.img's SPL range is not spl-mmc.img"
fresh; printf '\000\070\000\000' | dd of="$D/first-mib.img" bs=1 seek=4 conv=notrunc 2>/dev/null; resum; run "$D"
refused "the length field doesn't agree" "length 14336, LPSM blocks 27, spl-mmc.img 13824 bytes"
fresh; cp "$F/plan-other.json" "$D/first-mib-plan.json"; resum; run "$D"; refused "another build's plan" "first-mib-plan.json's hashes don't match"
fresh; mkdir "$R/run/ad5x-spl-flash.lock"; run --yes "$D"; check "another run holds the lock" '[ $rc = 1 ] && has "another ad5x-spl-flash runs" && untouched'
fresh; run --frobnicate; check "unknown option" '[ $rc = 1 ] && has "unknown option --frobnicate" && untouched'
fresh; run "$D" "$D"; check "two directories" '[ $rc = 1 ] && has "one directory only" && untouched'

# ------------------------------------------------------------ the flash
echo "== --yes"
fresh; run --yes "$D"
check "exit 0, done" '[ $rc = 0 ] && has "done: the first MiB reads back" && has "Kiln.s SPL is in place"'
check "the first MiB is first-mib.img byte for byte" 'is_cand'
check "only 0x4-0x7 and 0x4400-0xA3FF differ from boot.img" '[ "$(disk1 | cmp -l "$F/boot.img" - | awk "{o=\$1-1; if (!((o>=4&&o<=7)||(o>=17408&&o<41984))) b++} END{print b+0}")" = 0 ]'
check "bytes 0-3, 8-0x43FF, 0xA400-1 MiB as before" '[ "$(disk1 | head -c 4 | od -An -tx1)" = "$(head -c 4 "$F/boot.img" | od -An -tx1)" ] && disk1 | cmp -s -n $((17408 - 8)) - "$F/boot.img" 8 8 && disk1 | cmp -s - "$F/boot.img" 41984 41984'
check "nothing after the first MiB touched" 'tail_ok'
writes4() {	# SOURCE: the dd log holds the four writes from it, the header last
	[ "$(writes)" = 4 ] && sed -n 1p "$T/dd.log" | grep -q "^dd if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34 count=1 conv=notrunc,fsync" &&
		sed -n 2p "$T/dd.log" | grep -q "$1 of=/dev/mmcblk0 bs=512 skip=35 seek=35 count=47 conv=notrunc,fsync" &&
		sed -n 3p "$T/dd.log" | grep -q "$1 of=/dev/mmcblk0 bs=4 skip=1 seek=1 count=1 conv=notrunc,fsync" &&
		sed -n 4p "$T/dd.log" | grep -q "$1 of=/dev/mmcblk0 bs=512 skip=34 seek=34 count=1 conv=notrunc,fsync"
}
check "four writes: the header zeroed, the body, the length, the header" 'writes4 first-mib.img'
check "each write read back" 'has "hdr0 range right" && has "body range right" && has "len range right" && has "hdr range right"'
check "the log has it" 'grep -q "done: the first MiB reads back" "$R/data/ad5x/bench/spl-flash.log" && grep -q "dd if=.*first-mib.img of=/dev/mmcblk0 bs=512" "$R/data/ad5x/bench/spl-flash.log"'
check "the lock is gone" '[ ! -d "$R/run/ad5x-spl-flash.lock" ]'
rm -f "$T/dd.log"; run --yes "$D"
check "again: nothing to do, exit 0, no write" '[ $rc = 0 ] && has "nothing to do: the first MiB is first-mib.img already" && [ "$(writes)" = 0 ]'
run --status "$D"
check "--status: flashed" '[ $rc = 0 ] && has "first MiB now: flashed (length 13824, SPL blocks 27, banner '"'"'U-Boot SPL 2026.10-kiln-test'"'"')"'

echo "== --restore"
rm -f "$T/dd.log"; run --restore "$D"
check "dry run: the same order (the length grows), exit 2" '[ $rc = 2 ] && plan4 "00360000 -> 00460000 (13824 -> 17920)" boot.img && [ "$(writes)" = 0 ] && is_cand'
check "dry run: doesn't need the candidate's checks" '! has "first-mib.img: sha256"'
run --restore --yes
check "--restore --yes: exit 0, boot.img again" '[ $rc = 0 ] && has "Flashforge.s SPL is back" && is_boot && tail_ok'
check "the header zeroed, the body, the length, the header" 'writes4 boot.img'
rm -f "$T/dd.log"; run --restore --yes
check "--restore on boot.img: nothing to do" '[ $rc = 0 ] && has "nothing to do: the first MiB is boot.img already" && [ "$(writes)" = 0 ]'
fresh; run --status "$D"; check "--status: stock" '[ $rc = 0 ] && has "first MiB now: stock"'
fresh; printf 'X' | dd of="$R/dev/mmcblk0" bs=1 seek=1500 conv=notrunc 2>/dev/null; run --restore --yes
check "--restore refuses a disk that differs elsewhere" '[ $rc = 1 ] && has "differs from boot.img outside the two ranges" && [ "$(writes)" = 0 ]'
fresh; export STUB_STATE=printing; run --restore --yes; refused "--restore refuses while printing" "Klipper is printing"

echo "== --restore over Kiln's 6.6 in the slots: the saved stock kernel first"
kslots() {	# a flashed printer whose slots hold Kiln's 6.6; the saved stock kernel or not
	fresh; run --yes "$D"; rm -f "$T/dd.log"*
	cp "$F/k66.uimg" "$R/dev/mmcblk0p1"; cp "$F/k66.uimg" "$R/dev/mmcblk0p3"
	if [ "${1:-}" != nokernel ]; then
		cp "$F/stock-kernel.img" "$R/data/ad5x/stock/kernel.img"
		(cd "$R/data/ad5x/stock" && echo x > rootfs.squashfs && sha256sum rootfs.squashfs kernel.img > SHA256SUMS)
	fi
}
stock_in() { head -c "$(wc -c < "$F/stock-kernel.img")" "$1" | cmp -s - "$F/stock-kernel.img"; }
kwrites() { grep -c . "$T/dd.log.k" 2>/dev/null || echo 0; }
kslots nokernel; run --restore --yes
check "6.6 in the slots, no saved stock kernel: refused, nothing written" '[ $rc = 1 ] && has "no /data/ad5x/stock/kernel.img: Flashforge.s SPL would go back over a kernel it can.t start; refused" && is_cand && [ "$(writes)" = 0 ] && [ "$(kwrites)" = 0 ]'
check "  says what each slot holds" 'has "kernel (/dev/mmcblk0p1) holds .Linux-6.6-ad5x., not Flashforge.s 5.10" && has "kernel2 (/dev/mmcblk0p3) holds .Linux-6.6-ad5x."'
kslots; run --restore
check "dry run: the saved kernel into both slots, then the first MiB; exit 2, nothing written" '[ $rc = 2 ] && has "first, the saved stock kernel (/data/ad5x/stock/kernel.img, 69064 bytes) into:" && has "^  - kernel (/dev/mmcblk0p1)" && has "^  - kernel2 (/dev/mmcblk0p3)" && has "bytes 0x4-0x7" && [ "$(writes)" = 0 ] && [ "$(kwrites)" = 0 ] && is_cand'
run --restore --yes
check "--restore --yes: both slots hold the saved 5.10, then boot.img" '[ $rc = 0 ] && stock_in "$R/dev/mmcblk0p1" && stock_in "$R/dev/mmcblk0p3" && is_boot && has "Flashforge.s SPL is back"'
check "  each slot: zeros, the body, the header last; before the first MiB" '[ "$(kwrites)" = 6 ] && sed -n 1p "$T/dd.log.k" | grep -q "if=/dev/zero of=/dev/mmcblk0p1 bs=4096 count=1" && sed -n 2p "$T/dd.log.k" | grep -q "kernel.img of=/dev/mmcblk0p1 bs=4096 skip=1 seek=1" && sed -n 3p "$T/dd.log.k" | grep -q "kernel.img of=/dev/mmcblk0p1 bs=4096 count=1" && sed -n 6p "$T/dd.log.k" | grep -q "kernel.img of=/dev/mmcblk0p3 bs=4096 count=1" && [ "$(writes)" = 4 ]'
kslots; cp "$F/kernel.uimg" "$R/dev/mmcblk0p1"; run --restore --yes
check "only the slot that needs it (p3)" '[ $rc = 0 ] && [ "$(kwrites)" = 3 ] && ! grep -q mmcblk0p1 "$T/dd.log.k" && stock_in "$R/dev/mmcblk0p3" && is_boot'
kslots; echo "0000  kernel.img" > "$R/data/ad5x/stock/SHA256SUMS"; run --restore --yes
check "saved kernel's sha256 not as SHA256SUMS: refused" '[ $rc = 1 ] && has "isn.t the one in /data/ad5x/stock/SHA256SUMS" && is_cand && [ "$(kwrites)" = 0 ]'
kslots; cp "$F/k66.uimg" "$R/data/ad5x/stock/kernel.img"; (cd "$R/data/ad5x/stock" && sha256sum rootfs.squashfs kernel.img > SHA256SUMS); run --restore --yes
check "saved kernel not a 5.10: refused" '[ $rc = 1 ] && has "is not a whole Flashforge 5.10 uImage (.Linux-6.6-ad5x.)" && is_cand && [ "$(kwrites)" = 0 ]'
kslots; export STUB_DD_KFAIL="kernel.img of=/dev/mmcblk0p3 bs=4096 count=1"; run --restore --yes
check "the header write of p3 fails: exit 3, the first MiB untouched" '[ $rc = 3 ] && has "writing the saved stock kernel into kernel2 failed" && has "The first MiB is untouched" && is_cand && [ "$(writes)" = 0 ]'
unset STUB_DD_KFAIL; run --restore --yes
check "  --restore --yes again: done" '[ $rc = 0 ] && stock_in "$R/dev/mmcblk0p3" && is_boot'
fresh; cp "$F/k66.uimg" "$R/dev/mmcblk0p3"; cp "$F/stock-kernel.img" "$R/data/ad5x/stock/kernel.img"
(cd "$R/data/ad5x/stock" && sha256sum boot.img kernel.img > SHA256SUMS); rm -f "$T/dd.log"*; run --restore --yes
check "Flashforge's SPL already back over a 6.6 in p3: the kernel goes back, nothing else" '[ $rc = 0 ] && has "both slots hold Flashforge.s 5.10; the first MiB was boot.img already" && stock_in "$R/dev/mmcblk0p3" && [ "$(writes)" = 0 ] && is_boot'
fresh; cp "$F/k66.uimg" "$R/dev/mmcblk0p1"; run "$D"
check "the flash itself doesn't mind a 6.6 in a slot (Kiln's SPL starts it)" '[ $rc = 2 ] && has "kernel (/dev/mmcblk0p1): uImage header and data CRCs good"'

echo "== failures while writing"
fresh; export STUB_DD_FAIL="first-mib.img of=/dev/mmcblk0 bs=512"; run --yes "$D"
check "the SPL body write fails part-way: boot.img back, exit 3" '[ $rc = 3 ] && has "writing the body range failed" && has "boot.img.s bytes are back" && is_boot && tail_ok'
check "  the restore wrote the body, the length (unchanged), the header" 'grep -q "boot.img of=/dev/mmcblk0 bs=512 skip=35" "$T/dd.log" && grep -q "boot.img of=/dev/mmcblk0 bs=4 skip=1" "$T/dd.log" && grep -q "boot.img of=/dev/mmcblk0 bs=512 skip=34" "$T/dd.log"'
fresh; export STUB_DD_FAIL="first-mib.img of=/dev/mmcblk0 bs=4"; run --yes "$D"
check "the length write fails after the SPL: boot.img back, exit 3" '[ $rc = 3 ] && has "writing the len range failed" && is_boot && tail_ok'
check "  restore order: the header zeroed, the body, the length, the header" '[ "$(grep -c boot.img "$T/dd.log")" = 3 ] && grep -A3 "first-mib.img of=/dev/mmcblk0 bs=4" "$T/dd.log" | sed -n 2p | grep -q "^dd if=/dev/zero" && grep boot.img "$T/dd.log" | sed -n 1p | grep -q "bs=512 skip=35" && grep boot.img "$T/dd.log" | sed -n 2p | grep -q "bs=4" && grep boot.img "$T/dd.log" | sed -n 3p | grep -q "bs=512 skip=34"'
fresh; export STUB_DD_CORRUPT="first-mib.img of=/dev/mmcblk0 bs=4"; run --yes "$D"
check "the SPL range garbled after its own read-back: the whole read-back finds it, boot.img back, exit 3" '[ $rc = 3 ] && has "len range right" && has "the first MiB read back differs from first-mib.img (ranges 15)" && is_boot && tail_ok'
fresh; export STUB_DD_CORRUPT="first-mib.img of=/dev/mmcblk0 bs=512"; run --yes "$D"
check "read-back differs: boot.img back, exit 3" '[ $rc = 3 ] && has "body range DIFFERS" && has "the body range read back wrong" && is_boot'
check "  the length was never written" '! grep -q "first-mib.img of=/dev/mmcblk0 bs=4" "$T/dd.log"'
fresh; export STUB_DD_CORRUPT_ALL="of=/dev/mmcblk0 bs=512"; run --yes "$D"
check "the restore can't take either: exit 4, loud" '[ $rc = 4 ] && has "THE FIRST MiB IS NOT AS BEFORE. Do not power off" && has "--restore --yes" && ! is_boot'
check "  reports what is on the disk" 'has "first MiB now: ranges"'
check "  tried the restore twice" '[ "$(grep -c "boot.img of=/dev/mmcblk0 bs=512" "$T/dd.log")" = 2 ]'
unset STUB_DD_CORRUPT_ALL; rm -f "$T/dd.log"; run --status "$D"
check "  --status then: partial" 'has "first MiB now: partial"'
run --yes "$D"; check "  a flash is refused then" '[ $rc = 1 ] && has "an interrupted write is on the disk: --restore first"'
run --restore --yes; check "  --restore --yes then: boot.img, exit 0" '[ $rc = 0 ] && is_boot && tail_ok'
echo "== --status without DIR"
fresh; run --yes "$D"; rm -f "$T/dd.log"; run --status
check "flashed, no candidate anywhere: not stock, no claim of an interrupted write" '[ $rc = 0 ] && has "first MiB now: not stock, no first-mib.img in .* to compare (length 13824, SPL blocks 27, banner .U-Boot SPL 2026.10-kiln-test.)" && ! has "interrupted" && [ "$(writes)" = 0 ]'
mkdir -p "$R/data/ad5x/bench"; cp "$D"/* "$R/data/ad5x/bench/"; run --status
check "  the candidate in /data/ad5x/bench: flashed" '[ $rc = 0 ] && has "first MiB now: flashed"'
mkdir -p "$T/own"; cp "$SCRIPT" "$D"/* "$T/own/"; rm "$R/data/ad5x/bench/first-mib.img"
out=$(PATH="$S:$TOOLS" AD5X_BENCH_ROOT=$R AD5X_LIB=$LIB TMPDIR=$T/tmp "$SH" "$T/own/ad5x-spl-flash" --status 2>&1); rc=$?
check "  the candidate next to the script: flashed" '[ $rc = 0 ] && has "first MiB now: flashed"'
python3 -I - "$R/dev/mmcblk0" <<'PY'
import struct, sys, zlib
body = bytes(range(256)) * 1000
h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1, len(body), 0x80100000,
                0x80100000, zlib.crc32(body), 17, 5, 5, 0, b"Kiln U-Boot test")
h = h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:]
with open(sys.argv[1], "r+b") as f:
    f.seek(0xA400); f.write(h + body)
PY
run --status "$D"
check "U-Boot at 0xA400 (step 4): says so, points at ad5x-uboot-flash" '[ $rc = 0 ] && has "differs from boot.img from 0xa400 on, after the SPL: U-Boot proper at 0xA400 (step 4)? ad5x-uboot-flash --status, and its --restore first"'
rm -f "$T/dd.log"; run --restore --yes
check "  --restore refused then, nothing written" '[ $rc = 1 ] && has "ad5x-uboot-flash" && [ "$(writes)" = 0 ]'
fresh; run --yes "$D"; rm -f "$T/dd.log"; export STUB_DD_FAIL_ONCE="boot.img of=/dev/mmcblk0 bs=512"; run --restore --yes
check "--restore fails once, the second try takes: exit 0" '[ $rc = 0 ] && has "done on a second try" && is_boot'

echo "== power cut (the script killed mid-write)"
fresh; export STUB_DD_KILL="first-mib.img of=/dev/mmcblk0 bs=512"; run_cut --yes "$D"
hdr_zero() { [ -z "$(disk1 | tail -c +17409 | head -c 512 | tr -d '\000' | head -c 1)" ]; }
check "killed during the SPL body: no SPL header (the boot ROM goes to USB mode)" '[ $rc = 137 ] && ! is_boot && ! is_cand && hdr_zero && tail_ok'
unset STUB_DD_KILL; rmdir "$R/run/ad5x-spl-flash.lock" 2>/dev/null; run --status "$D"
check "  --status: partial" 'has "first MiB now: partial"'
run --yes "$D"; check "  flash refused: --restore first" '[ $rc = 1 ] && has "--restore first"'
run --restore --yes; check "  --restore --yes: boot.img, exit 0" '[ $rc = 0 ] && is_boot && tail_ok'
run --yes "$D"; check "  then the flash works" '[ $rc = 0 ] && is_cand'
fresh; export STUB_DD_KILL="first-mib.img of=/dev/mmcblk0 bs=4"; run_cut --yes "$D"
unset STUB_DD_KILL; rmdir "$R/run/ad5x-spl-flash.lock" 2>/dev/null
check "killed before the length: the body new, the length old, no SPL header" '[ $rc = 137 ] && [ "$(disk1 | od -An -t u4 -j 4 -N 4 | tr -d " ")" = 17920 ] && disk1 | cmp -s -n 24064 - "$F/first-mib.img" 17920 17920 && hdr_zero'
run --status "$D"; check "  --status: partial, length 17920, no header, Kiln's banner" 'has "first MiB now: partial (length 17920, SPL blocks 0, banner '"'"'U-Boot SPL 2026.10-kiln-test'"'"')"'
run --restore --yes; check "  --restore --yes: boot.img" '[ $rc = 0 ] && is_boot'
fresh; export STUB_DD_KILL="if=/dev/zero of=/dev/mmcblk0 bs=512 seek=34"; run_cut --yes "$D"
unset STUB_DD_KILL; rmdir "$R/run/ad5x-spl-flash.lock" 2>/dev/null
check "killed zeroing the header: Flashforge's body, no SPL header" '[ $rc = 137 ] && hdr_zero && disk1 | cmp -s -n 24064 - "$F/boot.img" 17920 17920'
run --restore --yes; check "  --restore --yes: boot.img" '[ $rc = 0 ] && is_boot'
fresh; export STUB_DD_KILL="first-mib.img of=/dev/mmcblk0 bs=512 skip=34"; run_cut --yes "$D"
unset STUB_DD_KILL; rmdir "$R/run/ad5x-spl-flash.lock" 2>/dev/null
check "killed after the header: Kiln's SPL whole" '[ $rc = 137 ] && is_cand'
run --status "$D"; check "  --status: flashed" 'has "first MiB now: flashed"'

echo "test_bench_spl_flash: $pass passed, $fail failed"
[ $fail = 0 ]
