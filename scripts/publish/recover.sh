#!/usr/bin/env bash
#
# Put back the index pairs a publication replaced, after that publication died half way and left the channel mixed,
# then read the public address back.
#
#   recover.sh --pairs <dir> --public-key <file> --bucket <name> --url <base> [--floor <file>]
#
# <dir> is the artifact `index-pairs` that publish.yml kept before it uploaded (keep-index-pairs.sh): previous/, new/ and
# manifest.tsv. Every repository is classified from what the bucket holds now: `previous` (the pair kept), `new` (the pair
# the dead run was publishing), `torn` (one file of each), `absent` (nothing there) or `foreign` (anything else). A torn
# repository is repaired: its previous pair goes back. A foreign or absent one refuses the whole recovery, as below.
# A channel that is wholly previous is left as it is, and one that is wholly new is refused: putting the previous indexes
# back would roll a coherent channel back.
# A repository the record of the floor file says is new, with no kept previous pair, was never published: it is skipped
# whatever the bucket holds for it, and the recovery goes on for the others. A channel of nothing but such repositories
# has nothing to recover and is refused. Any other repository in a state the recovery does not know (foreign or absent
# while the record says it was published or a kept pair exists) refuses the whole recovery, before a write.
# Every new pair the manifest names must verify with the archive key before any repository is classified from it: a new
# pair that does not verify, or whose signature is missing, refuses the whole recovery.
# The manifest and the record name the same repositories: one the record lists as new or published that the manifest does
# not name refuses the recovery, and so does one the manifest names that the record does not list.
# A repository the record says is new, whose artifact holds a previous pair, is recovered like the others: the record may
# lag the channel (the pull request that follows the first publication comes after it), so a warning names the record.
# Every line of the record is read with the rule the order check uses (scripts/verify/published-record.sh). When the
# revision of a pair equals the record's, its sha256 must be the record's; when the pair is at a higher revision, the
# record holds no sha256 for it and only the revision is compared; a lower revision is refused. An artifact that holds a
# link, a device or a pipe is refused before any pair is read.
# Otherwise the previous pair goes back for every repository that is not already previous, and only after each one
# is checked: it must not be below the floor of <floor> (config/published.txt by default),
# and it must verify with the archive key. The bucket is written only with repomd.xml and repomd.xml.asc, nothing is
# deleted, no signing key is needed, and the bytes read back must be the bytes written. Then the edge is purged and the
# index it serves is read back through the public address. A recovery does not put back an earlier one.
#
# AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY come from the environment, and so do CF_TOKEN and CF_ZONE
# for the purge.
#
# Three outcomes, and only these:
#   - pairs put back: the last line is `recovered: N, skipped: M`, exit 0, N is the number of pairs put back.
#   - nothing to put back, because the bucket already holds every previous pair (a recovery run twice ends here):
#     `the bucket holds the previous indexes whole; nothing is put back`, then `recovered: 0, skipped: M`, exit 0.
#   - nothing to recover, because every repository was never published and is skipped: `nothing to recover`, exit 1.
# Every other refusal exits 1; the refusals that come before the writes have written nothing, and a write that fails
# leaves the repositories restored before it restored. A usage error exits 2.
#
# Every kept previous pair of the manifest is verified with the key before any of this is said: a channel that holds a
# pair that does not verify is not whole, and the recovery refuses it, even when the bucket already holds every previous
# pair. A manifest line marked `unverified` (see keep-index-pairs.sh) is refused the same way.
# Requires: aws (CLI v2), gpg, gpgv, python3, sha256sum, curl, jq.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/scripts/publish/bucket-revision.sh"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/scripts/verify/published-record.sh"
refuse() { echo "::error::$*" >&2; exit 1; }
usage_die() { echo "::error::usage: recover.sh --pairs <dir> --public-key <file> --bucket <name> --url <base>" >&2; exit 2; }

