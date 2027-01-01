#!/bin/bash
# Test tools/bench/ad5x-uboot-chainload against a fake recovery OS
# (AD5X_BENCH_ROOT): files for /proc, /sys, the partitions and /data,
# stubs for insmod, rmmod, dmesg, uname, id, pidof, ip, mount, killall,
# sleep and ad5x-boot-main, and made-up chainload_uboot.ko and
# u-boot-kernel-slot.img. The jump runs inline (AD5X_BENCH_NODETACH): it
# writes 1 into a file standing for /sys/module/chainload_uboot/parameters/go.
# Covers every refusal (nothing staged, flag untouched), the dry run, the
# staging and what happens before the jump, --main and --records.
#
# AD5X_TEST_BB=DIR: run the script and its tools under BusyBox (DIR holds
# its applet links, e.g. made with "busybox --install -s DIR").
#
# usage: tools/test_bench_uboot_chainload.sh
# check() evaluates its condition, so rc, want and the rest are read there
# shellcheck disable=SC2016,SC2034
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$REPO/tools/bench/ad5x-uboot-chainload
LIB=$REPO/buildroot/package/flashforge-x2600/lib
BB=${AD5X_TEST_BB:-}
if [ -n "$BB" ]; then
	BB=$(cd "$BB" && pwd)
	SH=$BB/sh TOOLS=$BB
	echo "under $("$BB/sh" --help 2>&1 | head -1)"
else
	SH=$(command -v dash || echo /bin/sh) TOOLS=/usr/bin:/bin
fi
pass=0 fail=0
check() {	# NAME CONDITION
	if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1))
	else echo "  FAIL $1"; fail=$((fail + 1)); [ -n "${out:-}" ] && echo "$out" | sed 's/^/       | /' | tail -n 25; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
F=$T/fix S=$T/stub R=$T/root D=$T/dist
mkdir -p "$F" "$S"

# ------------------------------------------------------------ fixtures
python3 -I - "$F" <<'PY'
import os, random, struct, sys, zlib
F = sys.argv[1]
rnd = random.Random(2)
def rb(n): return bytes(rnd.getrandbits(8) for _ in range(n))
def put(n, d): open(os.path.join(F, n), "wb").write(d)
def uimage(body, load=0x80100000, ep=None, os_=5, arch=5, typ=2, comp=0,
           name=b"Kiln U-Boot 2026.10"):
    ep = load if ep is None else ep
    h = struct.pack(">IIIIIIIBBBB32s", 0x27051956, 0, 1700000000, len(body),
                    load, ep, zlib.crc32(body), os_, arch, typ, comp, name)
    return h[:4] + struct.pack(">I", zlib.crc32(h)) + h[8:] + body
body = rb(351580)
good = uimage(body)
put("u-boot-kernel-slot.img", good)
bad = bytearray(good); bad[100000] ^= 1; put("img-badbody", bytes(bad))
put("img-kernel", uimage(body, load=0x80F00000))
put("img-entry", uimage(body, ep=0x80100400))
put("img-gzip", uimage(body, comp=1))
put("img-emmc", uimage(body, os_=17, typ=5))      # u-boot-emmc.img's kind
put("img-name", uimage(body, name=b"Linux-6.6"))
put("img-short", good[:-1000])
put("img-raw", body)
put("kernel.uimg", uimage(rb(40000), load=0x80F00000, name=b"Linux-5.10.186"))
k = bytearray(uimage(rb(40000), load=0x80F00000)); k[40] ^= 1
put("kernel-badhdr.uimg", bytes(k))
def ko(name=b"chainload_uboot", load=b"kiln_load=0x80100000\0",
       vermagic=b"5.10.186+ SMP preempt mod_unload MIPS32_R5 32BIT "):
    return (b"\x7fELF" + rb(3000) + b"\0description=Start U-Boot proper\0license=GPL\0"
            + load + b"srcversion=E12125E22C7BBB9B18C275C\0depends=\0name=" + name
            + b"\0vermagic=" + vermagic + b"\0" + rb(2000))
