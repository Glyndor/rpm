#!/usr/bin/env bash
#
# Read the channel the way a client does, and refuse the run unless every repository this run published is served as
# it was published: each index byte for byte and signed by the channel's key, each file the index lists with the size
# and the digest it declares, and each package this run added or changed with the digest the primary metadata declares.
# The fixed files (the root key, the repository file of each id, the installers, the index page) are compared with the
# tree. A failure is one line naming the repository, the file and the reason; the run ends with the command that starts
# the recovery. A package that the previous publication already had, with the same digest, is not fetched again: the
# publication that added it proved its bytes, and the signed index pins its digest for every client, so what a client
# installs is what this run proved.
#
# Usage: prove-served.sh <tree> <public-key.asc> <pairs-dir> [<attempts> [<delay-seconds> [<budget-seconds>]]]
#   ARCHIVE_URL   the address read: https://rpm.glyndor.net, or http://127.0.0.1:<port> for the tests; a set but
#                 empty value is refused
#   PROVE_RUN_ID  the id of the run, for the recovery command (default: GITHUB_RUN_ID, else the placeholder <run-id>)
# <pairs-dir>/previous/<id>/<arch>/repomd.xml and repomd.xml.asc hold the index pair served before this run.
# Defaults: 6 attempts, 10 seconds apart, 600 seconds in all. Exit 0 when proved, 1 when not, 2 on a usage error.
# Requires: curl, gpg, gpgv, python3, sha256sum.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
READER="$HERE/scripts/verify/repo-state.py"
MAX_INDEX=67108864
MAX_SIG=65536
MAX_FILE=1048576
MAX_PREVIOUS=67108864

USAGE='::error::prove-served: usage: prove-served.sh <tree> <public-key.asc> <pairs-dir> [<attempts> [<delay-seconds> [<budget-seconds>]]]'
if [ "$#" -lt 3 ] || [ "$#" -gt 6 ]; then printf '%s\n' "$USAGE" >&2; exit 2; fi
TREE="${1%/}"; PUB="$2"; PAIRS="${3%/}"
ATTEMPTS="${4:-6}"; DELAY="${5:-10}"; BUDGET="${6:-600}"
if ! [[ "$ATTEMPTS" =~ ^[1-9][0-9]{0,3}$ && "$DELAY" =~ ^[0-9]{1,6}$ && "$BUDGET" =~ ^[1-9][0-9]{0,6}$ ]]; then
	printf '%s\n' "$USAGE" >&2; exit 2
