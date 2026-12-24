#!/usr/bin/env bash
#
# The rule a line of config/published.txt answers to, shared by the order check (check-release-order.sh) and the
# recovery (recover.sh), so that the two read the record the same way. Sourced, not run; the function answers with its
# status and never ends the shell that calls it.
# shellcheck shell=bash

# record_line_ok <state> <revision> <sha256> <extra>: 0 when the fields of a line of the record are `new` with nothing after
# it, or `published` with a revision of 9 to 11 digits (the time the repository was last served at) and the sha256 of its
# repomd.xml, 64 lowercase hex, and nothing after them. Any other state, or a field that does not fit, is 1.
record_line_ok() {
	[ -z "${4:-}" ] || return 1
	case "${1:-}" in
		new) [ -z "${2:-}${3:-}" ] ;;
		published) [[ "${2:-}" =~ ^[0-9]{9,11}$ && "${3:-}" =~ ^[0-9a-f]{64}$ ]] ;;
		*) return 1 ;;
	esac
}
