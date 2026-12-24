#!/usr/bin/env bash
#
# scripts/publish/select-pairs.sh: the folder of a run's pairs artifacts whose digest is the one the publish job gave. A
# prove job that runs again alone finds the artifacts of every attempt, and the folder is taken by its digest, never by its
# name or by its attempt. No rpm tooling is needed: the folders are plain files.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SEL="$HERE/scripts/publish/select-pairs.sh"
DIG="$HERE/scripts/publish/tree-digest.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
lines() { wc -l < "$1" | tr -d ' '; } # <file>: the number of lines in it
hits() { grep -c -- "$2" "$1" || true; } # <file> <fixed text>: the number of lines that hold it

# a run with two attempts' pairs and one folder that is not a pairs artifact
R="$WORK/run"
mkdir -p "$R/index-pairs-1/previous/a" "$R/index-pairs-2/previous/a" "$R/other"
printf 'first attempt\n' > "$R/index-pairs-1/previous/a/repomd.xml"
printf 'second attempt\n' > "$R/index-pairs-2/previous/a/repomd.xml"
printf 'not a pairs artifact\n' > "$R/other/repomd.xml"
D1="$("$DIG" "$R/index-pairs-1")"
D2="$("$DIG" "$R/index-pairs-2")"
ZERO="$(printf '0%.0s' $(seq 64))"

# --- the folder whose digest is given ----------------------------------------------------------------
out="$("$SEL" "$R" "$D2" 2> "$WORK/err")"; rc=$?
check "the folder of the newest attempt is selected by its digest" "$R/index-pairs-2" "$out"
check "and the selection exits 0" 0 "$rc"
check "a selection with one match prints nothing on stderr" 0 "$(lines "$WORK/err")"
out="$("$SEL" "$R" "$D1")"
check "the older attempt is selected by its digest, not the newest one" "$R/index-pairs-1" "$out"
"$SEL" "$R" "$("$DIG" "$R/other")" > /dev/null 2>&1
check "a folder that is not a pairs artifact is never a candidate" 1 "$?"

# --- identical attempts: the higher number is taken, one plain line says so ----------------------------
S="$WORK/same"
mkdir -p "$S/index-pairs-1/previous/a" "$S/index-pairs-2/previous/a"
printf 'the same pairs\n' > "$S/index-pairs-1/previous/a/repomd.xml"
printf 'the same pairs\n' > "$S/index-pairs-2/previous/a/repomd.xml"
DS="$("$DIG" "$S/index-pairs-1")"
out="$("$SEL" "$S" "$DS" 2> "$WORK/err")"; rc=$?
check "two identical attempts: the higher number is taken" "$S/index-pairs-2" "$out"
check "and the selection still exits 0" 0 "$rc"
check "the choice is one plain line on stderr" 1 "$(lines "$WORK/err")"
check "that line is not an error" 0 "$(hits "$WORK/err" '::error::')"

N="$WORK/nine"
mkdir -p "$N/index-pairs-9/previous/a" "$N/index-pairs-10/previous/a"
printf 'the same pairs\n' > "$N/index-pairs-9/previous/a/repomd.xml"
printf 'the same pairs\n' > "$N/index-pairs-10/previous/a/repomd.xml"
out="$("$SEL" "$N" "$DS" 2> /dev/null)"
check "attempts 9 and 10 with the same digest: 10 is taken, as a number and not as text" "$N/index-pairs-10" "$out"

Z="$WORK/suffix"
mkdir -p "$Z/index-pairs-9/previous/a" "$Z/index-pairs-zz/previous/a"
printf 'the same pairs\n' > "$Z/index-pairs-9/previous/a/repomd.xml"
printf 'other pairs\n' > "$Z/index-pairs-zz/previous/a/repomd.xml"
DZZ="$("$DIG" "$Z/index-pairs-zz")"
out="$("$SEL" "$Z" "$DS" 2> "$WORK/err")"; rc=$?
check "a suffix that is not digits is not a candidate: the digits one is taken" "$Z/index-pairs-9" "$out"
check "and no choice is reported, since there is one candidate" 0 "$(lines "$WORK/err")"
"$SEL" "$Z" "$DZZ" > /dev/null 2> "$WORK/err"
check "a non-numeric folder is refused even when its own digest is given" 1 "$?"
check "and the refusal lists only the digest of the numbered candidate" 1 "$(grep -cE "digests found: $DS\$" "$WORK/err")"

