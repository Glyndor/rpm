#!/usr/bin/env bash
# Helper for the tests that simulate a publication through the chain scripts (assemble-tree, sign-tree, rehearse-tree).
# Sourced after lib.sh and tree.sh, once fx_init has run. fx_root makes a copy, inside the caller's scratch folder, of
# the folders the chain reads through its own root (scripts/ and config/ of this repository, and the test's keys in
# keyring/: the archive key stands for glyndor-rpm-key.asc, and the release files of $FX_WORK/keyring replace the
# committed ones). The copy's config/published.txt is the all-new fixture, the record before the first publication, so
# a simulated first publication against an empty server is accepted as one. A script run from the copy resolves its
# root to the copy and reads the copy's record, never the repository's, so the record of the repository is not touched.
# The copy is made from the working folders, never from .git. Requires: cp, cmp, awk, sort.
FX_FIXTURE_RECORD="$FX_REPO/tests/fixtures/rpm/published-all-new.txt"

fx_root() { # <folder> [real]: a copy of the chain's root; the record is the fixture unless `real` is given, then the repository's own
	local dest="$1"
	rm -rf "${dest:?}"; mkdir -p "$dest/keyring"
	cp -R "$FX_REPO/scripts" "$FX_REPO/config" "$dest/"
	cp "$FX_WORK/keyring"/* "$dest/keyring/"
	cp "$FX_WORK/archive.asc" "$dest/keyring/glyndor-rpm-key.asc"
	[ "${2:-}" = real ] || cp "$FX_FIXTURE_RECORD" "$dest/config/published.txt"
}

fx_record_revision() { # prints the highest revision the repository's own record holds, the one the channel serves today
	awk '$1 !~ /^#/ && NF >= 4 && $3 == "published" { print $4 }' "$FX_REPO/config/published.txt" | sort -n | tail -n 1
}
