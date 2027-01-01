#!/bin/sh
# Laptop test for ad5x-memory, Kiln OS's Extended memory switch
# (docs/memory.md, "Extended memory"). No printer, no root:
#   sh tools/test_ad5x_memory_cli.sh
# The real lib/memory.sh and lib/uboot.sh; slot.sh is a stand-in whose
# part() names a file for the ota partition. Covered: status on an X2600H
# in standard and extended memory and on an X2600E (hw_mem_mib, mem_kb,
# enabled, active, restart_needed, failed, bootloader_update_needed: an
# older Kiln U-Boot's line, no restart asked); "extended on" writes the
# switch 0644 under umask 077 and removes the failure record, "off"
# removes the switch; "on" refused on a 256 MiB board (exit 1, nothing
# written); Kiln's U-Boot's failed-mem: shown by status, taken out of its
# records by "on" (the other lines kept, a CRC-32 Python agrees with), a
# sector that doesn't parse left alone; usage errors exit 2; the images
# install it (/usr/sbin) and memory.sh (main and recovery).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
sys="$here/buildroot/package/flashforge-x2600"
cli="$sys/bin/ad5x-memory"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0
check() {	# name, expected, actual
	if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1: want [$2] got [$3]"; fi
}
has() {	# name, needle, text
	if printf '%s\n' "$3" | grep -q -e "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1: no [$2] in [$3]"; fi
}

L=$tmp/lib
mkdir -p "$L"
cp "$sys/lib/memory.sh" "$sys/lib/uboot.sh" "$L/"
cat > "$L/slot.sh" <<'EOF'
part() { [ "$1" = ota ] && echo "$TEST_OTA"; }
EOF
H_STD="console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p4 ad5x.kernel=own ad5x.ram=512 ad5x.memmode=standard"
H_EXT="console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 mem=256M@0x30000000 root=/dev/mmcblk0p4 ad5x.kernel=own ad5x.ram=512 ad5x.memmode=extended"
E_STD="console=ttyS0,115200n8 mem=252M@0x0 rtos_size=4M@0xfc00000 root=/dev/mmcblk0p4 ad5x.kernel=own ad5x.ram=256 ad5x.memmode=standard"
H_OLD="console=ttyS0,115200n8 mem=236M@0x0 rmem=16M@0xec00000 mem=256M@0x30000000 root=/dev/mmcblk0p4"
# an older Kiln U-Boot's line (before u-boot patch 0032), as on the owner's printer
H_OLDUB="earlycon console=ttyS0,115200n8 loglevel=8 mem=236M@0x0 rmem=16M@0xec00000 rtos_size=4M@0xfc00000 mem=256M@0x30000000 init=/linuxrc rootwait rootfstype=squashfs ro lpj=11935744 root=/dev/mmcblk0p4 ad5x.kernel=own panic=10 loglevel=5 ad5x.uboot=1 ad5x.wdt=30"
K=$tmp/data/ad5x/kernel
# board CMDLINE KB: a fresh printer (no /data/ad5x/kernel yet, empty ota)
board() {
	rm -rf "$tmp/data"; mkdir -p "$tmp/data"
	echo "$1" > "$tmp/cmdline"; printf 'MemTotal:       %s kB\n' "$2" > "$tmp/meminfo"
	head -c 1048576 /dev/zero > "$tmp/ota"
}
run() {	# ARGS...: out, rc
	rc=0
	out=$(TEST_OTA=$tmp/ota AD5X_LIB=$L AD5X_DATA=$tmp/data AD5X_CMDLINE=$tmp/cmdline \
		AD5X_MEMINFO=$tmp/meminfo TMPDIR=$tmp sh "$cli" "$@" 2>&1) || rc=$?
}
st() { run status; printf '%s\n' "$out" | tr '\n' ' ' | sed 's/ $//'; }

# U-Boot's records sectors (bootlogic.c's format), and a checker
python3 -I - "$tmp" <<'EOF'
import os, sys, zlib
d = sys.argv[1]
def sector(magic, lines, crc=None):
    t = ("%s\n" % magic + "".join(l + "\n" for l in lines)).encode()
    t += b"crc32 %08x\n" % (zlib.crc32(t) if crc is None else crc)
    return t + bytes(512 - len(t))
rec = ["failed-own -", "failed-mainline -", "failed-mem the printer didn't finish starting with it",
       "fallbacks 1", "reason extended memory start not confirmed: standard memory"]
