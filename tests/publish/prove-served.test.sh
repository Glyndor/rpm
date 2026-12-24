#!/usr/bin/env bash
#
# scripts/publish/prove-served.sh: the channel is read the way a client reads it, and the run is refused unless every
# repository is served as it was published: each index byte for byte and signed by the channel's key, each file the
# index lists with the size and the digest it declares, the packages the previous publication did not have, and the
# fixed files. A failure names the repository, the file and the reason; the run ends with the recovery command.
# Requires: rpm, createrepo_c, gpg, curl, python3 with cryptography, and the loopback.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/lib.sh"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/tree.sh"
PV="$HERE/scripts/publish/prove-served.sh"
WORK="$(mktemp -d)"
SRV=""
cleanup() {
	[ -z "$SRV" ] || kill "$SRV" 2> /dev/null
	GNUPGHOME="$WORK/gnupg" fx_stop_agent
	GNUPGHOME="$WORK/gother" fx_stop_agent
	rm -rf "${WORK:?}"
}
trap cleanup EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else
		fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"
		# test-only evidence: when PROVE_KEEP names a folder, a failing case keeps its output and the stand-in's log
		if [ -n "${PROVE_KEEP:-}" ]; then
			keep="$(mktemp -d "$PROVE_KEEP/fail.XXXXXX")"
			printf '%s\n' "$1" > "$keep/case"
			cp "$WORK/out" "$keep/out"; cp -R "$WORK/state" "$keep/state"; cp "$WORK/server.log" "$keep/server.log"
		fi
	fi
}

# --- the trees: the previous publication (v1 of podup) and this one (podup 1.2.4), the second made from the same packages
fx_init "$WORK"; fx_archive_key; fx_other_key "$WORK/other.asc"
mkdir -p "$WORK/in"; fx_admitted "$WORK/in"
cp -R "$WORK/in" "$WORK/in2"; rm -rf "$WORK/in2/podup"
fx_static_release "$WORK/in2/podup" podup 1.2.4 x86_64,aarch64
fx_build_tree "$WORK/prev" "$FX_T1" "$WORK/in" > "$WORK/build.log" 2>&1; check "the previous tree is built" 0 "$?"
fx_build_tree "$WORK/new" "$FX_T2" "$WORK/in2" > "$WORK/build.log" 2>&1; check "the new tree is built" 0 "$?"
mkdir -p "$WORK/new/install"; printf '#!/bin/sh\nexit 0\n' > "$WORK/new/install/glyndor-install.sh"
mkdir -p "$WORK/pairs"
for index in "$WORK"/prev/*/*/repodata/repomd.xml; do
	rel="${index#"$WORK/prev/"}"; rel="${rel%/repodata/repomd.xml}"
	mkdir -p "$WORK/pairs/previous/$rel"
	cp "$index" "$WORK/pairs/previous/$rel/repomd.xml"
	cp "$index.asc" "$WORK/pairs/previous/$rel/repomd.xml.asc"
done
PRIM="$(python3 -I "$HERE/scripts/verify/repo-state.py" primary "$WORK/new/fc45/x86_64/repodata/repomd.xml")"
PODUP="Packages/podup-1.2.4-1.glyndor.any.x86_64.rpm"
IDX="repodata/repomd.xml"
# the edits of a served file: one byte flipped, one byte shorter, one byte longer, twice as long, an href rewritten
cat > "$WORK/edit.py" <<'PY'
import re, sys
mode, path = sys.argv[1], sys.argv[2]
with open(path, "rb") as handle:
	data = handle.read()
if mode == "flip":
	data = bytes([data[0] ^ 1]) + data[1:]
elif mode == "shorter":
	data = data[:-1]
elif mode == "longer":
	data = data + b"x"
elif mode == "double":
	data = data + data
elif mode == "href":
	# the first location that is not the primary metadata gets the href the case names (already XML-escaped)
	text, count = re.subn(r'<location href="repodata/(?![^"]*-primary\.xml\.gz")[^"]*"',
		lambda _m: '<location href="' + sys.argv[3] + '"', data.decode("utf-8"), count=1)
	if count != 1:
		sys.exit("no location to rewrite")
	data = text.encode("utf-8")
with open(path, "wb") as handle:
	handle.write(data)
PY

# --- the stand-in, on the loopback, with the state the cases write
mkdir -p "$WORK/site" "$WORK/state"
python3 -I "$HERE/tests/fixtures/rpm/server.py" "$WORK/site" "$WORK/port" --state "$WORK/state" --named-clients \
	> "$WORK/server.log" 2>&1 &