put("chainload_uboot.ko", ko())
put("ko-vermagic", ko(vermagic=b"6.6.66-kiln SMP preempt mod_unload MIPS32_R5 32BIT "))
put("ko-production", ko(name=b"chainload", load=b""))
put("rootfs2", b"hsqs" + rb(5000))
PY
(cd "$F" && sha256sum chainload_uboot.ko u-boot-kernel-slot.img > SHA256SUMS)

# ------------------------------------------------------------ stubs
stub() { { echo "#!/bin/sh"; cat; } > "$S/$1"; chmod 755 "$S/$1"; }
calls=$T/calls
export STUB_CALLS=$calls
stub id <<'EOF'
echo "${STUB_UID:-0}"
EOF
stub uname <<'EOF'
echo "${STUB_UNAME:-5.10.186+}"
EOF
stub pidof <<'EOF'
for p in "$@"; do case " ${STUB_BUSY:-} " in *" $p "*) echo 123; exit 0 ;; esac; done
exit 1
EOF
# insmod: logged; makes the module's go parameter: a FIFO whose reader
# keeps what was written (go.value) and then ends the script for good (the
# jump; the script exec'ed itself for it, same PID), or with STUB_GO_REFUSE
# a file the script can't write (the module refusing)
stub insmod <<'EOF'
echo "insmod $*" | sed "s#${AD5X_BENCH_ROOT:-//}##g" >> "$STUB_CALLS"
[ -n "${STUB_INSMOD_FAIL:-}" ] && { echo "insmod: can't insert: Invalid argument" >&2; exit 1; }
g=$AD5X_BENCH_ROOT/sys/module/chainload_uboot/parameters
mkdir -p "$g"
if [ -n "${STUB_GO_REFUSE:-}" ]; then
	: > "$g/go"; chmod 444 "$g/go"
else
	mkfifo "$g/go"
	pid=$PPID
	( read -r v < "$g/go"; echo "$v" > "$g/go.value"; kill -9 $pid ) </dev/null >/dev/null 2>&1 &
	echo $! > "$STUB_CALLS.reader"
fi
echo "chainload_uboot 16384 0 - Live 0x00000000" >> "$AD5X_BENCH_ROOT/proc/modules"
exit 0
EOF
stub dmesg <<'EOF'
echo "[  1.0] chainload: uImage header skipped"
echo "[  1.1] chainload: staged; echo 1 > /sys/module/chainload/parameters/go"
EOF
stub rmmod <<'EOF'
echo "rmmod $*" >> "$STUB_CALLS"
[ "$1" = chainload_uboot ] && [ -f "$STUB_CALLS.reader" ] && kill "$(cat "$STUB_CALLS.reader")" 2>/dev/null
exit 0
EOF
for c in ip killall mount; do
	stub $c <<'EOF'
echo "${0##*/} $*" >> "$STUB_CALLS"
EOF
done
stub sleep <<'EOF'
exit 0
EOF
stub sync <<'EOF'
echo "sync" >> "$STUB_CALLS"
EOF
# ad5x-boot-main: the recovery OS's; here it writes the flag (or fails)
stub ad5x-boot-main <<'EOF'
echo "ad5x-boot-main $*" >> "$STUB_CALLS"
[ -n "${STUB_BOOTMAIN_FAIL:-}" ] && { echo "boot-main: error: slot B holds 'empty'" >&2; exit 1; }
printf 'ota:kernel2\n' | dd of="$AD5X_BENCH_ROOT/dev/mmcblk0p5" conv=notrunc 2>/dev/null
echo "boot-main: boot flag ota:kernel2"
EOF