open(os.path.join(d, "recmem.sec"), "wb").write(sector("kiln-uboot-records 1", rec))
open(os.path.join(d, "recmem-bad.sec"), "wb").write(sector("kiln-uboot-records 1", rec, crc=1))
open(os.path.join(d, "recnomem.sec"), "wb").write(sector("kiln-uboot-records 1", rec[:2] + rec[3:]))
EOF
put_rec() { dd if="$tmp/$1" of="$tmp/ota" bs=512 seek=1153 conv=notrunc 2>/dev/null; }
# the records sector as U-Boot would read it: "ok LINES..." with the CRC
# checked, "bad" otherwise
parse_rec() {
	python3 -I - "$tmp/ota" <<'EOF'
import sys, zlib
b = open(sys.argv[1], "rb").read()[1153 * 512:1154 * 512]
t = b.split(b"\0", 1)[0]
lines = t.decode().split("\n")
i = next(i for i, l in enumerate(lines) if l.startswith("crc32 "))
body = ("\n".join(lines[:i]) + "\n").encode()
ok = lines[0] == "kiln-uboot-records 1" and int(lines[i][6:], 16) == zlib.crc32(body) \
    and all(x == 0 for x in b[len(t):])
print(("ok " if ok else "bad ") + "|".join(lines[1:i]))
EOF
}

# ---- status
board "$H_STD" 240500
check "H standard, fresh: status" "hw_mem_mib=512 mem_kb=240500 enabled=0 active=standard restart_needed=0 failed= bootloader_update_needed=0" "$(st)"
s1=$(st); run
check "  no argument: status" "$s1" "$(printf '%s\n' "$out" | tr '\n' ' ' | sed 's/ $//')"
check "  exit 0" 0 "$rc"
board "$H_EXT" 486000
check "H extended running, switch off: restart needed" "hw_mem_mib=512 mem_kb=486000 enabled=0 active=extended restart_needed=1 failed= bootloader_update_needed=0" "$(st)"
mkdir -p "$K"; : > "$K/extended-memory"
check "H extended running, switch on" "hw_mem_mib=512 mem_kb=486000 enabled=1 active=extended restart_needed=0 failed= bootloader_update_needed=0" "$(st)"
board "$E_STD" 237000
mkdir -p "$K"; : > "$K/extended-memory"
check "E: a stale switch needs no restart" "hw_mem_mib=256 mem_kb=237000 enabled=1 active=standard restart_needed=0 failed= bootloader_update_needed=0" "$(st)"
board "$H_OLD" 470000
check "no tokens (an older boot loader), bank on: 512, extended" "hw_mem_mib=512 mem_kb=470000 enabled=0 active=extended restart_needed=1 failed= bootloader_update_needed=0" "$(st)"
# an older Kiln U-Boot (ad5x.uboot=1, no ad5x.memmode=): it can't choose
# the mode, so a restart changes nothing
board "$H_OLDUB" 486000
check "older U-Boot, switch off: boot loader update, no restart" "hw_mem_mib=512 mem_kb=486000 enabled=0 active=extended restart_needed=0 failed= bootloader_update_needed=1" "$(st)"
run extended on
check "older U-Boot: on written, a boot loader update needed for it" "0 done: extended memory on, takes effect after a boot loader update (this one can't choose the memory mode)" "$rc $out"
check "older U-Boot: the switch is there" yes "$([ -f "$K/extended-memory" ] && echo yes || echo no)"
check "older U-Boot, switch on: still no restart" "hw_mem_mib=512 mem_kb=486000 enabled=1 active=extended restart_needed=0 failed= bootloader_update_needed=1" "$(st)"
run extended off
check "older U-Boot: off written, the same note" "0 done: extended memory off, takes effect after a boot loader update (this one can't choose the memory mode)" "$rc $out"
check "older U-Boot: the switch gone" no "$([ -e "$K/extended-memory" ] && echo yes || echo no)"
board "$(echo "$H_OLDUB" | sed 's/ mem=256M@0x30000000//')" 221000
check "older U-Boot on 256 MiB: no boot loader update (no mode to choose)" "hw_mem_mib=256 mem_kb=221000 enabled=0 active=standard restart_needed=0 failed= bootloader_update_needed=0" "$(st)"
run extended on
check "older U-Boot on 256 MiB: on refused" "1 refused: this printer has 256 MiB" "$rc $out"

# ---- on / off
board "$H_STD" 240500
mkdir -p "$K"; echo "the printer didn't finish starting with it, 2026-11-17 10:00 UTC" > "$K/extended-memory-failed"
check "a failure record: shown" "failed=the printer didn't finish starting with it, 2026-11-17 10:00 UTC bootloader_update_needed=0" "$(st | sed 's/.*restart_needed=0 //')"
rc=0; out=$(umask 077; TEST_OTA=$tmp/ota AD5X_LIB=$L AD5X_DATA=$tmp/data AD5X_CMDLINE=$tmp/cmdline \
	AD5X_MEMINFO=$tmp/meminfo sh "$cli" extended on 2>&1) || rc=$?
check "on: exit 0" 0 "$rc"
check "on: says so" "done: extended memory on, takes effect at the next start" "$out"
check "on: the switch, 0644 under umask 077" "-rw-r--r--" "$(ls -l "$K/extended-memory" | cut -c1-10)"
check "on: the record gone" no "$([ -e "$K/extended-memory-failed" ] && echo yes || echo no)"
check "on: status, restart needed" "hw_mem_mib=512 mem_kb=240500 enabled=1 active=standard restart_needed=1 failed= bootloader_update_needed=0" "$(st)"
run extended on
check "on again: fine" "0 done: extended memory on, takes effect at the next start" "$rc $out"
run extended off
check "off: exit 0, says so" "0 done: extended memory off, takes effect at the next start" "$rc $out"
check "off: the switch gone" no "$([ -e "$K/extended-memory" ] && echo yes || echo no)"
run extended off
check "off again: fine" 0 "$rc"
board "$H_STD" 240500
run extended on
check "on, no /data/ad5x/kernel yet: made" yes "$([ -f "$K/extended-memory" ] && echo yes || echo no)"