pairs="" pub="" bucket="" url=""
floor="$HERE/config/published.txt"
while [ "$#" -gt 0 ]; do
	[ "$#" -ge 2 ] || { echo "::error::recover.sh: $1 needs a value" >&2; usage_die; }
	case "$1" in
		--pairs) pairs="$2" ;;
		--public-key) pub="$2" ;;
		--bucket) bucket="$2" ;;
		--url) url="$2" ;;
		--floor) floor="$2" ;;
		*) echo "::error::recover.sh: unknown option $1" >&2; usage_die ;;
	esac
	shift 2
done
if [ -z "$pairs" ] || [ -z "$pub" ] || [ -z "$bucket" ] || [ -z "$url" ]; then usage_die; fi
[[ "$bucket" =~ ^[a-z0-9][a-z0-9-]*$ ]] || refuse "the bucket name '$bucket' is not a bucket name; nothing is written"
if [ -z "${AWS_ENDPOINT_URL:-}" ] || [ -z "${AWS_ACCESS_KEY_ID:-}" ] || [ -z "${AWS_SECRET_ACCESS_KEY:-}" ]; then
	refuse "AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY must be set; nothing is written"
fi
if [ -n "${AWS_ENDPOINT_URL_S3:-}" ] || [ -n "${AWS_IGNORE_CONFIGURED_ENDPOINT_URLS:-}" ]; then
	refuse "a variable that redirects the endpoint is set; nothing is written"
fi
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-auto}"
[ -f "$pairs/manifest.tsv" ] || refuse "$pairs has no manifest.tsv; nothing is written"
[ -f "$pub" ] || refuse "$pub is not a file; nothing is written"
[ -f "$floor" ] || refuse "$floor is not a file; nothing is written"
# An artifact holds folders and regular files: a link, a device or a pipe in it is refused before any pair is read.
odd="$(find "$pairs" ! -type f ! -type d)"
[ -z "$odd" ] || refuse "$pairs holds something that is neither a file nor a folder, so it is not an artifact of a publication: $odd; nothing is written"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
s3() { aws s3 "$@" --only-show-errors --no-progress; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
same() { [ -f "$1" ] && [ -f "$2" ] && cmp -s "$1" "$2"; }
matches() { # <repomd.xml> <sha256> <revision>: the file is the one the manifest names
	[ -f "$1" ] && [ "$(sha "$1")" = "$2" ] && [ "$(revision_of "$1")" = "$3" ]
}
fetch_object() { # <key> <file>: the bytes the bucket holds under that key, or no file when it holds none
	mkdir -p "$(dirname "$2")"; rm -f "$2"
	s3 cp "s3://$bucket/$1" "$2" > /dev/null 2>&1 || rm -f "$2"
	return 0
}

# --- the kept pairs, as the manifest names them ------------------------------------------------------
RELS=(); PREV_REV=(); PREV_SHA=(); NEW_REV=(); NEW_SHA=()
mapfile -t LINES < "$pairs/manifest.tsv"
[ "${#LINES[@]}" -ge 1 ] || refuse "the manifest of $pairs names no repository; nothing is written"
for line in "${LINES[@]}"; do
	IFS=$'\t' read -r id arch pr ps nr ns pst extra <<< "$line"
	if [ -z "$id" ] || [ -z "$arch" ] || [ -z "$pr" ] || [ -z "$ps" ] || [ -z "$nr" ] || [ -z "$ns" ] || [ -z "$pst" ] || [ -n "$extra" ]; then
		refuse "a line of the manifest is not seven fields; nothing is written"
	fi
	[[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$arch" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || refuse "the manifest names '$id/$arch', not a repository; nothing is written"
	case "$pst" in
		verified) [ "$pr" != "-" ] || refuse "$id/$arch: the manifest says verified with no previous pair; nothing is written" ;;
		unverified) refuse "$id/$arch: the kept previous pair does not verify with the key of the repository, so it is not a signed index: the run to recover from kept a half-written state, and an earlier run's artifact is needed; nothing is written" ;;
		-) [ "$pr" = "-" ] || refuse "$id/$arch: the manifest names a previous pair with no state; nothing is written" ;;
		*) refuse "$id/$arch: the manifest gives the previous pair the state '$pst'; nothing is written" ;;
	esac
	RELS+=("$id/$arch"); PREV_REV+=("$pr"); PREV_SHA+=("$ps"); NEW_REV+=("$nr"); NEW_SHA+=("$ns")
