#!/bin/bash
# Tests the recovery OS's ad5x-ff-decrypt (buildroot/package/flashforge-x2600-recovery/
# src): built for this machine against mbedTLS, as the recovery image links
# it, and compared with openssl on packages made the way Flashforge makes
# them (openssl des3 with the MD5 key derivation and a salt): every length
# around the DES block size and the read buffer, a wrong password, no
# "Salted__" header, a file cut short, an empty one. With the real 3.1.0
# package in firmware/stock-3.1.0 (laptop only, git-ignored; FF_STOCK_DIR=DIR
# elsewhere) it also checks
# the built-in password against the known decrypted tar. The password is
# never printed; the test checks it is kept in one place in the source.
#
# mbedTLS: MBEDTLS_DIR (a source tree with library/libmbedcrypto.a), else
# the system's, else built from Buildroot's download
# (buildroot/dl/mbedtls/mbedtls-*.tar.bz2). Without any: skipped (exit 0).
# FF_DECRYPT_OUT=FILE keeps the built binary (tools/test_return_stock.sh
# uses it as FF_DECRYPT_BIN).
#
# usage: tools/test_ff_decrypt.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
SRC=$REPO/buildroot/package/flashforge-x2600-recovery/src/ad5x-ff-decrypt.c
command -v openssl >/dev/null || { echo "test_ff_decrypt: needs openssl" >&2; exit 1; }
command -v cc >/dev/null || { echo "test_ff_decrypt: needs cc; skipped"; exit 0; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
check() {	# NAME CONDITION
	if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1))
	else echo "  FAIL $1"; fail=$((fail + 1)); fi
}

# ------------------------------------------------------------ build
BIN=$T/ad5x-ff-decrypt
CFLAGS="-Wall -Wextra -Werror -O2"
if [ -n "${MBEDTLS_DIR:-}" ]; then
	cc $CFLAGS -I"$MBEDTLS_DIR/include" -o "$BIN" "$SRC" "$MBEDTLS_DIR/library/libmbedcrypto.a" || exit 1
	echo "mbedTLS: $MBEDTLS_DIR"
elif echo '#include <mbedtls/des.h>' | cc -E - >/dev/null 2>&1 && cc $CFLAGS -o "$BIN" "$SRC" -lmbedcrypto 2>/dev/null; then
	echo "mbedTLS: the system's"
else
	tb=$(ls "$REPO"/buildroot/dl/mbedtls/mbedtls-*.tar.bz2 2>/dev/null | tail -n 1)
	[ -n "$tb" ] || { echo "test_ff_decrypt: no mbedTLS (MBEDTLS_DIR, the system's, buildroot/dl): skipped"; exit 0; }
	mkdir -p "$T/mbed" && tar -xjf "$tb" -C "$T/mbed" || exit 1
	M=$(ls -d "$T"/mbed/mbedtls-* | head -n 1)
	make -C "$M/library" -j"$(nproc 2>/dev/null || echo 2)" libmbedcrypto.a >/dev/null 2>&1 ||
		{ echo "test_ff_decrypt: building mbedTLS from $tb failed" >&2; exit 1; }
	cc $CFLAGS -I"$M/include" -o "$BIN" "$SRC" "$M/library/libmbedcrypto.a" || exit 1
	echo "mbedTLS: built from ${tb##*/}"
fi
check "builds without warnings" "[ -x '$BIN' ]"

# ------------------------------------------------------------ cases
echo "test-password-1" > "$T/pw"
echo "another-one" > "$T/pw2"
enc() { openssl des3 -md md5 -salt -pass "file:$2" -in "$1" -out "$3" 2>/dev/null; }
for n in 0 1 7 8 9 15 16 17 1000 65535 65536 65537 65544 200003; do
	head -c $n /dev/urandom > "$T/plain"
	enc "$T/plain" "$T/pw" "$T/enc"
	"$BIN" -p "$T/pw" < "$T/enc" > "$T/dec"; rc=$?
	check "$n bytes: the same as openssl decrypts" "[ $rc = 0 ] && cmp -s '$T/plain' '$T/dec'"
done
head -c 70000 /dev/urandom > "$T/plain"; enc "$T/plain" "$T/pw" "$T/enc"
"$BIN" -p "$T/pw2" < "$T/enc" > "$T/dec" 2>"$T/err"; rc=$?
check "wrong password: never the plain data (exit 3 when the padding shows it)" "! cmp -s '$T/plain' '$T/dec' && { [ $rc = 3 ] || [ $rc = 0 ]; }"
printf 'not a package at all, longer than sixteen bytes' > "$T/x"
"$BIN" -p "$T/pw" < "$T/x" > /dev/null 2>"$T/err"; rc=$?
check "no Salted__ header: exit 2" "[ $rc = 2 ] && grep -q 'not a Flashforge update package' '$T/err'"
"$BIN" -p "$T/pw" < /dev/null > /dev/null 2>&1; rc=$?
check "empty input: exit 2" "[ $rc = 2 ]"
head -c $(( $(wc -c < "$T/enc") - 3 )) "$T/enc" > "$T/cut"
"$BIN" -p "$T/pw" < "$T/cut" > /dev/null 2>"$T/err"; rc=$?
check "cut short (not whole blocks): exit 2" "[ $rc = 2 ] && grep -q 'whole DES blocks' '$T/err'"
head -c 16 "$T/enc" > "$T/hdr"
"$BIN" -p "$T/pw" < "$T/hdr" > /dev/null 2>&1; rc=$?
check "header only: exit 2" "[ $rc = 2 ]"
"$BIN" -p /nonexistent < "$T/enc" > /dev/null 2>&1; rc=$?
check "missing password file: exit 1" "[ $rc = 1 ]"
"$BIN" extra < "$T/enc" > /dev/null 2>&1; rc=$?
check "extra argument: exit 1" "[ $rc = 1 ]"
# A reader that stops early: no error message, no hang
head -c 300000 /dev/urandom > "$T/plain"; enc "$T/plain" "$T/pw" "$T/enc"
out=$( { "$BIN" -p "$T/pw" < "$T/enc" | head -c 10 > /dev/null; } 2>&1 )
check "reader stops early: quiet" "[ -z \"\$out\" ]"
# The built-in password: one definition in the source, used without -p
check "the password is defined once (FF_PASSWORD)" "[ \$(grep -c '^static const char FF_PASSWORD\\[\\] = \"' '$SRC') = 1 ] && [ \$(grep -c 'FF_PASSWORD' '$SRC') = 3 ]"
PKG=$(ls "${FF_STOCK_DIR:-$REPO/firmware/stock-3.1.0}"/AD5X-3.1.0-*.tgz 2>/dev/null | head -n 1)
REF=${PKG%/*}/decrypted.tar
if [ -n "$PKG" ] && [ -f "$REF" ]; then
	h=$("$BIN" < "$PKG" | sha256sum | cut -d' ' -f1)
	check "Flashforge's 3.1.0 package with the built-in password: its known tar" "[ '$h' = \$(sha256sum < '$REF' | cut -d' ' -f1) ]"
else
	echo "  skip the real 3.1.0 package (firmware/stock-3.1.0 not here)"
fi
[ -n "${FF_DECRYPT_OUT:-}" ] && cp "$BIN" "$FF_DECRYPT_OUT"
echo "ff-decrypt: $pass passed, $fail failed"
[ "$fail" = 0 ]
