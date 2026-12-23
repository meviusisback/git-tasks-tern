-- Standalone Luau unit checks for lib/worktree.luau pure lifecycle logic.
-- Run: luau tests/worktree_unit.luau [--program-args <name-filter>]

local worktree = require("../lib/worktree")

local tests = {}
local function test(name: string, fn: () -> ())
	table.insert(tests, { name = name, fn = fn })
end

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
	eq(r.nameSource, "auto")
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
