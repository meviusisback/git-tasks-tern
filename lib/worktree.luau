-- Worktree lifecycle helpers: deterministic naming, metadata persistence,
-- safe provisional branch renaming, PR lifecycle prompts and guarded cleanup.
-- Pure decision functions are at the top and are exercised by tests.

local util = require("./util")
local git = require("./git")
local gh = require("./gh")
local providers = require("./providers")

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

-- Validates and normalizes a pane/tab cwd for sidebar thread classification.
function worktree.clean_cwd(raw: any): string
	if type(raw) ~= "string" or raw == "" or #raw > 4096 then
		return ""
	end
	if string.find(raw, "[%z\1-\31\127]") or worktree.has_dotdot(raw) then
		return ""
	end
	return worktree.canonical_path(raw)
end

-- Focus-stable checkout for a sidebar thread tab. cx.session:tabs() describes
-- each tab by its focused pane, so tab.cwd flips when focus moves onto another
-- pane — including a plugin block (the Git Tasks block's cwd is the plugin's
-- own directory). Prefer the tab's agent pane, then terminal pane, so focus
-- changes cannot reclassify the thread into another project group; plugin and
-- other block panes never vote. tab.cwd and any pane cwd are the last resort
-- for tabs with no agent/terminal pane.
function worktree.thread_tab_cwd(tab: any, panes: any): string
	if type(tab) ~= "table" then
		return ""
	end
	local best_cwd = ""
	local best_rank = 0
	local best_focused = false
	local best_pane = math.huge
	local any_cwd = ""
	if type(panes) == "table" then
		for _, pane in panes do
			if type(pane) == "table" and pane.tab == tab.id then
				local cwd = worktree.clean_cwd(pane.cwd)
				if cwd ~= "" then
					if any_cwd == "" then
						any_cwd = cwd
					end
					local rank = if pane.kind == "agent" then 2 elseif pane.kind == "terminal" then 1 else 0
					if rank > 0 then
						local focused = pane.pane == tab.pane
						local pane_id = tonumber(pane.pane) or math.huge
						local better = rank > best_rank
							or (rank == best_rank and (
								(focused and not best_focused)
								or (focused == best_focused and pane_id < best_pane)
							))
						if better then
							best_cwd = cwd
							best_rank = rank
							best_focused = focused
							best_pane = pane_id
						end
					end
				end
			end
		end
	end
	if best_cwd ~= "" then
		return best_cwd
	end
	local direct = worktree.clean_cwd(tab.cwd)
	if direct ~= "" then
		return direct
	end
	return any_cwd
end

function worktree.safe_text(text: any, max_len: number?): string
	return util.safe_text(text, max_len)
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

-- Grouping-only metadata for a tab that resolved to a repository through a
-- worktree entry's repoRoot (e.g. the repository's main checkout). It carries
-- only the repo label: settled state, PR details and the name belong to the
-- worktree's own thread and must never leak onto another thread that merely
-- shares the repository.
function worktree.repo_group_meta(meta: any): any
	local repo = if type(meta) == "table" and type(meta.repo) == "string" then meta.repo else ""
	return { repo = worktree.safe_text(repo, 80) }
end

-- True when displayName is only the generic "New worktree (repo)" fallback
-- placeholder with no PR, commit or starting note behind it. A live pane
-- title (the agent/session title) says more than that placeholder, so callers
-- showing thread labels let the pane title win instead of pinning it.
function worktree.is_placeholder_name(meta: any): boolean
	if type(meta) ~= "table" then
		return false
	end
	if meta.nameSource == "manual" or meta.nameSource == "pr" then
		return false
	end
	if meta.nameSource == "summary" then
		return true
	end
	local name = worktree.safe_text(meta.displayName, 80)
	if name == "" then
		return true
	end
	if util.is_file_summary_name(name) then
		return true
	end
	return name == worktree.fallback_display(meta.repo)
end

-- Shape check for changed-files names (see util.is_file_summary_name).
function worktree.is_file_summary_name(name: any): boolean
	return util.is_file_summary_name(name)
end

-- Case-insensitive comparison key for a pane/thread title: skips a leading
-- run of non-alphanumeric characters (status icon glyphs, '#', ...).
function worktree.pane_title_key(raw: any): string
	local s = tostring(raw or "")
	local i = 1
	while i <= #s do
		local b = string.byte(s, i)
		if (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) then
			break
		end
		i += 1
	end
	return string.lower(string.sub(s, i)) .. ""
end

