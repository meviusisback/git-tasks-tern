-- Worktree lifecycle helpers: deterministic naming, metadata persistence,
-- safe provisional branch renaming, PR lifecycle prompts and guarded cleanup.
-- Pure decision functions are at the top and are exercised by tests.

local util = require("./util")
local git = require("./git")
local gh = require("./gh")

local worktree = {}

-- ---------------------------------------------------------------------------
-- Pure helpers (no tern globals; unit-testable with plain Luau)
-- ---------------------------------------------------------------------------

function worktree.canonical_path(path: any): string
	local s = tostring(path or "")
	if s == "" then
		return ""
	end
	local absolute = string.sub(s, 1, 1) == "/"
	local parts: { string } = {}
	for part in string.gmatch(s, "[^/]+") do
		if part == "." then
			-- skip
		elseif part == ".." then
			if #parts > 0 and parts[#parts] ~= ".." then
				table.remove(parts)
			elseif not absolute then
				table.insert(parts, "..")
			end
		else
			table.insert(parts, part)
		end
	end
	local out = table.concat(parts, "/")
	if absolute then
		return "/" .. out
	end
	return if out == "" then "." else out
end

function worktree.has_dotdot(path: any): boolean
	for part in string.gmatch(tostring(path or ""), "[^/]+") do
		if part == ".." then
			return true
		end
	end
	return false
end

local function decode_codepoints(s: string): { number }
	local cps: { number } = {}
	local i = 1
	local n = #s
	while i <= n do
		local b1 = string.byte(s, i) or 0
		if b1 < 0x80 then
			table.insert(cps, b1)
			i += 1
		elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= n then
			local b2 = string.byte(s, i + 1) or 0
			if b2 >= 0x80 and b2 <= 0xBF then
				table.insert(cps, (b1 - 0xC0) * 64 + (b2 - 0x80))
				i += 2
			else
				i += 1
			end
		elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= n then
			local b2 = string.byte(s, i + 1) or 0
			local b3 = string.byte(s, i + 2) or 0
			if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF then
				local cp = (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80)
				if cp >= 0x800 and not (cp >= 0xD800 and cp <= 0xDFFF) then
					table.insert(cps, cp)
					i += 3
				else
					i += 1
				end
			else
				i += 1
			end
		elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= n then
			local b2 = string.byte(s, i + 1) or 0
			local b3 = string.byte(s, i + 2) or 0
			local b4 = string.byte(s, i + 3) or 0
			if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF then
				local cp = (b1 - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80)
				if cp >= 0x10000 and cp <= 0x10FFFF then
					table.insert(cps, cp)
					i += 4
				else
					i += 1
				end
			else
				i += 1
			end
		else
			i += 1
		end
	end
	return cps
end

