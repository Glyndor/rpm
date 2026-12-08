#!/usr/bin/env bash
# Helpers the rpm tests source: tiny packages built with rpmbuild (no payload, so a package is a
# few KiB), a throwaway release key, and whole fake releases laid out the way the contract says.
# Needs rpmbuild, python3 with `cryptography`. Every function works under $FX_WORK.

FX_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FX_REPO="$(cd "$FX_HERE/../../.." && pwd)"
FX_PY="python3 -I"

fx_init() { # <workdir>: a release key pair and the keyring directory the scripts read
	FX_WORK="$1"
	mkdir -p "$FX_WORK/keys" "$FX_WORK/keyring"
	$FX_PY "$FX_HERE/release-key.py" gen-ed "$FX_WORK/keys"
	cp "$FX_WORK/keys/ed.b64" "$FX_WORK/keyring/glyndor-release-ed25519.b64"
	: > "$FX_WORK/keyring/glyndor-release-mldsa65.b64"
	: > "$FX_WORK/keyring/pq-required-products"
}

# fx_rpm <out-dir> <name> <version> <release> <arch> [key=value ...]
# keys: epoch vendor packager format provides obsoletes conflicts (relations are space separated)
# fx_items <list>: the items of a relation list, one per line; split at `;` when there is one (an item may then hold
# spaces, as `podman >= 6.2.0`), at spaces otherwise
fx_items() {
	if [[ "$1" == *\;* ]]; then tr ';' '\n' <<< "$1"; else tr ' ' '\n' <<< "$1"; fi | grep -v '^$' || true
}