-- OMP stores sessions under ~/.omp/agent/sessions/<slug>, where the slug is
-- the cwd relative to $HOME with path separators turned into dashes.
function worktree.omp_session_slug(path: any, home: any): string
	local p = worktree.canonical_path(path)
	local h = worktree.canonical_path(home)
	if h ~= "" and (p == h or string.sub(p, 1, #h + 1) == h .. "/") then
		p = string.sub(p, #h + 2)
	end
	p = string.gsub(p, "^/+", "")
	return "-" .. string.gsub(p, "[/\\]+", "-")
end

-- Every historical path of a worktree (canonical current path plus former
-- renamed paths from the alias map) that may hold its OMP session folder.
function worktree.omp_session_paths(path: any, aliases: any): { string }
	local target = worktree.resolve_alias_path(worktree.canonical_path(path), aliases)
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(p: any)
		local k = worktree.canonical_path(p)
		if k ~= "" and not seen[k] then
			seen[k] = true
			table.insert(out, k)
		end
	end
	add(target)
	add(path)
	if type(aliases) == "table" then
		for old in aliases do
			if worktree.resolve_alias_path(old, aliases) == target then
				add(old)
			end
		end
	end
	return out
end

-- Parses the tab-separated (file, title, cwd) lines produced by the OMP
-- session header scan.
function worktree.omp_session_records_parse(text: any): { any }
	local out: { any } = {}
	for line in string.gmatch(tostring(text or ""), "[^\r\n]+") do
		local file, title, cwd = string.match(line, "^([^\t]*)\t([^\t]*)\t(.*)$")
		if file and file ~= "" then
			table.insert(out, { file = file, title = title or "", cwd = cwd or "" })
		end
	end
	return out
end

-- Picks the session file for a worktree: prefer a same-cwd match whose
-- title matches (several threads can share a checkout), then the newest
-- same-cwd session, then a title match anywhere in the scanned dirs.
-- Filenames start with an ISO timestamp, so string order is recency order.
function worktree.omp_pick_session(records: any, path: any, aliases: any, wanted_title: any): string?
	if type(records) ~= "table" then
		return nil
	end
	local target = worktree.resolve_alias_path(worktree.canonical_path(path), aliases)
	local want = worktree.pane_title_key(wanted_title)
	local best_cwd: string? = nil
	local best_cwd_title: string? = nil
	local best_title: string? = nil
	for _, rec in records do
		if type(rec) == "table" then
			local file = tostring(rec.file or "")
			if file ~= "" then
				local cwd = worktree.canonical_path(rec.cwd)
				local cwd_match = cwd ~= "" and worktree.resolve_alias_path(cwd, aliases) == target
				local title_match = want ~= "" and rec.title ~= nil and worktree.pane_title_key(rec.title) == want
				if cwd_match then
					if best_cwd == nil or file > best_cwd then
						best_cwd = file
					end
					if title_match and (best_cwd_title == nil or file > best_cwd_title) then
						best_cwd_title = file
					end
				end
				if title_match and (best_title == nil or file > best_title) then
					best_title = file
				end
			end
		end
	end
	return best_cwd_title or best_cwd or best_title
end

-- Pane titles start with a status/icon glyph (e.g. "󰌹 LINK: ..."): drop a
-- leading run of non-ASCII bytes and spaces so the worktree name and folder
-- slug carry the readable text. Titles with no ASCII word left stay whole.
function worktree.clean_pane_title(raw: any, max_len: number?): string
	local full = util.trim(worktree.safe_text(raw, max_len or 80))
	if full == "" then
		return ""
	end
	local i = 1
	local n = #full
	while i <= n and string.byte(full, i) >= 128 do
		i += 1
	end
	local stripped = util.trim(string.sub(full, i))
	if i > 1 and stripped ~= "" and string.find(stripped, "[%w]") then
		return worktree.safe_text(stripped, max_len or 80)
	end
	return worktree.safe_text(full, max_len or 80)
end

-- Folder slug derived from a pane title ("LINK: Add GitHub repo link" ->
-- "link-add-github-repo-link"); empty when the title has no ASCII word.
function worktree.folder_slug(title: any, max_len: number?): string
	return worktree.slugify(worktree.clean_pane_title(title, max_len or 80), max_len or 40)
end

local GENERIC_AGENT_SLUGS: { [string]: boolean } = {}
for _, provider in providers.LIST do
	if provider.id ~= providers.DEFAULT_ID then
		for _, candidate in { provider.id, provider.base, provider.command } do
			local slug = worktree.folder_slug(candidate, 40)
			if slug ~= "" then
				GENERIC_AGENT_SLUGS[slug] = true
			end
		end
	end
end

-- True when a pane title is only a bare agent provider/wrapper command name
-- (e.g. "omp-sandboxed", "omp", "omp-2", "omp-sandboxed-3",
-- "codex --sandbox workspace-write") rather than a task-specific thread title.
function worktree.is_generic_agent_title(raw: any): boolean
	local slug = worktree.folder_slug(raw, 40)
	if slug == "" then
		return false
	end
	if GENERIC_AGENT_SLUGS[slug] == true then
		return true
	end
	local base = string.match(slug, "^(.-)%-%d+$")
	return base ~= nil and GENERIC_AGENT_SLUGS[base] == true
end

local GENERIC_SHELL_SLUGS: { [string]: boolean } = {
	sh = true,
	bash = true,
	zsh = true,
	fish = true,
	dash = true,
	ash = true,
	nu = true,
	nushell = true,
	pwsh = true,
	powershell = true,
	terminal = true,
	shell = true,
}

-- True when a terminal pane title is only a shell name, a generic agent
-- command, a bare 8-char hex worktree ID (e.g. "d74c0bc7"), or the basename
-- of one of the checkout's current/historical paths.
function worktree.is_generic_terminal_title(raw: any, paths: { string }?): boolean
	local cleaned = worktree.clean_pane_title(raw, 80)
	if cleaned == "" or string.find(cleaned, "[%w]") == nil then
		return true
	end
	if worktree.is_generic_agent_title(cleaned) then
		return true
	end
	local slug = worktree.folder_slug(cleaned, 40)
	if slug == "" or GENERIC_SHELL_SLUGS[slug] == true then
		return true
	end
	local low = string.lower(util.trim(cleaned))
	if string.match(low, "^[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]$") ~= nil then
		return true
	end
	if type(paths) == "table" then
		for _, p in paths do
			if type(p) == "string" and p ~= "" then
				local base = util.basename(worktree.canonical_path(p))
				if base ~= "" and (string.lower(base) == low or worktree.folder_slug(base, 40) == slug) then
					return true
				end
			end
		end
	end
	return false
end

local function folder_name_ok(name: any): boolean
	if type(name) ~= "string" or name == "" or name == "." or name == ".." then
		return false
	end
	if not string.match(name, "^[a-z0-9][a-z0-9-]*$") then
		return false
	end
	if string.find(name, "%-%-", 1, false) then
		return false
	end
	return #name <= 48
end

-- Auto folder rename guard: follows the thread title while the worktree is
-- active, auto-named, not linked to a PR and not pushed (no upstream).
function worktree.folder_rename_allowed(meta: any, info: any): (boolean, string?)
	if type(meta) ~= "table" then
		return false, "missing metadata"
	end
	if meta.settledAt ~= nil then
		return false, "settled"
	end
	if meta.nameSource == "manual" or meta.nameSource == "pr" then
		return false, "fixed name"
	end
	if meta.prNumber ~= nil or meta.prState ~= nil then
		return false, "linked PR"
	end
	if meta.autoFolder ~= true then
		return false, "not auto-managed"
	end
	local i = info or {}
	local upstream = util.trim(tostring(i.upstream or ""))
	if upstream ~= "" then
		return false, "has upstream"
	end
	local old_name = tostring(i.oldName or "")
	if not folder_name_ok(old_name) and not string.match(old_name, "^[A-Za-z0-9][A-Za-z0-9_-]*$") then
		return false, "invalid current folder"
	end
	local new_name = tostring(i.newName or "")
	if not folder_name_ok(new_name) then
		return false, "invalid folder name"
	end
	if worktree.is_generic_agent_title(new_name) then
		return false, "generic agent title"
	end
	if new_name == old_name then
		return false, "unchanged"
	end
	if i.fileExists == true then
		return false, "folder exists"
	end
	return true, nil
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

local function default_process_run(argv: { string }, cb: (any) -> ())
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = 15000 }, function(result: any)
			cb(result)
		end)
	end)
	if not ok then
		cb({ spawn_error = tostring(err), stdout = "", stderr = "", status = -1, timed_out = false })
	end
end

-- Resolves every path to a physical (symlink-free) existing directory path.
-- Fails closed when any path is invalid, missing, or not a directory.
function worktree.resolve_physical_paths(paths: { string }, guard: (() -> boolean)?, cb: (any, string?) -> (), run_override: any?, allow_missing: boolean?)
	local function live(): boolean
		return not guard or guard()
	end
	if not live() then
		cb(nil, "stale")
		return
	end
	if type(paths) ~= "table" then
		cb(nil, "invalid paths")
		return
	end
	if #paths == 0 then
		cb({}, nil)
		return
	end
	for _, p in paths do
		if type(p) ~= "string" or p == "" or string.sub(p, 1, 1) ~= "/" or string.find(p, "[%z\r\n]") then
			cb(nil, "invalid path to resolve")
			return
		end
	end
	local script = [[
i=0
for p in "$@"; do
  i=$((i+1))
  if [ -d "$p" ] && cd -- "$p" 2>/dev/null; then
    printf '%d\t%s\n' "$i" "$(pwd -P)"
  else
    printf '%d\t\n' "$i"
  fi
done
]]
	local argv: { string } = { "sh", "-c", script, "sh" }
	for _, p in paths do
		table.insert(argv, p)
	end
	local called = false
	local function done(res: any)
		if called then
			return
		end
		called = true
		if not live() then
			cb(nil, "stale")
			return
		end
		if type(res) ~= "table" or res.spawn_error or res.timed_out or res.status ~= 0 then
			cb(nil, "could not resolve paths")
			return
		end
		local resolved: { [number]: string } = {}
		for line in string.gmatch(tostring(res.stdout or ""), "[^\r\n]+") do
			local index, value = string.match(line, "^(%d+)\t(.*)$")
			if index then
				resolved[tonumber(index) or 0] = value
			end
		end
		local out: { string } = {}
		for i = 1, #paths do
			local value = resolved[i] or ""
			if value == "" and allow_missing then
				out[i] = ""
			elseif value == "" or string.sub(value, 1, 1) ~= "/" or string.find(value, "[%z\r\n]") or worktree.has_dotdot(value) or worktree.safe_text(value, 2000) ~= value then
				cb(nil, "could not resolve path: " .. tostring(worktree.safe_text(paths[i], 200)))
				return
			else
				out[i] = worktree.canonical_path(value)
			end
		end
		cb(out, nil)
	end
	if type(run_override) == "function" then
		local ok = pcall(function()
			run_override(argv, done)
		end)
		if not ok then
			done({ spawn_error = "runner failed" })
		end
	else
		default_process_run(argv, done)
	end
