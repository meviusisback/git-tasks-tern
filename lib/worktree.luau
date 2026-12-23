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

function worktree.clean_text(text: any, max_len: number?): string
	local s = tostring(text or "")
	s = string.gsub(s, "[%c%s]+", " ")
	s = util.trim(s)
	local limit = max_len or 80
	if #s > limit then
		s = util.trim(string.sub(s, 1, limit))
	end
	return s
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
	name = util.trim(name)
	return if name ~= "" then name else "repo"
end

function worktree.fallback_display(repo: any): string
	return "New worktree (" .. worktree.repo_basename(repo) .. ")"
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
	local original = util.trim(string.gsub(tostring(subject or ""), "%s+", " "))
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
	if #s > 72 then
		s = util.trim(string.sub(s, 1, 72))
	end
	return s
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
		local p = if type(e) == "table" then tostring(e.path or "") else ""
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
	if #paths == 1 then
		local name = util.basename(paths[1])
		if string.find(first_status, "?", 1, true) then
			return "Add " .. name
		end
		return "Edit " .. name
	end
	local common = common_dir(paths)
	if common ~= "" then
		return "Update " .. common .. "/ (" .. tostring(#paths) .. " files)"
	end
	local first = util.basename(paths[1])
	local second = util.basename(paths[2])
	if #paths == 2 then
		return first .. ", " .. second
	end
	return first .. ", " .. second .. " (+" .. tostring(#paths - 2) .. ")"
end

function worktree.parse_pr_state(state: any): string
	local s = string.upper(util.trim(tostring(state or "")))
	if s == "MERGED" or s == "CLOSED" or s == "OPEN" then
		return s
	end
	if s == "MERGED" then
		return "MERGED"
	end
	return "OPEN"
end

function worktree.parse_pr_url(url: any): number?
	local text = tostring(url or "")
	local n = tonumber(string.match(text, "/pull/(%d+)"))
	return n
end

function worktree.pr_display_name(number: any, title: any): string
	local n = tonumber(number)
	local clean = worktree.clean_text(title, 72)
	if not n then
		return clean
	end
	if clean == "" then
		return "#" .. tostring(n)
	end
	return "#" .. tostring(n) .. " " .. clean
end

-- Deterministic naming priority (when nameSource ~= "manual"):
-- 1. linked PR > 2. first non-merge commit ahead of base > 3. uncommitted
-- working tree > 4. starting note / fallback.
function worktree.compute_display_name(input: any): { displayName: string, nameSource: string }
	local o = input or {}
	local meta = o.meta
	if type(meta) == "table" and meta.nameSource == "manual" then
		return { displayName = tostring(meta.displayName or ""), nameSource = "manual" }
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

function worktree.cleanup_preflight(dirty_count: number?, unpushed_count: number?): any
	local dirty = math.max(0, tonumber(dirty_count) or 0)
	local unpushed = math.max(0, tonumber(unpushed_count) or 0)
	local needs_force = dirty > 0 or unpushed > 0
	return {
		dirty = dirty,
		unpushed = unpushed,
		needs_force = needs_force,
		can_plain_delete = not needs_force,
	}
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
-- listed by `git worktree list --porcelain`, not the main root, with no
-- `..` traversal and an absolute path.
function worktree.deletion_guard(repo_root: any, target_path: any, entries: any): (boolean, string?)
	local root = worktree.canonical_path(repo_root)
	local raw = tostring(target_path or "")
	if root == "" or string.find(root, "\n", 1, true) or string.find(root, "\r", 1, true) then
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
	local target = worktree.canonical_path(raw)
	if target == "" or target == root then
		return false, "refusing to delete the main repository"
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

function worktree.normalize_meta(raw: any): any
	if type(raw) ~= "table" then
		return nil
	end
	local meta: any = {}
	for _, k in META_KEYS do
		if raw[k] ~= nil then
			meta[k] = raw[k]
		end
	end
	meta.repo = tostring(meta.repo or "")
	meta.repoRoot = tostring(meta.repoRoot or "")
	meta.displayName = tostring(meta.displayName or "")
	meta.nameSource = tostring(meta.nameSource or "auto")
	if meta.nameSource ~= "manual" and meta.nameSource ~= "pr" then
		meta.nameSource = "auto"
	end
	meta.provisionalBranch = meta.provisionalBranch == true
	if meta.prNumber ~= nil then
		local n = tonumber(meta.prNumber)
		meta.prNumber = if n and n > 0 then math.floor(n) else nil
	end
	if meta.prUrl ~= nil then
		meta.prUrl = tostring(meta.prUrl)
	end
	if meta.prState ~= nil then
		meta.prState = worktree.parse_pr_state(meta.prState)
	end
	if meta.cleanupDismissedKey ~= nil then
		meta.cleanupDismissedKey = tostring(meta.cleanupDismissedKey)
	end
	meta.createdAt = tonumber(meta.createdAt) or os.time()
	return meta
end

function worktree.new_meta(opts: any): any
	local o = opts or {}
	local meta: any = {
		repo = tostring(o.repo or ""),
		repoRoot = tostring(o.repoRoot or ""),
		displayName = tostring(o.displayName or ""),
		nameSource = tostring(o.nameSource or "auto"),
		provisionalBranch = o.provisionalBranch == true,
		createdAt = tonumber(o.createdAt) or os.time(),
	}
	if o.prNumber ~= nil then
		meta.prNumber = tonumber(o.prNumber)
	end
	if o.prUrl ~= nil then
		meta.prUrl = tostring(o.prUrl)
	end
	if o.prState ~= nil then
		meta.prState = worktree.parse_pr_state(o.prState)
	end
	if o.cleanupDismissedKey ~= nil then
		meta.cleanupDismissedKey = tostring(o.cleanupDismissedKey)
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
		if type(k) == "string" and type(v) == "table" then
			local key = worktree.canonical_path(k)
			local norm = worktree.normalize_meta(v)
			if key ~= "" and norm then
				out[key] = norm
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
	if key == "" then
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
	map[key] = meta
	worktree.write_meta_map(map)
	return meta, true
end

-- Atomic read-modify-write. `fn(old)` returns the replacement meta or nil
-- to keep the old one. The guard is checked right before the KV write.
function worktree.update_meta(path: any, guard: (() -> boolean)?, fn: (any) -> any): (any, string?)
	local key = worktree.canonical_path(path)
	if key == "" then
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
	map[key] = worktree.normalize_meta(new)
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
	if type(pr) ~= "table" or tonumber(pr.number) == nil then
		return nil, "no PR"
	end
	local key = worktree.canonical_path(path)
	if key == "" then
		return nil, "invalid path"
	end
	local map = worktree.read_meta_map()
	local old = map[key]
	if not old then
		old = worktree.new_meta({
			repo = "",
			repoRoot = "",
			displayName = "",
			nameSource = "auto",
			provisionalBranch = false,
		})
	end
	local updated: any = copy_meta(old)
	updated.prNumber = tonumber(pr.number)
	if pr.url and pr.url ~= "" then
		updated.prUrl = tostring(pr.url)
	end
	updated.prState = worktree.parse_pr_state(pr.state or updated.prState or "OPEN")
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
	map[key] = worktree.normalize_meta(updated)
	worktree.write_meta_map(map)
	return map[key], nil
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

-- Refreshes metadata for one worktree path: PR detection, content naming,
-- and (when eligible) provisional branch rename.
-- opts: { pr?, pr_items?, check_pr?, branch?, base_ref?, reset_auto?, guard?, rename_branch? }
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
		local pr = o.pr
		local need_after_pr = true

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
				new_meta.prState = worktree.parse_pr_state(found_pr.state or new_meta.prState or "OPEN")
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
			if o.rename_branch == false and o.check_content == false then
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
									save_with(nil)
									return
								end
								-- Re-check against the freshest stored metadata right before renaming.
								local latest, _ = worktree.get_meta(work_path)
								local recheck = worktree.branch_rename_allowed(latest or new_meta, {
									upstream = upstream,
									prNumber = new_meta.prNumber,
									oldBranch = branch,
									newBranch = new_branch,
									branchExists = false,
								})
								if not recheck or (latest and latest.nameSource == "manual") then
									save_with(nil)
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
					git.count_ahead(work_path, base, function(count: number, _err: string?)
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

		if pr then
			after_pr(pr)
		elseif not pr and o.pr_items and branch ~= "" then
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
		_ = need_after_pr
	end

	if o.branch then
		continue_with_branch(o.branch, o.upstream)
	else
		git.branch_and_upstream(work_path, function(branch: string, upstream: string?, err: string?)
			if not live() then
				finish(nil, "stale")
				return
			end
			if err and branch == "" then
				finish(nil, err)
				return
			end
			continue_with_branch(branch, upstream)
		end)
	end
end

-- Runs the guarded cleanup: verifies the exact secondary worktree from
-- `git worktree list --porcelain`, removes it (force only when requested),
-- prunes, optionally deletes the local branch, and removes KV metadata only
-- after the worktree removal succeeded.
function worktree.delete_worktree(path: string, opts: any, cb: (string?, any?) -> ())
	local o = opts or {}
	local guard = o.guard
	local function live(): boolean
		return not guard or guard()
	end
	local key = worktree.canonical_path(path)
	local meta, _ = worktree.get_meta(key)
	local repo_root = tostring(o.repoRoot or (meta and meta.repoRoot) or "")
	if key == "" or repo_root == "" then
		cb("missing worktree or repository information", nil)
		return
	end
	if not live() then
		cb("stale", nil)
		return
	end
	local force = o.force == true
	git.list_worktrees(repo_root, function(entries: any, list_err: string?)
		if not live() then
			cb("stale", nil)
			return
		end
		if list_err then
			cb("could not verify worktree list: " .. tostring(list_err), nil)
			return
		end
		local ok, reason = worktree.deletion_guard(repo_root, key, entries)
		if not ok then
			cb(tostring(reason or "worktree deletion refused"), nil)
			return
		end
		if not live() then
			cb("stale", nil)
			return
		end
		git.remove_worktree_raw(repo_root, key, force, function(remove_err: string?)
			if not live() then
				-- The removal already ran; still clean metadata after success.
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
			git.prune_worktrees(repo_root, function(_prune_err: string?)
				local branch = tostring(o.branch or "")
				local delete_branch = o.deleteBranch == true
				local function finish_cleanup(branch_warning: string?)
					worktree.remove_meta(key)
					cb(nil, { branch_warning = branch_warning })
				end
				if delete_branch and branch ~= "" then
					if not util.branch_ok(branch) then
						finish_cleanup("invalid branch name; branch not deleted")
						return
					end
					git.delete_branch_raw(repo_root, branch, force, function(branch_err: string?)
						finish_cleanup(branch_err)
					end)
				else
					finish_cleanup(nil)
				end
			end)
		end)
	end)
end

return worktree