SRV=$!
for _ in $(seq 1 200); do [ -s "$WORK/port" ] && break; sleep 0.05; done
check "the stand-in writes its port" 1 "$([ -s "$WORK/port" ] && echo 1 || echo 0)"
port="$(cat "$WORK/port" 2> /dev/null)"
ARCHIVE_URL="http://127.0.0.1:$port"; export ARCHIVE_URL

restore() { # the site holds the previous publication with this one over it; the state and the request log are empty
	rm -rf "${WORK:?}/site" "${WORK:?}/state" "${WORK:?}/case"
	mkdir -p "$WORK/site" "$WORK/state"
	cp -R "$WORK/prev/." "$WORK/site/"
	cp -R "$WORK/new/." "$WORK/site/"
	cp -R "$WORK/new" "$WORK/case"
}
prove() { # the run on the case's tree (or CASE_TREE); its output in $WORK/out, its status printed
	bash "$PV" "${CASE_TREE:-$WORK/case}" "$WORK/archive.asc" "$WORK/pairs" "${ATTEMPTS:-2}" "${DELAY:-0}" "${BUDGET:-30}" \
		> "$WORK/out" 2>&1
	echo $?
}
says() { grep -qF -- "$1" "$WORK/out" && echo 1 || echo 0; }

# C-01 and C-24: the channel serves the tree; the packages the previous publication had are not downloaded again
restore
rc="$(prove)"
check "C-01 the site holds the tree: exit 0 and the count" "0 1" \
	"$rc $(says 'proved 14 repository index(es) and 14 package(s) this run added or changed, as they are served at')"
check "C-24 the same run asks for no package the previous publication had" "0 0" "$rc $(grep -c 'Packages/podman-' "$WORK/state/requests.log")"

# C-02 and C-03: an edge that still holds the previous index, for 99 answers and for one
restore; mkdir -p "$WORK/state/stale/fc45/x86_64/repodata"
cp "$WORK/prev/fc45/x86_64/repodata/repomd.xml" "$WORK/state/stale/fc45/x86_64/repodata/"; echo 99 > "$WORK/state/stale-count"
rc="$(prove)"
check "C-02 a stale index for every attempt is a failure" "1 1" "$rc $(says 'fc45/x86_64: the index served is still the previous one')"
restore; mkdir -p "$WORK/state/stale/fc45/x86_64/repodata"
cp "$WORK/prev/fc45/x86_64/repodata/repomd.xml" "$WORK/state/stale/fc45/x86_64/repodata/"; echo 1 > "$WORK/state/stale-count"
rc="$(prove)"
check "C-03 a stale index for one answer passes on the second attempt" 0 "$rc"

# C-04: an index that is neither this one nor the previous one
restore; printf '<!-- other -->\n' >> "$WORK/site/fc45/x86_64/repodata/repomd.xml"
rc="$(prove)"
check "C-04 an index nobody published is a failure" "1 1" "$rc $(says 'not the one this run published and not the previous one either: it was never signed by us')"

# C-05 and C-06: the signature of the index is missing, or made by another key
restore; rm "$WORK/site/fc45/x86_64/repodata/repomd.xml.asc"
rc="$(prove)"
check "C-05 a missing signature is a failure" "1 1" "$rc $(says 'the signature of the index is not served (404)')"
restore
GNUPGHOME="$WORK/gother" gpg --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign --yes \
	-o "$WORK/site/fc45/x86_64/repodata/repomd.xml.asc" "$WORK/new/fc45/x86_64/repodata/repomd.xml" > /dev/null 2>&1
rc="$(prove)"
check "C-06 a signature by another key is a failure" "1 1" "$rc $(says 'the signature of the index is not signed by the channel')"

# C-07 to C-11: the primary metadata the index names, one byte longer, the same length with other bytes, one byte
# shorter, removed, and refused
restore; python3 -I "$WORK/edit.py" longer "$WORK/site/fc45/x86_64/$PRIM"
rc="$(prove)"
check "C-07 one byte longer is a failure about its size" "1 1 1" "$rc $(says 'is served with') $(says 'bytes and the index says')"
restore; python3 -I "$WORK/edit.py" flip "$WORK/site/fc45/x86_64/$PRIM"
rc="$(prove)"
check "C-08 the same length with other bytes is a failure about its digest" "1 1" "$rc $(says 'has another digest: the index says')"
restore; python3 -I "$WORK/edit.py" shorter "$WORK/site/fc45/x86_64/$PRIM"
rc="$(prove)"
check "C-09 one byte shorter is a failure about its size" "1 1 1" "$rc $(says 'is served with') $(says 'bytes and the index says')"
restore; rm "$WORK/site/fc45/x86_64/$PRIM"
rc="$(prove)"
check "C-10 a file the index names and the server lacks is a failure" "1 1" "$rc $(says "$PRIM is not served (404)")"
restore; printf 'fc45/x86_64/%s\n' "$PRIM" > "$WORK/state/refuse"
rc="$(prove)"
check "C-11 a file the server refuses is a failure" "1 1" "$rc $(says 'is refused (403)')"

