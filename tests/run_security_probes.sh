#!/usr/bin/env bash
# Bundles the plugin sources into the Luau probe script (the Luau CLI has no
# file-read API) and runs the deterministic F1-F7 security probes.
# Usage (from anywhere): bash tests/run_security_probes.sh
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

out="$(mktemp ./.security_probes.XXXXXX.luau)"
trap 'rm -f "$out"' EXIT

{
	printf 'local PROBE_SOURCES = {\n'
	printf '\tmodules = {\n'
	for pair in "util:lib/util.luau" "url:lib/url.luau" "gh:lib/gh.luau" "git:lib/git.luau" "providers:lib/providers.luau" "worktree:lib/worktree.luau" "diff:lib/diff.luau" "views:lib/views.luau"; do
		name="${pair%%:*}"
		file="${pair#*:}"
		printf '\t\t%s = [====================[\n' "$name"
		cat "$file"
		printf '\n]====================],\n'
	done
	printf '\t},\n'
	printf '\twindow = [====================[\n'
	cat window.luau
	printf '\n]====================],\n'
	printf '\thost = [====================[\n'
	cat host.luau
	printf '\n]====================],\n'
	printf '}\n'
	cat tests/security_probes.luau
} > "$out"

mise x luau@0.751 -- luau "$out"