# ------------------------------------------------------------ the fake root
fresh() {	# the recovery OS, ready
	[ -f "$calls.reader" ] && kill "$(cat "$calls.reader")" 2>/dev/null
	rm -rf "$R" "$D" "$calls" "$calls.reader"
	mkdir -p "$R/etc/init.d" "$R/proc" "$R/run/ad5x" "$R/dev" "$R/data/ad5x/kernel" "$D" \
		"$R/sys/bus/platform/drivers/dwc2/13500000.otg" "$R/sys/bus/platform/drivers/dwc2/13540000.usb" \
		"$R/sys/devices/system/cpu/cpu1"
	echo "Kiln OS recovery (slot A)" > "$R/etc/ad5x-recovery"
	echo "Kiln OS recovery test" > "$R/etc/ad5x-release"
	for s in S85ad5x-auto S80ad5x-recovery-ui S70swupdate; do
		printf '#!/bin/sh\necho "%s $1" >> "$STUB_CALLS"\n' $s > "$R/etc/init.d/$s"
		chmod 755 "$R/etc/init.d/$s"
	done
	echo "console=ttyS0,115200n8 loglevel=8 init=/linuxrc root=/dev/mmcblk0p2 rootwait rootfstype=squashfs ro lpj=11935744" > "$R/proc/cmdline"
	printf '/dev/root / squashfs ro,relatime 0 0\n/dev/mmcblk0p7 /data ext4 rw,noatime 0 0\ntmpfs /run tmpfs rw 0 0\n' > "$R/proc/mounts"
	printf '8004a1b0 T kernel_restart_prepare\n8004a2c0 T kernel_restart\n' > "$R/proc/kallsyms"
	echo "8821cu 2000000 0 - Live 0x00000000" > "$R/proc/modules"
	: > "$R/sys/bus/platform/drivers/dwc2/unbind"
	echo 1 > "$R/sys/devices/system/cpu/cpu1/online"
	: > "$R/run/ad5x/ready"; : > "$R/run/ad5x/auto.done"
	i=1
	for p in kernel rootfs kernel2 rootfs2 ota usershare userdata; do
		d=$R/sys/class/block/mmcblk0p$i; mkdir -p "$d"
		printf 'DEVNAME=mmcblk0p%s\nPARTNAME=%s\n' $i $p > "$d/uevent"
		: > "$R/dev/mmcblk0p$i"
		i=$((i + 1))
	done
	cp "$F/kernel.uimg" "$R/dev/mmcblk0p1"; cp "$F/kernel.uimg" "$R/dev/mmcblk0p3"
	cp "$F/rootfs2" "$R/dev/mmcblk0p4"
	{ printf 'ota:kernel\n'; head -c 1048565 /dev/zero; } > "$R/dev/mmcblk0p5"
	cp "$F/chainload_uboot.ko" "$F/u-boot-kernel-slot.img" "$F/SHA256SUMS" "$D/"
	ota0=$(sha256sum < "$R/dev/mmcblk0p5")
	unset STUB_UID STUB_UNAME STUB_BUSY STUB_INSMOD_FAIL STUB_GO_REFUSE STUB_BOOTMAIN_FAIL
}
resum() { (cd "$D" && sha256sum chainload_uboot.ko u-boot-kernel-slot.img > SHA256SUMS); }
run() {	# ARGS: the script; sets out and rc
	out=$(PATH="$S:$TOOLS" AD5X_BENCH_ROOT=$R AD5X_LIB=$LIB AD5X_BENCH_NODETACH=1 \
		AD5X_CONSOLE=$T/console "$SH" "$SCRIPT" "$@" 2>&1); rc=$?
}
has() { printf '%s\n' "$out" | grep -q -e "$1"; }	# a regex
ota_same() { [ "$(sha256sum < "$R/dev/mmcblk0p5")" = "$ota0" ]; }
nothing() { ota_same && ! grep -q -e insmod -e ad5x-boot-main "$calls" 2>/dev/null && [ ! -e "$R/sys/module" ]; }
refused() {	# NAME TEXT [ARGS]: refused with TEXT (a regex), nothing done
	name=$1 want=$2; shift 2
	run "$@" "$D"
	check "$name" '[ $rc = 1 ] && has "$want" && nothing'
}
put_state() {	# SECTOR TEXT: U-Boot's text record in ota
	printf '%s' "$2" | dd of="$R/dev/mmcblk0p5" bs=512 seek="$1" conv=notrunc 2>/dev/null
}
STATE1=$(printf 'kiln-uboot-state 1\ntries 1\nkernel 66\nrelease 6.6.66-kiln\ncrc32 1a2b3c4d\n')

