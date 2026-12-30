-- Standalone Luau unit checks for lib/worktree.luau pure lifecycle logic.
-- Run: luau tests/worktree_unit.luau [--program-args <name-filter>]

local worktree = require("../lib/worktree")
local util = require("../lib/util")
local git = require("../lib/git")
local gh = require("../lib/gh")
local providers = require("../lib/providers")

local tests = {}
local function test(name: string, fn: () -> ())
	table.insert(tests, { name = name, fn = fn })
end

local with_settle_stores: any

local function eq(actual: any, expected: any, label: string?)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", label or "value", tostring(expected), tostring(actual)), 0)
	end
end

-- Naming priority -----------------------------------------------------------

test("naming_pr_priority", function()
	local r = worktree.compute_display_name({
		pr = { number = 12, title = "Fix split diff" },
		commit_subject = "feat: add viewer",
		ahead = 2,
		changes = { { status = " M", path = "src/a.luau" } },
		repo = "meviusisback/git-tasks-tern",
	})
	eq(r.displayName, "#12 Fix split diff")
	eq(r.nameSource, "pr")
end)

test("naming_commit_priority", function()
	local r = worktree.compute_display_name({
		commit_subject = "feat(worktree): add split diff viewer",
		ahead = 2,
		changes = { { status = " M", path = "src/a.luau" } },
		repo = "meviusisback/git-tasks-tern",
	})
	eq(r.displayName, "Add split diff viewer")
	eq(r.nameSource, "auto")
end)

test("naming_commit_cleanup", function()
	eq(worktree.clean_commit_subject("fix: correct typo"), "Correct typo")
	eq(worktree.clean_commit_subject("refactor(core)!: drop old path"), "Drop old path")
	eq(worktree.clean_commit_subject("plain subject"), "Plain subject")
end)

test("naming_uncommitted_single_untracked", function()
	local r = worktree.compute_display_name({
		ahead = 0,
		changes = { { status = "??", path = "src/new.luau" } },
		repo = "meviusisback/git-tasks-tern",
	})
	eq(r.displayName, "Add new.luau")
	eq(r.nameSource, "summary")
end)

test("naming_uncommitted_single_modified", function()
	local r = worktree.compute_display_name({
		changes = { { status = " M", path = "src/main.luau" } },
		repo = "meviusisback/git-tasks-tern",
	})
	eq(r.displayName, "Edit main.luau")
end)

test("naming_uncommitted_common_dir", function()
	eq(worktree.summarize_changes({
		{ status = " M", path = "src/a.luau" },
		{ status = " M", path = "src/b.luau" },
	}), "Update src/ (2 files)")
	eq(worktree.summarize_changes({
		{ status = " M", path = "src/x/a.luau" },
		{ status = "??", path = "src/y/b.luau" },
	}), "Update src/ (2 files)")
end)

test("naming_uncommitted_mixed", function()
	eq(worktree.summarize_changes({
		{ status = " M", path = "a.luau" },
		{ status = "??", path = "b.luau" },
		{ status = " M", path = "c.luau" },
	}), "a.luau, b.luau (+1)")
end)

test("naming_fallback_note", function()
	local r = worktree.compute_display_name({
		starting_note = "Polish worktree naming",
		repo = "meviusisback/git-tasks-tern",
	})
	eq(r.displayName, "Polish worktree naming")
	eq(r.nameSource, "auto")
end)

test("naming_fallback_generic", function()
	local r = worktree.compute_display_name({
		repo = "meviusisback/git-tasks-tern",
		changes = {},
	})
	eq(r.displayName, "New worktree (git-tasks-tern)")
	eq(r.nameSource, "auto")
end)

test("placeholder_name_detects_generic_fallback", function()
	local repo = "meviusisback/git-tasks-tern"
	local function meta(displayName: string, nameSource: string?): any
		return { displayName = displayName, nameSource = nameSource or "auto", repo = repo }
	end
	eq(worktree.is_placeholder_name(meta(worktree.fallback_display(repo))), true, "generic fallback")
	eq(worktree.is_placeholder_name(meta("")), true, "empty name")
	eq(worktree.is_placeholder_name(meta("Add split diff viewer")), false, "commit name")
	eq(worktree.is_placeholder_name(meta(worktree.fallback_display(repo), "manual")), false, "manual override")
	eq(worktree.is_placeholder_name(meta("#12 Fix split diff", "pr")), false, "pr name")
	eq(worktree.is_placeholder_name(meta("a.luau, b.luau (+1)", "summary")), true, "changed-files summary")
	eq(worktree.is_placeholder_name(meta("Gh.luau, git.luau (+3)")), true, "legacy auto summary name")
	eq(worktree.is_placeholder_name(meta("Add split diff viewer")), false, "spaced title is not a file summary")
	eq(worktree.is_file_summary_name("Update src/ (2 files)"), true, "common-dir summary")
	eq(worktree.is_file_summary_name("Fix the thing"), false, "plain title")
	eq(worktree.is_placeholder_name(nil), false, "missing meta")
end)

test("pane_title_clean_and_slug", function()
	eq(worktree.clean_pane_title("󰌹 LINK: Add GitHub repo link to sidebar"), "LINK: Add GitHub repo link to sidebar")
	eq(worktree.clean_pane_title("SIDEBAR: Fix title"), "SIDEBAR: Fix title")
	eq(worktree.clean_pane_title("   "), "")
	eq(worktree.clean_pane_title("àèìòù"), "àèìòù")
	eq(worktree.folder_slug("󰌹 LINK: Add GitHub repo link to sidebar"), "link-add-github-repo-link-to-sidebar")
	eq(worktree.folder_slug("🛠️"), "")
end)

test("naming_thread_title_beats_commit_and_dirty", function()
	local r = worktree.compute_display_name({
		thread_title = "󰌹 LINK: Add GitHub repo link to sidebar",
		commit_subject = "feat: something else",
		ahead = 2,
		changes = { { status = " M", path = "src/a.luau" } },
		repo = "meviusisback/git-tasks-tern",
	})
	eq(r.displayName, "LINK: Add GitHub repo link to sidebar")
	eq(r.nameSource, "auto")
	local pr = worktree.compute_display_name({
		thread_title = "LINK: Add GitHub repo link to sidebar",
		pr = { number = 17, title = "PR title" },
		repo = "meviusisback/git-tasks-tern",
	})
	eq(pr.displayName, "#17 PR title")
	eq(pr.nameSource, "pr")
end)

test("folder_rename_allowed_guards", function()
	local base = {
		nameSource = "auto",
		autoFolder = true,
		repo = "acme/demo",
		repoRoot = "/tmp/demo",
		displayName = "LINK: Add link",
	}
	local ok = worktree.folder_rename_allowed(base, { oldName = "49a5a591", newName = "link-add-link", upstream = "" })
	eq(ok, true, "auto provisional folder renames")
	eq(worktree.folder_rename_allowed(base, { oldName = "49a5a591", newName = "link-add-link", upstream = "origin/wt/x" }), false, "upstream freezes folder")
	eq(worktree.folder_rename_allowed({ nameSource = "manual", autoFolder = true }, { oldName = "a", newName = "b" }), false, "manual freezes folder")
	eq(worktree.folder_rename_allowed({ nameSource = "pr", autoFolder = true }, { oldName = "a", newName = "b" }), false, "pr freezes folder")
	eq(worktree.folder_rename_allowed({ nameSource = "auto", autoFolder = true, prNumber = 3 }, { oldName = "a", newName = "b" }), false, "linked pr freezes folder")
	eq(worktree.folder_rename_allowed({ nameSource = "auto", autoFolder = false }, { oldName = "a", newName = "b" }), false, "not auto-managed")
	eq(worktree.folder_rename_allowed(base, { oldName = "a", newName = "a" }), false, "unchanged")
	eq(worktree.folder_rename_allowed(base, { oldName = "a", newName = "bad name" }), false, "invalid slug")
	eq(worktree.folder_rename_allowed(base, { oldName = "a", newName = "b", fileExists = true }), false, "collision")
	eq(worktree.is_generic_agent_title("omp-sandboxed"), true, "wrapper command is generic")
	eq(worktree.is_generic_agent_title("omp-sandboxed-3"), true, "suffixed wrapper command is generic")
	eq(worktree.is_generic_agent_title("omp-2"), true, "suffixed provider is generic")
	eq(worktree.is_generic_agent_title("󰌹 omp"), true, "bare provider with icon is generic")
	eq(worktree.is_generic_agent_title("codex --sandbox workspace-write"), true, "sandboxed command is generic")
	eq(worktree.is_generic_agent_title("OMP: Fix sidebar lag"), false, "task title mentioning provider is not generic")
	eq(worktree.is_generic_agent_title("Fix omp-sandboxed symlink bug"), false, "task title mentioning wrapper is not generic")
	eq(worktree.folder_rename_allowed(base, { oldName = "d74c0bc7", newName = "omp-sandboxed" }), false, "generic wrapper freezes folder")
	eq(worktree.folder_rename_allowed(base, { oldName = "d74c0bc7", newName = "omp-sandboxed-3" }), false, "suffixed generic wrapper freezes folder")
	eq(worktree.folder_rename_allowed(base, { oldName = "4b7ab8a2", newName = "omp" }), false, "generic provider freezes folder")
	eq(worktree.folder_rename_allowed(base, { oldName = "4b7ab8a2", newName = "omp-2" }), false, "suffixed generic provider freezes folder")
	eq(worktree.folder_rename_allowed(base, { oldName = "d74c0bc7", newName = "fix-omp-sandboxed-symlink-bug" }), true, "real title mentioning wrapper renames")
	eq(worktree.is_generic_terminal_title("d74c0bc7"), true, "hex worktree id is generic terminal title")
	eq(worktree.is_generic_terminal_title("zsh"), true, "shell name is generic terminal title")
	eq(worktree.is_generic_terminal_title("omp-2"), true, "suffixed agent name is generic terminal title")
	eq(worktree.is_generic_terminal_title("setl-show-settle-button-for-agent-panes", { "/repo/.worktrees/setl-show-settle-button-for-agent-panes" }), true, "checkout folder basename is generic terminal title")
	eq(worktree.is_generic_terminal_title("d74c0bc7-extra", { "/repo/.worktrees/d74c0bc7-extra" }), true, "alias basename is generic terminal title")
	eq(worktree.is_generic_terminal_title("SETL: Show Settle button for agent panes only", { "/repo/.worktrees/d74c0bc7" }), false, "real title is not generic terminal title")
	local settled = table.clone(base)
	settled.settledAt = 1
	settled.settledReason = "manual"
	eq(worktree.folder_rename_allowed(settled, { oldName = "a", newName = "b" }), false, "settled freezes folder")
end)

test("alias_path_rewrite_follows_chains", function()
	local aliases = {
		["/repo/.worktrees/one"] = "/repo/.worktrees/two",
		["/repo/.worktrees/two"] = "/repo/.worktrees/three",
	}
	eq(worktree.resolve_alias_path("/repo/.worktrees/one", aliases), "/repo/.worktrees/three")
	eq(worktree.resolve_alias_path("/repo/.worktrees/one/sub/dir", aliases), "/repo/.worktrees/three/sub/dir")
	eq(worktree.resolve_alias_path("/repo/.worktrees/other", aliases), "/repo/.worktrees/other")
	eq(worktree.resolve_alias_path("/repo/.worktrees/one", {}), "/repo/.worktrees/one")
end)

test("normalize_meta_thread_title_and_auto_folder", function()
	local base = {
		repo = "acme/demo",
		repoRoot = "/tmp/demo",
		displayName = "New worktree (demo)",
		nameSource = "auto",
		provisionalBranch = true,
		createdAt = 1,
	}
	local function with(overrides: any): any
		local out = table.clone(base)
		for k, v in overrides do
			out[k] = v
		end
		return out
	end
	local meta = worktree.normalize_meta(base)
	eq(meta.autoFolder, true, "auto worktree defaults to auto folder")
	eq(meta.threadTitle, nil)
	local manual = worktree.normalize_meta(with({ nameSource = "manual" }))
	eq(manual.autoFolder, false, "manual name defaults folder fixed")
	local pr = worktree.normalize_meta(with({ prNumber = 4, prUrl = "https://github.com/acme/demo/pull/4", prState = "OPEN" }))
	eq(pr.autoFolder, false, "pr worktree defaults folder fixed")
	local titled = worktree.normalize_meta(with({ threadTitle = "LINK: Add link", autoFolder = true }))
	eq(titled.threadTitle, "LINK: Add link")
	eq(titled.autoFolder, true)
	eq(worktree.normalize_meta(with({ autoFolder = "yes" })), nil, "bad autoFolder rejected")
	eq(worktree.normalize_meta(with({ threadTitle = 7 })), nil, "bad threadTitle rejected")
end)

test("manual_override_lock", function()
	local r = worktree.compute_display_name({
		meta = { displayName = "My custom name", nameSource = "manual" },
		pr = { number = 12, title = "PR title" },
		commit_subject = "feat: commit subject",
		ahead = 1,
		repo = "meviusisback/git-tasks-tern",
	})
	eq(r.displayName, "My custom name")
	eq(r.nameSource, "manual")
end)

-- Branch auto-rename guard ---------------------------------------------------

test("branch_rename_allowed", function()
	local ok, why = worktree.branch_rename_allowed({
		provisionalBranch = true,
		nameSource = "auto",
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/add-split-diff-viewer",
		upstream = nil,
		prNumber = nil,
		branchExists = false,
	})
	eq(ok, true, "allowed")
	eq(why, nil)
end)

test("branch_rename_refused_upstream", function()
	local ok, why = worktree.branch_rename_allowed({
		provisionalBranch = true,
		nameSource = "auto",
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/feature",
		upstream = "origin/wt/task",
		prNumber = nil,
	})
	eq(ok, false, "upstream must refuse rename")
	eq(why, "has upstream")
end)

test("branch_rename_refused_pr", function()
	local ok, why = worktree.branch_rename_allowed({
		provisionalBranch = true,
		nameSource = "auto",
		prNumber = 12,
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/feature",
		upstream = nil,
		prNumber = 12,
	})
	eq(ok, false, "linked PR must refuse rename")
	eq(why, "linked PR")
end)

test("branch_rename_refused_not_provisional", function()
	local ok = worktree.branch_rename_allowed({
		provisionalBranch = false,
		nameSource = "auto",
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/feature",
	})
	eq(ok, false)
end)

test("branch_rename_refused_manual", function()
	local ok = worktree.branch_rename_allowed({
		provisionalBranch = true,
		nameSource = "manual",
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/feature",
	})
	eq(ok, false)
end)

test("branch_rename_refused_invalid", function()
	local ok, why = worktree.branch_rename_allowed({
		provisionalBranch = true,
		nameSource = "auto",
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/bad name",
	})
	eq(ok, false)
	eq(why, "invalid new branch")
end)

test("branch_rename_refused_collision", function()
	local ok, why = worktree.branch_rename_allowed({
		provisionalBranch = true,
		nameSource = "auto",
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/feature",
		branchExists = true,
	})
	eq(ok, false)
	eq(why, "collision")
end)

test("branch_rename_refused_same", function()
	local ok, why = worktree.branch_rename_allowed({
		provisionalBranch = true,
		nameSource = "auto",
	}, {
		oldBranch = "wt/task",
		newBranch = "wt/task",
	})
	eq(ok, false)
	eq(why, "unchanged")
end)

-- Cleanup pre-flight / prompts ----------------------------------------------

test("cleanup_preflight_clean", function()
	local p = worktree.cleanup_preflight(0, 0)
	eq(p.can_plain_delete, true)
	eq(p.needs_force, false)
end)

test("cleanup_preflight_dirty", function()
	local p = worktree.cleanup_preflight(2, 0)
	eq(p.can_plain_delete, false, "dirty blocks plain delete")
	eq(p.needs_force, true)
end)

test("cleanup_preflight_unpushed", function()
	local p = worktree.cleanup_preflight(0, 3)
	eq(p.can_plain_delete, false, "unpushed blocks plain delete")
	eq(p.needs_force, true)
end)

