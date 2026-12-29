#!/usr/bin/env bash
#
# README.md tells a reader which packages the channel serves, and config/products.txt is the list of
# the products the channel may serve. A product the README does not name is one a reader cannot find,
# so every product of the list must appear in the README between code marks. Whether a product has a
# release yet is known only from the live repository, which this test does not read: it requires the
# name and nothing more, and the README says in words which products are not published yet. The test
# is run over a planted README that leaves out two products first.
#
# Requires: bash, grep, sed, cut, paste.
set -u

HERE="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0
fail=0

check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		echo "ok    $1"
		pass=$((pass + 1))
	else
		echo "FAIL  $1"
		echo "        expected: $2"
		echo "        actual:   $3"
		fail=$((fail + 1))
	fi
}

# The names of the products of the list at $1: the first field of every row that is not a comment.
products() { grep -vE '^[[:space:]]*(#|$)' "$1" | cut -f1; }

# The products of the list at $2 that the README at $1 does not name between code marks.
missing() {
	local name
	while read -r name; do
		grep -q -F "\`$name\`" "$1" || echo "$name"
	done < <(products "$2")
}

check "the README names every product of config/products.txt" "" \
	"$(missing "$HERE/README.md" "$HERE/config/products.txt" | paste -sd' ' -)"
check "the README says which products are not published yet" 1 \
	"$(grep -c 'not published yet' "$HERE/README.md")"

# A README that leaves out a product is caught: the planted one drops the name of epistle and epistle-panel.
# shellcheck disable=SC2016 # the backticks are the literal marks the README writes around a name
sed -e 's/`epistle`/`xxx`/g' -e 's/`epistle-panel`/`xxx`/g' "$HERE/README.md" > "$WORK/planted.md"
check "a README that leaves out two products is caught, and both are named" "epistle epistle-panel" \
	"$(missing "$WORK/planted.md" "$HERE/config/products.txt" | paste -sd' ' -)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