# C-12: a package the previous publication did not have, with the same length and other bytes
restore; python3 -I "$WORK/edit.py" flip "$WORK/site/fc45/x86_64/$PODUP"
rc="$(prove)"
check "C-12 a new package with other bytes is a failure about its digest" "1 1" "$rc $(says "$PODUP has another digest: the primary metadata says")"

# C-13: a server that accepts the request and never answers, with a budget of five seconds
restore; printf 'fc45/x86_64/%s\n' "$IDX" > "$WORK/state/never"
start=$SECONDS; rc="$(BUDGET=5 prove)"; spent=$((SECONDS - start))
check "C-13 a server that never answers is named, and the run ends within 30 seconds" "1 1 1" \
	"$rc $(says 'the server never answered') $([ "$spent" -le 30 ] && echo 1 || echo 0)"

# C-14: a redirect is not followed
restore; printf 'fc45/x86_64/%s %s\n' "$IDX" "https://evil.example.org/x" > "$WORK/state/redirect"
rc="$(prove)"
check "C-14 a redirect is named and not followed" "1 1" \
	"$rc $(says 'answers a redirect to https://evil.example.org/x, which is not followed')"

# C-15: a file twice as long as the index says
restore; python3 -I "$WORK/edit.py" double "$WORK/site/fc45/x86_64/$PRIM"
rc="$(prove)"
check "C-15 a file with more bytes than the index says is a failure" "1 1" "$rc $(says 'is served with more bytes than the index says')"

# C-16: a whole repository missing from the server
restore; rm -rf "$WORK/site/fc45/x86_64"
rc="$(prove)"
check "C-16 a repository the server lacks is named by its folder" "1 1 1" \
	"$rc $(says 'fc45/x86_64: the index at') $(says 'is not served (404)')"

# C-17 to C-21: an index that declares a path the run must never read, signed by the archive key. The request of
# that path must not be in the log of the stand-in. Prints "<exit> <found> <found> <requests for the path>".
hostile() { # <href> <what the log must not hold> <expected> [<expected>]
	restore
	python3 -I "$WORK/edit.py" href "$WORK/case/fc45/x86_64/repodata/repomd.xml" "$1"
	GNUPGHOME="$WORK/gnupg" gpg --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign --yes \
		-o "$WORK/case/fc45/x86_64/repodata/repomd.xml.asc" "$WORK/case/fc45/x86_64/repodata/repomd.xml" > /dev/null 2>&1
	cp "$WORK/case/fc45/x86_64/repodata/repomd.xml" "$WORK/case/fc45/x86_64/repodata/repomd.xml.asc" \
		"$WORK/site/fc45/x86_64/repodata/"
	local rc; rc="$(prove)"
	printf '%s %s %s %s\n' "$rc" "$(says "$3")" "$(says "${4:-$3}")" "$(grep -cF -- "$2" "$WORK/state/requests.log")"
}
check "C-17 a path with a .. segment is refused before any request" "1 1 1 0" \
	"$(hostile 'repodata/../../etc/passwd' 'fc45/x86_64/repodata/../../etc/passwd' \
		'the index declares the path' 'which holds a ".." segment')"
check "C-18 an absolute address is refused before any request" "1 1 1 0" \
	"$(hostile 'https://evil.example.org/x.xml.gz' 'evil.example.org' \
		'the index declares the path' 'which is an absolute address')"
check "C-19 a path that starts with a dash is refused before any request" "1 1 1 0" \
	"$(hostile '-primary.xml.gz' 'fc45/x86_64/-primary.xml.gz' \
		'the index declares the path' 'which starts with a dash')"
check "C-20 a path with a control character is refused by the reader, before any request" "1 1 1 0" \
	"$(hostile 'repodata/x&#9;y.xml.gz' 'fc45/x86_64/repodata/x' \
		'the index cannot be read:' 'holds a control character')"
