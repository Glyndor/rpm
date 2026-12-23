#!/usr/bin/env bash
#
# No job of this repository holds a token that can write. Cancelling the other runs
# of a commit, labelling, commenting and pushing all need a write scope, and a job
# that holds one while it runs code the pull request controls hands the pull request
# that scope. Nothing here needs it: every check reads the tree and reports a result.
#
# The permissions that count are the effective ones, not the ones a job names:
#
#   * `write-all` is every write scope;
#   * a job with no `permissions:` of its own inherits the workflow's, and a workflow
#     with none inherits whatever the repository default is, which may be write;
#   * a reusable workflow is judged by its own file, and the caller by its.
#
# So every workflow declares its permissions at the top, each job that declares its
# own does so with read scopes only, and anything else is a failure. There is no list
# of exceptions: the exceptions are listed by workflow and scope, and only for workflows
# that run on main and never on a pull request.
#
# For the same reason nothing here cancels another run. A job that cancels the other
# runs of a commit needs `actions: write`, and a list of the workflows it may cancel
# would have to keep every security analysis (CodeQL, dependency audits, the secret
# scan, DCO) out of it. This repository has no such job: a failed cheap check skips
# the suite through `needs`, and `gate` reports the failure. The second rule below
# fails if a workflow or a script starts one, so adding it means changing this test
# together with the list of what may be cancelled and a test of that list.
#
# The rule is run over planted workflows first, each with the one way round it and a
# passing twin, and then over this repository.
#
# Requires: python3 with PyYAML.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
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

# One line per offence in the workflows of the directory $1.
audit() { # $1=workflows dir
	python3 -I - "$1" <<'PY'
import glob
import os
import sys

import yaml


def scopes(value):
    """The write scopes a `permissions:` value grants, or None when it is not declared."""
    if value is None:
        return None
    if isinstance(value, str):
        return {"write-all"} if value == "write-all" else set() if value == "read-all" else {f"unreadable: {value}"}
    if isinstance(value, dict):
        return {f"{k}: {v}" for k, v in value.items() if v not in ("read", "none")}
    return {f"unreadable: {value!r}"}


ALLOWED = {
    ("scheduled-retry.yml", "actions: write"),
    ("scheduled-retry.yml", "issues: write"),
    ("key-expiry.yml", "issues: write"),
    ("dependabot-merge.yml", "contents: write"),
    ("dependabot-merge.yml", "issues: write"),
}

files = sorted(glob.glob(os.path.join(sys.argv[1], "*.y*ml")))
if not files:
    print("no workflow was read, so nothing was judged")
for path in files:
    name = os.path.basename(path)
    with open(path) as fh:
        spec = yaml.safe_load(fh) or {}
    top = scopes(spec.get("permissions"))
    if top is None:
        print(f"{name}: the workflow declares no permissions, so it inherits the repository default")
        top = set()
    for scope in sorted(top):
        print(f"{name}: the workflow grants {scope}")
    for job_id, job in (spec.get("jobs") or {}).items():
        own = scopes(job.get("permissions")) if isinstance(job, dict) else None
        for scope in sorted(own or ()):
            if (name, scope) not in ALLOWED:
                print(f"{name}: job {job_id} grants {scope}")
PY
}

plant() { # <name> <workflow text>
	mkdir -p "$WORK/$1"
	printf '%s\n' "$2" > "$WORK/$1/w.yml"
	echo "$WORK/$1"
}