# ------------------------------------------------------------ dry run
echo "== dry run"
fresh; run "$D"
check "checks pass, exit 2, nothing done" '[ $rc = 2 ] && nothing && has "checks passed; nothing done"'
check "says every check" '[ $(printf "%s\n" "$out" | grep -c "^  ok ") = 18 ]'
check "U-Boot would start the recovery OS again" 'has "Expected: U-Boot proper starts the recovery OS again (flag .ota:kernel. stays on slot A)"'
check "the steps" 'has "insmod $D/chainload_uboot.ko image=$D/u-boot-kernel-slot.img krp=0x8004a1b0" && ! has "ad5x-boot-main --no-reboot: the boot flag"'
check "names what is remounted" 'has "read-write now, remounted read-only before the jump: /data$"'
check "logged in /data/ad5x/bench" 'grep -q "checks passed; nothing done" "$R/data/ad5x/bench/uboot-chainload.log"'
fresh; run --main "$D"
check "--main: exit 2, nothing done, the flag step listed" '[ $rc = 2 ] && nothing && has "2. ad5x-boot-main --no-reboot: the boot flag to ota:kernel2" && has "starts the main OS (flag now .ota:kernel., set to ota:kernel2 first)"'
check "--main: 6.6 expected" 'has "U-Boot should start the main OS on 6.6$"'
fresh; : > "$R/data/ad5x/kernel/mainline"; run --main "$D"
check "--main, mainline on: 7.3 expected" '[ $rc = 2 ] && has "main OS on 7.3 (mainline is on)"'
fresh; printf '6.6.66-kiln\nwhy\n' > "$R/data/ad5x/kernel/failed"; run --main "$D"
check "--main, S00's failed record: says the stock kernel may come" '[ $rc = 2 ] && has "maybe the stock kernel: S00 recorded 6.6.66-kiln as failed"'
fresh; printf 'ota:kernel2\n' | dd of="$R/dev/mmcblk0p5" conv=notrunc 2>/dev/null; ota0=$(sha256sum < "$R/dev/mmcblk0p5"); run "$D"
check "flag on slot B already: says the main OS" '[ $rc = 2 ] && has "the flag is on slot B: U-Boot will start the main OS"'
fresh; put_state 1153 "$(printf 'kiln-uboot-records 1\nfailed-own -\nfallbacks 1\nreason x\ncrc32 00000000\n')"; ota0=$(sha256sum < "$R/dev/mmcblk0p5"); run "$D"
check "U-Boot's records shown" '[ $rc = 2 ] && has "U-Boot.s records (ota 0x90200): failed-own -;fallbacks 1;reason x;"'
fresh; echo "console=ttyS0 root=/dev/mmcblk0p2 ad5x.uboot=1" > "$R/proc/cmdline"; run "$D"
check "a recovery OS started by U-Boot: noted, fine" '[ $rc = 2 ] && has "itself started by U-Boot"'
fresh; echo "console=ttyS0 root=PARTLABEL=rootfs" > "$R/proc/cmdline"; run "$D"
check "root=PARTLABEL=rootfs is slot A" '[ $rc = 2 ] && has "ok    slot A (root=PARTLABEL=rootfs)"'
fresh; rm "$R/run/ad5x/auto.done"; mkdir -p "$R/data/ad5x/recovery"; : > "$R/data/ad5x/recovery/noauto"; run "$D"
check "noauto instead of auto.done: fine" '[ $rc = 2 ]'
fresh; cp "$F/SHA256SUMS" "$D/S"; sed 's/  /  */' "$D/S" > "$D/SHA256SUMS"; run "$D"
check "SHA256SUMS in binary mode (*name): fine" '[ $rc = 2 ]'