check "C-21 a path with a backslash is refused before any request" "1 1 1 0" \
	"$(hostile 'repodata\primary.xml.gz' 'repodata\primary' \
		'the index declares the path' 'which holds a backslash')"

# C-22: a tree with no repository proves nothing
mkdir -p "$WORK/empty"
rc="$(CASE_TREE="$WORK/empty" prove)"
check "C-22 an empty tree is not a pass" "1 1" "$rc $(says 'the tree has no repository: proving nothing is not a pass')"

# C-23: the root key, a repository file and an installer, each changed on the server in turn
res=""
for target in glyndor-rpm-key.asc fc45/glyndor.repo install/glyndor-install.sh; do
	restore; printf '#\n' >> "$WORK/site/$target"
	res="$res$(prove) $(says "$target is served with other bytes than the tree holds") "
done
check "C-23 a fixed file served with other bytes is a failure" "1 1 1 1 1 1 " "$res"

# C-25: a previous index that cannot be read is a warning, not a failure: every package is then checked
restore; rm "$WORK/pairs/previous/fc45/x86_64/repomd.xml.asc"
rc="$(prove)"
cp "$WORK/prev/fc45/x86_64/repodata/repomd.xml.asc" "$WORK/pairs/previous/fc45/x86_64/repomd.xml.asc"
check "C-25 an unreadable previous index is a ::warning:: and the run still passes" "0 1" \
	"$rc $(says '::warning::prove-served: fc45/x86_64: the previous publication cannot be read')"

# C-26 to C-28: the recovery command names the id given by PROVE_RUN_ID, else GITHUB_RUN_ID, else the placeholder.
# The run fails at the first request (the stand-in refuses the index), so the report and its last line are the last output.
restore; printf 'fc45/x86_64/%s\n' "$IDX" > "$WORK/state/refuse"
rc="$(export PROVE_RUN_ID=7001 GITHUB_RUN_ID=7002; prove)"
check "C-26 the recovery names PROVE_RUN_ID" "1 1" \
	"$rc $(grep -c -- 'to recover from this run: gh workflow run recover.yml --repo Glyndor/rpm -f run_id=7001$' "$WORK/out")"
rc="$(unset PROVE_RUN_ID; export GITHUB_RUN_ID=7002; prove)"
check "C-27 the recovery names GITHUB_RUN_ID when PROVE_RUN_ID is not set" "1 1" \
	"$rc $(grep -c -- 'run_id=7002$' "$WORK/out")"
rc="$(unset PROVE_RUN_ID GITHUB_RUN_ID; prove)"
check "C-28 the recovery names the placeholder when neither is set" "1 1" \
	"$rc $(grep -c -- 'run_id=<run-id>$' "$WORK/out")"

# C-29: an address that is neither the channel nor the loopback of the tests is refused, exit 2, before any request.
# The empty value is refused too: a set but empty ARCHIVE_URL is not the channel.
restore
base_refused=1
for bad in 'https://rpm.glyndor.net.evil.example/' 'http://127.0.0.1:8080@evil.example/' 'https://rpm.glyndor.net./' \
	'http://[::1]:8080' 'ftp://rpm.glyndor.net' 'https://user@rpm.glyndor.net' 'file:///etc/passwd' \
	'http://rpm.glyndor.net' 'https://rpm.glyndor.net:8443' 'https://RPM.GLYNDOR.NET' ''; do
	rc=0; ARCHIVE_URL="$bad" bash "$PV" "$WORK/case" "$WORK/archive.asc" "$WORK/pairs" 1 0 5 > "$WORK/out" 2>&1 || rc=$?
	if [ "$rc" -ne 2 ] || [ "$(grep -c 'neither the channel nor the loopback of the tests' "$WORK/out")" -ne 1 ] \
		|| [ -s "$WORK/state/requests.log" ]; then
		base_refused=0; echo "       address '$bad': exit $rc"
	fi
done
check "C-29 an address that is not the channel or the loopback is refused with exit 2 and no request" 1 "$base_refused"

# C-30: a public key that is missing, or that is not a key, is refused before any request
restore
rc1=0; bash "$PV" "$WORK/case" "$WORK/none.asc" "$WORK/pairs" 1 0 5 > "$WORK/out" 2>&1 || rc1=$?
m1="$(says 'cannot read the public key')"
printf 'not a key\n' > "$WORK/junk.asc"
rc2=0; bash "$PV" "$WORK/case" "$WORK/junk.asc" "$WORK/pairs" 1 0 5 > "$WORK/out" 2>&1 || rc2=$?
check "C-30 a public key that is missing, or not a key, is refused" "1 1 1 1" \
	"$rc1 $m1 $rc2 $(says 'cannot read the public key')"