board "$E_STD" 237000
run extended on
check "E: on refused, exit 1" "1 refused: this printer has 256 MiB" "$rc $out"
check "E: nothing written" no "$([ -e "$tmp/data/ad5x" ] && echo yes || echo no)"
board "$(echo "$H_OLD" | sed 's/ mem=256M@0x30000000//')" 221000
run extended on
check "no tokens, no bank, 221000 kB: refused" 1 "$rc"
run extended off
check "E: off allowed" 0 "$rc"

run extended
check "usage: extended without on|off: exit 2" "2 usage: ad5x-memory extended on|off" "$rc $out"
run bogus
check "usage: unknown command: exit 2" 2 "$rc"
has "usage: lists the commands" "ad5x-memory extended on|off" "$out"

# ---- Kiln's U-Boot's failed-mem
board "$H_STD" 240500; put_rec recmem.sec
check "U-Boot's failed-mem not copied yet: status shows it" "failed=the printer didn't finish starting with it bootloader_update_needed=0" "$(st | sed 's/.*restart_needed=0 //')"
run extended on
check "on: exit 0" "0 done: extended memory on, takes effect at the next start" "$rc $out"
check "on: failed-mem out of U-Boot's records, the rest kept, the CRC right" \
	"ok failed-own -|failed-mainline -|fallbacks 1|reason extended memory start not confirmed: standard memory" "$(parse_rec)"
check "on: status, nothing failed" "failed= bootloader_update_needed=0" "$(st | sed 's/.*restart_needed=1 //')"
cp "$tmp/ota" "$tmp/ota.before"; run extended on
check "on again: U-Boot's records not written again" same "$(cmp -s "$tmp/ota" "$tmp/ota.before" && echo same || echo changed)"
board "$H_STD" 240500; put_rec recnomem.sec; cp "$tmp/ota" "$tmp/ota.before"; run extended on
check "records without failed-mem: not written" "0 same" "$rc $(cmp -s "$tmp/ota" "$tmp/ota.before" && echo same || echo changed)"
board "$H_STD" 240500; put_rec recmem-bad.sec; cp "$tmp/ota" "$tmp/ota.before"; run extended on
check "records with a wrong CRC (empty for U-Boot): not written, status shows nothing" "0 same failed= bootloader_update_needed=0" \
	"$rc $(cmp -s "$tmp/ota" "$tmp/ota.before" && echo same || echo changed) $(st | sed 's/.*restart_needed=1 //')"
# a dd that fails writing that sector (works as root too, unlike chmod)
mkdir -p "$tmp/bin"; realdd=$(command -v dd)
printf '#!/bin/sh\ncase "$*" in *of=*seek=1153*) exit 1 ;; esac\nexec %s "$@"\n' "$realdd" > "$tmp/bin/dd"; chmod 755 "$tmp/bin/dd"
board "$H_STD" 240500; put_rec recmem.sec
rc=0; out=$(PATH="$tmp/bin:$PATH" TEST_OTA=$tmp/ota AD5X_LIB=$L AD5X_DATA=$tmp/data AD5X_CMDLINE=$tmp/cmdline \
	AD5X_MEMINFO=$tmp/meminfo TMPDIR=$tmp sh "$cli" extended on 2>&1) || rc=$?
has "U-Boot's records can't be written: refused" "^failed: Kiln's U-Boot's record of the failed start (ota 0x90200) not cleared" "$out"
check "  exit 1, no switch" "1 no" "$rc $([ -e "$K/extended-memory" ] && echo yes || echo no)"

# ---- where it is installed
mk="$sys/flashforge-x2600.mk"; rmk="$here/buildroot/package/flashforge-x2600-recovery/flashforge-x2600-recovery.mk"
check "main image: /usr/sbin/ad5x-memory" 1 "$(grep -c 'TARGET_DIR)/usr/sbin/ad5x-memory$' "$mk")"
check "main image: memory.sh" 1 "$(grep -c 'TARGET_DIR)/usr/lib/ad5x/memory.sh$' "$mk")"
check "recovery image: memory.sh (bl_variant)" 1 "$(grep -c 'TARGET_DIR)/usr/lib/ad5x/memory.sh$' "$rmk")"
check "recovery image: no ad5x-memory" 0 "$(grep -c 'ad5x-memory' "$rmk")"
check "starts with umask 022" "umask 022" \
	"$(awk 'NR > 1 && !/^[[:space:]]*#/ && !/^[[:space:]]*$/ { print; exit }' "$cli")"

echo "test_ad5x_memory_cli: $pass passed, $fail failed"
[ $fail = 0 ]
