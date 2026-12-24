#!/usr/bin/env bash
#
# check-recovery-run.sh accepts the id of a finished publication of this repository from main, and nothing else, and
# names the artifact of the earliest attempt that kept its index pairs. gh is a stand-in on PATH that answers the run
# record and the artifact list the case sets, and records what it was asked.
#
# Requires: bash.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$HERE/scripts/publish/check-recovery-run.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
	*artifacts*)
		[ -z "${GH_FAIL_ART:-}" ] || { echo "gh: HTTP 500" >&2; exit 1; }
		printf '%s\n' "$GH_ARTIFACTS" ;;
	*git/ref/heads/main*)
		[ -z "${GH_FAIL_MAIN:-}" ] || { echo "gh: HTTP 500" >&2; exit 1; }
		printf '%s\n' "$GH_MAIN_SHA" ;;
	*git/ref/tags/main*)
		case "${GH_TAG:-absent}" in
			absent) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
			exists) printf '%s\n' "$GH_MAIN_SHA" ;;
			fails) echo "gh: HTTP 500" >&2; exit 1 ;;
		esac ;;
	*compare/*)
		[ -z "${GH_FAIL_CMP:-}" ] || { echo "gh: HTTP 500" >&2; exit 1; }
		printf '%s\n' "${GH_COMPARE:-ahead}" ;;
	*)
		[ -z "${GH_FAIL:-}" ] || { echo "gh: HTTP 404" >&2; exit 1; }
		printf '%s\n' "$GH_ANSWER" ;;
esac
SH
chmod 755 "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" GH_LOG="$WORK/gh.log" REPO=Glyndor/rpm
SHA_RUN="$(printf 'a%.0s' {1..40})" SHA_MAIN="$(printf 'b%.0s' {1..40})"
# answer <path> <branch> <event> <repository> <status> <head sha>: an empty argument 1 to 5 takes its default; a sixth
# argument is taken as it is, so an empty one is an empty commit
# the six fields come joined by the unit separator (jq's join("\u001f")), so an empty field stays empty
answer() { printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s' "${1:-.github/workflows/publish.yml}" "${2:-main}" "${3:-workflow_dispatch}" "${4:-Glyndor/rpm}" "${5:-completed}" "${6-$SHA_RUN}"; }
run() { local rc=0; : > "$GH_LOG"; : > "$WORK/out.env"; bash "$SCRIPT" "$@" "$WORK/out.env" > "$WORK/last.out" 2>&1 || rc=$?; echo "$rc"; }
says() { grep -c -F -- "$1" "$WORK/last.out" || true; }

export GH_ANSWER GH_ARTIFACTS GH_MAIN_SHA="$SHA_MAIN" GH_TAG=absent GH_COMPARE=ahead
GH_ANSWER="$(answer)"
GH_ARTIFACTS=$'index-pairs-1\tfalse\nindex-pairs-2\tfalse'
check "a finished publication started by hand from main is accepted, that run is the one asked about, and the first attempt's artifact is named" "0 1 1" \
	"$(run 123) $(grep -c '^api repos/Glyndor/rpm/actions/runs/123 --jq ' "$GH_LOG") $(grep -c '^artifact=index-pairs-1$' "$WORK/out.env")"
GH_ANSWER="$(answer .github/workflows/tests.yml)"
check "a run of another workflow is refused" "1 1" "$(run 123) $(says 'is not a publication')"
GH_ANSWER="$(answer '' feature)"
check "a run of another branch is refused" "1 1" "$(run 123) $(says 'did not run on main')"
GH_ANSWER="$(answer '' '' '' someone/rpm)"
check "a run of another repository is refused" "1 1" "$(run 123) $(says 'did not run on main')"
GH_ANSWER="$(answer '' '' pull_request)"
check "a run started by a pull request is refused" "1 1" "$(run 123) $(says 'which a publication is not')"
GH_ANSWER="$(answer '' '' '' '' in_progress)"
check "a run that is not finished is refused" "1 1" "$(run 123) $(says 'still running is not recovered from')"
GH_ANSWER="$(answer)"
ids="" want=""
# shellcheck disable=SC2016 # the command substitution is text, and has to reach the script as text
for bad in "" 0 12a "1/../2" "123 456" '$(id)'; do
	ids="$ids $(run "$bad") $(grep -c . "$GH_LOG" || true)"; want="$want 2 0"
done
check "every malformed id is refused with status 2 before gh is asked" "$want" "$ids"

# the artifact of the earliest attempt that kept its pairs
GH_ARTIFACTS=$'index-pairs-2\tfalse'
check "only the second attempt kept its pairs: the second is named" "0 1" "$(run 123) $(grep -c '^artifact=index-pairs-2$' "$WORK/out.env")"
GH_ARTIFACTS=""
check "no attempt kept its pairs: refused, and nothing is named" "1 1 0" \
	"$(run 123) $(says 'kept no index-pairs artifact') $(grep -c . "$WORK/out.env" || true)"
GH_ARTIFACTS=$'index-pairs-1x\tfalse\nindex-pairs-\tfalse\nindex-pairs-2\tfalse'
check "a name that is not index-pairs-<attempt> is ignored" "0 1" "$(run 123) $(grep -c '^artifact=index-pairs-2$' "$WORK/out.env")"
GH_ARTIFACTS=$'index-pairs-1\tfalse\nindex-pairs-1\tfalse'
check "two artifacts of the same attempt are refused, and nothing is named" "1 1 0" \
	"$(run 123) $(says 'more than one artifact of attempt 1') $(grep -c . "$WORK/out.env" || true)"
GH_ARTIFACTS=$'index-pairs-1\ttrue\nindex-pairs-2\tfalse'
check "an expired artifact cannot be downloaded and is not named" "0 1" "$(run 123) $(grep -c '^artifact=index-pairs-2$' "$WORK/out.env")"
GH_ARTIFACTS=""; export GH_FAIL_ART=1
check "a listing of the artifacts that fails is refused" "1 1" "$(run 123) $(says 'cannot list the artifacts of run 123')"
unset GH_FAIL_ART

GH_ARTIFACTS=$'index-pairs-01\tfalse'
check "an artifact with a leading zero is refused loudly, and nothing is named" "1 1 0" \
	"$(run 123) $(says 'leading zero') $(grep -c . "$WORK/out.env" || true)"
GH_ARTIFACTS=$'index-pairs-1\tfalse\nindex-pairs-01\tfalse'
check "an attempt named with and without its leading zero is refused, and nothing is named" "1 1 0" \
	"$(run 123) $(says 'leading zero') $(grep -c . "$WORK/out.env" || true)"
GH_ARTIFACTS=$'index-pairs-99999999999999999999\tfalse'
check "a number too long to be an attempt is ignored: with nothing else, the run kept no index pairs" "1 1" \
	"$(run 123) $(says 'kept no index-pairs artifact')"
GH_ARTIFACTS=$'index-pairs-10\tfalse\nindex-pairs-2\tfalse'
check "attempts 2 and 10 are compared as numbers: the second attempt is named" "0 1" "$(run 123) $(grep -c '^artifact=index-pairs-2$' "$WORK/out.env")"

# the commit of the run is in the history of main: the branch is at it or ahead of it
GH_ARTIFACTS=$'index-pairs-1\tfalse'
GH_ANSWER="$(answer)"
check "compare answers ahead: accepted, and the compare asks about the run's commit and main's" "0 1" \
	"$(run 123) $(grep -c -F -- "api repos/Glyndor/rpm/compare/$SHA_RUN...$SHA_MAIN --jq .status" "$GH_LOG")"
GH_COMPARE=identical
check "compare answers identical: accepted" "0 1" "$(run 123) $(grep -c '^artifact=index-pairs-1$' "$WORK/out.env")"
GH_COMPARE=behind
check "compare answers behind: refused, and the message names the commit" "1 1" \
	"$(run 123) $(says "run 123 ran on commit $SHA_RUN, which is not in the history of main")"
GH_COMPARE=diverged
check "compare answers diverged: refused" "1 1" "$(run 123) $(says 'which is not in the history of main')"
GH_COMPARE=ahead
export GH_FAIL_CMP=1
check "the compare call fails: exit 1, and nothing is written" "1 1 0" \
	"$(run 123) $(says 'cannot compare run 123') $(grep -c . "$WORK/out.env" || true)"
unset GH_FAIL_CMP

export GH_FAIL_MAIN=1
check "reading the branch main fails: exit 1" "1 1" "$(run 123) $(says 'cannot read the branch main of Glyndor/rpm')"
unset GH_FAIL_MAIN
GH_MAIN_SHA="${SHA_MAIN%?}"
check "the branch main answers 39 characters: exit 1" "1 1" "$(run 123) $(says 'the branch main of Glyndor/rpm has no usable commit')"
GH_MAIN_SHA="$(printf 'B%.0s' {1..40})"
check "the branch main answers an uppercase commit: exit 1" "1 1" "$(run 123) $(says 'the branch main of Glyndor/rpm has no usable commit')"
GH_MAIN_SHA="$SHA_MAIN"

GH_TAG=exists
check "a tag named main exists: refused with the tag message, and no artifact is listed" "1 1 0" \
	"$(run 123) $(says 'a tag named main exists in Glyndor/rpm') $(grep -c artifacts "$GH_LOG" || true)"
GH_TAG=fails
check "the tag lookup fails with HTTP 500: exit 1" "1 1" "$(run 123) $(says 'cannot tell whether a tag named main exists')"
GH_TAG=absent
check "the tag lookup answers 404: the run goes on" "0 1" "$(run 123) $(grep -c '^artifact=index-pairs-1$' "$WORK/out.env")"

# the temporary file of the tag lookup is removed when the script ends
mkdir -p "$WORK/tt"; export TMPDIR="$WORK/tt"; unset RUNNER_TEMP
GH_TAG=fails
check "the temporary file of the tag lookup is removed" "1 0" "$(run 123) $(find "$WORK/tt" -mindepth 1 | wc -l | tr -d ' ')"
unset TMPDIR; GH_TAG=absent

ok=""
for sha in "" "$(printf 'a%.0s' {1..39})" "$(printf 'a%.0s' {1..39})A"; do
	GH_ANSWER="$(answer '' '' '' '' '' "$sha")"
	ok="${ok:+$ok }$(run 123) $(says 'run 123 has no usable commit')"
done
check "a run whose commit is empty, 39 characters, or 40 with an uppercase letter is refused" "1 1 1 1 1 1" "$ok"
GH_ANSWER="$(answer)"

GH_ANSWER="$(answer '' feature)"
check "a run of another branch is still refused first, with none of the three new calls" "1 1 0" \
	"$(run 123) $(says 'did not run on main') $(grep -c -E 'git/ref|compare/' "$GH_LOG" || true)"
GH_ANSWER="$(answer)"
GH_ARTIFACTS=$'index-pairs-1\tfalse\nindex-pairs-2\tfalse'

# a run that is on no branch (GitHub answers null for head_branch): the branch is empty, and the event is not read as the branch
GH_ANSWER="$(printf '%s\x1f\x1f%s\x1f%s\x1f%s\x1f%s' .github/workflows/publish.yml workflow_dispatch Glyndor/rpm completed "$SHA_RUN")"
check "a run whose head_branch is null is refused as a run on no branch, and the event is not taken for the branch" "1 1 0" \
	"$(run 123) $(says 'is not on a branch') $(says 'it ran on workflow_dispatch')"
GH_ANSWER="$(answer)"

# the fake gh does not run --jq, so the filter itself is read from the log: the six fields come joined by the unit separator
GH_ANSWER="$(answer)"
check "the run record is asked for its six fields joined by the unit separator" 1 "$(run 123 >/dev/null; grep -c -F 'join("\u001f")' "$GH_LOG" || true)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
