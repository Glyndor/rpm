#!/bin/sh
# Installs @PRODUCT@ from the Glyndor rpm repository (@BASE_URL@).
#
#   curl -fsSL --user-agent glyndor-rpm @BASE_URL@/install/@PRODUCT@ | sudo sh
#
# What it does, in order: refuses to run unprivileged or on a distribution the repository does not
# serve; downloads the repository's public key and checks that it is the one key with the fingerprint
# written below, before anything imports it; writes the repository file with signature checks on for
# the packages and for the metadata; imports the checked key; installs @PRODUCT@ with the system's
# package manager, which verifies every package against that key before rpm opens it. When gpg is not
# installed, the distribution's own gnupg2 is installed first, the one tool the key check needs. Nothing here
# runs a downloaded package itself. The manual way, step by step, is in the README of the repository.
set -eu

GLYNDOR_PRODUCT="@PRODUCT@"
GLYNDOR_BASE="@BASE_URL@"
GLYNDOR_TOOLS="gpg rpm curl"
GLYNDOR_FPR="@FPR@"
GLYNDOR_ROOT="${GLYNDOR_ROOT:-}"
GLYNDOR_KEY_FILE="$GLYNDOR_ROOT/etc/pki/rpm-gpg/RPM-GPG-KEY-glyndor"

glyndor_fail() { echo "install-$GLYNDOR_PRODUCT: $*" >&2; exit 1; }

# glyndor_id <os-release ID> <VERSION_ID>: the repository id of a distribution, or nothing
glyndor_id() {
	case "$1" in
		fedora) case "$2" in 44 | 45) echo "fc$2" ;; esac ;;
		rhel | almalinux | rocky | centos | ol) case "${2%%.*}" in 9 | 10) echo "el${2%%.*}" ;; esac ;;
		amzn) if [ "$2" = 2023 ]; then echo amzn2023; fi ;;
		opensuse-leap) if [ "$2" = 16.1 ]; then echo leap16.1; fi ;;
		opensuse-tumbleweed) echo tumbleweed ;;
	esac
}

# glyndor_check_key <file>: succeeds only for a file that holds one public key, with the fingerprint
# (never a secret key, never a second primary key beside it)
glyndor_check_key() {
	info="$(gpg --batch --show-keys --with-colons "$1" 2> /dev/null)" || return 1
	[ "$(printf '%s\n' "$info" | grep -c '^pub:')" -eq 1 ] || return 1
	[ "$(printf '%s\n' "$info" | grep -c '^sec:')" -eq 0 ] || return 1
	[ "$(printf '%s\n' "$info" | sed -n 's/^fpr:::::::::\([0-9A-F]*\):.*/\1/p' | head -n 1)" = "$GLYNDOR_FPR" ]
}

# glyndor_check_repo <file>: succeeds only for a repository file made of the lines the channel gives out, so that a
# file that was altered on its way (or by whoever serves it) cannot add an option, another repository, a priority
# or a switch that turns a check off. The key line is not read: it is replaced by the key on the disk.
glyndor_check_repo() {
	seen=" "
	while IFS= read -r line || [ -n "$line" ]; do
		# shellcheck disable=SC2016 # $basearch is the literal text of the repository file
		case "$line" in
			"[glyndor]" | "name=Glyndor" | "type=rpm-md" | "enabled=1" | "autorefresh=1" | "gpgcheck=1" | "repo_gpgcheck=1" | "pkg_gpgcheck=1" | "skip_if_unavailable=1")
				seen="$seen$line " ;;
			"baseurl=$GLYNDOR_BASE/"*'/$basearch/')
				case "${line#baseurl=}" in *[!A-Za-z0-9._/:+\$-]* | *..*) return 1 ;; esac ;;
			"includepkgs="*) case "${line#includepkgs=}" in *[!a-z0-9\ ._+-]*) return 1 ;; esac ;;
			"gpgkey="*) ;;
			*) return 1 ;;
		esac
	done < "$1"
	for need in "[glyndor]" gpgcheck=1 repo_gpgcheck=1 pkg_gpgcheck=1; do
		case "$seen" in *" $need "*) ;; *) return 1 ;; esac
	done
}

# glyndor_repo_file <file>: the checked repository file with the key line pointing at the key on the disk, never at a URL
glyndor_repo_file() {
	grep -v '^gpgkey=' "$1"
	echo "gpgkey=file://$GLYNDOR_KEY_FILE"
}

# glyndor_offer_dnf: the version-release the Glyndor repository offers for the product, without epoch, or nothing.
# dnf 4 and dnf 5 print the list in different columns, so the line is the one that ends in the repository name.
glyndor_offer_dnf() {
	LC_ALL=C dnf -q list --showduplicates "$GLYNDOR_PRODUCT" 2> /dev/null \
		| sed -n 's/^[^ ]* *\([^ ]*\) *glyndor *$/\1/p' | sed 's/^[0-9]*://' | tail -n 1
}

# glyndor_offer_zypper: the version-release the Glyndor repository offers for the product, without epoch, or nothing
glyndor_offer_zypper() {
	LC_ALL=C zypper --non-interactive info -r glyndor "$GLYNDOR_PRODUCT" 2> /dev/null \
		| sed -n 's/^Version *: *//p' | sed 's/^[0-9]*://' | head -n 1
}

