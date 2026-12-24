#!/usr/bin/env bash
#
# keep-index-pairs.sh keeps, before a publication uploads anything, the index pairs the bucket holds (previous/)
# and the pairs the tree carries (new/), with a manifest of their revisions and sha256 sums. It only reads the bucket.
#
# The bucket is a folder (tests/fixtures/rpm/fake-aws.sh), and the trees are signed with a throwaway key, as in
# sync-tree-keeps.test.sh.
# Requires: gpg, sha256sum.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$HERE/scripts/publish/keep-index-pairs.sh"
WORK="$(mktemp -d)"
export GNUPGHOME="$WORK/gnupg"
trap 'gpgconf --kill gpg-agent > /dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
for tool in gpg sha256sum; do
	command -v "$tool" > /dev/null 2>&1 || { echo "FAIL  $tool is needed by this suite and was not found"; exit 1; }
done
digest() { sha256sum "$1" | cut -d' ' -f1; }

mkdir -m 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'Glyndor test <test@example.invalid>' ed25519 sign 1d > /dev/null 2>&1 \
	|| { echo "FAIL  cannot make the throwaway key"; exit 1; }
tree() { # <folder> <revision> <version> <repository>...: a signed tree, one package of that version in each repository
	local folder="$1" rev="$2" ver="$3" repo dir hex
	shift 3
	mkdir -p "$folder"
	gpg --batch --armor --export > "$folder/glyndor-rpm-key.asc"
	for repo in "$@"; do
		dir="$folder/$repo/repodata"
		mkdir -p "$folder/$repo/Packages" "$dir"
		printf 'package %s\n' "$ver" > "$folder/$repo/Packages/podup-$ver.rpm"
		hex="$(printf '%s' "$ver" | sha256sum | cut -d' ' -f1)"
		printf 'primary %s\n' "$ver" > "$dir/$hex-primary.xml.gz"
		printf '<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>%s</revision><data type="primary"><checksum type="sha256">%s</checksum><location href="repodata/%s-primary.xml.gz"/></data></repomd>\n' \
			"$rev" "$(digest "$dir/$hex-primary.xml.gz")" "$hex" > "$dir/repomd.xml"
		gpg --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign --output "$dir/repomd.xml.asc" "$dir/repomd.xml"
	done
}
# the bucket is a folder: an object's bytes sit under $FAKE_S3/<bucket>/o/<key>
publish_pair() { # <tree> <repository>: put the signed pair of that repository in the bucket, as a publication did
	mkdir -p "$FAKE_S3/b/o/$2/repodata"
	cp "$1/$2/repodata/repomd.xml" "$1/$2/repodata/repomd.xml.asc" "$FAKE_S3/b/o/$2/repodata/"
}
mkdir -p "$WORK/bin"
cp "$HERE/tests/fixtures/rpm/fake-aws.sh" "$WORK/bin/aws"; chmod +x "$WORK/bin/aws"
export PATH="$WORK/bin:$PATH" FAKE_S3="$WORK/s3"
export AWS_ENDPOINT_URL="https://example.invalid" AWS_ACCESS_KEY_ID=k AWS_SECRET_ACCESS_KEY=s
tree "$WORK/t1" 1790000000 1.2.3 fc45/x86_64 el9/x86_64
tree "$WORK/t2" 1790000300 1.2.4 fc45/x86_64 el9/x86_64
run() { # <args>: the status of the script; its output is in $WORK/out
	"$SCRIPT" "$@" > "$WORK/out" 2>&1
	echo $?
}
said() { grep -c -- "$1" "$WORK/out"; }
line() { # <repository> <previous revision or -> <previous pair directory or -> <new pair directory>: its manifest line, a kept pair signed
	local prev="-" new state="-"
	[ "$3" = "-" ] || { prev="$(digest "$3/repodata/repomd.xml")"; state=verified; }
	new="$(digest "$4/repodata/repomd.xml")"
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${1%/*}" "${1#*/}" "$2" "$prev" 1790000300 "$new" "$state"
}

# --- 1: both pairs are kept, the bucket's and the tree's -----------------------------------------------
rm -rf "$FAKE_S3"; mkdir -p "$FAKE_S3"
publish_pair "$WORK/t1" fc45/x86_64; publish_pair "$WORK/t1" el9/x86_64
export FAKE_S3_LOG="$WORK/log1"; : > "$FAKE_S3_LOG"
run "$WORK/t2" b "$WORK/o1" > /dev/null
exp1="$(line el9/x86_64 1790000000 "$WORK/t1/el9/x86_64" "$WORK/t2/el9/x86_64"; line fc45/x86_64 1790000000 "$WORK/t1/fc45/x86_64" "$WORK/t2/fc45/x86_64")"
check "1: the manifest names the revision and the sha256 of both pairs" "$exp1" "$(cat "$WORK/o1/manifest.tsv")"

# --- 2: a repository the bucket does not have: no previous/ directory, dashes in the manifest ------------
rm -rf "$FAKE_S3"; mkdir -p "$FAKE_S3"
publish_pair "$WORK/t1" fc45/x86_64
export FAKE_S3_LOG="$WORK/log2"; : > "$FAKE_S3_LOG"
run "$WORK/t2" b "$WORK/o2" > /dev/null
exp2="$(line el9/x86_64 - - "$WORK/t2/el9/x86_64"; line fc45/x86_64 1790000000 "$WORK/t1/fc45/x86_64" "$WORK/t2/fc45/x86_64")"
check "2: a first publication has dashes and no previous directory" "$exp2"$'\n'"none" \
	"$(cat "$WORK/o2/manifest.tsv"; [ -d "$WORK/o2/previous/el9" ] && echo dir || echo none)"

