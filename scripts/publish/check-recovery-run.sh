#!/usr/bin/env bash
#
# Refuse to recover from a run that is not a finished publication of this repository, from main, and name the artifact
# to recover from.
#
#   check-recovery-run.sh <run id> <output file>
#
# Env: REPO (owner/name) and GH_TOKEN with actions: read. What the artifact of the run holds is verified by signature
# afterwards (recover.sh); this keeps a run of another workflow, another branch or another repository from being named at
# all. Only `status` is read, and it must be `completed`: the conclusion is not checked, since a run that failed is the one
# to recover from.
#
# Each attempt of the run keeps its own artifact, index-pairs-<attempt>. The one named is the lowest attempt that kept one:
# an attempt that died before its keep step wrote nothing to the bucket, so the first artifact there is is the state before
# the run touched anything. Two artifacts of one attempt are refused, and so is a run with none. An attempt is a number of
# at most four digits without a leading zero: a name with a leading zero is refused, since the publication never writes one.
# The output file gets the line `artifact=<name>`, in the form $GITHUB_OUTPUT reads.
set -euo pipefail
export LC_ALL=C

id="${1:-}"; out="${2:-}"
[[ "$id" =~ ^[1-9][0-9]{0,19}$ ]] || { echo "::error::'$id' is not a run id" >&2; exit 2; }
[ -n "$out" ] || { echo "::error::usage: check-recovery-run.sh <run id> <output file>" >&2; exit 2; }
[ -n "${REPO:-}" ] || { echo "::error::REPO is not set" >&2; exit 2; }
run="$(gh api "repos/$REPO/actions/runs/$id" --jq '[.path, .head_branch, .event, .head_repository.full_name, .status] | @tsv')" \
	|| { echo "::error::cannot read run $id of $REPO" >&2; exit 1; }
IFS=$'\t' read -r path branch event head status <<< "$run"
[ "$path" = .github/workflows/publish.yml ] || { echo "::error::run $id is not a publication: its workflow is $path" >&2; exit 1; }
[ "$branch" = main ] && [ "$head" = "$REPO" ] || { echo "::error::run $id did not run on main of $REPO: it ran on $branch of $head" >&2; exit 1; }
case "$event" in schedule | workflow_dispatch) ;; *) echo "::error::run $id was started by $event, which a publication is not" >&2; exit 1 ;; esac
[ "$status" = completed ] || { echo "::error::run $id is $status; a publication that is still running is not recovered from" >&2; exit 1; }
echo "run $id is a finished publication from main"

# The artifacts of the run, every page of them. An expired one cannot be downloaded, so it is not a candidate.
listing="$(gh api --paginate "repos/$REPO/actions/runs/$id/artifacts?per_page=100" \
	--jq '.artifacts[] | [.name, (.expired | tostring)] | @tsv')" \
	|| { echo "::error::cannot list the artifacts of run $id" >&2; exit 1; }
found=()
while IFS=$'\t' read -r name expired; do
	# A name with a leading zero is not something the publication wrote: refused, loudly, whatever its state.
	if [[ "$name" =~ ^index-pairs-0[0-9]*$ ]]; then
		echo "::error::run $id has an artifact named '$name', with a leading zero: the publication never names one so; refusing to choose" >&2
		exit 1
	fi
	[[ "$name" =~ ^index-pairs-([1-9][0-9]{0,3})$ ]] || continue
	[ "$expired" = false ] || continue
	# The attempt is the number: at most four digits, so the arithmetic below cannot wrap.
	found+=("$((10#${BASH_REMATCH[1]})):$name")
done <<< "$listing"
[ "${#found[@]}" -ge 1 ] || { echo "::error::run $id kept no index-pairs artifact; there is nothing to recover from" >&2; exit 1; }
declare -A attempts=()
for entry in "${found[@]}"; do
	n="${entry%%:*}"
	[ -z "${attempts[$n]:-}" ] || { echo "::error::run $id has more than one artifact of attempt $n; refusing to choose one" >&2; exit 1; }
	attempts[$n]=1
done
best="" bestn=""
for entry in "${found[@]}"; do
	n="${entry%%:*}"
	if [ -z "$best" ] || [ "$((10#$n))" -lt "$((10#$bestn))" ]; then best="${entry#*:}"; bestn="$n"; fi
done
printf 'artifact=%s\n' "$best" >> "$out"
echo "run $id keeps its index pairs in $best"
