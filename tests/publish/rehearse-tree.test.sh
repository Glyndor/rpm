#!/usr/bin/env bash
#
# scripts/publish/rehearse-tree.sh on a copy of the repository whose committed keys
# are the test's: the rehearsal signs with a key of its own, checks the order against the committed
# one, and reads no secret.
# Requires: rpm, createrepo_c, gpg, python3 with cryptography.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/lib.sh"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/tree.sh"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/root.sh"
WORK="$(mktemp -d)"
trap 'fx_stop_agent; rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
fx_init "$WORK"; fx_archive_key
fx_root "$WORK/repo"
fx_static_release "$WORK/src/podup" podup 1.2.3 x86_64,aarch64
fx_static_release "$WORK/src/epistle-panel" epistle-panel 0.9.1 noarch
PLAN='podup v1.2.3,epistle-panel v0.9.1'
export ORDER_NOW=$((FX_T2 + 60)) ARCHIVE_URL="file://$WORK/nothing" EPOCH="$FX_T1" PRODUCTS="$PLAN"
admitted() { rm -rf "$WORK/adm" "$WORK/adm.sha256"; cp -R "$WORK/src" "$WORK/adm"; bash "$WORK/repo/scripts/publish/readmit-products.sh" "$WORK/adm" > /dev/null 2>&1; }
# --- the rehearsal --------------------------------------------------------------------------------
reh() { rm -rf "$WORK/rtree"; env "$@" bash "$WORK/repo/scripts/publish/rehearse-tree.sh" "$WORK/adm" "$WORK/rtree" > "$WORK/o" 2>&1; echo $?; }
admitted
EPOCH="$(date +%s)"; ORDER_NOW="$((EPOCH + 30))"; export EPOCH ORDER_NOW
check "the rehearsal builds a tree" 0 "$(reh PRODUCTS="$PLAN")"
# The plan fixes the epoch minutes before the rehearsal makes its key.
EPOCH="$(( $(date +%s) - 600 ))"; ORDER_NOW="$((EPOCH + 630))"; export EPOCH ORDER_NOW
check "the rehearsal builds a tree when its key is younger than the epoch of the plan" 0 "$(reh PRODUCTS="$PLAN")"
# The metadata of that tree carries a signature of the throwaway key, and every one of them verifies.
vhome="$(mktemp -d "$WORK/vhome.XXXXXX")"; chmod 700 "$vhome"
env GNUPGHOME="$vhome" gpg --batch --import "$WORK/rtree/glyndor-rpm-key.asc" > /dev/null 2>&1
metadata=0; unsigned=0
while IFS= read -r f; do
	metadata=$((metadata + 1))
	env GNUPGHOME="$vhome" gpg --batch --verify "$f.asc" "$f" > /dev/null 2>&1 || unsigned=$((unsigned + 1))
done < <(find "$WORK/rtree" -name repomd.xml)
check "the tree has metadata to check" 1 "$([ "$metadata" -ge 1 ] && echo 1 || echo 0)"
check "and every repomd.xml of that tree has a signature that verifies" 0 "$unsigned"
EPOCH="$(date +%s)"; ORDER_NOW="$((EPOCH + 30))"; export EPOCH ORDER_NOW
check "the throwaway key signed it, not the committed one" 1 "$(gpg --batch --show-keys --with-colons "$WORK/rtree/glyndor-rpm-key.asc" | awk -F: '$1 == "fpr" { print $10; exit }' | grep -vc "$(gpg --batch --show-keys --with-colons "$WORK/archive.asc" | awk -F: '$1 == "fpr" { print $10; exit }')")"
check "the rehearsal refuses an environment that holds the archive key" 1 "$(reh PRODUCTS="$PLAN" GLYNDOR_RPM_GPG_PRIVATE_KEY=x)"
check "and says it reads no secret" 1 "$(grep -c 'reads no secret' "$WORK/o")"
check "a rehearsal with no plan is refused" 1 "$(reh PRODUCTS=)"
# A channel that serves the same packages under the archive key holds other bytes of them, since the rehearsal signs with its
# own key: the order check counts those and accepts the rehearsal, and a higher version served is still refused.
fx_build_tree "$WORK/served" "$FX_T1" "$WORK/src" > /dev/null 2>&1
check "the rehearsal is accepted against a channel that serves the same packages under the archive key" 0 "$(reh ARCHIVE_URL="file://$WORK/served" PRODUCTS="$PLAN")"
check "and counts the packages of the same version with other bytes, once per repository compared" 14 "$(grep -c '^same version with other bytes: [1-9][0-9]*$' "$WORK/o")"
fx_static_release "$WORK/src4/podup" podup 1.2.4 x86_64,aarch64
fx_static_release "$WORK/src4/epistle-panel" epistle-panel 0.9.1 noarch
fx_build_tree "$WORK/served4" "$FX_T1" "$WORK/src4" > /dev/null 2>&1
check "the rehearsal is refused against a channel that serves a higher version of a package" 1 "$(reh ARCHIVE_URL="file://$WORK/served4" PRODUCTS="$PLAN")"
check "and names the package that would go back, in each of the seven x86_64 repositories" 7 "$(grep -c 'podup.x86_64 would go from' "$WORK/o")"

# The record the repository holds now, as it is: every repository is published, so a server that answers nothing is refused
# by the order check.
fx_root "$WORK/real" real
check "the copy keeps the repository's own record, byte for byte" 0 "$(cmp -s "$WORK/real/config/published.txt" "$HERE/config/published.txt"; echo $?)"
admitted
EPOCH="$(date +%s)"; ORDER_NOW="$((EPOCH + 30))"; export EPOCH ORDER_NOW
check "under the real record a first publication against an empty server is refused, and the order check says so" "1 1" \
	"$(bash "$WORK/real/scripts/publish/rehearse-tree.sh" "$WORK/adm" "$WORK/rtreeR" > "$WORK/o" 2>&1; echo $?) $(grep -c 'was published and now answers nothing' "$WORK/o")"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
