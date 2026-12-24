#!/usr/bin/env bash
#
# recover.sh puts back the index pairs a publication replaced, when the publication died half way and left the channel
# mixed: it classifies every repository from the bucket, refuses what is neither the kept pair nor the one being
# published, checks the floor and the archive key before it writes anything, reads the writes back, and purges and reads
# the public address. The artifact is the one keep-index-pairs.sh makes.
#
# The bucket is a folder (tests/fixtures/rpm/fake-aws.sh) and the edge is the same folder, served by a stand-in curl
# that is put first on PATH: nothing reaches the network. The trees are signed with a throwaway key, as in
# sync-tree-keeps.test.sh.
# Requires: gpg, gpgv, jq, python3, sha256sum.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RECOVER="$HERE/scripts/publish/recover.sh"
WORK="$(mktemp -d)"
export GNUPGHOME="$WORK/gnupg"
trap 'gpgconf --kill gpg-agent > /dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
for tool in gpg gpgv jq python3 sha256sum; do
	command -v "$tool" > /dev/null 2>&1 || { echo "FAIL  $tool is needed by this suite and was not found"; exit 1; }
done
digest() { sha256sum "$1" | cut -d' ' -f1; }

mkdir -m 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'Glyndor test <test@example.invalid>' ed25519 sign 1d > /dev/null 2>&1 \
	|| { echo "FAIL  cannot make the throwaway key"; exit 1; }
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'Other test <other@example.invalid>' ed25519 sign 1d > /dev/null 2>&1 \
	|| { echo "FAIL  cannot make the second key"; exit 1; }
gpg --batch --armor --export 'Other test <other@example.invalid>' > "$WORK/other.asc"
tree() { # <folder> <revision> <version>: a signed tree with two repositories, one package of that version in each
	local folder="$1" rev="$2" ver="$3" repo dir hex
	mkdir -p "$folder"
	gpg --batch --armor --export 'Glyndor test <test@example.invalid>' > "$folder/glyndor-rpm-key.asc"
	for repo in ${REPOS:-fc45/x86_64 el9/x86_64}; do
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
tree "$WORK/t1" 1790000000 1.2.3
tree "$WORK/t2" 1790000300 1.2.4
tree "$WORK/t3" 1790000600 1.2.5
gpg --batch --armor --export 'Glyndor test <test@example.invalid>' > "$WORK/archive.asc"
# the record of the two repositories of the fixture channel, both published at the first revision
printf 'fc45 x86_64 published 1790000000 %s\nel9 x86_64 published 1790000000 %s\n' \
	"$(digest "$WORK/t1/fc45/x86_64/repodata/repomd.xml")" "$(digest "$WORK/t1/el9/x86_64/repodata/repomd.xml")" > "$WORK/floor-pair.txt"
mkdir -p "$WORK/bin"
cp "$HERE/tests/fixtures/rpm/fake-aws.sh" "$WORK/bin/aws"; chmod +x "$WORK/bin/aws"
cat > "$WORK/bin/curl" <<'CURL'
#!/usr/bin/env bash
# A stand-in for curl: a POST is the purge, answered success; a GET is served from the bucket folder, as the edge would.
method=GET; out=""; url=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-X) method="$2"; shift ;;
		--output) out="$2"; shift ;;
		--config | --data | --max-time | --connect-timeout | --retry | --retry-delay | -H | --user-agent) shift ;;
		-*) ;;
		*) url="$1" ;;
	esac
	shift
done
if [ "$method" = POST ]; then echo "POST $url" >> "$FAKE_CURL_LOG"; echo '{"success":true}'; exit 0; fi
echo "GET $url" >> "$FAKE_CURL_LOG"
src="$FAKE_S3/b/o/${url#https://rpm.example.invalid/}"
[ -f "$src" ] || exit 22
cp "$src" "$out"
CURL
chmod +x "$WORK/bin/curl"
export PATH="$WORK/bin:$PATH" FAKE_S3="$WORK/s3" FAKE_S3_LOG="$WORK/log" FAKE_CURL_LOG="$WORK/curl.log"
export AWS_ENDPOINT_URL="https://example.invalid" AWS_ACCESS_KEY_ID=k AWS_SECRET_ACCESS_KEY=s
export CF_TOKEN=fake CF_ZONE=0123456789abcdef0123456789abcdef