done
for i in "${!RELS[@]}"; do
	rel="${RELS[i]}"
	matches "$pairs/new/$rel/repomd.xml" "${NEW_SHA[i]}" "${NEW_REV[i]}" \
		|| refuse "$rel: the new index in $pairs is not the one the manifest names; nothing is written"
	if [ "${PREV_REV[i]}" != "-" ]; then
		matches "$pairs/previous/$rel/repomd.xml" "${PREV_SHA[i]}" "${PREV_REV[i]}" && [ -f "$pairs/previous/$rel/repomd.xml.asc" ] \
			|| refuse "$rel: the previous index in $pairs is not the one the manifest names; nothing is written"
	fi
done

# --- every kept previous pair verifies with the key of the repository, before anything is said about the channel ----
# The key is the one the tree carries (--public-key), never one from the artifact. A kept pair that does not verify is a
# half-written state: a channel that holds one is not whole, whether or not anything would be written.
gpg --batch --no-default-keyring --keyring "$work/ring.kbx" --import "$pub" > /dev/null 2>&1 || refuse "cannot read $pub; nothing is written"
for i in "${!RELS[@]}"; do
	[ "${PREV_REV[i]}" != "-" ] || continue
	rel="${RELS[i]}"
	gpgv --keyring "$work/ring.kbx" "$pairs/previous/$rel/repomd.xml.asc" "$pairs/previous/$rel/repomd.xml" > /dev/null 2>&1 \
		|| refuse "$rel: the kept previous pair does not verify with the key of the repository, so it is not a signed index: the run to recover from kept a half-written state, and an earlier run's artifact is needed; nothing is written"
done

# The new pairs of the artifact are the ones the dead run was publishing: each must verify with the same key, or the
# artifact is not the publication's, and nothing is classified from it.
for i in "${!RELS[@]}"; do
	rel="${RELS[i]}"
	gpgv --keyring "$work/ring.kbx" "$pairs/new/$rel/repomd.xml.asc" "$pairs/new/$rel/repomd.xml" > /dev/null 2>&1 \
		|| refuse "$rel: the new index in the artifact is not signed by the archive key; nothing is written"
done

# --- the channel, as the bucket holds it now ----------------------------------------------------------
classify() { # <index in RELS>: previous, new, torn, absent or foreign, the bucket's pair against the two kept
	local rel="${RELS[$1]}" cx ca px pa nx na
	cx="$work/now/$rel/repomd.xml"; ca="$work/now/$rel/repomd.xml.asc"
	px="$pairs/previous/$rel/repomd.xml"; pa="$pairs/previous/$rel/repomd.xml.asc"
	nx="$pairs/new/$rel/repomd.xml"; na="$pairs/new/$rel/repomd.xml.asc"
	if [ ! -f "$cx" ] && [ ! -f "$ca" ]; then echo absent
	elif same "$cx" "$px" && same "$ca" "$pa"; then echo previous
	elif same "$cx" "$nx" && same "$ca" "$na"; then echo new
	elif same "$cx" "$px" && same "$ca" "$na"; then echo torn
	elif same "$cx" "$nx" && same "$ca" "$pa"; then echo torn
	else echo foreign
	fi
}
# Every line of the record is read with the rule the order check reads it with (published-record.sh): a line that is not
# `new`, or `published` with a revision and a sha256, refuses the recovery, the line named, before any field is compared.
while IFS= read -r rline; do
	read -r fid farch fstate frev fsha fextra <<< "$rline"
	[ -n "$fid" ] || continue
	record_line_ok "$fstate" "$frev" "$fsha" "$fextra" \
		|| refuse "$floor: the line for $fid/$farch is not 'new' or 'published <revision> <sha256>' (a revision of 9 to 11 digits and a sha256 of 64 lowercase hex): '$rline'; nothing is written"