# C-31: a folder that is not a repository of the channel is refused before any request
restore; rm -rf "$WORK/odd"; mkdir -p "$WORK/odd/Bad/x86_64/repodata"
cp "$WORK/new/fc45/x86_64/repodata/repomd.xml" "$WORK/odd/Bad/x86_64/repodata/"
rc="$(CASE_TREE="$WORK/odd" prove)"
check "C-31 a folder that is not a repository of the channel is refused before any request" "1 1 1" \
	"$rc $(says 'is not a repository of the channel') $([ -s "$WORK/state/requests.log" ] && echo 0 || echo 1)"

# C-32: an installer named outside the alphabet is refused; the name is cleaned, so the message is one line
tab="$(printf '\t')"
restore; printf '' > "$WORK/case/install/bad${tab}name.sh"
rc="$(prove)"
check "C-32 an installer named outside the alphabet is refused, and its name is cleaned" "1 1 0 1" \
	"$rc $(says "the tree holds an installer named 'bad?name.sh', which the channel does not serve") $(grep -c "$tab" "$WORK/out") $(wc -l < "$WORK/out" | tr -d ' ')"

# C-33: a folder name with a tab and ::error:: in it is cleaned in its message, which stays on one line
restore; rm -rf "$WORK/odd"; mkdir -p "$WORK/odd/xx${tab}::error::injected/y_arch/repodata"
cp "$WORK/new/fc45/x86_64/repodata/repomd.xml" "$WORK/odd/xx${tab}::error::injected/y_arch/repodata/"
rc="$(CASE_TREE="$WORK/odd" prove)"
check "C-33 a folder name with a tab is cleaned in the refusal, which is one line" "1 1 0 1" \
	"$rc $(says "the tree holds 'xx?::error::injected/y_arch', which is not a repository of the channel") $(grep -c "$tab" "$WORK/out") $(wc -l < "$WORK/out" | tr -d ' ')"

# C-34: a folder name with a newline and ::error:: gives one line: the line-based find splits it, so nothing forged starts a line
restore; rm -rf "$WORK/odd"; mkdir -p "$WORK/odd/xx"$'\n'"::error::injected/y_arch/repodata"
cp "$WORK/new/fc45/x86_64/repodata/repomd.xml" "$WORK/odd/xx"$'\n'"::error::injected/y_arch/repodata/"
rc="$(CASE_TREE="$WORK/odd" prove)"
check "C-34 a folder name with a newline gives one line and no forged error line" "1 0" \
	"$rc $(grep -c '^::error::injected' "$WORK/out")"

# C-35: an index href that is under the base but not under repodata/ is refused before any request
check "C-35 an index href that is not under repodata/ is refused before any request" "1 1 1 0" \
	"$(hostile 'other/x.xml.gz' 'fc45/x86_64/other/x.xml.gz' 'the index declares the path' 'which is not under repodata/')"

# C-36: a package location that is not under Packages/ is refused before any request. The primary metadata is rewritten
# (its checksum and size follow it) and the index is signed again with the archive key.
cat > "$WORK/primary.py" <<'PY'
import gzip, hashlib, os, re, sys
repo, new = sys.argv[1], sys.argv[2]
repomd = os.path.join(repo, "repodata", "repomd.xml")
text = open(repomd, encoding="utf-8").read()
block = re.search(r'<data type="primary">.*?</data>', text, re.S).group(0)
old_href = re.search(r'href="(repodata/[0-9a-f]{64}-primary\.xml\.gz)"', block).group(1)
old_sha = re.search(r'<checksum type="sha256">([0-9a-f]{64})</checksum>', block).group(1)
raw = gzip.decompress(open(os.path.join(repo, old_href), "rb").read())
raw = re.sub(rb'<location href="Packages/[^"]*"', b'<location href="' + new.encode() + b'"', raw, count=1)
data = gzip.compress(raw, mtime=0)
sha = hashlib.sha256(data).hexdigest()
new_href = "repodata/" + sha + "-primary.xml.gz"
with open(os.path.join(repo, new_href), "wb") as handle:
	handle.write(data)
nb = block.replace(old_href, new_href).replace(old_sha, sha)
nb = re.sub(r"<size>\d+</size>", "<size>%d</size>" % len(data), nb, count=1)
with open(repomd, "w", encoding="utf-8") as handle:
	handle.write(text.replace(block, nb))
