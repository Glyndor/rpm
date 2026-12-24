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
	*)
		[ -z "${GH_FAIL:-}" ] || { echo "gh: HTTP 404" >&2; exit 1; }
		printf '%s\n' "$GH_ANSWER" ;;
esac
SH
chmod 755 "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" GH_LOG="$WORK/gh.log" REPO=Glyndor/rpm
answer() { printf '%s\t%s\t%s\t%s\t%s' "${1:-.github/workflows/publish.yml}" "${2:-main}" "${3:-workflow_dispatch}" "${4:-Glyndor/rpm}" "${5:-completed}"; }
run() { local rc=0; : > "$GH_LOG"; : > "$WORK/out.env"; bash "$SCRIPT" "$@" "$WORK/out.env" > "$WORK/last.out" 2>&1 || rc=$?; echo "$rc"; }
says() { grep -c -F -- "$1" "$WORK/last.out" || true; }

export GH_ANSWER GH_ARTIFACTS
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

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