pair() { # <tree> <repository>: the signed pair of that repository, as the bucket holds it
	mkdir -p "$FAKE_S3/b/o/$2/repodata"
	cp "$1/$2/repodata/repomd.xml" "$1/$2/repodata/repomd.xml.asc" "$FAKE_S3/b/o/$2/repodata/"
}
file_into() { # <source file> <key>: one object of the bucket
	mkdir -p "$(dirname "$FAKE_S3/b/o/$2")"; cp "$1" "$FAKE_S3/b/o/$2"
}
reset_bucket() { # the bucket holds the pairs of the first publication, as between two publications
	rm -rf "$FAKE_S3/b"; mkdir -p "$FAKE_S3/b/o"
	pair "$WORK/t1" fc45/x86_64; pair "$WORK/t1" el9/x86_64
}
bucket_hash() { (cd "$FAKE_S3/b/o/$1/repodata" && cat repomd.xml repomd.xml.asc | sha256sum | cut -d' ' -f1); } # <repository>
tree_hash() { (cd "$1/repodata" && cat repomd.xml repomd.xml.asc | sha256sum | cut -d' ' -f1); } # <repository directory>
uploads() { grep -c '^s3 cp .* s3://b/' "$FAKE_S3_LOG" || true; }
said() { grep -c -- "$1" "$WORK/out"; }
recover() { # runs the recovery of the artifact; RPUB and RFLOOR, when set, replace the key and the floor
	: > "$FAKE_S3_LOG"; : > "$FAKE_CURL_LOG"
	"$RECOVER" --pairs "${RPAIRS:-$WORK/pairs}" --public-key "${RPUB:-$WORK/archive.asc}" --bucket b --url https://rpm.example.invalid \
		--floor "${RFLOOR:-$WORK/floor-pair.txt}" > "$WORK/out" 2>&1
	echo $?
}

# the artifact of a publication of t2 over the bucket that holds t1, as publish.yml keeps it before the upload
reset_bucket
bash "$HERE/scripts/publish/keep-index-pairs.sh" "$WORK/t2" b "$WORK/pairs" > /dev/null

# 1: a pair torn between its two files (the new index, the previous signature) is repaired
reset_bucket
file_into "$WORK/t2/fc45/x86_64/repodata/repomd.xml" fc45/x86_64/repodata/repomd.xml
torn="$(recover)"
check "1: a channel torn inside a pair is repaired, and the served pair is the previous one" 1 \
	"$([ "$torn" = 0 ] && [ "$(bucket_hash fc45/x86_64)" = "$(tree_hash "$WORK/t1/fc45/x86_64")" ] && echo 1 || echo 0)"
torn_deletes="$(grep -c 'delete' "$FAKE_S3_LOG" || true)"
torn_purged="$([ "$(grep -c '^POST' "$FAKE_CURL_LOG")" -ge 1 ] && [ "$(grep -c '^GET' "$FAKE_CURL_LOG")" -ge 1 ] && echo 1 || echo 0)"

# 2: one repository is new and the other previous: only the new one is put back
reset_bucket
pair "$WORK/t2" fc45/x86_64
mixed="$(recover)"
check "2: a repository that is new and one that is previous are repaired to the previous" 1 \
	"$([ "$mixed" = 0 ] && [ "$(bucket_hash fc45/x86_64)" = "$(tree_hash "$WORK/t1/fc45/x86_64")" ] && [ "$(uploads)" = 2 ] && echo 1 || echo 0)"

# 3: a channel that is wholly previous writes nothing and exits 0
reset_bucket
whole="$(recover)"
check "3: the bucket already holds every previous pair: nothing is put back, recovered: 0, and exit 0" 1 \
	"$([ "$whole" = 0 ] && [ "$(said 'nothing is put back')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 4: a channel that is wholly new is refused, and nothing is written
reset_bucket
pair "$WORK/t2" fc45/x86_64; pair "$WORK/t2" el9/x86_64
new_all="$(recover)"
check "4: a channel that is wholly new is refused and nothing is written" 1 \
	"$([ "$new_all" = 1 ] && [ "$(said 'would roll it back')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 5: an index that is neither the kept pair nor the one being published is refused, and nothing is written
reset_bucket
file_into "$WORK/t3/fc45/x86_64/repodata/repomd.xml" fc45/x86_64/repodata/repomd.xml
foreign="$(recover)"
check "5: a repository that is neither pair is refused and nothing is written" 1 \
	"$([ "$foreign" = 1 ] && [ "$(said 'neither the pair that was there before')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 6: a previous pair below the floor of the file is refused, and nothing is written