local function encode_codepoint(cp: number): string
	if cp < 0x80 then
		return string.char(cp)
	elseif cp < 0x800 then
		return string.char(0xC0 + cp // 64, 0x80 + cp % 64)
	elseif cp < 0x10000 then
		return string.char(0xE0 + cp // 4096, 0x80 + (cp // 64) % 64, 0x80 + cp % 64)
	end
	return string.char(0xF0 + cp // 262144, 0x80 + (cp // 4096) % 64, 0x80 + (cp // 64) % 64, 0x80 + cp % 64)
end

local function is_space_cp(cp: number): boolean
	return cp == 32 or (cp >= 9 and cp <= 13) or cp == 0x2028 or cp == 0x2029
end

local function is_format_cp(cp: number): boolean
	return cp == 0x00AD
		or cp == 0x061C
		or cp == 0x180E
		or (cp >= 0x200B and cp <= 0x200F)
		or (cp >= 0x202A and cp <= 0x202E)
		or (cp >= 0x2060 and cp <= 0x206F)
		or cp == 0xFEFF
		or (cp >= 0xFFF9 and cp <= 0xFFFB)
		or (cp >= 0x1BCA0 and cp <= 0x1BCA3)
		or (cp >= 0x1D173 and cp <= 0x1D17A)
		or cp == 0xE0001
		or (cp >= 0xE0020 and cp <= 0xE007F)
end

-- Single safe display-text sanitizer: strips C0/C1/DEL controls, ANSI escape
-- sequences, bidi controls and other format characters, collapses whitespace
-- and caps by codepoints without splitting UTF-8. Non-string input is empty.
function worktree.safe_text(text: any, max_len: number?): string
	if type(text) ~= "string" or text == "" then
		return ""
	end
	local limit = max_len or 80
	if limit <= 0 then
		return ""
	end
	local cps = decode_codepoints(text)
	local out: { number } = {}
	local last_space = true
	local i = 1
	local n = #cps
	while i <= n do
		local cp = cps[i] or 0
		if cp == 0x1B then
			local nxt = cps[i + 1]
			if nxt == 0x5B then
				i += 2
				while i <= n do
					local c = cps[i] or 0
					i += 1
					if c >= 0x40 and c <= 0x7E then
						break
					end
				end
			elseif nxt == 0x5D then
				i += 2
				while i <= n do
					local c = cps[i] or 0
					if c == 0x07 then
						i += 1
						break
					elseif c == 0x1B and cps[i + 1] == 0x5C then
						i += 2
						break
					end
					i += 1
				end
			elseif nxt ~= nil and nxt >= 0x40 and nxt <= 0x5F then
				i += 2
			else
				i += 1
			end
		elseif cp == 0x7F or (cp >= 0x80 and cp <= 0x9F) then
			i += 1
		elseif is_space_cp(cp) then
			if not last_space and #out < limit then
				table.insert(out, 32)
				last_space = true
			end
			i += 1
		elseif cp < 0x20 or is_format_cp(cp) then
			i += 1
		else
			if #out < limit then
				table.insert(out, cp)
				last_space = false
			end
			i += 1
		end
	end
	while #out > 0 and out[#out] == 32 do
		table.remove(out)
	end
	local parts: { string } = {}
	for _, cp in out do
		table.insert(parts, encode_codepoint(cp))
	end
	return table.concat(parts)
end

function worktree.clean_text(text: any, max_len: number?): string
	return worktree.safe_text(text, max_len)
end

function worktree.slugify(text: any, max_len: number?): string
	local s = string.lower(tostring(text or ""))
	s = string.gsub(s, "[^a-z0-9]+", "-")
	s = string.gsub(s, "^-+", "")
	local limit = max_len or 40
	if #s > limit then
		s = string.sub(s, 1, limit)
	end
	s = string.gsub(s, "-+$", "")
	return s
end

function worktree.repo_basename(repo: any): string
	local s = util.trim(tostring(repo or ""))
	local name = string.match(s, "^[^/]+/(.+)$") or s
	name = worktree.safe_text(name, 60)
	return if name ~= "" then name else "repo"
end

function worktree.fallback_display(repo: any): string
	return worktree.safe_text("New worktree (" .. worktree.repo_basename(repo) .. ")", 80)
end

function worktree.initial_display_name(note: any, repo: any): string
	local clean = worktree.clean_text(note, 80)
	if clean ~= "" then
		return clean
	end
	return worktree.fallback_display(repo)
end

function worktree.provisional_branch(note: any, short_id: any): string
	local id_slug = worktree.slugify(short_id, 32)
	if id_slug == "" then
		id_slug = "worktree"
	end
	local slug = worktree.slugify(note, 36)
	local candidate = "wt/" .. (if slug ~= "" then slug else id_slug)
	if util.branch_ok(candidate) then
		return candidate
	end
	return "wt/" .. id_slug
end

-- Strips a conventional-commit prefix (`feat(scope): `, `fix: `) and makes
-- the subject a readable display name.
function worktree.clean_commit_subject(subject: any): string
	local original = worktree.safe_text(subject, 200)
	if original == "" then
		return ""
	end
	local s = original
	local prefix = string.match(s, "^([A-Za-z][A-Za-z0-9_%-]*)")
	if prefix then
		local rest = string.sub(s, #prefix + 1)
		if string.sub(rest, 1, 1) == "(" then
			local close = string.find(rest, ")", 1, true)
			if close then
				rest = string.sub(rest, close + 1)
			end
		end
		if string.sub(rest, 1, 1) == "!" then
			rest = string.sub(rest, 2)
		end
		local after = string.match(rest, "^%s*:%s*(.*)$")
		if after then
			s = util.trim(after)
		end
	end
	if s == "" then
		s = original
	end
	local first = string.sub(s, 1, 1)
	if string.match(first, "^[a-z]$") then
		s = string.upper(first) .. string.sub(s, 2)
	end
	return worktree.safe_text(s, 72)
end

function worktree.parse_status_entries(stdout: any): { { status: string, path: string } }
	local entries: { { status: string, path: string } } = {}
	for line in string.gmatch(tostring(stdout or ""), "[^\r\n]+") do
		if #line >= 4 then
			local status = string.sub(line, 1, 2)
			local raw = util.trim(string.sub(line, 4))
			local artifact = string.match(raw, "%-> (.*)$") or raw
			if artifact ~= "" then
				table.insert(entries, { status = status, path = artifact })
			end
		end
	end
	return entries
end

local function dir_parts(path: string): { string }
	local dir = string.match(path, "^(.*)/[^/]+$") or ""
	local parts: { string } = {}
	for part in string.gmatch(dir, "[^/]+") do
		table.insert(parts, part)
	end
	return parts
end

local function common_dir(paths: { string }): string
	if #paths == 0 then
		return ""
	end
	local first = dir_parts(paths[1])
	if #first == 0 then
		return ""
	end
	local count = #first
	for i = 2, #paths do
		local parts = dir_parts(paths[i])
		count = math.min(count, #parts)
		local j = 1
		while j <= count and first[j] == parts[j] do
			j += 1
		end
		count = j - 1
		if count == 0 then
			return ""
		end
	end
	if count == 0 then
		return ""
	end
	local out: { string } = {}
	for i = 1, count do
		table.insert(out, first[i])
	end
	return table.concat(out, "/")
end

-- Summarizes uncommitted working-tree changes for the display name.
function worktree.summarize_changes(entries: any): string?
	if type(entries) ~= "table" or #entries == 0 then
		return nil
	end
	local paths: { string } = {}
	local first_status = ""
	for _, e in entries do
		local p = if type(e) == "table" then worktree.safe_text(tostring(e.path or ""), 300) else ""
		if p ~= "" then
			table.insert(paths, p)
			if first_status == "" and type(e) == "table" then
				first_status = tostring(e.status or "")
			end
		end
	end
	if #paths == 0 then
		return nil
	end
	local result: string
	if #paths == 1 then
		local name = util.basename(paths[1])
		if string.find(first_status, "?", 1, true) then
			result = "Add " .. name
		else
			result = "Edit " .. name
		end
	else
		local common = common_dir(paths)
		if common ~= "" then
			result = "Update " .. common .. "/ (" .. tostring(#paths) .. " files)"
		else
			local first = util.basename(paths[1])
			local second = util.basename(paths[2])
			if #paths == 2 then
				result = first .. ", " .. second
			else
				result = first .. ", " .. second .. " (+" .. tostring(#paths - 2) .. ")"
			end
		end
	end
	return worktree.safe_text(result, 120)
end

function worktree.parse_pr_state(state: any): string?
	if type(state) ~= "string" then
		return nil
	end
	local s = string.upper(util.trim(state))
	if s == "MERGED" or s == "CLOSED" or s == "OPEN" then
		return s
	end
	return nil
end

function worktree.active_pane_count(path: any, panes: any): (number, { string })
	local targets: { [string]: boolean } = {}
	if type(path) == "table" then
		for _, p in path do
			local c = worktree.canonical_path(p)
			if c ~= "" then
				targets[c] = true
			end
		end
	else
		local c = worktree.canonical_path(path)
		if c ~= "" then
			targets[c] = true
		end
	end
	local count = 0
	local titles: { string } = {}
	if type(panes) ~= "table" then
		return 0, titles
	end
	for _, pane in panes do
		if type(pane) == "table" then
			local raw = tostring(pane.cwd or "")
			if raw ~= "" then
				local c = worktree.canonical_path(raw)
				local hit = false
				for target in targets do
					if c == target or string.sub(c, 1, #target + 1) == target .. "/" then
						hit = true
						break
					end
				end
				if hit then
					count += 1
					table.insert(titles, worktree.safe_text(tostring(pane.title or pane.program or pane.pane or ""), 80))
				end
			end
		end
	end
	return count, titles
end

function worktree.parse_pr_url(url: any): number?
	local text = tostring(url or "")
	local n = tonumber(string.match(text, "/pull/(%d+)"))
	return n
end

function worktree.pr_display_name(number: any, title: any): string
	local n = tonumber(number)
	local clean = worktree.safe_text(title, 72)
	if not n then
		return clean
	end
	if clean == "" then
		return "#" .. tostring(n)
	end
	return worktree.safe_text("#" .. tostring(n) .. " " .. clean, 80)
end

-- Deterministic naming priority (when nameSource ~= "manual"):
-- 1. linked PR > 2. first non-merge commit ahead of base > 3. uncommitted
-- working tree > 4. starting note / fallback.
function worktree.compute_display_name(input: any): { displayName: string, nameSource: string }
	local o = input or {}
	local meta = o.meta
	if type(meta) == "table" and meta.nameSource == "manual" then
		return { displayName = worktree.safe_text(meta.displayName, 80), nameSource = "manual" }
	end
	local pr = o.pr
	if type(pr) == "table" and tonumber(pr.number) then
		return { displayName = worktree.pr_display_name(pr.number, pr.title), nameSource = "pr" }
	end
	local ahead = tonumber(o.ahead)
	local subject = util.trim(tostring(o.commit_subject or ""))
	if (ahead == nil or ahead > 0) and subject ~= "" then
		return { displayName = worktree.clean_commit_subject(subject), nameSource = "auto" }
	end
	local changes = o.changes
	if (ahead == nil or ahead == 0) and type(changes) == "table" and #changes > 0 then
		local summary = worktree.summarize_changes(changes)
		if summary then
			return { displayName = summary, nameSource = "auto" }
		end
	end
	local note = worktree.clean_text(o.starting_note, 80)
	if note ~= "" then
		return { displayName = note, nameSource = "auto" }
	end
	return { displayName = worktree.fallback_display(o.repo), nameSource = "auto" }
end

-- Branch auto-rename is only allowed for an unpushed provisional branch with
-- no linked PR, a valid and changed branch name, and no collision.
function worktree.branch_rename_allowed(meta: any, info: any): (boolean, string?)
	if type(meta) ~= "table" then
		return false, "missing metadata"
	end
	if meta.provisionalBranch ~= true then
		return false, "not provisional"
	end
	if meta.nameSource == "manual" then
		return false, "manual override"
	end
	local i = info or {}
	if type(i.upstream) == "string" and util.trim(i.upstream) ~= "" then
		return false, "has upstream"
	end
	if meta.prNumber ~= nil or i.prNumber ~= nil then
		return false, "linked PR"
	end
	local old_branch = tostring(i.oldBranch or "")
	local new_branch = tostring(i.newBranch or "")
	if old_branch == "" or not util.branch_ok(old_branch) then
		return false, "invalid old branch"
	end
	if new_branch == "" or not util.branch_ok(new_branch) then
		return false, "invalid new branch"
	end
	if new_branch == old_branch then
		return false, "unchanged"
	end
	if i.branchExists == true then
		return false, "collision"
	end
	return true, nil
end

function worktree.cleanup_preflight(dirty_count: any, unpushed_count: any): any
	local dirty = tonumber(dirty_count)
	local unpushed = tonumber(unpushed_count)
	local known = dirty ~= nil and unpushed ~= nil
		and dirty >= 0 and unpushed >= 0
		and dirty == math.floor(dirty) and unpushed == math.floor(unpushed)
	if not known then
		return {
			known = false,
			dirty = 0,
			unpushed = 0,
			needs_force = true,
			can_plain_delete = false,
			error = "could not determine local worktree state",
		}
	end
	local needs_force = dirty > 0 or unpushed > 0
	return {
		known = true,
		dirty = dirty,
		unpushed = unpushed,
		needs_force = needs_force,
		can_plain_delete = not needs_force,
	}
end

-- Decides whether the local branch may be deleted. `-D` requires explicit
-- force-branch consent whenever unpushed commits exist; unknown counts fail
-- closed and keep the branch.
function worktree.plan_branch_delete(delete_branch: any, force_branch: any, unpushed_count: any): any
	if delete_branch ~= true then
		return { delete = false, force = false }
	end
	local unpushed = tonumber(unpushed_count)
	if unpushed == nil or unpushed < 0 or unpushed ~= math.floor(unpushed) then
		return { delete = false, force = false, error = "unknown unpushed commit count" }
	end
	if unpushed > 0 then
		if force_branch ~= true then
			return {
				delete = false,
				force = false,
				kept = true,
				reason = "local branch kept: " .. tostring(unpushed) .. " unpushed commit(s) require explicit force branch consent",
			}
		end
		return { delete = true, force = true, unpushed = unpushed }
	end
	return { delete = true, force = false, unpushed = 0 }
end

-- Re-checks the requested force mode against freshly observed counts.
function worktree.preflight_force_decision(fresh: any, requested_force: any): any
	if type(fresh) ~= "table" then
		return { ok = false, error = "could not determine local worktree state" }
	end
	local pre = worktree.cleanup_preflight(fresh.dirty, fresh.unpushed)
	if not pre.known then
		return { ok = false, error = tostring(pre.error or "could not determine local worktree state") }
	end
	if pre.needs_force and requested_force ~= true then
		return { ok = false, error = "worktree has local changes or unpushed commits; Force delete is required" }
	end
	if not pre.needs_force and requested_force == true then
		return { ok = false, error = "worktree changed: Force delete is no longer needed; reload cleanup" }
	end
	return { ok = true, pre = pre, force = requested_force == true }
end

-- Re-validates a pending provisional branch rename against the freshest meta,
-- current branch/upstream and collision state immediately before `branch -m`.
function worktree.rename_still_allowed(latest: any, expected_branch: any, current_branch: any, current_upstream: any, new_branch: any, branch_exists: any): (boolean, string?)
	if type(latest) ~= "table" then
		return false, "missing metadata"
	end
	if type(expected_branch) ~= "string" or expected_branch == "" then
		return false, "missing expected branch"
	end
	if current_branch ~= expected_branch then
		return false, "branch changed"
	end
	return worktree.branch_rename_allowed(latest, {
		upstream = current_upstream,
		prNumber = latest.prNumber,
		oldBranch = current_branch,
		newBranch = new_branch,
		branchExists = branch_exists == true,
	})
end

function worktree.default_delete_branch(pr_state: any): boolean
	return string.upper(tostring(pr_state or "")) == "MERGED"
end

function worktree.dismiss_key(number: any, state: any): string
	return tostring(tonumber(number) or number or "") .. ":" .. string.upper(tostring(state or ""))
end

function worktree.cleanup_prompt(meta: any): any
	if type(meta) ~= "table" then
		return nil
	end
	local number = tonumber(meta.prNumber)
	local state = string.upper(tostring(meta.prState or ""))
	if not number or (state ~= "OPEN" and state ~= "MERGED" and state ~= "CLOSED") then
		return nil
	end
	local key = worktree.dismiss_key(number, state)
	if meta.cleanupDismissedKey == key then
		return nil
	end
	local verb = if state == "OPEN" then "is open" elseif state == "MERGED" then "merged" else "closed"
	return {
		number = number,
		state = state,
		key = key,
		label = "PR #" .. tostring(number) .. " " .. verb,
		message = "PR #" .. tostring(number) .. " " .. verb .. " — Clean up worktree" .. (if state == "OPEN" then "" else "?"),
		tone = if state == "OPEN" then "info" else "warning",
		highlight = state ~= "OPEN",
	}
end

-- Strict deletion invariant: the path must be an exact secondary worktree
-- listed by `git worktree list --porcelain`, not the main root, inside the
-- repository's `.worktrees/` directory, with no `..` traversal and an
-- absolute path. `real_target` allows the caller to supply a symlink-resolved
-- target while the raw path is still checked for traversal.
function worktree.deletion_guard(repo_root: any, target_path: any, entries: any, real_target: any?): (boolean, string?)
	local root = worktree.canonical_path(repo_root)
	local raw = tostring(target_path or "")
	if root == "" or string.sub(root, 1, 1) ~= "/" or string.find(root, "\n", 1, true) or string.find(root, "\r", 1, true) or string.find(root, "\0", 1, true) then
		return false, "missing repository root"
	end
	if raw == "" or string.find(raw, "\n", 1, true) or string.find(raw, "\r", 1, true) or string.find(raw, "\0", 1, true) then
		return false, "invalid worktree path"
	end
	if worktree.has_dotdot(raw) then
		return false, "path traversal refused"
	end
	if string.sub(raw, 1, 1) ~= "/" then
		return false, "worktree path must be absolute"
	end
	local target = worktree.canonical_path(real_target or raw)
	if target == "" or target == root then
		return false, "refusing to delete the main repository"
	end
	local worktrees_prefix = root .. "/.worktrees/"
	if string.sub(target, 1, #worktrees_prefix) ~= worktrees_prefix or #target <= #worktrees_prefix then
		return false, "worktree is outside the repository .worktrees directory"
	end
	if type(entries) ~= "table" then
		return false, "missing worktree list"
	end
	for _, e in entries do
		local listed = worktree.canonical_path(type(e) == "table" and e.path or "")
		if listed ~= "" and listed == target and listed ~= root then
			return true, nil
		end
	end
	return false, "path is not a registered secondary worktree"
end

function worktree.pr_from_items(items: any, repo: any, branch: any): any
	if type(items) ~= "table" or type(branch) ~= "string" or branch == "" then
		return nil
	end
	local want_repo = string.lower(tostring(repo or ""))
	local best: any = nil
	local best_key = ""
	for _, it in items do
		if type(it) == "table" and it.kind == "pr" and tostring(it.headRefName or "") == branch and string.lower(tostring(it.repo or "")) == want_repo then
			local updated = tostring(it.updatedAt or it.createdAt or "")
			local key = string.format("%s:%012d", updated, tonumber(it.number) or 0)
			if best == nil or key > best_key then
				best = it
				best_key = key
			end
		end
	end
	if not best then
		return nil
	end
	return {
		number = tonumber(best.number),
		title = tostring(best.title or ""),
		url = tostring(best.url or ""),
		state = worktree.parse_pr_state(best.state),
	}
end

-- ---------------------------------------------------------------------------
-- Metadata persistence (`worktreeMeta` in tern.kv, exact schema)
-- ---------------------------------------------------------------------------

local META_KEYS = {
	"repo", "repoRoot", "displayName", "nameSource", "provisionalBranch",
	"prNumber", "prUrl", "prState", "cleanupDismissedKey", "createdAt",
}

local function finite_number(v: any): number?
	if type(v) ~= "number" then
		return nil
	end
	if v ~= v or v == math.huge or v == -math.huge then
		return nil
	end
	return v
end

local function valid_meta_key(k: any): boolean
	if type(k) ~= "string" or k == "" or string.sub(k, 1, 1) ~= "/" then
		return false
	end
	if worktree.has_dotdot(k) or worktree.safe_text(k, 1000) ~= k then
		return false
	end
	return worktree.canonical_path(k) == k
end

local function valid_dismiss_key(k: any): boolean
	if type(k) ~= "string" then
		return false
	end
	local digits, st = string.match(k, "^(%d+):(%u+)$")
	if not digits or tonumber(digits) == nil then
		return false
	end
	return st == "OPEN" or st == "MERGED" or st == "CLOSED"
end

-- Strict, sanitizing metadata normalizer. Wrong types, unknown PR states or
-- malformed values fail closed (return nil) instead of coercing.
function worktree.normalize_meta(raw: any): any
	if type(raw) ~= "table" then
		return nil
	end
	local repo = raw.repo
	if type(repo) ~= "string" then
		return nil
	end
	repo = worktree.safe_text(repo, 200)
	if repo == "" then
		return nil
	end
	local repoRoot = raw.repoRoot
	if type(repoRoot) ~= "string" or repoRoot == "" then
		return nil
	end
	if not valid_meta_key(repoRoot) then
		return nil
	end
	local displayRaw = raw.displayName
	if displayRaw ~= nil and type(displayRaw) ~= "string" then
		return nil
	end
	local displayName = worktree.safe_text(displayRaw or "", 80)
	local nameSource = raw.nameSource
	if nameSource == nil then
		nameSource = "auto"
	end
	if type(nameSource) ~= "string" or (nameSource ~= "auto" and nameSource ~= "manual" and nameSource ~= "pr") then
		return nil
	end
	local provisional = raw.provisionalBranch
	if provisional == nil then
		provisional = false
	end
	if type(provisional) ~= "boolean" then
		return nil
	end
	local createdAt = raw.createdAt
	if createdAt == nil then
		createdAt = os.time()
	end
	local created = finite_number(createdAt)
	if created == nil then
		return nil
	end
	local meta: any = {
		repo = repo,
		repoRoot = repoRoot,
		displayName = displayName,
		nameSource = nameSource,
		provisionalBranch = provisional,
		createdAt = created,
	}
	if raw.prNumber ~= nil then
		local n = finite_number(raw.prNumber)
		if n == nil or n <= 0 or n ~= math.floor(n) then
			return nil
		end
		meta.prNumber = math.floor(n)
	end
	if raw.prUrl ~= nil then
		if type(raw.prUrl) ~= "string" or not util.external_url_ok(raw.prUrl) or worktree.safe_text(raw.prUrl, 500) ~= raw.prUrl then
			return nil
		end
		meta.prUrl = raw.prUrl
	end
	if raw.prState ~= nil then
		local ps = worktree.parse_pr_state(raw.prState)
		if ps == nil then
			return nil
		end
		meta.prState = ps
	end
	if raw.cleanupDismissedKey ~= nil then
		if not valid_dismiss_key(raw.cleanupDismissedKey) then
			return nil
		end
		meta.cleanupDismissedKey = raw.cleanupDismissedKey
	end
	return meta
end

function worktree.new_meta(opts: any): any
	local o = opts or {}
	local display = worktree.safe_text(if type(o.displayName) == "string" then o.displayName else "", 80)
	local meta: any = {
		repo = if type(o.repo) == "string" then worktree.safe_text(o.repo, 200) else "",
		repoRoot = o.repoRoot,
		displayName = display,
		nameSource = o.nameSource or "auto",
		provisionalBranch = o.provisionalBranch == true,
		createdAt = o.createdAt or os.time(),
	}
	if o.prNumber ~= nil then
		meta.prNumber = o.prNumber
	end
	if type(o.prUrl) == "string" and util.external_url_ok(o.prUrl) then
		meta.prUrl = o.prUrl
	end
	if o.prState ~= nil and worktree.parse_pr_state(o.prState) ~= nil then
		meta.prState = worktree.parse_pr_state(o.prState)
	end
	if valid_dismiss_key(o.cleanupDismissedKey) then
		meta.cleanupDismissedKey = o.cleanupDismissedKey
	end
	return worktree.normalize_meta(meta)
end

local function copy_meta(meta: any): any
	local out: any = {}
	if type(meta) ~= "table" then
		return out
	end
	for _, k in META_KEYS do
		if meta[k] ~= nil then
			out[k] = meta[k]
		end
	end
	return out
end

function worktree.read_meta_map(): { [string]: any }
	local ok, raw = pcall(function()
		return tern.kv.get("worktreeMeta")
	end)
	if not ok or type(raw) ~= "table" then
		return {}
	end
	local out: { [string]: any } = {}
	for k, v in raw do
		if valid_meta_key(k) and type(v) == "table" then
			local norm = worktree.normalize_meta(v)
			if norm then
				out[k] = norm
			end
		end
	end
	return out
end

function worktree.write_meta_map(map: any): boolean
	local ok = pcall(function()
		tern.kv.set("worktreeMeta", map)
	end)
	return ok
end

function worktree.get_meta(path: any): (any?, string)
	local key = worktree.canonical_path(path)
	if key == "" then
		return nil, ""
	end
	local map = worktree.read_meta_map()
	return map[key], key
end

function worktree.entries(): { { path: string, meta: any } }
	local map = worktree.read_meta_map()
	local list: { { path: string, meta: any } } = {}
	for path, meta in map do
		table.insert(list, { path = path, meta = meta })
	end
	table.sort(list, function(a, b)
		return a.path < b.path
	end)
	return list
end

function worktree.ensure_meta(path: any, defaults: any): (any, boolean)
	local key = worktree.canonical_path(path)
	if key == "" or not valid_meta_key(key) then
		return nil, false
	end
	local map = worktree.read_meta_map()
	if map[key] then
		return map[key], false
	end
	local d = defaults or {}
	local meta = worktree.new_meta({
		repo = d.repo,
		repoRoot = d.repoRoot,
		displayName = d.displayName,
		nameSource = d.nameSource or "auto",
		provisionalBranch = d.provisionalBranch == true,
		prNumber = d.prNumber,
		prUrl = d.prUrl,
		prState = d.prState,
		cleanupDismissedKey = d.cleanupDismissedKey,
		createdAt = d.createdAt,
	})
	if not meta then
		return nil, false
	end
	map[key] = meta
	worktree.write_meta_map(map)
	return meta, true
end

-- Atomic read-modify-write. `fn(old)` returns the replacement meta or nil
-- to keep the old one. The guard is checked right before the KV write.
function worktree.update_meta(path: any, guard: (() -> boolean)?, fn: (any) -> any): (any, string?)
	local key = worktree.canonical_path(path)
	if key == "" or not valid_meta_key(key) then
		return nil, "invalid path"
	end
	local map = worktree.read_meta_map()
	local old = map[key]
	if not old then
		return nil, "missing metadata"
	end
	local new = fn(copy_meta(old))
	if type(new) ~= "table" then
		return nil, "rejected"
	end
	if guard and not guard() then
		return nil, "stale"
	end
	local norm = worktree.normalize_meta(new)
	if not norm then
		return nil, "invalid metadata"
	end
	map[key] = norm
	worktree.write_meta_map(map)
	return map[key], nil
end

function worktree.remove_meta(path: any): boolean
	local key = worktree.canonical_path(path)
	if key == "" then
		return false
	end
	local map = worktree.read_meta_map()
	if map[key] == nil then
		return true
	end
	map[key] = nil
	return worktree.write_meta_map(map)
end

-- Applies a fetched GitHub PR to stored metadata (preserving manual names
-- and cleanup dismissal). Returns the updated meta or nil.
function worktree.apply_pr_sync(path: any, pr: any, guard: (() -> boolean)?): (any, string?)
	if type(pr) ~= "table" then
		return nil, "no PR"
	end
	local number = finite_number(pr.number)
	if number == nil or number <= 0 or number ~= math.floor(number) then
		return nil, "invalid PR number"
	end
	local key = worktree.canonical_path(path)
	if key == "" or not valid_meta_key(key) then
		return nil, "invalid path"
	end
	local map = worktree.read_meta_map()
	local old = map[key]
	if not old then
		return nil, "missing metadata"
	end
	local updated: any = copy_meta(old)
	updated.prNumber = math.floor(number)
	if pr.url ~= nil then
		if type(pr.url) ~= "string" or not util.external_url_ok(pr.url) then
			return nil, "invalid PR URL"
		end
		updated.prUrl = pr.url
	end
	if pr.state ~= nil then
		-- Unknown/malformed states clear spurious prompt state.
		updated.prState = worktree.parse_pr_state(pr.state)
	end
	if updated.nameSource ~= "manual" then
		if type(pr.title) == "string" and util.trim(pr.title) ~= "" then
			updated.displayName = worktree.pr_display_name(updated.prNumber, pr.title)
			updated.nameSource = "pr"
		elseif updated.displayName == "" then
			updated.displayName = "#" .. tostring(updated.prNumber)
			updated.nameSource = "pr"
		end
	end
	if guard and not guard() then
		return nil, "stale"
	end
	local norm = worktree.normalize_meta(updated)
	if not norm then
		return nil, "invalid metadata"
	end
	map[key] = norm
	worktree.write_meta_map(map)
	return norm, nil
end

function worktree.set_dismissed(path: any, number: any, state: any): (any, string?)
	return worktree.update_meta(path, nil, function(meta)
		meta.cleanupDismissedKey = worktree.dismiss_key(number, state)
		return meta
	end)
end

function worktree.set_manual_name(path: any, name: any): (any, string?)
	local cleaned = worktree.clean_text(name, 80)
	if cleaned == "" then
		return nil, "Name cannot be empty."
	end
	return worktree.update_meta(path, nil, function(meta)
		meta.displayName = cleaned
		meta.nameSource = "manual"
		return meta
	end)
end

-- ---------------------------------------------------------------------------
-- Async git/gh flows (host half; callbacks check `guard()` / alive)
-- ---------------------------------------------------------------------------

function worktree.choose_unique_branch(repo_root: string, preferred: string, fallback: string, guard: (() -> boolean)?, cb: (string?, string?) -> ())
	local function live(): boolean
		return not guard or guard()
	end
	local candidates: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(name: string)
		if name ~= "" and util.branch_ok(name) and not seen[name] then
			seen[name] = true
			table.insert(candidates, name)
		end
	end
	add(preferred)
	add(fallback)
	add(fallback .. "-2")
	add(fallback .. "-3")
	local index = 0
	local function next_candidate()
		if not live() then
			cb(nil, "stale")
			return
		end
		index += 1
		local branch = candidates[index]
		if not branch then
			cb(nil, "could not find an unused branch name")
			return
		end
		git.branch_exists(repo_root, branch, function(exists: boolean)
			if not live() then
				cb(nil, "stale")
				return
			end
			if not exists then
				cb(branch, nil)
			else
				next_candidate()
			end
		end)
	end
	next_candidate()
end

-- Inspects a worktree for cleanup. Every failure (git error, detached branch,
-- missing base when there is no upstream, count failure) fails closed.
function worktree.inspect_cleanup_state(path: string, guard: (() -> boolean)?, cb: (any, string?) -> ())
	local function live(): boolean
		return not guard or guard()
	end
	if not live() then
		cb(nil, "stale")
		return
	end
	if not path or path == "" or string.find(path, "[\r\n]") then
		cb(nil, "missing worktree path")
		return
	end
	git.status_entries(path, function(entries: any, status_err: string?)
		if not live() then
			cb(nil, "stale")
			return
		end
		if status_err then
			cb(nil, "could not inspect worktree status: " .. tostring(status_err))
			return
		end
		git.branch_and_upstream(path, function(branch: string, upstream: string?, branch_err: string?)
			if not live() then
				cb(nil, "stale")
				return
			end
			if branch_err then
				cb(nil, "could not inspect worktree branch: " .. tostring(branch_err))
				return
			end
			if not branch or branch == "" or not util.branch_ok(branch) then
				cb(nil, "worktree has no valid local branch (detached HEAD)")
				return
			end
			local function finish(unpushed: number?, base: string?)
				if not live() then
					cb(nil, "stale")
					return
				end
				if unpushed == nil then
					cb(nil, "could not determine unpushed commit count")
					return
				end
				cb({
					dirty = #entries,
					entries = entries,
					branch = branch,
					upstream = upstream,
					base = base,
					unpushed = unpushed,
				}, nil)
			end
			local function count_with(ref: string, base_label: string?)
				git.count_ahead(path, ref, function(count: number?, count_err: string?)
					if not live() then
						cb(nil, "stale")
						return
					end
					if count_err or count == nil then
						cb(nil, "could not count unpushed commits: " .. tostring(count_err or "unknown error"))
						return
					end
					finish(count, base_label)
				end)
			end
			if upstream and upstream ~= "" then
				count_with("@{u}", nil)
			else
				git.detect_base_ref(path, function(base: string?)
					if not live() then
						cb(nil, "stale")
						return
					end
					if not base or base == "" then
						cb(nil, "could not determine base branch for unpushed commits")
						return
					end
					count_with(base, base)
				end)
			end
		end)
	end)
end

-- Refreshes metadata for one worktree path: PR detection, content naming,
-- and (when eligible) provisional branch rename. Branch/upstream are always
-- re-read from git; caller snapshots are not trusted.
-- opts: { pr?, pr_items?, check_pr?, base_ref?, reset_auto?, guard?, rename_branch? }
function worktree.inspect_and_update(path: string, opts: any, cb: (any, string?, any?) -> ())
	local o = opts or {}
	local guard = o.guard
	local function live(): boolean
		return not guard or guard()
	end
	local done = false
	local function finish(meta: any, err: string?, info: any?)
		if done then
			return
		end
		done = true
		cb(meta, err, info)
	end
	if not live() then
		finish(nil, "stale")
		return
	end
	local key = worktree.canonical_path(path)
	local meta, _ = worktree.get_meta(key)
	if not meta then
		finish(nil, "worktree metadata not found")
		return
	end
	local work_path = key

	local function save_meta(new_meta: any, info: any)
		if not live() then
			finish(nil, "stale")
			return
		end
		local saved, serr = worktree.update_meta(work_path, guard, function(latest)
			local merged: any = copy_meta(new_meta)
			if latest.cleanupDismissedKey ~= nil then
				merged.cleanupDismissedKey = latest.cleanupDismissedKey
			end
			if latest.nameSource == "manual" and new_meta.nameSource ~= "manual" then
				merged.displayName = latest.displayName
				merged.nameSource = "manual"
			end
			if merged.prNumber == nil and latest.prNumber ~= nil then
				merged.prNumber = latest.prNumber
				merged.prUrl = latest.prUrl
				merged.prState = latest.prState
				if latest.nameSource == "pr" and merged.nameSource ~= "manual" then
					merged.displayName = latest.displayName
					merged.nameSource = "pr"
				end
			end
			if merged.repo == "" and latest.repo ~= "" then
				merged.repo = latest.repo
			end
			if merged.repoRoot == "" and latest.repoRoot ~= "" then
				merged.repoRoot = latest.repoRoot
			end
			return merged
		end)
		if not saved then
			finish(nil, if serr == "stale" then "stale" else (serr or "could not save metadata"))
			return
		end
		finish(saved, nil, info)
	end

	local function continue_with_branch(branch: string, upstream: string?)
		if not live() then
			finish(nil, "stale")
			return
		end
		local new_meta = copy_meta(meta)

		local function after_pr(found_pr: any)
			if not live() then
				finish(nil, "stale")
				return
			end
			if type(found_pr) == "table" and tonumber(found_pr.number) then
				new_meta.prNumber = tonumber(found_pr.number)
				if found_pr.url and found_pr.url ~= "" then
					new_meta.prUrl = tostring(found_pr.url)
				end
				if found_pr.state ~= nil then
					new_meta.prState = worktree.parse_pr_state(found_pr.state)
				end
				if new_meta.nameSource ~= "manual" then
					if type(found_pr.title) == "string" and util.trim(found_pr.title) ~= "" then
						new_meta.displayName = worktree.pr_display_name(new_meta.prNumber, found_pr.title)
						new_meta.nameSource = "pr"
					elseif new_meta.displayName == "" then
						new_meta.displayName = "#" .. tostring(new_meta.prNumber)
						new_meta.nameSource = "pr"
					end
				end
			end
			-- A linked PR freezes naming and branch renaming.
			if new_meta.prNumber ~= nil then
				save_meta(new_meta, { branch = branch, upstream = upstream, ahead = 0, renamed_branch = nil })
				return
			end
			if new_meta.nameSource == "manual" then
				save_meta(new_meta, { branch = branch, upstream = upstream, ahead = 0, renamed_branch = nil })
				return
			end

			local function after_base(base: string?)
				if not live() then
					finish(nil, "stale")
					return
				end
				local function after_ahead(ahead: number)
					if not live() then
						finish(nil, "stale")
						return
					end
					local function after_evidence(subject: string?, changes: any)
						if not live() then
							finish(nil, "stale")
							return
						end
						local computed = worktree.compute_display_name({
							meta = { displayName = new_meta.displayName, nameSource = new_meta.nameSource },
							pr = nil,
							commit_subject = subject,
							ahead = ahead,
							changes = changes,
							starting_note = if o.reset_auto then nil else new_meta.displayName,
							repo = new_meta.repo,
						})
						new_meta.displayName = computed.displayName
						new_meta.nameSource = computed.nameSource

						local function save_with(renamed_branch: string?)
							save_meta(new_meta, {
								branch = branch,
								upstream = upstream,
								ahead = ahead,
								base = base,
								changes = changes,
								renamed_branch = renamed_branch,
							})
						end

						if (subject == nil or subject == "") or ahead <= 0 or o.rename_branch == false then
							save_with(nil)
							return
						end

						local slug = worktree.slugify(worktree.clean_commit_subject(subject or ""), 36)
						if slug == "" then
							slug = worktree.slugify(util.basename(work_path), 36)
						end
						local candidate = if slug ~= "" then "wt/" .. slug else ""
						local allowed = worktree.branch_rename_allowed(new_meta, {
							upstream = upstream,
							prNumber = new_meta.prNumber,
							oldBranch = branch,
							newBranch = candidate,
							branchExists = false,
						})
						if not allowed then
							save_with(nil)
							return
						end

						local function try_rename(new_branch: string, is_fallback: boolean)
							local function refuse()
								save_with(nil)
							end
							local function revalidate_and_rename()
								-- Re-read branch/upstream and metadata immediately before branch -m.
								git.branch_and_upstream(work_path, function(current_branch: string, current_upstream: string?, current_err: string?)
									if not live() then
										finish(nil, "stale")
										return
									end
									if current_err then
										refuse()
										return
									end
									local latest, _ = worktree.get_meta(work_path)
									local recheck = worktree.rename_still_allowed(latest or new_meta, branch, current_branch, current_upstream, new_branch, false)
									if not recheck then
										refuse()
										return
									end
									git.branch_exists(work_path, new_branch, function(exists2: boolean)
										if not live() then
											finish(nil, "stale")
											return
										end
										if exists2 then
											refuse()
											return
										end
										local latest2, _ = worktree.get_meta(work_path)
										local recheck2 = worktree.rename_still_allowed(latest2 or latest or new_meta, branch, current_branch, current_upstream, new_branch, false)
										if not recheck2 then
											refuse()
											return
										end
										git.rename_branch(work_path, branch, new_branch, function(rename_err: string?)
											if not live() then
												finish(nil, "stale")
												return
											end
											if not rename_err then
												branch = new_branch
												new_meta.provisionalBranch = false
												save_with(new_branch)
											else
												save_with(nil)
											end
										end)
									end)
								end)
							end
							git.branch_exists(work_path, new_branch, function(exists: boolean)
								if not live() then
									finish(nil, "stale")
									return
								end
								if exists then
									if not is_fallback then
										local suffix = worktree.slugify(util.basename(work_path), 24)
										local alt = if suffix ~= "" and suffix ~= slug then "wt/" .. slug .. "-" .. suffix else ""
										local alt_ok = alt ~= "" and worktree.branch_rename_allowed(new_meta, {
											upstream = upstream,
											prNumber = new_meta.prNumber,
											oldBranch = branch,
											newBranch = alt,
											branchExists = false,
										})
										if alt_ok then
											try_rename(alt, true)
											return
										end
									end
									refuse()
									return
								end
								revalidate_and_rename()
							end)
						end
						try_rename(candidate, false)
					end

					if ahead > 0 and base and base ~= "" then
						git.first_commit_subject(work_path, base, function(subject: string?, _err: string?)
							after_evidence(subject, nil)
						end)
					else
						git.status_entries(work_path, function(entries: any, _err: string?)
							after_evidence(nil, entries)
						end)
					end
				end

				if base and base ~= "" then
					git.count_ahead(work_path, base, function(count: number?, err: string?)
						if not live() then
							finish(nil, "stale")
							return
						end
						if err or count == nil then
							finish(nil, "could not count commits ahead of base: " .. tostring(err or "unknown error"))
							return
						end
						after_ahead(count)
					end)
				else
					after_ahead(0)
				end
			end

			if o.base_ref and util.base_ref_ok(o.base_ref) and o.base_ref ~= "" then
				after_base(o.base_ref)
			else
				git.detect_base_ref(work_path, function(base: string?)
					after_base(base)
				end)
			end
		end

		if o.pr then
			after_pr(o.pr)
		elseif o.pr_items and branch ~= "" then
			local matched = worktree.pr_from_items(o.pr_items, new_meta.repo, branch)
			if matched then
				after_pr(matched)
			elseif o.check_pr and new_meta.repo ~= "" and util.repo_ok(new_meta.repo) then
				gh.pr_for_branch(new_meta.repo, branch, function(found: any)
					if not live() then
						finish(nil, "stale")
						return
					end
					after_pr(found)
				end)
			else
				after_pr(nil)
			end
		elseif o.check_pr and branch ~= "" and new_meta.repo ~= "" and util.repo_ok(new_meta.repo) then
			gh.pr_for_branch(new_meta.repo, branch, function(found: any)
				if not live() then
					finish(nil, "stale")
					return
				end
				after_pr(found)
			end)
		else
			after_pr(nil)
		end
	end

	-- Always read the fresh branch/upstream; never trust caller snapshots.
	git.branch_and_upstream(work_path, function(branch: string, upstream: string?, err: string?)
		if not live() then
			finish(nil, "stale")
			return
		end
		if err then
			finish(nil, err)
			return
		end
		continue_with_branch(branch or "", upstream)
	end)
end

local function runtime_panes(): any
	local ok, panes = pcall(function()
		return tern.pane.list()
	end)
	if ok and type(panes) == "table" then
		return panes
	end
	return nil
end

-- Runs the guarded cleanup. Immediately before removal it re-runs the
-- porcelain guard with realpaths, fresh dirty/unpushed/branch/live-pane
-- checks, re-validates the force mode, resolves the branch from the fresh
-- porcelain entry, deletes the branch only under a separate force-branch
-- consent plan, and removes KV metadata only after success.
function worktree.delete_worktree(path: string, opts: any, cb: (string?, any?) -> ())
	local o = opts or {}
	local guard = o.guard
	local function live(): boolean
		return not guard or guard()
	end
	local key = worktree.canonical_path(path)
	local meta = if type(o.meta) == "table" then o.meta else nil
	if not meta then
		local fetched
		fetched, _ = worktree.get_meta(key)
		meta = fetched
	end
	local repo_root = tostring(o.repoRoot or (meta and meta.repoRoot) or "")
	if key == "" or repo_root == "" or worktree.has_dotdot(key) or string.sub(key, 1, 1) ~= "/" then
		cb("missing worktree or repository information", nil)
		return
	end
	if not live() then
		cb("stale", nil)
		return
	end
	git.list_worktrees(repo_root, function(entries: any, list_err: string?)
		if not live() then
			cb("stale", nil)
			return
		end
		if list_err then
			cb("could not verify worktree list: " .. tostring(list_err), nil)
			return
		end
		git.toplevel(repo_root, function(real_root: string?, root_err: string?)
			if not live() then
				cb("stale", nil)
				return
			end
			if root_err or not real_root then
				cb("could not resolve repository root: " .. tostring(root_err or "unknown error"), nil)
				return
			end
			git.toplevel(key, function(real_target: string?, target_err: string?)
				if not live() then
					cb("stale", nil)
					return
				end
				if target_err or not real_target then
					cb("could not resolve worktree path: " .. tostring(target_err or "unknown error"), nil)
					return
				end
				local ok, reason = worktree.deletion_guard(real_root, key, entries, real_target)
				if not ok then
					cb(tostring(reason or "worktree deletion refused"), nil)
					return
				end
				local target_canon = worktree.canonical_path(real_target)
				local listed_branch = nil
				for _, e in entries do
					if type(e) == "table" and worktree.canonical_path(e.path or "") == target_canon then
						listed_branch = tostring(e.branch or "")
						break
					end
				end
				if listed_branch == nil or listed_branch == "" then
					cb("worktree is not attached to a local branch", nil)
					return
				end
				if not live() then
					cb("stale", nil)
					return
				end
				worktree.inspect_cleanup_state(real_target, guard, function(fresh: any, fresh_err: string?)
					if not live() then
						cb("stale", nil)
						return
					end
					if fresh_err or not fresh then
						cb(tostring(fresh_err or "could not inspect worktree"), nil)
						return
					end
					if fresh.branch ~= listed_branch or not util.branch_ok(listed_branch) then
						cb("worktree branch changed; reload cleanup and retry", nil)
						return
					end
					local panes = nil
					if type(o.get_panes) == "function" then
						local ok_panes, result = pcall(o.get_panes)
						if ok_panes then
							panes = result
						end
					else
						panes = runtime_panes()
					end
					if type(panes) ~= "table" then
						cb("could not check live panes", nil)
						return
					end
					local active_count = worktree.active_pane_count({ key, real_target }, panes)
					if active_count > 0 then
						cb("refusing to delete worktree: " .. tostring(active_count) .. " live pane(s) use it; close them first", nil)
						return
					end
					local decision = worktree.preflight_force_decision(fresh, o.force == true)
					if not decision.ok then
						cb(tostring(decision.error or "worktree state changed"), nil)
						return
					end
					local force = decision.force == true
					local plan = worktree.plan_branch_delete(o.deleteBranch == true, o.forceBranch == true, fresh.unpushed)
					if plan.error then
						cb(tostring(plan.error), nil)
						return
					end
					local branch = listed_branch
					if not live() then
						cb("stale", nil)
						return
					end
					git.remove_worktree_raw(real_root, real_target, force, function(remove_err: string?)
						if not live() then
							if remove_err == nil then
								worktree.remove_meta(key)
							end
							cb("stale", nil)
							return
						end
						if remove_err then
							cb(remove_err, nil)
							return
						end
						git.prune_worktrees(real_root, function(_prune_err: string?)
							if not live() then
								worktree.remove_meta(key)
								cb("stale", nil)
								return
							end
							local function finish_cleanup(branch_warning: string?)
								worktree.remove_meta(key)
								if not live() then
									cb("stale", nil)
									return
								end
								cb(nil, { branch_warning = branch_warning })
							end
							if plan.delete and branch ~= "" then
								if not util.branch_ok(branch) then
									finish_cleanup("invalid branch name; branch not deleted")
									return
								end
								git.delete_branch_raw(real_root, branch, plan.force == true, function(branch_err: string?)
									if not live() then
										worktree.remove_meta(key)
										cb("stale", nil)
										return
									end
									finish_cleanup(branch_err)
								end)
							else
								finish_cleanup(plan.reason)
							end
						end)
					end)
				end)
			end)
		end)
	end)
end

return worktree