PY
restore
python3 -I "$WORK/primary.py" "$WORK/case/fc45/x86_64" "other/x.rpm"
GNUPGHOME="$WORK/gnupg" gpg --batch --pinentry-mode loopback --passphrase '' --armor --detach-sign --yes \
	-o "$WORK/case/fc45/x86_64/repodata/repomd.xml.asc" "$WORK/case/fc45/x86_64/repodata/repomd.xml" > /dev/null 2>&1
cp -R "$WORK/case/fc45/x86_64/repodata/." "$WORK/site/fc45/x86_64/repodata/"
rc="$(prove)"
check "C-36 a package location that is not under Packages/ is refused before any request" "1 1 0" \
	"$rc $(says 'the primary metadata declares the location "other/x.rpm", which is not under Packages/') $(grep -c 'other/x.rpm' "$WORK/state/requests.log")"

# C-37: a status that is none of 200, 404, 403 and 3xx is a failure, named by its code
restore; printf 'fc45/x86_64/%s 500\n' "$IDX" > "$WORK/state/status"
rc="$(prove)"
check "C-37 a status that is none of 200, 404, 403 and 3xx is a failure" "1 1 1" "$rc $(says 'the index at') $(says 'answers 500')"

# C-38: a body with no length that streams past its cap is cut at the cap: the run fails, and within its bounds.
# The tree is one repository, so the run is short and its time is the time of the stream alone.
restore; rm -rf "$WORK/odd2"; mkdir -p "$WORK/odd2"; cp -R "$WORK/case/fc45" "$WORK/odd2/"; cp "$WORK/case/glyndor-rpm-key.asc" "$WORK/odd2/"
printf 'fc45/glyndor.repo\n' > "$WORK/state/chunked"
start=$SECONDS; rc="$(CASE_TREE="$WORK/odd2" prove)"; spent=$((SECONDS - start))
check "C-38 a chunked body that streams past its cap fails within its bounds" "1 1 1" \
	"$rc $(says 'fc45/glyndor.repo is served with more bytes than the tree holds') $([ "$spent" -le 50 ] && echo 1 || echo 0)"

# C-39: a body that arrives gzip-encoded is compared as the bytes it is, and is not the file the index declares
restore; rm -rf "$WORK/odd2"; mkdir -p "$WORK/odd2"; cp -R "$WORK/case/fc45" "$WORK/odd2/"; cp "$WORK/case/glyndor-rpm-key.asc" "$WORK/odd2/"
printf 'fc45/glyndor.repo\n' > "$WORK/state/encoded"
rc="$(CASE_TREE="$WORK/odd2" prove)"
check "C-39 a gzip-encoded body is not the file the index declares" "1 1" \
	"$rc $(says 'fc45/glyndor.repo is served with other bytes than the tree holds')"

# C-40 to C-42: a body one byte over the cap of the index, of the signature and of a fixed file is refused
restore; head -c 67108865 /dev/zero > "$WORK/site/fc45/x86_64/repodata/repomd.xml"
rc="$(prove)"
check "C-40 an index one byte over its cap is refused" "1 1 1" \
	"$rc $(says 'the index at') $(says 'is served with more bytes than the index says')"
restore; head -c 65537 /dev/zero > "$WORK/site/fc45/x86_64/repodata/repomd.xml.asc"
rc="$(prove)"
check "C-41 a signature one byte over its cap is refused" "1 1" "$rc $(says 'more bytes than the cap of 65536')"
restore; head -c 1048577 /dev/zero > "$WORK/site/fc45/glyndor.repo"
rc="$(prove)"
check "C-42 a fixed file one byte over its cap is refused" "1 1" \
	"$rc $(says 'fc45/glyndor.repo is served with more bytes than the tree holds')"

# C-43: a run writes nothing under HOME: gpg works in the private directory of the run
rm -rf "$WORK/fakehome"; mkdir -p "$WORK/fakehome"
# GNUPGHOME is unset for the run: the fixtures of this suite export it for their own keys, and the run must not depend on it
rc=0; env -u GNUPGHOME HOME="$WORK/fakehome" bash "$PV" "$WORK/empty" "$WORK/archive.asc" "$WORK/pairs" 1 0 5 > "$WORK/out" 2>&1 || rc=$?
check "C-43 a run writes nothing under HOME" "1 0" "$rc $([ -e "$WORK/fakehome/.gnupg" ] && echo 1 || echo 0)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