reset_bucket
file_into "$WORK/t2/fc45/x86_64/repodata/repomd.xml" fc45/x86_64/repodata/repomd.xml
printf 'fc45 x86_64 published 1790000100 %s\nel9 x86_64 published 1790000000 %s\n' \
	"$(digest "$WORK/t1/fc45/x86_64/repodata/repomd.xml")" "$(digest "$WORK/t1/el9/x86_64/repodata/repomd.xml")" > "$WORK/floor.txt"
below="$(RFLOOR="$WORK/floor.txt" recover)"
check "6: a previous pair below the floor is refused, and nothing is written" 1 \
	"$([ "$below" = 1 ] && [ "$(said 'an older signed repository was put back')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 7: a pair that does not verify with the key of the repository is refused, and nothing is written
reset_bucket
file_into "$WORK/t2/fc45/x86_64/repodata/repomd.xml" fc45/x86_64/repodata/repomd.xml
badkey="$(RPUB="$WORK/other.asc" recover)"
check "7: a previous pair that does not verify with the key is refused, and nothing is written" 1 \
	"$([ "$badkey" = 1 ] && [ "$(said 'does not verify with the key')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 8 and 9: what the repaired channel's run did, from the run of case 1
check "8: the recovery calls no delete, of the bucket or of the edge" 0 "$torn_deletes"
check "9: the purge and the read back through the public address are called" 1 "$torn_purged"

# the record for the channel of three repositories: every one is new, as a publication that adds a distribution leaves it
printf 'fc45 x86_64 new\nel9 x86_64 new\nel10 x86_64 new\n' > "$WORK/floor-new.txt"
# the same channel where fc45 and el9 were published before and el10 is new: the record of a publication that adds el10
printf 'fc45 x86_64 published 1790000000 %s\nel9 x86_64 published 1790000000 %s\nel10 x86_64 new\n' \
	"$(digest "$WORK/t1/fc45/x86_64/repodata/repomd.xml")" "$(digest "$WORK/t1/el9/x86_64/repodata/repomd.xml")" > "$WORK/floor-mixed.txt"

# 10: a repository the record says is new, with no kept previous pair, is skipped; the others are recovered
reset_bucket
REPOS="fc45/x86_64 el9/x86_64 el10/x86_64" tree "$WORK/t2b" 1790000300 1.2.4
bash "$HERE/scripts/publish/keep-index-pairs.sh" "$WORK/t2b" b "$WORK/pairs-b" > /dev/null
pair "$WORK/t2b" el10/x86_64
file_into "$WORK/t2b/fc45/x86_64/repodata/repomd.xml" fc45/x86_64/repodata/repomd.xml
skipping="$(RPAIRS="$WORK/pairs-b" RFLOOR="$WORK/floor-mixed.txt" recover)"
check "10: a repository never published is skipped, and the others are recovered" 1 \
	"$([ "$skipping" = 0 ] && [ "$(bucket_hash fc45/x86_64)" = "$(tree_hash "$WORK/t1/fc45/x86_64")" ] && [ "$(bucket_hash el10/x86_64)" = "$(tree_hash "$WORK/t2b/el10/x86_64")" ] && [ "$(uploads)" = 2 ] && [ "$(said 'skipped el10 x86_64: never published, nothing to put back')" = 1 ] && [ "$(tail -n 1 "$WORK/out")" = 'recovered: 1, skipped: 1' ] && echo 1 || echo 0)"

# 11: a channel no repository of which was ever published has nothing to recover: refused, nothing is written
rm -rf "$FAKE_S3/b"; mkdir -p "$FAKE_S3/b/o"
bash "$HERE/scripts/publish/keep-index-pairs.sh" "$WORK/t2b" b "$WORK/pairs-empty" > /dev/null
empty="$(RPAIRS="$WORK/pairs-empty" RFLOOR="$WORK/floor-new.txt" recover)"
check "11: every repository skipped, nothing to recover: exit 1 and nothing is written" 1 \
	"$([ "$empty" = 1 ] && [ "$(said 'nothing to recover')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 12: a repository the record says is new, half-written in the bucket and with no kept previous pair, is skipped and left