# --- 3: the bucket is only read: every call that copies to it is absent from the log -------------------
check "3: the bucket is read (four downloads) and never written (no copy to s3://)" "4 0" \
	"$(grep -c '^s3 cp s3://' "$WORK/log1" || true) $(grep -cE '^s3 cp [^ ]+ s3://' "$WORK/log1" || true)"

# --- 4: a bucket name that is not a bucket name is refused --------------------------------------------
check "4: a bucket name that is not one is refused (exit 2)" 2 "$(run "$WORK/t2" Bad_Bucket "$WORK/o4")"

# --- 5: an out-dir that is not empty is refused -------------------------------------------------------
mkdir -p "$WORK/o5"; : > "$WORK/o5/stray"
check "5: an out-dir that is not empty is refused (exit 2)" 2 "$(run "$WORK/t2" b "$WORK/o5")"

# --- 6: a missing AWS_ENDPOINT_URL is refused ---------------------------------------------------------
check "6: a missing AWS_ENDPOINT_URL is refused (exit 1)" 1 "$(unset AWS_ENDPOINT_URL; run "$WORK/t2" b "$WORK/o6")"

# --- 7: a tree with no repository is refused ----------------------------------------------------------
mkdir -p "$WORK/empty"; : > "$WORK/empty/glyndor-rpm-key.asc"
check "7: a tree with no repository is refused (exit 1)" 1 "$(run "$WORK/empty" b "$WORK/o7")"

# --- 8: an option that is not known is refused --------------------------------------------------------
check "8: an option that is not known is refused (exit 2)" 2 "$(run --keep-all "$WORK/t2" b "$WORK/o8")"

# 15: a bucket index whose primary entry has another shape, but a readable revision, is kept, not refused
rm -rf "$FAKE_S3"; mkdir -p "$FAKE_S3"
publish_pair "$WORK/t1" fc45/x86_64
printf '<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000000</revision></repomd>\n' > "$FAKE_S3/b/o/fc45/x86_64/repodata/repomd.xml"
kept15="$(run "$WORK/t2" b "$WORK/o15")"
exp15="$(line el9/x86_64 - - "$WORK/t2/el9/x86_64"; printf 'fc45\tx86_64\t1790000000\t%s\t1790000300\t%s\tunverified\n' "$(digest "$FAKE_S3/b/o/fc45/x86_64/repodata/repomd.xml")" "$(digest "$WORK/t2/fc45/x86_64/repodata/repomd.xml")")"
check "15: a bucket index with a readable revision and another primary entry is kept" "0 $exp15" "$kept15 $(cat "$WORK/o15/manifest.tsv")"

# 16: a repository directory that cannot be read stops the keep step before any manifest is written
rm -rf "$WORK/t16"; mkdir -p "$WORK/t16"; cp -R "$WORK/t2/." "$WORK/t16/"
mkdir -p "$WORK/t16/locked/x/repodata"; chmod 000 "$WORK/t16/locked"
check "16: an unreadable part of the tree is refused, and no manifest is written" "1 1 0" \
	"$(run "$WORK/t16" b "$WORK/o16") $(said 'cannot read the tree') $([ -e "$WORK/o16" ] && echo 1 || echo 0)"
chmod 755 "$WORK/t16/locked"

# 17: a repository whose id is not a repository name, a leading dot, is refused, and no manifest is written
rm -rf "$WORK/t17"; mkdir -p "$WORK/t17"; cp -R "$WORK/t2/." "$WORK/t17/"
mv "$WORK/t17/fc45" "$WORK/t17/.fc45"
check "17: an id with a leading dot is refused, and no manifest is written" "1 0" \
	"$(run "$WORK/t17" b "$WORK/o17") $([ -e "$WORK/o17" ] && echo 1 || echo 0)"

# 18: a bucket that is torn for a repository is kept as it is: the publication goes on, the kept pair is marked
# unverified in the manifest, and a warning says so
rm -rf "$FAKE_S3"; mkdir -p "$FAKE_S3"
publish_pair "$WORK/t1" fc45/x86_64
cp "$WORK/t2/fc45/x86_64/repodata/repomd.xml.asc" "$FAKE_S3/b/o/fc45/x86_64/repodata/repomd.xml.asc"
torn18="$(run "$WORK/t2" b "$WORK/o18")"
check "18: a torn bucket is kept, the publication goes on, the kept pair is marked unverified, and a warning is printed" "0 1 unverified" \
	"$torn18 $(grep -c '^::warning::keep-index-pairs: fc45/x86_64' "$WORK/out") $(awk -F'\t' '$1 == "fc45" { print $7 }' "$WORK/o18/manifest.tsv")"

# 19: a tree without the archive key cannot have its kept pairs checked, so the keep step refuses
rm -rf "$WORK/t19"; cp -R "$WORK/t2" "$WORK/t19"; rm -f "$WORK/t19/glyndor-rpm-key.asc"
check "19: a tree without the archive key is refused, and no manifest is written" "1 0" \
	"$(run "$WORK/t19" b "$WORK/o19") $([ -e "$WORK/o19" ] && echo 1 || echo 0)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
