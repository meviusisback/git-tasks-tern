#!/usr/bin/env bash
# Deterministic mutation proofs: each mutation removes one approved guard in a
# temporary copy and asserts the focused suite fails. Usage:
#   bash tests/mutation_proofs.sh
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/lib" "$work/tests"
cp "$root/host.luau" "$work/host.luau"
cp "$root"/lib/*.luau "$work/lib/"
cp "$root"/tests/*.luau "$root"/tests/*.sh "$work/tests/"

ROOT="$root" WORK="$work" python3 - <<'PY'
import os
import subprocess
from pathlib import Path

root = Path(os.environ["ROOT"])
work = Path(os.environ["WORK"])

files = [
    "host.luau",
    "lib/gh.luau",
    "lib/util.luau",
    "lib/views.luau",
    "tests/run_silent_cache_tests.sh",
    "tests/silent_cache_tests.luau",
]

mutations = [
    (
        "part1_gui_no_progress_branch",
        [(
            "lib/views.luau",
            "\tif state.look == \"gui\" then\n\t\ttable.insert(main_children, 1, gui_header(state, primary_actions))\n\t\tif state.itemsError and #(state.items or {}) == 0 then",
            "\tif state.look == \"gui\" then\n\t\ttable.insert(main_children, 1, gui_header(state, primary_actions))\n\t\tif state.itemsLoading and #(state.items or {}) == 0 then\n\t\t\ttable.insert(main_children, with_key(ui.progress(nil, \"Loading tasks across \" .. #state.repos .. \" repositories…\"), \"loading\"))\n\t\telseif state.itemsError and #(state.items or {}) == 0 then",
        )],
    ),
    (
        "part1_tui_no_progress_branch",
        [(
            "lib/views.luau",
            "\tif #state.repos > 0 then\n\t\tlocal visible = views.visible(state)\n\t\tif state.itemsError and #(state.items or {}) == 0 then",
            "\tif #state.repos > 0 then\n\t\tlocal visible = views.visible(state)\n\t\tif state.itemsLoading and #(state.items or {}) == 0 then\n\t\t\ttable.insert(main_children, with_key(ui.progress(nil, \"Loading tasks across \" .. #state.repos .. \" repositories…\"), \"loading\"))\n\t\telseif state.itemsError and #(state.items or {}) == 0 then",
        )],
    ),
    (
        "part2_cache_hydration_before_render",
        [(
            "host.luau",
            "\t\tif cached then\n\t\t\tstate.items = table.clone(cached.items)\n\t\t\tstate.fetchedAt = cached.savedAt\n\t\tend\n\t\tsync_selection(state)\n\t\tif cached then\n\t\t\tpublish_widget(state)\n\t\tend",
            "\t\tif cached then\n\t\t\tstate.fetchedAt = cached.savedAt\n\t\tend\n\t\tsync_selection(state)\n\t\tif cached then\n\t\t\tpublish_widget(state)\n\t\tend",
        )],
    ),
    (
        "part2_cache_persist_to_kv",
        [(
            "host.luau",
            "\ttern.kv.set(ITEMS_CACHE_KEY, map)",
            "\tstate.itemsCache = map",
        )],
    ),
    (
        "part2_cache_repos_key_load",
        [(
            "host.luau",
            "\tif raw.reposKey ~= repos_key then\n\t\treturn nil\n\tend",
            "\tif false then\n\t\treturn nil\n\tend",
        )],
    ),
    (
        "part2_cache_repos_key_lookup",
        [(
            "host.luau",
            "\tif entry.reposKey ~= util.repos_signature(state.repos) then\n\t\treturn nil\n\tend",
            "\tif false then\n\t\treturn nil\n\tend",
        )],
    ),
    (
        "part2_cache_corrupt_fail_closed",
        [(
            "host.luau",
            "\t\tlocal clean = sanitize_cached_item(raw_items[i], bucket, allowed_repos)\n\t\tif not clean then\n\t\t\treturn nil\n\t\tend",
            "\t\tlocal clean = sanitize_cached_item(raw_items[i], bucket, allowed_repos)\n\t\tif not clean then\n\t\t\tclean = raw_items[i]\n\t\tend",
        )],
    ),
    (
        "part2_cache_oversized_reject",
        [(
            "host.luau",
            "\tif type(k) ~= \"number\" or k ~= math.floor(k) or k < 1 or k > max then",
            "\tif type(k) ~= \"number\" or k ~= math.floor(k) or k < 1 then",
        )],
    ),
    (
        "part2_cache_sanitize_cached_rows",
        [(
            "host.luau",
            "\treturn gh.normalize_row(raw.repo, raw, kind)",
            "\treturn raw",
        )],
    ),
    (
        "part3_graphql_chunk_15",
        [(
            "lib/gh.luau",
            "gh.LIST_CHUNK = 15",
            "gh.LIST_CHUNK = 30",
        )],
    ),
    (
        "part3_repo_ok_injection_guard",
        [
            (
                "lib/util.luau",
                "\tlocal owner, name = string.match(r, \"^([A-Za-z0-9_.%-]+)/([A-Za-z0-9_.%-]+)$\")",
                "\tlocal owner, name = string.match(r, \"^([^/]+)/(.+)$\")",
            ),
            (
                "lib/gh.luau",
                "\t\tlocal owner, name = string.match(repo, \"^([A-Za-z0-9_.%-]+)/([A-Za-z0-9_.%-]+)$\")",
                "\t\tlocal owner, name = string.match(repo, \"^([^/]+)/(.+)$\")",
            ),
        ],
    ),
    (
        "part3_changes_client_filter",
        [(
            "lib/gh.luau",
            "\t\t\t\t\t\tif not changes or string.upper(tostring(row.reviewDecision or \"\")) == \"CHANGES_REQUESTED\" then",
            "\t\t\t\t\t\tif true then",
        )],
    ),
    (
        "part3_graphql_title_sanitization",
        [
            (
                "lib/gh.luau",
                "\t\ttitle = safe_str(node.title, 300),",
                "\t\ttitle = if type(node.title) == \"string\" then node.title else \"\",",
            ),
            (
                "lib/gh.luau",
                "\t\ttitle = safe_str(row.title, 300),",
                "\t\ttitle = if type(row.title) == \"string\" then row.title else \"\",",
            ),
        ],
    ),
    (
        "part3_graphql_error_sanitization",
        [
            (
                "lib/gh.luau",
                "\t\t\t\tlocal msg = safe_str(e.message, 300)",
                "\t\t\t\tlocal msg = tostring(e.message or \"\")",
            ),
            (
                "lib/gh.luau",
                "\t\t\t\t\tdetail = safe_str(global_error or (if parsed == nil then raw else stderr), 300),",
                "\t\t\t\t\tdetail = global_error or (if parsed == nil then raw else stderr),",
            ),
        ],
    ),
    (
        "part3_rate_limit_classification",
        [
            (
                "lib/gh.luau",
                "\tif is_rate_limit_text(err) then",
                "\tif false then",
            ),
            (
                "lib/gh.luau",
                "\t\t\tif rate_limited or is_rate_limit_text(stderr) then",
                "\t\t\tif rate_limited then",
            ),
        ],
    ),
    (
        "part3_rate_limit_backoff_clamp",
        [(
            "host.luau",
            "\t\t\tdelay = math.clamp((wait_s + 5) * 1000, RATE_LIMIT_MIN_MS, RATE_LIMIT_MAX_MS)",
            "\t\t\tdelay = (wait_s + 5) * 1000",
        )],
    ),
    (
        "part3_poll_after_refresh_completion",
        [(
            "host.luau",
            "\t\tarm_poll(state, POLL_MS)\n\t\trefresh_worktree_meta_batch(state, { pr_items = items, check_pr = false })",
            "\t\trefresh_worktree_meta_batch(state, { pr_items = items, check_pr = false })",
        )],
    ),
    (
        "part4_no_detail_worktree_poll",
        [(
            "host.luau",
            "\t\telse\n\t\t\t-- Do not poll every worktree while a detail/setup screen is open.\n\t\t\tarm_poll(state, POLL_MS)\n\t\tend",
            "\t\telse\n\t\t\trefresh_worktree_meta_batch(state, { check_pr = true })\n\t\t\tarm_poll(state, POLL_MS)\n\t\tend",
        )],
    ),
    (
        "part4_no_double_worktree_batch_in_poll",
        [(
            "host.luau",
            "\t\t\tif not state.itemsLoading then\n\t\t\t\t-- Completion of refresh_list arms the next poll.\n\t\t\t\trefresh_list(state, true)\n\t\t\tend",
            "\t\t\tif not state.itemsLoading then\n\t\t\t\t-- Completion of refresh_list arms the next poll.\n\t\t\t\trefresh_list(state, true)\n\t\t\t\trefresh_worktree_meta_batch(state, { check_pr = true })\n\t\t\tend",
        )],
    ),
    (
        "part4_settings_unchanged_skip",
        [(
            "host.luau",
            "\tlocal dirty = state.settingsDirty == true\n\tstate.settingsDirty = false",
            "\tlocal dirty = true\n\tstate.settingsDirty = false",
        )],
    ),
    (
        "part4_picker_unchanged_skip",
        [(
            "host.luau",
            "\tlocal dirty = state.pickerDirty == true\n\tstate.pickerDirty = false",
            "\tlocal dirty = true\n\tstate.pickerDirty = false",
        )],
    ),
    (
        "part4_save_back_not_double_refresh",
        [(
            "host.luau",
            "\tstate.settingsSaved = true\n\tstate.settingsDirty = false\n\tstate.pickerDirty = false",
            "\tstate.settingsSaved = true\n\tstate.settingsDirty = true\n\tstate.pickerDirty = false",
        )],
    ),
    (
        "part4_single_repo_scoped_refresh",
        [(
            "host.luau",
            "\tgh.list_items({ repo }, list_state, function(items: { any }, warnings: { string }, fatal: any)",
            "\tgh.list_items(state.repos, list_state, function(items: { any }, warnings: { string }, fatal: any)",
        )],
    ),
    (
        "part2_cache_membership_load",
        [(
            "host.luau",
            "if type(raw.repo) ~= \"string\" or #raw.repo > 800 or not util.repo_ok(raw.repo) or not repo_is_allowed(allowed_repos, raw.repo) then",
            "if type(raw.repo) ~= \"string\" or #raw.repo > 800 or not util.repo_ok(raw.repo) then",
        )],
    ),
    (
        "part2_cache_membership_lookup",
        [(
            "host.luau",
            "\t\tif type(it) ~= \"table\" or not repo_is_allowed(allowed, it.repo) then",
            "\t\tif type(it) ~= \"table\" then",
        )],
    ),
    (
        "part2_worktree_repo_from_meta",
        [(
            "host.luau",
            "\t\tlocal repo = meta.repo",
            "\t\tlocal repo = if type(raw.repo) == \"string\" then util.safe_text(raw.repo, 200) else meta.repo",
        )],
    ),
    (
        "part2_cache_future_saved_at_load",
        [(
            "host.luau",
            "\t\tor saved_at < 0 or saved_at > current + CACHE_FUTURE_SKEW_S then",
            "\t\tor saved_at < 0 then",
        )],
    ),
    (
        "part2_cache_future_saved_at_lookup",
        [(
            "host.luau",
            "\t\tor saved < 0 or saved > now + CACHE_FUTURE_SKEW_S then",
            "\t\tor saved < 0 then",
        )],
    ),
    (
        "part2_cache_state_allowlist",
        [(
            "host.luau",
            "\tif type(raw.state) ~= \"string\" or #raw.state > 80 or not ALLOWED_ITEM_STATES[string.upper(raw.state)] then",
            "\tif type(raw.state) ~= \"string\" or #raw.state > 80 then",
        )],
    ),
    (
        "part2_cache_raw_byte_cap",
        [(
            "host.luau",
            "\tif type(raw.title) ~= \"string\" or #raw.title > 1200 or type(raw.author) ~= \"string\" or #raw.author > 400 then",
            "\tif type(raw.title) ~= \"string\" or type(raw.author) ~= \"string\" or #raw.author > 400 then",
        )],
    ),
    (
        "part2_cache_labels_pair_cap",
        [(
            "host.luau",
            "\tlocal label_count = bounded_array_len(raw.labels, 50)",
            "\tlocal label_count = #raw.labels",
        )],
    ),
    (
        "part2_cache_dedup_keep_first",
        [(
            "host.luau",
            "\t\tif not seen[key] then",
            "\t\tif true then",
        )],
    ),
    (
        "part2_cache_warnings_full",
        [(
            "host.luau",
            "\t\tlocal warning_list = warnings or {}\n\t\tif #warning_list > 0 then\n\t\t\tstate.itemsError = { kind = \"failed\", text = \"Could not load every repository.\", detail = warning_list[1] }\n\t\t\tstate.itemsWarnings = warning_list\n\t\t\tsync_selection(state)\n\t\t\tpublish_widget(state)\n\t\t\tcx:render()\n\t\t\tarm_poll(state, POLL_MS)\n\t\t\treturn\n\t\tend",
            "\t\tlocal warning_list = warnings or {}\n\t\tif false then\n\t\t\treturn\n\t\tend",
        )],
    ),
    (
        "part2_cache_warnings_slice",
        [(
            "host.luau",
            "\t\tlocal warning_list = warnings or {}\n\t\tif #warning_list > 0 then\n\t\t\tstate.itemsError = { kind = \"failed\", text = \"Could not refresh repository.\", detail = warning_list[1] }\n\t\t\tstate.cx:render()\n\t\t\treturn\n\t\tend",
            "\t\tlocal warning_list = warnings or {}\n\t\tif false then\n\t\t\treturn\n\t\tend",
        )],
    ),
    (
        "part2_cache_slice_repo_generation",
        [(
            "host.luau",
            "\t\tif state.listGen ~= gen or current_bucket(state) ~= bucket or repo_gens[repo] ~= repo_gen then",
            "\t\tif state.listGen ~= gen or current_bucket(state) ~= bucket then",
        )],
    ),
    (
        "part2_cache_roots_write_through",
        [(
            "host.luau",
            "\t\t\tstate.itemsCache[\"worktree\"] = nil\n\t\t\ttern.kv.set(ITEMS_CACHE_KEY, state.itemsCache)",
            "\t\t\tstate.itemsCache[\"worktree\"] = nil",
        )],
    ),
    (
        "part4_f4_spawn_error_sanitize",
        [(
            "lib/gh.luau",
            "\t\t\tdetail = safe_str(result.spawn_error, 300),",
            "\t\t\tdetail = tostring(result.spawn_error),",
        )],
    ),
    (
        "part4_f4_rate_limit_repo_name",
        [
            (
                "lib/gh.luau",
                "local function is_rate_limit_text(text: any): boolean\n\tlocal lower = string.lower(tostring(text or \"\"))\n\tfor _, phrase in NON_RATE_TEXT do\n\t\tif string.find(lower, phrase, 1, true) ~= nil then\n\t\t\treturn false\n\t\tend\n\tend\n\treturn string.find(lower, \"rate limit\", 1, true) ~= nil\n\t\tor string.find(lower, \"rate limited\", 1, true) ~= nil\n\t\tor string.find(lower, \"http 429\", 1, true) ~= nil\n\t\tor string.find(lower, \"too many requests\", 1, true) ~= nil\nend",
                "local function is_rate_limit_text(text: any): boolean\n\tlocal lower = string.lower(tostring(text or \"\"))\n\treturn string.find(lower, \"rate limit\", 1, true) ~= nil\n\t\tor string.find(lower, \"rate_limit\", 1, true) ~= nil\n\t\tor string.find(lower, \"rate limited\", 1, true) ~= nil\nend",
            ),
            (
                "lib/gh.luau",
                "\t\t\t\tlocal non_rate_type = kind ~= \"\" and kind ~= \"RATE_LIMITED\" and NON_RATE_GQL_TYPES[kind] == true\n\t\t\t\tlocal is_rate = kind == \"RATE_LIMITED\" or ((not non_rate_type) and is_rate_limit_text(msg))",
                "\t\t\t\tlocal is_rate = kind == \"RATE_LIMITED\" or is_rate_limit_text(msg)",
            ),
        ],
    ),
    (
        "start_nw_note_single_line",
        [(
            "host.luau",
            "\tstate.nwNote = util.summarize_line(prompt, 120)",
            "\tstate.nwNote = prompt",
        )],
    ),
    (
        "start_recent_repo_validation",
        [(
            "lib/util.luau",
            "\t\tif type(value) == \"string\" and #value <= 200 and value ~= \"No project\" and util.repo_ok(value) then",
            "\t\tif type(value) == \"string\" and #value <= 200 then",
        )],
    ),
    (
        "start_pr_query_preserved",
        [(
            "host.luau",
            "\t\tstart_open_list(state, prompt)",
            "\t\tstart_open_list(state, state.startPrompt)",
        )],
    ),
    (
        "start_recent_start_tab_skip",
        [(
            "host.luau",
            "\t\t\t\tlocal skip = program == \"git-tasks.start\" or title == \"Git Tasks · start\"",
            "\t\t\t\tlocal skip = false",
        )],
    ),
    (
        "start_files_gen_guard",
        [(
            "host.luau",
            "\t\tif not alive(state) or state.startFilesGen ~= gen then",
            "\t\tif not alive(state) then",
        )],
    ),
    (
        "start_f1_candidate_cap",
        [(
            "host.luau",
            "\tif #candidates > start_page.START_IMAGE_MAX then",
            "\tif false then",
        )],
    ),
    (
        "start_f1_raw_text_cap",
        [(
            "host.luau",
            "\tif #text > start_page.START_PASTE_TEXT_MAX then",
            "\tif false then",
        )],
    ),
    (
        "start_clipboard_cap_before_paste",
        [(
            "host.luau",
            "\t\tif #start_page.start_images(state) >= start_page.START_IMAGE_MAX then",
            "\t\tif false then",
        )],
    ),
    (
        "start_clipboard_magic_check",
        [(
            "host.luau",
            "\t\t\tif start_image_sniff(bytes) ~= mime then",
            "\t\t\tif false then",
        )],
    ),
    (
        "start_clipboard_generation_guard",
        [(
            "host.luau",
            "\tif (tonumber(state.startClipGen) or 0) ~= gen then",
            "\tif false then",
        )],
    ),
    (
        "start_clipboard_wayland_check",
        [(
            "host.luau",
            "\t\tif (tern.getenv(\"WAYLAND_DISPLAY\") or \"\") == \"\" then",
            "\t\tif false then",
        )],
    ),
]

def restore():
    for rel in files:
        dst = work / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_text((root / rel).read_text())

# Sanity: unmutated suite passes in the temporary copy.
restore()
baseline = subprocess.run(
    ["bash", str(work / "tests/run_silent_cache_tests.sh")],
    cwd=work,
    text=True,
    capture_output=True,
)
if baseline.returncode != 0:
    print(baseline.stdout)
    print(baseline.stderr)
    raise SystemExit("baseline focused suite fails in mutation workspace")

killed = []
escaped = []
for name, replacements in mutations:
    restore()
    applied = True
    for rel, old, new in replacements:
        path = work / rel
        text = path.read_text()
        if old not in text:
            print(f"MUTATION-BROKEN {name}: target not found in {rel}")
            applied = False
            break
        if text.count(old) != 1:
            print(f"MUTATION-BROKEN {name}: target appears {text.count(old)} times in {rel}")
            applied = False
            break
        path.write_text(text.replace(old, new, 1))
    if not applied:
        escaped.append(name)
        continue
    res = subprocess.run(
        ["bash", str(work / "tests/run_silent_cache_tests.sh")],
        cwd=work,
        text=True,
        capture_output=True,
    )
    if res.returncode == 0:
        escaped.append(name)
        print(f"ESCAPED {name}: mutated code still passed")
    else:
        first_fail = ""
        for line in (res.stdout + "\n" + res.stderr).splitlines():
            if line.startswith("FAIL ") or "silent cache tests failed" in line or "stacktrace" in line:
                first_fail = line.strip()
                break
        killed.append(name)
        print(f"KILLED {name}" + (f" ({first_fail})" if first_fail else ""))

restore()
print(f"mutation_proofs: {len(killed)} killed, {len(escaped)} escaped")
if escaped:
    print("escaped: " + ", ".join(escaped))
    raise SystemExit(1)
PY
