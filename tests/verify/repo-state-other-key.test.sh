#!/usr/bin/env bash
#
# scripts/verify/repo-state.py order with --other-key: the next state is signed with another key, so a package of the
# same version has other bytes; those are counted, once per package, and every other rule of order still refuses.
# Without the option the same case is refused and nothing is printed on the standard output.
# Requires: rpm, createrepo_c, gpg, python3 with cryptography.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/lib.sh"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/tree.sh"
RS="$HERE/scripts/verify/repo-state.py"
WORK="$(mktemp -d)"
trap 'fx_stop_agent; rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
rs() { python3 -I "$RS" "$@"; }

fx_init "$WORK"; fx_archive_key
mkdir -p "$WORK/in/p"; fx_rpm "$WORK/in/p" tiny 1.0.0 1.glyndor.any x86_64; fx_rpm "$WORK/in/p" other 2.0.0 1.glyndor.any x86_64
build() { # <name> <epoch> <root>: a tree of fc45 only
	fx_build_tree "$WORK/$1" "$2" "$3" > /dev/null 2>&1
}
state() { # <tree name> -> the two files `order` wants for fc45/x86_64
	local d="$WORK/$1/fc45/x86_64"; echo "$d/repodata/repomd.xml $d/$(rs primary "$d/repodata/repomd.xml")"
}
order() { # <served tree> <next tree> [retired file]
	# shellcheck disable=SC2046 # two words each
	rs order $(state "$1") $(state "$2") ${3:+"$3"}
}
order_rc() { order "$@" > "$WORK/order.out" 2>&1; echo $?; }
# --other-key: the same two states, with the option
ordero() { # <served tree> <next tree> [retired file]: order with --other-key
	# shellcheck disable=SC2046 # two words each
	rs order --other-key $(state "$1") $(state "$2") ${3:+"$3"}
}
ordero_rc() { ordero "$@" > "$WORK/order.out" 2>&1; echo $?; }

build old "$FX_T1" "$WORK/in"
build same "$FX_T2" "$WORK/in"
mkdir -p "$WORK/in2/p"; fx_rpm "$WORK/in2/p" tiny 1.0.1 1.glyndor.any x86_64; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in2/p/"
build newer "$FX_T2" "$WORK/in2"
mkdir -p "$WORK/in4/p"; fx_rpm "$WORK/in4/p" tiny 1.0.0 1.glyndor.any x86_64 vendor=Glyndor packager="Glyndor <noreply@glyndor.net>" provides=extra
fx_rpm "$WORK/in4/p" other 2.0.0 1.glyndor.any x86_64
build bytes "$FX_T2" "$WORK/in4"
mkdir -p "$WORK/in3/p"; cp "$WORK/in/p/tiny-1.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in3/p/"
build dropped "$FX_T2" "$WORK/in3"
printf '# retired on purpose\nother\n' > "$WORK/retired.txt"

check "the same version with other bytes is refused without the option, for one or more packages" 1 "$(order_rc old bytes)"
other_bytes="$(order old bytes 2>&1 | grep -c 'published again with other bytes')"
check "with --other-key the same version with other bytes is accepted" 0 "$(ordero_rc old bytes)"
check "and the count printed is the number of such packages" "same version with other bytes: $other_bytes" "$(ordero old bytes 2>/dev/null)"
check "the count is printed in one line" 1 "$(ordero old bytes 2>/dev/null | wc -l)"
check "and nothing is printed on the error output" 0 "$(ordero old bytes 2>&1 >/dev/null | wc -c)"
check "without the option nothing at all is printed on the standard output" 0 "$(order old bytes 2>/dev/null | wc -c)"
check "with --other-key and no package with other bytes, the count is 0" "same version with other bytes: 0" "$(ordero old same 2>/dev/null)"
check "with --other-key a newer version (its package has other bytes) counts 0 and is accepted" 0 "$(ordero_rc old newer)"
check "and the count printed for it is 0" "same version with other bytes: 0" "$(ordero old newer 2>/dev/null)"
check "with --other-key a version that goes back is still refused" 1 "$(build back2 1790000300 "$WORK/in"; ordero_rc newer back2)"
check "and says which package" 1 "$(grep -c 'tiny.x86_64 would go from' "$WORK/order.out")"
check "with --other-key a package dropped is still refused" 1 "$(ordero_rc old dropped)"
check "and named" 1 "$(grep -c 'other.x86_64 is served and would be dropped' "$WORK/order.out")"
check "with --other-key a package dropped and retired is accepted" 0 "$(ordero_rc old dropped "$WORK/retired.txt")"
check "with --other-key a revision that is not greater is still refused" 1 "$(ordero_rc old old)"
check "and says so" 1 "$(grep -c 'is not greater than the served' "$WORK/order.out")"
check "with --other-key an older revision is still refused" 1 "$(ordero_rc same old)"