# ------------------------------------------------------------ refusals
echo "== refusals (exit 1, nothing staged, flag untouched)"
fresh; export STUB_UID=1000; refused "not root" "FAIL  not root"
fresh; rm "$R/etc/ad5x-recovery"; refused "the main OS" "not the recovery OS"
fresh; export STUB_UNAME=6.6.66-kiln; refused "on our 6.6" "kernel 6.6.66-kiln, not Flashforge.s 5.10.186+"
fresh; export STUB_UNAME=7.3.3-kiln; refused "on our 7.3" "kernel 7.3.3-kiln, not Flashforge"
fresh; sed -i 's#root=/dev/mmcblk0p2#root=/dev/mmcblk0p4#' "$R/proc/cmdline"; refused "slot B" "not slot A (root=/dev/mmcblk0p4)"
fresh; echo "console=ttyS0" > "$R/proc/cmdline"; refused "no root= at all" "not slot A (root=?)"
fresh; : > "$R/proc/kallsyms"; refused "no kernel_restart_prepare" "no kernel_restart_prepare in /proc/kallsyms"
fresh; echo "chainload 16384 0 - Live 0x0" >> "$R/proc/modules"; refused "chainload.ko loaded" "a chainload module is loaded already"
fresh; echo "chainload_uboot 16384 0 - Live 0x0" >> "$R/proc/modules"; refused "chainload_uboot.ko loaded" "a chainload module is loaded already"
fresh; rm "$D/chainload_uboot.ko"; refused "no module" "no $D/chainload_uboot.ko"
fresh; rm "$D/u-boot-kernel-slot.img"; refused "no image" "no $D/u-boot-kernel-slot.img"
fresh; rm "$D/SHA256SUMS"; refused "no SHA256SUMS" "SHA256SUMS ($D/SHA256SUMS) has no single line for chainload_uboot.ko"
fresh; grep -v u-boot "$D/SHA256SUMS" > "$D/S"; mv "$D/S" "$D/SHA256SUMS"; refused "SHA256SUMS without the image" "has no single line for u-boot-kernel-slot.img"
fresh; cat "$D/SHA256SUMS" "$D/SHA256SUMS" > "$D/S"; mv "$D/S" "$D/SHA256SUMS"; refused "SHA256SUMS with two lines for a file" "has no single line for chainload_uboot.ko"
fresh; printf x >> "$D/u-boot-kernel-slot.img"; refused "image not as SHA256SUMS" "u-boot-kernel-slot.img: sha256 .*, SHA256SUMS says"
fresh; printf x >> "$D/chainload_uboot.ko"; refused "module not as SHA256SUMS" "chainload_uboot.ko: sha256 .*, SHA256SUMS says"
for v in badbody:"not a uImage with good header and data CRCs" kernel:"load 0x80f00000, entry 0x80f00000: not 0x80100000" \
	 entry:"load 0x80100000, entry 0x80100400" gzip:"os/arch/type/compression 05050201" \
	 emmc:"os/arch/type/compression 11050500" name:"name .Linux-6.6., not Kiln U-Boot" \
	 short:"size 351580 + 64 differs from the file" raw:"not a uImage with good header"; do
	fresh; cp "$F/img-${v%%:*}" "$D/u-boot-kernel-slot.img"; resum
	refused "image ${v%%:*}: refused" "${v#*:}"