end

-- True when `cwd` belongs to the checkout at `path`. Registered worktrees
-- nested inside another checkout (e.g. <main>/.worktrees/<id>) belong to
-- that worktree, not to the enclosing main checkout, even though their path
-- sits under the main root. `worktree_paths` is a set of registered worktree
-- roots (canonical paths).
function worktree.cwd_in_checkout(cwd: any, path: any, worktree_paths: { [string]: boolean }?): boolean
	local c = worktree.canonical_path(cwd)
	local p = worktree.canonical_path(path)
	if c == "" or p == "" then
		return false
	end
	if c == p then
		return true
	end
	if string.sub(c, 1, #p + 1) ~= p .. "/" then
		return false
	end
	if type(worktree_paths) == "table" then
		local cur = c
		while cur ~= "" and cur ~= "/" and cur ~= p and #cur > #p do
			if worktree_paths[cur] then
				return false
			end
			local parent = string.match(cur, "^(.*)/[^/]+$")
			if not parent or parent == cur then
				break
			end
			cur = if parent == "" then "/" else parent
		end
	end
	return true
end

-- Compares only physical (already symlink-resolved) pane cwd paths against
-- physical target paths; callers must use check_active_panes or
-- resolve_physical_paths first.
function worktree.matching_panes_resolved(target_paths: any, resolved_panes: any, worktree_paths: { [string]: boolean }?): { any }
	local targets: { [string]: boolean } = {}
	if type(target_paths) == "table" then
		for _, p in target_paths do
			local c = worktree.canonical_path(p)
			if c ~= "" then
				targets[c] = true
			end
		end
	else
		local c = worktree.canonical_path(target_paths)
		if c ~= "" then
			targets[c] = true
		end
	end
	local out: { any } = {}
	if type(resolved_panes) ~= "table" then
		return out
	end
	for _, pane in resolved_panes do
		if type(pane) == "table" then
			local raw = pane.resolved_cwd
			if type(raw) == "string" and raw ~= "" then
				local c = worktree.canonical_path(raw)
				local hit = false
				for target in targets do
					if worktree.cwd_in_checkout(c, target, worktree_paths) then
						hit = true
						break
					end
				end
				if hit then
					table.insert(out, pane)
				end
			end
		end
	end
	return out
end

function worktree.count_active_panes_resolved(target_paths: any, resolved_panes: any): (number, { string })
	local matched = worktree.matching_panes_resolved(target_paths, resolved_panes)
	local titles: { string } = {}
	for _, pane in matched do
		table.insert(titles, worktree.safe_text(pane.title or pane.program or pane.pane or "", 80))
	end
	return #matched, titles
end

-- Tern 1.0.2 PaneInfo has an optional window-only `kind` (PaneKind) and, in
-- the host listing, reports a plugin block's block kind as `program`
-- (`<plugin>.<block>`). These are provably cwd-less non-terminal UI blocks:
-- they hold no shell working directory, so an empty cwd is not an unknown tab.
local NON_TERMINAL_PANE_KINDS: { [string]: boolean } = {
	plugin = true,
	browser = true,
	file = true,
	git = true,
	database = true,
	notebook = true,
	board = true,
	canvas = true,
	procs = true,
	screen = true,
	profile = true,
	carly = true,
	workplane = true,
	disasm = true,
	chooser = true,
	files = true,
	github = true,
}

local function pane_is_provably_cwdless_block(pane: any): boolean
	local kind = pane.kind
	if type(kind) == "string" and kind ~= "" then
		return NON_TERMINAL_PANE_KINDS[kind] == true
	end
	local program = pane.program
	if type(program) == "string" and program ~= "" then
		-- Own plugin block only is provable from the host listing without
		-- the window-only `kind` field; arbitrary dotted process names are not.
		return program == "git-tasks.tasks" or program == "plugin.git-tasks.tasks"
	end
	return false
end

-- Resolves targets and pane cwds physically (symlink-free) before comparing;
-- unresolved cwds, non-table listings and any terminal/unknown pane without a
-- usable string cwd fail closed.
function worktree.check_active_panes(target_paths: any, panes: any, guard: (() -> boolean)?, cb: (number, { string }, string?) -> (), run_override: any?)
	local target_list: { string } = {}
	if type(target_paths) == "table" then
		for _, p in target_paths do
			table.insert(target_list, p)
		end
	else
		table.insert(target_list, target_paths)
	end
	if type(panes) ~= "table" then
		cb(0, {}, "could not inspect live panes: pane list is not a table")
		return
	end
	local to_resolve: { string } = {}
	for _, p in target_list do
		table.insert(to_resolve, p)
	end
	local pane_entries: { any } = {}
	for _, pane in panes do
		if type(pane) ~= "table" then
			cb(0, {}, "could not inspect live panes: invalid pane entry")
			return
		end
		local cwd = pane.cwd
		if type(cwd) == "string" and cwd ~= "" then
			local idx = #to_resolve + 1
			table.insert(to_resolve, cwd)
			table.insert(pane_entries, { pane = pane, index = idx })
		elseif not pane_is_provably_cwdless_block(pane) then
			cb(0, {}, "could not inspect live pane " .. tostring(pane.pane or "?") .. ": missing or invalid working directory")
			return
		end
	end
	if #pane_entries == 0 then
		cb(0, {}, nil)
		return
	end
	worktree.resolve_physical_paths(to_resolve, guard, function(resolved: any, err: string?)
		if err then
			cb(0, {}, tostring(err))
			return
		end
		local resolved_targets: { string } = {}
		for i = 1, #target_list do
			resolved_targets[i] = resolved[i]
		end
		local resolved_panes: { any } = {}
		for _, entry in pane_entries do
			table.insert(resolved_panes, {
				resolved_cwd = resolved[entry.index],
				title = entry.pane.title,
				program = entry.pane.program,
				pane = entry.pane.pane,
			})
		end
		local count, titles = worktree.count_active_panes_resolved(resolved_targets, resolved_panes)
		cb(count, titles, nil)
	end, run_override)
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
	local thread_title = if type(o.thread_title) == "string" then worktree.clean_pane_title(o.thread_title, 80) else ""
	if thread_title ~= "" then
		return { displayName = thread_title, nameSource = "auto" }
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
			-- A changed-files list is a placeholder, not a title: mark its
			-- provenance so commit/PR titles and pane titles never promote it.
			return { displayName = summary, nameSource = "summary" }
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

function worktree.parse_settle_reason(reason: any): string?
	if type(reason) ~= "string" then
		return nil
	end
	if reason == "pr-merged" or reason == "pr-closed" or reason == "manual" then
		return reason
	end
	return nil
end

function worktree.settle_reason_for_pr(pr_state: any): string?
	local st = worktree.parse_pr_state(pr_state)
	if st == "MERGED" then
		return "pr-merged"
	elseif st == "CLOSED" then
		return "pr-closed"
	end
	return nil
end

-- Auto-settlement only applies to a thread whose own PR was merged. A closed
-- PR, missing PR link, or merged PR dismissed after an unsettle must never
-- auto-settle: changes merged straight to main without a PR keep the thread
-- active.
function worktree.auto_settle_reason(meta: any): string?
	if type(meta) ~= "table" or meta.settledAt ~= nil then
		return nil
	end
	local number = tonumber(meta.prNumber)
	if not number or number <= 0 or number > 1000000000 or number ~= math.floor(number) then
		return nil
	end
	if worktree.parse_pr_state(meta.prState) ~= "MERGED" then
		return nil
	end
	if meta.settleDismissedKey == worktree.dismiss_key(number, "MERGED") then
		return nil
	end
	return "pr-merged"
end

function worktree.is_settled(meta: any): boolean
	return type(meta) == "table" and meta.settledAt ~= nil
		and worktree.parse_settle_reason(meta.settledReason) ~= nil
end

function worktree.dismiss_key(number: any, state: any): string
	return tostring(tonumber(number) or number or "") .. ":" .. string.upper(tostring(state or ""))
end

function worktree.cleanup_prompt(meta: any): any
	if type(meta) ~= "table" or meta.settledAt ~= nil then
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
	local url = ""
	if type(best.url) == "string" and util.external_url_ok(best.url) then
		url = worktree.safe_text(best.url, 500)
	end
	return {
		number = tonumber(best.number),
		title = worktree.safe_text(best.title, 300),
		url = url,
		state = worktree.parse_pr_state(best.state),
	}
end

-- ---------------------------------------------------------------------------
-- Metadata persistence (`worktreeMeta` in tern.kv, exact schema)
-- ---------------------------------------------------------------------------

local META_KEYS = {
	"repo", "repoRoot", "displayName", "nameSource", "provisionalBranch",
	"prNumber", "prUrl", "prState", "prBranch", "cleanupDismissedKey",
	"settleDismissedKey", "settledAt", "settledReason", "createdAt",
	"agentProvider", "agentModel", "threadTitle", "autoFolder",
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

function worktree.meta_key_ok(k: any): boolean
	if type(k) ~= "string" or k == "" or k == "/" or string.sub(k, 1, 1) ~= "/" then
		return false
	end
	if worktree.has_dotdot(k) or worktree.safe_text(k, 1000) ~= k then
		return false
	end
	return worktree.canonical_path(k) == k
end

local function valid_meta_key(k: any): boolean
	return worktree.meta_key_ok(k)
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
	if type(nameSource) ~= "string" or (nameSource ~= "auto" and nameSource ~= "manual" and nameSource ~= "pr" and nameSource ~= "summary") then
		return nil
	end
	local threadTitleRaw = raw.threadTitle
	if threadTitleRaw ~= nil and type(threadTitleRaw) ~= "string" then
		return nil
	end
	local threadTitle = if type(threadTitleRaw) == "string" then worktree.safe_text(threadTitleRaw, 80) else ""
	local autoFolderRaw = raw.autoFolder
	if autoFolderRaw ~= nil and type(autoFolderRaw) ~= "boolean" then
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
	if threadTitle ~= "" then
		meta.threadTitle = threadTitle
	end
	if raw.prNumber ~= nil then
		local n = finite_number(raw.prNumber)
		if n == nil or n <= 0 or n > 1000000000 or n ~= math.floor(n) then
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
	if raw.prBranch ~= nil then
		if type(raw.prBranch) ~= "string" or not util.branch_ok(raw.prBranch) then
			return nil
		end
		meta.prBranch = raw.prBranch
	end
	if raw.cleanupDismissedKey ~= nil then
		if not valid_dismiss_key(raw.cleanupDismissedKey) then
			return nil
		end
		meta.cleanupDismissedKey = raw.cleanupDismissedKey
	end
	if raw.settleDismissedKey ~= nil then
		if not valid_dismiss_key(raw.settleDismissedKey) then
			return nil
		end
		meta.settleDismissedKey = raw.settleDismissedKey
	end
	if raw.agentProvider ~= nil then
		if not providers.is_worktree_provider(raw.agentProvider) then
			return nil
		end
		meta.agentProvider = raw.agentProvider
	end
	if raw.agentModel ~= nil then
		if meta.agentProvider == nil then
			return nil
		end
		local model = providers.normalize_model(meta.agentProvider, raw.agentModel)
		if model == "" then
			return nil
		end
		meta.agentModel = model
	end
	if (raw.settledAt ~= nil) ~= (raw.settledReason ~= nil) then
		return nil
	end
	if raw.settledAt ~= nil then
		local settled_at = finite_number(raw.settledAt)
		local settled_reason = worktree.parse_settle_reason(raw.settledReason)
		if settled_at == nil or settled_at <= 0 or settled_at ~= math.floor(settled_at) or settled_reason == nil then
			return nil
		end
		meta.settledAt = settled_at
		meta.settledReason = settled_reason
	end
	meta.autoFolder = if type(autoFolderRaw) == "boolean"
		then autoFolderRaw
		else (nameSource ~= "manual" and meta.prNumber == nil and meta.settledAt == nil)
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
	if type(o.prBranch) == "string" and util.branch_ok(o.prBranch) then
		meta.prBranch = o.prBranch
	end
	if valid_dismiss_key(o.cleanupDismissedKey) then
		meta.cleanupDismissedKey = o.cleanupDismissedKey
	end
	if valid_dismiss_key(o.settleDismissedKey) then
		meta.settleDismissedKey = o.settleDismissedKey
	end
	if providers.is_worktree_provider(o.agentProvider) then
		meta.agentProvider = o.agentProvider
		local model = providers.normalize_model(o.agentProvider, o.agentModel)
		if model ~= "" then
			meta.agentModel = model
		end
	end
	if type(o.threadTitle) == "string" then
		local cleaned = worktree.safe_text(o.threadTitle, 80)
		if cleaned ~= "" then
			meta.threadTitle = cleaned
		end
	end
	if o.autoFolder ~= nil then
		meta.autoFolder = o.autoFolder == true
	end
	if o.settledAt ~= nil and worktree.parse_settle_reason(o.settledReason) ~= nil then
		meta.settledAt = o.settledAt
		meta.settledReason = o.settledReason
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

-- Former worktree paths kept as symlinks after title-driven folder renames:
-- old path -> current path. Panes keep reporting the old cwd string, so
-- lookups and git checks follow the alias chain.
function worktree.read_alias_map(): { [string]: string }
	local ok, raw = pcall(function()
		return tern.kv.get("worktreeAliases")
	end)
	local out: { [string]: string } = {}
	if not ok or type(raw) ~= "table" then
		return out
	end
	for old, new in raw do
		if type(old) == "string" and type(new) == "string" then
			local old_key = worktree.canonical_path(old)
			local new_key = worktree.canonical_path(new)
			if valid_meta_key(old_key) and valid_meta_key(new_key) and old_key ~= new_key then
				out[old_key] = new_key
			end
		end
	end
	return out
end

function worktree.write_alias_map(map: any): boolean
	local ok = pcall(function()
		tern.kv.set("worktreeAliases", map)
	end)
	return ok
end

-- Rewrites a path (or any path under a former worktree folder) to its
-- current location, following alias chains up to a bounded depth.
function worktree.resolve_alias_path(path: any, aliases: { [string]: string }?): string
	local cur = worktree.canonical_path(path)
	if cur == "" or type(aliases) ~= "table" then
		return cur
	end
	for _ = 1, 8 do
		local best = ""
		local best_new = ""
		for old, new in aliases do
			if type(old) == "string" and type(new) == "string"
				and (cur == old or string.sub(cur, 1, #old + 1) == old .. "/")
				and #old > #best then
				best = old
				best_new = new
			end
		end
		if best == "" then
			break
		end
		cur = if cur == best then best_new else best_new .. string.sub(cur, #best + 1)
	end
	return cur
end

local function resolve_key_aliases(key: string): string
	if key == "" then
		return ""
	end
	local aliases = worktree.read_alias_map()
	if next(aliases) == nil then
		return key
	end
	return worktree.resolve_alias_path(key, aliases)
end

-- Moves KV metadata from a renamed worktree folder to its new path, records
-- the old path as an alias and migrates any deferred cleanup request.
function worktree.relocate_meta(old_path: any, new_path: any, fn: ((any) -> any)?): (any, string?)
	local old_key = worktree.canonical_path(old_path)
	local new_key = worktree.canonical_path(new_path)
	if old_key == "" or new_key == "" or old_key == new_key or not valid_meta_key(old_key) or not valid_meta_key(new_key) then
		return nil, "invalid paths"
	end
	local map = worktree.read_meta_map()
	local old = map[old_key]
	local existing = map[new_key]
	if not old and not existing then
		return nil, "missing metadata"
	end
	-- A concurrent metadata ensure (branch panel adopting the moved path) or
	-- a repeated rename can leave metadata at the target already. Treat that
	-- as success instead of rolling the folder move back.
	if not old then
		local aliases = worktree.read_alias_map()
		aliases[new_key] = nil
		if old_key ~= new_key then
			aliases[old_key] = new_key
		end
		worktree.write_alias_map(aliases)
		return existing, nil
	end
	local moved = copy_meta(old)
	if fn then
		moved = fn(moved)
	end
	local norm = worktree.normalize_meta(moved)
	if not norm then
		return nil, "invalid metadata"
	end
	if type(existing) == "table" then
		-- Keep fields the target already recorded (for example a PR state
		-- written during the move) unless the moved metadata has them.
		for k, v in existing do
			if norm[k] == nil then
				norm[k] = v
			end
		end
		if norm.autoFolder == nil and type(existing.autoFolder) == "boolean" then
			norm.autoFolder = existing.autoFolder
		end
	end
	map[old_key] = nil
	map[new_key] = norm
	if not worktree.write_meta_map(map) then
		return nil, "could not write metadata"
	end
	local aliases = worktree.read_alias_map()
	aliases[new_key] = nil
	aliases[old_key] = new_key
	worktree.write_alias_map(aliases)
	local req = worktree.read_cleanup_requests()
	if req[old_key] ~= nil then
		req[new_key] = req[old_key]
		req[old_key] = nil
		worktree.write_cleanup_requests(req)
	end
	return norm, nil
end

-- Drops aliases whose chain resolves to a deleted worktree and removes their
-- symlinks (only when the path is gone or a dangling symlink, never a dir).
function worktree.forget_aliases(target: any): ()
	local target_key = worktree.canonical_path(target)
	if target_key == "" then
		return
	end
	local aliases = worktree.read_alias_map()
	local changed = false
	local remove_paths: { string } = {}
	for old in aliases do
		if old == target_key or worktree.resolve_alias_path(old, aliases) == target_key then
			aliases[old] = nil
			changed = true
			table.insert(remove_paths, old)
		end
	end
	if not changed then
		return
	end
	worktree.write_alias_map(aliases)
	for _, old in remove_paths do
		pcall(function()
			if not tern.fs.exists(old) then
				tern.fs.remove(old)
			end
		end)
	end
end

function worktree.get_meta(path: any): (any?, string)
	local key = resolve_key_aliases(worktree.canonical_path(path))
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
		prBranch = d.prBranch,
		cleanupDismissedKey = d.cleanupDismissedKey,
		settleDismissedKey = d.settleDismissedKey,
		agentProvider = d.agentProvider,
		agentModel = d.agentModel,
		threadTitle = d.threadTitle,
		autoFolder = d.autoFolder,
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
	local key = resolve_key_aliases(worktree.canonical_path(path))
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
	local key = resolve_key_aliases(worktree.canonical_path(path))
	if key == "" then
		return false
	end
	local map = worktree.read_meta_map()
	if map[key] == nil then
		return true
	end
	map[key] = nil
	local removed = worktree.write_meta_map(map)
	if removed then
		worktree.forget_aliases(key)
	end
	return removed
end

function worktree.normalize_settled(raw: any): any
	if type(raw) ~= "table" then
		return nil
	end
	local path = raw.path
	if not valid_meta_key(path) then
		return nil
	end
	local repo = raw.repo
	if type(repo) ~= "string" then
		return nil
	end
	repo = worktree.safe_text(repo, 200)
	if repo == "" or repo == "No project" or not util.repo_ok(repo) then
		return nil
	end
	local repoRoot = raw.repoRoot
	if not valid_meta_key(repoRoot) then
		return nil
	end
	local displayRaw = raw.displayName
	if displayRaw ~= nil and type(displayRaw) ~= "string" then
		return nil
	end
	local branchRaw = raw.branch
	if branchRaw ~= nil and type(branchRaw) ~= "string" then
		return nil
	end
	local branch = worktree.safe_text(branchRaw or "", 200)
	if branch ~= "" and not util.branch_ok(branch) then
		branch = ""
	end
	local settledAt = finite_number(raw.settledAt)
	local settledReason = worktree.parse_settle_reason(raw.settledReason)
	if settledAt == nil or settledAt <= 0 or settledReason == nil then
		return nil
	end
	local worktreeDeleted = raw.worktreeDeleted
	local branchDeleted = raw.branchDeleted
	if worktreeDeleted ~= nil and type(worktreeDeleted) ~= "boolean" then
		return nil
	end
	if branchDeleted ~= nil and type(branchDeleted) ~= "boolean" then
		return nil
	end
	local noteRaw = raw.note
	if noteRaw ~= nil and type(noteRaw) ~= "string" then
		return nil
	end
	local record: any = {
		path = path,
		repo = repo,
		repoRoot = repoRoot,
		displayName = worktree.safe_text(displayRaw or "", 80),
		branch = branch,
		settledAt = settledAt,
		settledReason = settledReason,
		worktreeDeleted = worktreeDeleted == true,
		branchDeleted = branchDeleted == true,
		note = worktree.safe_text(noteRaw or "", 300),
	}
	if raw.prNumber ~= nil then
		local n = finite_number(raw.prNumber)
		if n == nil or n <= 0 or n > 1000000000 or n ~= math.floor(n) then
			return nil
		end
		record.prNumber = math.floor(n)
	end
	if raw.prUrl ~= nil then
		if type(raw.prUrl) ~= "string" or not util.external_url_ok(raw.prUrl) or worktree.safe_text(raw.prUrl, 500) ~= raw.prUrl then
			return nil
		end
		record.prUrl = raw.prUrl
	end
	if raw.prState ~= nil then
		local ps = worktree.parse_pr_state(raw.prState)
		if ps == nil then
			return nil
		end
		record.prState = ps
	end
	return record
end

local SETTLED_KEY = "settledThreads"
local SETTLED_MAX = 100
local CLEANUP_KEY = "worktreeCleanup"
local CLEANUP_MAX = 100

function worktree.read_settled_map(): { [string]: any }
	local ok, raw = pcall(function()
		return tern.kv.get(SETTLED_KEY)
	end)
	if not ok or type(raw) ~= "table" then
		return {}
	end
	local out: { [string]: any } = {}
	for key, value in raw do
		if valid_meta_key(key) and type(value) == "table" then
			local norm = worktree.normalize_settled(value)
			if norm and norm.path == key then
				out[key] = norm
			end
		end
	end
	return out
end

function worktree.write_settled_map(map: any): boolean
	local ok = pcall(function()
		tern.kv.set(SETTLED_KEY, map)
	end)
	return ok
end

function worktree.read_settled_entries(): { any }
	local map = worktree.read_settled_map()
	local list: { any } = {}
	for _, value in map do
		table.insert(list, value)
	end
	table.sort(list, function(a, b)
		if a.settledAt ~= b.settledAt then
			return a.settledAt > b.settledAt
		end
		return a.path < b.path
	end)
	return list
end

local function prune_settled(map: { [string]: any }): { [string]: any }
	local entries: { any } = {}
	for _, value in map do
		table.insert(entries, value)
	end
	table.sort(entries, function(a, b)
		if a.settledAt ~= b.settledAt then
			return a.settledAt > b.settledAt
		end
		return a.path < b.path
	end)
	for i = SETTLED_MAX + 1, #entries do
		map[entries[i].path] = nil
	end
	return map
end

local SETTLED_FIELDS = {
	"path", "repo", "repoRoot", "displayName", "branch", "prNumber",
	"prUrl", "prState", "settledAt", "settledReason", "worktreeDeleted",
	"branchDeleted", "note",
}

local function settled_equal(a: any, b: any): boolean
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	for _, field in SETTLED_FIELDS do
		if a[field] ~= b[field] then
			return false
		end
	end
	return true
end

function worktree.upsert_settled(record: any, guard: (() -> boolean)?): (any?, string?)
	local norm = worktree.normalize_settled(record)
	if not norm then
		return nil, "invalid settled thread record"
	end
	if guard and not guard() then
		return nil, "stale"
	end
	local map = worktree.read_settled_map()
	local old = map[norm.path]
	if old and settled_equal(old, norm) then
		return old, nil
	end
	map[norm.path] = norm
	prune_settled(map)
	if not worktree.write_settled_map(map) then
		return nil, "could not write settled threads"
	end
	return norm, nil
end

function worktree.remove_settled(path: any): boolean
	local key = worktree.canonical_path(path)
	if not valid_meta_key(key) then
		return false
	end
	local map = worktree.read_settled_map()
	if map[key] == nil then
		return true
	end
	map[key] = nil
	return worktree.write_settled_map(map)
end

function worktree.update_settled(path: any, patch: any): (any?, string?)
	local key = worktree.canonical_path(path)
	if not valid_meta_key(key) then
		return nil, "invalid path"
	end
	local map = worktree.read_settled_map()
	local old = map[key]
	if not old then
		return nil, "missing settled thread"
	end
	local next_record: any = {}
	for k, v in old do
		next_record[k] = v
	end
	if type(patch) == "table" then
		for k, v in patch do
			next_record[k] = v
		end
	end
	local norm = worktree.normalize_settled(next_record)
	if not norm then
		return nil, "invalid settled thread record"
	end
	if settled_equal(old, norm) then
		return old, nil
	end
	map[key] = norm
	if not worktree.write_settled_map(map) then
		return nil, "could not write settled threads"
	end
	return norm, nil
end

function worktree.settled_record(path: any, meta: any, opts: any): any
	local key = worktree.canonical_path(path)
	if not valid_meta_key(key) or type(meta) ~= "table" then
		return nil
	end
	local o = opts or {}
	local reason = worktree.parse_settle_reason(meta.settledReason)
		or worktree.parse_settle_reason(o.reason)
		or worktree.settle_reason_for_pr(meta.prState)
		or "manual"
	local at = finite_number(meta.settledAt) or finite_number(o.at) or os.time()
	if at <= 0 then
		return nil
	end
	local branch = if type(o.branch) == "string" and util.branch_ok(o.branch) then o.branch else ""
	return worktree.normalize_settled({
		path = key,
		repo = meta.repo,
		repoRoot = meta.repoRoot,
		displayName = meta.displayName,
		branch = branch,
		prNumber = meta.prNumber,
		prUrl = meta.prUrl,
		prState = meta.prState,
		settledAt = at,
		settledReason = reason,
		worktreeDeleted = o.worktreeDeleted == true,
		branchDeleted = o.branchDeleted == true,
		note = type(o.note) == "string" and o.note or "",
	})
end

function worktree.archive_deleted(path: any, meta: any, opts: any): (any?, string?)
	local rec = worktree.settled_record(path, meta, opts)
	if not rec then
		return nil, "invalid settled thread record"
	end
	return worktree.upsert_settled(rec, type(opts) == "table" and opts.guard or nil)
end

function worktree.read_cleanup_requests(): { [string]: number }
	local ok, raw = pcall(function()
		return tern.kv.get(CLEANUP_KEY)
	end)
	if not ok or type(raw) ~= "table" then
		return {}
	end
	local out: { [string]: number } = {}
	for key, at in raw do
		if valid_meta_key(key) then
			local stamp = finite_number(at)
			if stamp ~= nil and stamp > 0 then
				out[key] = stamp
			end
		end
	end
	return out
end

function worktree.write_cleanup_requests(map: { [string]: number }): boolean
	local ok = pcall(function()
		tern.kv.set(CLEANUP_KEY, map)
	end)
	return ok
end

function worktree.request_cleanup(path: any, at: any?): boolean
	local key = worktree.canonical_path(path)
	if not valid_meta_key(key) then
		return false
	end
	local stamp = finite_number(at) or os.time()
	if stamp <= 0 then
		return false
	end
	local map = worktree.read_cleanup_requests()
	map[key] = stamp
	local entries: { { path: string, at: number } } = {}
	for p, t in map do
		table.insert(entries, { path = p, at = t })
	end
	if #entries > CLEANUP_MAX then
		table.sort(entries, function(a, b)
			return a.at < b.at
		end)
		for i = 1, #entries - CLEANUP_MAX do
			map[entries[i].path] = nil
		end
	end
	return worktree.write_cleanup_requests(map)
end

function worktree.cleanup_note_is_transient(note: any): boolean
	if type(note) ~= "string" then
		return false
	end
	return string.find(note, "live pane", 1, true) ~= nil
		or string.find(note, "could not check live panes", 1, true) ~= nil
end

-- Settled worktrees are never deleted immediately: the host cleanup worker
-- only reaps threads that have been settled for at least this grace period.
worktree.AUTO_CLEANUP_GRACE_S = 3 * 24 * 60 * 60

function worktree.auto_cleanup_due(meta: any, now: any?, grace_s: any?): boolean
	if type(meta) ~= "table" or meta.settledAt == nil then
		return false
	end
	local settled = finite_number(meta.settledAt)
	if settled == nil or settled <= 0 then
		return false
	end
	local t = finite_number(now) or os.time()
	local grace = finite_number(grace_s)
	if grace == nil or grace < 0 then
		grace = worktree.AUTO_CLEANUP_GRACE_S
	end
	return t - settled >= grace
end

function worktree.cleanup_due_paths(now: any?, grace_s: any?): { string }
	local out: { string } = {}
	for _, entry in worktree.entries() do
		if worktree.auto_cleanup_due(entry.meta, now, grace_s) then
			table.insert(out, entry.path)
		end
	end
	table.sort(out)
	return out
end

-- Keeps the settled archive in step with current worktree metadata: refresh
-- changed PR details and drop entries for threads that are no longer settled.
function worktree.reconcile_settled_archive(): ()
	local metas = worktree.read_meta_map()
	for _, rec in worktree.read_settled_entries() do
		local meta = metas[rec.path]
		if meta ~= nil then
			if meta.settledAt == nil then
				worktree.remove_settled(rec.path)
			else
				local updated = worktree.settled_record(rec.path, meta, {
					branch = rec.branch,
					worktreeDeleted = rec.worktreeDeleted,
					branchDeleted = rec.branchDeleted,
					note = rec.note,
				})
				if updated then
					worktree.upsert_settled(updated)
				end
			end
		end
	end
end

function worktree.clear_cleanup_request(path: any): boolean
	local key = worktree.canonical_path(path)
	if not valid_meta_key(key) then
		return false
	end
	local map = worktree.read_cleanup_requests()
	if map[key] == nil then
		return true
	end
	map[key] = nil
	return worktree.write_cleanup_requests(map)
end

function worktree.mark_settled(path: any, reason: any, at: any?): (any?, string?)
	local sr = worktree.parse_settle_reason(reason)
	if not sr then
		return nil, "invalid settle reason"
	end
	local stamp = finite_number(at) or os.time()
	if stamp <= 0 or stamp ~= math.floor(stamp) then
		return nil, "invalid settle time"
	end
	local key = worktree.canonical_path(path)
	if not valid_meta_key(key) then
		return nil, "invalid path"
	end
	return worktree.update_meta(key, nil, function(meta: any): any
		if meta.settledAt ~= nil then
			return meta
		end
		meta.settledAt = stamp
		meta.settledReason = sr
		return meta
	end)
end

-- Applies a fetched GitHub PR to stored metadata (preserving manual names
-- and cleanup dismissal). Returns the updated meta or nil.
function worktree.apply_pr_sync(path: any, pr: any, guard: (() -> boolean)?): (any, string?)
	if type(pr) ~= "table" then
		return nil, "no PR"
	end
	local number = finite_number(pr.number)
	if number == nil or number <= 0 or number > 1000000000 or number ~= math.floor(number) then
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
	local previous_number = old.prNumber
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
	if type(pr.headRefName) == "string" and util.branch_ok(pr.headRefName) then
		updated.prBranch = pr.headRefName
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
	local reopened = updated.prState == "OPEN" or previous_number ~= updated.prNumber
	if reopened then
		updated.settledAt = nil
		updated.settledReason = nil
		updated.settleDismissedKey = nil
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
	if reopened then
		worktree.remove_settled(key)
		worktree.clear_cleanup_request(key)
	end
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
			local info_branch = if type(info) == "table" and type(info.branch) == "string" then info.branch else ""
			local latest_branch_ok = info_branch == "" or latest.prBranch == nil
				or latest.prBranch == "" or latest.prBranch == info_branch
			if merged.prNumber == nil and latest.prNumber ~= nil and latest_branch_ok then
				merged.prNumber = latest.prNumber
				merged.prUrl = latest.prUrl
				merged.prState = latest.prState
				if latest.prBranch ~= nil then
					merged.prBranch = latest.prBranch
				end
				if latest.nameSource == "pr" and merged.nameSource ~= "manual" then
					merged.displayName = latest.displayName
					merged.nameSource = "pr"
				end
			end
			if merged.settleDismissedKey == nil and latest.settleDismissedKey ~= nil
				and merged.prNumber == latest.prNumber and merged.prState == latest.prState then
				merged.settleDismissedKey = latest.settleDismissedKey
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
		-- A PR recorded for a different branch is stale (the worktree switched
		-- branches, e.g. after direct-to-main work). Never let it auto-settle
		-- the new work; a fresh lookup below can relink a PR for this branch.
		if new_meta.settledAt == nil and branch ~= ""
			and type(new_meta.prBranch) == "string" and new_meta.prBranch ~= ""
			and new_meta.prBranch ~= branch then
			new_meta.prNumber = nil
			new_meta.prUrl = nil
			new_meta.prState = nil
			new_meta.prBranch = nil
			new_meta.settleDismissedKey = nil
		end

		local function after_pr(found_pr: any)
			if not live() then
				finish(nil, "stale")
				return
			end
			if type(found_pr) == "table" and tonumber(found_pr.number) then
				new_meta.prNumber = tonumber(found_pr.number)
				if type(found_pr.url) == "string" and found_pr.url ~= "" and util.external_url_ok(found_pr.url) then
					new_meta.prUrl = worktree.safe_text(found_pr.url, 500)
				end
				if found_pr.state ~= nil then
					new_meta.prState = worktree.parse_pr_state(found_pr.state)
				end
				if branch ~= "" then
					new_meta.prBranch = branch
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
							thread_title = new_meta.threadTitle,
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
							local function final_revalidate_and_rename()
								-- Re-read branch/upstream and metadata after branch_exists and
								-- immediately before `git branch -m`.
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
								final_revalidate_and_rename()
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
					worktree.check_active_panes({ key, real_target }, panes, guard, function(active_count: number, _active_titles: any, pane_err: string?)
						if not live() then
							cb("stale", nil)
							return
						end
						if pane_err then
							cb("could not check live panes: " .. tostring(pane_err), nil)
							return
						end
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
						if plan.delete and branch ~= "" and not util.branch_ok(branch) then
							plan = { delete = false, force = false, kept = true, reason = "invalid branch name; branch not deleted" }
						end

						local function stale_done()
							worktree.remove_meta(key)
							cb("stale", nil)
						end

						local function proceed(pre_tip: string?)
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
										stale_done()
										return
									end
									local function finish_cleanup(branch_warning: string?)
										worktree.remove_meta(key)
										if not live() then
											cb("stale", nil)
											return
										end
										local warning = branch_warning
										cb(nil, {
											branch_warning = warning,
											branch = branch,
											branch_deleted = plan.delete == true and branch ~= "" and (warning == nil or warning == ""),
										})
									end
									if not (plan.delete and branch ~= "") then
										finish_cleanup(plan.reason)
										return
									end
									if not util.branch_ok(branch) then
										finish_cleanup("invalid branch name; branch not deleted")
										return
									end
									-- Revalidate the branch tip, upstream and unpushed count after prune
									-- so -D cannot discard more than the pre-flight disclosed.
									git.branch_tip(real_root, branch, function(tip2: string?, tip_err2: string?)
										if not live() then
											stale_done()
											return
										end
										if tip_err2 or not tip2 or tip2 ~= pre_tip then
											finish_cleanup("local branch changed after pre-flight; branch not deleted")
											return
										end
										git.branch_upstream(real_root, branch, function(up2: string?, up_err2: string?)
											if not live() then
												stale_done()
												return
											end
											if up_err2 then
												finish_cleanup("could not revalidate branch upstream; branch not deleted")
												return
											end
											if (fresh.upstream or "") ~= (up2 or "") then
												finish_cleanup("branch upstream changed after pre-flight; branch not deleted")
												return
											end
											local base_ref = nil
											if up2 and up2 ~= "" then
												if not util.base_ref_ok(up2) then
													finish_cleanup("invalid branch upstream; branch not deleted")
													return
												end
												base_ref = up2
											else
												if not fresh.base or fresh.base == "" or not util.base_ref_ok(fresh.base) then
													finish_cleanup("could not revalidate unpushed commits; branch not deleted")
													return
												end
												base_ref = fresh.base
											end
											git.count_ref_ahead(real_root, base_ref, branch, function(count2: number?, count_err2: string?)
												if not live() then
													stale_done()
													return
												end
												if count_err2 or count2 == nil then
													finish_cleanup("could not revalidate unpushed commits; branch not deleted")
													return
												end
												if count2 ~= fresh.unpushed then
													finish_cleanup("unpushed commit count changed after pre-flight; branch not deleted")
													return
												end
												local plan2 = worktree.plan_branch_delete(o.deleteBranch == true, o.forceBranch == true, count2)
												if plan2.error then
													finish_cleanup(plan2.error)
													return
												end
												if not plan2.delete then
													finish_cleanup(plan2.reason)
													return
												end
												git.delete_branch_raw(real_root, branch, plan2.force == true, function(branch_err: string?)
													if not live() then
														stale_done()
														return
													end
													finish_cleanup(branch_err)
												end)
											end)
										end)
									end)
								end)
							end)
						end

						if plan.delete and branch ~= "" then
							if not live() then
								cb("stale", nil)
								return
							end
							git.branch_tip(real_root, branch, function(pre_tip: string?, tip_err: string?)
								if not live() then
									cb("stale", nil)
									return
								end
								if tip_err or not pre_tip then
									cb("could not resolve local branch tip: " .. tostring(tip_err or "unknown error"), nil)
									return
								end
								proceed(pre_tip)
							end)
						else
							proceed(nil)
						end
					end, o.resolve_runner)
				end)
			end)
		end)
	end)