# the same version written another way is the same version for rpm, and a package that is not the same bytes is counted once
mkdir -p "$WORK/in5/p"; fx_rpm "$WORK/in5/p" tiny 1.0.01 1.glyndor.any x86_64; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in5/p/"
mkdir -p "$WORK/in6/p"; fx_rpm "$WORK/in6/p" tiny 1.0.1 1.glyndor.any x86_64; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in6/p/"
build zero1 "$FX_T1" "$WORK/in5"; build zero2 "$FX_T2" "$WORK/in6"
check "1.0.01 served and 1.0.1 offered with other bytes is refused without the option" 1 "$(order_rc zero1 zero2)"
check "and counts 1 with --other-key" 0 "$(ordero_rc zero1 zero2)"
check "the count printed for it is 1" "same version with other bytes: 1" "$(ordero zero1 zero2 2>/dev/null)"

# two packages of the same version with other bytes count 2; with one of them identical, the count is 1
mkdir -p "$WORK/r_two_s/p" "$WORK/r_two_n/p" "$WORK/r_one_n/p"
fx_rpm "$WORK/r_two_s/p" tiny 1.0.0 1.glyndor.any x86_64; fx_rpm "$WORK/r_two_s/p" other 1.0.0 1.glyndor.any x86_64
fx_rpm "$WORK/r_two_n/p" tiny 1.0.0 1.glyndor.any x86_64 provides=extra; fx_rpm "$WORK/r_two_n/p" other 1.0.0 1.glyndor.any x86_64 provides=extra
fx_rpm "$WORK/r_one_n/p" tiny 1.0.0 1.glyndor.any x86_64 provides=extra; cp "$WORK/r_two_s/p/other-1.0.0-1.glyndor.any.x86_64.rpm" "$WORK/r_one_n/p/"
build two_s "$FX_T1" "$WORK/r_two_s"; build two_n "$FX_T2" "$WORK/r_two_n"; build one_n "$FX_T2" "$WORK/r_one_n"
check "two packages of the same version with other bytes count 2" "same version with other bytes: 2" "$(ordero two_s two_n 2>/dev/null)"
check "and are accepted with --other-key" 0 "$(ordero_rc two_s two_n)"
check "one package with other bytes and one identical count 1" "same version with other bytes: 1" "$(ordero two_s one_n 2>/dev/null)"
check "and that one is refused without the option" 1 "$(order_rc two_s one_n)"

# a fixed set of positional arguments: six is one too many, with or without the option, and the usage is printed
check "six positional arguments are a usage error, exit 2" 2 "$(rs order a b c d e f > /dev/null 2> "$WORK/usage.err"; echo $?)"
check "and print the usage" 1 "$(grep -c 'repo-state.py order \[--other-key\] <served-repomd>' "$WORK/usage.err")"
check "six positional arguments with --other-key are a usage error, exit 2" 2 "$(rs order --other-key a b c d e f > /dev/null 2> "$WORK/usage.err"; echo $?)"
check "and print the usage again" 1 "$(grep -c 'repo-state.py order \[--other-key\] <served-repomd>' "$WORK/usage.err")"
check "--other-key with too few arguments is a usage error" 2 "$(rs order --other-key "$WORK/none" > /dev/null 2>&1; echo $?)"
# shellcheck disable=SC2046 # two words each
check "an option that is not --other-key is refused" 2 "$(rs order --bogus $(state old) $(state same) > /dev/null 2>&1; echo $?)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