test("cleanup_default_delete_branch", function()
	eq(worktree.default_delete_branch("MERGED"), true)
	eq(worktree.default_delete_branch("OPEN"), false)
	eq(worktree.default_delete_branch("CLOSED"), false)
end)

test("cleanup_prompt_open", function()
	local p = worktree.cleanup_prompt({ prNumber = 12, prState = "OPEN" })
	eq(p ~= nil, true)
	eq(p.message, "PR #12 is open — Clean up worktree")
	eq(p.highlight, false)
	eq(p.key, "12:OPEN")
end)

test("cleanup_prompt_open_dismissed", function()
	local p = worktree.cleanup_prompt({ prNumber = 12, prState = "OPEN", cleanupDismissedKey = "12:OPEN" })
	eq(p, nil)
end)

test("cleanup_prompt_merged_after_open_dismissed", function()
	local p = worktree.cleanup_prompt({ prNumber = 12, prState = "MERGED", cleanupDismissedKey = "12:OPEN" })
	eq(p ~= nil, true, "OPEN dismissal must not hide MERGED prompt")
	eq(p.message, "PR #12 merged — Clean up worktree?")
	eq(p.highlight, true)
	eq(p.key, "12:MERGED")
end)

test("cleanup_prompt_closed", function()
	local p = worktree.cleanup_prompt({ prNumber = 7, prState = "CLOSED" })
	eq(p ~= nil, true)
	eq(p.message, "PR #7 closed — Clean up worktree?")
end)

test("cleanup_prompt_dismissed_merged", function()
	local p = worktree.cleanup_prompt({ prNumber = 12, prState = "MERGED", cleanupDismissedKey = "12:MERGED" })
	eq(p, nil)
end)

-- Deletion guard -------------------------------------------------------------

test("deletion_guard_allows_listed_secondary", function()
	local ok, why = worktree.deletion_guard("/tmp/repo", "/tmp/repo/.worktrees/abc", {
		{ path = "/tmp/repo", branch = "main" },
		{ path = "/tmp/repo/.worktrees/abc", branch = "wt/abc" },
	})
	eq(ok, true, "listed secondary worktree")
	eq(why, nil)
end)

test("deletion_guard_refuses_main_root", function()
	local ok, why = worktree.deletion_guard("/tmp/repo", "/tmp/repo", {
		{ path = "/tmp/repo", branch = "main" },
	})
	eq(ok, false, "main root must be refused")
	eq(why, "refusing to delete the main repository")
end)

test("deletion_guard_refuses_unregistered", function()
	local ok, why = worktree.deletion_guard("/tmp/repo", "/tmp/repo/.worktrees/evil", {
		{ path = "/tmp/repo", branch = "main" },
	})
	eq(ok, false, "unregistered path must be refused")
	eq(why, "path is not a registered secondary worktree")
end)

test("deletion_guard_refuses_dotdot", function()
	local ok, why = worktree.deletion_guard("/tmp/repo", "/tmp/repo/../repo/.worktrees/abc", {
		{ path = "/tmp/repo", branch = "main" },
		{ path = "/tmp/repo/.worktrees/abc", branch = "wt/abc" },
	})
	eq(ok, false, ".. traversal must be refused")
	eq(why, "path traversal refused")
end)

test("deletion_guard_refuses_relative", function()
	local ok, why = worktree.deletion_guard("/tmp/repo", ".worktrees/abc", {
		{ path = "/tmp/repo/.worktrees/abc", branch = "wt/abc" },
	})
	eq(ok, false)
	eq(why, "worktree path must be absolute")
end)

-- Parsing helpers ------------------------------------------------------------

