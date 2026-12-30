#!/usr/bin/env bash
# Exercises the fixed shell helper in host.luau that saves raw clipboard image
# bytes: private 0700/0600 permissions, symlink refusals, binary round-trip
# (SHA-256), and stale clipboard-* pruning. Usage: bash tests/clipboard_paste_shell_tests.sh
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

python3 - "$root/host.luau" "$work/save.sh" <<'PY'
import re
import sys

source = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r"clipboard\.SAVE_SCRIPT = \[=\[(.*?)\]=]", source, re.S)
if not match:
    raise SystemExit("clipboard.SAVE_SCRIPT not found in host.luau")
open(sys.argv[2], "w", encoding="utf-8").write(match.group(1))
PY

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

run_save() {
	local dir="$1"
	local file="$2"
	local input="$3"
	set +e
	/bin/sh "$work/save.sh" "$dir" "$file" < "$input"
	local status=$?
	set -e
	printf '%s' "$status"
}

png="$root/docs/tasks.png"
[ -f "$png" ] || fail "fixture PNG missing: $png"

# Happy path: private directory/file modes and exact binary bytes.
dir="$work/private dir"
file="$dir/clipboard-100-1.png"
status="$(run_save "$dir" "$file" "$png")"
[ "$status" = "0" ] || fail "happy path exit $status"
[ -d "$dir" ] || fail "private directory not created"
[ "$(stat -c %a "$dir")" = "700" ] || fail "directory mode $(stat -c %a "$dir") != 700"
[ "$(stat -c %a "$file")" = "600" ] || fail "file mode $(stat -c %a "$file") != 600"
cmp -s "$png" "$file" || fail "saved PNG bytes differ from input"
[ "$(sha256sum "$png" | cut -d' ' -f1)" = "$(sha256sum "$file" | cut -d' ' -f1)" ] || fail "saved PNG SHA-256 differs"

# Symlinked directory refused without writing through it.
target="$work/symlink-dir-target"
mkdir -p "$target"
ln -s "$target" "$work/linkdir"
status="$(run_save "$work/linkdir" "$work/linkdir/clipboard-1-1.png" "$png")"
[ "$status" = "42" ] || fail "symlinked directory exit $status != 42"
[ -z "$(ls -A "$target")" ] || fail "wrote through symlinked directory"

# Symlinked file refused and target untouched.
linkdir="$work/filelinkdir"
mkdir -p "$linkdir"
secret="$work/secret.txt"
printf 'keep' > "$secret"
ln -s "$secret" "$linkdir/clipboard-1-1.png"
status="$(run_save "$linkdir" "$linkdir/clipboard-1-1.png" "$png")"
[ "$status" = "44" ] || fail "symlinked file exit $status != 44"
[ "$(cat "$secret")" = "keep" ] || fail "symlinked file target was modified"

# Existing regular file refused and untouched.
existing="$linkdir/clipboard-1-2.png"
printf 'existing' > "$existing"
status="$(run_save "$linkdir" "$existing" "$png")"
[ "$status" = "44" ] || fail "existing file exit $status != 44"
[ "$(cat "$existing")" = "existing" ] || fail "existing file was overwritten"

# Non-directory target refusing as unsafe directory.
notdir="$work/notdir"
printf 'file' > "$notdir"
status="$(run_save "$notdir" "$work/never.png" "$png")"
[ "$status" = "42" ] || fail "non-directory dir exit $status != 42"

# Prune stale generated files only; keep recent, unrelated and symlinked entries.
prune="$work/prune"
mkdir -m 700 "$prune"
old="$prune/clipboard-100-1.png"
recent="$prune/clipboard-100-2.png"
other="$prune/notes.txt"
new="$prune/clipboard-100-4.png"
prune_target="$work/prune-target"
printf 'old' > "$old"
printf 'recent' > "$recent"
printf 'other' > "$other"
printf 'target' > "$prune_target"
ln -s "$prune_target" "$prune/clipboard-100-3.png"
touch -d '8 days ago' "$old"
touch -d '1 day ago' "$recent" "$other"
touch -h -d '8 days ago' "$prune/clipboard-100-3.png"
status="$(run_save "$prune" "$new" "$png")"
[ "$status" = "0" ] || fail "prune run exit $status"
[ ! -e "$old" ] || fail "stale clipboard file was not pruned"
[ -e "$recent" ] || fail "recent clipboard file was deleted"
[ -e "$other" ] || fail "unrelated file was deleted"
[ -L "$prune/clipboard-100-3.png" ] || fail "stale symlink was removed unexpectedly"
[ "$(cat "$prune_target")" = "target" ] || fail "pruning followed a symlink"
[ -f "$new" ] || fail "new clipboard file missing"
[ "$(stat -c %a "$new")" = "600" ] || fail "new clipboard file mode $(stat -c %a "$new") != 600"

printf 'clipboard_paste_shell_tests: all checks passed\n'
