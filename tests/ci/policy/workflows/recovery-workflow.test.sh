#!/usr/bin/env bash
#
# The shape of .github/workflows/recover.yml, which no pull request runs: by hand, from main, in the environment
# publish, with the bucket and purge credentials and no signing key, and each of its ties to publish.yml held as a test.
# Each rule is shown to fail on a planted copy of the workflow before the real one is read.
# Requires: python3 with yaml.
# shellcheck disable=SC2016 # the patterns are the literal text of the workflow
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
RECOVER="$HERE/.github/workflows/recover.yml"
PUBLISH="$HERE/.github/workflows/publish.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
# audit <recover.yml> <publish.yml>: one line per violated rule; empty when the workflows keep them all
audit() {
	python3 -I - "$1" "$2" <<'PY'
import re
import sys

import yaml

rec = yaml.safe_load(open(sys.argv[1]))
pub = yaml.safe_load(open(sys.argv[2]))
text = open(sys.argv[1]).read()
on = rec.get(True, rec.get("on"))
out = []


def say(rule, where=""):
    out.append(f"{rule} {where}".strip())


if set(on) != {"workflow_dispatch"}:
    say("the triggers are not exactly workflow_dispatch")
ri = on["workflow_dispatch"].get("inputs", {}).get("run_id", {})
if not ri.get("required") or ri.get("type") != "string":
    say("run_id is not a required string input")
if rec.get("permissions") != {}:
    say("the workflow does not start from permissions: {}")
if rec["concurrency"] != pub["concurrency"]:
    say("the concurrency is not the one of publish.yml")
if rec["concurrency"].get("cancel-in-progress") is not False:
    say("a recovery may be cancelled")
if "GPG_PRIVATE_KEY" in text:
    say("names the signing key")

RUN = re.compile(r"\$\{\{\s*(github\.event|inputs|needs)")
pub_pins = {}
for job in pub["jobs"].values():
    for st in job.get("steps", []):
        if st.get("uses", "").startswith("actions/"):
            pub_pins[st["uses"].split("@")[0]] = st["uses"]
secrets = set(re.findall(r"secrets\.([A-Za-z0-9_]+)", yaml.dump(rec)))
if secrets != {"GLYNDOR_RPM_R2_ACCESS_KEY_ID", "GLYNDOR_RPM_R2_SECRET_ACCESS_KEY", "GLYNDOR_RPM_R2_ENDPOINT",
               "GLYNDOR_CF_PURGE_TOKEN", "GLYNDOR_CF_ZONE_ID"}:
    say(f"names the secrets {sorted(secrets)} in", "recover")
for name, job in rec["jobs"].items():
    if "if" in job:
        say("a job-level if in", name)
    first = job["steps"][0]
    if '"$REF" = refs/heads/main' not in first.get("run", "") or "github.ref" not in str(first.get("env", {})):
        say("the first step does not refuse any ref but refs/heads/main in", name)
    if job.get("environment") != "publish":
        say("no environment: publish in", name)
    if job.get("permissions") != {"contents": "read", "actions": "read"}:
        say("the permissions are not exactly contents: read and actions: read in", name)
    perms = job.get("permissions", {})
    if any("check-recovery-run.sh" in st.get("run", "") for st in job["steps"]):
        if perms.get("contents") != "read" or perms.get("actions") != "read" or "write" in perms.values():
            say("the job running check-recovery-run.sh does not grant contents: read and actions: read and no write in", name)
    if "timeout-minutes" not in job:
        say("no timeout-minutes in", name)
    for st in job["steps"]:
        uses = st.get("uses", "")
        if uses:
            if not re.fullmatch(r"actions/[a-z-]+@[0-9a-f]{40}", uses) or pub_pins.get(uses.split("@")[0]) != uses:
                say(f"uses {uses}, not the pin publish.yml gives it, in", name)
        if uses.startswith("actions/checkout"):
            if st["with"].get("persist-credentials") is not False:
                say("a checkout keeps its credentials in", name)
            if str(st["with"].get("ref")) != "${{ github.sha }}":
                say("a checkout of something else than the commit of the run in", name)
        if uses.startswith("actions/download-artifact"):
            w = st["with"]
            if (w.get("name") != "${{ steps.run.outputs.artifact }}" or w.get("run-id") != "${{ inputs.run_id }}"
                    or w.get("github-token") != "${{ github.token }}"):
                say("does not download the artifact the check step named, of ${{ inputs.run_id }} with github.token in", name)
        if RUN.search(st.get("run", "")):
            say("an expression is interpolated into a shell program in", name)
kept = [st for st in pub["jobs"]["publish"]["steps"]
        if st.get("uses", "").startswith("actions/upload-artifact") and st.get("with", {}).get("name") == "index-pairs-${{ github.run_attempt }}"]
if not kept or kept[0]["with"].get("retention-days") != 14:
    say("publish.yml does not keep index-pairs for 14 days")
# the check step names the artifact of the earliest attempt, into the step outputs, before anything is downloaded
names = [i for i, st in enumerate(rec["jobs"]["recover"]["steps"]) if "check-recovery-run.sh" in st.get("run", "")]
if not names or rec["jobs"]["recover"]["steps"][names[0]].get("id") != "run" or "$GITHUB_OUTPUT" not in rec["jobs"]["recover"]["steps"][names[0]].get("run", ""):
    say("the check step does not write the artifact it names to GITHUB_OUTPUT as the step run in", "recover")
print("\n".join(out))
PY
}