done
fresh; cp "$F/ko-vermagic" "$D/chainload_uboot.ko"; resum; refused "module for another kernel" "vermagic is not .5.10.186+ SMP preempt mod_unload MIPS32_R5 32BIT."
fresh; cp "$F/ko-production" "$D/chainload_uboot.ko"; resum; refused "S00's chainload.ko instead of the bench build" "chainload_uboot.ko is not the bench build"
fresh; rm "$R/run/ad5x/ready"; refused "recovery still starting" "the recovery OS is still starting"
fresh; rm "$R/run/ad5x/auto.done"; refused "boot-time installs not done" "ad5x-recovery-auto hasn.t finished"
fresh; export STUB_BUSY=ad5x-swu-apply; refused "an install running" "running: ad5x-swu-apply"
fresh; export STUB_BUSY="ad5x-backup ad5x-restore"; refused "a backup and a restore running" "running: ad5x-restore ad5x-backup"
fresh; cp "$F/kernel-badhdr.uimg" "$R/dev/mmcblk0p3"; refused "--main: kernel2 broken" "kernel2 holds no good uImage" --main
fresh; : > "$R/dev/mmcblk0p4"; refused "--main: rootfs2 empty" "rootfs2 holds no squashfs" --main
fresh; mv "$S/ad5x-boot-main" "$S/off"; refused "--main: no ad5x-boot-main" "no ad5x-boot-main" --main
mv "$S/off" "$S/ad5x-boot-main"
fresh; put_state 1152 "$STATE1"; ota0=$(sha256sum < "$R/dev/mmcblk0p5"); refused "--main: U-Boot's state counts a start" "U-Boot.s state counts 1 unconfirmed main-OS start" --main
fresh; put_state 1152 "$STATE1"; ota0=$(sha256sum < "$R/dev/mmcblk0p5"); run "$D"
check "the same state without --main (recovery clears it): fine" '[ $rc = 2 ]'
fresh; put_state 1152 "$STATE1"; printf 'ota:kernel2\n' | dd of="$R/dev/mmcblk0p5" conv=notrunc 2>/dev/null; ota0=$(sha256sum < "$R/dev/mmcblk0p5")
refused "flag on slot B already and the state counts a start" "U-Boot.s state counts 1 unconfirmed main-OS start"
fresh; run --frob; check "unknown option" '[ $rc = 1 ] && has "unknown option --frob" && nothing'
fresh; run "$D" "$D"; check "two directories" '[ $rc = 1 ] && has "one directory only" && nothing'