end

-- Settles a completed thread: marks its worktree metadata settled, archives
-- it, and attempts a safe (non-force) worktree deletion, deleting the local
-- branch by default only for a merged PR. Deletion failures keep the thread
-- settled and return the reason so callers can retry or ask the user.
function worktree.settle_thread(path: any, opts: any, cb: (any, string?) -> ())
	local o = opts or {}
	local guard = o.guard
	local function live(): boolean
		return not guard or guard()
	end
	local key = worktree.canonical_path(path)
	if not valid_meta_key(key) then
		cb(nil, "invalid worktree path")
		return
	end
	local map = worktree.read_meta_map()
	local meta = map[key]
	if not meta then
		cb(nil, "missing metadata")
		return
	end
	local reason = worktree.parse_settle_reason(meta.settledReason)
		or worktree.parse_settle_reason(o.reason)
		or worktree.auto_settle_reason(meta)
	if not reason then
		cb(nil, "thread is not completed")
		return
	end
	if not live() then
		cb(nil, "stale")
		return
	end
	if meta.settledAt == nil then
		local updated, err = worktree.mark_settled(key, reason, o.at)
		if not updated then
			cb(nil, err or "could not settle thread")
			return
		end
		meta = updated
	end
	local rec = worktree.settled_record(key, meta, {
		reason = meta.settledReason or reason,
		branch = o.branch,
		at = meta.settledAt,
	})
	if not rec then
		cb(nil, "could not archive thread")
		return
	end
	local saved, save_err = worktree.upsert_settled(rec, guard)
	if not saved then
		cb(nil, save_err or "could not archive thread")
		return
	end
	if o.deleteWorktree == false then
		cb({
			settled = true,
			archived = true,
			deleted = false,
			note = "",
			record = saved,
			meta = meta,
			branchWarning = nil,
		}, nil)
		return
	end
	local delete_branch = if o.deleteBranch ~= nil
		then o.deleteBranch == true
		else worktree.default_delete_branch(meta.prState)
	local function run_delete()
	worktree.delete_worktree(key, {
		meta = meta,
		repoRoot = o.repoRoot or meta.repoRoot,
		deleteBranch = delete_branch,
		forceBranch = false,
		force = false,
		guard = guard,
		get_panes = o.get_panes,
		resolve_runner = o.resolve_runner,
	}, function(err: string?, info: any)
		if not live() then
			cb(nil, "stale")
			return
		end
		if err then
			local note = worktree.safe_text(err, 300)
			local rec2 = worktree.update_settled(key, {
				note = note,
				worktreeDeleted = false,
				branchDeleted = false,
			})
			cb({
				settled = true,
				archived = true,
				deleted = false,
				note = note,
				record = rec2 or saved,
				meta = meta,
				branchWarning = nil,
			}, nil)
			return
		end
		local warning = if type(info) == "table" and type(info.branch_warning) == "string" and info.branch_warning ~= ""
			then info.branch_warning
			else ""
		local branch = if type(info) == "table" and type(info.branch) == "string" and info.branch ~= ""
			then info.branch
			else (if type(o.branch) == "string" then o.branch else "")
		local branch_deleted = type(info) == "table" and info.branch_deleted == true
		local rec2 = worktree.update_settled(key, {
			branch = branch,
			worktreeDeleted = true,
			branchDeleted = branch_deleted,
			note = worktree.safe_text(warning, 300),
		})
		cb({
			settled = true,
			archived = true,
			deleted = true,
			branchDeleted = branch_deleted,
			note = warning,
			record = rec2 or saved,
			meta = meta,
			branchWarning = if warning ~= "" then warning else nil,
		}, nil)
	end)
	end
	if type(o.get_panes) == "function" then
		local ok_panes, panes = pcall(o.get_panes)
		if ok_panes and type(panes) == "table" then
			worktree.check_active_panes({ key }, panes, guard, function(active_count: number, _titles: any, pane_err: string?)
				if not live() then
					cb(nil, "stale")
					return
				end
				local note = nil
				if not pane_err and active_count > 0 then
					note = "refusing to delete worktree: " .. tostring(active_count) .. " live pane(s) use it; close them first"
				end
				if note then
					local safe_note = worktree.safe_text(note, 300)
					local rec2 = worktree.update_settled(key, {
						note = safe_note,
						worktreeDeleted = false,
						branchDeleted = false,
					})
					cb({
						settled = true,
						archived = true,
						deleted = false,
						note = safe_note,
						record = rec2 or saved,
						meta = meta,
						branchWarning = nil,
					}, nil)
					return
				end
				run_delete()
			end, o.resolve_runner)
			return
		end
	end
	run_delete()
end

return worktree