check "read-only workflow and job pass" "" "$(audit "$(plant ok 'permissions:
  contents: read
jobs:
  j:
    permissions:
      contents: read
    runs-on: x
    steps: []')")"
check "an empty permissions block passes" "" "$(audit "$(plant empty 'permissions: {}
jobs:
  j: {runs-on: x}')")"
check "write-all on the workflow is reported" "w.yml: the workflow grants write-all" "$(audit "$(plant wa 'permissions: write-all
jobs:
  j: {runs-on: x}')")"
check "actions: write on a job is reported" "w.yml: job j grants actions: write" "$(audit "$(plant job 'permissions:
  contents: read
jobs:
  j:
    permissions:
      contents: read
      actions: write
    runs-on: x')")"
check "the listed scope in another workflow is still reported" "w.yml: job j grants issues: write" "$(audit "$(plant other 'permissions: {}
jobs:
  j:
    permissions:
      issues: write
    runs-on: x')")"
check "write-all on a job is reported" "w.yml: job j grants write-all" "$(audit "$(plant jwa 'permissions:
  contents: read
jobs:
  j:
    permissions: write-all
    runs-on: x')")"
check "a write scope on the workflow, inherited by every job, is reported once, at the workflow" \
	"w.yml: the workflow grants contents: write" "$(audit "$(plant inherit 'permissions:
  contents: write
jobs:
  j: {runs-on: x}')")"
check "a workflow with no permissions is reported" \
	"w.yml: the workflow declares no permissions, so it inherits the repository default" "$(audit "$(plant none 'jobs:
  j: {runs-on: x}')")"
check "a scope written as something unreadable is reported" "w.yml: the workflow grants unreadable: ['x']" "$(audit "$(plant odd 'permissions: [x]
jobs:
  j: {runs-on: x}')")"
check "a directory with no workflow is not a pass: nothing was read" "no workflow was read, so nothing was judged" "$(audit "$WORK/missing")"

# One line per file under $1 that cancels a run.
cancels() { # $1=directory
	grep -rnEI 'gh[[:space:]]+run[[:space:]]+cancel|actions/runs/[^[:space:]]*/cancel|cancel-workflow|force-cancel' "$1" 2>/dev/null \
		| cut -d: -f1 | sort -u | sed "s|^$1/||" || true
}
mkdir -p "$WORK/c/a" "$WORK/c/b"
# shellcheck disable=SC2016 # the text of a workflow, with `$ID` meant literally
printf 'steps:\n  - run: gh run cancel "$ID"\n' > "$WORK/c/a/w.yml"
printf 'steps:\n  - run: gh api -X POST repos/o/r/actions/runs/1/cancel\n' > "$WORK/c/b/w.yml"
printf 'steps:\n  - run: echo cancelled by nobody\n' > "$WORK/c/b/ok.yml"
check "a workflow that runs gh run cancel is reported" "a/w.yml" "$(cancels "$WORK/c" | grep '^a/')"
check "a call of the cancel endpoint is reported" "b/w.yml" "$(cancels "$WORK/c" | grep '^b/')"
check "a file that only says the word is not" "0" "$(cancels "$WORK/c" | grep -c 'ok.yml' || true)"
check "nothing in this repository cancels a run" "" "$(cancels "$HERE/.github"; cancels "$HERE/scripts")"

real="$(audit "$HERE/.github/workflows")"
check "no workflow of this repository holds a write scope" "" "$real"

# The retry job holds a write token, and it is woken by runs it does not own. Its guard is its first
# step, reads the event only through env, and every later step reads the guard's output first.
guard() { # $1=workflow file
	python3 -I - "$1" <<'PY'
import sys

import yaml

spec = yaml.safe_load(open(sys.argv[1])) or {}
job = (spec.get("jobs") or {}).get("retry") or {}
steps = job.get("steps") or []
problems = []
if "if" in job:
    problems.append("the job carries a job-level if")
if not steps or steps[0].get("id") != "guard" or "uses" in steps[0]:
    problems.append("the first step is not the guard")
for number, step in enumerate(steps, 1):
    if "${{" in str(step.get("run", "")):
        problems.append(f"step {number} interpolates an expression into run")
    if "if" in step:
        problems.append(f"step {number} carries an if")
if not [s for s in steps[1:] if (s.get("env") or {}).get("GO") == "${{ steps.guard.outputs.go }}"
        and "$GO" in str(s.get("run", ""))]:
    problems.append("no step after the guard reads its output")
print("; ".join(problems))
PY
}
check "the retry job is guarded by its first step, and every later step reads the guard" "" \
	"$(guard "$HERE/.github/workflows/scheduled-retry.yml")"
retry_job() { # <step lines>
	printf 'jobs:\n  retry:\n    runs-on: x\n    steps:\n%s\n' "$1"
}
# shellcheck disable=SC2016 # the text of a workflow, with the expressions meant literally
guard_step='      - id: guard
        env: {EVENT_NAME: "${{ github.event_name }}"}
        run: echo "$EVENT_NAME"'
# shellcheck disable=SC2016 # the text of a workflow, with the expression meant literally
script_step='      - env: {GO: "${{ steps.guard.outputs.go }}"}
        run: |
          [ "$GO" = true ] || exit 0'
check "a guard that reads an event in run is reported" "step 1 interpolates an expression into run" \
	"$(guard "$(plant guard-run "$(retry_job "      - id: guard
        run: echo \"\${{ github.event.workflow_run.head_branch }}\"
$script_step")")/w.yml")"
check "a checkout before the guard is reported" "the first step is not the guard" \
	"$(guard "$(plant checkout-first "$(retry_job "      - uses: actions/checkout@x
$guard_step
$script_step")")/w.yml")"
check "a script step that does not read the guard is reported" "no step after the guard reads its output" \
	"$(guard "$(plant no-read "$(retry_job "$guard_step
      - run: bash ./s.sh")")/w.yml")"
check "a planted guard that passes its checks is not reported" "" \
	"$(guard "$(plant good "$(retry_job "$guard_step
$script_step")")/w.yml")"

# The guard's run block as it ships, run with each event's values in its environment: a
# scheduled or manual run continues only from the default branch; a run that another
# workflow woke continues only when it is a scheduled run of this repository on the default
# branch; and nothing continues while the default branch is not known.
python3 -I - "$HERE/.github/workflows/scheduled-retry.yml" > "$WORK/guard.sh" <<'PY'
import sys

import yaml

steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["retry"]["steps"]
print(steps[0]["run"])
PY
guard_go() { # <event> <ref> <default branch> <run's event> <run's branch> <run's repository>
	local out="$WORK/guard.out"
	: > "$out"
	env -i PATH="$PATH" GITHUB_OUTPUT="$out" EVENT_NAME="$1" REF="$2" REPO=o/r \
		DEFAULT_BRANCH="$3" WR_EVENT="$4" WR_BRANCH="$5" WR_REPO="$6" bash -e "$WORK/guard.sh" >/dev/null 2>&1
	sed -n 's/^go=//p' "$out"
}
check "a scheduled run on the default branch continues" "true" "$(guard_go schedule refs/heads/main main "" "" "")"
check "a manual run on the default branch continues" "true" "$(guard_go workflow_dispatch refs/heads/main main "" "" "")"
check "a manual run on another branch stops" "false" "$(guard_go workflow_dispatch refs/heads/feature main "" "" "")"
check "a scheduled run on another branch stops" "false" "$(guard_go schedule refs/heads/feature main "" "" "")"
check "a manual run with no ref stops" "false" "$(guard_go workflow_dispatch "" main "" "" "")"
check "a manual run with no default branch known stops" "false" "$(guard_go workflow_dispatch refs/heads/main "" "" "" "")"
check "a scheduled run with no default branch known stops" "false" "$(guard_go schedule refs/heads/main "" "" "" "")"
check "a run another workflow woke, with no default branch known, stops though its values match" "false" \
	"$(guard_go workflow_run refs/heads/main "" schedule "" o/r)"
check "a run another workflow woke, scheduled on the default branch of this repository, continues" "true" \
	"$(guard_go workflow_run refs/heads/main main schedule main o/r)"
check "a run another workflow woke on a push stops" "false" "$(guard_go workflow_run refs/heads/main main push main o/r)"
check "a run another workflow woke from a fork stops" "false" "$(guard_go workflow_run refs/heads/main main schedule main fork/r)"
check "an event the pass does not handle stops" "false" "$(guard_go push refs/heads/main main "" "" "")"

echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