# glyndor_check_installed <offered version-release>: succeeds only when the installed product has the version the
# repository offers, so that a package left at the distribution's version is reported, never announced as installed
glyndor_check_installed() {
	[ -n "$1" ] || glyndor_fail "cannot read the version the repository offers for $GLYNDOR_PRODUCT; nothing is reported as installed"
	# the exit status of rpm -q decides whether it is installed; its text is translated, so it is never matched
	installed=
	if rpm -q "$GLYNDOR_PRODUCT" > /dev/null 2>&1; then
		installed="$(LC_ALL=C rpm -q --qf '%{VERSION}-%{RELEASE}\n' "$GLYNDOR_PRODUCT" 2> /dev/null | head -n 1)"
	fi
	[ "$installed" = "$1" ] || glyndor_fail "$GLYNDOR_PRODUCT is ${installed:-not installed}, but the repository offers $1; the package was not replaced"
}

# glyndor_install_dnf: dnf install keeps a version that is already there, so a package of the same name that was
# installed before is upgraded after the install, and the result is checked against the repository
glyndor_install_dnf() {
	if rpm -q "$GLYNDOR_PRODUCT" > /dev/null 2>&1; then was=1; else was=0; fi
	dnf -y install "$GLYNDOR_PRODUCT" || glyndor_fail "cannot install $GLYNDOR_PRODUCT"
	if [ "$was" -eq 1 ]; then
		dnf -y upgrade "$GLYNDOR_PRODUCT" || glyndor_fail "cannot upgrade $GLYNDOR_PRODUCT, which was already installed"
	fi
	glyndor_check_installed "$(glyndor_offer_dnf)"
}

glyndor_main() {
	[ "$(id -u)" -eq 0 ] || glyndor_fail "run it as root (curl -fsSL --user-agent glyndor-rpm $GLYNDOR_BASE/install/$GLYNDOR_PRODUCT | sudo sh)"
	[ -r "${GLYNDOR_OS_RELEASE:-/etc/os-release}" ] || glyndor_fail "no /etc/os-release; this repository serves Fedora, the RHEL family, openSUSE and Amazon Linux"
	# shellcheck disable=SC1090
	. "${GLYNDOR_OS_RELEASE:-/etc/os-release}"
	id="$(glyndor_id "${ID:-}" "${VERSION_ID:-}")"
	[ -n "$id" ] || glyndor_fail "${PRETTY_NAME:-this system} is not served (Fedora 44 and 45, AlmaLinux, Rocky and RHEL 9 and 10, Amazon Linux 2023, openSUSE Leap 16.1 and Tumbleweed)"
	if ! command -v gpg > /dev/null 2>&1; then
		echo "install-$GLYNDOR_PRODUCT: installing gnupg2, needed to check the repository key"
		case "$id" in
			leap16.1 | tumbleweed) zypper --non-interactive install gpg2 || glyndor_fail "cannot install gnupg2" ;;
			*) dnf -y install gnupg2 || glyndor_fail "cannot install gnupg2" ;;
		esac
	fi
	for tool in $GLYNDOR_TOOLS; do command -v "$tool" > /dev/null 2>&1 || glyndor_fail "$tool is needed and was not found"; done

	work="$(mktemp -d)"
	trap 'rm -rf "$work"' EXIT
	curl -fsSL --user-agent glyndor-rpm --max-time 60 --connect-timeout 15 --proto '=https' --tlsv1.2 -o "$work/key.asc" "$GLYNDOR_BASE/glyndor-rpm-key.asc" \
		|| glyndor_fail "cannot download the repository key"
	glyndor_check_key "$work/key.asc" || glyndor_fail "the key at $GLYNDOR_BASE is not the one with fingerprint $GLYNDOR_FPR; nothing was installed"
	curl -fsSL --user-agent glyndor-rpm --max-time 60 --connect-timeout 15 --proto '=https' --tlsv1.2 -o "$work/glyndor.repo" "$GLYNDOR_BASE/$id/glyndor.repo" \
		|| glyndor_fail "cannot download the repository file of $id"
	glyndor_check_repo "$work/glyndor.repo" || glyndor_fail "the repository file at $GLYNDOR_BASE/$id is not one the channel gives out; nothing was installed"
	install -D -m 644 "$work/key.asc" "$GLYNDOR_KEY_FILE"
	rpm --import "$GLYNDOR_KEY_FILE"

	case "$id" in
		leap16.1 | tumbleweed)
			install -d "$GLYNDOR_ROOT/etc/zypp/repos.d"
			glyndor_repo_file "$work/glyndor.repo" > "$GLYNDOR_ROOT/etc/zypp/repos.d/glyndor.repo"
			install -d "$GLYNDOR_ROOT/etc/zypp/vendors.d"
			printf '[main]\nvendors = suse,opensuse,glyndor\n' > "$GLYNDOR_ROOT/etc/zypp/vendors.d/glyndor"
			zypper --non-interactive refresh glyndor
			zypper --non-interactive install --allow-vendor-change "$GLYNDOR_PRODUCT"
			glyndor_check_installed "$(glyndor_offer_zypper)"
			;;
		*)
			install -d "$GLYNDOR_ROOT/etc/yum.repos.d"
			glyndor_repo_file "$work/glyndor.repo" > "$GLYNDOR_ROOT/etc/yum.repos.d/glyndor.repo"
			glyndor_install_dnf
			;;
	esac
	echo "$GLYNDOR_PRODUCT installed from $GLYNDOR_BASE/$id"
}

if [ -z "${GLYNDOR_INSTALL_SOURCED:-}" ]; then glyndor_main "$@"; fi
