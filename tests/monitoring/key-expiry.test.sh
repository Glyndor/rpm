#!/usr/bin/env bash
#
# A key that expires within thirty days is written in an issue; one that does not is not. The keys
# are made here, in a temporary keyring, and a stand-in for gh records the writes.
#
# The guard of key-expiry.yml is run over each event as it ships: only a scheduled or manual run of the
# default branch goes on to the script.
#
# Requires: bash, gpg, python3 with PyYAML.
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$HERE/scripts/monitoring/key-expiry.sh"
WORK="$(mktemp -d)"
trap 'GNUPGHOME="$WORK/gpg" gpgconf --kill all 2>/dev/null || true; rm -rf "$WORK"' EXIT
pass=0
fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		pass=$((pass + 1))
		echo "ok    $1"
	else
		fail=$((fail + 1))
		echo "FAIL  $1"
		echo "        expected: $2"
		echo "        actual:   $3"
	fi
}

mkdir -p "$WORK/bin" "$WORK/gpg"
chmod 700 "$WORK/gpg"
cat >"$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
filter=.
url=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	case "${args[i]}" in
	--jq) filter="${args[i + 1]}" ;;
	repos/*) url="${args[i]}" ;;
	esac
done
case "$1 $2" in
"api "*)
	case "$url" in
	*/comments*) [ -z "${COMMENTS:-}" ] || jq -r "$filter" "$COMMENTS" ;;
	*) [ -z "${ISSUES:-}" ] || jq "$filter" "$ISSUES" ;;
	esac
	;;
"issue create" | "issue comment" | "issue reopen")
	echo "$*" >>"$DONE"
	[ "$2" != create ] || echo https://github.com/o/r/issues/3
	;;
*) exit 1 ;;
esac
GH
chmod +x "$WORK/bin/gh"

key() { # <name> <expiry>
	GNUPGHOME="$WORK/gpg" gpg --batch --quiet --passphrase '' --quick-generate-key "$1@example.invalid" ed25519 sign "$2" 2>/dev/null
	GNUPGHOME="$WORK/gpg" gpg --armor --export "$1@example.invalid" >"$WORK/$1.asc"
}
go() { # <file> [issues file] [comments file]
	: >"$WORK/done"
	PATH="$WORK/bin:$PATH" DONE="$WORK/done" ISSUES="${2:-}" COMMENTS="${3:-}" REPO=o/r bash "$SCRIPT" "$1" >"$WORK/out" 2>&1 && rc=0 || rc=$?
}
written() { grep -c 'issue create' "$WORK/done" || true; }

key never never
key far 90d
key near 10d
echo nonsense >"$WORK/bad.asc"

go "$WORK/never.asc"
check "a key with no expiry passes" "0 0" "$rc $(written)"
go "$WORK/far.asc"
check "a key ninety days out passes" "0 0" "$rc $(written)"
go "$WORK/near.asc"
check "a key ten days out is written down" "0 1" "$rc $(written)"
line="$(grep -o -- '- .*' < "$WORK/out")"
issue() { # <state> <body>
	jq -n --arg s "$1" --arg b "$2" '[{number:3,title:"A published signing key has expired or is about to",user:{login:"github-actions[bot]"},state:$s,body:$b}]'
}
issue open "text" >"$WORK/same.json"
jq -n --arg b "$line" '[{user:{login:"github-actions[bot]"},body:$b}]' >"$WORK/mine.json"
go "$WORK/near.asc" "$WORK/same.json" "$WORK/mine.json"
check "what the issue already says is not written again" "0" "$(grep -c . "$WORK/done" || true)"
issue closed older >"$WORK/closed.json"
go "$WORK/near.asc" "$WORK/closed.json"
check "a closed issue is reopened and commented, not doubled" "1 1 0" "$(grep -c 'issue reopen 3' "$WORK/done") $(grep -c 'issue comment 3' "$WORK/done") $(written)"
jq -n --arg b "$line" '[{user:{login:"outsider"},body:$b}]' >"$WORK/comments.json"
go "$WORK/near.asc" "$WORK/closed.json" "$WORK/comments.json"
check "the line said by someone else counts for nothing" "1" "$(grep -c 'issue comment 3' "$WORK/done" || true)"
issue open "$line" >"$WORK/edited.json"
jq -n --arg b "$line" '[{user:{login:"github-actions[bot]"},created_at:"a",updated_at:"b",body:$b}]' >"$WORK/reworked.json"
go "$WORK/near.asc" "$WORK/edited.json" "$WORK/reworked.json"
check "neither the body nor an edited comment counts" "1" "$(grep -c 'issue comment 3' "$WORK/done" || true)"
go "$WORK/bad.asc"
check "a file with no key is an error and not a pass" "0" "$([ "$rc" != 0 ] && echo 0 || echo 1)"

# The guard's run block as it ships, run with each event's values in its environment: a schedule or a
# manual run continues only from the default branch, and an unknown default branch stops everything.
WORKFLOW="$HERE/.github/workflows/key-expiry.yml"
python3 -I -c '
import sys

import yaml

steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["key-expiry"]["steps"]
print(steps[0]["run"])
' "$WORKFLOW" > "$WORK/guard.sh"
guard_go() { # <event> <ref> <default branch>
	local out="$WORK/guard.out"
	: >"$out"
	env -i PATH="$PATH" GITHUB_OUTPUT="$out" EVENT_NAME="$1" REF="$2" REPO=o/r DEFAULT_BRANCH="$3" \
		bash -e "$WORK/guard.sh" >/dev/null 2>&1
	sed -n 's/^go=//p' "$out"
}
check "a scheduled run on the default branch continues" "true" "$(guard_go schedule refs/heads/main main)"
check "a manual run on the default branch continues" "true" "$(guard_go workflow_dispatch refs/heads/main main)"
check "a manual run on another branch stops" "false" "$(guard_go workflow_dispatch refs/heads/feature main)"
check "a scheduled run on another branch stops" "false" "$(guard_go schedule refs/heads/feature main)"
check "an empty default branch stops a scheduled run" "false" "$(guard_go schedule refs/heads/main "")"
check "an empty default branch stops a manual run" "false" "$(guard_go workflow_dispatch refs/heads/main "")"
check "any other event stops" "false" "$(guard_go push refs/heads/main main)"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
