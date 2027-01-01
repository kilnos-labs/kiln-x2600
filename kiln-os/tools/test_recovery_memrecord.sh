#!/bin/sh
# The recovery OS's rc_uboot_fresh ("Boot main OS", an install) zeroes
# U-Boot's records: a failed-mem record must be kept in
# /data/ad5x/kernel/extended-memory-failed first, so the next main OS
# start stays in standard memory (Extended memory mode). Not when the main
# OS recorded that start as failed in userspace (kernel/userspace-failed,
# S99ad5x-booted): the memory isn't blamed, the record goes with the
# sectors, and the fallback's history line names that failed check.
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/memrec.XXXXXX"); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
check() { if eval "$2"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "  FAIL $1"; fi; }
setup() {	# RECORDS-TEXT
	rm -rf "$T/data" "$T/ota"; mkdir -p "$T/data/ad5x/kernel"
	dd if=/dev/zero of="$T/ota" bs=512 count=1200 2>/dev/null
	printf '%b' "$1" | dd of="$T/ota" bs=512 seek=1153 conv=notrunc 2>/dev/null
}
run() {
	out=$(cd "$here" && T="$T" sh -c '
		. buildroot/package/flashforge-x2600-recovery/lib/recovery.sh 2>/dev/null
		rc_uboot() { return 0; }; rc_part() { echo "$T/ota"; }; rc_drop_caches() { :; }
		AD5X_DATA=$T/data; rc_uboot_fresh test' 2>&1); rc=$?
}
K=$T/data/ad5x/kernel
setup 'kiln-uboot-records 1\nreason x\nfailed-mem 6.6 6.6.66-kiln did not finish starting with extended memory\n'; run
check "failed-mem kept in extended-memory-failed" "[ \$rc = 0 ] && grep -q '^6.6 6.6.66-kiln did not finish starting with extended memory, ' '$K/extended-memory-failed'"
check "history line" "grep -q 'failed-mem (6.6 6.6.66-kiln.*) kept in extended-memory-failed (test)' '$K/history'"
check "records zeroed" "[ -z \"\$(dd if='$T/ota' bs=512 skip=1152 count=2 2>/dev/null | od -An -v -t x1 | tr -d ' 0\\n')\" ]"
setup 'kiln-uboot-records 1\nfailed-mem new reason\n'; echo "old reason, 2026-01-01 00:00" > "$K/extended-memory-failed"; run
check "an existing record is kept as it is" "[ \"\$(cat '$K/extended-memory-failed')\" = 'old reason, 2026-01-01 00:00' ]"
setup 'kiln-uboot-records 1\nfailed-mem -\n'; run
check "failed-mem - writes nothing" "[ ! -e '$K/extended-memory-failed' ]"
setup ''; run
check "no records: nothing written" "[ \$rc = 0 ] && [ ! -e '$K/extended-memory-failed' ]"
# the main OS recorded that start as failed in userspace (S99ad5x-booted,
# kernel/userspace-failed: U-Boot's state of it, "6.6 RELEASE ext TRIES")
FM='failed-mem 6.6 6.6.66-kiln did not finish starting with extended memory'
setup "kiln-uboot-records 1\nreason r1\n$FM\n"
echo "6.6 6.6.66-kiln ext 1|-|floor|user root is not found|date unknown" > "$K/userspace-failed"; run
check "failed in userspace: failed-mem not kept, the memory not blamed" "[ \$rc = 0 ] && [ ! -e '$K/extended-memory-failed' ]"
check "  history says so" "grep -q 'failed-mem (6.6 6.6.66-kiln.*) not kept: that start failed in userspace (floor: user root is not found)' '$K/history'"
check "  the fallback line names the main OS's last failed check" "grep -q \"U-Boot's last fallback was: r1 (the main OS's floor check: user root is not found); records cleared\" '$K/history'"
check "  the record gone with U-Boot's sectors" "[ ! -e '$K/userspace-failed' ]"
setup "kiln-uboot-records 1\n$FM\n"
echo "7.3 7.3.3-kiln ext 1|-|floor|x|date unknown" > "$K/userspace-failed"; run
check "a record of another kernel: kept (blamed)" "[ -e '$K/extended-memory-failed' ]"
setup "kiln-uboot-records 1\n$FM\n"
echo "6.6 6.6.66-kiln std 1|-|floor|x|date unknown" > "$K/userspace-failed"; run
check "a record of a standard start: kept (blamed)" "[ -e '$K/extended-memory-failed' ]"
setup "kiln-uboot-records 1\nreason r2\n$FM\n"; run
check "no record (a power cycle): kept, as before; the fallback line as before" "[ -e '$K/extended-memory-failed' ] && grep -q \"fallback was: r2; records cleared\" '$K/history'"
echo "recovery-memrecord: $pass passed, $fail failed"
[ "$fail" = 0 ]
