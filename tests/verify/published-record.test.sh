#!/usr/bin/env bash
#
# scripts/verify/published-record.sh: the rule a line of config/published.txt answers to, which the order check and the
# recovery both read it by. Also that both scripts source this file and keep no copy of the rule.
# Requires: bash.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/scripts/verify/published-record.sh"
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
ok() { if record_line_ok "$@"; then echo 0; else echo 1; fi; } # the status of the rule, as a word the cases compare
SHA="$(printf 'a%.0s' {1..64})"

check "a new line with nothing after it is accepted" 0 "$(ok new "" "")"
check "a new line that carries a revision is refused" 1 "$(ok new 1790000000 "")"
check "a new line that carries a sha256 is refused" 1 "$(ok new "" "$SHA")"
check "a new line with anything after it is refused" 1 "$(ok new "" "" extra)"
check "a published line with a 10-digit revision and a sha256 is accepted" 0 "$(ok published 1790000000 "$SHA")"
check "a revision of 9 digits is accepted" 0 "$(ok published 100000000 "$SHA")"
check "a revision of 11 digits is accepted" 0 "$(ok published 10000000000 "$SHA")"
check "a revision of 8 digits is refused" 1 "$(ok published 10000000 "$SHA")"
check "a revision of 12 digits is refused" 1 "$(ok published 100000000000 "$SHA")"
check "a revision that is not a number is refused" 1 "$(ok published notanumber "$SHA")"
check "a sha256 of 63 hex is refused" 1 "$(ok published 1790000000 "$(printf 'a%.0s' {1..63})")"
check "a sha256 of 65 hex is refused" 1 "$(ok published 1790000000 "$(printf 'a%.0s' {1..65})")"
check "a sha256 in uppercase is refused" 1 "$(ok published 1790000000 "$(printf 'A%.0s' {1..64})")"
check "a sha256 with a character that is not hex is refused" 1 "$(ok published 1790000000 "$(printf 'g%.0s' {1..64})")"
check "a published line with nothing after its sha256 is accepted" 0 "$(ok published 1790000000 "$SHA" "")"
check "a published line with anything after its sha256 is refused" 1 "$(ok published 1790000000 "$SHA" extra)"
check "a state that is neither new nor published is refused" 1 "$(ok maybe "" "")"
check "a line with no state is refused" 1 "$(ok "" "" "")"

# both readers source this file, and neither keeps a copy of the rule
for f in scripts/verify/check-release-order.sh scripts/publish/recover.sh; do
	check "$f sources the shared rule" 1 "$([ "$(grep -cF 'scripts/verify/published-record.sh' "$HERE/$f")" -ge 1 ] && echo 1 || echo 0)"
	check "$f has no copy of the rule" 0 "$(grep -cE '0-9a-f\]\{64\}|record_line_ok\(\)' "$HERE/$f")"
done

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