fi
BASE="${ARCHIVE_URL-https://rpm.glyndor.net}"
if [ "$BASE" = 'https://rpm.glyndor.net' ]; then PROTO='=https'
elif [[ "$BASE" =~ ^http://127\.0\.0\.1:[0-9]{1,5}$ ]]; then PROTO='=http'
else printf "::error::prove-served: the address '%s' is neither the channel nor the loopback of the tests\n" "$BASE" >&2; exit 2
fi
RUN="${PROVE_RUN_ID:-${GITHUB_RUN_ID:-<run-id>}}"

clean() { local s="$1"; printf '%s' "${s//[![:print:]]/?}"; }
fatal() { printf '::error::prove-served: %s\n' "$1" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
START=$SECONDS
# every gpg and gpgv call works in the private directory of the run, so nothing is written under $HOME
GNUPGHOME="$WORK/gnupg"; export GNUPGHOME; mkdir -m 700 "$GNUPGHOME"
gpg --batch --no-default-keyring --keyring "$WORK/ring.kbx" --import "$PUB" > /dev/null 2>&1 \
	|| fatal "cannot read the public key $PUB"

# the repositories of the tree, in order: <id>/<arch> for each folder that holds a repodata/repomd.xml
REPOS=()
while IFS= read -r index; do
	rel="${index#"$TREE"/}"; rel="${rel%/repodata/repomd.xml}"
	[[ "$rel" =~ ^[a-z0-9.]+/[a-z0-9_]+$ ]] || fatal "the tree holds '$(clean "$rel")', which is not a repository of the channel"
	REPOS+=("$rel")
done < <(find "$TREE" -mindepth 4 -maxdepth 4 -type f -path '*/repodata/repomd.xml' | sort)
[ "${#REPOS[@]}" -ge 1 ] || fatal "the tree has no repository: proving nothing is not a pass"

# the fixed files: the root key, the repository file of each id, the installers, the index page
FIXED=(glyndor-rpm-key.asc)
declare -A SEEN=()
for rel in "${REPOS[@]}"; do
	id="${rel%/*}"
	if [ -z "${SEEN[$id]-}" ]; then SEEN[$id]=1; FIXED+=("$id/glyndor.repo"); fi
done
if [ -d "$TREE/install" ]; then
	while IFS= read -r file; do
		name="${file##*/}"
		[[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || fatal "the tree holds an installer named '$(clean "$name")', which the channel does not serve"
		FIXED+=("install/$name")
	done < <(find "$TREE/install" -mindepth 1 -maxdepth 1 -type f | sort)
fi
if [ -f "$TREE/index.html" ]; then FIXED+=(index.html); fi

ATT=(); LAST=(); FAILS=(); WHO=''; ATTEMPT=0; CODE=''; LOC=''; REFUSAL=''
PKGS_NOW=0; PROVED_REPOS=0; PROVED_PKGS=0
declare -A PREV=()

# get <url> <out-file> <max-bytes>: one request, bounded in time and in size, never redirected. Sets CODE (the status,
# 000 when there was no answer, big when the body was over the cap) and LOC (the redirect target); returns 3 when the
# budget is spent before the request.
get() {
	local left max rc=0 out
	left=$((BUDGET - (SECONDS - START)))
	if [ "$left" -lt 1 ]; then CODE=000; LOC=''; return 3; fi
	max=$((left < 30 ? left : 30))
	out="$(curl --silent --show-error --output "$2" --write-out '%{http_code} %{redirect_url}' --user-agent glyndor-rpm --proto "$PROTO" --connect-timeout 15 --max-time "$max" --max-filesize "$3" --header 'Cache-Control: no-cache' "$1" < /dev/null 2> /dev/null)" || rc=$?
	case "$rc" in
	0) CODE="${out%% *}"; LOC="${out#"$CODE"}"; LOC="${LOC# }" ;;
	63) CODE=big; LOC='' ;;
	*) CODE=000; LOC='' ;;
	esac
	[ -n "$CODE" ] || CODE=000
	return 0
}

digest_of() { sha256sum "$1" | cut -d' ' -f1; }

# failure_for <subject> <url> <text for a body over the cap>: the failure of an answer that is not 200, read from CODE
failure_for() {
	case "$CODE" in
	404) ATT+=("$WHO$1 is not served (404)") ;;
	403) ATT+=("$WHO$1 is refused (403)") ;;
	301 | 302 | 303 | 307 | 308) ATT+=("$WHO$1 answers a redirect to $(clean "$LOC"), which is not followed") ;;
	big) ATT+=("$WHO$1 $3") ;;
	000) ATT+=("${WHO}the server never answered $2 after $ATTEMPT attempt(s)") ;;
	*) ATT+=("$WHO$1 answers $CODE") ;;
	esac
}