done < <(grep -vE '^[[:space:]]*(#|$)' "$floor")
# What the record of the floor file says of each repository: `new` (never published) or `published`.
RECORD=()
for i in "${!RELS[@]}"; do
	rel="${RELS[i]}"
	id="${rel%%/*}"; arch="${rel#*/}"
	line="$(awk -v id="$id" -v arch="$arch" '$1 !~ /^#/ && NF >= 3 && $1 == id && $2 == arch { print; found = 1 } END { exit found ? 0 : 1 }' "$floor")" \
		|| refuse "$rel is not listed in $floor; nothing is written"
	read -r _ _ fstate _ _ <<< "$line"
	case "$fstate" in
		new | published) RECORD+=("$fstate") ;;
		*) refuse "$rel: $floor does not say new or published for it; nothing is written" ;;
	esac
done

# The record and the artifact name the same repositories: one the record lists that the manifest does not name refuses
# the recovery (one the manifest names and the record does not list is refused above).
mapfile -t LISTED < <(awk '$1 !~ /^#/ && NF >= 3 && ($3 == "new" || $3 == "published") { print $1 "/" $2 }' "$floor")
for rel in "${LISTED[@]}"; do
	found=0
	for r in "${RELS[@]}"; do [ "$r" = "$rel" ] && found=1; done
	[ "$found" = 1 ] || refuse "$rel is in $floor and not in the artifact; nothing is written"
done

STATE=()
for i in "${!RELS[@]}"; do
	rel="${RELS[i]}"
	fetch_object "$rel/repodata/repomd.xml" "$work/now/$rel/repomd.xml"
	fetch_object "$rel/repodata/repomd.xml.asc" "$work/now/$rel/repomd.xml.asc"
	st="$(classify "$i")"
	if [ "${PREV_REV[i]}" = "-" ]; then
		[ "${RECORD[i]}" = new ] || refuse "$rel has no kept previous pair, but the record says it was published; nothing is written"
	elif [ "$st" = foreign ] || [ "$st" = absent ]; then
		refuse "$rel in the bucket is neither the pair that was there before nor the one that was being published; another publication or somebody else changed it; nothing is written"
	elif [ "${RECORD[i]}" = new ]; then
		echo "::warning::$rel: $floor says it was never published, but the artifact holds a previous index for it: the record is behind the channel (the pull request that follows the first publication has not been merged)" >&2
	fi
	STATE+=("$st")
done

all_new=1
for st in "${STATE[@]}"; do [ "$st" = new ] || all_new=0; done
[ "$all_new" -eq 0 ] || refuse "the publication wrote every index; the channel is coherent and putting the previous ones back would roll it back; start a new publication instead"
# A repository the record says is new, with no kept previous pair, was never published: whatever the bucket holds for it,
# nothing is put back and nothing is deleted, and the others go on. The checks above refused every other such state.
restore=(); skipped=0
for i in "${!RELS[@]}"; do
	rel="${RELS[i]}"
	if [ "${PREV_REV[i]}" = "-" ]; then
		x=0; a=0
		[ -f "$work/now/$rel/repomd.xml" ] && x=1
		[ -f "$work/now/$rel/repomd.xml.asc" ] && a=1
		case "$x$a" in
			00) echo "skipped ${rel%%/*} ${rel#*/}: never published, nothing to put back" ;;
			11) if [ "${STATE[i]}" = new ]; then echo "skipped ${rel%%/*} ${rel#*/}: never published, nothing to put back"
				else echo "skipped ${rel%%/*} ${rel#*/}: never published and holds something else, left as it is"; fi ;;
			*) echo "skipped ${rel%%/*} ${rel#*/}: never published and half-written, left as it is" ;;
		esac
		skipped=$((skipped + 1))
	else
		case "${STATE[i]}" in
			previous) ;;
			*) restore+=("$i") ;;
		esac
	fi