# ------------------------------------------------------------ --yes
echo "== --yes"
fresh; run --yes "$D"
GO=$R/sys/module/chainload_uboot/parameters/go
jumped() {	# the reader may still be writing it
	n=0; while [ ! -s "$GO.value" ] && [ $n -lt 20 ]; do sleep 0.1; n=$((n + 1)); done
	[ "$(cat "$GO.value" 2>/dev/null)" = 1 ]
}
check "staged and jumped (1 written to go, not refused)" 'jumped && ! grep -q "jump refused" "$T/console"'
check "insmod as S00 does: image, krp from kallsyms" 'grep -qx "insmod $D/chainload_uboot.ko image=$D/u-boot-kernel-slot.img krp=0x8004a1b0 cmdline=kiln-bench-uboot" "$calls"'
check "the flag untouched (no --main)" 'ota_same && ! grep -q ad5x-boot-main "$calls"'
check "services stopped" 'grep -q "S80ad5x-recovery-ui stop" "$calls" && grep -q "S70swupdate stop" "$calls" && grep -q "S85ad5x-auto stop" "$calls"'
check "network down, its drivers out" 'grep -q "ip link set eth0 down" "$calls" && grep -q "ip link set wlan0 down" "$calls" && grep -q "rmmod 8821cu soc_mac_driver" "$calls"'
check "dwc2 unbound (the last of both)" '[ "$(cat "$R/sys/bus/platform/drivers/dwc2/unbind")" = 13540000.usb ]'
check "cpu1 offline" '[ "$(cat "$R/sys/devices/system/cpu/cpu1/online")" = 0 ]'
check "block-device file systems read-only before the jump (not tmpfs)" 'grep -q "mount -o remount,ro /data" "$calls" && ! grep -q "remount,ro /run" "$calls"'
check "order: insmod, services, network, remount, then sync" '[ "$(grep -n -e "^insmod" -e "S80ad5x-recovery-ui stop" -e "^ip link set eth0" -e "remount,ro /data" "$calls" | cut -d: -f1 | tr "\n" " ")" = "$(grep -n -e "^insmod" -e "S80ad5x-recovery-ui stop" -e "^ip link set eth0" -e "remount,ro /data" "$calls" | cut -d: -f1 | sort -n | tr "\n" " ")" ] && [ "$(grep -n . "$calls" | grep -m1 remount | cut -d: -f1)" -lt "$(grep -n "^sync" "$calls" | tail -n 1 | cut -d: -f1)" ]'
check "the console says it" 'grep -q "jumping to U-Boot proper" "$T/console"'
check "the log has the staging" 'grep -q "chainload: uImage header skipped" "$R/data/ad5x/bench/uboot-chainload.log"'
fresh; rmdir "$R/sys/bus/platform/drivers/dwc2/13540000.usb"; run --yes "$D"
check "dwc2: the OTG controller unbound too" 'jumped && [ "$(cat "$R/sys/bus/platform/drivers/dwc2/unbind")" = 13500000.otg ]'
fresh; run --yes --main "$D"
check "--main: flag set, then the jump" '[ "$(head -c 11 "$R/dev/mmcblk0p5")" = ota:kernel2 ] && jumped'
check "--main: staged first, then the flag" '[ "$(grep -e ^insmod -e ^ad5x-boot-main "$calls" | cut -d" " -f1 | tr "\n" " ")" = "insmod ad5x-boot-main " ] && grep -qx "ad5x-boot-main --no-reboot" "$calls"'
fresh; export STUB_INSMOD_FAIL=1; run --yes --main "$D"
check "insmod fails: exit 1, flag untouched, no jump" '[ $rc = 1 ] && has "insmod failed" && ota_same && ! grep -q ad5x-boot-main "$calls" && [ ! -e "$R/sys/module" ]'
fresh; export STUB_BOOTMAIN_FAIL=1; run --yes --main "$D"
check "ad5x-boot-main fails: module out again, no jump" '[ $rc = 1 ] && has "ad5x-boot-main exit 1" && grep -qx "rmmod chainload_uboot" "$calls" && ! jumped && ota_same'
if [ "$(id -u)" != 0 ]; then
	fresh; export STUB_GO_REFUSE=1; run --yes "$D"
	check "the module refuses the jump: said on the console, exit 1" '[ $rc = 1 ] && grep -q "jump refused" "$T/console" && grep -q "jump refused" "$R/run/ad5x-uboot-chainload.log"'
fi

# ------------------------------------------------------------ --records
echo "== --records"
fresh; run --records
check "empty ota: flag and empty sectors" '[ $rc = 0 ] && has "boot flag: .ota:kernel." && has "U-Boot environment (ota 0x80000): empty" && has "U-Boot state (ota 0x90000): empty" && has "U-Boot records (ota 0x90200): empty"'
fresh; put_state 1152 "$STATE1"
printf '\001\002\003\004\001bootcmd=ad5x_boot\000ad5x_delay=2\000wdt_os=30\000\000' | dd of="$R/dev/mmcblk0p5" bs=512 seek=1024 conv=notrunc 2>/dev/null
ota0=$(sha256sum < "$R/dev/mmcblk0p5"); run --records
check "state and environment shown" '[ $rc = 0 ] && has "^    tries 1$" && has "U-Boot environment (ota 0x80000): crc32 01020304, flags 01:" && has "^    wdt_os=30$" && has "environment (redundant) (ota 0x88000): empty"'
check "--records writes nothing" 'nothing && [ ! -e "$R/data/ad5x/bench" ]'
fresh; export STUB_UNAME=6.6.66-kiln; rm "$R/etc/ad5x-recovery"; run --records
check "--records on the main OS, our kernel: fine" '[ $rc = 0 ] && has "boot flag:"'

echo "test_bench_uboot_chainload: $pass passed, $fail failed"
[ $fail = 0 ]
