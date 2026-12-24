# shellcheck shell=bash
# Sourced, not run: the one reader of the revision of an index, shared by sync-tree.sh, keep-index-pairs.sh and
# recover.sh. It reads only the <revision> element, so an index whose other entries have another shape is still
# kept and compared. Nothing here checks the rest of the index: scripts/verify/repo-state.py does that for the
# trees this repository builds.

# revision_of <repomd.xml>: the revision the index carries, or nothing
revision_of() {
	local r
	r="$(head -c 1048576 "$1" | sed -n 's|.*<revision>\([0-9]*\)</revision>.*|\1|p')"
	r="${r%%$'\n'*}"
	[[ "$r" =~ ^[0-9]{9,11}$ ]] && printf '%s' "$r"
	return 0
}