# --- none matches: refused, one error line listing the digests found, nothing else from the folders -----
"$SEL" "$R" "$ZERO" > "$WORK/out" 2> "$WORK/err"; rc=$?
check "a digest that no folder has is refused" 1 "$rc"
check "with one error line that names the selection" 1 "$(hits "$WORK/err" '^::error::select-pairs: no pairs of this run has the digest')"
check "the line lists the digests found, one for each folder" 1 "$(grep -cE "digests found: $D1 $D2\$|digests found: $D2 $D1\$" "$WORK/err")"
check "and the line holds nothing but digests from the folders" 0 "$(hits "$WORK/err" 'index-pairs')"
check "and prints no folder" 0 "$(lines "$WORK/out")"

# --- flat layout: the root is the one candidate ----------------------------------------------------------
F="$WORK/flat"
mkdir -p "$F/previous/a"
printf 'loose pairs\n' > "$F/previous/a/repomd.xml"
DF="$("$DIG" "$F")"
out="$("$SEL" "$F" "$DF" 2> "$WORK/err")"; rc=$?
check "a flat layout that matches is the root" "$(realpath "$F")" "$out"
check "and the flat root selection exits 0" 0 "$rc"
check "and prints nothing on stderr" 0 "$(lines "$WORK/err")"
"$SEL" "$F" "$ZERO" > /dev/null 2> "$WORK/err"
check "a flat layout that does not match is refused" 1 "$?"
check "with one error line that lists the digest found" 1 "$(hits "$WORK/err" "digests found: $DF")"

# --- empty root, missing root, a link, and two layouts at once are refused ------------------------------
mkdir -p "$WORK/empty"
"$SEL" "$WORK/empty" "$D1" > /dev/null 2> "$WORK/err"
check "an empty root is refused" 1 "$?"
check "with the line that says so" 1 "$(hits "$WORK/err" 'select-pairs: '"$WORK"'/empty is empty')"
"$SEL" "$WORK/missing" "$D1" > /dev/null 2> "$WORK/err"
check "a root that does not exist is refused" 1 "$?"
check "with the line that says so" 1 "$(hits "$WORK/err" 'is not a folder')"

L="$WORK/linked"
mkdir -p "$L" "$WORK/elsewhere"
printf 'elsewhere\n' > "$WORK/elsewhere/repomd.xml"
ln -s "$WORK/elsewhere" "$L/index-pairs-1"
"$SEL" "$L" "$("$DIG" "$WORK/elsewhere")" > /dev/null 2> "$WORK/err"
check "a candidate that is a symlink is refused, even when its target matches" 1 "$?"
check "with the line that says so" 1 "$(hits "$WORK/err" 'index-pairs-1 is a link')"

M="$WORK/mixed"
mkdir -p "$M/index-pairs-1/previous/a"
printf 'folder\n' > "$M/index-pairs-1/previous/a/repomd.xml"
printf 'loose\n' > "$M/loose.txt"
"$SEL" "$M" "$("$DIG" "$M/index-pairs-1")" > /dev/null 2> "$WORK/err"
check "a root with loose files and index-pairs folders is refused" 1 "$?"
check "with the line that names the two layouts" 1 "$(hits "$WORK/err" 'loose files and index-pairs folders')"

# --- the printed path is absolute and under the root -------------------------------------------------------
out="$("$SEL" "$R" "$D2" 2> /dev/null)"
check "the printed folder is absolute" 1 "$(case "$out" in /*) echo 1 ;; *) echo 0 ;; esac)"
check "and lies under the root" 1 "$(case "$out" in "$(realpath "$R")"/*) echo 1 ;; *) echo 0 ;; esac)"

# --- what is not a digest, or not a folder, is refused -------------------------------------------------
"$SEL" "$R" "not-a-digest" > /dev/null 2>&1; check "a digest that is not sha256 is refused" 1 "$?"
"$SEL" "$R" "$(printf '0%.0s' $(seq 63))" > /dev/null 2>&1; check "a digest of 63 hex digits is refused" 1 "$?"
"$SEL" "$R" "$(printf 'A%.0s' $(seq 64))" > /dev/null 2>&1; check "a digest in capitals is refused" 1 "$?"
"$SEL" "$R" "$D1" extra > /dev/null 2>&1; check "two arguments are a usage error" 2 "$?"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
