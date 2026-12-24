#!/usr/bin/env bash
#
# Keep, in <out-dir>, the repomd.xml and repomd.xml.asc of every repository twice: the pair the bucket holds now
# (previous/) and the pair the tree carries (new/), with a manifest of their revisions and sha256 sums. A publication
# runs it before the upload, so that a publication that dies half way leaves behind what a recovery puts back.
#
# Usage: keep-index-pairs.sh <tree> <bucket> <out-dir>
#
# The bucket is only read: no object is written, moved or deleted. AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID and
# AWS_SECRET_ACCESS_KEY come from the environment, as in sync-tree.sh. A repository the bucket does not have yet
# (a first publication) has no previous/ directory and `-` in the manifest.
#
# Every kept previous pair is verified with the archive key the tree carries (glyndor-rpm-key.asc). A pair that does not
# verify is a half-written bucket, and it does not fail the publication: the publication is what heals it. The keep step
# records it as `unverified` and prints a warning, and recover.sh refuses to put anything back on that basis.
#
# The manifest is TAB-separated, one line per repository, seven columns:
#   <id> <arch> <previous revision> <previous sha256> <new revision> <new sha256> <previous state>
# where <previous state> is `verified` (the kept pair verifies with the archive key), `unverified` (it does not), or `-`
# (there is no previous pair: a first publication).
# Requires: aws (CLI v2), gpg, gpgv, jq, sha256sum.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/scripts/publish/bucket-revision.sh"
die() { echo "::error::keep-index-pairs: $*" >&2; exit 1; }
usage_die() { echo "::error::keep-index-pairs: $*" >&2; exit 2; }
if [ "$#" -ne 3 ]; then usage_die "usage: keep-index-pairs.sh <tree> <bucket> <out-dir>"; fi
TREE="$1"; BUCKET="$2"; OUT="$3"
[[ "$BUCKET" =~ ^[a-z0-9][a-z0-9-]*$ ]] || usage_die "the bucket name '$BUCKET' is not a bucket name"
[ -d "$TREE" ] || usage_die "$TREE is not a directory"
if [ -e "$OUT" ] && { [ ! -d "$OUT" ] || [ -n "$(ls -A "$OUT")" ]; }; then usage_die "$OUT must be an empty directory or not exist"; fi
[ -n "${AWS_ENDPOINT_URL:-}" ] || die "AWS_ENDPOINT_URL is empty; refusing to talk to the default endpoint"
if [ -n "${AWS_ENDPOINT_URL_S3:-}" ] || [ -n "${AWS_IGNORE_CONFIGURED_ENDPOINT_URLS:-}" ]; then die "a variable that redirects the endpoint is set"; fi
if [ -z "${AWS_ACCESS_KEY_ID:-}" ] || [ -z "${AWS_SECRET_ACCESS_KEY:-}" ]; then die "the bucket credentials are not set"; fi
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-auto}"
[ -f "$TREE/glyndor-rpm-key.asc" ] || die "$TREE has no archive key (glyndor-rpm-key.asc): the kept pairs cannot be checked"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
gpg --batch --no-default-keyring --keyring "$work/ring.kbx" --import "$TREE/glyndor-rpm-key.asc" > /dev/null 2>&1 \
	|| die "cannot read the archive key of $TREE"
sha() { sha256sum "$1" | cut -d' ' -f1; }
# revision_of (bucket-revision.sh) reads the index the same way for the bucket and for the tree: a missing revision refuses
revision() { # <repomd.xml> <repository>: its revision, or refuse
	local r
	r="$(revision_of "$1")"
	[ -n "$r" ] || die "$2: its repomd.xml has no revision I can read"
	printf '%s' "$r"
}

listing="$(find "$TREE" -type d -name repodata | sort)" || die "cannot read the tree $TREE"
[ -n "$listing" ] || die "$TREE has no repository"
mapfile -t REPOS <<< "$listing"
for i in "${!REPOS[@]}"; do
	rel="${REPOS[$i]#"$TREE"/}"; rel="${rel%/repodata}"
	[[ "$rel" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*/[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || die "$rel is not <id>/<arch>"
	REPOS[i]="$rel"
done

mkdir -p "$OUT"
: > "$OUT/manifest.tsv"
kept=0
for rel in "${REPOS[@]}"; do
	id="${rel%%/*}"; arch="${rel#*/}"
	new="$TREE/$rel/repodata"
	[ -f "$new/repomd.xml" ] && [ -f "$new/repomd.xml.asc" ] || die "$rel has no repomd.xml and signature in the tree"
	mkdir -p "$OUT/new/$rel"
	cp "$new/repomd.xml" "$new/repomd.xml.asc" "$OUT/new/$rel/"
	new_rev="$(revision "$new/repomd.xml" "$rel")"
	new_sha="$(sha "$new/repomd.xml")"

	prev_rev="-"; prev_sha="-"; prev_state="-"
	listed="$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$rel/repodata/repomd.xml" --output json)" \
		|| die "cannot list the bucket"
	if [ "$(jq -r --arg k "$rel/repodata/repomd.xml" '[(.Contents // [])[] | select(.Key == $k)] | length' <<< "$listed")" -eq 1 ]; then
		mkdir -p "$OUT/previous/$rel"
		aws s3 cp "s3://$BUCKET/$rel/repodata/repomd.xml" "$OUT/previous/$rel/repomd.xml" --only-show-errors --no-progress \
			|| die "cannot keep the previous $rel/repodata/repomd.xml"
		aws s3 cp "s3://$BUCKET/$rel/repodata/repomd.xml.asc" "$OUT/previous/$rel/repomd.xml.asc" --only-show-errors --no-progress \
			|| die "cannot keep the previous signature of $rel"
		prev_rev="$(revision "$OUT/previous/$rel/repomd.xml" "$rel (previous)")"
		prev_sha="$(sha "$OUT/previous/$rel/repomd.xml")"
		prev_state=verified
		if ! gpgv --keyring "$work/ring.kbx" "$OUT/previous/$rel/repomd.xml.asc" "$OUT/previous/$rel/repomd.xml" > /dev/null 2>&1; then
			prev_state=unverified
			echo "::warning::keep-index-pairs: $rel: the kept previous pair does not verify with the archive key; the bucket is half written there, and the publication goes on to heal it"
		fi
	fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$arch" "$prev_rev" "$prev_sha" "$new_rev" "$new_sha" "$prev_state" >> "$OUT/manifest.tsv"
	echo "kept $rel previous=$prev_rev new=$new_rev state=$prev_state"
	kept=$((kept + 1))
done
echo "kept $kept repository pair(s)"
