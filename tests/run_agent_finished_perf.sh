#!/usr/bin/env bash
# Bundles the plugin sources into one Luau test script (the Luau CLI has no
# file-read API) and runs the window-half agent_finished hook performance test.
# Usage (from anywhere): bash tests/run_agent_finished_perf.sh
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

out="$(mktemp ./.agent_finished_perf.XXXXXX.luau)"
trap 'rm -f "$out"' EXIT

{
	printf 'local TEST_SOURCES = {\n'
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
	printf '}\n'
	cat tests/agent_finished_perf.luau
} > "$out"

mise x luau@0.751 -- luau "$out"