# as it is; the others are recovered
reset_bucket
file_into "$WORK/t2b/fc45/x86_64/repodata/repomd.xml" fc45/x86_64/repodata/repomd.xml
file_into "$WORK/t2b/el10/x86_64/repodata/repomd.xml" el10/x86_64/repodata/repomd.xml
halfnew="$(RPAIRS="$WORK/pairs-b" RFLOOR="$WORK/floor-mixed.txt" recover)"
check "12: a half-written repository never published is skipped and left as it is, and the others are recovered" 1 \
	"$([ "$halfnew" = 0 ] && [ "$(bucket_hash fc45/x86_64)" = "$(tree_hash "$WORK/t1/fc45/x86_64")" ] && [ "$(cmp -s "$FAKE_S3/b/o/el10/x86_64/repodata/repomd.xml" "$WORK/t2b/el10/x86_64/repodata/repomd.xml" && echo same)" = same ] && [ ! -f "$FAKE_S3/b/o/el10/x86_64/repodata/repomd.xml.asc" ] && [ "$(said 'skipped el10 x86_64: never published and half-written, left as it is')" = 1 ] && [ "$(tail -n 1 "$WORK/out")" = 'recovered: 1, skipped: 1' ] && echo 1 || echo 0)"

# 12b: a half-written repository the record says was published, with no kept previous pair, refuses the whole recovery
printf 'fc45 x86_64 published 1790000000 %s\nel9 x86_64 published 1790000000 %s\nel10 x86_64 published 1790000300 %s\n' \
	"$(digest "$WORK/t1/fc45/x86_64/repodata/repomd.xml")" "$(digest "$WORK/t1/el9/x86_64/repodata/repomd.xml")" \
	"$(digest "$WORK/t2b/el10/x86_64/repodata/repomd.xml")" > "$WORK/floor-published.txt"
reset_bucket
file_into "$WORK/t2b/fc45/x86_64/repodata/repomd.xml" fc45/x86_64/repodata/repomd.xml
file_into "$WORK/t2b/el10/x86_64/repodata/repomd.xml" el10/x86_64/repodata/repomd.xml
twin="$(RPAIRS="$WORK/pairs-b" RFLOOR="$WORK/floor-published.txt" recover)"
check "12b: a half-written repository the record says was published, with no kept pair, refuses the whole recovery" 1 \
	"$([ "$twin" = 1 ] && [ "$(said 'the record says it was published')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 13: a repository whose kept previous pair is absent from the bucket refuses the whole recovery, and nothing is written
reset_bucket
rm -f "$FAKE_S3/b/o/fc45/x86_64/repodata/repomd.xml" "$FAKE_S3/b/o/fc45/x86_64/repodata/repomd.xml.asc"
absent="$(recover)"
check "13: a kept previous pair absent from the bucket refuses the whole recovery, and nothing is written" 1 \
	"$([ "$absent" = 1 ] && [ "$(said 'neither the pair that was there before')" = 1 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 18 and 19: a manifest that names .. as the id, or as the architecture, is refused before the bucket or the pairs are read
dotted() { # <id or arch>: a copy of the artifact whose fc45 manifest line names .. in that field
	rm -rf "$WORK/pairs-dot"; cp -R "$WORK/pairs" "$WORK/pairs-dot"
	if [ "$1" = id ]; then sed -i 's|^fc45\tx86_64\t|..\tx86_64\t|' "$WORK/pairs-dot/manifest.tsv"
	else sed -i 's|^fc45\tx86_64\t|fc45\t..\t|' "$WORK/pairs-dot/manifest.tsv"; fi
	: > "$FAKE_S3_LOG"
	RPAIRS="$WORK/pairs-dot" recover
}
check "18: a manifest that names .. as the id is refused before anything is read, and nothing is written" 1 \
	"$([ "$(dotted id)" = 1 ] && [ "$(said 'not a repository')" = 1 ] && [ "$(grep -c . "$FAKE_S3_LOG" || true)" = 0 ] && echo 1 || echo 0)"
check "19: a manifest that names .. as the architecture is refused before anything is read" 1 \
	"$([ "$(dotted arch)" = 1 ] && [ "$(said 'not a repository')" = 1 ] && [ "$(grep -c . "$FAKE_S3_LOG" || true)" = 0 ] && echo 1 || echo 0)"

