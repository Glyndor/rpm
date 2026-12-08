#!/usr/bin/env bash
#
# scripts/verify/admit-lib.sh, the functions the admission reads a package with, each on its own: the form of a path, a link
# resolved by its text, and the rule of a relation.
# Requires: bash.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC2034 # read by the library
CONFIG_DIR="$HERE/config"; PRODUCT=podup; WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
die() { echo "die: $*" >&2; exit 1; }
rows() { grep -vE '^[[:space:]]*(#|$)' "$1" || true; }
escape() { printf '%s' "$1" | sed 's/[][\.*^$+?(){}|/]/\\&/g'; }
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/scripts/verify/admit-lib.sh"
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
check "/bin is read as /usr/bin" "/usr/bin/podup" "$(canon_of /bin/podup)"
check "/lib64 is read as /usr/lib64" "/usr/lib64/podup/x" "$(canon_of /lib64/podup/x)"
check "another path stays as it is" "/etc/podup/a" "$(canon_of /etc/podup/a)"
check "a link is resolved against its folder" "/usr/lib/podup/bin" "$(resolve_lexical /usr/bin ../lib/podup/bin)"
check "an absolute target is taken as it is" "/usr/bin/podman" "$(resolve_lexical /usr/bin /usr/bin/podman)"
check "a target that climbs out of the root is nothing" "none" "$(resolve_lexical /usr/bin ../../../etc/passwd > /dev/null && echo some || echo none)"
check "a plain Requires of a static product is allowed" 0 "$(relation_ok static requires ca-certificates '' ''; echo $?)"
check "with an upper bound it is not" 1 "$(relation_ok static requires ca-certificates '<=' 2020; echo $?)"
check "a lower bound is allowed to a static product, as podup requires podman 6.2.0 or later" 0 "$(relation_ok static requires podman '>=' 6.2.0; echo $?)"
check "but a lower bound on a name that is not listed is not" 1 "$(relation_ok static requires curl '>=' 8; echo $?)"
check "podman may require crun with a lower bound" 0 "$(relation_ok podman requires crun '>=' 1.21; echo $?)"
check "but not with an upper bound" 1 "$(relation_ok podman requires crun '<' 2; echo $?)"
check "rpm's own entries carry their own comparison" 0 "$(relation_ok static requires 'rpmlib(CompressedFileNames)' '<=' 3.0.4-1; echo $?)"
for id in leap161 tumbleweed; do
	check "$id may provide the default policy with its version" 0 "$(relation_ok podman provides libcontainers-default-policy = 0.70.0 "$id"; echo $?)"
	check "$id may obsolete the default policy" 0 "$(relation_ok podman obsoletes libcontainers-default-policy '' '' "$id"; echo $?)"
	check "$id may obsolete the openSUSE policy" 0 "$(relation_ok podman obsoletes libcontainers-openSUSE-policy '' '' "$id"; echo $?)"
done
no_policy() { # <description> <relation_ok arguments...>
	local d="$1"; shift
	check "$d" 1 "$(relation_ok "$@"; echo $?)"
}
for id in fc45 any unknown ''; do
	no_policy "the id '$id' may not provide the default policy" podman provides libcontainers-default-policy = 0.70.0 "$id"
	no_policy "the id '$id' may not obsolete the default policy" podman obsoletes libcontainers-default-policy '' '' "$id"
	no_policy "the id '$id' may not obsolete the openSUSE policy" podman obsoletes libcontainers-openSUSE-policy '' '' "$id"
done
for kind in companion static extra service; do
	no_policy "the kind $kind may not provide the default policy" "$kind" provides libcontainers-default-policy = 0.70.0 leap161
	no_policy "the kind $kind may not obsolete the default policy" "$kind" obsoletes libcontainers-default-policy '' '' leap161
	no_policy "the kind $kind may not obsolete the openSUSE policy" "$kind" obsoletes libcontainers-openSUSE-policy '' '' leap161
done
no_policy "the openSUSE policy is never provided" podman provides libcontainers-openSUSE-policy = 0.70.0 leap161
no_policy "a bare provide of the default policy" podman provides libcontainers-default-policy '' '' leap161
no_policy "a lower bound on the default policy" podman provides libcontainers-default-policy '>=' 0.70.0 leap161
no_policy "a provide of the default policy with a suffix" podman provides 'libcontainers-default-policy(x86-64)' = 0.70.0 leap161
no_policy "a versioned obsolete of the default policy" podman obsoletes libcontainers-default-policy '<' 1 leap161
no_policy "a versioned obsolete of the openSUSE policy" podman obsoletes libcontainers-openSUSE-policy = 1 leap161
no_policy "an unreviewed policy name is not provided" podman provides libcontainers-unreviewed-policy = 0.70.0 leap161
no_policy "an unreviewed policy name is not obsoleted" podman obsoletes libcontainers-unreviewed-policy '' '' leap161
no_policy "openssh is not obsoleted" podman obsoletes openssh '' '' leap161
# the guard of those names on its own: with every expression opened to any name, it is still all that refuses them
mkdir "$WORK/open"; awk -F'\t' -v OFS='\t' '!/^#/ && NF == 4 { $3 = ".*" } { print }' "$HERE/config/relations.txt" > "$WORK/open/relations.txt"
CONFIG_DIR="$WORK/open"
check "the opened rules admit any other name" 0 "$(relation_ok static obsoletes openssh '' ''; echo $?)"
check "and still the reviewed record of a reviewed id" 0 "$(relation_ok podman obsoletes libcontainers-openSUSE-policy '' '' leap161; echo $?)"
for kind in companion static extra service; do
	no_policy "the guard refuses the kind $kind" "$kind" obsoletes libcontainers-default-policy '' '' leap161
done
for id in fc45 any unknown ''; do
	no_policy "the guard refuses the id '$id'" podman obsoletes libcontainers-default-policy '' '' "$id"
done
no_policy "the guard refuses a provide of the openSUSE policy" podman provides libcontainers-openSUSE-policy = 0.70.0 leap161
no_policy "the guard refuses a bare provide of the default policy" podman provides libcontainers-default-policy '' '' leap161
for rel in conflicts requires recommends suggests supplements enhances; do
	no_policy "the guard refuses the relation $rel" podman "$rel" libcontainers-default-policy '' '' leap161
done
CONFIG_DIR="$HERE/config"
check "a rich dependency is allowed only as the exact line of a kind" 0 "$(rich_ok podman requires '(container-selinux if selinux-policy)'; echo $?)"
check "another expression is not" 1 "$(rich_ok podman requires '(evil if x)'; echo $?)"
check "nor the same one for another kind" 1 "$(rich_ok static requires '(container-selinux if selinux-policy)'; echo $?)"
check "a kind that lists one has rich dependencies" 0 "$(rich_kind podman; echo $?)"
check "a kind that lists none has not" 1 "$(rich_kind static; echo $?)"
check "an owner is refused under /usr, whatever is listed" 1 "$(owner_ok static /usr/lib/podup/x nobody:nobody -rw-r--r--; echo $?)"
check "and for a file that can be executed" 1 "$(owner_ok static /var/lib/podup/x nobody:nobody -rwxr-xr-x; echo $?)"
check "and where no line lists it" 1 "$(owner_ok static /var/lib/podup/x nobody:nobody -rw-r--r--; echo $?)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