done
if [ "${#restore[@]}" -eq 0 ]; then
	[ "$skipped" -lt "${#RELS[@]}" ] || refuse "nothing to recover: no repository of $pairs was published before, so there is nothing to put back; nothing is written"
	echo "the bucket holds the previous indexes whole; nothing is put back"
	echo "recovered: 0, skipped: $skipped"
	exit 0
fi

# --- before anything is written: a pair to go back to, not below the floor, and signed by the key ----
floor_check() { # <index in RELS>: the previous pair is not below the floor recorded in the file
	local rel="${RELS[$1]}" id arch line fstate frev fsha
	id="${rel%%/*}"; arch="${rel#*/}"
	line="$(awk -v id="$id" -v arch="$arch" '$1 !~ /^#/ && NF >= 3 && $1 == id && $2 == arch { print; found = 1 } END { exit found ? 0 : 1 }' "$floor")" \
		|| refuse "$rel is not listed in $floor; nothing is written"
	read -r _ _ fstate frev fsha <<< "$line"
	case "$fstate" in
		new) return 0 ;;
		published) ;;
		*) refuse "$rel: $floor does not say new or published for it; nothing is written" ;;
	esac
	[ "${PREV_REV[$1]}" -ge "$frev" ] || refuse "$rel: the previous index has revision ${PREV_REV[$1]} and $floor records $frev: an older signed repository was put back"
	if [ "${PREV_REV[$1]}" -eq "$frev" ] && [ "${PREV_SHA[$1]}" != "$fsha" ]; then
		refuse "$rel: the previous index is at the recorded revision $frev with a sha256 the floor does not record; nothing is written"
	fi
}
for i in "${restore[@]}"; do
	floor_check "$i"
done

# --- the writes, the signature first, then the read back ----------------------------------------------
for i in "${restore[@]}"; do
	rel="${RELS[i]}"
	s3 cp "$pairs/previous/$rel/repomd.xml.asc" "s3://$bucket/$rel/repodata/repomd.xml.asc" --cache-control "public, max-age=60" \
		|| refuse "cannot put the previous signature of $rel back"
	s3 cp "$pairs/previous/$rel/repomd.xml" "s3://$bucket/$rel/repodata/repomd.xml" --cache-control "public, max-age=60" \
		|| refuse "cannot put the previous index of $rel back"
done
for i in "${restore[@]}"; do
	rel="${RELS[i]}"
	fetch_object "$rel/repodata/repomd.xml" "$work/back/$rel/repomd.xml"
	fetch_object "$rel/repodata/repomd.xml.asc" "$work/back/$rel/repomd.xml.asc"
	if ! same "$work/back/$rel/repomd.xml" "$pairs/previous/$rel/repomd.xml" || ! same "$work/back/$rel/repomd.xml.asc" "$pairs/previous/$rel/repomd.xml.asc"; then
		refuse "$rel does not read back from the bucket as it was written"
	fi
	if ! gpgv --keyring "$work/ring.kbx" "$work/back/$rel/repomd.xml.asc" "$work/back/$rel/repomd.xml" > /dev/null 2>&1; then
		refuse "$rel does not read back from the bucket as it was written"
	fi
	mkdir -p "$work/restored/$rel/repodata"
	cp "$pairs/previous/$rel/repomd.xml" "$pairs/previous/$rel/repomd.xml.asc" "$work/restored/$rel/repodata/"
done
bash "$HERE/scripts/publish/purge-cache.sh" "$url" "$work/restored" 120
bash "$HERE/scripts/publish/readback-public.sh" "$url" "$work/restored" "$pub"
echo "recovered: ${#restore[@]}, skipped: $skipped"
