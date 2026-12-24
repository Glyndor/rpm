#!/usr/bin/env bash
#
# Print the folder of a run's pairs whose digest is the one the publish job gave: the index pairs it kept and uploaded.
#
# Usage: select-pairs.sh <pairs-root> <digest>
#   <pairs-root>  the folder the artifacts of the run were downloaded into
#   <digest>      the sha256 tree-digest.sh gave the publish job for the pairs it kept
#
# The candidates are the folders directly under the root named index-pairs-<digits>, one per artifact of an attempt. A
# root with none of them is one candidate itself (a layout that extracts straight into the root). A root holding both
# layouts is refused. Each candidate is digested with tree-digest.sh, the same digest the publish job took. When several
# candidates have the digest, the one of the highest attempt is taken and one plain line says so; when none has it, the
# run is refused and the digests found are listed. The name of a folder carries the attempt that made it, and a re-run of
# the prove job alone finds the artifact of every attempt of the run, so the choice is by digest and never by name alone.
# The path printed is resolved and lies under the root, so a crafted name cannot point the proof elsewhere.
# Requires: sha256sum, realpath.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
die() { echo "::error::select-pairs: $*" >&2; exit 1; }
if [ "$#" -ne 2 ]; then echo "::error::select-pairs: usage: select-pairs.sh <pairs-root> <digest>" >&2; exit 2; fi
WANT="$2"
[[ "$WANT" =~ ^[0-9a-f]{64}$ ]] || die "the digest given is not a sha256 digest"
[ -d "$1" ] || die "$1 is not a folder"
ROOT="$(realpath -e -- "$1")"
[ -n "$(ls -A -- "$ROOT")" ] || die "$1 is empty"

# the entries of the root: the folders named as an attempt, the other folders, and everything else (loose)
folders=(); loose=0
while IFS= read -r -d '' entry; do
	name="${entry##*/}"
	if [[ "$name" =~ ^index-pairs-[0-9]{1,15}$ ]]; then
		[ ! -L "$entry" ] || die "$name is a link"
		if [ -d "$entry" ]; then folders+=("$name"); else loose=$((loose + 1)); fi
	elif [ -d "$entry" ] && [ ! -L "$entry" ]; then
		:
	else
		loose=$((loose + 1))
	fi
done < <(find "$ROOT" -mindepth 1 -maxdepth 1 -print0 | sort -z)

if [ "${#folders[@]}" -gt 0 ] && [ "$loose" -gt 0 ]; then
	die "$1 holds loose files and index-pairs folders at once: two layouts"
fi

# the candidates, as paths, and the digest of each
paths=(); digests=()
if [ "${#folders[@]}" -eq 0 ]; then
	paths=("$ROOT")
else
	for name in "${folders[@]}"; do
		real="$(realpath -e -- "$ROOT/$name")"
		case "$real" in "$ROOT"/*) ;; *) die "$name is not inside $1" ;; esac
		paths+=("$real")
	done
fi
for path in "${paths[@]}"; do
	got="$(bash "$HERE/scripts/publish/tree-digest.sh" "$path")" || die "cannot digest ${path##*/}"
	digests+=("$got")
done

# the candidates with the digest: none is a refusal listing the digests found; more than one takes the highest attempt
best=""; best_n=-2; matches=0
for i in "${!paths[@]}"; do
	[ "${digests[$i]}" = "$WANT" ] || continue
	matches=$((matches + 1))
	base="${paths[$i]##*/}"
	n=-1
	if [[ "$base" =~ ^index-pairs-([0-9]{1,15})$ ]]; then n=$((10#${BASH_REMATCH[1]})); fi
	if [ "$n" -gt "$best_n" ]; then best="${paths[$i]}"; best_n=$n; fi
done
if [ "$matches" -eq 0 ]; then die "no pairs of this run has the digest $WANT; digests found: ${digests[*]}"; fi
if [ "$matches" -gt 1 ]; then echo "select-pairs: $matches folders have the digest $WANT; taking ${best##*/}, the highest attempt" >&2; fi
printf '%s\n' "$best"