# refusal <path> <under>: 0 with the reason in REFUSAL when the run must never read the path, 1 when it may
refusal() {
	local p="$1" under="$2"
	REFUSAL=''
	if [[ "$p" == *[[:cntrl:]]* ]]; then REFUSAL='holds a control character'
	elif [[ "$p" == *\\* ]]; then REFUSAL='holds a backslash'
	elif [[ "/$p/" == */../* ]]; then REFUSAL='holds a ".." segment'
	elif [[ "$p" =~ ^[A-Za-z][A-Za-z0-9+.-]*:// ]]; then REFUSAL='is an absolute address'
	elif [[ "$p" == -* ]]; then REFUSAL='starts with a dash'
	elif [[ "$p" != "$under"* ]]; then REFUSAL="is not under $under"
	else return 1
	fi
	return 0
}

# reader <what> <out-file> <repo-state arguments>: the reader's output goes to <out-file>; a refusal fails the attempt
# with one line that carries the reader's reason
reader() {
	local what="$1" out="$2" reason
	shift 2
	if python3 -I "$READER" "$@" > "$out" 2> "$WORK/reader.err"; then return 0; fi
	reason="$(tail -n 1 "$WORK/reader.err")"
	reason="${reason#::error::repo-state: }"
	ATT+=("$WHO$what cannot be read: $(clean "$reason")")
	return 1
}

# load_previous <id/arch> <previous dir>: PREV gets the location and digest of each package of the previous publication.
# Returns 1 when it cannot be read, 3 when the budget is spent; with no previous index every package is new (0, empty).
load_previous() {
	local rel="$1" dir="$2" href d l
	PREV=()
	[ -e "$dir/repomd.xml" ] || return 0
	gpgv --keyring "$WORK/ring.kbx" "$dir/repomd.xml.asc" "$dir/repomd.xml" > /dev/null 2>&1 || return 1
	href="$(python3 -I "$READER" primary "$dir/repomd.xml" 2> /dev/null)" || return 1
	get "$BASE/$rel/$href" "$WORK/previous-primary.xml.gz" "$MAX_PREVIOUS" || return 3
	[ "$CODE" = 200 ] || return 1
	python3 -I "$READER" package-entries "$dir/repomd.xml" "$WORK/previous-primary.xml.gz" > "$WORK/previous" 2> /dev/null || return 1
	while IFS=$'\t' read -r d _ l _; do PREV["$l"]="$d"; done < "$WORK/previous"
	return 0
}

# check_fixed: the root key is compared with the committed key, each other file with the tree's
check_fixed() {
	local f want
	WHO=''
	for f in "${FIXED[@]}"; do
		get "$BASE/$f" "$WORK/fixed" "$MAX_FILE" || return 3
		if [ "$CODE" != 200 ]; then failure_for "$f" "$BASE/$f" 'is served with more bytes than the tree holds'; continue; fi
		if [ "$f" = glyndor-rpm-key.asc ]; then want="$PUB"; else want="$TREE/$f"; fi
		cmp -s "$WORK/fixed" "$want" || ATT+=("$f is served with other bytes than the tree holds")
	done
	[ "${#ATT[@]}" -eq 0 ]
}

# check_repo <id/arch>: one attempt at one repository. Its failures go to ATT. 0 proved, 1 not, 3 budget spent.
check_repo() {
	local rel="$1" url="$BASE/$1/repodata/repomd.xml" dir="$TREE/$1" prev="$PAIRS/previous/$1"
	local got want href digest size ehref out actual pdigest psize loc name rc
	WHO="$rel: "
	get "$url" "$WORK/repomd.xml" "$MAX_INDEX" || return 3
	if [ "$CODE" != 200 ]; then failure_for "the index at $url" "$url" 'is served with more bytes than the index says'; return 1; fi
	got="$(digest_of "$WORK/repomd.xml")"; want="$(digest_of "$dir/repodata/repomd.xml")"
	if [ "$got" != "$want" ]; then
		if [ -f "$prev/repomd.xml" ] && [ "$got" = "$(digest_of "$prev/repomd.xml")" ]; then
			ATT+=("${WHO}the index served is still the previous one after $ATTEMPT attempt(s) and $((SECONDS - START))s")
		else
			ATT+=("${WHO}the index served is not the one this run published and not the previous one either: it was never signed by us")
		fi
		return 1
	fi
	get "$url.asc" "$WORK/repomd.xml.asc" "$MAX_SIG" || return 3
	if [ "$CODE" != 200 ]; then failure_for 'the signature of the index' "$url.asc" "is served with more bytes than the cap of $MAX_SIG"; return 1; fi
	if ! gpgv --keyring "$WORK/ring.kbx" "$WORK/repomd.xml.asc" "$WORK/repomd.xml" > /dev/null 2>&1; then
		ATT+=("${WHO}the signature of the index is not signed by the channel's key"); return 1
	fi
	reader 'the index' "$WORK/primary-href" primary "$WORK/repomd.xml" || return 1
	href="$(cat "$WORK/primary-href")"
	reader 'the index' "$WORK/entries" entries "$WORK/repomd.xml" || return 1
	while IFS=$'\t' read -r digest size ehref; do
		if refusal "$ehref" repodata/; then ATT+=("${WHO}the index declares the path \"$ehref\", which $REFUSAL"); fi
	done < "$WORK/entries"
	[ "${#ATT[@]}" -eq 0 ] || return 1
	while IFS=$'\t' read -r digest size ehref; do
		size=$((10#$size))
		out="$WORK/entry"
		if [ "$ehref" = "$href" ]; then out="$WORK/primary.xml.gz"; fi
		get "$BASE/$rel/$ehref" "$out" $((size + 1)) || return 3
		if [ "$CODE" != 200 ]; then failure_for "$ehref" "$BASE/$rel/$ehref" 'is served with more bytes than the index says'; continue; fi
		actual="$(stat -c %s "$out")"
		if [ "$actual" -ne "$size" ]; then ATT+=("${WHO}$ehref is served with $actual bytes and the index says $size"); continue; fi
		got="$(digest_of "$out")"
		if [ "$got" != "$digest" ]; then ATT+=("${WHO}$ehref has another digest: the index says $digest, the server served $got"); fi
	done < "$WORK/entries"
	[ "${#ATT[@]}" -eq 0 ] || return 1
	reader 'the primary metadata' "$WORK/packages" package-entries "$WORK/repomd.xml" "$WORK/primary.xml.gz" || return 1
	while IFS=$'\t' read -r pdigest psize loc name; do
		if refusal "$loc" Packages/; then ATT+=("${WHO}the primary metadata declares the location \"$loc\", which $REFUSAL"); fi
	done < "$WORK/packages"
	[ "${#ATT[@]}" -eq 0 ] || return 1
	rc=0; load_previous "$rel" "$prev" || rc=$?
	if [ "$rc" -eq 3 ]; then return 3; fi
	if [ "$rc" -ne 0 ]; then
		PREV=()
		printf '::warning::prove-served: %s: the previous publication cannot be read, so every package of this repository is checked instead\n' "$rel" >&2
	fi
	# PKGS_NOW counts the packages this run added or changed and proved; the others are the previous publication's bytes
	PKGS_NOW=0
	while IFS=$'\t' read -r pdigest psize loc name; do
		if [ "${PREV[$loc]-}" = "$pdigest" ]; then continue; fi
		psize=$((10#$psize))
		get "$BASE/$rel/$loc" "$WORK/package.rpm" $((psize + 1)) || return 3
		if [ "$CODE" != 200 ]; then failure_for "$loc" "$BASE/$rel/$loc" 'is served with more bytes than the primary metadata says'; continue; fi
		got="$(digest_of "$WORK/package.rpm")"
		if [ "$got" != "$pdigest" ]; then ATT+=("${WHO}$loc has another digest: the primary metadata says $pdigest, the server served $got")
		else PKGS_NOW=$((PKGS_NOW + 1)); fi
	done < "$WORK/packages"
	[ "${#ATT[@]}" -eq 0 ]
}

pause() { # the delay, shortened to what is left of the budget
	local left=$((BUDGET - (SECONDS - START))) d="$DELAY"
	[ "$d" -le "$left" ] || d="$left"
	[ "$d" -le 0 ] || sleep "$d"
}

# prove_unit <check> [<argument>]: the check up to ATTEMPTS times. 0 proved, 1 failed (LAST holds its failures), 3 budget spent
prove_unit() {
	local check="$1" attempt rc
	shift
	LAST=()
	for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
		ATTEMPT=$attempt; ATT=(); rc=0
		"$check" "$@" || rc=$?
		case "$rc" in
		0) return 0 ;;
		3) return 3 ;;
		esac
		LAST=("${ATT[@]}")
		if [ "$attempt" -lt "$ATTEMPTS" ]; then pause; fi
	done
	return 1
}

# unit <label> <check> [<argument>]: proves one unit and records its failures. 3 when the budget ran out.
unit() {
	local label="$1" rc=0
	shift
	prove_unit "$@" || rc=$?
	case "$rc" in
	0) return 0 ;;
	1) FAILS+=("${LAST[@]}"); return 1 ;;
	*)
		FAILS+=("${LAST[@]}")
		FAILS+=("the ${BUDGET}s budget ran out after $((SECONDS - START))s, before $label was proved")
		return 3
		;;
	esac
}

rc=0
unit 'the fixed files' check_fixed || rc=$?
if [ "$rc" -ne 3 ]; then
	for rel in "${REPOS[@]}"; do
		rc=0
		unit "$rel" check_repo "$rel" || rc=$?
		if [ "$rc" -eq 3 ]; then break; fi
		if [ "$rc" -eq 0 ]; then
			PROVED_REPOS=$((PROVED_REPOS + 1)); PROVED_PKGS=$((PROVED_PKGS + PKGS_NOW))
		fi
	done
fi

if [ "${#FAILS[@]}" -gt 0 ]; then
	for line in "${FAILS[@]}"; do printf '::error::prove-served: %s\n' "$line" >&2; done
	printf '::error::prove-served: to recover from this run: gh workflow run recover.yml --repo Glyndor/rpm -f run_id=%s\n' "$RUN" >&2
	exit 1
fi
printf 'proved %d repository index(es) and %d package(s) this run added or changed, as they are served at %s\n' "$PROVED_REPOS" "$PROVED_PKGS" "$BASE"