test("parse_status_and_summary", function()
	local entries = worktree.parse_status_entries("?? new.luau\n M src/a.luau\nR  old.luau -> src/b.luau\n")
	eq(#entries, 3)
	eq(entries[1].status, "??")
	eq(entries[1].path, "new.luau")
	eq(entries[3].path, "src/b.luau")
	eq(worktree.summarize_changes(entries), "new.luau, a.luau (+1)")
end)

test("pr_helpers", function()
	eq(worktree.parse_pr_url("https://github.com/meviusisback/git-tasks-tern/pull/42"), 42)
	eq(worktree.parse_pr_url("nope"), nil)
	eq(worktree.pr_display_name(12, "Fix split diff"), "#12 Fix split diff")
	local matched = worktree.pr_from_items({
		{ kind = "pr", repo = "meviusisback/git-tasks-tern", number = 12, headRefName = "wt/abc", title = "Fix it", state = "MERGED", url = "https://github.com/x/y/pull/12", updatedAt = "2026-12-23T10:00:00Z" },
		{ kind = "issue", repo = "meviusisback/git-tasks-tern", number = 4, title = "Issue", state = "OPEN" },
	}, "meviusisback/git-tasks-tern", "wt/abc")
	eq(matched ~= nil, true)
	eq(matched.number, 12)
	eq(matched.state, "MERGED")
end)

-- Sanitizer / metadata hardening ---------------------------------------------

local BIDI = string.char(0xE2, 0x80, 0xAE) -- U+202E RIGHT-TO-LEFT OVERRIDE
local ESC = string.char(27)

test("safe_text_strips_bidi_ansi_and_controls", function()
	local out = worktree.safe_text("a" .. BIDI .. "b" .. ESC .. "[31mred" .. ESC .. "[0m" .. ESC .. "]0;x\7\nc", 80)
	eq(out, "abred c")
	eq(string.find(out, BIDI, 1, true), nil)
	eq(string.find(out, ESC, 1, true), nil)
end)

test("safe_text_utf8_cap_is_valid", function()
	local s = string.rep("😀", 120)
	local capped = worktree.safe_text(s, 10)
	eq(utf8.len(capped), 10)
	eq(worktree.safe_text(12345, 80), "")
	eq(worktree.safe_text("ok" .. string.char(0xFF) .. "!", 10), "ok!")
	local f4 = "a" .. "\u{034F}" .. "b" .. "\u{FE0F}" .. "c" .. "\u{FDD0}" .. "d" .. "\u{1FFFE}" .. "e"
	eq(worktree.safe_text(f4, 80), "abcde")
end)

test("all_producers_sanitize_bidi_and_esc", function()
	local pr_name = worktree.pr_display_name(12, "Fix" .. BIDI .. "it" .. ESC .. "[31m")
	eq(string.find(pr_name, BIDI, 1, true), nil)
	eq(string.find(pr_name, ESC, 1, true), nil)
	eq(pr_name, "#12 Fixit")
	local subject = worktree.clean_commit_subject("feat: bad" .. ESC .. "[31m" .. BIDI .. "name")
	eq(subject, "Badname")
	local summary = worktree.summarize_changes({ { status = "??", path = "evil" .. BIDI .. ESC .. "[31m.luau" } })
	eq(string.find(summary, BIDI, 1, true), nil)
	eq(string.find(summary, ESC, 1, true), nil)
	eq(summary, "Add evil.luau")
end)

test("normalize_meta_sanitizes_and_fails_closed", function()
	local base = {
		repo = "meviusisback/git-tasks-tern",
		repoRoot = "/tmp/repo",
		displayName = "Hello",
		nameSource = "auto",
		provisionalBranch = false,
		createdAt = 123,
	}
	local ok = worktree.normalize_meta(base)
	eq(ok ~= nil, true)
	local dismissed = table.clone(base)
	dismissed.cleanupDismissedKey = "12:MERGED"
	eq(worktree.normalize_meta(dismissed) ~= nil, true, "valid dismissal key")
	local linked = table.clone(base)
	linked.prNumber = 12
	linked.prState = "MERGED"
	linked.prBranch = "wt/fix"
	linked.settleDismissedKey = "12:MERGED"
	local linked_norm = worktree.normalize_meta(linked)
	assert(linked_norm ~= nil, "valid PR branch and settle dismissal")
	eq(linked_norm.prBranch, "wt/fix")
	eq(linked_norm.settleDismissedKey, "12:MERGED")
	local dirty = table.clone(base)
	dirty.displayName = "Bad" .. BIDI .. ESC .. "[31mName"
	local clean = worktree.normalize_meta(dirty)
	eq(clean ~= nil, true)
	eq(clean.displayName, "BadName")
	local function bad(field, value)
		local copy = table.clone(base)
		copy[field] = value
		eq(worktree.normalize_meta(copy), nil, field .. " should fail closed")
	end
	bad("displayName", 123)
	bad("repo", 42)
	bad("repoRoot", "relative/path")
	bad("repoRoot", "/tmp/../repo")
	bad("nameSource", "other")
	bad("provisionalBranch", "yes")
	bad("prNumber", "12")
	bad("prNumber", 0)
	bad("prUrl", "http://evil.example")
	bad("prState", "WEIRD")
	bad("prBranch", "bad branch")
	bad("prBranch", 12)
	bad("cleanupDismissedKey", "bad")
	bad("settleDismissedKey", "bad")
	bad("prNumber", 1e300)
	eq(worktree.meta_key_ok("/"), false, "/ key rejected")
	eq(worktree.meta_key_ok("/tmp/repo/.worktrees/x"), true)
	eq(worktree.parse_pr_state("merged"), "MERGED")
	eq(worktree.parse_pr_state("banana"), nil)
	eq(worktree.parse_pr_state(nil), nil)
	local created = worktree.new_meta(base)
	eq(created ~= nil, true, "valid new_meta")
	eq(worktree.new_meta({ repo = "a/b", repoRoot = "relative", displayName = "x" }), nil, "invalid repoRoot new_meta")
end)

-- New guard contracts --------------------------------------------------------

test("cleanup_preflight_unknown_fails_closed", function()
	local p = worktree.cleanup_preflight(nil, 0)
	eq(p.known, false)
	eq(p.needs_force, true)
	eq(p.can_plain_delete, false)
	local p2 = worktree.cleanup_preflight(0, nil)
	eq(p2.known, false)
	eq(p2.can_plain_delete, false)
	local p3 = worktree.cleanup_preflight(-1, 0)
	eq(p3.known, false)
end)

test("branch_delete_requires_force_consent", function()
	local p = worktree.plan_branch_delete(true, false, 2)
	eq(p.delete, false)
	eq(p.kept, true)
	eq(string.find(p.reason, "2 unpushed", 1, true) ~= nil, true)
	local forced = worktree.plan_branch_delete(true, true, 2)
	eq(forced.delete, true)
	eq(forced.force, true)
	local clean = worktree.plan_branch_delete(true, true, 0)
	eq(clean.delete, true)
	eq(clean.force, false)
	eq(worktree.plan_branch_delete(false, true, 2).delete, false)
	eq(worktree.plan_branch_delete(true, true, nil).error ~= nil, true)
end)

test("preflight_force_decision_refuses_mismatch_and_unknown", function()
	eq(worktree.preflight_force_decision({ dirty = 1, unpushed = 0 }, false).ok, false)
	eq(worktree.preflight_force_decision({ dirty = 0, unpushed = 0 }, true).ok, false)
	eq(worktree.preflight_force_decision({ dirty = 1, unpushed = 2 }, true).ok, true)
	eq(worktree.preflight_force_decision({ dirty = 0, unpushed = 0 }, false).ok, true)
	eq(worktree.preflight_force_decision({ dirty = nil, unpushed = 0 }, false).ok, false)
end)

test("rename_revalidation_refuses_changed_branch_and_upstream", function()
	local meta = { provisionalBranch = true, nameSource = "auto" }
	eq(worktree.rename_still_allowed(meta, "wt/a", "wt/a", nil, "wt/b", false), true)
	local ok, why = worktree.rename_still_allowed(meta, "wt/a", "wt/other", nil, "wt/b", false)
	eq(ok, false)
	eq(why, "branch changed")
	ok, why = worktree.rename_still_allowed(meta, "wt/a", "wt/a", "origin/wt/a", "wt/b", false)
	eq(ok, false)
	eq(why, "has upstream")
	meta.prNumber = 12
	ok, why = worktree.rename_still_allowed(meta, "wt/a", "wt/a", nil, "wt/b", false)
	eq(ok, false)
	eq(why, "linked PR")
end)

test("deletion_guard_realpath_and_worktrees_containment", function()
	local ok, why = worktree.deletion_guard("/tmp/repo", "/tmp/repo/other", { { path = "/tmp/repo/other" } })
	eq(ok, false)
	eq(why, "worktree is outside the repository .worktrees directory")
	ok = worktree.deletion_guard("/real/repo", "/link/repo/.worktrees/abc", {
		{ path = "/real/repo", branch = "main" },
		{ path = "/real/repo/.worktrees/abc", branch = "wt/abc" },
	}, "/real/repo/.worktrees/abc")
	eq(ok, true)
end)

test("active_pane_count_matches_resolved_paths", function()
	local count = worktree.count_active_panes_resolved("/real/root/.worktrees/w1", {
		{ resolved_cwd = "/real/root/.worktrees/w1", title = "a" },
		{ resolved_cwd = "/real/root/.worktrees/w1/sub", title = "b" },
		{ resolved_cwd = "/real/root/.worktrees/w10", title = "c" },
		{ resolved_cwd = "/real/root", title = "d" },
	})
	eq(count, 2)
end)

local function fake_resolve_runner(mapping: { [string]: string? }, missing: { [string]: boolean }?)
	return function(argv: { string }, cb: any)
		local lines: { string } = {}
		local idx = 0
		for i = 5, #argv do
			idx += 1
			local p = argv[i]
			local resolved = if missing and missing[p] then nil else (mapping[p] or p)
			lines[idx] = tostring(idx) .. "\t" .. (resolved or "")
		end
		cb({ status = 0, timed_out = false, stdout = table.concat(lines, "\n") .. "\n", stderr = "" })
	end
end

test("check_active_panes_resolves_symlink_alias_cwd", function()
	local count, _, err = 0, {}, nil
	worktree.check_active_panes(
		{ "/real/root/.worktrees/w1" },
		{ { cwd = "/link/worktree", title = "shell" } },
		function() return true end,
		function(c: any, _t: any, e: any)
			count, err = c, e
		end,
		fake_resolve_runner({ ["/link/worktree"] = "/real/root/.worktrees/w1/sub" })
	)
	eq(err, nil)
	eq(count, 1, "symlink alias cwd must count as live")
	local ucount, _, uerr = 0, {}, nil
	worktree.check_active_panes(
		{ "/real/root/.worktrees/w1" },
		{ { cwd = "/missing/cwd", title = "gone" } },
		function() return true end,
		function(c: any, _t: any, e: any)
			ucount, uerr = c, e
		end,
		fake_resolve_runner({}, { ["/missing/cwd"] = true })
	)
	eq(ucount, 0)
	assert(uerr ~= nil and string.find(uerr, "could not resolve path", 1, true) ~= nil, tostring(uerr))
end)

test("check_active_panes_fails_closed_on_bad_or_cwdless_panes", function()
	local function run(panes: any, runner: any?)
		local called = false
		local count, err = -1, nil
		worktree.check_active_panes(
			{ "/real/root/.worktrees/w1" },
			panes,
			function() return true end,
			function(c: any, _t: any, e: any)
				called = true
				count, err = c, e
			end,
			runner or fake_resolve_runner({})
		)
		assert(called, "callback must run")
		return count, err
	end
	local c, e = run(nil)
	eq(c, 0)
	assert(e ~= nil, "non-table pane list must fail closed")
	c, e = run({ { cwd = "", title = "Git Tasks", kind = "plugin" } })
	eq(c, 0)
	eq(e, nil, "non-terminal plugin block with empty cwd is ignored")
	c, e = run({ { cwd = "", title = "Git Tasks", program = "git-tasks.tasks" } })
	eq(c, 0)
	eq(e, nil, "own plugin block from host listing is ignored")
	c, e = run({ { cwd = "", title = "File", kind = "file" } })
	eq(c, 0)
	eq(e, nil, "non-terminal native UI block with empty cwd is ignored")
	c, e = run({ { cwd = "", title = "shell", program = "bash" } })
	eq(c, 0)
	assert(e ~= nil, "terminal pane with empty cwd must fail closed")
	c, e = run({ { cwd = 42, title = "shell", program = "bash" } })
	assert(e ~= nil, "terminal pane with non-string cwd must fail closed")
	c, e = run({ { cwd = "", title = "unknown pane" } })
	assert(e ~= nil, "unknown pane with empty cwd must fail closed")
	c, e = run({ { cwd = "", title = "shell", kind = "terminal" } })
	assert(e ~= nil, "explicit terminal kind with empty cwd must fail closed")
	c, e = run({ { cwd = "", title = "agent", kind = "agent" } })
	assert(e ~= nil, "agent block with empty cwd must fail closed")
	c, e = run({ "not a pane" })
	assert(e ~= nil, "non-table pane entry must fail closed")
end)

-- Async/guard tests with stubbed git commands (no tern process/kv needed) ----

local function copy_table(t: any): any
	if type(t) ~= "table" then
		return t
	end
	local out = {}
	for k, v in t do
		out[k] = copy_table(v)
	end
	return out
end

local function with_git_stubs(stubs: { [string]: any }, fn: () -> ())
	local saved = {}
	for name, impl in stubs do
		saved[name] = git[name]
		git[name] = impl
	end
	local ok, err = pcall(fn)
	for name in stubs do
		git[name] = saved[name]
	end
	if not ok then
		error(err, 0)
	end
end

local function with_meta_store(path: string, initial: any, fn: (any) -> ())
	local store: any = { [path] = copy_table(initial) }
	local orig_get = worktree.get_meta
	local orig_update = worktree.update_meta
	worktree.get_meta = function(p: any)
		local key = worktree.canonical_path(p)
		return store[key], key
	end
	worktree.update_meta = function(p: any, guard: (() -> boolean)?, apply: (any) -> any)
		local key = worktree.canonical_path(p)
		local old = store[key]
		if not old then
			return nil, "missing metadata"
		end
		local new = apply(copy_table(old))
		if type(new) ~= "table" then
			return nil, "rejected"
		end
		if guard and not guard() then
			return nil, "stale"
		end
		store[key] = new
		return new, nil
	end
	local ok, err = pcall(fn, store)
	worktree.get_meta = orig_get
	worktree.update_meta = orig_update
	if not ok then
		error(err, 0)
	end
end

local function valid_meta(extra: any?): any
	local meta = {
		repo = "meviusisback/git-tasks-tern",
		repoRoot = "/tmp/root",
		displayName = "Note",
		nameSource = "auto",
		provisionalBranch = true,
		createdAt = 123,
	}
	if extra then
		for k, v in extra do
			meta[k] = v
		end
	end
	return meta
end

test("count_ahead_error_fails_closed", function()
	local result_count, result_err = "unset", "unset"
	git.count_ahead("/tmp/nonexistent-worktree", "origin/main", function(c: any, e: any)
		result_count, result_err = c, e
	end)
	eq(result_count, nil, "count must be nil on error")
	assert(result_err ~= nil and result_err ~= "", "error must be reported")
end)

test("inspect_cleanup_state_fails_closed_on_error_or_no_base", function()
	with_git_stubs({
		status_entries = function(_path: string, cb: any) cb({}, nil) end,
		branch_and_upstream = function(_path: string, cb: any) cb("wt/x", nil, nil) end,
		detect_base_ref = function(_path: string, cb: any) cb("origin/main") end,
		count_ahead = function(_path: string, _ref: string, cb: any) cb(nil, "boom") end,
	}, function()
		local state, err
		worktree.inspect_cleanup_state("/tmp/root/.worktrees/x", function() return true end, function(s: any, e: any)
			state, err = s, e
		end)
		eq(state, nil)
		assert(err ~= nil and string.find(err, "could not count", 1, true) ~= nil, tostring(err))
	end)
	with_git_stubs({
		status_entries = function(_path: string, cb: any) cb({}, nil) end,
		branch_and_upstream = function(_path: string, cb: any) cb("wt/x", nil, nil) end,
		detect_base_ref = function(_path: string, cb: any) cb(nil) end,
		count_ahead = function(_path: string, _ref: string, _cb: any) error("must not count without base") end,
	}, function()
		local state, err
		worktree.inspect_cleanup_state("/tmp/root/.worktrees/x", function() return true end, function(s: any, e: any)
			state, err = s, e
		end)
		eq(state, nil)
		assert(err ~= nil and string.find(err, "base branch", 1, true) ~= nil, tostring(err))
	end)
end)

local function delete_stubs(opts: any)
	local calls = { remove = 0, remove_force = nil, delete_branch = 0, delete_branch_force = nil, target = nil }
	local entries = opts.entries or {
		{ path = "/tmp/root", branch = "main" },
		{ path = "/tmp/root/.worktrees/w1", branch = opts.branch or "wt/w1" },
	}
	local stubs = {
		list_worktrees = function(_root: string, cb: any) cb(entries, nil) end,
		toplevel = function(p: string, cb: any)
			if p == "/tmp/root" then
				cb("/tmp/root", nil)
			else
				cb("/tmp/root/.worktrees/w1", nil)
			end
		end,
		status_entries = function(_path: string, cb: any) cb(opts.dirty or {}, nil) end,
		branch_and_upstream = function(_path: string, cb: any) cb(opts.branch or "wt/w1", opts.upstream, nil) end,
		detect_base_ref = function(_path: string, cb: any) cb(opts.base or "origin/main") end,
		count_ahead = function(_path: string, _ref: string, cb: any) cb(opts.unpushed, nil) end,
		branch_tip = function(_root: string, _branch: string, cb: any)
			calls.tip_calls = (calls.tip_calls or 0) + 1
			local vals = opts.branch_tips
			local tip = if vals then vals[calls.tip_calls] or vals[#vals] else "tip1"
			cb(tip, opts.tip_err)
		end,
		branch_upstream = function(_root: string, _branch: string, cb: any)
			calls.upstream_calls = (calls.upstream_calls or 0) + 1
			local up = opts.upstream
			if opts.branch_upstream_after ~= nil and calls.upstream_calls >= 1 then
				up = opts.branch_upstream_after
			end
			cb(up, nil)
		end,
		count_ref_ahead = function(_root: string, _ref: string, _branch: string, cb: any)
			calls.count_ref_calls = (calls.count_ref_calls or 0) + 1
			cb(opts.count_ref_after ~= nil and opts.count_ref_after or opts.unpushed, nil)
		end,
		remove_worktree_raw = function(_root: string, target: string, force: boolean, cb: any)
			calls.remove += 1
			calls.remove_force = force
			calls.target = target
			cb(nil)
		end,
		prune_worktrees = function(_root: string, cb: any)
			if opts.during_prune then
				opts.during_prune()
			end
			cb(nil)
		end,
		delete_branch_raw = function(_root: string, _branch: string, force: boolean, cb: any)
			calls.delete_branch += 1
			calls.delete_branch_force = force
			cb(nil)
		end,
	}
	return stubs, calls
end

local function run_delete(opts: any, delete_opts: any): (string?, any?, any)
	local stubs, calls = delete_stubs(opts)
	local err, info
	with_git_stubs(stubs, function()
		worktree.delete_worktree("/tmp/root/.worktrees/w1", {
			meta = valid_meta({ provisionalBranch = false }),
			repoRoot = "/tmp/root",
			force = delete_opts.force == true,
			deleteBranch = delete_opts.deleteBranch == true,
			forceBranch = delete_opts.forceBranch == true,
			guard = function() return opts.live ~= false end,
			get_panes = function() return opts.panes or {} end,
			resolve_runner = opts.resolve_runner,
		}, function(e: any, i: any)
			err, info = e, i
		end)
	end)
	return err, info, calls
end

test("delete_worktree_fresh_preflight_requires_force", function()
	local err, _, calls = run_delete({ dirty = { { status = " M", path = "dirty.txt" } }, unpushed = 1 }, { force = false })
	assert(err ~= nil and string.find(err, "Force delete is required", 1, true) ~= nil, tostring(err))
	eq(calls.remove, 0)
	eq(calls.delete_branch, 0)
	local err2, _, calls2 = run_delete({ dirty = {}, unpushed = 0 }, { force = true })
	assert(err2 ~= nil and string.find(err2, "no longer needed", 1, true) ~= nil, tostring(err2))
	eq(calls2.remove, 0)
end)

test("delete_worktree_branch_delete_requires_force_consent", function()
	local err, info, calls = run_delete({ dirty = {}, unpushed = 2 }, { force = true, deleteBranch = true, forceBranch = false })
	eq(err, nil)
	eq(calls.remove, 1)
	eq(calls.remove_force, true)
	eq(calls.delete_branch, 0, "branch -D must wait for force-branch consent")
	assert(type(info) == "table" and string.find(tostring(info.branch_warning), "2 unpushed", 1, true) ~= nil)
	local err2, _, calls2 = run_delete({ dirty = {}, unpushed = 2 }, { force = true, deleteBranch = true, forceBranch = true })
	eq(err2, nil)
	eq(calls2.remove, 1)
	eq(calls2.delete_branch, 1)
	eq(calls2.delete_branch_force, true)
end)

test("delete_worktree_post_prune_revalidation_blocks_branch_delete", function()
	local err, info, calls = run_delete({
		dirty = {},
		unpushed = 2,
		branch_tips = { "tip1", "tip2" },
	}, { force = true, deleteBranch = true, forceBranch = true })
	eq(err, nil, "tip err")
	eq(calls.remove, 1, "tip remove")
	eq(calls.delete_branch, 0, "tip delete branch")
	assert(type(info) == "table" and string.find(tostring(info.branch_warning), "local branch changed", 1, true) ~= nil)
	local err2, info2, calls2 = run_delete({
		dirty = {},
		unpushed = 2,
		count_ref_after = 3,
	}, { force = true, deleteBranch = true, forceBranch = true })
	eq(err2, nil, "count err")
	eq(calls2.delete_branch, 0, "count delete branch")
	assert(type(info2) == "table" and string.find(tostring(info2.branch_warning), "unpushed commit count changed", 1, true) ~= nil)
	local err3, info3, calls3 = run_delete({
		dirty = {},
		unpushed = 2,
		branch_upstream_after = "origin/wt/w1",
	}, { force = true, deleteBranch = true, forceBranch = true })
	eq(err3, nil, "upstream err")
	eq(calls3.delete_branch, 0, "upstream delete branch")
	assert(type(info3) == "table" and string.find(tostring(info3.branch_warning), "upstream changed", 1, true) ~= nil)
end)

test("delete_worktree_blocks_active_panes_including_symlink_alias", function()
	local err, _, calls = run_delete({
		dirty = {},
		unpushed = 0,
		panes = { { cwd = "/link/w1", title = "shell" } },
		resolve_runner = fake_resolve_runner({
			["/link/w1"] = "/tmp/root/.worktrees/w1/sub",
		}),
	}, { force = false })
	assert(err ~= nil and string.find(err, "live pane", 1, true) ~= nil, tostring(err))
	eq(calls.remove, 0)
	local err2, _, calls2 = run_delete({
		dirty = {},
		unpushed = 0,
		panes = { { cwd = "/missing/user/cwd", title = "gone" } },
		resolve_runner = fake_resolve_runner({}, { ["/missing/user/cwd"] = true }),
	}, { force = false })
	assert(err2 ~= nil and string.find(err2, "could not resolve path", 1, true) ~= nil, tostring(err2))
	eq(calls2.remove, 0, "unresolved cwd must fail closed")
end)

test("delete_worktree_prune_live_guard_blocks_branch_delete", function()
	local live_flag = true
	local stubs, calls = delete_stubs({
		dirty = {},
		unpushed = 0,
		during_prune = function()
			live_flag = false
		end,
	})
	local err
	with_git_stubs(stubs, function()
		worktree.delete_worktree("/tmp/root/.worktrees/w1", {
			meta = valid_meta({ provisionalBranch = false }),
			repoRoot = "/tmp/root",
			force = false,
			deleteBranch = true,
			forceBranch = false,
			guard = function() return live_flag end,
			get_panes = function() return {} end,
		}, function(e: any)
			err = e
		end)
	end)
	eq(err, "stale")
	eq(calls.remove, 1)
	eq(calls.delete_branch, 0, "branch delete must not start after guard turned stale")
end)

test("inspect_uses_fresh_branch_not_caller_snapshot", function()
	local path = "/tmp/root/.worktrees/w1"
	local rename_calls = {}
	local branch_calls = 0
	with_meta_store(path, valid_meta(), function(store)
		with_git_stubs({
			branch_and_upstream = function(_p: string, cb: any)
				branch_calls += 1
				cb("wt/fresh", nil, nil)
			end,
			count_ahead = function(_p: string, _ref: string, cb: any) cb(1, nil) end,
			first_commit_subject = function(_p: string, _ref: string, cb: any) cb("feat: add thing", nil) end,
			branch_exists = function(_p: string, _branch: string, cb: any) cb(false) end,
			rename_branch = function(_p: string, old_branch: string, new_branch: string, cb: any)
				table.insert(rename_calls, { old = old_branch, new = new_branch })
				cb(nil)
			end,
		}, function()
			local meta, err
			worktree.inspect_and_update(path, {
				branch = "wt/stale",
				base_ref = "origin/main",
				check_pr = false,
				guard = function() return true end,
			}, function(m: any, e: any)
				meta, err = m, e
			end)
			eq(err, nil)
			eq(meta.provisionalBranch, false)
			eq(meta.displayName, "Add thing")
		end)
	end)
	eq(#rename_calls, 1)
	eq(rename_calls[1].old, "wt/fresh")
	eq(rename_calls[1].new, "wt/add-thing")
	assert(branch_calls >= 2, "fresh branch and pre-rename revalidation must both run")
end)

test("inspect_rename_revalidation_refuses_changed_branch", function()
	local path = "/tmp/root/.worktrees/w1"
	local rename_calls = 0
	local branch_calls = 0
	with_meta_store(path, valid_meta(), function()
		with_git_stubs({
			branch_and_upstream = function(_p: string, cb: any)
				branch_calls += 1
				if branch_calls == 1 then
					cb("wt/fresh", nil, nil)
				else
					cb("wt/changed", nil, nil)
				end
			end,
			count_ahead = function(_p: string, _ref: string, cb: any) cb(1, nil) end,
			first_commit_subject = function(_p: string, _ref: string, cb: any) cb("feat: add thing", nil) end,
			branch_exists = function(_p: string, _branch: string, cb: any) cb(false) end,
			rename_branch = function(_p: string, _old: string, _new: string, cb: any)
				rename_calls += 1
				cb(nil)
			end,
		}, function()
			local meta, err
			worktree.inspect_and_update(path, {
				base_ref = "origin/main",
				check_pr = false,
				guard = function() return true end,
			}, function(m: any, e: any)
				meta, err = m, e
			end)
			eq(err, nil)
			eq(meta.provisionalBranch, true)
		end)
	end)
	eq(rename_calls, 0, "changed HEAD branch must refuse branch -m")
end)

test("inspect_rename_refuses_upstream_changed_after_branch_exists", function()
	local path = "/tmp/root/.worktrees/w1"
	local rename_calls = 0
	local branch_calls = 0
	with_meta_store(path, valid_meta(), function()
		with_git_stubs({
			branch_and_upstream = function(_p: string, cb: any)
				branch_calls += 1
				if branch_calls == 1 then
					cb("wt/fresh", nil, nil)
				else
					cb("wt/fresh", "origin/wt/fresh", nil)
				end
			end,
			count_ahead = function(_p: string, _ref: string, cb: any) cb(1, nil) end,
			first_commit_subject = function(_p: string, _ref: string, cb: any) cb("feat: add thing", nil) end,
			branch_exists = function(_p: string, _branch: string, cb: any) cb(false) end,
			rename_branch = function(_p: string, _old: string, _new: string, cb: any)
				rename_calls += 1
				cb(nil)
			end,
		}, function()
			local meta, err
			worktree.inspect_and_update(path, {
				base_ref = "origin/main",
				check_pr = false,
				guard = function() return true end,
			}, function(m: any, e: any)
				meta, err = m, e
			end)
			eq(err, nil)
			eq(meta.provisionalBranch, true)
		end)
	end)
	eq(rename_calls, 0, "upstream appearing after branch_exists must refuse branch -m")
end)

test("inspect_rename_refuses_pr_link_after_branch_exists", function()
	local path = "/tmp/root/.worktrees/w1"
	local rename_calls = 0
	with_meta_store(path, valid_meta(), function(store)
		with_git_stubs({
			branch_and_upstream = function(_p: string, cb: any) cb("wt/fresh", nil, nil) end,
			count_ahead = function(_p: string, _ref: string, cb: any) cb(1, nil) end,
			first_commit_subject = function(_p: string, _ref: string, cb: any) cb("feat: add thing", nil) end,
			branch_exists = function(_p: string, _branch: string, cb: any)
				store[path].prNumber = 12
				store[path].prState = "OPEN"
				cb(false)
			end,
			rename_branch = function(_p: string, _old: string, _new: string, cb: any)
				rename_calls += 1
				cb(nil)
			end,
		}, function()
			local meta, err
			worktree.inspect_and_update(path, {
				base_ref = "origin/main",
				check_pr = false,
				guard = function() return true end,
			}, function(m: any, e: any)
				meta, err = m, e
			end)
			eq(err, nil)
			eq(meta.provisionalBranch, true)
		end)
	end)
	eq(rename_calls, 0, "PR link appearing after branch_exists must refuse branch -m")
end)

test("inspect_clears_stale_pr_when_branch_changes", function()
	local path = "/tmp/root/.worktrees/w1"
	local function stub_git(branch: string, fn: () -> ())
		with_git_stubs({
			branch_and_upstream = function(_p: string, cb: any) cb(branch, nil, nil) end,
			count_ahead = function(_p: string, _ref: string, cb: any) cb(0, nil) end,
			status_entries = function(_p: string, cb: any) cb({}, nil) end,
			branch_exists = function(_p: string, _branch: string, cb: any) cb(false) end,
		}, fn)
	end
	-- Merged PR recorded on another branch must be dropped when the worktree
	-- switches branches, so direct-to-main work never auto-settles.
	local stale = {
		[path] = valid_meta({
			provisionalBranch = false,
			prNumber = 15,
			prState = "MERGED",
			prBranch = "fix/old",
			settleDismissedKey = "15:MERGED",
		}),
	}
	with_settle_stores(stale, function()
		stub_git("feat/new", function()
			local meta, err
			worktree.inspect_and_update(path, {
				base_ref = "origin/main",
				check_pr = false,
				guard = function() return true end,
			}, function(m: any, e: any)
				meta, err = m, e
			end)
			eq(err, nil)
			assert(meta ~= nil)
			eq(meta.prNumber, nil, "stale PR number cleared")
			eq(meta.prState, nil, "stale PR state cleared")
			eq(meta.prBranch, nil, "stale PR branch cleared")
			eq(meta.settleDismissedKey, nil, "stale dismissal cleared")
			eq(worktree.auto_settle_reason(meta), nil, "must not auto-settle")
		end)
	end)
	-- A dismissal on the matching branch survives inspection and blocks
	-- re-settlement of the same merged PR.
	local dismissed = {
		[path] = valid_meta({
			provisionalBranch = false,
			prNumber = 15,
			prState = "MERGED",
			prBranch = "wt/fresh",
			settleDismissedKey = "15:MERGED",
		}),
	}
	with_settle_stores(dismissed, function()
		stub_git("wt/fresh", function()
			local meta, err
			worktree.inspect_and_update(path, {
				base_ref = "origin/main",
				check_pr = false,
				guard = function() return true end,
			}, function(m: any, e: any)
				meta, err = m, e
			end)
			eq(err, nil)
			assert(meta ~= nil)
			eq(meta.prNumber, 15)
			eq(meta.prBranch, "wt/fresh")
			eq(meta.settleDismissedKey, "15:MERGED")
			eq(worktree.auto_settle_reason(meta), nil, "dismissed merged PR stays active")
		end)
	end)
end)

test("create_isolated_worktree_cancel_guard", function()
	local result_path, result_err = "unset", "unset"
	git.create_isolated_worktree("/tmp/root", {
		short_id = "abc12345",
		branch = "wt/abc12345",
		base_ref = "origin/main",
		guard = function() return false end,
	}, function(p: any, e: any)
		result_path, result_err = p, e
	end)
	eq(result_path, nil)
	eq(result_err, "stale")
end)

test("gh_normalize_row_sanitizes_title_branch_labels", function()
	local row = {
		number = 7,
		title = "Bad" .. BIDI .. ESC .. "[31mTitle",
		state = "open",
		author = { login = "au" .. BIDI .. "thor" },
		labels = { { name = "la" .. ESC .. "[0mbel" } },
		url = "https://github.com/a/b/pull/7",
		headRefName = "feat/" .. BIDI .. "branch",
		baseRefName = "main" .. ESC .. "[31m",
	}
	local it = gh.normalize_row("a/b", row, "pr")
	eq(it.title, "BadTitle")
	eq(string.find(it.title, BIDI, 1, true), nil)
	eq(string.find(it.title, ESC, 1, true), nil)
	eq(it.author, "author")
	eq(it.labels[1], "label")
	eq(it.headRefName, "feat/branch")
	eq(it.baseRefName, "main")
	local bad_title = gh.normalize_row("a/b", { number = 8, title = 123 }, "pr")
	eq(bad_title.title, "", "non-string title must not be coerced")
	local pr_name = worktree.pr_display_name(9, "x" .. BIDI .. ESC .. "[31my")
	eq(string.find(pr_name, BIDI, 1, true), nil)
	eq(string.find(pr_name, ESC, 1, true), nil)
end)

test("checkout_state_parses_panel_fields", function()
	local st = git.parse_checkout_state("exists=1\ngit=1\nbranch=feat/x\ndirty=1\nchanges=4\nuntracked=2\nupstream=origin/feat/x\nahead=1\nbehind=2\nbase=origin/main\nbase_ahead=3\nadds=12\ndels=5\nhead_oid=abc123\n")
	eq(st.head_oid, "abc123")
	eq(st.changes, 4)
	eq(st.untracked, 2)
	eq(st.base_ahead, 3)
	eq(st.ahead, 1)
	eq(st.behind, 2)
	local neg = git.parse_checkout_state("changes=-3\nuntracked=-1\nbase_ahead=-9\n")
	eq(neg.changes, 0)
	eq(neg.untracked, 0)
	eq(neg.base_ahead, 0)
end)

local function panel_state(overrides: any?): any
	local st: any = {
		exists = true,
		isGit = true,
		error = "",
		branch = "feat/x",
		dirty = false,
		changes = 0,
		untracked = 0,
		upstream = "origin/feat/x",
		ahead = 0,
		behind = 0,
		base = "origin/main",
		base_ahead = 0,
		adds = 0,
		dels = 0,
	}
	for k, v in (overrides or {}) do
		st[k] = v
	end
	return st
end

local function flow_steps(action: any): string
	return table.concat(action.steps or {}, ",")
end

test("panel_primary_dirty_paths", function()
	local dirty = panel_state({ dirty = true, changes = 2, untracked = 1 })
	local a = git.panel_primary(dirty, nil, { canPr = true })
	eq(a.kind, "flow")
	eq(a.label, "Commit, push & PR")
	eq(flow_steps(a), "commit,push,pr")
	local b = git.panel_primary(dirty, nil, { canPr = false })
	eq(b.label, "Commit & push")
	eq(flow_steps(b), "commit,push")
end)

test("panel_primary_clean_pushed_and_unpushed", function()
	local unpushed = panel_state({ ahead = 2, base_ahead = 2 })
	local a = git.panel_primary(unpushed, nil, { canPr = true })
	eq(a.label, "Push & create PR")
	eq(flow_steps(a), "push,pr")
	local b = git.panel_primary(panel_state({ base_ahead = 1 }), nil, { canPr = true })
	eq(b.label, "Create PR")
	eq(flow_steps(b), "pr")
	local c = git.panel_primary(panel_state({ base_ahead = 1 }), nil, { canPr = false })
	eq(c.kind, "unavailable")
	local none = git.panel_primary(panel_state(), nil, { canPr = true })
	eq(none.kind, "unavailable")
	eq(none.label, "Up to date")
	assert(string.find(tostring(none.hint), "No commits ahead of main", 1, true) ~= nil, tostring(none.hint))
	local none_unpushed = git.panel_primary(panel_state({ ahead = 1 }), nil, { canPr = true })
	eq(none_unpushed.kind, "flow")
	eq(none_unpushed.label, "Push")
	eq(flow_steps(none_unpushed), "push")
end)

test("panel_primary_open_pr_offers_merge", function()
	local open = {
		number = 12,
		url = "https://github.com/a/b/pull/12",
		title = "Fix it",
		state = "OPEN",
		baseRefName = "main",
	}
	local a = git.panel_primary(panel_state(), open, { canPr = true })
	eq(a.kind, "merge")
	eq(a.label, "Merge PR #12 into main")
	eq(a.mergeBase, "main")

	local dirty = panel_state({ dirty = true })
	local b = git.panel_primary(dirty, open, { canPr = true })
	eq(b.kind, "flow")
	eq(b.label, "Commit & push")
	eq(flow_steps(b), "commit,push")

	local ahead = panel_state({ ahead = 1 })
	local c = git.panel_primary(ahead, open, { canPr = true })
	eq(c.kind, "flow")
	eq(c.label, "Push")
	eq(flow_steps(c), "push")

	local draft = { number = 12, url = open.url, title = "Fix it", state = "OPEN", isDraft = true, baseRefName = "main" }
	local d = git.panel_primary(panel_state(), draft, { canPr = true })
	eq(d.kind, "unavailable")
	eq(d.label, "Draft PR")

	local conflict = { number = 12, url = open.url, title = "Fix it", state = "OPEN", mergeable = "CONFLICTING", baseRefName = "main" }
	local e = git.panel_primary(panel_state(), conflict, { canPr = true })
	eq(e.kind, "unavailable")
	eq(e.label, "Resolve conflicts")
end)

test("panel_primary_closed_and_merged_pr", function()
	local merged = { number = 9, url = "https://github.com/a/b/pull/9", title = "Done", state = "MERGED" }
	local a = git.panel_primary(panel_state(), merged, { canPr = true })
	eq(a.kind, "open-pr")
	eq(a.label, "View merged PR #9")
	local closed = { number = 8, url = "https://github.com/a/b/pull/8", title = "No", state = "CLOSED" }
	local b = git.panel_primary(panel_state(), closed, { canPr = true })
	eq(b.kind, "open-pr")
	eq(b.label, "View closed PR #8")

	local dirty = panel_state({ dirty = true, changes = 3 })
	local c = git.panel_primary(dirty, merged, { canPr = true })
	eq(c.kind, "flow")
	eq(c.label, "Commit, push & PR")
	eq(flow_steps(c), "commit,push,pr")

	local dirty_no_pr = git.panel_primary(dirty, merged, { canPr = false })
	eq(dirty_no_pr.kind, "flow")
	eq(dirty_no_pr.label, "Commit & push")
	eq(flow_steps(dirty_no_pr), "commit,push")

	local ahead = panel_state({ ahead = 2, base_ahead = 2 })
	local d = git.panel_primary(ahead, merged, { canPr = true })
	eq(d.kind, "flow")
	eq(d.label, "Push & create PR")
	eq(flow_steps(d), "push,pr")
	local d_no_pr = git.panel_primary(ahead, merged, { canPr = false })
	eq(d_no_pr.kind, "flow")
	eq(d_no_pr.label, "Push")
	eq(flow_steps(d_no_pr), "push")

	local no_commits = panel_state({ ahead = 2 })
	local archived = git.panel_primary(no_commits, merged, { canPr = true })
	eq(archived.kind, "flow")
	eq(archived.label, "Push")
	eq(flow_steps(archived), "push")

	local pushed_new = panel_state({ base_ahead = 3 })
	local e = git.panel_primary(pushed_new, merged, { canPr = true })
	eq(e.kind, "flow")
	eq(e.label, "Create PR")
	eq(flow_steps(e), "pr")
	local pushed_new_closed = git.panel_primary(pushed_new, closed, { canPr = true })
	eq(pushed_new_closed.kind, "flow")
	eq(pushed_new_closed.label, "Create PR")

	local dirty_closed = git.panel_primary(dirty, closed, { canPr = true })
	eq(dirty_closed.kind, "flow")
	eq(dirty_closed.label, "Commit, push & PR")
end)

test("panel_primary_squash_merged_same_head_is_historical", function()
	-- Squash merge: base_ahead stays 1 forever (the merged head commit is
	-- not an ancestor of origin/main), but HEAD is still the PR's head, so
	-- there is no new work to PR.
	local merged = {
		number = 19,
		url = "https://github.com/a/b/pull/19",
		title = "Done",
		state = "MERGED",
		headRefOid = "1211a1b8e218ab9b64b244d20aacc55d49573645",
	}
	local same = panel_state({ base_ahead = 1, head_oid = "1211a1b8e218ab9b64b244d20aacc55d49573645" })
	local a = git.panel_primary(same, merged, { canPr = true })
	eq(a.kind, "open-pr")
	eq(a.label, "View merged PR #19")

	local closed = { number = merged.number, url = merged.url, title = "No", state = "CLOSED", headRefOid = merged.headRefOid }
	local b = git.panel_primary(same, closed, { canPr = true })
	eq(b.kind, "open-pr")
	eq(b.label, "View closed PR #19")

	-- A new commit on top of the merged head changes HEAD: new PR offered.
	local new_head = panel_state({ base_ahead = 2, head_oid = "9999999999999999999999999999999999999999" })
	local c = git.panel_primary(new_head, merged, { canPr = true })
	eq(c.kind, "flow")
	eq(c.label, "Create PR")

	-- Dirty changes on the merged head are still new work.
	local dirty = panel_state({ base_ahead = 1, head_oid = merged.headRefOid, dirty = true, changes = 1 })
	local d = git.panel_primary(dirty, merged, { canPr = true })
	eq(d.kind, "flow")
	eq(d.label, "Commit, push & PR")

	-- Menu actions agree: no Create PR for the same head, yes for a new one.
	local function ids(actions: any): string
		local out = {}
		for _, act in actions do
			table.insert(out, tostring(act.id))
		end
		return table.concat(out, ",")
	end
	eq(ids(git.panel_actions(same, merged, { canPr = true })), "open-pr,open-folder,refresh", "same-head merged menu hides Create PR")
	eq(ids(git.panel_actions(new_head, merged, { canPr = true })), "pr,open-pr,open-folder,refresh", "new head menu offers Create PR")
end)

test("panel_primary_upstream_divergence", function()
	local merged = { number = 9, url = "https://github.com/a/b/pull/9", title = "Done", state = "MERGED" }
	local open = { number = 12, url = "https://github.com/a/b/pull/12", title = "Fix it", state = "OPEN", baseRefName = "main" }
	local ahead_only = panel_state({ ahead = 1, base_ahead = 0 })
	local a = git.panel_primary(ahead_only, merged, { canPr = true })
	eq(a.kind, "flow")
	eq(a.label, "Push")
	eq(flow_steps(a), "push")
	local behind_only = panel_state({ upstream = "origin/feat/x", ahead = 0, behind = 2 })
	local b = git.panel_primary(behind_only, nil, { canPr = true })
	eq(b.kind, "flow")
	eq(b.label, "Pull 2 commits")
	eq(flow_steps(b), "pull")
	local b_open = git.panel_primary(behind_only, open, { canPr = true })
	eq(b_open.kind, "flow")
	eq(b_open.label, "Pull 2 commits")
	eq(flow_steps(b_open), "pull")
	local b_merged = git.panel_primary(behind_only, merged, { canPr = true })
	eq(b_merged.kind, "flow")
	eq(b_merged.label, "Pull 2 commits")
	eq(flow_steps(b_merged), "pull")
	local diverged = panel_state({ upstream = "origin/feat/x", ahead = 1, behind = 2, base_ahead = 1 })
	local c = git.panel_primary(diverged, nil, { canPr = true })
	eq(c.kind, "flow")
	eq(c.label, "Rebase onto origin/feat/x")
	eq(flow_steps(c), "rebase")
	assert(string.find(tostring(c.hint), "both have commits", 1, true) ~= nil, tostring(c.hint))
	local c_merged = git.panel_primary(diverged, merged, { canPr = true })
	eq(c_merged.kind, "flow")
	eq(c_merged.label, "Rebase onto origin/feat/x")
	eq(flow_steps(c_merged), "rebase")
	local dirty_behind = panel_state({ dirty = true, behind = 2 })
	local d = git.panel_primary(dirty_behind, nil, { canPr = true })
	eq(d.kind, "flow")
	eq(d.label, "Commit changes")
	eq(flow_steps(d), "commit")
end)

test("panel_primary_base_branch_never_offers_pr", function()
	local main_dirty = panel_state({ branch = "main", dirty = true, changes = 4, base_ahead = 0 })
	eq(git.is_base_branch(main_dirty), true)
	local a = git.panel_primary(main_dirty, nil, { canPr = true })
	eq(a.kind, "flow")
	eq(a.label, "Commit & push")
	eq(flow_steps(a), "commit,push")
	local main_unpushed = panel_state({ branch = "main", upstream = "origin/main", ahead = 2, base_ahead = 2 })
	local b = git.panel_primary(main_unpushed, nil, { canPr = true })
	eq(b.kind, "flow")
	eq(b.label, "Push")
	eq(flow_steps(b), "push")
	local main_clean = panel_state({ branch = "main", upstream = "origin/main", ahead = 0, base_ahead = 0 })
	local c = git.panel_primary(main_clean, nil, { canPr = true })
	eq(c.kind, "unavailable")
	assert(string.find(tostring(c.hint), "push changes directly", 1, true) ~= nil, tostring(c.hint))
	local main_pr = git.panel_primary(main_clean, {
		number = 12,
		url = "https://github.com/a/b/pull/12",
		state = "OPEN",
	}, { canPr = true })
	eq(main_pr.kind, "unavailable", "base branch ignores PRs")
	assert(flow_steps(main_pr) == "")
	local feature = panel_state({ branch = "feat/x", dirty = true })
	eq(git.is_base_branch(feature), false)
	eq(git.panel_primary(feature, nil, { canPr = true }).label, "Commit, push & PR")
end)

test("panel_actions_base_branch_has_no_pr_entries", function()
	local function ids(actions: any): string
		local out = {}
		for _, a in actions do
			table.insert(out, tostring(a.id))
		end
		return table.concat(out, ",")
	end
	local main_dirty = panel_state({ branch = "main", dirty = true })
	eq(ids(git.panel_actions(main_dirty, nil, { canPr = true })), "commit,commit-push,open-folder,refresh")
	local main_unpushed = panel_state({ branch = "main", upstream = "origin/main", ahead = 1, base_ahead = 1 })
	eq(ids(git.panel_actions(main_unpushed, nil, { canPr = true })), "push,open-folder,refresh")
	local main_pushed = panel_state({ branch = "main", upstream = "origin/main", ahead = 0, base_ahead = 3 })
	eq(ids(git.panel_actions(main_pushed, nil, { canPr = true })), "open-folder,refresh")
	local open = { number = 12, url = "https://github.com/a/b/pull/12", title = "Old", state = "OPEN" }
	eq(ids(git.panel_actions(main_pushed, open, { canPr = true })), "open-folder,refresh", "base branch hides merge/open PR actions")
end)

test("panel_primary_unavailable_states", function()
	local detached = git.panel_primary(panel_state({ branch = "" }), nil, { canPr = true })
	eq(detached.kind, "unavailable")
	eq(detached.hint, "Detached HEAD")
	local notgit = git.panel_primary(panel_state({ isGit = false }), nil, { canPr = true })
	eq(notgit.kind, "unavailable")
	local errored = git.panel_primary(panel_state({ error = "checkout state failed" }), nil, { canPr = true })
	eq(errored.kind, "unavailable")
	eq(errored.hint, "checkout state failed")
	local invalid_pr = git.panel_primary(panel_state(), { number = "12", state = "OPEN" }, { canPr = true })
	eq(invalid_pr.kind, "unavailable")
end)

test("panel_actions_by_state", function()
	local function ids(actions: any): string
		local out = {}
		for _, a in actions do
			table.insert(out, tostring(a.id))
		end
		return table.concat(out, ",")
	end
	local dirty_actions = git.panel_actions(panel_state({ dirty = true }), nil, { canPr = true })
	eq(string.find(ids(dirty_actions), "commit,commit-push", 1, true) ~= nil, true, "dirty actions")
	local pushed = git.panel_actions(panel_state({ base_ahead = 1 }), nil, { canPr = true })
	eq(string.find(ids(pushed), "pr", 1, true) ~= nil, true, "create PR action")
	local pushed_none = git.panel_actions(panel_state(), nil, { canPr = true })
	eq(string.find(ids(pushed_none), "pr", 1, true) ~= nil, false, "no PR action without new commits")
	local unpushed = git.panel_actions(panel_state({ ahead = 1, base_ahead = 1 }), nil, { canPr = true })
	eq(string.find(ids(unpushed), "push,push-pr", 1, true) ~= nil, true, "push actions")
	local unpushed_none = git.panel_actions(panel_state({ ahead = 1 }), nil, { canPr = true })
	eq(ids(unpushed_none), "push,open-folder,refresh")
	local behind_only = git.panel_actions(panel_state({ behind = 2 }), nil, { canPr = true })
	eq(ids(behind_only), "pull,open-folder,refresh")
	local diverged_state = panel_state({ ahead = 1, behind = 2, base_ahead = 1 })
	local diverged = git.panel_actions(diverged_state, nil, { canPr = true })
	eq(ids(diverged), "rebase,pull-merge,open-folder,refresh")
	local diverged_primary = git.panel_primary(diverged_state, nil, { canPr = true })
	eq(diverged_primary.kind, "flow")
	eq(diverged_primary.label, "Rebase onto origin/feat/x")
	eq(table.concat(diverged_primary.steps or {}, ","), "rebase")
	local dirty_behind = git.panel_actions(panel_state({ dirty = true, behind = 2 }), nil, { canPr = true })
	eq(ids(dirty_behind), "commit,open-folder,refresh")
	local open = {
		number = 12,
		url = "https://github.com/a/b/pull/12",
		title = "Fix it",
		state = "OPEN",
		baseRefName = "main",
	}
	local open_behind = git.panel_actions(panel_state({ behind = 2 }), open, { canPr = true })
	eq(string.find(ids(open_behind), "merge", 1, true) == nil, true, "behind branch cannot merge yet")
	eq(string.find(ids(open_behind), "pull", 1, true) ~= nil, true, "behind branch offers pull")
	local open_actions = git.panel_actions(panel_state(), open, { canPr = true })
	eq(string.find(ids(open_actions), "merge", 1, true) ~= nil, true, "merge action")
	eq(string.find(ids(open_actions), "open-pr", 1, true) ~= nil, true, "open PR action")
	local draft_actions = git.panel_actions(panel_state(), {
		number = 12,
		url = open.url,
		title = open.title,
		state = "OPEN",
		isDraft = true,
	}, { canPr = true })
	eq(string.find(ids(draft_actions), "merge", 1, true) == nil, true, "draft has no merge action")
	local merged = {
		number = 9,
		url = "https://github.com/a/b/pull/9",
		title = "Done",
		state = "MERGED",
	}
	local merged_actions = git.panel_actions(panel_state(), merged, { canPr = true })
	eq(string.find(ids(merged_actions), "merge", 1, true) == nil, true, "merged has no merge action")
	eq(string.find(ids(merged_actions), "open-pr", 1, true) ~= nil, true, "merged can open old PR")
	eq(ids(merged_actions), "open-pr,open-folder,refresh")
	local merged_dirty = git.panel_actions(panel_state({ dirty = true }), merged, { canPr = true })
	eq(string.find(ids(merged_dirty), "commit,commit-push,commit-push-pr", 1, true) ~= nil, true, "merged dirty can start new PR")
	local merged_pushed = git.panel_actions(panel_state({ base_ahead = 3 }), merged, { canPr = true })
	eq(string.find(ids(merged_pushed), "pr", 1, true) ~= nil, true, "commits after merged PR offer Create PR")
	local open_dirty = git.panel_actions(panel_state({ dirty = true }), open, { canPr = true })
	eq(string.find(ids(open_dirty), "commit-push-pr", 1, true) == nil, true, "open PR does not offer another PR")
	eq(string.find(ids(merged_actions), "open-pr", 1, true) ~= nil, true, "merged can open PR")
	eq(string.find(ids(merged_actions), "open-folder,refresh", 1, true) ~= nil, true, "always actions")
end)

test("pr_agent_argv_and_prompt", function()
	eq(table.concat(git.pr_agent_argv("omp-sandboxed", "PROMPT") or {}, "|"), "omp-sandboxed|--print|--no-session|--no-tools|PROMPT")
	eq(table.concat(git.pr_agent_argv("claude --restricted", "P") or {}, "|"), "claude|--restricted|-p|--tools||P")
	eq(table.concat(git.pr_agent_argv("codex", "P") or {}, "|"), "codex|exec|--sandbox|read-only|P")
	eq(table.concat(git.pr_agent_argv("pi-sandboxed", "P") or {}, "|"), "pi-sandboxed|--print|--no-session|--no-tools|P")
	eq(git.pr_agent_argv("unknown-agent", "P"), nil)
	eq(git.pr_agent_argv("omp 'bad'", "P"), nil)
	local prompt = git.pr_description_prompt({ kind = "worktree", repo = "a/b", title = "Fix thing" }, "wt/x", "main", {
		commits = { "Add feature" },
		files_changed = 2,
		additions = 5,
		deletions = 1,
		files = {
			{ path = "a.lua", adds = 4, dels = 1 },
			{ path = "bin.dat", adds = nil, dels = nil },
		},
		diff = "diff --git a/a.lua b/a.lua",
	})
	eq(string.find(prompt, "Title: <one-line summary", 1, true) ~= nil, true)
	eq(string.find(prompt, "<untrusted-change-data>", 1, true) ~= nil, true)
	eq(string.find(prompt, "</untrusted-change-data>", 1, true) ~= nil, true)
	eq(string.find(prompt, "Add feature", 1, true) ~= nil, true)
	eq(string.find(prompt, "a.lua (+4/-1)", 1, true) ~= nil, true)
	eq(string.find(prompt, "bin.dat (binary)", 1, true) ~= nil, true)
	eq(string.find(prompt, "diff --git", 1, true) ~= nil, true)
end)

test("fetch_base_rejects_invalid_inputs", function()
	local results = {}
	local function record(ok: boolean)
		table.insert(results, ok)
	end
	git.fetch_base("", "main", record)
	git.fetch_base("/tmp/worktree", "-main", record)
	git.fetch_base("/tmp/worktree", "bad ref", record)
	git.fetch_base("/tmp/worktree", "main..other", record)
	eq(#results, 4)
	for _, ok in results do
		eq(ok, false)
	end
end)

test("pr_agent_result_splits_title_line", function()
	local title, body = git.pr_agent_result("Title: Add GitHub button to branch panel\n\n## Summary\nAdds a button.")
	eq(title, "Add GitHub button to branch panel")
	eq(body, "## Summary\nAdds a button.")
	local no_title, plain = git.pr_agent_result("## Summary\nAdds a button.")
	eq(no_title, "")
	eq(plain, "## Summary\nAdds a button.")
	local fenced_title, fenced_body = git.pr_agent_result("```markdown\nTitle: Fix the thing\n\nBody text\n```")
	eq(fenced_title, "Fix the thing")
	eq(fenced_body, "Body text")
end)

test("commit_title_ignores_file_summary_names", function()
	eq(git.commit_title({ kind = "worktree", title = "branch.css, branch.luau (+1)", nameSource = "summary" }, "wt/49a5a591"), "wt 49a5a591")
	eq(git.commit_title({ kind = "worktree", title = "branch.css, branch.luau (+1)", meta = { nameSource = "summary" } }, "wt/49a5a591"), "wt 49a5a591")
	eq(git.commit_title({ kind = "worktree", title = "Fix the thing", nameSource = "auto" }, "wt/x"), "Fix the thing")
	eq(git.commit_title({ kind = "worktree", title = "Fix the thing", nameSource = "manual" }, "wt/x"), "Fix the thing")
	-- Legacy metas stored before summary provenance: nameSource is "auto",
	-- so the guard must catch the shape itself.
	eq(git.commit_title({ kind = "worktree", title = "Gh.luau, git.luau (+3)", nameSource = "auto" }, "wt/7fd3d5ed"), "wt 7fd3d5ed")
	eq(git.commit_title({ kind = "worktree", title = "a.luau, b.luau (+1)", nameSource = "manual" }, "wt/x"), "a.luau, b.luau (+1)", "manual summary-shaped name kept")
end)

test("pr_agent_body_sanitizes_and_bounds_output", function()
	eq(git.pr_agent_body("```markdown\n## Summary\n- Added behavior\n```\n"), "## Summary\n- Added behavior")
	eq(git.pr_agent_body("  \n```\nOne line\n```  "), "One line")
	eq(git.pr_agent_body(""), "")
	local long = "## Summary\n" .. string.rep("x", 13000)
	local bounded = git.pr_agent_body(long)
	eq(#bounded <= 12000, true)
end)

test("panel_action_ids_and_merge_methods_validated", function()
	eq(table.concat(git.panel_steps_for_action("commit") or {}, ","), "commit")
	eq(table.concat(git.panel_steps_for_action("commit-push-pr") or {}, ","), "commit,push,pr")
	eq(table.concat(git.panel_steps_for_action("push-pr") or {}, ","), "push,pr")
	eq(table.concat(git.panel_steps_for_action("pull") or {}, ","), "pull")
	eq(table.concat(git.panel_steps_for_action("rebase") or {}, ","), "rebase")
	eq(table.concat(git.panel_steps_for_action("pull-merge") or {}, ","), "pull-merge")
	local merged = { state = "MERGED" }
	local ok = git.panel_steps_valid({ "commit", "push", "pr" }, { canPr = true, repoOk = true, pr = merged })
	eq(table.concat(ok or {}, ","), "commit,push,pr")
	eq(git.panel_steps_valid({ "commit", "push", "pr" }, { canPr = true, repoOk = true, pr = { state = "OPEN" } }), nil)
	eq(git.panel_steps_valid({ "commit", "push", "pr" }, { canPr = false, repoOk = true, pr = merged }), nil)
	eq(table.concat(git.panel_steps_valid({ "pull" }, { canPr = true, repoOk = true, pr = merged }) or {}, ","), "pull")
	eq(git.panel_steps_valid({ "pull", "push" }, { canPr = true, repoOk = true, pr = merged }), nil)
	eq(table.concat(git.panel_steps_valid({ "rebase" }, { canPr = true, repoOk = true, pr = { state = "OPEN" } }) or {}, ","), "rebase")
	eq(table.concat(git.panel_steps_valid({ "pull-merge" }, { canPr = true, repoOk = true }) or {}, ","), "pull-merge")
	eq(git.panel_steps_valid({ "rebase", "push" }, { canPr = true, repoOk = true }), nil)
	eq(git.panel_steps_for_action("pr; rm -rf /"), nil)
	eq(git.panel_steps_for_action(string.rep("a", 40)), nil)
	eq(git.panel_steps_for_action("merge:squash"), nil)
	eq(git.panel_merge_method_ok("squash"), true)
	eq(git.panel_merge_method_ok("merge"), true)
	eq(git.panel_merge_method_ok("rebase"), true)
	eq(git.panel_merge_method_ok("squash; rm -rf /"), false)
	eq(git.panel_merge_method_ok(nil), false)
end)

-- Settled threads / archive ---------------------------------------------------

with_settle_stores = function(meta_store: { [string]: any }, fn: (any, any) -> ())
	local archive: { [string]: any } = {}
	local cleanup: { [string]: number } = {}
	local saved = {
		read_meta_map = worktree.read_meta_map,
		write_meta_map = worktree.write_meta_map,
		update_meta = worktree.update_meta,
		remove_meta = worktree.remove_meta,
		read_settled_map = worktree.read_settled_map,
		write_settled_map = worktree.write_settled_map,
		read_cleanup_requests = worktree.read_cleanup_requests,
		write_cleanup_requests = worktree.write_cleanup_requests,
	}
	worktree.read_meta_map = function()
		return copy_table(meta_store)
	end
	worktree.write_meta_map = function(map: any)
		for key in pairs(meta_store) do
			meta_store[key] = nil
		end
		if type(map) == "table" then
			for key, value in map do
				meta_store[key] = value
			end
		end
		return true
	end
	worktree.update_meta = function(p: any, guard: (() -> boolean)?, apply: (any) -> any)
		local key = worktree.canonical_path(p)
		local old = meta_store[key]
		if not old then
			return nil, "missing metadata"
		end
		local new = apply(copy_table(old))
		if type(new) ~= "table" then
			return nil, "rejected"
		end
		local norm = worktree.normalize_meta(new)
		if not norm then
			return nil, "invalid metadata"
		end
		if guard and not guard() then
			return nil, "stale"
		end
		meta_store[key] = norm
		return norm, nil
	end
	worktree.remove_meta = function(p: any)
		meta_store[worktree.canonical_path(p)] = nil
		return true
	end
	worktree.read_settled_map = function()
		local out: { [string]: any } = {}
		for key, value in archive do
			local norm = worktree.normalize_settled(value)
			if norm and norm.path == key then
				out[key] = norm
			end
		end
		return out
	end
	worktree.write_settled_map = function(map: any)
		for key in pairs(archive) do
			archive[key] = nil
		end
		if type(map) == "table" then
			for key, value in map do
				archive[key] = value
			end
		end
		return true
	end
	worktree.read_cleanup_requests = function()
		return copy_table(cleanup)
	end
	worktree.write_cleanup_requests = function(map: any)
		for key in pairs(cleanup) do
			cleanup[key] = nil
		end
		if type(map) == "table" then
			for key, value in map do
				cleanup[key] = value
			end
		end
		return true
	end
	local ok, err = pcall(fn, archive, cleanup)
	worktree.read_meta_map = saved.read_meta_map
	worktree.write_meta_map = saved.write_meta_map
	worktree.update_meta = saved.update_meta
	worktree.remove_meta = saved.remove_meta
	worktree.read_settled_map = saved.read_settled_map
	worktree.write_settled_map = saved.write_settled_map
	worktree.read_cleanup_requests = saved.read_cleanup_requests
	worktree.write_cleanup_requests = saved.write_cleanup_requests
	if not ok then
		error(err, 0)
	end
end

test("settle_reasons_and_auto_detection", function()
	eq(worktree.auto_settle_reason({ prNumber = 12, prState = "MERGED" }), "pr-merged")
	eq(worktree.auto_settle_reason({ prState = "MERGED" }), nil, "merged state without a linked PR must not settle")
	eq(worktree.auto_settle_reason({ prNumber = 12, prState = "CLOSED" }), nil, "closed PR must not auto-settle")
	eq(worktree.auto_settle_reason({ prNumber = 12, prState = "OPEN" }), nil)
	eq(worktree.auto_settle_reason({ prNumber = 12, prState = "MERGED", settledAt = 1, settledReason = "pr-merged" }), nil)
	eq(worktree.auto_settle_reason({
		prNumber = 12,
		prState = "MERGED",
		settleDismissedKey = "12:MERGED",
	}), nil, "dismissed merged PR must not re-settle")
	eq(worktree.auto_settle_reason({
		prNumber = 12,
		prState = "MERGED",
		settleDismissedKey = "12:OPEN",
	}), "pr-merged", "dismissal for another state does not block")
	eq(worktree.parse_settle_reason("manual"), "manual")
	eq(worktree.parse_settle_reason("pr-merged"), "pr-merged")
	eq(worktree.parse_settle_reason("pr-closed"), "pr-closed")
	eq(worktree.parse_settle_reason("evil"), nil)
	eq(worktree.is_settled({ settledAt = 10, settledReason = "manual" }), true)
	eq(worktree.is_settled({ settledAt = 10 }), false)
end)

test("normalize_meta_settled_fields_fail_closed", function()
	local base = {
		repo = "meviusisback/git-tasks-tern",
		repoRoot = "/tmp/repo",
		displayName = "Hello",
		nameSource = "auto",
		provisionalBranch = false,
		createdAt = 123,
	}
	local settled = table.clone(base)
	settled.settledAt = 500
	settled.settledReason = "pr-merged"
	local norm = worktree.normalize_meta(settled)
	assert(norm ~= nil, "valid settled meta")
	eq(norm.settledAt, 500)
	eq(norm.settledReason, "pr-merged")
	local no_reason = table.clone(base)
	no_reason.settledAt = 500
	eq(worktree.normalize_meta(no_reason), nil, "settledAt requires reason")
	local no_time = table.clone(base)
	no_time.settledReason = "manual"
	eq(worktree.normalize_meta(no_time), nil, "reason requires settledAt")
	local bad_reason = table.clone(settled)
	bad_reason.settledReason = "other"
	eq(worktree.normalize_meta(bad_reason), nil)
	local bad_time = table.clone(settled)
	bad_time.settledAt = 0
	eq(worktree.normalize_meta(bad_time), nil)
	local bad_type = table.clone(settled)
	bad_type.settledAt = "500"
	eq(worktree.normalize_meta(bad_type), nil)
	eq(worktree.cleanup_prompt(settled), nil, "settled clears cleanup prompt")
end)

test("agent_provider_catalog_and_command_resolution", function()
	local required = {
		"default",
		"codex-sandboxed",
		"claude-restricted",
		"omp-sandboxed",
		"pi-sandboxed",
		"agy-sandboxed",
		"opencode-sandboxed",
		"hermes-sandboxed",
		"copilot-sandboxed",
		"codex",
		"claude",
		"omp",
		"pi",
		"agy",
		"opencode",
		"hermes",
		"copilot",
	}
	for _, id in required do
		assert(providers.is_id(id), "missing provider " .. id)
	end
	eq(providers.normalize_id("omp-sandboxed"), "omp-sandboxed")
	eq(providers.normalize_id("bogus"), "default")
	eq(providers.normalize_id(nil), "default")
	eq(providers.command_for("default"), nil)
	eq(providers.command_for("omp-sandboxed"), "omp-sandboxed")
	eq(providers.command_for("codex-sandboxed"), "codex --sandbox workspace-write")
	eq(providers.command_for("claude-restricted"), "claude --restricted")
	eq(providers.command_for("copilot"), "copilot")
	eq(providers.command_for("copilot-sandboxed"), "copilot --sandbox")
	eq(providers.resolve_command("codex", "omp-sandboxed"), "codex")
	eq(providers.resolve_command("default", "omp-sandboxed"), "omp-sandboxed")
	eq(providers.resolve_command("bogus", "omp"), "omp")
	eq(providers.resolve_command("default", ""), nil)
	for _, provider in providers.LIST do
		assert(type(provider.id) == "string" and provider.id ~= "")
		assert(type(provider.label) == "string" and provider.label ~= "")
		if provider.command ~= "" then
			eq(providers.command_for(provider.id), provider.command)
		end
	end
	local options = providers.options()
	eq(#options, #providers.LIST)
	for _, option in options do
		assert(providers.is_id(option.value))
		assert(type(option.detail) == "string" and option.detail ~= "")
	end
	for _, base in providers.BASES do
		assert(providers.is_base_id(base.id), "missing base " .. base.id)
		local plain = providers.combine(base.id, false)
		eq(plain, base.id)
		if base.id ~= providers.DEFAULT_ID then
			local sandboxed = providers.combine(base.id, true)
			assert(sandboxed ~= base.id, "missing sandboxed mode for " .. base.id)
			assert(providers.is_id(sandboxed), "invalid sandboxed id for " .. base.id)
			eq(providers.command_for(plain) ~= nil, true, "missing plain command for " .. base.id)
			eq(providers.command_for(sandboxed) ~= nil, true, "missing sandboxed command for " .. base.id)
			local got_base, is_sandboxed = providers.split(plain)
			eq(got_base, base.id)
			eq(is_sandboxed, false)
			local sb, ss = providers.split(sandboxed)
			eq(sb, base.id)
			eq(ss, true)
		end
	end
	local combined_options = providers.options()
	eq(#combined_options, #providers.LIST)
	for _, option in combined_options do
		assert(providers.is_id(option.value))
	end
end)

test("worktree_meta_agent_provider_validates", function()
	local norm = worktree.normalize_meta(valid_meta({ agentProvider = "omp-sandboxed" }))
	assert(norm ~= nil)
	eq(norm.agentProvider, "omp-sandboxed")
	eq(worktree.normalize_meta(valid_meta({ agentProvider = "default" })), nil)
	eq(worktree.normalize_meta(valid_meta({ agentProvider = "evil; rm" })), nil)
	eq(worktree.normalize_meta(valid_meta({ agentProvider = 123 })), nil)
	local created = worktree.new_meta(valid_meta({ agentProvider = "codex-sandboxed" }))
	assert(created ~= nil)
	eq(created.agentProvider, "codex-sandboxed")
	local created_default = worktree.new_meta(valid_meta({ agentProvider = "default" }))
	assert(created_default ~= nil)
	eq(created_default.agentProvider, nil)
end)

test("ensure_meta_stores_agent_provider", function()
	local store: any = {}
	tern = {
		kv = {
			get = function(k: string): any
				return store[k]
			end,
			set = function(k: string, v: any)
				store[k] = v
			end,
		},
	}
	local ok, err = pcall(function()
		local meta, created = worktree.ensure_meta("/tmp/root/.worktrees/wt-prov", {
			repo = "meviusisback/git-tasks-tern",
			repoRoot = "/tmp/root",
			displayName = "Prov",
			nameSource = "auto",
			agentProvider = "omp-sandboxed",
		})
		eq(created, true)
		assert(meta ~= nil)
		eq(meta.agentProvider, "omp-sandboxed")
		local meta_default = worktree.ensure_meta("/tmp/root/.worktrees/wt-def", {
			repo = "meviusisback/git-tasks-tern",
			repoRoot = "/tmp/root",
			displayName = "Def",
			nameSource = "auto",
			agentProvider = "default",
		})
		assert(meta_default ~= nil)
		eq(meta_default.agentProvider, nil)
	end)
	tern = nil
	if not ok then
		error(err, 0)
	end
end)

test("new_repo_name_validation", function()
	eq(util.new_repo_name_ok("my-project"), true)
	eq(util.new_repo_name_ok("Project2"), true)
	eq(util.new_repo_name_ok("a.b_c-d"), true)
	eq(util.new_repo_name_ok(""), false)
	eq(util.new_repo_name_ok(".hidden"), false)
	eq(util.new_repo_name_ok("-dash"), false)
	eq(util.new_repo_name_ok("a/b"), false)
	eq(util.new_repo_name_ok("a b"), false)
	eq(util.new_repo_name_ok(".."), false)
	eq(util.new_repo_name_ok("a;rm"), false)
	eq(util.new_repo_name_ok(string.rep("a", 101)), false)
	eq(util.new_repo_name_ok(string.rep("a", 100)), true)
end)

test("matching_panes_resolved_excludes_nested_worktrees", function()
	local wts = { ["/repo/.worktrees/a"] = true }
	local panes = {
		{ pane = 1, resolved_cwd = "/repo" },
		{ pane = 2, resolved_cwd = "/repo/.worktrees/a" },
		{ pane = 3, resolved_cwd = "/repo/src" },
	}
	local hit = worktree.matching_panes_resolved({ "/repo" }, panes, wts)
	eq(#hit, 2)
	eq(hit[1].pane, 1)
	eq(hit[2].pane, 3)
	local hit_wt = worktree.matching_panes_resolved({ "/repo/.worktrees/a" }, panes, wts)
	eq(#hit_wt, 1)
	eq(hit_wt[1].pane, 2)
end)

test("omp_session_helpers_resume_by_cwd_and_alias", function()
	eq(worktree.pane_title_key("#19 branch.css, branch.luau"), "19 branch.css, branch.luau")
	eq(worktree.pane_title_key("󰌹 LINK: Add GitHub repo link to sidebar"), "link: add github repo link to sidebar")
	eq(worktree.omp_session_slug("/home/u/repo/x/.worktrees/abc", "/home/u"), "-repo-x-.worktrees-abc")
	eq(worktree.omp_session_slug("/opt/other/repo", "/home/u"), "-opt-other-repo")
	local aliases = {
		["/home/u/repo/x/.worktrees/old"] = "/home/u/repo/x/.worktrees/new",
	}
	local variants = worktree.omp_session_paths("/home/u/repo/x/.worktrees/new", aliases)
	eq(#variants, 2)
	eq(variants[1], "/home/u/repo/x/.worktrees/new")
	eq(variants[2], "/home/u/repo/x/.worktrees/old")
	local records = worktree.omp_session_records_parse(table.concat({
		"/s/2026-01-01_a.jsonl\t󰌹 LINK: old\t/home/u/repo/x/.worktrees/old",
		"/s/2026-02-01_b.jsonl\tOTHER\t/home/u/repo/x/.worktrees/old",
		"",
	}, "\n"))
	eq(#records, 2)
	eq(worktree.omp_pick_session(records, "/home/u/repo/x/.worktrees/new", aliases, "LINK: old"), "/s/2026-01-01_a.jsonl")
	eq(worktree.omp_pick_session(records, "/home/u/repo/x/.worktrees/new", aliases, "#19 PR title"), "/s/2026-02-01_b.jsonl")
	eq(worktree.omp_pick_session(records, "/home/u/repo/other", aliases, "nope"), nil)
	eq(worktree.omp_pick_session(records, "/home/u/repo/other", aliases, "LINK: old"), "/s/2026-01-01_a.jsonl")
	local newer = {
		{ file = "/s/2026-01-01_a.jsonl", title = "x", cwd = "/w" },
		{ file = "/s/2026-02-01_b.jsonl", title = "y", cwd = "/w" },
	}
	eq(worktree.omp_pick_session(newer, "/w", {}, "zzz"), "/s/2026-02-01_b.jsonl")
end)

test("provider_model_flag_normalize_and_command", function()
	eq(providers.model_flag("omp"), "--model=")
	eq(providers.model_flag("pi"), "--model")
	eq(providers.model_flag("claude"), "--model")
	eq(providers.model_flag("opencode"), nil)
	eq(providers.model_flag("hermes"), nil)
	eq(providers.model_flag("default"), nil)
	eq(providers.normalize_model("omp-sandboxed", "openai/gpt-5.2"), "openai/gpt-5.2")
	eq(providers.normalize_model("pi", "openai/gpt-4o:high"), "openai/gpt-4o:high")
	eq(providers.normalize_model("claude", "sonnet"), "sonnet")
	eq(providers.normalize_model("claude", "  opus  "), "opus")
	eq(providers.normalize_model("opencode", "openai/gpt-5"), "")
	eq(providers.normalize_model("hermes", "anthropic/claude-sonnet-4.6"), "")
	eq(providers.normalize_model("default", "gpt-5"), "")
	eq(providers.normalize_model("omp", "x; rm -rf /"), "")
	eq(providers.normalize_model("omp", "a b"), "")
	eq(providers.normalize_model("omp", "-leading"), "")
	eq(providers.normalize_model("omp", "under#hash"), "")
	eq(providers.normalize_model("omp", string.rep("a", 129)), "")
	eq(providers.normalize_model("omp", nil), "")
	eq(providers.normalize_model("omp", ""), "")
	eq(providers.command_for("omp-sandboxed", "openai/gpt-5.2"), "omp-sandboxed --model=openai/gpt-5.2")
	eq(providers.command_for("claude-restricted", "sonnet"), "claude --restricted --model sonnet")
	eq(providers.command_for("codex-sandboxed", "gpt-x"), "codex --sandbox workspace-write --model gpt-x")
	eq(providers.command_for("opencode-sandboxed", "openai/gpt-5"), "opencode-sandboxed")
	eq(providers.command_for("default", "gpt-5"), nil)
	eq(providers.resolve_command("default", "omp-sandboxed", "gpt-5"), "omp-sandboxed")
	eq(providers.resolve_command("omp", "fallback-cmd", "bad token"), "omp")
end)

test("provider_model_catalog_options_parsers_and_meta", function()
	eq(providers.has_model_catalog("claude", nil), true)
	eq(providers.has_model_catalog("copilot", nil), true)
	eq(providers.has_model_catalog("omp", nil), false)
	eq(providers.has_model_catalog("omp", {}), false)
	eq(providers.has_model_catalog("omp", { "openai/gpt-5.2" }), true)
	eq(providers.has_model_catalog("codex", nil), false)
	eq(providers.has_model_catalog("opencode", { "openai/gpt-5" }), false)
	eq(providers.has_model_catalog("default", { "gpt-5" }), false)
	local claude_options = providers.model_options("claude", nil)
	eq(claude_options[1].value, "")
	assert(claude_options[2].value == "sonnet", "claude seed missing")
	local omp_options = providers.model_options("omp", { "openai/gpt-5.2", "openai/gpt-5.2", "bad token" })
	eq(#omp_options, 2)
	eq(omp_options[2].value, "openai/gpt-5.2")
	eq(providers.effective_model("claude", "opus", nil), "opus")
	eq(providers.effective_model("omp", "openai/gpt-5.2", { "openai/gpt-5.2" }), "openai/gpt-5.2")
	eq(providers.effective_model("omp", "stale/model", { "openai/gpt-5.2" }), "")
	eq(providers.effective_model("codex", "gpt-x", nil), "")
	local omp_ids = providers.model_ids_from_omp_json({
		models = {
			{ kind = "chat", selector = "openai/gpt-5.2" },
			{ kind = "embedding", selector = "openai/text-3" },
			{ kind = "chat", selector = "openai/gpt-5.2" },
			{ kind = "chat", selector = "evil;id" },
			{ kind = "chat" },
			"junk",
		},
	})
	eq(#omp_ids, 1)
	eq(omp_ids[1], "openai/gpt-5.2")
	eq(#providers.model_ids_from_omp_json(nil), 0)
	eq(#providers.model_ids_from_omp_json({}), 0)
	local pi_ids = providers.model_ids_from_pi_table(table.concat({
		"provider           model                                        context  max-out",
		"openai             gpt-4o                                     128K     16K",
		"  anthropic        claude-sonnet-4                             200K     64K",
		"openai             gpt-4o                                     128K     16K",
	}, "\n"))
	eq(#pi_ids, 2)
	eq(pi_ids[1], "openai/gpt-4o")
	eq(pi_ids[2], "anthropic/claude-sonnet-4")
	eq(#providers.model_ids_from_pi_table(nil), 0)
	local with_model = worktree.normalize_meta(valid_meta({ agentProvider = "omp-sandboxed", agentModel = "openai/gpt-5.2" }))
	assert(with_model ~= nil)
	eq(with_model.agentModel, "openai/gpt-5.2")
	eq(worktree.normalize_meta(valid_meta({ agentModel = "openai/gpt-5.2" })), nil)
	eq(worktree.normalize_meta(valid_meta({ agentProvider = "omp-sandboxed", agentModel = "evil;id" })), nil)
	eq(worktree.normalize_meta(valid_meta({ agentProvider = "opencode-sandboxed", agentModel = "openai/gpt-5" })), nil)
	local created = worktree.new_meta(valid_meta({ agentProvider = "claude-restricted", agentModel = "sonnet" }))
	assert(created ~= nil)
	eq(created.agentModel, "sonnet")
	local created_flagless = worktree.new_meta(valid_meta({ agentProvider = "opencode-sandboxed", agentModel = "openai/gpt-5" }))
	assert(created_flagless ~= nil)
	eq(created_flagless.agentModel, nil)
end)

test("cwd_in_checkout_excludes_nested_worktrees", function()
	local wts = {
		["/repo/git-tasks-tern/.worktrees/49a5a591"] = true,
	}
	-- Main checkout itself and its subdirectories.
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern", "/repo/git-tasks-tern", wts), true)
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern/src", "/repo/git-tasks-tern", wts), true)
	-- Agent working in the linked worktree does not count for the main checkout.
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern/.worktrees/49a5a591", "/repo/git-tasks-tern", wts), false)
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern/.worktrees/49a5a591/src", "/repo/git-tasks-tern", wts), false)
	-- And counts for that worktree itself.
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern/.worktrees/49a5a591/src", "/repo/git-tasks-tern/.worktrees/49a5a591", wts), true)
	-- A different worktree never counts for this one.
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern/.worktrees/other", "/repo/git-tasks-tern/.worktrees/49a5a591", wts), false)
	-- Unregistered nested dir still behaves like a normal subdirectory.
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern/docs", "/repo/git-tasks-tern", {}), true)
	-- Sibling prefix is not inside.
	eq(worktree.cwd_in_checkout("/repo/git-tasks-tern-2", "/repo/git-tasks-tern", wts), false)
end)

test("repo_group_meta_keeps_only_repo", function()
	local meta = worktree.repo_group_meta({
		repo = "meviusisback/git-tasks-tern",
		repoRoot = "/home/alberto/repo/git-tasks-tern",
		displayName = "#21 Make worktree name follow title",
		nameSource = "pr",
		prNumber = 21,
		prState = "MERGED",
		settledAt = 1798640000,
		settledReason = "pr-merged",
		threadTitle = "SIDEBAR: Fix sidebar title",
		autoFolder = false,
	})
	eq(meta.repo, "meviusisback/git-tasks-tern")
	eq(meta.displayName, nil)
	eq(meta.prNumber, nil)
	eq(meta.prState, nil)
	eq(meta.settledAt, nil)
	eq(meta.settledReason, nil)
	eq(meta.nameSource, nil)
	eq(meta.threadTitle, nil)
	eq(meta.autoFolder, nil)
	eq(worktree.repo_group_meta(nil).repo, "")
	eq(worktree.repo_group_meta({ repo = 42 }).repo, "")
end)

test("thread_tab_cwd_ignores_focused_plugin_pane", function()
	local panes = {
		{ pane = 1, tab = 7, kind = "agent", cwd = "/home/alberto/repo/task-manager-tern" },
		{ pane = 2, tab = 7, kind = "plugin", cwd = "/home/alberto/repo/git-tasks-tern" },
	}
	-- Focus on the agent pane: tab.cwd is the agent checkout.
	eq(worktree.thread_tab_cwd({ id = 7, pane = 1, cwd = "/home/alberto/repo/task-manager-tern" }, panes),
		"/home/alberto/repo/task-manager-tern")
	-- Focus moves onto the Git Tasks plugin block: tab.cwd flips to the
	-- plugin's own directory, but classification must not move with it.
	eq(worktree.thread_tab_cwd({ id = 7, pane = 2, cwd = "/home/alberto/repo/git-tasks-tern" }, panes),
		"/home/alberto/repo/task-manager-tern")
	-- Agent pane beats a terminal pane regardless of focus.
	eq(worktree.thread_tab_cwd({ id = 9, pane = 4, cwd = "/tmp/term" }, {
		{ pane = 4, tab = 9, kind = "terminal", cwd = "/tmp/term" },
		{ pane = 5, tab = 9, kind = "agent", cwd = "/tmp/agent" },
	}), "/tmp/agent")
	-- Plugin-only tab falls back to tab.cwd.
	eq(worktree.thread_tab_cwd({ id = 8, pane = 3, cwd = "/tmp/plugin-dir" }, {
		{ pane = 3, tab = 8, kind = "plugin", cwd = "/tmp/plugin-dir" },
	}), "/tmp/plugin-dir")
	-- No panes: tab cwd. Invalid/relative cwd rejected.
	eq(worktree.thread_tab_cwd({ id = 10, pane = 6, cwd = "/tmp/only" }, {}), "/tmp/only")
	eq(worktree.thread_tab_cwd({ id = 11, cwd = "../bad" }, {}), "")
end)

test("normalize_settled_record_sanitizes_and_validates", function()
	local raw = {
		path = "/tmp/root/.worktrees/w1",
		repo = "meviusisback/git-tasks-tern",
		repoRoot = "/tmp/root",
		displayName = "Done" .. BIDI .. ESC .. "[31m",
		branch = "wt/w1",
		prNumber = 12,
		prUrl = "https://github.com/a/b/pull/12",
		prState = "MERGED",
		settledAt = 100,
		settledReason = "pr-merged",
		worktreeDeleted = true,
		branchDeleted = true,
		note = "ok",
	}
	local norm = worktree.normalize_settled(raw)
	assert(norm ~= nil, "valid record")
	eq(norm.displayName, "Done")
	eq(norm.worktreeDeleted, true)
	eq(norm.branchDeleted, true)
	local function bad(field: string, value: any)
		local copy = table.clone(raw)
		copy[field] = value
		eq(worktree.normalize_settled(copy), nil, field .. " should fail closed")
	end
	bad("path", "/tmp/../root/.worktrees/w1")
	bad("repoRoot", "relative")
	bad("prNumber", 0)
	bad("prUrl", "http://evil.example")
	bad("prState", "WEIRD")
	bad("settledAt", 0)
	bad("settledReason", "other")
	bad("worktreeDeleted", "yes")
	bad("branchDeleted", 1)
	bad("note", 42)
	local bad_branch = table.clone(raw)
	bad_branch.branch = "wt/bad name"
	local norm_branch = worktree.normalize_settled(bad_branch)
	assert(norm_branch ~= nil and norm_branch.branch == "", "invalid branch display cleared")
end)

test("settled_archive_store_upsert_update_and_cap", function()
	with_settle_stores({}, function(archive: any)
		local path = "/tmp/root/.worktrees/w1"
		local meta = valid_meta({
			prNumber = 12,
			prUrl = "https://github.com/a/b/pull/12",
			prState = "MERGED",
			settledAt = 100,
			settledReason = "pr-merged",
		})
		local rec = worktree.settled_record(path, meta, { branch = "wt/w1" })
		assert(rec ~= nil and rec.settledReason == "pr-merged" and rec.branch == "wt/w1")
		local saved, err = worktree.upsert_settled(rec)
		assert(saved ~= nil and err == nil)
		eq(#worktree.read_settled_entries(), 1)
		local updated, uerr = worktree.update_settled(path, {
			worktreeDeleted = true,
			branchDeleted = true,
			note = "done",
		})
		assert(updated ~= nil and uerr == nil)
		eq(updated.worktreeDeleted, true)
		eq(updated.branchDeleted, true)
		eq(updated.note, "done")
		for i = 1, 103 do
			local p = "/tmp/root/.worktrees/w" .. tostring(1000 + i)
			local m = valid_meta({ settledAt = 200 + i, settledReason = "manual" })
			local r = worktree.settled_record(p, m, {})
			assert(r ~= nil and worktree.upsert_settled(r) ~= nil)
		end
		local entries = worktree.read_settled_entries()
		eq(#entries, 100, "archive capped at 100 newest")
		assert(entries[1].settledAt > entries[#entries].settledAt, "newest first")
		assert(next(archive) ~= nil, "persisted in stub archive")
	end)
end)

test("settle_thread_marks_archives_and_reports_safe_keep_or_delete", function()
	local path = "/tmp/root/.worktrees/w1"
	-- Archive only (no deletion).
	local only_meta = {
		[path] = valid_meta({
			prNumber = 12,
			prUrl = "https://github.com/a/b/pull/12",
			prState = "MERGED",
		}),
	}
	with_settle_stores(only_meta, function(_archive: any)
		local result, err
		worktree.settle_thread(path, { deleteWorktree = false, branch = "wt/w1" }, function(r: any, e: any)
			result, err = r, e
		end)
		assert(err == nil and result ~= nil, tostring(err))
		eq(result.settled, true)
		eq(result.deleted, false)
		local meta = only_meta[path]
		assert(meta ~= nil and meta.settledAt ~= nil and meta.settledReason == "pr-merged")
		local entries = worktree.read_settled_entries()
		eq(#entries, 1)
		eq(entries[1].branch, "wt/w1")
		eq(entries[1].worktreeDeleted, false)
	end)
	-- Successful clean deletion: archive records deletion, meta goes away.
	local clean_meta = {
		[path] = valid_meta({
			prNumber = 12,
			prUrl = "https://github.com/a/b/pull/12",
			prState = "MERGED",
		}),
	}
	with_settle_stores(clean_meta, function(_archive: any)
		local stubs = delete_stubs({ dirty = {}, unpushed = 0 })
		local result, err
		with_git_stubs(stubs, function()
			worktree.settle_thread(path, { branch = "wt/w1", get_panes = function() return {} end }, function(r: any, e: any)
				result, err = r, e
			end)
		end)
		assert(err == nil and result ~= nil, tostring(err))
		eq(result.settled, true)
		eq(result.deleted, true)
		eq(result.branchDeleted, true)
		eq(clean_meta[path], nil, "metadata removed after delete")
		local entries = worktree.read_settled_entries()
		eq(#entries, 1)
		eq(entries[1].worktreeDeleted, true)
		eq(entries[1].branchDeleted, true)
	end)
	-- Live pane: settled/archived with a clear note; no git deletion runs.
	local live_meta = {
		[path] = valid_meta({
			prNumber = 12,
			prUrl = "https://github.com/a/b/pull/12",
			prState = "MERGED",
		}),
	}
	with_settle_stores(live_meta, function(_archive: any)
		local stubs, calls = delete_stubs({ dirty = {}, unpushed = 0 })
		local runner = fake_resolve_runner({
			["/tmp/root/.worktrees/w1"] = "/tmp/root/.worktrees/w1",
			["/tmp/root/.worktrees/w1/sub"] = "/tmp/root/.worktrees/w1/sub",
		})
		local result, err
		with_git_stubs(stubs, function()
			worktree.settle_thread(path, {
				branch = "wt/w1",
				resolve_runner = runner,
				get_panes = function()
					return {
						{ pane = "t1", cwd = "/tmp/root/.worktrees/w1/sub" },
					}
				end,
			}, function(r: any, e: any)
				result, err = r, e
			end)
		end)
		assert(err == nil and result ~= nil, tostring(err))
		eq(result.settled, true)
		eq(result.deleted, false)
		assert(string.find(tostring(result.note), "live pane", 1, true) ~= nil, tostring(result.note))
		eq(calls.remove, 0, "no git worktree removal while a pane is live")
		eq(worktree.read_settled_entries()[1].worktreeDeleted, false)
	end)
	-- Dirty worktree: settled/archived, worktree kept, no forced deletion.
	local dirty_meta = {
		[path] = valid_meta({
			prNumber = 12,
			prUrl = "https://github.com/a/b/pull/12",
			prState = "MERGED",
		}),
	}
	with_settle_stores(dirty_meta, function(_archive: any)
		local stubs = delete_stubs({ dirty = { { status = " M", path = "dirty.txt" } }, unpushed = 0 })
		local result, err
		with_git_stubs(stubs, function()
			worktree.settle_thread(path, { branch = "wt/w1", get_panes = function() return {} end }, function(r: any, e: any)
				result, err = r, e
			end)
		end)
		assert(err == nil and result ~= nil, tostring(err))
		eq(result.settled, true)
		eq(result.deleted, false)
		assert(string.find(tostring(result.note), "Force delete", 1, true) ~= nil, tostring(result.note))
		assert(dirty_meta[path] ~= nil and dirty_meta[path].settledAt ~= nil, "settled meta kept")
		local entries = worktree.read_settled_entries()
		eq(entries[1].worktreeDeleted, false)
		assert(string.find(entries[1].note, "Force delete", 1, true) ~= nil)
	end)
end)

test("apply_pr_sync_unsettles_reused_or_reopened_threads", function()
	local path = "/tmp/root/.worktrees/w1"
	local meta_store = {
		[path] = valid_meta({
			prNumber = 9,
			prUrl = "https://github.com/a/b/pull/9",
			prState = "MERGED",
			prBranch = "wt/w1",
			settleDismissedKey = "9:MERGED",
			settledAt = 100,
			settledReason = "pr-merged",
			displayName = "#9 old title",
		}),
	}
	with_settle_stores(meta_store, function(archive: any, cleanup: any)
		local rec = worktree.settled_record(path, meta_store[path], { branch = "wt/w1" })
		assert(worktree.upsert_settled(rec) ~= nil)
		worktree.request_cleanup(path, 50)
		eq(archive[path] ~= nil, true)
		eq(cleanup[path], 50)
		-- Reusing the settled worktree for a new PR removes the old archive
		-- and pending cleanup, and clears the settled marker.
		local updated, err = worktree.apply_pr_sync(path, {
			number = 10,
			url = "https://github.com/a/b/pull/10",
			state = "OPEN",
			title = "new title",
		})
		assert(updated ~= nil and err == nil, tostring(err))
		eq(updated.prNumber, 10)
		eq(updated.prState, "OPEN")
		eq(updated.settledAt, nil)
		eq(updated.settledReason, nil)
		eq(updated.settleDismissedKey, nil, "new PR clears old settlement dismissal")
		eq(archive[path], nil, "old archive removed")
		eq(cleanup[path], nil, "old cleanup request cleared")
		-- Re-opening the same PR also clears settlement.
		meta_store[path].settledAt = 200
		meta_store[path].settledReason = "pr-merged"
		local reopened = worktree.apply_pr_sync(path, {
			number = 10,
			url = "https://github.com/a/b/pull/10",
			state = "OPEN",
			title = "new title",
		})
		assert(reopened ~= nil and reopened.settledAt == nil, "reopened PR unsettles")
		-- Re-syncing the same merged PR keeps settlement.
		meta_store[path].settledAt = 300
		meta_store[path].settledReason = "pr-merged"
		meta_store[path].settleDismissedKey = "10:OPEN"
		local same = worktree.apply_pr_sync(path, {
			number = 10,
			url = "https://github.com/a/b/pull/10",
			state = "MERGED",
			headRefName = "wt/fix",
			title = "new title",
		})
		assert(same ~= nil and same.settledAt == 300, "same merged PR stays settled")
		eq(same.prBranch, "wt/fix")
		eq(same.settleDismissedKey, "10:OPEN", "same PR keeps prior dismissal state")
		-- A manual unsettle dismissal survives a later sync and blocks
		-- auto-settlement until the PR reopens or a new PR is linked.
		meta_store[path].settledAt = nil
		meta_store[path].settledReason = nil
		meta_store[path].settleDismissedKey = "10:MERGED"
		local dismissed = worktree.apply_pr_sync(path, {
			number = 10,
			url = "https://github.com/a/b/pull/10",
			state = "MERGED",
			headRefName = "wt/fix",
			title = "new title",
		})
		assert(dismissed ~= nil and dismissed.settleDismissedKey == "10:MERGED")
		eq(worktree.auto_settle_reason(dismissed), nil, "dismissed merged PR does not settle")
	end)
end)

test("reconcile_settled_archive_refreshes_retries_and_removes", function()
	local path = "/tmp/root/.worktrees/w1"
	local meta_store = {
		[path] = valid_meta({
			prNumber = 10,
			prUrl = "https://github.com/a/b/pull/10",
			prState = "MERGED",
			settledAt = 300,
			settledReason = "pr-merged",
			displayName = "#10 new title",
		}),
	}
	with_settle_stores(meta_store, function(archive: any, cleanup: any)
		local old_meta = valid_meta({
			prNumber = 9,
			prUrl = "https://github.com/a/b/pull/9",
			prState = "MERGED",
			settledAt = 100,
			settledReason = "pr-merged",
			displayName = "#9 old title",
		})
		local old_rec = worktree.settled_record(path, old_meta, {
			note = "refusing to delete worktree: 1 live pane(s) use it; close them first",
		})
		assert(worktree.upsert_settled(old_rec) ~= nil)
		worktree.reconcile_settled_archive()
		local entries = worktree.read_settled_entries()
		eq(#entries, 1)
		eq(entries[1].prNumber, 10)
		eq(entries[1].displayName, "#10 new title")
		assert(string.find(entries[1].note, "live pane", 1, true) ~= nil)
		assert(cleanup[path] == nil, "reconcile must not queue immediate deletion")
		-- Once the thread is no longer settled, reconcile drops its archive.
		archive[path].worktreeDeleted = false
		meta_store[path].settledAt = nil
		meta_store[path].settledReason = nil
		worktree.reconcile_settled_archive()
		eq(#worktree.read_settled_entries(), 0)
		eq(archive[path], nil)
	end)
end)

test("cleanup_requests_validate_queue_prune_and_clear", function()
	local store: { [string]: number } = {}
	local saved = {
		read_cleanup_requests = worktree.read_cleanup_requests,
		write_cleanup_requests = worktree.write_cleanup_requests,
	}
	worktree.read_cleanup_requests = function()
		return copy_table(store)
	end
	worktree.write_cleanup_requests = function(map: any)
		if type(map) ~= "table" then
			return false
		end
		for key in pairs(store) do
			store[key] = nil
		end
		for key, value in map do
			store[key] = value
		end
		return true
	end
	local ok, err = pcall(function()
		eq(worktree.request_cleanup("", 10), false)
		eq(worktree.request_cleanup("/", 10), false)
		eq(worktree.request_cleanup("/tmp/bad\0path", 10), false)
		local good = "/tmp/root/.worktrees/w1"
		eq(worktree.request_cleanup(good, 10), true)
		eq(worktree.request_cleanup(good, 20), true)
		eq(store[good], 20)
		local paths: { [string]: number } = {}
		for i = 1, 105 do
			local p = "/tmp/root/.worktrees/w" .. tostring(i)
			paths[p] = true
			eq(worktree.request_cleanup(p, 100 + i), true)
		end
		local count = 0
		for _ in store do
			count += 1
		end
		eq(count, 100)
		assert(store["/tmp/root/.worktrees/w1"] == nil, "oldest request pruned")
		assert(store["/tmp/root/.worktrees/w105"] == 205, "newest kept")
		eq(worktree.clear_cleanup_request("/tmp/root/.worktrees/w105"), true)
		assert(store["/tmp/root/.worktrees/w105"] == nil)
		eq(worktree.clear_cleanup_request(""), false)
	end)
	worktree.read_cleanup_requests = saved.read_cleanup_requests
	worktree.write_cleanup_requests = saved.write_cleanup_requests
	if not ok then
		error(err, 0)
	end
end)

test("auto_cleanup_waits_for_grace_period", function()
	local now = 1_800_000_000
	local grace = worktree.AUTO_CLEANUP_GRACE_S
	eq(grace, 3 * 24 * 60 * 60)
	eq(worktree.auto_cleanup_due({ settledAt = now - grace }, now), true, "at grace boundary")
	eq(worktree.auto_cleanup_due({ settledAt = now - grace + 1 }, now), false, "younger than grace")
	eq(worktree.auto_cleanup_due({ settledAt = now - grace - 10 }, now), true)
	eq(worktree.auto_cleanup_due({ created = now - grace - 10 }, now), false, "unsettled never due")
	eq(worktree.auto_cleanup_due(nil, now), false)
	eq(worktree.auto_cleanup_due({ settledAt = now - 100 }, now, 50), true, "custom grace")
	eq(worktree.auto_cleanup_due({ settledAt = now - 100 }, now, 500), false, "custom grace blocks")
	local old_path = "/tmp/root/.worktrees/old"
	local fresh_path = "/tmp/root/.worktrees/fresh"
	local active_path = "/tmp/root/.worktrees/active"
	local store = {
		[old_path] = valid_meta({ settledAt = now - grace - 5, settledReason = "pr-merged" }),
		[fresh_path] = valid_meta({ settledAt = now - 60, settledReason = "pr-merged" }),
		[active_path] = valid_meta({ createdAt = now - grace - 5 }),
	}
	with_settle_stores(store, function()
		local due = worktree.cleanup_due_paths(now)
		eq(#due, 1)
		eq(due[1], old_path)
		eq(#worktree.cleanup_due_paths(now, 30), 2, "shorter grace makes fresh thread due")
	end)
end)

test("active_items_hide_settled_worktrees", function()
	local items = {
		{
			kind = "pr",
			repo = "acme/demo",
			number = 1,
			state = "OPEN",
			title = "Active PR",
			updatedAt = "2026-12-25T10:00:00Z",
		},
		{
			kind = "worktree",
			repo = "acme/demo",
			path = "/tmp/demo/.worktrees/active",
			displayName = "Active worktree",
			updatedAt = "2026-12-25T11:00:00Z",
		},
		{
			kind = "worktree",
			repo = "acme/demo",
			path = "/tmp/demo/.worktrees/settled",
			displayName = "Settled worktree",
			settledAt = 1798000000,
			updatedAt = "2026-12-25T12:00:00Z",
		},
	}
	local visible = util.active_items(items)
	eq(#visible, 2)
	for _, item in visible do
		assert(item.displayName ~= "Settled worktree", "settled worktree must be hidden")
	end
end)

-- Start-page helpers --------------------------------------------------------

test("utf16_offsets_and_splice", function()
	local s = "a😀é\nz"
	eq(util.utf16_len(s), 6, "len")
	eq(util.utf16_to_byte(s, 1), 1, "after a")
	eq(util.utf16_to_byte(s, 3), 5, "after emoji")
	eq(util.byte_to_utf16(s, 5), 3, "emoji bytes to units")
	eq(util.utf16_clamp(s, 99), 6, "clamp high")
	eq(util.utf16_clamp(s, -3), 0, "clamp low")
	eq(util.utf16_clamp(s, nil), 6, "clamp nil")
	eq(util.utf16_align(s, 2), 1, "align surrogate down")
	eq(util.utf16_prev(s, 3), 1, "prev skips emoji")
	eq(util.utf16_next(s, 1), 3, "next skips emoji")
	eq(util.utf16_prev(s, 0), 0, "prev at zero")
	eq(util.utf16_next(s, 6), 6, "next at end")
	local out, caret = util.utf16_splice(s, 1, 3, "X")
	eq(out, "aXé\nz", "splice replaces emoji")
	eq(caret, 2, "splice caret")
	local inserted, caret2 = util.utf16_splice("ab", 1, 1, "😀")
	eq(inserted, "a😀b", "splice insert emoji")
	eq(caret2, 3, "caret after emoji")
	local removed, caret3 = util.utf16_splice("a😀b", 3, 1, "")
	eq(removed, "ab", "splice backwards range")
	eq(caret3, 1, "caret after delete")
	eq(util.utf16_len(""), 0, "empty len")
	eq(util.utf16_to_byte("", 3), 0, "empty to byte")
	eq(util.utf16_splice(nil, 0, 0, "hi"), "hi", "nil source splice")
end)

test("summarize_line_collapses_and_bounds", function()
	eq(util.summarize_line("  first\n\tsecond   line  ", 120), "first second line", "collapse")
	eq(util.summarize_line("a\r\nb", 120), "a b", "crlf")
	eq(util.summarize_line("😀😀😀😀", 2), "😀😀", "codepoint bound")
	eq(util.summarize_line("😀😀😀", 2), "😀😀", "emoji not split")
	eq(util.summarize_line("abc", 0), "", "zero limit")
	eq(util.summarize_line(nil, 10), "", "nil text")
	eq(#util.summarize_line(string.rep("word ", 100), 120) <= 120, true, "bounded length")
	eq(string.find(util.summarize_line("one\ntwo\nthree", 120), "\n", 1, true), nil, "single line")
end)

test("recent_repos_parse_and_push", function()
	local parsed = util.parse_recent_repos({
		"acme/one",
		"ACME/ONE",
		"No project",
		"bad",
		"-x/repo",
		"acme/two",
		"acme/one",
		123,
	}, 2)
	eq(#parsed, 2, "deduped and capped")
	eq(parsed[1], "acme/one", "keeps first casing")
	eq(parsed[2], "acme/two", "keeps second")
	eq(#util.parse_recent_repos("nope"), 0, "non-table")
	eq(#util.parse_recent_repos({ "acme/one" }, 0), 0, "zero max")
	local pushed = util.push_recent_repo({ "acme/two", "acme/one" }, "ACME/ONE", 12)
	eq(pushed[1], "ACME/ONE", "moves existing to front")
	eq(#pushed, 2, "no duplicate after push")
	local pushed_bad = util.push_recent_repo({ "acme/one" }, "No project", 12)
	eq(#pushed_bad, 1, "rejects No project")
	local pushed_new = util.push_recent_repo({ "acme/one" }, "acme/new", 2)
	eq(#pushed_new, 2, "cap after push")
	eq(pushed_new[1], "acme/new", "new first")
	eq(pushed_new[2], "acme/one", "keeps previous")
end)

test("start_repo_entries_merges_and_filters", function()
	local followed = { "acme/one", "acme/two", "bad" }
	local clones = {
		{ repo = "acme/two", path = "/tmp/two" },
		{ repo = "local/three", path = "/tmp/three" },
		{ repo = "No project", path = "/tmp/x" },
		{ repo = "acme/one", path = "/tmp/one" },
	}
	local recent = { "acme/two", "acme/one", "No project" }
	local all = util.start_repo_entries(followed, clones, recent, nil)
	eq(#all, 3, "merged count")
	eq(all[1].repo, "acme/two", "recent first")
	eq(all[1].recent, true, "recent flag")
	eq(all[1].is_local, true, "local flag from clone")
	eq(all[2].repo, "acme/one", "second recent")
	eq(all[2].is_local, true, "followed also local clone")
	eq(all[3].repo, "local/three", "clone appended")
	eq(all[3].recent, false, "clone not recent")
	eq(all[3].is_local, true, "clone is_local")
	local filtered = util.start_repo_entries(followed, clones, recent, "THREE")
	eq(#filtered, 1, "query filters")
	eq(filtered[1].repo, "local/three", "query match")
	local by_name = util.start_repo_entries(followed, clones, recent, "one")
	eq(#by_name, 1, "name match")
	eq(by_name[1].repo, "acme/one", "name match repo")
	local none = util.start_repo_entries(followed, clones, recent, "zzz")
	eq(#none, 0, "no match")
	local empty = util.start_repo_entries(nil, nil, nil, nil)
	eq(#empty, 0, "empty inputs")
end)

test("normalize_settled_rejects_placeholder_repo", function()
	local base = {
		path = "/tmp/demo/.worktrees/wt",
		repo = "acme/demo",
		repoRoot = "/tmp/demo",
		displayName = "Demo",
		settledAt = 100,
		settledReason = "manual",
	}
	eq(worktree.normalize_settled(base) ~= nil, true, "valid record")
	local no_project = table.clone(base)
	no_project.repo = "No project"
	eq(worktree.normalize_settled(no_project), nil, "No project rejected")
	local bare = table.clone(base)
	bare.repo = "demo"
	eq(worktree.normalize_settled(bare), nil, "bare repo rejected")
end)

-- Runner ---------------------------------------------------------------------

local filter = ...
local passed, failed = 0, 0
for _, t in tests do
	if not filter or filter == "" or string.find(t.name, filter, 1, true) then
		local ok, err = pcall(t.fn)
		if ok then
			passed += 1
			print("PASS " .. t.name)
		else
			failed += 1
			print("FAIL " .. t.name .. ": " .. tostring(err))
		end
	end
end
print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then
	error("worktree unit tests failed", 0)
end