# 20: a kept previous pair that does not verify refuses the recovery, even when the bucket already holds every previous
# pair: the channel is not whole, and nothing is written. The reviewer's reproduction: the bucket is torn for one repository.
rm -rf "$FAKE_S3/b"; mkdir -p "$FAKE_S3/b/o/fc45/x86_64/repodata" "$FAKE_S3/b/o/el9/x86_64/repodata"
cp "$WORK/t1/fc45/x86_64/repodata/repomd.xml" "$FAKE_S3/b/o/fc45/x86_64/repodata/repomd.xml"
cp "$WORK/t2/fc45/x86_64/repodata/repomd.xml.asc" "$FAKE_S3/b/o/fc45/x86_64/repodata/repomd.xml.asc"
cp "$WORK/t1/el9/x86_64/repodata/repomd.xml" "$WORK/t1/el9/x86_64/repodata/repomd.xml.asc" "$FAKE_S3/b/o/el9/x86_64/repodata/"
rm -rf "$WORK/pairs-torn"
bash "$HERE/scripts/publish/keep-index-pairs.sh" "$WORK/t2" b "$WORK/pairs-torn" > /dev/null 2>&1
halfkept="$(RPAIRS="$WORK/pairs-torn" recover)"
check "20: a kept previous pair that does not verify refuses the recovery even when the bucket holds the previous pairs, and nothing is written" 1 \
	"$([ "$halfkept" = 1 ] && [ "$(said 'does not verify with the key')" = 1 ] && [ "$(said 'not a signed index')" = 1 ] && [ "$(said 'whole')" = 0 ] && [ "$(uploads)" = 0 ] && echo 1 || echo 0)"

# 21 to 26: the new pairs of the artifact are signed by the archive key, the manifest and the record name the same
# repositories, and a repository the record calls new holds no previous pair. Each refusal writes nothing.
none_written() { [ "$(uploads)" = 0 ] && [ "$(grep -c 'delete-object' "$FAKE_S3_LOG" || true)" = 0 ] && [ "$(grep -c '^POST' "$FAKE_CURL_LOG" || true)" = 0 ]; }
artifact_copy() { rm -rf "${WORK:?}/$1"; cp -R "$WORK/pairs" "$WORK/$1"; } # <name>: a copy of the artifact to alter

artifact_copy pairs-newkey
gpg --batch --yes --pinentry-mode loopback --passphrase '' --armor --detach-sign --local-user 'Other test <other@example.invalid>' \
	--output "$WORK/pairs-newkey/new/fc45/x86_64/repomd.xml.asc" "$WORK/pairs-newkey/new/fc45/x86_64/repomd.xml"
reset_bucket
signed_other="$(RPAIRS="$WORK/pairs-newkey" recover)"
check "21: a new pair signed by another key refuses the recovery, and nothing is written" 1 \
	"$([ "$signed_other" = 1 ] && [ "$(said 'the new index in the artifact is not signed by the archive key')" = 1 ] && none_written && echo 1 || echo 0)"

artifact_copy pairs-noasc
rm -f "$WORK/pairs-noasc/new/fc45/x86_64/repomd.xml.asc"
reset_bucket
noasc="$(RPAIRS="$WORK/pairs-noasc" recover)"
check "22: a new pair whose signature is missing refuses the recovery, and nothing is written" 1 \
	"$([ "$noasc" = 1 ] && [ "$(said 'the new index in the artifact is not signed by the archive key')" = 1 ] && none_written && echo 1 || echo 0)"

artifact_copy pairs-altered
printf '<!-- altered -->\n' >> "$WORK/pairs-altered/new/fc45/x86_64/repomd.xml"
altered_sha="$(digest "$WORK/pairs-altered/new/fc45/x86_64/repomd.xml")"
awk -F'\t' -v OFS='\t' -v s="$altered_sha" '$1 == "fc45" && $2 == "x86_64" { $6 = s } { print }' "$WORK/pairs/manifest.tsv" > "$WORK/pairs-altered/manifest.tsv"
reset_bucket
altered="$(RPAIRS="$WORK/pairs-altered" recover)"
check "23: a new index altered after it was signed, with the manifest made to match, refuses the recovery, and nothing is written" 1 \
	"$([ "$altered" = 1 ] && [ "$(said 'the new index in the artifact is not signed by the archive key')" = 1 ] && none_written && echo 1 || echo 0)"

artifact_copy pairs-short
awk -F'\t' '$1 != "el9"' "$WORK/pairs/manifest.tsv" > "$WORK/pairs-short/manifest.tsv"
reset_bucket
short="$(RPAIRS="$WORK/pairs-short" recover)"
check "24: a repository the record lists as published and the manifest does not name refuses the recovery, and nothing is written" 1 \
	"$([ "$short" = 1 ] && [ "$(said 'el9/x86_64 is in ')" = 1 ] && [ "$(said 'and not in the artifact')" = 1 ] && none_written && echo 1 || echo 0)"