# --- every rule shown red on a planted copy first -----------------------------------------------------
plant() { # <description> <python edit of the text s> <fragment of the expected finding>
	python3 -I - "$RECOVER" "$WORK/planted.yml" "$2" <<'PY'
import sys
s = open(sys.argv[1]).read()
exec(sys.argv[3])
open(sys.argv[2], "w").write(s)
PY
	check "planted: $1" 1 "$(audit "$WORK/planted.yml" "$PUBLISH" | grep -cF -- "$3")"
}
plant "a trigger other than workflow_dispatch" 's = s.replace("on:\n  workflow_dispatch:", "on:\n  push:\n  workflow_dispatch:", 1)' "the triggers are not exactly workflow_dispatch"
plant "run_id not required" 's = s.replace("required: true", "required: false", 1)' "run_id is not a required string input"
plant "a concurrency group other than publish.yml's" 's = s.replace("group: publish-rpm", "group: recover-rpm", 1)' "the concurrency is not the one of publish.yml"
plant "a recovery that may be cancelled" 's = s.replace("cancel-in-progress: false", "cancel-in-progress: true", 1)' "a recovery may be cancelled"
plant "a job-level condition on the job" 's = s.replace("    runs-on: ubuntu-26.04\n    environment: publish\n    permissions:\n      contents: read\n      actions: read", "    if: ${{ github.ref == \x27refs/heads/main\x27 }}\n    runs-on: ubuntu-26.04\n    environment: publish\n    permissions:\n      contents: read\n      actions: read", 1)' "a job-level if in recover"
plant "a first step that refuses no ref but main" 's = s.replace("[ \"$REF\" = refs/heads/main ] || { echo", "[ \"$REF\" = refs/heads/dev ] || { echo", 1)' "the first step does not refuse any ref but refs/heads/main"
plant "a job without the environment" 's = s.replace("    environment: publish\n", "", 1)' "no environment: publish in recover"
plant "a write permission on the job" 's = s.replace("      actions: read # the run", "      actions: write # the run", 1)' "the permissions are not exactly contents: read and actions: read"
plant "the signing key in the workflow" 's = s.replace("        env:\n          AWS_ACCESS_KEY_ID", "        env:\n          K: ${{ secrets.GLYNDOR_RPM_GPG_PRIVATE_KEY }}\n          AWS_ACCESS_KEY_ID", 1)' "names the signing key"
plant "the job that checks the run without contents: read" 's = s.replace("      contents: read\n      actions: read # the run", "      contents: write\n      actions: read # the run", 1)' "the job running check-recovery-run.sh does not grant contents: read and actions: read and no write"
plant "a secret that publish.yml does not name" 's = s.replace("GLYNDOR_CF_ZONE_ID", "GLYNDOR_CF_ZONE", 1)' "names the secrets"
plant "a checkout pinned by a tag" 's = s.replace("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1", "actions/checkout@v7", 1)' "not the pin publish.yml gives it"
plant "a download of another artifact" 's = s.replace("name: ${{ steps.run.outputs.artifact }}", "name: index-pairs", 1)' "does not download the artifact the check step named"
plant "the check step without its output" 's = s.replace("bash scripts/publish/check-recovery-run.sh \"$RUN_ID\" \"$GITHUB_OUTPUT\"", "bash scripts/publish/check-recovery-run.sh \"$RUN_ID\" /dev/null", 1)' "the check step does not write the artifact it names"
plant "a download from the run of the workflow itself" 's = s.replace("run-id: ${{ inputs.run_id }}", "run-id: ${{ github.run_id }}", 1)' "does not download the artifact the check step named"
plant "a checkout that keeps its credentials" 's = s.replace("persist-credentials: false", "persist-credentials: true", 1)' "keeps its credentials"
plant "the run id interpolated into a shell program" 's = s.replace("bash scripts/publish/check-recovery-run.sh \"$RUN_ID\"", "bash scripts/publish/check-recovery-run.sh \"${{ inputs.run_id }}\"", 1)' "an expression is interpolated"

# the same rule on publish.yml: its artifact kept for less than the recovery window
PUBPLANT="$WORK/planted-publish.yml"
sed 's/retention-days: 14/retention-days: 7/' "$PUBLISH" > "$PUBPLANT"
check "planted: publish.yml keeps index-pairs for another time" 1 "$(audit "$RECOVER" "$PUBPLANT" | grep -cF -- 'does not keep index-pairs for 14 days')"

# --- the real workflows -------------------------------------------------------------------------------
found="$(audit "$RECOVER" "$PUBLISH")"
check "the recovery workflow keeps every rule" "" "$found"
[ -z "$found" ] || printf '%s\n' "$found" | sed 's/^/        /'

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
