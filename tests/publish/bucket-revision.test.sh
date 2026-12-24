#!/usr/bin/env bash
#
# bucket-revision.sh is the reader of the revision of an index that sync-tree.sh, keep-index-pairs.sh and recover.sh share.
# It reads only the <revision> element: an index whose other entries have another shape still has its revision read, and
# an index without a usable revision gives nothing.
#
# Requires: nothing beyond coreutils.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/scripts/publish/bucket-revision.sh"

printf '<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000000</revision></repomd>\n' > "$WORK/bare.xml"
check "an index with a revision and no primary entry gives its revision" 1790000000 "$(revision_of "$WORK/bare.xml")"
printf '<repomd><revision>12345678</revision><data type="primary"/></repomd>\n' > "$WORK/short.xml"
check "a revision of eight digits is not a revision" "" "$(revision_of "$WORK/short.xml")"
printf '<repomd><data type="primary"/></repomd>\n' > "$WORK/none.xml"
check "an index with no revision gives nothing" "" "$(revision_of "$WORK/none.xml")"
check "a file that is not there gives nothing" "" "$(revision_of "$WORK/missing.xml")"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
