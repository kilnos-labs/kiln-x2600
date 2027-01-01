#!/bin/sh
# Stock's IFS step off when stock's board update is armed, and the ways
# back to stock refused while the IFS is set to Kiln's Klipper firmware
# (issue #124): lib/stock-ifs.sh itself, and ad5x-boot-recovery
# --return-stock (HelixScreen's Return to Flashforge firmware). The arm
# sites are covered by test_mcu.sh (ad5x-mcu), test_restore_stock.sh and
# test_return_stock.sh.
#
# usage: sh tools/test_stock_ifs.sh
set -u
cd "$(dirname "$0")/.." || exit 1
PKG=$PWD/buildroot/package/flashforge-x2600
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
check() {	# NAME CMD...
	n=$1; shift
	if "$@" >/dev/null 2>&1; then echo "  ok   $n"; pass=$((pass + 1))
	else echo "  FAIL $n"; fail=$((fail + 1)); fi
}

echo "== lib/stock-ifs.sh"
# shellcheck source=../buildroot/package/flashforge-x2600/lib/stock-ifs.sh
. "$PKG/lib/stock-ifs.sh"
C=$T/control/1.1.1
mkdir -p "$C"; echo tool > "$C/IFSCommand"; echo hex > "$C/ifs.hex"
out=$(stock_ifs_skip "$C"); rc=$?
check "IFSCommand renamed" sh -c "[ $rc = 0 ] && [ ! -e '$C/IFSCommand' ] && grep -qx tool '$C/IFSCommand.kiln-skip'"
check "  says so" sh -c "echo \"$out\" | grep -q \"stock's IFS step off (1.1.1/IFSCommand -> IFSCommand.kiln-skip)\""
check "  ifs.hex left as it is" grep -qx hex "$C/ifs.hex"
out=$(stock_ifs_skip "$C"); rc=$?
check "again: already off, 0" sh -c "[ $rc = 0 ] && echo \"$out\" | grep -q \"already off (1.1.1)\""
E=$T/control/1.0.0; mkdir -p "$E"
out=$(stock_ifs_skip "$E"); rc=$?
check "no IFSCommand at all: 0, nothing said" sh -c "[ $rc = 0 ] && [ -z \"$out\" ]"
# a control folder it can't write: stock writes the IFS as before
F=$T/control/1.2.0; mkdir -p "$F"; echo tool > "$F/IFSCommand"; chmod 555 "$F"
if [ "$(id -u)" != 0 ]; then
	out=$(stock_ifs_skip "$F" 2>/dev/null); rc=$?
	check "can't rename: 1, says stock writes the IFS" sh -c "[ $rc = 1 ] && [ -f '$F/IFSCommand' ] && echo \"$out\" | grep -q 'stock writes the IFS again'"
fi
chmod 755 "$F"
# The IFS set to Kiln's Klipper firmware: stock's step is its way back
# (Kiln's IFS build takes F37), so IFSCommand stays or comes back
mkdir -p "$T/kd/ad5x"; : > "$T/kd/ad5x/ifs-klipper.enable"
K=$T/control/2.0.0; mkdir -p "$K"; echo tool > "$K/IFSCommand"
out=$(stock_ifs_skip "$K" "$T/kd"); rc=$?
check "Klipper IFS: IFSCommand stays" sh -c "[ $rc = 0 ] && [ -f '$K/IFSCommand' ] && [ ! -e '$K/IFSCommand.kiln-skip' ]"
check "  says why" sh -c "echo \"$out\" | grep -q \"stock's IFS step left on (2.0.0): the IFS is set to Kiln's Klipper firmware\""
out=$(stock_ifs_skip "$C" "$T/kd"); rc=$?
check "Klipper IFS, step switched off before: put back" sh -c "[ $rc = 0 ] && grep -qx tool '$C/IFSCommand' && [ ! -e '$C/IFSCommand.kiln-skip' ]"
out=$(stock_ifs_skip "$E" "$T/kd"); rc=$?
check "Klipper IFS, no IFS tool at all: 0, nothing said" sh -c "[ $rc = 0 ] && [ -z \"$out\" ]"
mkdir -p "$T/data/ad5x"
check "no ifs-klipper.enable: Klipper IFS off" sh -c ". '$PKG/lib/stock-ifs.sh'; ! stock_ifs_klipper_on '$T/data'"
: > "$T/data/ad5x/ifs-klipper.enable"
check "ifs-klipper.enable: Klipper IFS on" sh -c ". '$PKG/lib/stock-ifs.sh'; stock_ifs_klipper_on '$T/data'"

echo "== ad5x-boot-recovery --return-stock"
# slot.sh: slot A in a recovery OS that can't be mounted here (the run
# stops at the slot check when it gets that far: past the IFS check)
mkdir -p "$T/lib"
cp "$PKG/lib/stock-ifs.sh" "$T/lib/"
cat > "$T/lib/slot.sh" <<'EOS'
SLOT=B
rootfs_of() { echo /dev/null; }
pid_alive() { return 1; }
read_flag() { echo ota:kernel2; }
start_done() { return 0; }
EOS
br() { AD5X_LIB=$T/lib AD5X_DATA=$T/data sh "$PKG/bin/ad5x-boot-recovery" "$@" 2>&1; }
out=$(br --no-reboot --return-stock); rc=$?
check "Klipper IFS: refused with the way back" sh -c "[ $rc = 1 ] && echo \"\$0\" | grep -q 'Settings > Devices > IFS firmware'" "$out"
check "  no request for the recovery OS" test ! -e "$T/data/ad5x/return-stock/request"
out=$(br --no-reboot); rc=$?
check "Klipper IFS, recovery OS only (no return): not refused for it" sh -c "! echo \"\$0\" | grep -q 'IFS firmware'" "$out"
rm -f "$T/data/ad5x/ifs-klipper.enable"
out=$(br --no-reboot --return-stock); rc=$?
check "Flashforge's IFS: past the IFS check" sh -c "! echo \"\$0\" | grep -q 'IFS firmware'" "$out"

echo "stock-ifs: $pass passed, $fail failed"
[ $fail = 0 ]