fx_rpm() {
	local out="$1" name="$2" version="$3" release="$4" arch="$5"; shift 5
	local epoch="" vendor="Glyndor" packager="Glyndor <noreply@glyndor.net>" format=4
	local buildtime="" requires="" recommends="" suggests="" supplements="" enhances="" post="" pretrans="" verifyscript="" preun="" preuntrans="" postuntrans="" posttrans="" dirs="" postun="" postprog="" pre="" symlink="" attr="" devfile="" bigfile="" dirattr="" owner="" payload="" trigger="" filetrigger="" provides="" obsoletes="" conflicts="" kv top spec rel
	for kv in "$@"; do
		case "$kv" in
			epoch=*) epoch="${kv#*=}" ;; vendor=*) vendor="${kv#*=}" ;; packager=*) packager="${kv#*=}" ;;
			format=*) format="${kv#*=}" ;; provides=*) provides="${kv#*=}" ;;
			obsoletes=*) obsoletes="${kv#*=}" ;; conflicts=*) conflicts="${kv#*=}" ;;
			requires=*) requires="${kv#*=}" ;; recommends=*) recommends="${kv#*=}" ;; suggests=*) suggests="${kv#*=}" ;;
			supplements=*) supplements="${kv#*=}" ;; enhances=*) enhances="${kv#*=}" ;; post=*) post="${kv#*=}" ;; pretrans=*) pretrans="${kv#*=}" ;;
			verifyscript=*) verifyscript="${kv#*=}" ;; preun=*) preun="${kv#*=}" ;; preuntrans=*) preuntrans="${kv#*=}" ;; posttrans=*) posttrans="${kv#*=}" ;; postprog=*) postprog="${kv#*=}" ;; pre=*) pre="${kv#*=}" ;; symlink=*) symlink="${kv#*=}" ;; bigfile=*) bigfile="${kv#*=}" ;; dirattr=*) dirattr="${kv#*=}" ;; owner=*) owner="${kv#*=}" ;; attr=*) attr="${kv#*=}" ;; dev=*) devfile="${kv#*=}" ;; postun=*) postun="${kv#*=}" ;; dir=*) dirs="${kv#*=}" ;; postuntrans=*) postuntrans="${kv#*=}" ;;
			buildtime=*) buildtime="${kv#*=}" ;;
			file=*) payload="${kv#*=}" ;; trigger=*) trigger="${kv#*=}" ;; filetrigger=*) filetrigger="${kv#*=}" ;;
		esac
	done
	top="$(mktemp -d "$FX_WORK/rb.XXXXXX")"; mkdir -p "$top"/{SPECS,BUILD,RPMS,SRPMS,SOURCES}
	spec="$top/SPECS/p.spec"
	{
		echo "Name: $name"; echo "Version: $version"; echo "Release: $release"
		[ -z "$epoch" ] || echo "Epoch: $epoch"
		echo "Summary: fixture"; echo "License: MIT"
		[ -z "$vendor" ] || echo "Vendor: $vendor"
		[ -z "$packager" ] || echo "Packager: $packager"
		[ "$arch" != noarch ] || echo "BuildArch: noarch"
		while IFS= read -r p; do echo "Provides: $p"; done < <(fx_items "$provides")
		while IFS= read -r p; do echo "Obsoletes: $p"; done < <(fx_items "$obsoletes")
		while IFS= read -r p; do echo "Conflicts: $p"; done < <(fx_items "$conflicts")
		while IFS= read -r p; do echo "Requires: $p"; done < <(fx_items "$requires")
		while IFS= read -r p; do echo "Recommends: $p"; done < <(fx_items "$recommends")
		while IFS= read -r p; do echo "Suggests: $p"; done < <(fx_items "$suggests")
		while IFS= read -r p; do echo "Supplements: $p"; done < <(fx_items "$supplements")
		while IFS= read -r p; do echo "Enhances: $p"; done < <(fx_items "$enhances")
		printf '%%description\nfixture\n'
		if [ -n "$payload" ]; then printf '%%install\nmkdir -p %%{buildroot}%s\ntouch %%{buildroot}%s\n' "$(dirname "$payload")" "$payload"; fi
		[ -z "$symlink" ] || printf '%%install\nmkdir -p %%{buildroot}%s\nln -s %s %%{buildroot}%s\n' "$(dirname "${symlink%%:*}")" "${symlink#*:}" "${symlink%%:*}"
		[ -z "$attr" ] || printf '%%install\nmkdir -p %%{buildroot}%s\ntouch %%{buildroot}%s\n' "$(dirname "${attr#*:}")" "${attr#*:}"
		[ -z "$bigfile" ] || printf '%%install\nmkdir -p %%{buildroot}%s\nhead -c %s /dev/zero > %%{buildroot}%s\n' "$(dirname "${bigfile%%:*}")" "${bigfile#*:}" "${bigfile%%:*}"
		[ -z "$dirattr" ] || printf '%%install\nmkdir -p %%{buildroot}%s\n' "${dirattr#*:}"
		[ -z "$owner" ] || printf '%%install\nmkdir -p %%{buildroot}%s\ntouch %%{buildroot}%s\n' "$(dirname "${owner#*:*:}")" "${owner#*:*:}"
		printf '%%files\n'
		[ -z "$owner" ] || printf '%%attr(-,%s,%s) %s\n' "${owner%%:*}" "$(o="${owner#*:}"; echo "${o%%:*}")" "${owner#*:*:}"
		[ -z "$dirattr" ] || printf '%%attr(%s,root,root) %%dir %s\n' "${dirattr%%:*}" "${dirattr#*:}"
		[ -z "$bigfile" ] || printf '%s\n' "${bigfile%%:*}"
		[ -z "$symlink" ] || printf '%s\n' "${symlink%%:*}"
		[ -z "$attr" ] || printf '%%attr(%s,root,root) %s\n' "${attr%%:*}" "${attr#*:}"
		[ -z "$devfile" ] || printf '%%dev(c,1,3) %s\n' "$devfile"
		[ -z "$payload" ] || printf '%s\n' "$payload"
		[ -z "$dirs" ] || printf '%%dir %s\n' "$dirs"
		[ -z "$post" ] || printf '%%post%s\n%s\n' "${postprog:+ -p $postprog}" "$post"
		[ -z "$pre" ] || printf '%%pre\n%s\n' "$pre"
		[ -z "$pretrans" ] || printf '%%pretrans\n%s\n' "$pretrans"
		[ -z "$verifyscript" ] || printf '%%verifyscript\n%s\n' "$verifyscript"
		[ -z "$preun" ] || printf '%%preun\n%s\n' "$preun"
		[ -z "$postun" ] || printf '%%postun\n%s\n' "$postun"
		[ -z "$posttrans" ] || printf '%%posttrans\n%s\n' "$posttrans"
		[ -z "$preuntrans" ] || printf '%%preuntrans\n%s\n' "$preuntrans"
		[ -z "$postuntrans" ] || printf '%%postuntrans\n%s\n' "$postuntrans"
		[ -z "$trigger" ] || printf '%%triggerin -- %s\ntrue\n' "$trigger"
		[ -z "$filetrigger" ] || printf '%%transfiletriggerin -- %s\ntrue\n' "$filetrigger"
	} > "$spec"
	SOURCE_DATE_EPOCH="${buildtime:-$(date +%s)}" rpmbuild --define "_topdir $top" --define "_rpmformat $format" \
		--define '_build_name_fmt %{NAME}.rpm' --define 'use_source_date_epoch_as_buildtime 1' --define 'source_date_epoch_from_changelog 0' \
		--target "${arch}-linux" -bb "$spec" > "$top/log" 2>&1 || { cat "$top/log" >&2; return 1; }
	rel="$(find "$top/RPMS" -name '*.rpm')"
	mv "$rel" "$out/${name}-${version}-${release}.${arch}.rpm"
	rm -rf "$top"
}

fx_sign() { # <file>: the Ed25519 .sig of the test release key
	$FX_PY "$FX_HERE/release-key.py" sign-ed "$FX_WORK/keys/ed.seed" "$1"
}

# fx_static_release <dir> <product> <version> <arch,arch|noarch>: the assets a static product attaches
fx_static_release() {
	local dir="$1" product="$2" version="$3" arch
	mkdir -p "$dir"
	for arch in ${4//,/ }; do
		fx_rpm "$dir" "$product" "$version" "1.glyndor.any" "$arch" provides="$product" || return 1
		fx_sign "$dir/${product}-${version}-1.glyndor.any.${arch}.rpm"
	done
}

# fx_podman_scriptlet <new|old> <pretrans|posttrans>: the body of a podman scriptlet as the package carries it. `new` is the text
# of scripts/package/rpm/podman.spec in Glyndor/podman pull request 135 (merged), the one config/scriptlets.txt lists; `old` is the text of e7f7909 that it
# replaced, which the admission must refuse. The bodies are copied as they are: rpm reads %% as one percent sign.
fx_podman_scriptlet() {
	case "$1$2" in
		newpretrans) cat <<'GLYNDOR_PODMAN_SCRIPTLET'
d=/etc/containers
s=/var/lib/glyndor/podman
umask 077
a=$PPID
if { read -r st < "/proc/$PPID/stat"; } 2> /dev/null; then
	# shellcheck disable=SC2086
	set -- ${st##*) }
	[ "${ZYPP_IS_RUNNING-}" != "$2" ] || a=$2
fi
key=
if { read -r boot < /proc/sys/kernel/random/boot_id && read -r st < "/proc/$a/stat"; } 2> /dev/null; then
	# The fields after the command name, split on purpose: the 20th is the start time.
	# shellcheck disable=SC2086
	set -- ${st##*) }
	key=$boot.$a.${20}
fi
kept=$s/pending.$key
state() {
	for p in "${s%%/*/*/*}" "${s%%/*/*}" "${s%%/*}" "$s"; do
		[ -e "$p" ] || [ -L "$p" ] || mkdir -m 755 "$p" || return 1
		case $(stat -c '%%u %%A' "$p") in "$(id -u) d"????-??-*) ;; *) return 1 ;; esac
	done
}
# The same process may run a second transaction: what its first one left is not this one's.
if [ -n "$key" ] && { [ -e "$kept" ] || [ -L "$kept" ]; }; then
	{ state && r=$(mktemp -d "$s/saved.XXXXXX") && mv -T "$kept" "$r/config"; } || {
		echo "podman: could not move $kept away; refusing the replacement" >&2
		exit 1
	}
fi
failed=
if ! rpm -q --qf '%%{VENDOR}\n' podman 2> /dev/null | grep -qx Glyndor; then
	[ ! -L "$d" ] || echo "podman: $d is a link, nothing under it is set aside" >&2
	made=
	# A glob and not find: the minimal images of Amazon Linux, Leap and Tumbleweed have no findutils, a scriptlet that
	# used it saved nothing there without a word (measured on 2026-11-24 on Leap 16.1: registries.conf and policy.json
	# were left as .rpmsave and the update lost what the administrator wrote). Three levels cover what
	# /etc/containers holds (registries.conf.d, certs.d/<host>, oci/hooks.d).
	for f in "$d"/* "$d"/*/* "$d"/*/*/*; do
		p=${f%%/*}
		while [ "$p" != "$d" ] && [ ! -L "$p" ]; do p=${p%%/*}; done
		[ ! -L "$p" ] || continue
		[ ! -L "$f" ] || [ ! -d "$f" ] || echo "podman: $f is a link, nothing under it is set aside" >&2
		[ -f "$f" ] || [ -L "$f" ] || continue
		rpm -qf "$f" > /dev/null 2>&1 || continue
		# A line of rpm -V is nine result flags, two spaces, the attribute letter, a space and the name. The third
		# flag is a changed digest, the fifth a changed link.
		if rpm -Vf "$f" 2> /dev/null | (
				while IFS= read -r line; do
					case $line in
						??5??????'  '?' '"$f") exit 0 ;;
						????L????'  '?' '"$f") [ ! -L "$f" ] || exit 0 ;;
					esac
				done
				exit 1
			) || rpm -qf --qf '[%%{FILEFLAGS:fflags}:%%{FILENAMES}\n]' "$f" 2> /dev/null | (
				while IFS= read -r line; do
					flags=${line%%:"$f"}
					[ "$flags" != "$line" ] || continue
					case $flags in *[:/]*) ;; *g*) exit 0 ;; esac
				done
				exit 1
			); then
			to=$kept/${f#"$d"/}
			[ -n "$made" ] || { [ -n "$key" ] && state && mkdir "$kept" && made=1; }
			if [ -z "$made" ] || ! mkdir -p "${to%%/*}" || ! cp -pPT "$f" "$to"; then
				[ -z "$made" ] || rm -f "$to"
				echo "podman: could not set aside $f" >&2
				failed=1
			fi
		fi
	done
fi
if [ -n "$failed" ]; then
	echo "podman: refusing the replacement; any copy already made is in $kept" >&2
	exit 1
fi
exit 0
GLYNDOR_PODMAN_SCRIPTLET
			;;
		oldpretrans) cat <<'GLYNDOR_PODMAN_SCRIPTLET'
if ! rpm -q --qf '%%{VENDOR}\n' podman 2> /dev/null | grep -qx Glyndor; then
	# A glob and not find: the minimal images of Amazon Linux, Leap and Tumbleweed have no findutils, a scriptlet that
	# used it saved nothing there without a word (measured on 2026-11-24 on Leap 16.1: registries.conf and policy.json
	# were left as .rpmsave and the update lost what the administrator wrote). Three levels cover what
	# /etc/containers holds (registries.conf.d, certs.d/<host>, oci/hooks.d).
	for f in /etc/containers/* /etc/containers/*/* /etc/containers/*/*/*; do
		[ -f "$f" ] || continue
		rpm -qf "$f" > /dev/null 2>&1 || continue
		if rpm -Vf "$f" 2> /dev/null | grep -Eq "^.{2}5.* $f\$" \
			|| rpm -qf --qf '[%%{FILENAMES} %%{FILEFLAGS:fflags}\n]' "$f" 2> /dev/null | grep -Eq "^$f [a-zA-Z]*g"; then
			cp -p "$f" "$f.glyndor-saved"
		fi
	done
fi
exit 0
GLYNDOR_PODMAN_SCRIPTLET
			;;
		newposttrans) cat <<'GLYNDOR_PODMAN_SCRIPTLET'
d=/etc/containers
s=/var/lib/glyndor/podman
umask 022
a=$PPID
if { read -r st < "/proc/$PPID/stat"; } 2> /dev/null; then
	# shellcheck disable=SC2086
	set -- ${st##*) }
	[ "${ZYPP_IS_RUNNING-}" != "$2" ] || a=$2
fi
key=
if { read -r boot < /proc/sys/kernel/random/boot_id && read -r st < "/proc/$a/stat"; } 2> /dev/null; then
	# The fields after the command name, split on purpose: the 20th is the start time.
	# shellcheck disable=SC2086
	set -- ${st##*) }
	key=$boot.$a.${20}
fi
kept=$s/pending.$key
state() {
	for p in "${s%%/*/*/*}" "${s%%/*/*}" "${s%%/*}" "$s"; do
		case $(stat -c '%%u %%A' "$p") in "$(id -u) d"????-??-*) ;; *) return 1 ;; esac
	done
}
enter() { # <directory> <its real path>
	cd -P "$1" && [ "$(pwd -P)" = "$2" ] &&
		case $(stat -c '%%u %%A' .) in "$(id -u) d"????-??-*) ;; *) false ;; esac
}
put() ( # <copy> <name under $d>
	enter "$d" "$d" || exit 1
	here=$d
	n=$2
	while [ "$n" != "${n#*/}" ]; do
		c=${n%%%%/*}
		n=${n#*/}
		here=$here/$c
		[ -d "./$c" ] || mkdir "./$c" || exit 1
		enter "./$c" "$here" || exit 1
	done
	t=$(mktemp -d ./.glyndor.XXXXXX) || exit 1
	cp -pPT "$1" "$t/f" && ln -PT "$t/f" "./$n"
	rc=$?
	rm -f "$t/f"
	rmdir "$t"
	exit "$rc"
)
if [ -n "$key" ] && { [ -e "$kept" ] || [ -L "$kept" ]; }; then
	if state && [ -d "$kept" ] && [ ! -L "$kept" ] && r=$(mktemp -d "$s/saved.XXXXXX") && mv -T "$kept" "$r/config"; then
		for c in "$r"/config/* "$r"/config/*/* "$r"/config/*/*/*; do
			# A saved link may lead to a directory from here: what the glob finds behind it is not a copy.
			p=${c%%/*}
			while [ "$p" != "$r/config" ] && [ ! -L "$p" ]; do p=${p%%/*}; done
			[ ! -L "$p" ] || continue
			[ -f "$c" ] || [ -L "$c" ] || continue
			f=$d/${c#"$r/config/"}
			{ [ ! -e "$f" ] && [ ! -L "$f" ]; } || continue
			if put "$c" "${c#"$r/config/"}"; then
				echo "podman: kept your $f, which a package that podman replaces had" >&2
			else
				echo "podman: could not put back $f; your copy is $c" >&2
			fi
		done
		echo "podman: the copies set aside stay in $r/config" >&2
	else
		echo "podman: $kept was not used, nothing was put back" >&2
	fi
fi
exit 0
GLYNDOR_PODMAN_SCRIPTLET
			;;
		oldposttrans) cat <<'GLYNDOR_PODMAN_SCRIPTLET'
for s in /etc/containers/*.glyndor-saved /etc/containers/*/*.glyndor-saved /etc/containers/*/*/*.glyndor-saved; do
	[ -f "$s" ] || continue
	f="${s%%.glyndor-saved}"
	if [ -e "$f" ]; then
		rm -f "$s"
	else
		mv "$s" "$f"
		echo "podman: kept your $f, which a package that podman replaces had" >&2
	fi
done
exit 0
GLYNDOR_PODMAN_SCRIPTLET
			;;
	esac
}

# fx_podman_release <dir> <tag-version V> <R>: the whole set of config/podman-packages.txt, or the rows of one id when
# FX_ONLY_ID is set (the suites that attack one package at a time build one id, and admit it with fx_trimmed_config).
# FX_PODMAN_SCRIPTLETS=new|old makes the podman packages carry the pretrans and posttrans of fx_podman_scriptlet.
fx_podman_release() {
	local dir="$1" v="$2" r="$3" id name akind epoch vrule arch ver rel extra
	mkdir -p "$dir"
	while IFS=$'\t' read -r id name akind epoch vrule; do
		for arch in $([ "$akind" = noarch ] && echo noarch || echo x86_64 aarch64); do
			ver="$v+r$r"; [ "$vrule" = extra ] && ver="1.31"
			rel="$r.glyndor.$id"
			case "$vrule$name" in
				corepodman) prov="podman podman-remote netavark aardvark-dns containers-common"; obs="netavark aardvark-dns" ;;
				*) prov="$name"; obs="" ;;
			esac
			extra=()
			[ "$name" = podman ] && [ -n "${FX_PODMAN_SCRIPTLETS:-}" ] \
				&& extra=(pretrans="$(fx_podman_scriptlet "$FX_PODMAN_SCRIPTLETS" pretrans)" posttrans="$(fx_podman_scriptlet "$FX_PODMAN_SCRIPTLETS" posttrans)")
			fx_rpm "$dir" "$name" "$ver" "$rel" "$arch" epoch="$epoch" provides="$prov" obsoletes="$obs" "${extra[@]}" || return 1
			fx_sign "$dir/${name}-${ver}-${rel}.${arch}.rpm"
		done
	done < <(grep -vE '^[[:space:]]*(#|$)' "$FX_REPO/config/podman-packages.txt" | awk -F'\t' -v i="${FX_ONLY_ID:-}" 'i == "" || $1 == i')
}
# fx_trimmed_config <dir> <id>: a copy of config/ whose Podman set is the rows of one id
fx_trimmed_config() {
	mkdir -p "$1"; cp "$FX_REPO/config/"* "$1/"
	awk -F'\t' -v i="$2" '/^[[:space:]]*(#|$)/ || $1 == i' "$FX_REPO/config/podman-packages.txt" > "$1/podman-packages.txt"
}

fx_names() { find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//'; } # a folder's entries, one line
fx_count() { find "$1" -type f -path "$2" | wc -l; } # files under <dir> whose path matches the glob
fx_cat() { rpm2archive - < "$1" | tar -xzOf - ".$2"; } # <rpm> <absolute path>: one file of a package