reset_bucket
short_new="$(RPAIRS="$WORK/pairs" RFLOOR="$WORK/floor-mixed.txt" recover)"
check "24b: a repository the record lists as new and the manifest does not name refuses the recovery, and nothing is written" 1 \
	"$([ "$short_new" = 1 ] && [ "$(said 'el10/x86_64 is in ')" = 1 ] && none_written && echo 1 || echo 0)"

reset_bucket
extra="$(RPAIRS="$WORK/pairs-b" recover)"
check "25: a repository the manifest names and the record does not list refuses the recovery, and nothing is written" 1 \
	"$([ "$extra" = 1 ] && [ "$(said 'el10/x86_64 is not listed in')" = 1 ] && none_written && echo 1 || echo 0)"

# 26: the record may lag the channel. The record says new for a repository whose artifact holds a previous pair: the
# recovery goes on, and a warning names the record. Here the bucket holds the failed publication's new pair for fc45.
printf 'fc45 x86_64 new\nel9 x86_64 new\n' > "$WORK/floor-two-new.txt"
reset_bucket
pair "$WORK/t2" fc45/x86_64
behind="$(RFLOOR="$WORK/floor-two-new.txt" recover)"
check "26: the record says new and the bucket holds the new pair: the previous pair is put back, a warning names the record for each repository, and exit 0" 1 \
	"$([ "$behind" = 0 ] && [ "$(bucket_hash fc45/x86_64)" = "$(tree_hash "$WORK/t1/fc45/x86_64")" ] && [ "$(uploads)" = 2 ] && [ "$(said 'the record is behind the channel')" = 2 ] && echo 1 || echo 0)"

# 26b: the record says new and the bucket already holds the previous pairs: nothing is uploaded, a warning per repository
reset_bucket
whole_behind="$(RFLOOR="$WORK/floor-two-new.txt" recover)"
check "26b: the record says new and the bucket holds the previous pairs: nothing is uploaded, a warning per repository, exit 0" 1 \
	"$([ "$whole_behind" = 0 ] && [ "$(uploads)" = 0 ] && [ "$(said 'the record is behind the channel')" = 2 ] && [ "$(said 'the bucket holds the previous indexes whole')" = 1 ] && echo 1 || echo 0)"

# 27 and 28: a record line that is not `new` or `published <revision> <sha256>` is refused, the line named, and nothing written
printf 'fc45 x86_64 published notanumber %s\nel9 x86_64 published 1790000000 %s\n' "$(digest "$WORK/t1/fc45/x86_64/repodata/repomd.xml")" "$(digest "$WORK/t1/el9/x86_64/repodata/repomd.xml")" > "$WORK/floor-badrev.txt"
reset_bucket
badrev="$(RFLOOR="$WORK/floor-badrev.txt" recover)"
check "27: a record whose revision is not a time is refused, the line named, and nothing is written" 1 \
	"$([ "$badrev" = 1 ] && [ "$(said "the line for fc45/x86_64 is not 'new' or 'published <revision> <sha256>'")" = 1 ] && none_written && echo 1 || echo 0)"
printf 'fc45 x86_64 published 1780000000 abc123\nel9 x86_64 published 1790000000 %s\n' "$(digest "$WORK/t1/el9/x86_64/repodata/repomd.xml")" > "$WORK/floor-badsha.txt"
reset_bucket
badsha="$(RFLOOR="$WORK/floor-badsha.txt" recover)"
check "28: a record whose sha256 is not 64 hex is refused at a revision that differs from the pair's, and nothing is written" 1 \
	"$([ "$badsha" = 1 ] && [ "$(said "the line for fc45/x86_64 is not 'new' or 'published <revision> <sha256>'")" = 1 ] && none_written && echo 1 || echo 0)"

# 29: an artifact that holds a symbolic link is refused before any pair is read, and nothing is written
artifact_copy pairs-link
rm -f "$WORK/pairs-link/previous/fc45/x86_64/repomd.xml.asc"
ln -s "$WORK/pairs-link/previous/el9/x86_64/repomd.xml.asc" "$WORK/pairs-link/previous/fc45/x86_64/repomd.xml.asc"
reset_bucket
linked="$(RPAIRS="$WORK/pairs-link" recover)"
check "29: an artifact that holds a symbolic link is refused as neither a file nor a folder, and nothing is written" 1 \
	"$([ "$linked" = 1 ] && [ "$(said 'is neither a file nor a folder')" = 1 ] && none_written && echo 1 || echo 0)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
