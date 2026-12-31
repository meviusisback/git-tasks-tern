--!strict
-- git-tasks, host half: the `tasks` block. Lists issues and PRs across the
-- selected repositories via `gh`, shows detail with review actions, and
-- creates git worktrees that open in an agent tab through the window half.

local util = require("./lib/util")
local url = require("./lib/url")
local gh = require("./lib/gh")
local git = require("./lib/git")
local worktree = require("./lib/worktree")
local views = require("./lib/views")
local diff = require("./lib/diff")
local providers = require("./lib/providers")

type State = { [string]: any }

local NW_PROVIDER_KEY = "newWorktreeProvider"
local POLL_MS = 5 * 60 * 1000
local start_page = {}
local RATE_LIMIT_RETRY_MS = 15 * 60 * 1000
local RATE_LIMIT_MIN_MS = 60 * 1000
local RATE_LIMIT_MAX_MS = 60 * 60 * 1000
local CACHE_FUTURE_SKEW_S = 5
local ITEMS_CACHE_KEY = "itemsCache"
local ITEMS_CACHE_MAX = util.ITEMS_CACHE_MAX
local ITEMS_CACHE_FRESH_S = util.ITEMS_CACHE_FRESH_S
local ITEMS_CACHE_BUCKET: { [string]: boolean } = {}
for _, b in util.ITEMS_CACHE_BUCKETS do
	ITEMS_CACHE_BUCKET[b] = true
end
local DIFF_KV_TREE = "diffFileTree"
local DIFF_KV_MODE = "diffMode"

local function ends_with(id: string?, suffix: string): boolean
	return type(id) == "string" and #id >= #suffix and string.sub(id, -#suffix) == suffix
end

-- Field node ids; every field is a direct child of its region so these are
-- fixed. The window half does not see them.
local FIELD_IDS: { [string]: string } = {
	query = "main.query",
	comment = "dock.comment",
	settingsRepos = "main.f_repos.repos",
	settingsRoots = "main.f_roots.roots",
	settingsAgent = "main.f_agent.agent",
	setupBranch = "main.f_branch.branch",
	setupSkill = "main.f_skill.skill",
	setupTarget = "main.f_target.target",
	pickerQuery = "main.pquery",
	newWorktreeNote = "main.f_note.nwNote",
	newRepoName = "main.f_nrName.nrName",
	renameText = "main.renameText",
	startPrompt = "main.startpage.startcomposer.startPrompt",
}

local ID_FIELDS: { [string]: string } = {}
for name, id in FIELD_IDS do
	ID_FIELDS[id] = name
end

-- One running block state per pane id; `restart` reuses the pane id.
local running: { [number]: State } = {}
local shared_list_cache: { [string]: { at: number, items: { any }, warnings: { string }, fatal: any } } = {}
local shared_list_inflight: { [string]: { (any, any, any) -> () } } = {}
local worktree_pr_checked: { [string]: number } = {}
local shared_scope: any = nil

local function sync_shared_scope(): ()
	local scope = tern.kv
	if scope ~= nil and scope ~= shared_scope then
		shared_scope = scope
		shared_list_cache = {}
		shared_list_inflight = {}
		worktree_pr_checked = {}
	end
end

local function retire(state: State)
	if running[state.pane] == state then
		running[state.pane] = nil
	end
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	state.retired = true
	state.listGen += 1
	state.detailGen += 1
	state.setupGen += 1
	state.pickerGen += 1
	state.nwScanGen += 1
	state.nwDetectGen += 1
	state.nwBaseGen += 1
	state.wtCreateGen += 1
	state.wtMetaGen += 1
	state.cleanupGen += 1
	state.startCloneGen = (state.startCloneGen or 0) + 1
	state.startFilesGen = (state.startFilesGen or 0) + 1
	state.startClipGen = (state.startClipGen or 0) + 1
	state.startClipPending = false
	state.diffGen = (state.diffGen or 0) + 1
	state.diffLoading = false
end

local function alive(state: State): boolean
	if state.retired or running[state.pane] ~= state then
		return false
	end
	for _, p in tern.pane.list() do
		if p.pane == state.pane then
			return true
		end
	end
	retire(state)
	return false
end

local MODEL_KEY_PREFIX = "providerModel:"

local function remembered_model(base_raw: any): string
	local base = providers.normalize_base(base_raw)
	return providers.normalize_model(base, tern.kv.get(MODEL_KEY_PREFIX .. base))
end

local function persist_model_choice(base_raw: any, model_raw: any)
	local base = providers.normalize_base(base_raw)
	local model = providers.normalize_model(base, model_raw)
	tern.kv.set(MODEL_KEY_PREFIX .. base, if model ~= "" then model else nil)
end

-- Discovers omp/pi model lists once per base per block; failure leaves the
-- seed/default options. Results only populate the in-memory catalog cache.
local function ensure_model_discovery(state: State, base_raw: any)
	local base = providers.normalize_base(base_raw)
	if base ~= "omp" and base ~= "pi" then
		return
	end
	if type(state.modelCatalog) ~= "table" then
		state.modelCatalog = {}
	end
	if type(state.modelLoading) ~= "table" then
		state.modelLoading = {}
	end
	if state.modelCatalog[base] ~= nil or state.modelLoading[base] == true then
		return
	end
	state.modelLoading[base] = true
	providers.discover(base, function(ids: any)
		if not alive(state) then
			return
		end
		state.modelLoading[base] = false
		state.modelCatalog[base] = if type(ids) == "table" then ids else {}
		if state.mode == "setup" or state.mode == "newWorktree" or state.mode == "newRepo" or state.mode == "start" then
			state.cx:render()
		end
	end)
end

local function load_config(): ({ string }, { string }, any, string, string)
	local repos = util.parse_repo_array(tern.kv.get("repos"))
	local roots = util.parse_root_array(tern.kv.get("cloneRoots"))
	if not roots then
		roots = table.clone(util.DEFAULT_CLONE_ROOTS)
	end
	local filter = util.sanitize_filter(tern.kv.get("filter"))
	local look = if tern.kv.get("look") == "tui" then "tui" else "gui"
	local agentCommand = util.clean_agent_command(tern.kv.get("agentCommand"))
	return repos, roots, filter, look, agentCommand
end

local function persist_repos(state: State)
	tern.kv.set("repos", tern.json.array(state.repos))
end

local function persist_roots(state: State)
	tern.kv.set("cloneRoots", tern.json.array(state.cloneRoots))
end

local function persist_look(state: State)
	tern.kv.set("look", state.look or "gui")
end

local function persist_agent(state: State)
	tern.kv.set("agentCommand", state.agentCommand or "")
end

local function persist_filter(state: State)
	tern.kv.set("filter", {
		state = state.filter.state,
		kind = state.filter.kind,
		sort = state.filter.sort,
		group = state.filter.group,
	})
end

local function persist_config(state: State)
	persist_repos(state)
	persist_roots(state)
	persist_filter(state)
	persist_look(state)
	persist_agent(state)
end

-- ---------------------------------------------------------------------------
-- Recent repositories and Start-page state helpers
-- ---------------------------------------------------------------------------

start_page.RECENT_REPOS_KEY = "recentRepos"
start_page.RECENT_REPOS_MAX = util.MAX_RECENT_REPOS

function start_page.load_recent_repos(): { string }
	local ok, raw = pcall(function()
		return tern.kv.get(start_page.RECENT_REPOS_KEY)
	end)
	if not ok then
		return {}
	end
	return util.parse_recent_repos(raw, start_page.RECENT_REPOS_MAX)
end

function start_page.save_recent_repos(list: { string }): { string }
	local clean = util.parse_recent_repos(list, start_page.RECENT_REPOS_MAX)
	pcall(function()
		tern.kv.set(start_page.RECENT_REPOS_KEY, clean)
	end)
	return clean
end

start_page.START_IMAGE_MAX = 8
start_page.START_IMAGE_MAX_BYTES = 10 * 1024 * 1024
start_page.START_IMAGE_PATH_MAX = 1024
start_page.START_PASTE_TEXT_MAX = 32 * 1024

local START_IMAGE_MIMES = {
	png = "image/png",
	jpg = "image/jpeg",
	jpeg = "image/jpeg",
	gif = "image/gif",
	webp = "image/webp",
}
local PNG_MAGIC = string.char(137, 80, 78, 71, 13, 10, 26, 10)
local JPEG_MAGIC = string.char(255, 216, 255)

local clipboard = {}
clipboard.DIR_NAME = "git-tasks-tern-paste"
clipboard.TYPES_MAX_BYTES = 4096
clipboard.TYPES_TIMEOUT_MS = 2000
clipboard.READ_TIMEOUT_MS = 5000
clipboard.SAVE_TIMEOUT_MS = 5000
clipboard.MIME_ORDER = { "image/png", "image/jpeg", "image/gif", "image/webp" }
clipboard.EXT = {
	["image/png"] = "png",
	["image/jpeg"] = "jpg",
	["image/gif"] = "gif",
	["image/webp"] = "webp",
}
clipboard.EXE_CANDIDATES = { "/usr/bin/wl-paste", "/usr/local/bin/wl-paste", "/bin/wl-paste" }
clipboard.seq = 0
-- Fixed helper: no interpolated values; paths arrive as positional args and
-- image bytes over stdin. Creates a 0700 user-owned directory, refuses
-- symlinked directories/files, writes a 0600 non-existing file, and prunes
-- our own clipboard-* files older than 7 days (10080 minutes).
clipboard.SAVE_SCRIPT = [=[
umask 077
dir=$1
file=$2
if [ -L "$dir" ]; then exit 42; fi
if [ -e "$dir" ] && [ ! -d "$dir" ]; then exit 42; fi
mkdir -p -- "$dir" 2>/dev/null || exit 43
if [ -L "$dir" ] || [ ! -d "$dir" ]; then exit 42; fi
chmod 700 -- "$dir" 2>/dev/null || exit 42
if [ -e "$file" ] || [ -L "$file" ]; then exit 44; fi
find "$dir" -mindepth 1 -maxdepth 1 -type f \( -name 'clipboard-*.png' -o -name 'clipboard-*.jpg' -o -name 'clipboard-*.gif' -o -name 'clipboard-*.webp' \) -mmin +10080 -delete 2>/dev/null || true
set -C
cat > "$file" || exit 43
chmod 600 -- "$file" 2>/dev/null || exit 43
]=]

local function start_image_ext(path: string): (string?, string?)
	local base = string.match(path, "([^/]+)$") or path
	local ext = string.match(base, "%.([^.]+)$")
	if not ext then
		return nil, nil
	end
	ext = string.lower(ext)
	local mime = START_IMAGE_MIMES[ext]
	if not mime then
		return nil, nil
	end
	return ext, mime
end

local function start_image_sniff(bytes: string): string?
	if #bytes >= 8 and string.sub(bytes, 1, 8) == PNG_MAGIC then
		return "image/png"
	end
	if #bytes >= 3 and string.sub(bytes, 1, 3) == JPEG_MAGIC then
		return "image/jpeg"
	end
	if #bytes >= 6 then
		local head = string.sub(bytes, 1, 6)
		if head == "GIF87a" or head == "GIF89a" then
			return "image/gif"
		end
	end
	if #bytes >= 12 and string.sub(bytes, 1, 4) == "RIFF" and string.sub(bytes, 9, 12) == "WEBP" then
		return "image/webp"
	end
	return nil
end

-- Splits Tern's file-drop/paste text into paths: whitespace separated with
-- backslash escapes (browse::attach_text) and optional shell quotes.
local function start_image_tokens(raw: string): { string }?
	local tokens: { string } = {}
	local i = 1
	local n = #raw
	while i <= n do
		while i <= n and string.match(string.sub(raw, i, i), "%s") do
			i += 1
		end
		if i > n then
			break
		end
		local buf: { string } = {}
		local quote: string? = nil
		local started = false
		while i <= n do
			local c = string.sub(raw, i, i)
			if quote then
				if c == quote then
					quote = nil
					i += 1
				elseif c == "\\" and quote == '"' and i < n then
					i += 1
					table.insert(buf, string.sub(raw, i, i))
					i += 1
				else
					table.insert(buf, c)
					i += 1
				end
			else
				if c == "\\" and i < n then
					i += 1
					table.insert(buf, string.sub(raw, i, i))
					i += 1
					started = true
				elseif c == "'" or c == '"' then
					quote = c
					started = true
					i += 1
				elseif string.match(c, "%s") then
					break
				else
					table.insert(buf, c)
					i += 1
					started = true
				end
			end
		end
		if quote then
			return nil
		end
		if started then
			local token = table.concat(buf)
			if token == "" then
				return nil
			end
			table.insert(tokens, token)
		end
	end
	if #tokens == 0 then
		return nil
	end
	return tokens
end

local function start_image_candidates(raw: string): { string }?
	local tokens = start_image_tokens(raw)
	if not tokens then
		return nil
	end
	for _, token in tokens do
		local _, mime = start_image_ext(token)
		if not mime then
			return nil
		end
	end
	return tokens
end

local function start_image_display_name(path: string): string
	local name = worktree.safe_text(util.basename(path), 80)
	if name == "" then
		return "image"
	end
	return name
end

function clipboard.attach_entries(state: State, entries: { any }): boolean
	local images = start_page.start_images(state)
	local fresh: { any } = {}
	local seen: { [string]: boolean } = {}
	for _, entry in entries do
		if not seen[entry.path] then
			seen[entry.path] = true
			local duplicate = false
			for _, existing in images do
				if existing.path == entry.path then
					duplicate = true
					break
				end
			end
			if not duplicate then
				table.insert(fresh, entry)
			end
		end
	end
	if #images + #fresh > start_page.START_IMAGE_MAX then
		state.startError = "You can attach up to " .. tostring(start_page.START_IMAGE_MAX) .. " images."
		return false
	end
	for _, entry in fresh do
		state.startImageSeq = (tonumber(state.startImageSeq) or 0) + 1
		entry.id = "i" .. tostring(state.startImageSeq)
		table.insert(images, entry)
	end
	state.startError = nil
	return true
end

function clipboard.cancel(state: State)
	state.startClipGen = (tonumber(state.startClipGen) or 0) + 1
	state.startClipPending = false
end

function clipboard.base(raw: any): string?
	if type(raw) ~= "string" or raw == "" or #raw > 512 then
		return nil
	end
	if string.sub(raw, 1, 1) ~= "/" then
		return nil
	end
	if string.find(raw, "[%z\1-\31\127]") or worktree.has_dotdot(raw) then
		return nil
	end
	local canon = worktree.canonical_path(raw)
	if canon == "" or canon == "/" then
		return nil
	end
	return canon
end

function clipboard.dir(): string?
	local runtime = clipboard.base(tern.getenv("XDG_RUNTIME_DIR"))
	if runtime then
		return runtime .. "/" .. clipboard.DIR_NAME
	end
	local home = clipboard.base(tern.getenv("HOME"))
	if home then
		return home .. "/.cache/" .. clipboard.DIR_NAME
	end
	return nil
end

function clipboard.exe(): string
	for _, path in clipboard.EXE_CANDIDATES do
		local ok, exists = pcall(tern.fs.exists, path)
		if ok and exists then
			return path
		end
	end
	return "wl-paste"
end

function clipboard.run(argv: { string }, opts: any, cb: (any) -> ())
	local done = false
	local function finish(result: any)
		if done then
			return
		end
		done = true
		cb(result)
	end
	local ok, err = pcall(function()
		tern.process.run(argv, opts, function(result: any)
			finish(result)
		end)
	end)
	if not ok then
		finish({ status = -1, stdout = "", stderr = "", timed_out = false, spawn_error = tostring(err) })
	end
end

function clipboard.pick_mime(raw: any): string?
	if type(raw) ~= "string" or #raw == 0 or #raw > clipboard.TYPES_MAX_BYTES then
		return nil
	end
	local available: { [string]: boolean } = {}
	for line in string.gmatch(raw, "[^\r\n]+") do
		local value = string.lower(util.trim(line))
		if value ~= "" and #value <= 128 then
			available[value] = true
		end
	end
	for _, mime in clipboard.MIME_ORDER do
		if available[mime] then
			return mime
		end
	end
	return nil
end

function clipboard.filename(dir: string, ext: string): string
	local now = os.time()
	for _ = 1, 1000 do
		clipboard.seq += 1
		local path = dir .. "/clipboard-" .. tostring(now) .. "-" .. tostring(clipboard.seq) .. "." .. ext
		local ok, exists = pcall(tern.fs.exists, path)
		if not ok or not exists then
			return path
		end
	end
	clipboard.seq += 1
	return dir .. "/clipboard-" .. tostring(now) .. "-" .. tostring(clipboard.seq) .. "." .. ext
end

function clipboard.live(state: State, gen: number): boolean
	if (tonumber(state.startClipGen) or 0) ~= gen then
		return false
	end
	if state.mode ~= "start" or (state.startMode or "worktree") ~= "worktree" then
		return false
	end
	return alive(state)
end

function clipboard.fail(state: State, gen: number, message: string)
	if not clipboard.live(state, gen) then
		return
	end
	state.startClipPending = false
	state.startError = message
	state.cx:render()
end

function clipboard.save(state: State, gen: number, dir: string, mime: string, bytes: string)
	local ext = clipboard.EXT[mime]
	if not ext then
		clipboard.fail(state, gen, "Unsupported clipboard image type.")
		return
	end
	local path = clipboard.filename(dir, ext)
	if #path > start_page.START_IMAGE_PATH_MAX then
		clipboard.fail(state, gen, "Clipboard image path is too long.")
		return
	end
	clipboard.run(
		{ "/bin/sh", "-c", clipboard.SAVE_SCRIPT, "git-tasks-paste", dir, path },
		{ timeout_ms = clipboard.SAVE_TIMEOUT_MS, stdin = bytes },
		function(result: any)
			if not clipboard.live(state, gen) then
				return
			end
			state.startClipPending = false
			if result.spawn_error then
				state.startError = "Could not save the clipboard image to a private temp file."
				state.cx:render()
				return
			end
			if result.timed_out then
				state.startError = "Timed out saving the clipboard image."
				state.cx:render()
				return
			end
			if result.status ~= 0 then
				if result.status == 42 or result.status == 44 then
					state.startError = "Clipboard paste temp path is not a private regular file."
				else
					state.startError = "Could not save the clipboard image to a private temp file."
				end
				state.cx:render()
				return
			end
			local entry, _ = start_page.validate_start_image(path)
			if not entry or entry.size ~= #bytes then
				pcall(tern.fs.remove, path)
				state.startError = "Could not verify the saved clipboard image."
				state.cx:render()
				return
			end
			if not clipboard.attach_entries(state, { entry }) then
				pcall(tern.fs.remove, path)
			end
			state.cx:render()
		end
	)
end

function clipboard.read(state: State, gen: number, dir: string, mime: string)
	local exe = clipboard.exe()
	clipboard.run(
		{ exe, "--no-newline", "--type", mime },
		{ timeout_ms = clipboard.READ_TIMEOUT_MS },
		function(result: any)
			if not clipboard.live(state, gen) then
				return
			end
			if result.spawn_error then
				clipboard.fail(state, gen, "Clipboard image paste needs wl-paste (wl-clipboard). Install it or paste an image file path in New worktree mode.")
				return
			end
			if result.timed_out then
				clipboard.fail(state, gen, "Timed out reading the clipboard image.")
				return
			end
			if result.status ~= 0 then
				clipboard.fail(state, gen, "Could not read the clipboard image.")
				return
			end
			local bytes = if type(result.stdout) == "string" then result.stdout else ""
			if #bytes == 0 then
				clipboard.fail(state, gen, "Clipboard image is empty.")
				return
			end
			if #bytes > start_page.START_IMAGE_MAX_BYTES then
				clipboard.fail(state, gen, "Clipboard image is larger than 10 MB.")
				return
			end
			if start_image_sniff(bytes) ~= mime then
				clipboard.fail(state, gen, "Clipboard image data does not match its declared PNG, JPEG, GIF or WebP type.")
				return
			end
			clipboard.save(state, gen, dir, mime, bytes)
		end
	)
end

function start_page.start_images(state: State): { any }
	if type(state.startImages) ~= "table" then
		state.startImages = {}
	end
	return state.startImages
end

function start_page.validate_start_image(raw: any): (any?, string?)
	if type(raw) ~= "string" or raw == "" then
		return nil, "Image path is empty."
	end
	if #raw > start_page.START_IMAGE_PATH_MAX then
		return nil, "Image path is too long."
	end
	if utf8.len(raw) == nil then
		return nil, "Image path must be valid UTF-8."
	end
	if string.find(raw, "[%z\1-\31\127]") then
		return nil, "Image path contains control characters."
	end
	if util.safe_text(raw, true) ~= raw then
		return nil, "Image path contains unsupported characters."
	end
	if worktree.has_dotdot(raw) then
		return nil, "Image path cannot contain '..'."
	end
	if string.sub(raw, 1, 1) ~= "/" then
		return nil, "Image paths must be absolute."
	end
	local path = worktree.canonical_path(raw)
	if path == "" or path == "/" then
		return nil, "Image path is not a file."
	end
	local _, expected_mime = start_image_ext(path)
	if not expected_mime then
		return nil, "Only PNG, JPEG, GIF and WebP images are supported."
	end
	local name = start_image_display_name(path)
	if not tern.fs.exists(path) then
		return nil, "Image file not found: " .. name
	end
	local ok, bytes = pcall(tern.fs.read, path, start_page.START_IMAGE_MAX_BYTES + 1)
	if not ok or type(bytes) ~= "string" then
		return nil, "Could not read image " .. name .. " (regular file up to 10 MB required)."
	end
	if #bytes > start_page.START_IMAGE_MAX_BYTES then
		return nil, "Image " .. name .. " is larger than 10 MB."
	end
	if #bytes == 0 then
		return nil, "Image " .. name .. " is empty."
	end
	local mime = start_image_sniff(bytes)
	if mime ~= expected_mime then
		return nil, "File is not a valid PNG, JPEG, GIF or WebP image: " .. name
	end
	return { path = path, name = name, mime = mime, size = #bytes }, nil
end

function start_page.start_image_remove(state: State, id: any): boolean
	if type(id) ~= "string" or id == "" then
		return false
	end
	local images = start_page.start_images(state)
	for i, image in images do
		if type(image) == "table" and image.id == id then
			table.remove(images, i)
			state.startError = nil
			return true
		end
	end
	return false
end

-- Returns true when the paste was consumed as an image attachment or an
-- explanation; false lets ordinary prompt text paste through unchanged.
function start_page.start_paste_image(state: State, raw: any): boolean
	local text = if type(raw) == "string" then raw else ""
	if text == "" then
		if (state.startMode or "worktree") ~= "worktree" then
			state.startError = "Images can only be attached in New worktree mode."
			return true
		end
		if #start_page.start_images(state) >= start_page.START_IMAGE_MAX then
			state.startError = "You can attach up to " .. tostring(start_page.START_IMAGE_MAX) .. " images."
			return true
		end
		if state.startClipPending then
			return true
		end
		if (tern.getenv("WAYLAND_DISPLAY") or "") == "" then
			state.startError = "Clipboard image paste needs a Wayland session (WAYLAND_DISPLAY is not set). Save the image to a file and paste its path in New worktree mode."
			return true
		end
		local dir = clipboard.dir()
		if not dir then
			state.startError = "Clipboard image paste needs XDG_RUNTIME_DIR or HOME for a private temp file."
			return true
		end
		clipboard.cancel(state)
		local gen = tonumber(state.startClipGen) or 0
		state.startClipPending = true
		state.startError = nil
		local exe = clipboard.exe()
		clipboard.run(
			{ exe, "--list-types" },
			{ timeout_ms = clipboard.TYPES_TIMEOUT_MS },
			function(result: any)
				if not clipboard.live(state, gen) then
					return
				end
				if result.spawn_error then
					clipboard.fail(state, gen, "Clipboard image paste needs wl-paste (wl-clipboard). Install it or paste an image file path in New worktree mode.")
					return
				end
				if result.timed_out then
					clipboard.fail(state, gen, "Timed out listing clipboard types.")
					return
				end
				if result.status ~= 0 then
					clipboard.fail(state, gen, "Could not list clipboard types.")
					return
				end
				local types = if type(result.stdout) == "string" then result.stdout else ""
				if #types > clipboard.TYPES_MAX_BYTES then
					clipboard.fail(state, gen, "Clipboard type list is too large.")
					return
				end
				local mime = clipboard.pick_mime(types)
				if not mime then
					clipboard.fail(state, gen, "Clipboard does not contain a supported image (PNG, JPEG, GIF or WebP).")
					return
				end
				clipboard.read(state, gen, dir, mime)
			end
		)
		return true
	end
	if #text > start_page.START_PASTE_TEXT_MAX then
		local first = string.match(text, "^%s*(%S)") or ""
		if first == "/" or first == "'" or first == "\"" then
			state.startError = "Pasted image paths are too long."
			return true
		end
		return false
	end
	local candidates = start_image_candidates(text)
	if not candidates then
		return false
	end
	if (state.startMode or "worktree") ~= "worktree" then
		state.startError = "Images can only be attached in New worktree mode."
		return true
	end
	if #candidates > start_page.START_IMAGE_MAX then
		state.startError = "You can attach up to " .. tostring(start_page.START_IMAGE_MAX) .. " images."
		return true
	end
	local entries: { any } = {}
	for _, candidate in candidates do
		local entry, err = start_page.validate_start_image(candidate)
		if not entry then
			state.startError = err
			return true
		end
		table.insert(entries, entry)
	end
	clipboard.attach_entries(state, entries)
	return true
end

function start_page.start_clone_entries(state: State): { { repo: string, path: string } }
	local out: { { repo: string, path: string } } = {}
	if type(state.startCloneList) == "table" then
		for _, c in state.startCloneList do
			if type(c) == "table" and type(c.repo) == "string" and type(c.path) == "string" then
				table.insert(out, { repo = c.repo, path = c.path })
			end
		end
	end
	return out
end

function start_page.compute_recent_repos(state: State): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(repo: any)
		if type(repo) ~= "string" or #repo > 200 or repo == "No project" or not util.repo_ok(repo) then
			return
		end
		local key = string.lower(repo)
		if seen[key] then
			return
		end
		seen[key] = true
		table.insert(out, repo)
	end
	-- 1. Live open pane repositories, matched through worktree metadata
	--    (worktree path or repoRoot) and local clone paths.
	local meta_map = worktree.read_meta_map()
	local aliases = worktree.read_alias_map()
	local clone_paths: { { path: string, repo: string } } = {}
	for _, c in start_page.start_clone_entries(state) do
		local path = worktree.canonical_path(c.path)
		if path ~= "" then
			table.insert(clone_paths, { path = path, repo = c.repo })
		end
	end
	if #clone_paths == 0 and type(state.startClones) == "table" then
		for key, path in state.startClones do
			if type(path) == "string" and path ~= "" then
				local canonical = worktree.canonical_path(path)
				if canonical ~= "" then
					table.insert(clone_paths, { path = canonical, repo = tostring(key) })
				end
			end
		end
	end
	local ok_panes, panes = pcall(function()
		return tern.pane.list()
	end)
	if ok_panes and type(panes) == "table" then
		for _, pane in panes do
			if type(pane) == "table" then
				local program = tostring(pane.program or "")
				local title = tostring(pane.title or "")
				local skip = program == "git-tasks.start" or title == "Git Tasks · start"
				local cwd = worktree.canonical_path(pane.cwd)
				if not skip and cwd ~= "" then
					local resolved = worktree.resolve_alias_path(cwd, aliases)
					local meta = meta_map[resolved] or meta_map[cwd]
					if type(meta) == "table" and type(meta.repo) == "string" then
						add(meta.repo)
					else
						local best_depth, best_repo = -1, nil
						for path, m in meta_map do
							if type(m) == "table" and type(m.repo) == "string" then
								local root = if type(m.repoRoot) == "string" then worktree.canonical_path(m.repoRoot) else ""
								local path_match = resolved == path or string.sub(resolved, 1, #path + 1) == path .. "/"
								local root_match = root ~= "" and (resolved == root or string.sub(resolved, 1, #root + 1) == root .. "/")
								local depth = if path_match then #path elseif root_match then #root else -1
								if depth > best_depth then
									best_depth, best_repo = depth, m.repo
								end
							end
						end
						for _, c in clone_paths do
							local match = resolved == c.path or string.sub(resolved, 1, #c.path + 1) == c.path .. "/"
							if match and #c.path > best_depth then
								best_depth, best_repo = #c.path, c.repo
							end
						end
						if best_repo ~= nil then
							add(best_repo)
						end
					end
				end
			end
		end
	end
	-- 2. Persisted recent history.
	for _, repo in start_page.load_recent_repos() do
		add(repo)
	end
	-- 3. Worktree metadata and settled threads, newest first.
	local ranked: { { repo: string, at: number } } = {}
	for _, entry in worktree.entries() do
		local m = entry.meta
		if type(m) == "table" and type(m.repo) == "string" then
			local at = math.max(tonumber(m.settledAt) or 0, tonumber(m.createdAt) or 0)
			table.insert(ranked, { repo = m.repo, at = at })
		end
	end
	for _, rec in worktree.read_settled_entries() do
		if type(rec) == "table" and type(rec.repo) == "string" then
			local at = math.max(tonumber(rec.settledAt) or 0, tonumber(rec.createdAt) or 0)
			table.insert(ranked, { repo = rec.repo, at = at })
		end
	end
	table.sort(ranked, function(a, b)
		if a.at ~= b.at then
			return a.at > b.at
		end
		return a.repo < b.repo
	end)
	for _, item in ranked do
		add(item.repo)
		if #out >= start_page.RECENT_REPOS_MAX then
			break
		end
	end
	while #out > start_page.RECENT_REPOS_MAX do
		table.remove(out)
	end
	return out
end

function start_page.refresh_recent_repos(state: State): { string }
	state.recentRepos = start_page.compute_recent_repos(state)
	return state.recentRepos
end

function start_page.record_recent_repo(state: State, repo: any)
	if type(repo) ~= "string" or repo == "No project" or not util.repo_ok(repo) then
		return
	end
	local next_list = util.push_recent_repo(start_page.load_recent_repos(), repo, start_page.RECENT_REPOS_MAX)
	start_page.save_recent_repos(next_list)
	start_page.refresh_recent_repos(state)
end

function start_page.start_default_repo(state: State): string
	if type(state.recentRepos) == "table" then
		for _, r in state.recentRepos do
			if type(r) == "string" and r ~= "" and util.repo_ok(r) then
				return r
			end
		end
	end
	if type(state.repos) == "table" then
		for _, r in state.repos do
			if type(r) == "string" and r ~= "" and util.repo_ok(r) then
				return r
			end
		end
	end
	for _, c in start_page.start_clone_entries(state) do
		if util.repo_ok(c.repo) then
			return c.repo
		end
	end
	return ""
end

function start_page.start_refresh(state: State)
	start_page.refresh_recent_repos(state)
	if not state.startRepoChosen then
		state.startRepo = start_page.start_default_repo(state)
		return
	end
	local known = start_page.start_repo_known(state, state.startRepo)
	if known then
		state.startRepo = known
	else
		state.startRepo = start_page.start_default_repo(state)
	end
end


-- Host-side widget data: the count of open items from the last load.
local widget_data = { loaded = false, count = 0, repos = 0, error = nil }

local function publish_widget(state: State)
	if state.filter.kind == "worktree" then
		return
	end
	local count = 0
	local loaded = false
	for _, it in (state.items or {}) do
		if it.kind ~= "worktree" then
			loaded = true
			if it.state == "OPEN" then
				count += 1
			end
		end
	end
	widget_data.loaded = loaded and #state.repos > 0
	widget_data.count = count
	widget_data.repos = #state.repos
	widget_data.error = if state.filter.kind ~= "worktree" and state.itemsError and not loaded then tostring(state.itemsError.text or "error") else nil
	tern.chrome.refresh()
end

tern.chrome.widget("open", {
	name = "Git Tasks",
	description = "Open issues and PRs across selected repositories",
	icon = "list",
	render = function()
		if widget_data.error and not widget_data.loaded then
			return {
				text = "tasks!",
				tone = "error",
				title = widget_data.error,
				command = "plugin.git-tasks.open",
			}
		end
		if not widget_data.loaded then
			return nil
		end
		return {
			text = tostring(widget_data.count) .. " open",
			tone = if widget_data.count > 0 then "accent" else "muted",
			title = string.format("%d open across %d repositories", widget_data.count, widget_data.repos),
			command = "plugin.git-tasks.open",
		}
	end,
})

local function visible(state: State): { any }
	return views.visible(state)
end

local function sync_selection(state: State)
	local vis = visible(state)
	if #vis == 0 then
		state.selectedKey = nil
		return
	end
	for _, it in vis do
		if util.item_key(it) == state.selectedKey then
			return
		end
	end
	state.selectedKey = util.item_key(vis[1])
end

local function find_visible_item(state: State, key: string?): any
	if key == nil then
		return nil
	end
	for _, it in visible(state) do
		if util.item_key(it) == key then
			return it
		end
	end
	return nil
end

local function find_item_by_token(state: State, token: string): any
	for _, it in (state.items or {}) do
		if util.item_token(it) == token then
			return it
		end
	end
	for _, it in visible(state) do
		if util.item_token(it) == token then
			return it
		end
	end
	return nil
end

local function move_selection(state: State, delta: number): boolean
	local vis = visible(state)
	if #vis == 0 then
		return false
	end
	local index = 0
	for i, it in vis do
		if util.item_key(it) == state.selectedKey then
			index = i
			break
		end
	end
	if index == 0 then
		index = 1
	end
	local target = math.clamp(index + delta, 1, #vis)
	state.selectedKey = util.item_key(vis[target])
	return true
end

local function update_field_after_change(state: State, field: string)
	if field == "query" or field == "pickerQuery" then
		if field == "query" then
			state.selectedKey = nil
			sync_selection(state)
		else
			local vis = views.picker_visible(state)
			local kept = false
			for _, r in vis do
				if r.repo == state.pickerSelected then
					kept = true
					break
				end
			end
			if not kept then
				state.pickerSelected = if vis[1] then vis[1].repo else nil
			end
		end
	elseif field == "settingsRepos" or field == "settingsRoots" or field == "settingsAgent" then
		state.settingsSaved = false
		state.settingsDirty = true
	elseif field == "setupBranch" or field == "setupSkill" or field == "setupTarget" then
		state.setupError = nil
	elseif field == "newWorktreeNote" then
		state.nwError = nil
	elseif field == "newRepoName" then
		state.nrError = nil
	elseif field == "renameText" then
		state.renameError = nil
	elseif field == "startPrompt" then
		state.startError = nil
	end
end

local function get_field_text(state: State, field: string): string
	if field == "query" then
		return state.query
	elseif field == "comment" then
		return state.comment
	elseif field == "settingsRepos" then
		return state.settingsReposText
	elseif field == "settingsRoots" then
		return state.settingsRootsText
	elseif field == "settingsAgent" then
		return state.settingsAgentText
	elseif field == "setupBranch" then
		return state.setupBranch
	elseif field == "setupSkill" then
		return state.setupSkill
	elseif field == "setupTarget" then
		return state.setupTarget
	elseif field == "pickerQuery" then
		return state.pickerQuery
	elseif field == "newWorktreeNote" then
		return state.nwNote or ""
	elseif field == "renameText" then
		return state.renameText or ""
	elseif field == "newRepoName" then
		return state.nrName or ""
	elseif field == "startPrompt" then
		return state.startPrompt or ""
	end
	return ""
end

local function set_field_text(state: State, field: string, value: string)
	if field == "query" then
		state.query = value
	elseif field == "comment" then
		state.comment = value
	elseif field == "settingsRepos" then
		state.settingsReposText = value
	elseif field == "settingsRoots" then
		state.settingsRootsText = value
	elseif field == "settingsAgent" then
		state.settingsAgentText = value
	elseif field == "setupBranch" then
		state.setupBranch = value
	elseif field == "setupSkill" then
		state.setupSkill = value
	elseif field == "setupTarget" then
		state.setupTarget = value
	elseif field == "pickerQuery" then
		state.pickerQuery = value
	elseif field == "newWorktreeNote" then
		state.nwNote = value
	elseif field == "renameText" then
		state.renameText = value
	elseif field == "newRepoName" then
		state.nrName = value
	elseif field == "startPrompt" then
		state.startPrompt = value
	end
end

local function focus_field(state: State, cx: BlockCx, name: string?)
	state.focus = name
	local id = if name then FIELD_IDS[name] else nil
	if id then
		cx:frame({ { "focus", id } })
	else
		cx:frame({ { "focus", tern.json.null } })
	end
end

local function remove_last_char(s: string): string
	if s == "" then
		return ""
	end
	-- Find the start of the last UTF-8 sequence; a stray continuation byte
	-- must be dropped without also deleting the valid character before it.
	local start = #s
	local steps = 0
	while start > 1 and steps < 3 do
		local b = string.byte(s, start) or 0
		if b >= 0x80 and b < 0xC0 then
			start -= 1
			steps += 1
		else
			break
		end
	end
	if utf8.len(string.sub(s, start)) == 1 then
		return string.sub(s, 1, start - 1)
	end
	local cut = #s
	while cut > 0 do
		local b = string.byte(s, cut) or 0
		if b >= 0x80 and b < 0xC0 then
			cut -= 1
		else
			break
		end
	end
	return string.sub(s, 1, cut)
end

local function max_len_for(field: string): number
	if field == "comment" then
		return 60000
	elseif field == "settingsRepos" then
		return 8192
	elseif field == "settingsRoots" then
		return 4096
	elseif field == "settingsAgent" then
		return 400
	elseif field == "query" or field == "pickerQuery" then
		return 200
	elseif field == "setupBranch" then
		return 120
	elseif field == "setupSkill" then
		return 64
	elseif field == "setupTarget" then
		return 400
	elseif field == "newRepoName" then
		return 100
	elseif field == "newWorktreeNote" or field == "renameText" then
		return 120
	elseif field == "startPrompt" then
		return 2000
	end
	return 4096
end

local function body_for(state: State, item: any): string?
	if state.detail and state.detailItem == item and type(state.detail.body) == "string" then
		return state.detail.body
	end
	return nil
end

-- ---------------------------------------------------------------------------
-- Worktree metadata attachment and background PR/name refresh
-- ---------------------------------------------------------------------------

local function attach_meta_to_item(item: any, meta: any)
	if not item or not meta then
		return
	end
	item.meta = meta
	item.displayName = meta.displayName
	item.prNumber = meta.prNumber
	item.prUrl = meta.prUrl
	item.prState = meta.prState
	item.cleanupDismissedKey = meta.cleanupDismissedKey
	item.settledAt = meta.settledAt
	item.settledReason = meta.settledReason
	item.nameSource = meta.nameSource
	if (not item.repoRoot or item.repoRoot == "") and meta.repoRoot ~= "" then
		item.repoRoot = meta.repoRoot
	end
	if (not item.repo or item.repo == "") and meta.repo ~= "" then
		item.repo = meta.repo
	end
end

local function adopt_worktree_items(items: any)
	local map = worktree.read_meta_map()
	local changed = false
	for _, it in (items or {}) do
		if it.kind == "worktree" then
			local key = worktree.canonical_path(it.path)
			local meta = if key ~= "" then map[key] else nil
			if not meta then
				meta = worktree.new_meta({
					repo = it.repo,
					repoRoot = it.repoRoot or "",
					displayName = tostring(it.branch or it.title or worktree.fallback_display(it.repo)),
					nameSource = "auto",
					provisionalBranch = false,
					createdAt = os.time(),
				})
				if key ~= "" then
					map[key] = meta
					changed = true
				end
			end
			attach_meta_to_item(it, meta)
		end
	end
	if changed then
		worktree.write_meta_map(map)
	end
end

local function reconcile_settled()
	worktree.reconcile_settled_archive()
end

local function sync_attached_meta(state: State, path: string, meta: any)
	if not meta then
		return
	end
	local key = worktree.canonical_path(path)
	for _, it in (state.items or {}) do
		if it.kind == "worktree" and worktree.canonical_path(it.path or "") == key then
			attach_meta_to_item(it, meta)
		end
	end
	if type(state.detailWorktree) == "string" and worktree.canonical_path(state.detailWorktree) == key then
		state.detailWorktreeMeta = meta
	end
	if state.mode == "cleanup" and type(state.cleanupPath) == "string" and worktree.canonical_path(state.cleanupPath) == key then
		state.cleanupMeta = meta
	end
end

-- Propagates a merged/closed PR state into worktree metadata for the
-- detail worktree and any worktree item tracking that PR number, so the
-- sidebar branch panel (which reads metadata every poll) hears about a
-- merge done from the Git Tasks pane.
local function sync_pr_state_to_worktree_meta(state: State, item: any, pr_state: any)
	if not item or type(item.number) ~= "number" or item.number <= 0 then
		return
	end
	local st = worktree.parse_pr_state(pr_state)
	if st == nil or st == "" then
		return
	end
	local paths: { [string]: boolean } = {}
	if type(state.detailWorktree) == "string" and state.detailWorktree ~= "" then
		paths[state.detailWorktree] = true
	end
	for _, it in (state.items or {}) do
		if it.kind == "worktree" and it.prNumber == item.number and type(it.path) == "string" and it.path ~= "" then
			paths[it.path] = true
		end
	end
	local payload: any = {
		number = item.number,
		state = st,
		title = item.title,
		url = item.url,
	}
	if type(item.headRefName) == "string" and item.headRefName ~= "" then
		payload.headRefName = item.headRefName
	end
	for path in paths do
		if worktree.get_meta(path) ~= nil then
			local ok, updated = pcall(function()
				return worktree.apply_pr_sync(path, payload, function(): boolean
					return alive(state)
				end)
			end)
			if ok and updated then
				sync_attached_meta(state, path, updated)
			end
		end
	end
end

-- ---------------------------------------------------------------------------
-- Bounded, sanitized per-view-bucket item cache
-- ---------------------------------------------------------------------------

local function current_bucket(state: State): string
	return util.view_bucket(state.filter)
end

local ALLOWED_ITEM_STATES: { [string]: boolean } = { OPEN = true, CLOSED = true, MERGED = true }

local function allowed_repo_set(repos: any): { [string]: boolean }
	local set: { [string]: boolean } = {}
	if type(repos) == "table" then
		for _, r in repos do
			if util.repo_ok(r) then
				set[r] = true
			end
		end
	end
	return set
end

local function repo_is_allowed(allowed: any, repo: any): boolean
	return type(allowed) == "table" and type(repo) == "string" and allowed[repo] == true
end

local function bounded_array_len(value: any, max: number): number?
	if type(value) ~= "table" then
		return nil
	end
	local count = 0
	for k in pairs(value) do
		if type(k) ~= "number" or k ~= math.floor(k) or k < 1 or k > max then
			return nil
		end
		count += 1
	end
	if count > 0 then
		for i = 1, count do
			if value[i] == nil then
				return nil
			end
		end
	end
	return count
end

local function under_byte_cap(value: any, max_codepoints: number): boolean
	return type(value) ~= "string" or #value <= max_codepoints * 4
end

local function cache_entry_fresh(entry: any, now: number?): boolean
	if type(entry) ~= "table" or type(entry.savedAt) ~= "number" then
		return false
	end
	local age = (now or os.time()) - entry.savedAt
	return age >= 0 and age < ITEMS_CACHE_FRESH_S
end

local function sanitize_cached_item(raw: any, bucket: string, allowed_repos: any): any?
	if not ITEMS_CACHE_BUCKET[bucket] or type(raw) ~= "table" then
		return nil
	end
	if bucket == "worktree" then
		if raw.kind ~= "worktree" then
			return nil
		end
		local path = raw.path
		if type(path) ~= "string" or not worktree.meta_key_ok(path) then
			return nil
		end
		if type(raw.branch) ~= "string" or #raw.branch > 800 then
			return nil
		end
		local branch = util.safe_text(raw.branch, 200)
		if branch == "" then
			return nil
		end
		if raw.title ~= nil and (type(raw.title) ~= "string" or #raw.title > 1200) then
			return nil
		end
		if raw.headRefName ~= nil and (type(raw.headRefName) ~= "string" or #raw.headRefName > 800) then
			return nil
		end
		if raw.baseRefName ~= nil and (type(raw.baseRefName) ~= "string" or #raw.baseRefName > 800) then
			return nil
		end
		if type(raw.meta) ~= "table" then
			return nil
		end
		if not under_byte_cap(raw.meta.repo, 200)
			or not under_byte_cap(raw.meta.repoRoot, 1000)
			or not under_byte_cap(raw.meta.displayName, 80)
			or not under_byte_cap(raw.meta.prUrl, 500) then
			return nil
		end
		local meta = worktree.normalize_meta(raw.meta)
		if not meta then
			return nil
		end
		-- Worktree repo identity comes solely from validated metadata, never raw.repo.
		local repo = meta.repo
		if not repo_is_allowed(allowed_repos, repo) then
			return nil
		end
		local title = if type(raw.title) == "string" then util.safe_text(raw.title, 300) else ""
		local item: any = {
			kind = "worktree",
			repo = repo,
			repoRoot = meta.repoRoot,
			number = 0,
			title = if title ~= "" then title else branch,
			branch = branch,
			path = path,
			state = "OPEN",
			isDraft = false,
			author = "",
			createdAt = "",
			updatedAt = "",
			labels = {},
			url = "",
			reviewDecision = "",
			statusCheckRollup = {},
			checks = {},
			headRefName = if type(raw.headRefName) == "string" then util.safe_text(raw.headRefName, 200) else "",
			baseRefName = if type(raw.baseRefName) == "string" then util.safe_text(raw.baseRefName, 200) else "",
			isCrossRepository = false,
		}
		attach_meta_to_item(item, meta)
		return item
	end
	local kind = raw.kind
	if kind ~= "pr" and kind ~= "issue" then
		return nil
	end
	if type(raw.repo) ~= "string" or #raw.repo > 800 or not util.repo_ok(raw.repo) or not repo_is_allowed(allowed_repos, raw.repo) then
		return nil
	end
	local number = raw.number
	if type(number) ~= "number" or number ~= math.floor(number) or number <= 0 or number > 1000000000 then
		return nil
	end
	if type(raw.state) ~= "string" or #raw.state > 80 or not ALLOWED_ITEM_STATES[string.upper(raw.state)] then
		return nil
	end
	if type(raw.title) ~= "string" or #raw.title > 1200 or type(raw.author) ~= "string" or #raw.author > 400 then
		return nil
	end
	if type(raw.url) ~= "string" or #raw.url > 2000 then
		return nil
	end
	if type(raw.createdAt) ~= "string" or #raw.createdAt > 160 or type(raw.updatedAt) ~= "string" or #raw.updatedAt > 160 then
		return nil
	end
	if raw.reviewDecision ~= nil and (type(raw.reviewDecision) ~= "string" or #raw.reviewDecision > 160) then
		return nil
	end
	if raw.headRefName ~= nil and (type(raw.headRefName) ~= "string" or #raw.headRefName > 800) then
		return nil
	end
	if raw.baseRefName ~= nil and (type(raw.baseRefName) ~= "string" or #raw.baseRefName > 800) then
		return nil
	end
	if raw.isDraft ~= nil and type(raw.isDraft) ~= "boolean" then
		return nil
	end
	if raw.isCrossRepository ~= nil and type(raw.isCrossRepository) ~= "boolean" then
		return nil
	end
	local label_count = bounded_array_len(raw.labels, 50)
	if not label_count then
		return nil
	end
	for i = 1, label_count do
		local l = raw.labels[i]
		if type(l) ~= "string" or #l > 400 then
			return nil
		end
	end
	local raw_checks = if raw.statusCheckRollup ~= nil then raw.statusCheckRollup else raw.checks
	local check_count = bounded_array_len(raw_checks, 100)
	if not check_count then
		return nil
	end
	for i = 1, check_count do
		local c = raw_checks[i]
		if type(c) ~= "table" then
			return nil
		end
		if c.name ~= nil and (type(c.name) ~= "string" or #c.name > 400) then
			return nil
		end
		if c.conclusion ~= nil and (type(c.conclusion) ~= "string" or #c.conclusion > 160) then
			return nil
		end
		if c.status ~= nil and (type(c.status) ~= "string" or #c.status > 160) then
			return nil
		end
	end
	return gh.normalize_row(raw.repo, raw, kind)
end

local function sanitize_cache_entry(raw: any, bucket: string, repos_key: string, allowed_repos: any, now: number?): any?
	if not ITEMS_CACHE_BUCKET[bucket] or type(raw) ~= "table" then
		return nil
	end
	if raw.reposKey ~= repos_key then
		return nil
	end
	local saved_at = raw.savedAt
	local current = now or os.time()
	if type(saved_at) ~= "number" or saved_at ~= saved_at or saved_at == math.huge or saved_at == -math.huge
		or saved_at < 0 or saved_at > current + CACHE_FUTURE_SKEW_S then
		return nil
	end
	local raw_items = raw.items
	local n = bounded_array_len(raw_items, ITEMS_CACHE_MAX)
	if not n then
		return nil
	end
	local items: { any } = {}
	local seen: { [string]: boolean } = {}
	for i = 1, n do
		local clean = sanitize_cached_item(raw_items[i], bucket, allowed_repos)
		if not clean then
			return nil
		end
		local key = if clean.kind == "worktree"
			then "worktree:" .. clean.repo .. ":" .. tostring(clean.path)
			else tostring(clean.kind) .. ":" .. clean.repo .. ":" .. tostring(clean.number)
		if not seen[key] then
			seen[key] = true
			table.insert(items, clean)
		end
	end
	return { savedAt = saved_at, reposKey = raw.reposKey, items = items }
end

local function load_items_cache(repos_key: string, allowed_repos: any): { [string]: any }
	local map: { [string]: any } = {}
	local ok, raw = pcall(function()
		return tern.kv.get(ITEMS_CACHE_KEY)
	end)
	if not ok or type(raw) ~= "table" then
		return map
	end
	local now = os.time()
	for _, bucket in util.ITEMS_CACHE_BUCKETS do
		local entry = raw[bucket]
		if entry ~= nil then
			local clean = sanitize_cache_entry(entry, bucket, repos_key, allowed_repos, now)
			if clean then
				map[bucket] = clean
			end
		end
	end
	return map
end

local function find_cached_bucket(state: State, bucket: string): any?
	if not ITEMS_CACHE_BUCKET[bucket] then
		return nil
	end
	if type(state.itemsCache) ~= "table" then
		return nil
	end
	local entry = state.itemsCache[bucket]
	if type(entry) ~= "table" then
		return nil
	end
	if entry.reposKey ~= util.repos_signature(state.repos) then
		return nil
	end
	local saved = entry.savedAt
	local now = os.time()
	if type(saved) ~= "number" or saved ~= saved or saved == math.huge or saved == -math.huge
		or saved < 0 or saved > now + CACHE_FUTURE_SKEW_S then
		return nil
	end
	if type(entry.items) ~= "table" then
		return nil
	end
	local allowed = allowed_repo_set(state.repos)
	for _, it in entry.items do
		if type(it) ~= "table" or not repo_is_allowed(allowed, it.repo) then
			return nil
		end
	end
	return entry
end

local function persist_bucket(state: State, bucket: string, items: any, saved_at: number?)
	if not ITEMS_CACHE_BUCKET[bucket] then
		return
	end
	local allowed = allowed_repo_set(state.repos)
	local clean_items: { any } = {}
	local limit = math.min(#(items or {}), ITEMS_CACHE_MAX)
	for i = 1, limit do
		local clean = sanitize_cached_item(items[i], bucket, allowed)
		if clean then
			table.insert(clean_items, clean)
		end
	end
	local sig = util.repos_signature(state.repos)
	local entry = { savedAt = saved_at or os.time(), reposKey = sig, items = clean_items }
	local map: { [string]: any } = {}
	if type(state.itemsCache) == "table" then
		for _, b in util.ITEMS_CACHE_BUCKETS do
			local e = state.itemsCache[b]
			if type(e) == "table" and e.reposKey == sig and type(e.savedAt) == "number" and type(e.items) == "table" then
				map[b] = e
			end
		end
	end
	map[bucket] = entry
	state.itemsCache = map
	tern.kv.set(ITEMS_CACHE_KEY, map)
end

local function rate_limit_delay(reset: number?): number
	local delay = RATE_LIMIT_RETRY_MS
	if type(reset) == "number" and reset == reset and reset ~= math.huge and reset ~= -math.huge then
		local wait_s = reset - os.time()
		if wait_s > 0 then
			delay = math.clamp((wait_s + 5) * 1000, RATE_LIMIT_MIN_MS, RATE_LIMIT_MAX_MS)
		end
	end
	return delay
end

local refresh_worktree_meta_batch: (State, any) -> ()
local refresh_worktree_meta_single: (State, string, any) -> ()

function refresh_worktree_meta_batch(state: State, opts: any)
	if state.retired then
		return
	end
	sync_shared_scope()
	local o = opts or {}
	local tasks = {}
	for _, entry in worktree.entries() do
		if not o.paths or o.paths[entry.path] then
			table.insert(tasks, entry)
		end
	end
	if #tasks == 0 then
		return
	end
	state.wtMetaGen += 1
	local gen = state.wtMetaGen
	local guard = function(): boolean
		return alive(state) and state.wtMetaGen == gen
	end
	local remaining = #tasks
	local finished = false
	local function done_one()
		remaining -= 1
		if remaining <= 0 and not finished then
			finished = true
			if alive(state) and state.wtMetaGen == gen then
				state.cx:render()
			end
		end
	end
	local now = os.time()
	for _, entry in tasks do
		local check_pr = o.check_pr == true
		if check_pr and o.force_pr ~= true then
			local key = worktree.canonical_path(entry.path)
			if key ~= "" then
				if now - (worktree_pr_checked[key] or 0) < 5 * 60 then
					check_pr = false
				else
					worktree_pr_checked[key] = now
				end
			end
		end
		worktree.inspect_and_update(entry.path, {
			pr_items = o.pr_items,
			check_pr = check_pr,
			reset_auto = type(o.reset_auto_paths) == "table" and o.reset_auto_paths[entry.path] == true,
			guard = guard,
		}, function(meta: any, _err: string?)
			if not alive(state) or state.wtMetaGen ~= gen then
				return
			end
			if meta then
				sync_attached_meta(state, entry.path, meta)
			end
			done_one()
		end)
	end
end

function refresh_worktree_meta_single(state: State, path: string, opts: any)
	if state.retired then
		return
	end
	state.wtMetaGen += 1
	local gen = state.wtMetaGen
	local guard = function(): boolean
		return alive(state) and state.wtMetaGen == gen
	end
	local o = opts or {}
	worktree.inspect_and_update(path, {
		pr = o.pr,
		pr_items = o.pr_items,
		check_pr = o.check_pr == true,
		branch = o.branch,
		upstream = o.upstream,
		base_ref = o.base_ref,
		reset_auto = o.reset_auto == true,
		guard = guard,
	}, function(meta: any, _err: string?)
		if not alive(state) or state.wtMetaGen ~= gen then
			return
		end
		if meta then
			sync_attached_meta(state, path, meta)
			state.cx:render()
		end
	end)
end

local arm_poll: (State, number) -> ()

local function copy_list_items(items: any): { any }
	local out: { any } = {}
	if type(items) == "table" then
		for _, it in items do
			if type(it) == "table" then
				table.insert(out, table.clone(it))
			else
				table.insert(out, it)
			end
		end
	end
	return out
end

-- One GraphQL list request is shared by every Git Tasks pane showing the same
-- repositories/filter for the poll window, so tab count does not multiply API cost.
local function fetch_list_shared(state: State, force: boolean, cb: (any, any, any) -> ()): ()
	sync_shared_scope()
	local key = util.repos_signature(state.repos) .. "|" .. current_bucket(state)
	local now = os.time()
	local cached = shared_list_cache[key]
	if not force and cached and now - cached.at < 5 * 60 then
		cb(copy_list_items(cached.items), cached.warnings, cached.fatal)
		return
	end
	local waiters = shared_list_inflight[key]
	if waiters then
		table.insert(waiters, cb)
		return
	end
	waiters = { cb }
	shared_list_inflight[key] = waiters
	gh.list_items(state.repos, state.filter.state, function(items: { any }, warnings: { string }, fatal: any)
		shared_list_inflight[key] = nil
		if not fatal then
			shared_list_cache[key] = { at = os.time(), items = copy_list_items(items), warnings = warnings, fatal = nil }
		end
		for _, fn in waiters do
			fn(copy_list_items(items), warnings, fatal)
		end
	end)
end

-- Starts or refreshes the list for the current filter.
local function refresh_list(state: State, silent: boolean, force: boolean?)
	local cx = state.cx
	reconcile_settled()
	state.listGen += 1
	local gen = state.listGen
	local repos_key = util.repos_signature(state.repos)
	local roots_key = table.concat(state.cloneRoots, "\n")
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	if not silent then
		state.err = nil
	end
	if state.filter.kind == "worktree" then
		state.itemsLoading = true
		if not silent then
			state.itemsError = nil
		end
		git.scan_worktree_items(state.cloneRoots, function(items: { any }, warnings: { string })
			if not alive(state) or state.listGen ~= gen
				or util.repos_signature(state.repos) ~= repos_key
				or table.concat(state.cloneRoots, "\n") ~= roots_key then
				return
			end
			local warning_list = warnings or {}
			if #warning_list > 0 then
				state.itemsLoading = false
				state.itemsError = { kind = "failed", text = "Could not refresh all worktrees.", detail = warning_list[1] }
				state.itemsWarnings = warning_list
				publish_widget(state)
				cx:render()
				arm_poll(state, POLL_MS)
				return
			end
			adopt_worktree_items(items)
			state.itemsLoading = false
			local bucket = "worktree"
			local had_cache = find_cached_bucket(state, bucket) ~= nil
			local had_error = state.itemsError ~= nil
			local changed = not had_cache or not util.items_equal(state.items, items)
			state.itemsWarnings = warnings
			state.itemsError = nil
			state.fetchedAt = os.time()
			if changed then
				state.items = items
				persist_bucket(state, bucket, items)
			end
			if changed or had_error then
				sync_selection(state)
				publish_widget(state)
				cx:render()
			end
			arm_poll(state, POLL_MS)
			refresh_worktree_meta_batch(state, { check_pr = true, force_pr = force == true })
		end)
		if cx and not silent then
			cx:render()
		end
		return
	end
	if #state.repos == 0 then
		local bucket = current_bucket(state)
		local had_cache = find_cached_bucket(state, bucket) ~= nil
		local changed = not had_cache or #(state.items or {}) > 0
		state.items = {}
		state.itemsLoading = false
		state.itemsError = nil
		state.itemsWarnings = {}
		state.fetchedAt = os.time()
		if changed then
			persist_bucket(state, bucket, {})
		end
		sync_selection(state)
		publish_widget(state)
		if cx and (changed or not silent) then
			cx:render()
		end
		arm_poll(state, POLL_MS)
		return
	end
	local bucket = current_bucket(state)
	state.itemsLoading = true
	if not silent then
		state.itemsError = nil
	end
	fetch_list_shared(state, force == true, function(items: { any }, warnings: { string }, fatal: any)
		if not alive(state) or state.listGen ~= gen
			or current_bucket(state) ~= bucket
			or util.repos_signature(state.repos) ~= repos_key then
			return
		end
		state.itemsLoading = false
		if fatal then
			state.itemsError = fatal
			if #(state.items or {}) == 0 then
				state.itemsWarnings = warnings
			end
			sync_selection(state)
			publish_widget(state)
			cx:render()
			if fatal.kind == "rate_limit" then
				gh.rate_limit_reset(function(reset: number?)
					if not alive(state) or state.listGen ~= gen
						or current_bucket(state) ~= bucket
						or util.repos_signature(state.repos) ~= repos_key then
						return
					end
					arm_poll(state, rate_limit_delay(reset))
				end)
			else
				arm_poll(state, POLL_MS)
			end
			return
		end
		local warning_list = warnings or {}
		if #warning_list > 0 then
			state.itemsError = { kind = "failed", text = "Could not load every repository.", detail = warning_list[1] }
			state.itemsWarnings = warning_list
			sync_selection(state)
			publish_widget(state)
			cx:render()
			arm_poll(state, POLL_MS)
			return
		end
		local had_cache = find_cached_bucket(state, bucket) ~= nil
		local had_error = state.itemsError ~= nil
		local changed = not had_cache or not util.items_equal(state.items, items)
		state.itemsError = nil
		state.itemsWarnings = warnings
		state.fetchedAt = os.time()
		if changed then
			state.items = items
			persist_bucket(state, bucket, items)
		end
		if changed or had_error then
			sync_selection(state)
			publish_widget(state)
			cx:render()
		end
		arm_poll(state, POLL_MS)
		refresh_worktree_meta_batch(state, { pr_items = items, check_pr = false })
	end)
	if cx and not silent then
		cx:render()
	end
end

arm_poll = function(state: State, delay_ms: number)
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	if state.retired then
		return
	end
	local ms = delay_ms
	if type(ms) ~= "number" or ms ~= ms or ms < 0 or ms == math.huge then
		ms = POLL_MS
	end
	state.timer = tern.timer(ms, function()
		state.timer = nil
		if not alive(state) then
			return
		end
		if state.mode == "list" then
			if not state.itemsLoading then
				-- Completion of refresh_list arms the next poll.
				refresh_list(state, true)
			end
		else
			-- Do not poll every worktree while a detail/setup screen is open.
			arm_poll(state, POLL_MS)
		end
	end)
end

-- Restores the target view bucket from cache immediately, then silently
-- refreshes only when that bucket is missing or stale.
local function switch_filter_bucket(state: State, cx: BlockCx?)
	local bucket = current_bucket(state)
	state.listGen += 1
	state.itemsLoading = false
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	local cached = find_cached_bucket(state, bucket)
	local now = os.time()
	if cached then
		state.items = table.clone(cached.items)
		state.fetchedAt = cached.savedAt
	else
		state.items = {}
		state.fetchedAt = nil
	end
	state.itemsError = nil
	state.itemsWarnings = {}
	sync_selection(state)
	publish_widget(state)
	local target = cx or state.cx
	if target then
		target:render()
	end
	local fresh = cache_entry_fresh(cached, now)
	if not fresh then
		refresh_list(state, true)
	else
		arm_poll(state, POLL_MS)
	end
end

-- Refreshes only the repository of the item affected by a detail action and
-- merges the returned slice into the current list and cache.
local function refresh_item_repo(state: State, item: any)
	if not item or not util.repo_ok(item.repo) then
		return
	end
	local bucket = current_bucket(state)
	if bucket == "worktree" then
		return
	end
	local repo = item.repo
	local in_config = false
	for _, r in state.repos do
		if r == repo then
			in_config = true
			break
		end
	end
	if not in_config then
		return
	end
	local list_state = state.filter.state
	local repos_key = util.repos_signature(state.repos)
	local gen = state.listGen
	local repo_gens = state.repoRefreshGen
	if type(repo_gens) ~= "table" then
		repo_gens = {}
		state.repoRefreshGen = repo_gens
	end
	local repo_gen = (tonumber(repo_gens[repo]) or 0) + 1
	repo_gens[repo] = repo_gen
	gh.list_items({ repo }, list_state, function(items: { any }, warnings: { string }, fatal: any)
		if not alive(state) then
			return
		end
		if state.listGen ~= gen or current_bucket(state) ~= bucket or repo_gens[repo] ~= repo_gen then
			return
		end
		if util.repos_signature(state.repos) ~= repos_key then
			return
		end
		if fatal then
			if #(state.items or {}) == 0 then
				state.itemsError = fatal
				state.cx:render()
			end
			return
		end
		local warning_list = warnings or {}
		if #warning_list > 0 then
			state.itemsError = { kind = "failed", text = "Could not refresh repository.", detail = warning_list[1] }
			state.cx:render()
			return
		end
		local merged: { any } = {}
		for _, it in (state.items or {}) do
			if it.repo ~= repo then
				table.insert(merged, it)
			end
		end
		for _, it in (items or {}) do
			table.insert(merged, it)
		end
		local changed = not util.items_equal(state.items, merged)
		state.itemsError = nil
		state.items = merged
		persist_bucket(state, bucket, merged)
		state.fetchedAt = os.time()
		if changed then
			sync_selection(state)
			publish_widget(state)
			state.cx:render()
		end
	end)
end

-- Updates the detail item with fields returned by gh view.
local function merge_detail_into_item(item: any, detail: any)
	if not item or not detail then
		return
	end
	if detail.title and detail.title ~= "" then
		item.title = detail.title
	end
	if detail.state and detail.state ~= "" then
		item.state = detail.state
	end
	item.isDraft = detail.isDraft == true
	if detail.author and detail.author ~= "" then
		item.author = detail.author
	end
	if detail.createdAt and detail.createdAt ~= "" then
		item.createdAt = detail.createdAt
	end
	if detail.updatedAt and detail.updatedAt ~= "" then
		item.updatedAt = detail.updatedAt
	end
	if detail.url and detail.url ~= "" then
		item.url = detail.url
	end
	if type(detail.labels) == "table" then
		item.labels = detail.labels
	end
	if detail.reviewDecision and detail.reviewDecision ~= "" then
		item.reviewDecision = detail.reviewDecision
	end
	if type(detail.checks) == "table" then
		item.checks = detail.checks
		item.statusCheckRollup = detail.checks
	end
	if detail.baseRefName and detail.baseRefName ~= "" then
		item.baseRefName = detail.baseRefName
	end
	if detail.headRefName and detail.headRefName ~= "" then
		item.headRefName = detail.headRefName
	end
	item.isCrossRepository = detail.isCrossRepository == true
end

local fetch_detail: (State, any) -> ()

function fetch_detail(state: State, item: any)
	local cx = state.cx
	state.detailGen += 1
	local gen = state.detailGen
	state.detailLoading = true
	state.detailError = nil
	gh.view_item(item, function(detail: any, err: string?)
		if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
			return
		end
		state.detailLoading = false
		if err then
			state.detailError = err
		else
			state.detail = detail
			state.detailError = nil
			merge_detail_into_item(item, detail)
		end
		cx:render()
	end)
end

local load_checkout: (State, any, string, number) -> ()

function load_checkout(state: State, item: any, path: string, gen: number)
	state.detailCheckoutLoading = true
	state.detailCheckout = nil
	state.detailCheckoutPr = nil
	git.checkout_state(path, item, function(st: any)
		if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item or state.mode ~= "detail" then
			return
		end
		local function finish(pr: any)
			if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item or state.mode ~= "detail" then
				return
			end
			state.detailCheckout = st
			state.detailCheckoutPr = pr
			state.detailCheckoutLoading = false
			state.cx:render()
			if st.isGit and st.branch ~= "" then
				refresh_worktree_meta_single(state, path, { pr = pr, branch = st.branch, check_pr = false })
			end
		end
		if st.isGit and st.branch ~= "" then
			gh.pr_for_branch(item.repo, st.branch, function(pr: any)
				if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item or state.mode ~= "detail" then
					return
				end
				if not pr and item.kind == "pr" and item.state == "OPEN" then
					pr = { number = item.number, url = item.url, title = item.title, state = "OPEN" }
				end
				finish(pr)
			end)
		else
			finish(nil)
		end
	end)
end

local check_detail_worktree: (State, any) -> ()

function check_detail_worktree(state: State, item: any)
	local cx = state.cx
	local gen = state.detailGen
	state.detailWorktree = nil
	state.detailWorktreeMeta = nil
	state.detailCloneRoot = nil
	state.detailCheckout = nil
	state.detailCheckoutPr = nil
	state.detailCheckoutLoading = false
	git.check_worktree(item, state.cloneRoots, function(res: any)
		if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
			return
		end
		state.detailWorktree = res.path or false
		state.detailCloneRoot = res.cloneRoot
		if res.path then
			local branch = ""
			for _, e in (res.entries or {}) do
				if e.path == res.path then
					branch = tostring(e.branch or "")
					break
				end
			end
			local meta = worktree.ensure_meta(res.path, {
				repo = item.repo,
				repoRoot = res.cloneRoot or "",
				displayName = if branch ~= "" then branch else worktree.initial_display_name("", item.repo),
				nameSource = "auto",
				provisionalBranch = false,
			})
			state.detailWorktreeMeta = meta
			load_checkout(state, item, res.path, gen)
		end
		cx:render()
	end)
end

local function open_detail(state: State, item: any)
	local cx = state.cx
	start_page.record_recent_repo(state, item and item.repo)
	state.mode = "detail"
	state.returnMode = "detail"
	state.detailItem = item
	state.detail = nil
	state.detailError = nil
	state.detailLoading = true
	state.pendingApprove = false
	state.pendingMerge = nil
	state.comment = ""
	state.err = nil
	state.busy = false
	state.focus = nil
	state.detailWorktree = nil
	state.detailWorktreeMeta = nil
	state.detailCloneRoot = nil
	state.detailCheckout = nil
	state.detailCheckoutPr = nil
	state.detailCheckoutLoading = false
	cx:frame({ { "focus", tern.json.null } })
	fetch_detail(state, item)
	check_detail_worktree(state, item)
	cx:render()
end

local function reload_detail(state: State)
	local item = state.detailItem
	if not item then
		return
	end
	fetch_detail(state, item)
	check_detail_worktree(state, item)
end

local function queue_pending_entry(path: string, payload: { [string]: any })
	local pending = tern.kv.get("pendingOpen")
	if type(pending) ~= "table" then
		pending = {}
	end
	if type(payload.prompt) == "string" then
		local clean_prompt = util.safe_text(payload.prompt, true)
		payload.prompt = if #clean_prompt > 16384 then util.truncate_utf8(clean_prompt, 16384) else clean_prompt
	else
		payload.prompt = ""
	end
	payload.provider = providers.normalize_id(payload.provider)
	payload.model = providers.normalize_model(payload.provider, payload.model)
	local now = os.time()
	local queued = util.pending_open_prune(pending, now)
	if #queued >= util.PENDING_OPEN_MAX then
		table.sort(queued, function(a: { key: string, at: number }, b: { key: string, at: number }): boolean
			return a.at < b.at
		end)
		for i = 1, #queued - util.PENDING_OPEN_MAX + 1 do
			pending[queued[i].key] = nil
		end
	end
	payload.at = now
	pending[path] = payload
	tern.kv.set("pendingOpen", pending)
end

local function request_open_worktree(state: State, item: any, path: string, branch: string?, seed: string?, provider_override: string?, model_override: string?)
	local cx = state.cx
	local meta = worktree.get_meta(path)
	-- An explicit override (setup form picker) wins for this open only,
	-- including "default"; otherwise fall back to the stored worktree provider.
	local provider = providers.DEFAULT_ID
	if type(provider_override) == "string" then
		provider = providers.normalize_id(provider_override)
	elseif type(meta) == "table" and providers.is_worktree_provider(meta.agentProvider) then
		provider = meta.agentProvider
	end
	local model = ""
	if type(model_override) == "string" then
		model = providers.normalize_model(provider, model_override)
	elseif type(meta) == "table" then
		model = providers.normalize_model(provider, meta.agentModel)
	end
	queue_pending_entry(path, {
		prompt = seed or "",
		repo = item and item.repo or "",
		number = item and item.number or 0,
		branch = branch or "",
		provider = provider,
		model = model,
	})
	cx:open("tern-git-tasks://open?path=" .. url.encode(path))
	cx:toast("success", "Opening worktree", path)
end

-- Opens an existing worktree agent tab. The default is idle (no prompt sent);
-- pass mode "review" to start a read-only PR review in that worktree.
local function open_existing_worktree(state: State, item: any, path: string, branch: string?, mode: string?)
	start_page.record_recent_repo(state, item and item.repo)
	local b = branch or item.headRefName or util.derive_branch_name(item)
	if item.kind == "pr" and mode == "review" then
		local seed = util.format_pr_review_message(item, "", body_for(state, item), b)
		request_open_worktree(state, item, path, b, seed)
		return
	end
	request_open_worktree(state, item, path, b, nil)
end

local function setup_base_choices(item: any): { { value: string, label: string } }
	local choices = {
		{ value = "", label = "Default branch" },
		{ value = "origin/main", label = "origin/main" },
	}
	if item.kind == "pr" and item.headRefName and item.headRefName ~= "" and not item.isCrossRepository then
		table.insert(choices, {
			value = "origin/" .. item.headRefName,
			label = "PR branch (" .. item.headRefName .. ")",
		})
	end
	return choices
end

local function open_setup(state: State, item: any, review: boolean?)
	local cx = state.cx
	state.returnMode = if state.mode == "detail" then "detail" else "list"
	state.mode = "setup"
	state.setupItem = item
	state.setupReview = review == true and item.kind == "pr"
	state.setupBranch = util.derive_branch_name(item)
	state.setupBase = ""
	state.setupBaseChoices = setup_base_choices(item)
	state.setupSkill = ""
	local remembered_base, remembered_sandboxed = providers.split(tern.kv.get(NW_PROVIDER_KEY))
	state.setupProvider = remembered_base
	state.setupSandboxed = remembered_sandboxed
	state.setupModel = remembered_model(remembered_base)
	ensure_model_discovery(state, remembered_base)
	state.setupTarget = if state.cloneRoots[1] then state.cloneRoots[1] else "~/repo"
	state.setupExisting = nil
	state.setupExistingBranch = nil
	state.setupCloneRoot = nil
	state.setupScanning = true
	state.setupBusy = false
	state.setupError = nil
	state.focus = nil
	state.setupGen += 1
	local gen = state.setupGen
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	git.check_worktree(item, state.cloneRoots, function(res: any)
		if not alive(state) or state.setupGen ~= gen or state.setupItem ~= item then
			return
		end
		state.setupScanning = false
		state.setupCloneRoot = res.cloneRoot
		state.setupExisting = res.path
		if res.path then
			for _, e in (res.entries or {}) do
				if e.path == res.path then
					state.setupExistingBranch = e.branch
					break
				end
			end
			local existing_meta = worktree.get_meta(res.path)
			if type(existing_meta) == "table" and providers.is_worktree_provider(existing_meta.agentProvider) then
				state.setupProvider, state.setupSandboxed = providers.split(existing_meta.agentProvider)
				state.setupModel = providers.normalize_model(existing_meta.agentProvider, existing_meta.agentModel)
				ensure_model_discovery(state, state.setupProvider)
			end
		end
		cx:render()
	end)
end

local function setup_seed(state: State, item: any, cleanSkill: string, branch: string): string
	if state.setupReview then
		return util.format_pr_review_message(item, cleanSkill, body_for(state, item), branch)
	end
	return util.format_seed_message(item, cleanSkill, body_for(state, item), branch)
end

local function finish_setup_open(state: State, item: any, path: string, cloneRoot: string?)
	local cx = state.cx
	if state.returnMode == "detail" and state.detailItem == item then
		state.mode = "detail"
		state.detailWorktree = path
		if cloneRoot then
			state.detailCloneRoot = cloneRoot
		end
		load_checkout(state, item, path, state.detailGen)
	else
		state.mode = "list"
		refresh_list(state, true, true)
	end
	state.setupItem = nil
	state.setupBusy = false
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function ensure_setup_meta(path: string, item: any, cloneRoot: string, provider: string?, model: string?)
	local title = worktree.clean_text(item and item.title, 80)
	worktree.ensure_meta(path, {
		repo = item and item.repo or "",
		repoRoot = cloneRoot or "",
		displayName = if title ~= "" then title else worktree.initial_display_name("", item and item.repo),
		nameSource = "auto",
		provisionalBranch = false,
		agentProvider = provider,
		agentModel = model,
	})
end

local function setup_provider_choice(state: State): string
	return providers.combine(state.setupProvider, state.setupSandboxed == true)
end

local function setup_model_choice(state: State): string
	return providers.normalize_model(providers.combine(state.setupProvider, state.setupSandboxed == true), state.setupModel)
end

local function setup_back(state: State)
	local cx = state.cx
	state.setupGen += 1
	state.mode = state.returnMode or "list"
	state.setupItem = nil
	state.setupBusy = false
	state.setupError = nil
	state.setupReview = false
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local setup_primary: (State) -> ()

local function setup_create(state: State)
	local cx = state.cx
	local item = state.setupItem
	if not item or state.setupBusy then
		return
	end
	start_page.record_recent_repo(state, item.repo)
	local cleanSkill, skillErr = util.assert_skill_usable(state.setupSkill)
	if skillErr then
		state.setupError = skillErr
		cx:render()
		return
	end
	if not util.branch_ok(state.setupBranch) then
		state.setupError = "Invalid branch name (letters, numbers, . _ / -, no leading - or ..)."
		cx:render()
		return
	end
	if not util.base_ref_ok(state.setupBase) then
		state.setupError = "Invalid base ref."
		cx:render()
		return
	end
	local cloneRoot = state.setupCloneRoot
	if not cloneRoot then
		state.setupError = "No local clone found."
		cx:render()
		return
	end
	state.setupBusy = true
	state.setupError = nil
	cx:render()
	local gen = state.setupGen
	local branch = state.setupBranch
	local base = state.setupBase
	local provider = setup_provider_choice(state)
	local model = setup_model_choice(state)
	git.create_worktree(cloneRoot, branch, base, function(path: string?, usedBranch: string?, err: string?)
		if not alive(state) or state.mode ~= "setup" or state.setupGen ~= gen or state.setupItem ~= item then
			return
		end
		if err or not path then
			state.setupBusy = false
			state.setupError = err or "could not create worktree"
			cx:toast("error", state.setupError)
			cx:render()
			return
		end
		ensure_setup_meta(path, item, cloneRoot, provider, model)
		local seed = setup_seed(state, item, cleanSkill, usedBranch)
		request_open_worktree(state, item, path, usedBranch, seed, provider, model)
		finish_setup_open(state, item, path, cloneRoot)
	end)
end

local function setup_clone(state: State)
	local cx = state.cx
	local item = state.setupItem
	if not item or state.setupBusy then
		return
	end
	local cleanSkill, skillErr = util.assert_skill_usable(state.setupSkill)
	if skillErr then
		state.setupError = skillErr
		cx:render()
		return
	end
	if not util.branch_ok(state.setupBranch) then
		state.setupError = "Invalid branch name (letters, numbers, . _ / -, no leading - or ..)."
		cx:render()
		return
	end
	if not util.base_ref_ok(state.setupBase) then
		state.setupError = "Invalid base ref."
		cx:render()
		return
	end
	local target = util.trim(state.setupTarget)
	if target == "" then
		target = if state.cloneRoots[1] then state.cloneRoots[1] else "~/repo"
	end
	if not util.root_ok(target) then
		state.setupError = "Invalid target folder."
		cx:render()
		return
	end
	state.setupBusy = true
	state.setupError = nil
	cx:render()
	local gen = state.setupGen
	local branch = state.setupBranch
	local base = state.setupBase
	local provider = setup_provider_choice(state)
	local model = setup_model_choice(state)
	local function still_setup(): boolean
		return alive(state) and state.mode == "setup" and state.setupGen == gen and state.setupItem == item
	end
	local home = tern.getenv("HOME") or ""
	local expanded = util.expand_root(target, home)
	local is_existing_clone = false
	local check_ok, check_err = pcall(function()
		is_existing_clone = tern.fs.exists(expanded .. "/.git")
	end)
	if not check_ok then
		state.setupBusy = false
		state.setupError = "Could not inspect clone folder: " .. tostring(check_err)
		cx:toast("error", state.setupError)
		cx:render()
		return
	end
	local destRoot = if is_existing_clone then expanded else util.clone_target_path(target, item.repo, home)
	local function after_clone(cloneRoot: string)
		git.create_worktree(cloneRoot, branch, base, function(path: string?, usedBranch: string?, err: string?)
			if not still_setup() then
				return
			end
			if err or not path then
				state.setupBusy = false
				state.setupError = err or "could not create worktree"
				cx:toast("error", state.setupError)
				cx:render()
				return
			end
			ensure_setup_meta(path, item, cloneRoot, provider, model)
			local seed = setup_seed(state, item, cleanSkill, usedBranch)
			request_open_worktree(state, item, path, usedBranch, seed, provider, model)
			finish_setup_open(state, item, path, cloneRoot)
		end)
	end
	if is_existing_clone then
		after_clone(expanded)
		return
	end
	local parent = util.dirname(destRoot)
	local existed_before = false
	local exists_ok, exists_err = pcall(function()
		existed_before = tern.fs.exists(destRoot)
	end)
	if not exists_ok then
		state.setupBusy = false
		state.setupError = "Could not inspect clone target: " .. tostring(exists_err)
		cx:toast("error", state.setupError)
		cx:render()
		return
	end
	local mkdir_ok, mkdir_err = pcall(tern.fs.mkdir, parent)
	if not mkdir_ok then
		state.setupBusy = false
		state.setupError = "Could not create clone folder: " .. tostring(mkdir_err)
		cx:toast("error", state.setupError)
		cx:render()
		return
	end
	gh.clone_repo(item.repo, destRoot, function(err: string?)
		if err then
			-- A killed clone leaves a half-written .git that the next attempt
			-- would mistake for a usable clone. Always clean it up, even if this
			-- block was retired while the clone was running, and surface a
			-- cleanup failure rather than swallowing it.
			local cleanup_err: string? = nil
			if not existed_before then
				local remove_ok, remove_err = pcall(tern.fs.remove, destRoot)
				if not remove_ok then
					cleanup_err = tostring(remove_err)
				end
			end
			if not still_setup() then
				return
			end
			state.setupBusy = false
			local message = "Clone failed: " .. tostring(err)
			if cleanup_err and cleanup_err ~= "" then
				message ..= " (cleanup failed: " .. util.safe_text(cleanup_err) .. ")"
			end
			state.setupError = message
			cx:toast("error", state.setupError)
			cx:render()
			return
		end
		if not still_setup() then
			return
		end
		after_clone(destRoot)
	end)
end

local function setup_open_existing(state: State)
	local cx = state.cx
	local item = state.setupItem
	local path = state.setupExisting
	if not item or not path or state.setupBusy then
		return
	end
	start_page.record_recent_repo(state, item.repo)
	local cleanSkill, skillErr = util.assert_skill_usable(state.setupSkill)
	if skillErr then
		state.setupError = skillErr
		cx:render()
		return
	end
	local branch = state.setupExistingBranch or item.headRefName or util.derive_branch_name(item)
	local seed = setup_seed(state, item, cleanSkill, branch)
	request_open_worktree(state, item, path, branch, seed, setup_provider_choice(state), setup_model_choice(state))
	finish_setup_open(state, item, path, state.setupCloneRoot)
end

local function launch_pr_review(state: State, item: any)
	if not item or item.kind ~= "pr" then
		return
	end
	if state.mode == "detail" and type(state.detailWorktree) == "string" then
		local branch = if type(state.detailCheckout) == "table" and state.detailCheckout.branch ~= "" then state.detailCheckout.branch else (if item.headRefName and item.headRefName ~= "" then item.headRefName else util.derive_branch_name(item))
		open_existing_worktree(state, item, state.detailWorktree, branch, "review")
	else
		open_setup(state, item, true)
	end
end

function setup_primary(state: State)
	if state.setupExisting then
		setup_open_existing(state)
	elseif state.setupCloneRoot then
		setup_create(state)
	else
		setup_clone(state)
	end
end

-- ---------------------------------------------------------------------------
-- Standalone New worktree flow
-- ---------------------------------------------------------------------------

local function pick_default_base_ref(refs: { string }): string
	local set: { [string]: boolean } = {}
	for _, ref in refs do
		set[ref] = true
	end
	for _, preferred in { "origin/main", "origin/master", "main", "master" } do
		if set[preferred] then
			return preferred
		end
	end
	for _, ref in refs do
		if string.sub(ref, 1, 7) == "origin/" then
			return ref
		end
	end
	return if refs[1] then refs[1] else ""
end

local function load_new_worktree_bases(state: State, root: string?)
	state.nwBaseGen += 1
	local gen = state.nwBaseGen
	state.nwBaseRefs = {}
	state.nwBase = ""
	state.nwBaseError = nil
	if not root or root == "" then
		state.nwBaseLoading = false
		return
	end
	state.nwBaseLoading = true
	state.cx:render()
	git.list_base_refs(root, function(refs: { string }, err: string?)
		if not alive(state) or state.mode ~= "newWorktree" or state.nwBaseGen ~= gen then
			return
		end
		state.nwBaseLoading = false
		if err then
			state.nwBaseRefs = {}
			state.nwBase = ""
			state.nwBaseError = "Could not list branches: " .. tostring(err)
		else
			state.nwBaseError = nil
			state.nwBaseRefs = refs
			state.nwBase = pick_default_base_ref(refs)
		end
		state.cx:render()
	end)
end

local function scan_new_worktree_repos(state: State, preselect_repo: string?)
	local cx = state.cx
	state.nwScanGen += 1
	local gen = state.nwScanGen
	state.nwLoading = true
	state.nwError = nil
	cx:render()
	git.scan_clones(state.cloneRoots, function(clones: any, scan_err: string?)
		if not alive(state) or state.mode ~= "newWorktree" or state.nwScanGen ~= gen then
			return
		end
		state.nwLoading = false
		if scan_err and #clones == 0 then
			state.nwError = scan_err
		end
		local clone_by_repo: { [string]: any } = {}
		for _, c in clones do
			local key = string.lower(tostring(c.repo or ""))
			if key ~= "" and not clone_by_repo[key] then
				clone_by_repo[key] = c
			end
		end
		local entries: { any } = {}
		local seen_entries: { [string]: boolean } = {}
		local function add_entry(repo: any, root: any, missing: boolean)
			if type(repo) ~= "string" or repo == "" or #repo > 200 or repo == "No project" or string.find(repo, "%c") then
				return
			end
			local key = string.lower(repo)
			if seen_entries[key] then
				return
			end
			seen_entries[key] = true
			table.insert(entries, {
				repo = repo,
				root = if type(root) == "string" then root else nil,
				missing = missing,
			})
		end
		for _, repo in state.repos do
			local clone = clone_by_repo[string.lower(repo)]
			add_entry(repo, if clone then clone.path else nil, clone == nil)
		end
		for _, c in clones do
			add_entry(c.repo, c.path, false)
		end
		local wanted = util.trim(preselect_repo or "")
		if wanted ~= "" and not seen_entries[string.lower(wanted)] then
			add_entry(wanted, nil, true)
		end
		table.sort(entries, function(a: any, b: any): boolean
			local la = string.lower(tostring(a.repo or ""))
			local lb = string.lower(tostring(b.repo or ""))
			if la ~= lb then
				return la < lb
			end
			return tostring(a.repo or "") < tostring(b.repo or "")
		end)
		state.nwEntries = entries
		local selected = ""
		local wanted = util.trim(preselect_repo or "")
		if wanted ~= "" then
			for _, e in entries do
				if e.repo == wanted then
					selected = e.repo
					break
				end
			end
			if selected == "" then
				for _, e in entries do
					if string.lower(tostring(e.repo or "")) == string.lower(wanted) then
						selected = e.repo
						break
					end
				end
			end
		end
		if selected == "" and type(state.repoFilter) == "table" then
			for _, repo in state.repos do
				if state.repoFilter[repo] then
					for _, e in entries do
						if e.repo == repo then
							selected = e.repo
							break
						end
					end
					if selected ~= "" then
						break
					end
				end
			end
		end
		if selected == "" then
			local detected = util.trim(state.nwDetectedRepo or "")
			if detected ~= "" then
				local wanted_lower = string.lower(detected)
				for _, e in entries do
					if string.lower(tostring(e.repo or "")) == wanted_lower then
						selected = e.repo
						break
					end
				end
			end
		end
		if selected == "" then
			local local_repos = {}
			for _, e in entries do
				if e.root and not e.missing then
					table.insert(local_repos, e)
				end
			end
			if #local_repos == 1 then
				selected = local_repos[1].repo
			elseif #local_repos > 0 then
				selected = local_repos[1].repo
			elseif entries[1] then
				selected = entries[1].repo
			end
		end
		state.nwRepo = selected
		state.nwRepoActive = selected
		local entry: any = nil
		for _, e in entries do
			if e.repo == selected then
				entry = e
				break
			end
		end
		if entry and entry.root and not entry.missing then
			load_new_worktree_bases(state, entry.root)
		else
			state.nwBaseRefs = {}
			state.nwBase = ""
			state.nwBaseLoading = false
			state.nwBaseError = nil
		end
		cx:render()
	end)
end

local function open_new_worktree(state: State, preselect_repo: string?)
	local cx = state.cx
	local return_target = if state.mode == "start" then "start" else "list"
	state.mode = "newWorktree"
	state.returnMode = return_target
	state.nwNote = ""
	state.nwSeedPrompt = nil
	local provider_base, provider_sandboxed = providers.split(tern.kv.get(NW_PROVIDER_KEY))
	state.nwProvider = provider_base
	state.nwSandboxed = provider_sandboxed
	state.nwModel = remembered_model(provider_base)
	ensure_model_discovery(state, provider_base)
	state.nwError = nil
	state.nwBaseError = nil
	state.nwBusy = false
	state.nwCloning = false
	state.nwLoading = true
	state.nwEntries = {}
	state.nwRepo = ""
	state.nwRepoOpen = false
	state.nwRepoQuery = ""
	state.nwRepoActive = nil
	state.nwDetectedRepo = nil
	state.nwBaseRefs = {}
	state.nwBase = ""
	state.nwBaseLoading = false
	state.focus = nil
	state.wtCreateGen += 1
	state.nwDetectGen += 1
	local detect_gen = state.nwDetectGen
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	local cwd = cx.cwd
	local function start_scan()
		if not alive(state) or state.mode ~= "newWorktree" or state.nwDetectGen ~= detect_gen then
			return
		end
		scan_new_worktree_repos(state, preselect_repo)
	end
	if type(cwd) == "string" and cwd ~= "" then
		git.detect_repo(cwd, function(repo: string?)
			if not alive(state) or state.mode ~= "newWorktree" or state.nwDetectGen ~= detect_gen then
				return
			end
			state.nwDetectedRepo = repo
			start_scan()
		end)
	else
		scan_new_worktree_repos(state, preselect_repo)
	end
end

local function new_worktree_back(state: State)
	local cx = state.cx
	state.nwScanGen += 1
	state.nwDetectGen += 1
	state.nwBaseGen += 1
	state.wtCreateGen += 1
	local target = state.returnMode or "list"
	state.returnMode = "list"
	state.nwBusy = false
	state.nwCloning = false
	state.nwLoading = false
	state.nwError = nil
	state.nwBaseError = nil
	state.nwRepoOpen = false
	state.nwRepoQuery = ""
	state.nwRepoActive = nil
	state.nwDetectedRepo = nil
	state.nwSeedPrompt = nil
	state.focus = nil
	if target == "start" then
		state.mode = "start"
		if start_page.start_enter then
			start_page.start_enter(state)
			return
		end
	end
	state.mode = "list"
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function persist_provider_choice(base: any, sandboxed: boolean)
	local combined = providers.combine(base, sandboxed == true)
	tern.kv.set(NW_PROVIDER_KEY, if combined == providers.DEFAULT_ID then nil else combined)
end

local function persist_new_worktree_provider(state: State)
	persist_provider_choice(state.nwProvider, state.nwSandboxed == true)
end

local function setup_select_provider(state: State, provider_id: string)
	if not providers.is_id(provider_id) then
		return
	end
	local base, sandboxed = providers.split(provider_id)
	state.setupProvider = base
	state.setupSandboxed = sandboxed
	state.setupModel = remembered_model(base)
	state.setupError = nil
	persist_provider_choice(base, sandboxed)
	ensure_model_discovery(state, base)
	state.cx:render()
end

local function new_worktree_select_provider(state: State, provider_id: string)
	if not providers.is_id(provider_id) then
		return
	end
	local base, sandboxed = providers.split(provider_id)
	state.nwProvider = base
	state.nwSandboxed = sandboxed
	state.nwModel = remembered_model(base)
	state.nwError = nil
	persist_new_worktree_provider(state)
	ensure_model_discovery(state, base)
	state.cx:render()
end

local function setup_select_model(state: State, value: string)
	state.setupModel = providers.normalize_model(state.setupProvider, value)
	state.setupError = nil
	persist_model_choice(state.setupProvider, state.setupModel)
	state.cx:render()
end

local function new_worktree_select_model(state: State, value: string)
	state.nwModel = providers.normalize_model(state.nwProvider, value)
	state.nwError = nil
	persist_model_choice(state.nwProvider, state.nwModel)
	state.cx:render()
end

local function start_select_provider(state: State, provider_id: string)
	if not providers.is_id(provider_id) then
		return
	end
	local base, sandboxed = providers.split(provider_id)
	state.startProvider = base
	state.startSandboxed = sandboxed
	state.startModel = remembered_model(base)
	state.startError = nil
	persist_provider_choice(base, sandboxed)
	ensure_model_discovery(state, base)
	state.cx:render()
end

local function start_select_model(state: State, value: string)
	state.startModel = providers.normalize_model(state.startProvider, value)
	state.startError = nil
	persist_model_choice(state.startProvider, state.startModel)
	state.cx:render()
end

local function open_new_repo(state: State)
	local cx = state.cx
	local prev = state.mode
	state.nrReturn = if prev == "start" then "start" elseif prev == "newWorktree" then "newWorktree" else "list"
	state.mode = "newRepo"
	state.nrName = ""
	state.nrRoot = if state.cloneRoots and state.cloneRoots[1] then state.cloneRoots[1] else "~/repo"
	state.nrError = nil
	state.nrBusy = false
	local provider_base, provider_sandboxed = providers.split(tern.kv.get(NW_PROVIDER_KEY))
	state.nrProvider = provider_base
	state.nrSandboxed = provider_sandboxed
	state.nrModel = remembered_model(provider_base)
	ensure_model_discovery(state, provider_base)
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function new_repo_back(state: State)
	local cx = state.cx
	state.wtCreateGen += 1
	state.nrBusy = false
	state.nrError = nil
	local target = state.nrReturn or "newWorktree"
	state.nrReturn = "newWorktree"
	state.focus = nil
	if target == "start" then
		state.mode = "start"
		if start_page.start_enter then
			start_page.start_enter(state)
			return
		end
	end
	state.mode = "newWorktree"
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function start_open_list(state: State, prompt_override: string?)
	local cx = state.cx
	local raw = if type(prompt_override) == "string" then prompt_override else (state.startPrompt or "")
	local prompt = util.summarize_line(raw, max_len_for("query"))
	state.query = prompt
	state.selectedKey = nil
	state.mode = "list"
	state.focus = nil
	state.startRepoOpen = false
	state.startRepoQuery = ""
	state.startRepoActive = nil
	cx:frame({ { "focus", tern.json.null } })
	sync_selection(state)
	cx:render()
	refresh_list(state, false, true)
	arm_poll(state, POLL_MS)
end

local function start_submit(state: State)
	local cx = state.cx
	local mode = state.startMode or "worktree"
	local prompt = util.trim(state.startPrompt or "")
	local attached = {}
	for _, image in start_page.start_images(state) do
		table.insert(attached, image)
	end
	state.startImages = {}
	state.startImageSeq = 0
	clipboard.cancel(state)
	state.startError = nil
	state.startPrompt = ""
	state.startPromptCursor = 0
	state.startCompKind = nil
	state.startCompQuery = ""
	state.startCompItems = {}
	state.startCompSelected = 1
	state.startCompLoading = false
	state.startCompMessage = nil
	state.startCompDismissed = nil
	state.startCompTriggerPos = nil
	state.startCompCursorByte = nil
	state.startRepoOpen = false
	state.startRepoQuery = ""
	state.startRepoActive = nil
	state.focus = nil
	if mode == "pr" then
		start_page.record_recent_repo(state, state.startRepo)
		start_open_list(state, prompt)
		return
	end
	if mode == "repo" then
		local name = util.summarize_line(prompt, 100)
		open_new_repo(state)
		if name ~= "" and util.new_repo_name_ok(name) then
			state.nrName = name
		end
		cx:render()
		return
	end
	start_page.record_recent_repo(state, state.startRepo)
	open_new_worktree(state, state.startRepo)
	state.nwNote = util.summarize_line(prompt, 120)
	local seed = prompt
	if #attached > 0 then
		local rows = { "Attached image files:" }
		for _, image in attached do
			table.insert(rows, "- " .. image.path)
		end
		local block = table.concat(rows, "\n")
		seed = if seed ~= "" then seed .. "\n\n" .. block else block
		seed = util.truncate_utf8(seed, 16384)
	end
	state.nwSeedPrompt = if seed ~= "" then seed else nil
	cx:render()
end


function start_page.start_repo_root(state: State, repo: string?): string?
	if type(repo) ~= "string" or repo == "" then
		return nil
	end
	local map = state.startClones
	if type(map) ~= "table" then
		return nil
	end
	return map[string.lower(repo)]
end

-- Start-page repository combobox: merged followed + local-clone + recent
-- entries, driven by keys while open (the select never takes focus).
function start_page.start_repo_entries(state: State): { any }
	return util.start_repo_entries(state.repos, state.startCloneList, state.recentRepos, nil)
end

function start_page.start_repo_known(state: State, repo: any): string?
	if type(repo) ~= "string" or repo == "" then
		return nil
	end
	local key = string.lower(repo)
	for _, e in start_page.start_repo_entries(state) do
		if string.lower(e.repo) == key then
			return e.repo
		end
	end
	return nil
end

function start_page.start_repo_filtered(state: State): { string }
	local out: { string } = {}
	for _, e in util.start_repo_entries(state.repos, state.startCloneList, state.recentRepos, state.startRepoQuery or "") do
		table.insert(out, e.repo)
	end
	return out
end

function start_page.start_repo_sync_active(state: State)
	local repos = start_page.start_repo_filtered(state)
	if #repos == 0 then
		state.startRepoActive = nil
		return
	end
	for _, repo in repos do
		if repo == state.startRepoActive then
			return
		end
	end
	for _, repo in repos do
		if repo == state.startRepo then
			state.startRepoActive = repo
			return
		end
	end
	state.startRepoActive = repos[1]
end

function start_page.start_repo_open(state: State)
	local cx = state.cx
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	start_page.start_comp_clear(state)
	state.startRepoOpen = true
	state.startRepoQuery = ""
	state.startRepoActive = state.startRepo
	start_page.start_repo_sync_active(state)
	cx:render()
end

function start_page.start_repo_close(state: State)
	local cx = state.cx
	state.startRepoOpen = false
	state.startRepoQuery = ""
	state.startRepoActive = state.startRepo
	state.focus = "startPrompt"
	if FIELD_IDS.startPrompt then
		cx:frame({ { "focus", FIELD_IDS.startPrompt } })
	end
	cx:render()
end

function start_page.start_repo_move_active(state: State, delta: number): boolean
	local repos = start_page.start_repo_filtered(state)
	if #repos == 0 then
		state.startRepoActive = nil
		return false
	end
	local idx = 0
	for i, repo in repos do
		if repo == state.startRepoActive then
			idx = i
			break
		end
	end
	if idx == 0 then
		idx = if delta > 0 then 0 else 1
	end
	local target = math.clamp(idx + delta, 1, #repos)
	state.startRepoActive = repos[target]
	return true
end

function start_page.start_select_repo(state: State, raw_repo: any): boolean
	local repo = start_page.start_repo_known(state, raw_repo)
	if not repo then
		return false
	end
	state.startRepo = repo
	state.startRepoOpen = false
	state.startRepoQuery = ""
	state.startRepoActive = repo
	state.startFilesGen = (state.startFilesGen or 0) + 1
	state.startFileLoadingRoot = nil
	state.startFilesRoot = nil
	state.startFiles = nil
	state.startFilesError = nil
	state.startCompSelected = 1
	state.startRepoChosen = true
	start_page.record_recent_repo(state, repo)
	if state.mode == "start" and state.startCompKind == "file" then
		start_page.start_comp_sync(state)
	end
	state.focus = "startPrompt"
	if FIELD_IDS.startPrompt then
		state.cx:frame({ { "focus", FIELD_IDS.startPrompt } })
	end
	state.cx:render()
	return true
end

function start_page.start_enter(state: State)
	clipboard.cancel(state)
	local provider_base, provider_sandboxed = providers.split(tern.kv.get(NW_PROVIDER_KEY))
	state.startProvider = provider_base
	state.startSandboxed = provider_sandboxed
	state.startModel = remembered_model(provider_base)
	ensure_model_discovery(state, provider_base)
	start_page.start_refresh(state)
	state.startRepoOpen = false
	state.startRepoQuery = ""
	state.startRepoActive = nil
	state.startCompDismissed = nil
	state.focus = "startPrompt"
	start_page.start_scan_clones(state)
	if FIELD_IDS.startPrompt then
		state.cx:frame({ { "focus", FIELD_IDS.startPrompt } })
	end
	state.cx:render()
end

function start_page.start_scan_clones(state: State)
	state.startCloneGen = (state.startCloneGen or 0) + 1
	local gen = state.startCloneGen
	local cx = state.cx
	git.scan_clones(state.cloneRoots, function(clones: any, scan_err: string?)
		if not alive(state) or state.startCloneGen ~= gen then
			return
		end
		local map: { [string]: string } = {}
		local list: { { repo: string, path: string } } = {}
		local seen_repos: { [string]: boolean } = {}
		for _, c in (clones or {}) do
			if type(c) == "table" then
				local repo = c.repo
				local path = c.path
				if type(repo) == "string" and repo ~= "" and #repo <= 200 and repo ~= "No project"
					and not string.find(repo, "%c") and type(path) == "string" and path ~= ""
					and not string.find(path, "%c") then
					local key = string.lower(repo)
					if not seen_repos[key] then
						seen_repos[key] = true
						map[key] = path
						table.insert(list, { repo = repo, path = path })
					end
				end
			end
		end
		state.startClones = map
		state.startCloneList = list
		state.startCloneError = if scan_err and #list == 0 then util.safe_text(scan_err, 200) else nil
		start_page.start_refresh(state)
		if state.mode == "start" and state.startCompKind == "file" then
			start_page.start_comp_sync(state)
		end
		if state.mode == "start" then
			cx:render()
		end
	end)
end

function start_page.start_load_skills(state: State)
	if type(state.startSkills) == "table" then
		return
	end
	local home = if type(tern.getenv) == "function" then tern.getenv("HOME") or "" else ""
	local skills: { any } = {}
	local seen: { [string]: boolean } = {}
	if type(home) == "string" and home ~= "" then
		for _, root in { home .. "/.agents/skills", home .. "/.claude/skills", home .. "/.codex/skills" } do
			local ok_list, names = pcall(tern.fs.list, root)
			if ok_list and type(names) == "table" then
				for _, raw in names do
					if type(raw) == "string" and #raw <= 128 then
						local name = util.sanitize_skill(raw)
						if name ~= "" and name == raw and not seen[name] then
							local skill_file = root .. "/" .. name .. "/SKILL.md"
							local exists = false
							pcall(function()
								exists = tern.fs.exists(skill_file)
							end)
							if exists then
								seen[name] = true
								local desc = ""
								local ok_read, body = pcall(tern.fs.read, skill_file, 4096)
								if ok_read and type(body) == "string" then
									local raw_desc = string.match(body, "description:%s*([^\r\n]+)") or ""
									desc = util.summarize_line(raw_desc, 140)
								end
								table.insert(skills, {
									label = name,
									value = name,
									detail = desc,
									icon = "sparkle",
								})
							end
						end
					end
				end
			end
		end
	end
	table.sort(skills, function(a: any, b: any): boolean
		return string.lower(tostring(a.label or "")) < string.lower(tostring(b.label or ""))
	end)
	state.startSkills = skills
end

function start_page.start_load_files(state: State, root: string, cb: () -> ())
	if state.startFilesRoot == root and type(state.startFiles) == "table" then
		cb()
		return
	end
	if state.startFileLoadingRoot == root then
		return
	end
	state.startFilesGen = (state.startFilesGen or 0) + 1
	local gen = state.startFilesGen
	state.startFileLoadingRoot = root
	state.startFilesError = nil
	git.list_files(root, function(files: { string }, err: string?)
		if not alive(state) or state.startFilesGen ~= gen then
			return
		end
		if state.startFileLoadingRoot == root then
			state.startFileLoadingRoot = nil
		end
		state.startFilesRoot = root
		state.startFiles = files or {}
		state.startFilesError = if err and err ~= "" then util.safe_text(err, 200) else nil
		cb()
	end)
end

function start_page.start_comp_token(prompt: string): (number?, string?, string?)
	local pos, trig, query = string.match(prompt, "()([/@])([%w_./%-]*)$")
	if not pos then
		return nil, nil, nil
	end
	if pos > 1 then
		local before = string.sub(prompt, pos - 1, pos - 1)
		if before ~= " " and before ~= "\n" and before ~= "\t" then
			return nil, nil, nil
		end
	end
	return pos, trig, query or ""
end

function start_page.start_comp_clear(state: State)
	state.startCompKind = nil
	state.startCompQuery = ""
	state.startCompItems = {}
	state.startCompSelected = 1
	state.startCompLoading = false
	state.startCompMessage = nil
	state.startCompTriggerPos = nil
	state.startCompCursorByte = nil
end

function start_page.start_comp_sync(state: State)
	local prompt = state.startPrompt or ""
	if state.startCompDismissed ~= nil and state.startCompDismissed == prompt then
		start_page.start_comp_clear(state)
		return
	end
	local cursor = util.utf16_clamp(prompt, state.startPromptCursor)
	local byte_cursor = util.utf16_to_byte(prompt, cursor)
	local prefix = string.sub(prompt, 1, byte_cursor)
	local pos, trig, query = start_page.start_comp_token(prefix)
	if not pos or not trig then
		start_page.start_comp_clear(state)
		return
	end
	local kind = if trig == "/" then "skill" else "file"
	state.startCompKind = kind
	state.startCompQuery = query
	state.startCompTriggerPos = pos
	state.startCompCursorByte = byte_cursor
	if kind == "skill" then
		start_page.start_load_skills(state)
		local q = string.lower(query)
		local items: { any } = {}
		for _, skill in (state.startSkills or {}) do
			local label = tostring(skill.label or "")
			if q == "" or string.find(string.lower(label), q, 1, true) ~= nil then
				table.insert(items, skill)
				if #items >= 50 then
					break
				end
			end
		end
		state.startCompItems = items
		state.startCompLoading = false
		state.startCompMessage = if #items == 0
			then (if #(state.startSkills or {}) == 0 then "No skills found under ~/.agents/skills" else "No matching skills")
			else nil
		state.startCompSelected = math.clamp(state.startCompSelected or 1, 1, math.max(#items, 1))
		return
	end
	local root = start_page.start_repo_root(state, state.startRepo)
	if state.startClones == nil then
		state.startCompItems = {}
		state.startCompLoading = true
		state.startCompMessage = "Scanning local repositories…"
		start_page.start_scan_clones(state)
		return
	end
	if not root then
		state.startCompItems = {}
		state.startCompLoading = false
		state.startCompMessage = if state.startRepo ~= ""
			then "No local clone for " .. util.safe_text(state.startRepo, 120) .. ". Clone it first to attach files."
			else "Follow a repository first to attach files."
		return
	end
	local function show_files()
		local files = if state.startFilesRoot == root and type(state.startFiles) == "table" then state.startFiles else {}
		local q = string.lower(query)
		local items: { any } = {}
		for _, path in files do
			local lower = string.lower(path)
			if q == "" or string.find(lower, q, 1, true) ~= nil then
				table.insert(items, {
					label = path,
					value = path,
					detail = if string.find(lower, "/" .. q, 1, true) ~= nil then "path match" else "",
					icon = "file",
				})
				if #items >= 60 then
					break
				end
			end
		end
		state.startCompItems = items
		state.startCompLoading = state.startFileLoadingRoot == root
		state.startCompMessage = if state.startFilesError and state.startFilesError ~= ""
			then "Could not list files: " .. util.safe_text(state.startFilesError, 140)
			elseif state.startCompLoading and #items == 0
			then "Loading files…"
			elseif #items == 0
			then "No matching files"
			else nil
		state.startCompSelected = math.clamp(state.startCompSelected or 1, 1, math.max(#items, 1))
	end
	if state.startFilesRoot == root and type(state.startFiles) == "table" then
		show_files()
		return
	end
	state.startCompItems = {}
	state.startCompLoading = true
	state.startCompMessage = "Loading files…"
	start_page.start_load_files(state, root, function()
		if state.mode == "start" and state.startCompKind == "file" then
			start_page.start_comp_sync(state)
			state.cx:render()
		end
	end)
end

function start_page.start_comp_move(state: State, delta: number): boolean
	if not state.startCompKind then
		return false
	end
	local items = state.startCompItems or {}
	if #items == 0 then
		return true
	end
	local idx = math.clamp(state.startCompSelected or 1, 1, #items)
	state.startCompSelected = math.clamp(idx + delta, 1, #items)
	return true
end

function start_page.start_comp_apply(state: State)
	local kind = state.startCompKind
	local item = (state.startCompItems or {})[state.startCompSelected or 1]
	if not kind or not item then
		return false
	end
	local prompt = state.startPrompt or ""
	local cursor = util.utf16_clamp(prompt, state.startPromptCursor)
	local byte_cursor = util.utf16_to_byte(prompt, cursor)
	local pos = state.startCompTriggerPos or 0
	local before = if pos > 0 then string.sub(prompt, 1, pos - 1) else ""
	local after = string.sub(prompt, byte_cursor + 1)
	local insert = if kind == "skill"
		then util.format_skill_invoke(item.value) .. " "
		else "@" .. tostring(item.value or "") .. " "
	local next_text = before .. insert .. after
	local limit = max_len_for("startPrompt")
	if #next_text > limit then
		next_text = util.truncate_utf8(next_text, limit)
	end
	state.startPrompt = next_text
	state.startPromptCursor = util.utf16_clamp(next_text, util.byte_to_utf16(next_text, #before + #insert))
	state.startCompDismissed = nil
	start_page.start_comp_clear(state)
	state.focus = "startPrompt"
	local cx = state.cx
	if FIELD_IDS.startPrompt then
		cx:frame({ { "focus", FIELD_IDS.startPrompt } })
	end
	return true
end

function start_page.start_comp_open(state: State, kind: string)
	local cx = state.cx
	if state.mode ~= "start" or (state.startMode or "worktree") ~= "worktree" then
		return
	end
	local trigger = if kind == "skill" then "/" else "@"
	local prompt = state.startPrompt or ""
	local cursor = util.utf16_clamp(prompt, state.startPromptCursor)
	local byte_cursor = util.utf16_to_byte(prompt, cursor)
	local before = string.sub(prompt, 1, byte_cursor)
	local after = string.sub(prompt, byte_cursor + 1)
	local prepend_space = if before ~= "" and not string.match(before, "[%s]$") then " " else ""
	local insert = prepend_space .. trigger
	local next_text = before .. insert .. after
	local limit = max_len_for("startPrompt")
	if #next_text > limit then
		next_text = util.truncate_utf8(next_text, limit)
	end
	state.startPrompt = next_text
	state.startPromptCursor = util.utf16_clamp(next_text, util.byte_to_utf16(next_text, #before + #insert))
	state.startCompDismissed = nil
	state.startCompSelected = 1
	state.focus = "startPrompt"
	if FIELD_IDS.startPrompt then
		cx:frame({ { "focus", FIELD_IDS.startPrompt } })
	end
	start_page.start_comp_sync(state)
	cx:render()
end

local function new_repo_select_provider(state: State, provider_id: string)
	if not providers.is_id(provider_id) then
		return
	end
	local base, sandboxed = providers.split(provider_id)
	state.nrProvider = base
	state.nrSandboxed = sandboxed
	state.nrModel = remembered_model(base)
	state.nrError = nil
	persist_provider_choice(base, sandboxed)
	ensure_model_discovery(state, base)
	state.cx:render()
end

local function new_repo_select_model(state: State, value: string)
	state.nrModel = providers.normalize_model(state.nrProvider, value)
	state.nrError = nil
	persist_model_choice(state.nrProvider, state.nrModel)
	state.cx:render()
end

local function new_worktree_filtered_repos(state: State): { string }
	local out: { string } = {}
	for _, e in views.new_worktree_entries(state) do
		table.insert(out, tostring(e.repo))
	end
	return out
end

local function new_worktree_sync_active(state: State)
	local repos = new_worktree_filtered_repos(state)
	if #repos == 0 then
		state.nwRepoActive = nil
		return
	end
	for _, repo in repos do
		if repo == state.nwRepoActive then
			return
		end
	end
	for _, repo in repos do
		if repo == state.nwRepo then
			state.nwRepoActive = repo
			return
		end
	end
	state.nwRepoActive = repos[1]
end

local function new_worktree_query_changed(state: State)
	local repos = new_worktree_filtered_repos(state)
	state.nwRepoActive = if repos[1] then repos[1] else nil
end

local function new_worktree_open_repo(state: State, initial_query: string?)
	local cx = state.cx
	if state.nwCloning or state.nwBusy then
		return
	end
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	state.nwRepoOpen = true
	state.nwRepoQuery = initial_query or ""
	if (state.nwRepoQuery or "") == "" then
		state.nwRepoActive = state.nwRepo
	else
		state.nwRepoActive = nil
	end
	new_worktree_sync_active(state)
	cx:render()
end

local function new_worktree_close_repo(state: State)
	state.nwRepoOpen = false
	state.nwRepoQuery = ""
	state.nwRepoActive = state.nwRepo
	state.cx:render()
end

local function new_worktree_move_active(state: State, delta: number): boolean
	local repos = new_worktree_filtered_repos(state)
	if #repos == 0 then
		state.nwRepoActive = nil
		return false
	end
	local idx = 0
	for i, repo in repos do
		if repo == state.nwRepoActive then
			idx = i
			break
		end
	end
	if idx == 0 then
		idx = if delta > 0 then 0 else 1
	end
	local target = math.clamp(idx + delta, 1, #repos)
	state.nwRepoActive = repos[target]
	return true
end

local function new_worktree_select_repo(state: State, repo: string)
	local same = repo == state.nwRepo
	state.nwRepo = repo
	state.nwRepoOpen = false
	state.nwRepoQuery = ""
	state.nwRepoActive = repo
	state.nwError = nil
	if same then
		state.cx:render()
		return
	end
	local entry: any = nil
	for _, e in (state.nwEntries or {}) do
		if e.repo == repo then
			entry = e
			break
		end
	end
	if entry and entry.root and not entry.missing then
		load_new_worktree_bases(state, entry.root)
	else
		state.nwBaseGen += 1
		state.nwBaseRefs = {}
		state.nwBase = ""
		state.nwBaseLoading = false
		state.nwBaseError = nil
	end
	state.cx:render()
end

local function new_worktree_clone_first(state: State)
	local cx = state.cx
	if state.nwBusy or state.nwCloning then
		return
	end
	local entry: any = nil
	for _, e in (state.nwEntries or {}) do
		if e.repo == state.nwRepo then
			entry = e
			break
		end
	end
	if not entry or not entry.missing then
		return
	end
	if not util.repo_ok(entry.repo) then
		state.nwError = "Invalid repository name."
		cx:render()
		return
	end
	local root = if state.cloneRoots[1] then state.cloneRoots[1] else util.DEFAULT_CLONE_ROOTS[1]
	if not util.root_ok(root) then
		state.nwError = "Invalid clone folder."
		cx:render()
		return
	end
	local home = tern.getenv("HOME") or ""
	local dest = util.clone_target_path(root, entry.repo, home)
	local parent = util.dirname(dest)
	pcall(tern.fs.mkdir, parent)
	local gen = state.nwScanGen
	state.nwCloning = true
	state.nwError = nil
	cx:render()
	gh.clone_repo(entry.repo, dest, function(err: string?)
		if not alive(state) or state.mode ~= "newWorktree" or state.nwScanGen ~= gen then
			return
		end
		state.nwCloning = false
		if err then
			state.nwError = "Clone failed: " .. tostring(err)
			cx:toast("error", state.nwError)
			cx:render()
			return
		end
		cx:toast("success", "Cloned " .. entry.repo, dest)
		scan_new_worktree_repos(state, entry.repo)
	end)
end

local function create_new_worktree(state: State, open_after: boolean)
	local cx = state.cx
	if state.nwBusy then
		return
	end
	local entry: any = nil
	for _, e in (state.nwEntries or {}) do
		if e.repo == state.nwRepo then
			entry = e
			break
		end
	end
	if not entry then
		state.nwError = "Choose a repository."
		cx:render()
		return
	end
	if not entry.root or entry.missing then
		state.nwError = "Clone the repository first."
		cx:render()
		return
	end
	local base = util.trim(state.nwBase or "")
	if base == "" then
		state.nwError = "Choose a base branch."
		cx:render()
		return
	end
	if not util.base_ref_ok(base) then
		state.nwError = "Invalid base ref."
		cx:render()
		return
	end
	if #(state.nwBaseRefs or {}) > 0 then
		local found = false
		for _, ref in state.nwBaseRefs do
			if ref == base then
				found = true
				break
			end
		end
		if not found then
			state.nwError = "Choose a base branch from the list."
			cx:render()
			return
		end
	end
	local repo_root = tostring(entry.root)
	if repo_root == "" or string.find(repo_root, "[\r\n]") then
		state.nwError = "Invalid local clone folder."
		cx:render()
		return
	end
	local note = util.trim(state.nwNote or "")
	start_page.record_recent_repo(state, entry.repo)
	local provider = providers.combine(state.nwProvider, state.nwSandboxed == true)
	local model = providers.normalize_model(provider, state.nwModel)
	state.nwBusy = true
	state.nwError = nil
	state.wtCreateGen += 1
	local gen = state.wtCreateGen
	cx:render()
	local seed = table.concat({ repo_root, base, note, tostring(tern.now()), tostring(gen) }, "|")
	local short_id = string.sub(tern.sha256(seed), 1, 8)
	local preferred = worktree.provisional_branch(note, short_id)
	local fallback = "wt/" .. short_id
	local function guard(): boolean
		return alive(state) and state.wtCreateGen == gen and state.mode == "newWorktree"
	end
	worktree.choose_unique_branch(repo_root, preferred, fallback, guard, function(branch: string?, branch_err: string?)
		if not alive(state) or state.wtCreateGen ~= gen or state.mode ~= "newWorktree" then
			return
		end
		if branch_err or not branch then
			state.nwBusy = false
			state.nwError = branch_err or "Could not pick a branch name."
			cx:toast("error", state.nwError)
			cx:render()
			return
		end
		git.create_isolated_worktree(repo_root, { short_id = short_id, branch = branch, base_ref = base, guard = guard }, function(path: string?, err: string?)
			if not alive(state) or state.wtCreateGen ~= gen or state.mode ~= "newWorktree" then
				return
			end
			if err or not path then
				state.nwBusy = false
				state.nwError = err or "Could not create worktree."
				cx:toast("error", state.nwError)
				cx:render()
				return
			end
			local key = worktree.canonical_path(path)
			local meta = worktree.new_meta({
				repo = entry.repo,
				repoRoot = worktree.canonical_path(repo_root),
				displayName = worktree.initial_display_name(note, entry.repo),
				nameSource = "auto",
				provisionalBranch = true,
				createdAt = os.time(),
				agentProvider = if provider ~= providers.DEFAULT_ID then provider else nil,
				agentModel = if provider ~= providers.DEFAULT_ID and model ~= "" then model else nil,
			})
			local map = worktree.read_meta_map()
			map[key] = meta
			worktree.write_meta_map(map)
			state.nwBusy = false
			local seed_prompt = util.trim(state.nwSeedPrompt or "")
			state.nwSeedPrompt = nil
			if open_after then
				request_open_worktree(
					state,
					{ repo = entry.repo, number = 0, kind = "worktree" },
					path,
					branch,
					if seed_prompt ~= "" then seed_prompt else nil
				)
			end
			cx:toast("success", if open_after then "Worktree created; opening tab" else "Worktree created", branch .. " · " .. path)
			state.mode = "list"
			state.focus = nil
			cx:frame({ { "focus", tern.json.null } })
			refresh_list(state, true, true)
			cx:render()
		end)
	end)
end

local function create_new_repo(state: State, open_after: boolean)
	local cx = state.cx
	if state.nrBusy then
		return
	end
	local name = util.trim(state.nrName or "")
	if not util.new_repo_name_ok(name) then
		state.nrError = "Folder name must start with a letter or digit and contain only letters, digits, . _ -"
		cx:render()
		return
	end
	local root = util.trim(state.nrRoot or "")
	local root_ok = false
	for _, r in (state.cloneRoots or {}) do
		if r == root then
			root_ok = true
			break
		end
	end
	if not root_ok or not util.root_ok(root) then
		state.nrError = "Choose a clone folder."
		cx:render()
		return
	end
	local home = tern.getenv("HOME") or ""
	local parent = util.expand_root(root, home)
	parent = string.gsub(parent, "/+$", "")
	local dest = parent .. "/" .. name
	local exists = false
	local exists_ok, exists_err = pcall(function()
		exists = tern.fs.exists(dest)
	end)
	if not exists_ok then
		state.nrError = "Could not inspect folder: " .. tostring(exists_err)
		cx:render()
		return
	end
	if exists then
		state.nrError = "Folder already exists: " .. dest
		cx:render()
		return
	end
	local provider = providers.combine(state.nrProvider, state.nrSandboxed == true)
	local model = providers.normalize_model(provider, state.nrModel)
	state.nrBusy = true
	state.nrError = nil
	state.wtCreateGen += 1
	local gen = state.wtCreateGen
	cx:render()
	local function guard(): boolean
		return alive(state) and state.wtCreateGen == gen and state.mode == "newRepo"
	end
	local function fail(err: string)
		if not alive(state) or state.wtCreateGen ~= gen or state.mode ~= "newRepo" then
			return
		end
		state.nrBusy = false
		state.nrError = err
		cx:toast("error", err)
		cx:render()
	end
	-- Parent clone root may not exist yet (fresh machine).
	local parent_exists = false
	pcall(function()
		parent_exists = tern.fs.exists(parent)
	end)
	local function after_parent()
		git.init_repo(dest, function(init_err: string?)
			if not alive(state) or state.wtCreateGen ~= gen or state.mode ~= "newRepo" then
				return
			end
			if init_err then
				fail(init_err)
				return
			end
			local seed = table.concat({ dest, tostring(tern.now()), tostring(gen) }, "|")
			local short_id = string.sub(tern.sha256(seed), 1, 8)
			local preferred = worktree.provisional_branch("", short_id)
			local fallback = "wt/" .. short_id
			worktree.choose_unique_branch(dest, preferred, fallback, guard, function(branch: string?, branch_err: string?)
				if not alive(state) or state.wtCreateGen ~= gen or state.mode ~= "newRepo" then
					return
				end
				if branch_err or not branch then
					fail(branch_err or "Could not pick a branch name.")
					return
				end
				git.create_isolated_worktree(dest, { short_id = short_id, branch = branch, guard = guard }, function(path: string?, err: string?)
					if not alive(state) or state.wtCreateGen ~= gen or state.mode ~= "newRepo" then
						return
					end
					if err or not path then
						fail(err or "Could not create worktree.")
						return
					end
					local key = worktree.canonical_path(path)
					local meta = worktree.new_meta({
						repo = name,
						repoRoot = worktree.canonical_path(dest),
						displayName = name,
						nameSource = "auto",
						provisionalBranch = true,
						createdAt = os.time(),
						agentProvider = if provider ~= providers.DEFAULT_ID then provider else nil,
						agentModel = if provider ~= providers.DEFAULT_ID and model ~= "" then model else nil,
					})
					local map = worktree.read_meta_map()
					map[key] = meta
					worktree.write_meta_map(map)
					state.nrBusy = false
					if open_after then
						request_open_worktree(state, { repo = name, number = 0, kind = "worktree" }, path, branch, nil, provider, model)
					end
					cx:toast("success", if open_after then "Repo created; opening tab" else "Repo created", dest)
					state.mode = "list"
					state.focus = nil
					cx:frame({ { "focus", tern.json.null } })
					refresh_list(state, true, true)
					cx:render()
				end)
			end)
		end)
	end
	if parent_exists then
		after_parent()
	else
		local mkdir_ok, mkdir_err = pcall(tern.fs.mkdir, parent)
		if not mkdir_ok then
			state.nrBusy = false
			state.nrError = "Could not create clone folder: " .. tostring(mkdir_err)
			cx:render()
			return
		end
		after_parent()
	end
end

-- ---------------------------------------------------------------------------
-- Worktree naming override, keep and cleanup flows
-- ---------------------------------------------------------------------------

local function worktree_meta_for_item(item: any, path_override: string?): any
	local path = path_override or (item and item.path) or ""
	local meta = worktree.get_meta(path)
	if not meta and item then
		meta = worktree.ensure_meta(path, {
			repo = item.repo or "",
			repoRoot = item.repoRoot or "",
			displayName = item.displayName or item.branch or worktree.initial_display_name("", item.repo),
			nameSource = "auto",
			provisionalBranch = false,
		})
	end
	if meta and item and item.kind == "worktree" then
		attach_meta_to_item(item, meta)
	end
	return meta
end

-- ---------------------------------------------------------------------------
-- T3-style diff mode controller (inline in tasks and popped-out diff block)
-- ---------------------------------------------------------------------------

local function reset_diff_view(state: State)
	state.diffPath = nil
	state.diffMeta = nil
	state.diffDisplayName = ""
	state.diffBranch = ""
	state.diffScope = "uncommitted"
	state.diffBaseRef = ""
	state.diffBaseOptions = {}
	state.diffBaseLoading = false
	state.diffBaseError = nil
	state.diffBaseSha = nil
	state.diffCommits = {}
	state.diffCommitsLoading = false
	state.diffCommitsError = nil
	state.diffCommitSha = nil
	state.diffMode = if tern.kv.get(DIFF_KV_MODE) == "split" then "split" else "unified"
	state.diffWrap = true
	state.diffHideWhitespace = false
	state.diffHideTests = false
	state.diffTreeOpen = tern.kv.get(DIFF_KV_TREE) == true
	state.diffFiles = {}
	state.diffExpanded = {}
	state.diffLoading = false
	state.diffError = nil
	state.diffPhase = "idle"
	state.diffReviewNotes = {}
	state.diffOpts = nil
end

local function init_diff_fields(state: State)
	state.diffGen = 0
	reset_diff_view(state)
end

local function diff_alive(state: State): boolean
	if state.retired then
		return false
	end
	if state.diffBlock then
		if state.pane == nil then
			return false
		end
		for _, p in tern.pane.list() do
			if p.pane == state.pane then
				return true
			end
		end
		state.retired = true
		state.diffGen = (state.diffGen or 0) + 1
		state.diffLoading = false
		return false
	end
	return alive(state)
end

local function validate_diff_target(path: any): (string?, string?)
	if type(path) ~= "string" or not diff.worktree_path_ok(path) then
		return nil, "invalid worktree path"
	end
	local exists = false
	pcall(function()
		exists = tern.fs.exists(path)
	end)
	if not exists then
		return nil, "worktree path not found"
	end
	local meta = worktree.get_meta(path)
	if not meta then
		return nil, "worktree is not registered"
	end
	return path, nil
end

local function apply_file_patch(file: any, raw: string?, err: string?, auto: boolean)
	if err then
		file.patch_state = "error"
		file.patch_error = worktree.safe_text(err, 300)
		return
	end
	local text = if type(raw) == "string" then raw else ""
	if diff.is_binary_patch(text) then
		file.binary = true
		file.patch = nil
		file.patch_state = if auto then "binary" else "binary_loaded"
		file.patch_error = nil
		return
	end
	local res = diff.sanitize_patch(text)
	if auto and res.truncated then
		file.patch = nil
		file.patch_state = "large"
		file.patch_error = nil
		return
	end
	file.patch = res.text
	file.truncated = res.truncated
	file.patch_error = nil
	file.patch_state = if res.truncated then "loaded_truncated" else "loaded"
	if file.untracked then
		local adds, dels = diff.count_patch_changes(res.text)
		file.adds = adds
		file.dels = dels
	end
end

local diff_load_base_options: (State, number, () -> boolean) -> ()
local diff_load_branch: (State, number, () -> boolean) -> ()
local diff_load_commits: (State, number, () -> boolean, any?) -> ()
local diff_request_file: (State, number) -> ()

function diff_load_base_options(state: State, _gen: number, guard: () -> boolean)
	if not guard() then
		return
	end
	state.diffBaseLoading = true
	diff.list_refs(state.diffPath, guard, function(refs: any, err: string?)
		if not guard() then
			return
		end
		state.diffBaseLoading = false
		if err then
			state.diffBaseError = worktree.safe_text(err, 300)
		else
			state.diffBaseError = nil
			state.diffBaseOptions = refs or {}
		end
		state.cx:render()
	end)
end

function diff_load_branch(state: State, _gen: number, guard: () -> boolean)
	if not guard() then
		return
	end
	diff.load_branch(state.diffPath, guard, function(branch: string?, _err: string?)
		if not guard() then
			return
		end
		if type(branch) == "string" and branch ~= "" then
			state.diffBranch = branch
			state.cx:render()
		end
	end)
end

function diff_load_commits(state: State, _gen: number, guard: () -> boolean, and_then: any?)
	if not guard() then
		return
	end
	state.diffCommitsLoading = true
	diff.load_commits(state.diffPath, guard, function(commits: any, err: string?)
		if not guard() then
			return
		end
		state.diffCommitsLoading = false
		if err then
			state.diffCommitsError = worktree.safe_text(err, 300)
			state.diffCommits = {}
		else
			state.diffCommitsError = nil
			state.diffCommits = commits or {}
		end
		if state.diffScope == "commits" then
			local found = false
			for _, c in state.diffCommits do
				if type(c) == "table" and c.sha == state.diffCommitSha then
					found = true
					break
				end
			end
			if not found then
				state.diffCommitSha = if state.diffCommits[1] then state.diffCommits[1].sha else nil
			end
		end
		state.cx:render()
		if type(and_then) == "function" then
			and_then()
		end
	end)
end

local function diff_run_phase2(state: State, gen: number, guard: () -> boolean)
	if not guard() then
		return
	end
	local queue: { any } = {}
	for _, f in state.diffFiles do
		if type(f) == "table" and state.diffExpanded[f.path] == true and (state.diffHideTests ~= true or not f.test) and (f.patch_state == "none" or f.patch_state == nil) then
			table.insert(queue, f)
			if #queue >= diff.MAX_AUTO_EXPANDED then
				break
			end
		end
	end
	local index = 0
	local function finish()
		if not guard() then
			return
		end
		state.diffLoading = false
		state.diffPhase = "ready"
		state.cx:render()
	end
	local function step()
		if not guard() then
			return
		end
		index += 1
		local file = queue[index]
		if not file then
			finish()
			return
		end
		file.patch_state = "loading"
		file.patch_error = nil
		state.cx:render()
		diff.load_patch(state.diffPath, state.diffOpts or {}, file, guard, function(raw: string?, err: string?)
			if not guard() then
				return
			end
			apply_file_patch(file, raw, err, true)
			state.cx:render()
			step()
		end)
	end
	if #queue == 0 then
		finish()
	else
		step()
	end
end

local function diff_run_phase1(state: State, gen: number, guard: () -> boolean, opts: any)
	if not guard() then
		return
	end
	state.diffOpts = opts
	diff.load_phase1(state.diffPath, opts, guard, function(files: any, err: string?)
		if not guard() then
			return
		end
		if err then
			state.diffLoading = false
			state.diffPhase = "error"
			state.diffError = worktree.safe_text(err, 400)
			state.diffFiles = {}
			state.diffExpanded = {}
			state.cx:render()
			return
		end
		files = files or {}
		for _, f in files do
			if type(f) == "table" then
				f.patch_state = diff.initial_patch_state(f)
			end
		end
		state.diffFiles = files
		state.diffError = nil
		state.diffExpanded = diff.initial_expanded(diff.visible_files(files, state.diffHideTests == true))
		state.diffPhase = "phase2"
		state.diffLoading = true
		state.cx:render()
		diff_run_phase2(state, gen, guard)
	end)
end

local function diff_begin_phase1(state: State, gen: number, guard: () -> boolean)
	if not guard() then
		return
	end
	local scope = state.diffScope or "uncommitted"
	if scope == "branch" then
		state.diffBaseLoading = true
		state.diffLoading = true
		state.diffPhase = "phase1"
		state.cx:render()
		diff.resolve_base(state.diffPath, state.diffBaseRef or "", guard, function(sha: string?, ref_used: string?, err: string?)
			if not guard() then
				return
			end
			state.diffBaseLoading = false
			if err or not sha then
				state.diffLoading = false
				state.diffPhase = "error"
				state.diffError = "Base ref: " .. worktree.safe_text(err or "could not resolve base", 300)
				state.cx:render()
				return
			end
			state.diffBaseSha = sha
			state.diffBaseRefUsed = ref_used
			state.diffBaseError = nil
			diff_run_phase1(state, gen, guard, {
				scope = "branch",
				base_sha = sha,
				hide_whitespace = state.diffHideWhitespace == true,
			})
		end)
	elseif scope == "commits" then
		if not diff.sha_ok(state.diffCommitSha) then
			state.diffLoading = true
			state.diffPhase = "phase1"
			state.cx:render()
			diff_load_commits(state, gen, guard, function()
				if not guard() then
					return
				end
				if state.diffScope == "commits" and diff.sha_ok(state.diffCommitSha) then
					diff_run_phase1(state, gen, guard, {
						scope = "commits",
						commit_sha = state.diffCommitSha,
						hide_whitespace = state.diffHideWhitespace == true,
					})
				else
					state.diffLoading = false
					state.diffPhase = "ready"
					state.diffFiles = {}
					state.diffExpanded = {}
					state.cx:render()
				end
			end)
		else
			state.diffLoading = true
			state.diffPhase = "phase1"
			state.cx:render()
			diff_run_phase1(state, gen, guard, {
				scope = "commits",
				commit_sha = state.diffCommitSha,
				hide_whitespace = state.diffHideWhitespace == true,
			})
		end
	else
		state.diffLoading = true
		state.diffPhase = "phase1"
		state.cx:render()
		diff_run_phase1(state, gen, guard, {
			scope = "uncommitted",
			hide_whitespace = state.diffHideWhitespace == true,
		})
	end
end

local function diff_start_load(state: State)
	local gen = (state.diffGen or 0) + 1
	state.diffGen = gen
	state.diffLoading = true
	state.diffError = nil
	state.diffPhase = "phase1"
	state.diffFiles = {}
	state.diffExpanded = {}
	state.diffOpts = nil
	state.diffBaseError = nil
	state.diffCommitsError = nil
	state.diffBaseLoading = false
	state.diffCommitsLoading = false
	local path, err = validate_diff_target(state.diffPath)
	if not path then
		state.diffLoading = false
		state.diffPhase = "error"
		state.diffError = err or "invalid worktree path"
		state.cx:render()
		return
	end
	local guard = function(): boolean
		return diff_alive(state) and state.diffGen == gen and state.mode == "diff"
	end
	state.cx:render()
	diff_load_base_options(state, gen, guard)
	diff_load_branch(state, gen, guard)
	if state.diffScope == "commits" and diff.sha_ok(state.diffCommitSha) then
		diff_load_commits(state, gen, guard)
	end
	diff_begin_phase1(state, gen, guard)
end

function diff_request_file(state: State, index: number)
	local file = state.diffFiles[index]
	if type(file) ~= "table" then
		return
	end
	local gen = state.diffGen or 0
	local guard = function(): boolean
		return diff_alive(state) and state.diffGen == gen and state.mode == "diff"
	end
	if not guard() or file.patch_state == "loading" then
		return
	end
	state.diffExpanded[file.path] = true
	file.patch_state = "loading"
	file.patch_error = nil
	state.cx:render()
	diff.load_patch(state.diffPath, state.diffOpts or {}, file, guard, function(raw: string?, err: string?)
		if not guard() then
			return
		end
		apply_file_patch(file, raw, err, false)
		state.cx:render()
	end)
end

local function diff_back(state: State, cx: BlockCx?)
	if state.diffBlock then
		return
	end
	local c = cx or state.cx
	state.diffGen = (state.diffGen or 0) + 1
	state.diffLoading = false
	state.diffPhase = "idle"
	state.diffError = nil
	state.diffFiles = {}
	state.diffExpanded = {}
	state.diffOpts = nil
	state.mode = if state.diffReturnMode == "detail" and state.detailItem then "detail" else "list"
	state.diffReturnMode = "list"
	state.focus = nil
	if c then
		c:frame({ { "focus", tern.json.null } })
		c:render()
	end
end

local function open_inline_diff(state: State, path: string, item: any?)
	local cx = state.cx
	local clean, err = validate_diff_target(path)
	if not clean then
		cx:toast("error", err or "invalid worktree path")
		return
	end
	local meta_item = if item then item else { kind = "worktree", path = clean, repo = state.detailItem and state.detailItem.repo or "", repoRoot = state.detailCloneRoot or "" }
	local meta = worktree_meta_for_item(meta_item, clean)
	if not meta then
		meta = worktree.get_meta(clean)
	end
	if not meta then
		cx:toast("error", "Worktree is not registered")
		return
	end
	state.diffReturnMode = if state.mode == "detail" then "detail" else "list"
	reset_diff_view(state)
	state.mode = "diff"
	state.diffPath = clean
	state.diffMeta = meta
	state.diffDisplayName = if meta and meta.displayName and meta.displayName ~= "" then meta.displayName else worktree.fallback_display(meta and meta.repo or (item and item.repo) or "")
	state.diffBranch = if item and type(item.branch) == "string" then item.branch else (if type(state.detailCheckout) == "table" and type(state.detailCheckout.branch) == "string" then state.detailCheckout.branch else "")
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	diff_start_load(state)
end

local function request_diff_popout(state: State, path: string)
	if state.diffBlock then
		state.cx:toast("info", "Diff is already popped out")
		return
	end
	local clean, err = validate_diff_target(path)
	if not clean then
		state.cx:toast("error", err or "invalid worktree path")
		return
	end
	local meta = worktree.get_meta(clean)
	if not meta then
		state.cx:toast("error", "Worktree is not registered")
		return
	end
	queue_pending_entry(clean, {
		prompt = "",
		kind = "diff",
		repo = meta.repo or "",
		number = 0,
		branch = state.diffBranch or "",
	})
	state.cx:open("tern-git-tasks://diff?path=" .. url.encode(clean))
	state.cx:toast("success", "Opening diff block", clean)
end

local function diff_handle_line(state: State, ev: any, cx: BlockCx)
	local token = tostring(ev.value or "")
	local idx = tonumber(string.match(token, "^f(%d+)$") or "")
	if not idx then
		return
	end
	local file = state.diffFiles[idx]
	if type(file) ~= "table" then
		return
	end
	local side = if ev.side == "old" then "old" else "new"
	local old_no = tonumber(ev.old)
	local new_no = tonumber(ev.new)
	local line_no = if side == "old" then (old_no or new_no) else (new_no or old_no)
	if not line_no or line_no < 1 or line_no ~= math.floor(line_no) then
		return
	end
	local ref = diff.line_ref(file.path, line_no)
	if diff.mod_held(ev.mods, "shift") or diff.mod_held(ev.mods, "alt") then
		local content = diff.find_line(file.patch or "", side, old_no, new_no)
		local marker = if old_no and new_no then " " elseif side == "old" then "-" else "+"
		local note = diff.build_review_note({
			path = file.path,
			side = side,
			old = old_no,
			new = new_no,
			line = line_no,
			content = content,
			marker = marker,
		})
		if #state.diffReviewNotes >= diff.MAX_REVIEW_NOTES then
			table.remove(state.diffReviewNotes, 1)
		end
		table.insert(state.diffReviewNotes, note)
		cx:toast("info", "Review note queued", ref)
	else
		cx:copy(ref)
		cx:toast("success", "Copied " .. ref, ref)
	end
	cx:render()
end

local function diff_handle_event(state: State, ev: UiEvent, cx: BlockCx)
	local eid = if type(ev.id) == "string" then ev.id else ""
	if ev.ev == "select" then
		if ends_with(eid, "diffScope") then
			if ev.item == "uncommitted" or ev.item == "branch" or ev.item == "commits" then
				state.diffScope = ev.item
				state.diffCommitSha = if ev.item == "commits" then state.diffCommitSha else nil
				state.diffError = nil
				diff_start_load(state)
			end
			return
		end
	elseif ev.ev == "change" then
		if ends_with(eid, "diffBaseRef") and type(ev.value) == "string" then
			if ev.value == "" or diff.ref_ok(ev.value) then
				state.diffBaseRef = ev.value
				state.diffBaseError = nil
				diff_start_load(state)
			end
			return
		elseif ends_with(eid, "diffCommitPick") and type(ev.value) == "string" then
			if diff.sha_ok(ev.value) then
				state.diffCommitSha = diff.normalize_sha(ev.value)
				diff_start_load(state)
			end
			return
		end
	elseif ev.ev == "toggle" and type(ev.key) == "string" then
		local idx_s = string.match(ev.key, "^filef(%d+)$")
		if idx_s then
			local idx = tonumber(idx_s)
			local file = if idx then state.diffFiles[idx] else nil
			if type(file) == "table" then
				if ev.collapsed == true then
					state.diffExpanded[file.path] = false
					cx:render()
				else
					state.diffExpanded[file.path] = true
					cx:render()
					if file.patch_state == "none" or file.patch_state == nil or file.patch_state == "error" then
						diff_request_file(state, idx)
					end
				end
			end
		end
		return
	elseif ev.ev == "action" then
		local act = ev.act
		if act == "diff.back" then
			diff_back(state, cx)
		elseif act == "diff.refresh" then
			diff_start_load(state)
		elseif act == "diff.mode" and type(ev.value) == "string" then
			if ev.value == "unified" or ev.value == "split" then
				state.diffMode = ev.value
				tern.kv.set(DIFF_KV_MODE, state.diffMode)
				cx:render()
			end
		elseif act == "diff.toggleWrap" then
			state.diffWrap = not (state.diffWrap == true)
			cx:render()
		elseif act == "diff.toggleWhitespace" then
			state.diffHideWhitespace = not (state.diffHideWhitespace == true)
			diff_start_load(state)
		elseif act == "diff.toggleTests" then
			state.diffHideTests = not (state.diffHideTests == true)
			if not state.diffHideTests then
				local n = 0
				for _, f in diff.visible_files(state.diffFiles or {}, false) do
					if state.diffExpanded[f.path] == nil then
						state.diffExpanded[f.path] = n < diff.MAX_AUTO_EXPANDED
					end
					if state.diffExpanded[f.path] then
						n += 1
					end
				end
			end
			cx:render()
		elseif act == "diff.toggleTree" then
			state.diffTreeOpen = not (state.diffTreeOpen == true)
			tern.kv.set(DIFF_KV_TREE, state.diffTreeOpen)
			cx:render()
		elseif act == "diff.popout" then
			if state.diffBlock then
				cx:toast("info", "Diff is already popped out")
			else
				request_diff_popout(state, state.diffPath)
			end
		elseif act == "diff.expandAll" then
			for _, f in diff.visible_files(state.diffFiles or {}, state.diffHideTests == true) do
				state.diffExpanded[f.path] = true
			end
			cx:render()
		elseif act == "diff.collapseAll" then
			for _, f in diff.visible_files(state.diffFiles or {}, state.diffHideTests == true) do
				state.diffExpanded[f.path] = false
			end
			cx:render()
		elseif act == "diff.load" and type(ev.value) == "string" then
			local idx = tonumber(string.match(ev.value, "^f(%d+)$") or "")
			if idx then
				diff_request_file(state, idx)
			end
		elseif act == "diff.line" and type(ev.value) == "string" then
			diff_handle_line(state, ev, cx)
		elseif act == "diff.copyNotes" then
			local notes = if type(state.diffReviewNotes) == "table" then state.diffReviewNotes else {}
			if #notes > 0 then
				cx:copy(table.concat(notes, "\n\n"))
				cx:toast("success", "Copied review notes", tostring(#notes) .. " note(s)")
			end
		elseif act == "diff.clearNotes" then
			state.diffReviewNotes = {}
			cx:render()
		end
	end
end

local function diff_handle_key(state: State, key: Key, cx: BlockCx): boolean?
	local k = key.name
	if k == "r" then
		diff_start_load(state)
		return true
	elseif k == "escape" or k == "b" then
		if state.diffBlock then
			return false
		end
		diff_back(state, cx)
		return true
	elseif k == "t" then
		state.diffTreeOpen = not (state.diffTreeOpen == true)
		tern.kv.set(DIFF_KV_TREE, state.diffTreeOpen)
		cx:render()
		return true
	elseif k == "u" then
		state.diffMode = "unified"
		tern.kv.set(DIFF_KV_MODE, state.diffMode)
		cx:render()
		return true
	elseif k == "s" then
		state.diffMode = "split"
		tern.kv.set(DIFF_KV_MODE, state.diffMode)
		cx:render()
		return true
	elseif k == "w" then
		state.diffWrap = not (state.diffWrap == true)
		cx:render()
		return true
	elseif k == "h" then
		state.diffHideWhitespace = not (state.diffHideWhitespace == true)
		diff_start_load(state)
		return true
	end
	return false
end

local function open_rename_worktree(state: State, item: any)
	if not item or item.kind ~= "worktree" then
		return
	end
	local cx = state.cx
	local meta = worktree_meta_for_item(item)
	state.renameReturnMode = if state.mode == "detail" then "detail" else "list"
	state.mode = "renameWorktree"
	state.renamePath = item.path
	state.renameToken = util.item_token(item)
	state.renameText = if meta and meta.displayName ~= "" then meta.displayName else util.safe_text(item.branch or item.displayName or "", 80)
	state.renameError = nil
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function rename_back(state: State)
	local cx = state.cx
	state.mode = state.renameReturnMode or "list"
	state.renamePath = nil
	state.renameToken = nil
	state.renameError = nil
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function rename_save(state: State, cx: BlockCx)
	local path = state.renamePath
	if not path then
		rename_back(state)
		return
	end
	local name = worktree.clean_text(state.renameText, 80)
	if name == "" then
		state.renameError = "Name cannot be empty."
		cx:render()
		return
	end
	local meta, err = worktree.set_manual_name(path, name)
	if not meta then
		state.renameError = tostring(err or "Could not rename worktree.")
		cx:render()
		return
	end
	sync_attached_meta(state, path, meta)
	state.mode = state.renameReturnMode or "list"
	state.renamePath = nil
	state.renameToken = nil
	state.renameError = nil
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:toast("success", "Renamed worktree", name)
	cx:render()
end

local function rename_reset(state: State, cx: BlockCx)
	local path = state.renamePath
	if not path then
		rename_back(state)
		return
	end
	local meta, err = worktree.update_meta(path, nil, function(m: any)
		m.nameSource = "auto"
		return m
	end)
	if not meta then
		state.renameError = tostring(err or "Could not reset name.")
		cx:render()
		return
	end
	sync_attached_meta(state, path, meta)
	state.mode = state.renameReturnMode or "list"
	state.renamePath = nil
	state.renameToken = nil
	state.renameError = nil
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	refresh_worktree_meta_single(state, path, { check_pr = true, reset_auto = true })
end

local function reset_worktree_name(state: State, item: any)
	local path = item and item.path or ""
	local meta, err = worktree.update_meta(path, nil, function(m: any)
		m.nameSource = "auto"
		return m
	end)
	if not meta then
		state.cx:toast("error", tostring(err or "Could not reset name."))
		return
	end
	sync_attached_meta(state, path, meta)
	state.cx:render()
	refresh_worktree_meta_single(state, path, { check_pr = true, reset_auto = true })
end

local function dismiss_cleanup_prompt(state: State, path: string, meta: any)
	if not path or not meta or not meta.prNumber then
		return
	end
	local updated, err = worktree.set_dismissed(path, meta.prNumber, meta.prState)
	if not updated then
		state.cx:toast("error", tostring(err or "Could not dismiss cleanup prompt."))
		return
	end
	sync_attached_meta(state, path, updated)
	state.cx:render()
end

local function open_cleanup(state: State, item: any, path_override: string?)
	local cx = state.cx
	local path = worktree.canonical_path(path_override or (item and item.path) or "")
	if path == "" then
		return
	end
	local meta = worktree_meta_for_item(item, path)
	if not meta then
		cx:toast("error", "No worktree metadata found.")
		return
	end
	state.cleanupReturnMode = if state.mode == "detail" then "detail" else "list"
	state.mode = "cleanup"
	state.cleanupPath = path
	state.cleanupMeta = meta
	state.cleanupItem = item
	state.cleanupLoading = true
	state.cleanupBusy = false
	state.cleanupError = nil
	state.cleanupInspectError = nil
	state.cleanupDirtyCount = nil
	state.cleanupUnpushedCount = nil
	state.cleanupBranch = ""
	state.cleanupUpstream = nil
	state.cleanupBase = nil
	state.cleanupActiveCount = 0
	state.cleanupActiveTitles = {}
	state.cleanupDeleteBranch = worktree.default_delete_branch(meta.prState)
	state.cleanupForceBranchDelete = false
	state.focus = nil
	state.wtMetaGen += 1
	state.cleanupGen += 1
	local gen = state.cleanupGen
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	local function guard(): boolean
		return alive(state) and state.cleanupGen == gen and state.mode == "cleanup" and state.cleanupPath == path
	end
	worktree.inspect_cleanup_state(path, guard, function(fresh: any, err: string?)
		if not guard() then
			return
		end
		if err or not fresh then
			state.cleanupLoading = false
			state.cleanupInspectError = tostring(err or "could not inspect worktree")
			state.cleanupDirtyCount = nil
			state.cleanupUnpushedCount = nil
			state.cleanupBranch = ""
			state.cleanupUpstream = nil
			state.cleanupBase = nil
			state.cleanupActiveCount = 0
			state.cleanupActiveTitles = {}
			state.cleanupForceBranchDelete = false
			cx:render()
			return
		end
		state.cleanupDirtyCount = fresh.dirty
		state.cleanupUnpushedCount = fresh.unpushed
		state.cleanupBranch = fresh.branch
		state.cleanupUpstream = fresh.upstream
		state.cleanupBase = fresh.base
		state.cleanupForceBranchDelete = false
		worktree.check_active_panes(path, tern.pane.list(), guard, function(active_count: number, active_titles: { string }, pane_err: string?)
			if not guard() then
				return
			end
			state.cleanupLoading = false
			if pane_err then
				state.cleanupInspectError = tostring(pane_err)
				state.cleanupActiveCount = 0
				state.cleanupActiveTitles = {}
				cx:render()
				return
			end
			state.cleanupInspectError = nil
			state.cleanupActiveCount = active_count
			state.cleanupActiveTitles = active_titles
			cx:render()
		end)
	end)
end

local function cleanup_back(state: State)
	local cx = state.cx
	state.wtMetaGen += 1
	state.cleanupGen += 1
	state.mode = state.cleanupReturnMode or "list"
	state.cleanupPath = nil
	state.cleanupItem = nil
	state.cleanupMeta = nil
	state.cleanupLoading = false
	state.cleanupBusy = false
	state.cleanupError = nil
	state.cleanupInspectError = nil
	state.cleanupDirtyCount = nil
	state.cleanupUnpushedCount = nil
	state.cleanupActiveCount = 0
	state.cleanupActiveTitles = {}
	state.cleanupForceBranchDelete = false
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function cleanup_delete(state: State, cx: BlockCx, force: boolean)
	if state.cleanupBusy or state.cleanupLoading then
		return
	end
	local path = state.cleanupPath
	local meta = state.cleanupMeta
	if not path or not meta then
		return
	end
	if state.cleanupInspectError then
		state.cleanupError = "Cannot delete without a successful pre-flight check."
		cx:render()
		return
	end
	local pre = worktree.cleanup_preflight(state.cleanupDirtyCount, state.cleanupUnpushedCount)
	if not pre.known then
		state.cleanupError = "Cannot delete without a valid pre-flight check."
		cx:render()
		return
	end
	if pre.needs_force and not force then
		state.cleanupError = "Worktree has local changes; use Force delete."
		cx:render()
		return
	end
	if not pre.needs_force and force then
		state.cleanupError = "Force delete is only for dirty or unpushed worktrees."
		cx:render()
		return
	end
	if (state.cleanupActiveCount or 0) > 0 then
		state.cleanupError = "Close live panes using this worktree before deleting."
		cx:render()
		return
	end
	local repo_root = tostring(meta.repoRoot or (state.cleanupItem and state.cleanupItem.repoRoot) or "")
	if repo_root == "" then
		state.cleanupError = "Missing repository root for this worktree."
		cx:render()
		return
	end
	state.wtMetaGen += 1
	state.cleanupGen += 1
	local gen = state.cleanupGen
	state.cleanupBusy = true
	state.cleanupError = nil
	cx:render()
	local delete_branch = state.cleanupDeleteBranch == true
	local force_branch = state.cleanupForceBranchDelete == true
	local guard = function(): boolean
		return alive(state) and state.cleanupGen == gen and state.mode == "cleanup" and state.cleanupPath == path
	end
	worktree.delete_worktree(path, {
		repoRoot = repo_root,
		deleteBranch = delete_branch,
		forceBranch = force_branch,
		force = force,
		guard = guard,
	}, function(err: string?, info: any)
		if not alive(state) then
			return
		end
		if state.cleanupGen ~= gen or state.mode ~= "cleanup" then
			refresh_list(state, true, true)
			state.cx:render()
			return
		end
		state.cleanupBusy = false
		if err then
			state.cleanupError = tostring(err)
			cx:toast("error", state.cleanupError)
			cx:render()
			return
		end
		local warning = if type(info) == "table" then info.branch_warning else nil
		worktree.archive_deleted(path, meta, {
			branch = state.cleanupBranch,
			worktreeDeleted = true,
			branchDeleted = type(info) == "table" and info.branch_deleted == true,
			note = if warning then warning else "",
		})
		reconcile_settled()
		state.mode = state.cleanupReturnMode or "list"
		state.cleanupPath = nil
		state.cleanupItem = nil
		state.cleanupMeta = nil
		state.cleanupError = nil
		state.cleanupInspectError = nil
		state.cleanupDirtyCount = nil
		state.cleanupUnpushedCount = nil
		state.cleanupActiveCount = 0
		state.cleanupActiveTitles = {}
		state.cleanupForceBranchDelete = false
		state.focus = nil
		cx:frame({ { "focus", tern.json.null } })
		if warning and warning ~= "" then
			cx:toast("warning", "Thread settled; worktree deleted, branch kept", tostring(warning))
		else
			cx:toast("success", "Thread settled; worktree deleted", tostring(meta.displayName or path))
		end
		refresh_list(state, true, true)
		cx:render()
	end)
end

local function open_settings(state: State)
	local cx = state.cx
	state.returnMode = if state.mode == "start" then "start" else "list"
	state.mode = "settings"
	state.settingsReposText = table.concat(state.repos, "\n")
	state.settingsRootsText = table.concat(state.cloneRoots, "\n")
	-- Read live: another VM (or a hand edit) may have changed it since init.
	state.agentCommand = util.clean_agent_command(tern.kv.get("agentCommand"))
	state.settingsAgentText = state.agentCommand
	state.settingsSaved = false
	state.settingsDirty = false
	state.pickerDirty = false
	state.err = nil
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function save_settings(state: State)
	local cx = state.cx
	local old_repos_key = util.repos_signature(state.repos)
	local old_roots = table.concat(state.cloneRoots, "\n")
	local repos = util.parse_repo_list(state.settingsReposText)
	local roots = util.parse_clone_roots(state.settingsRootsText)
	local agentCommand = util.clean_agent_command(state.settingsAgentText)
	state.repos = repos
	state.cloneRoots = roots
	state.agentCommand = agentCommand
	persist_config(state)
	state.settingsReposText = table.concat(repos, "\n")
	state.settingsRootsText = table.concat(roots, "\n")
	state.settingsAgentText = agentCommand
	state.settingsSaved = true
	state.settingsDirty = false
	state.pickerDirty = false
	state.err = nil
	state.selectedKey = nil
	state.repoFilter = {}
	local new_repos_key = util.repos_signature(state.repos)
	if new_repos_key ~= old_repos_key then
		state.itemsCache = load_items_cache(new_repos_key, allowed_repo_set(state.repos))
		state.items = {}
		state.fetchedAt = nil
	elseif table.concat(state.cloneRoots, "\n") ~= old_roots then
		if type(state.itemsCache) == "table" then
			state.itemsCache["worktree"] = nil
			tern.kv.set(ITEMS_CACHE_KEY, state.itemsCache)
		end
	end
	cx:toast("success", "Settings saved")
	cx:render()
	-- Save refreshes the list once; returning to the list through Back must not
	-- trigger a second redundant refresh.
	refresh_list(state, true, true)
end

local function open_picker(state: State)
	local cx = state.cx
	state.pickerReturn = if state.mode == "settings" then "settings" elseif state.mode == "start" then "start" else "list"
	state.mode = "picker"
	state.pickerDirty = false
	state.pickerQuery = ""
	state.pickerError = nil
	state.pickerRepos = nil
	state.pickerLoading = true
	state.pickerSelected = nil
	state.focus = nil
	state.pickerGen += 1
	local gen = state.pickerGen
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	gh.list_user_repos(100, function(repos: any, err: string?)
		if not alive(state) or state.pickerGen ~= gen or state.mode ~= "picker" then
			return
		end
		state.pickerLoading = false
		if err then
			state.pickerError = err
		else
			state.pickerRepos = repos
			if repos[1] then
				state.pickerSelected = repos[1].repo
			end
		end
		cx:render()
	end)
end

local function picker_back(state: State)
	local cx = state.cx
	local dirty = state.pickerDirty == true
	state.pickerDirty = false
	state.pickerGen += 1
	state.pickerLoading = false
	local target = state.pickerReturn or "list"
	state.pickerReturn = "list"
	state.mode = target
	state.focus = nil
	if target == "settings" then
		state.settingsReposText = table.concat(state.repos, "\n")
		if dirty then
			state.settingsDirty = true
		end
	elseif target == "start" then
		if dirty then
			refresh_list(state, true, true)
		end
		cx:frame({ { "focus", tern.json.null } })
		if start_page.start_enter then
			start_page.start_enter(state)
			return
		end
	else
		state.selectedKey = nil
		if dirty then
			refresh_list(state, true, true)
		end
	end
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function toggle_repo(state: State, repo: string)
	local cx = state.cx
	local removed = false
	for i, r in state.repos do
		if r == repo then
			table.remove(state.repos, i)
			removed = true
			break
		end
	end
	if not removed then
		if #state.repos >= util.MAX_SELECTED_REPOS then
			cx:toast("info", "Keeping the first 50 repositories.")
			return
		end
		table.insert(state.repos, repo)
	end
	state.pickerDirty = true
	persist_repos(state)
	state.settingsReposText = table.concat(state.repos, "\n")
end

local function submit_comment(state: State)
	local cx = state.cx
	local item = state.detailItem
	if not item or state.busy then
		return
	end
	local body = util.trim(state.comment)
	if body == "" then
		return
	end
	state.busy = true
	state.err = nil
	local gen = state.detailGen
	cx:render()
	gh.comment(item, body, function(err: string?)
		if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
			return
		end
		state.busy = false
		if err then
			state.err = err
			cx:toast("error", err)
		else
			state.comment = ""
			state.err = nil
			state.focus = nil
			cx:frame({ { "focus", tern.json.null } })
			cx:toast("success", "Comment posted")
			fetch_detail(state, item)
			refresh_item_repo(state, item)
		end
		cx:render()
	end)
end

local function copy_checkout_command(state: State)
	local cx = state.cx
	local item = state.detailItem
	if not item then
		return
	end
	local cmd = util.format_checkout_cmd(item)
	if cmd == "" then
		cx:toast("error", "No checkout command for this item.")
		return
	end
	cx:copy(cmd)
	cx:toast("info", "Copied checkout command", cmd)
end

local function action_field_next(state: State, dir: number): string?
	local order: { string }
	if state.mode == "settings" then
		order = { "settingsRepos", "settingsRoots", "settingsAgent" }
	elseif state.mode == "setup" then
		order = { "setupBranch", "setupSkill" }
		if not state.setupCloneRoot then
			table.insert(order, "setupTarget")
		end
	elseif state.mode == "detail" then
		order = { "comment" }
	elseif state.mode == "picker" then
		order = { "pickerQuery" }
	elseif state.mode == "newWorktree" then
		order = { "newWorktreeNote" }
	elseif state.mode == "newRepo" then
		order = { "newRepoName" }
	elseif state.mode == "renameWorktree" then
		order = { "renameText" }
	elseif state.mode == "start" then
		order = { "startPrompt" }
	else
		order = { "query" }
	end
	local current = state.focus
	local idx = 0
	for i, name in order do
		if name == current then
			idx = i
			break
		end
	end
	if idx == 0 then
		idx = if dir > 0 then 0 else 1
	end
	local next_idx = ((idx - 1 + dir) % #order) + 1
	return order[next_idx]
end

local function handle_focus_key(state: State, key: Key, cx: BlockCx): boolean
	local field = state.focus
	if not field then
		return false
	end
	if field == "startPrompt" and state.startCompKind then
		if key.name == "escape" then
			state.startCompDismissed = state.startPrompt or ""
			start_page.start_comp_clear(state)
			return true
		elseif key.name == "up" then
			return start_page.start_comp_move(state, -1)
		elseif key.name == "down" then
			return start_page.start_comp_move(state, 1)
		elseif (key.name == "enter" and not key.shift) or (key.name == "tab" and not key.shift) then
			if start_page.start_comp_apply(state) then
				return true
			end
		end
	end
	if key.name == "escape" then
		focus_field(state, cx, nil)
		return true
	end
	if key.name == "tab" then
		local next_field = action_field_next(state, if key.shift then -1 else 1)
		if next_field then
			focus_field(state, cx, next_field)
		end
		return true
	end
	if key.ctrl or key.meta then
		if key.name == "enter" and field == "comment" then
			submit_comment(state)
			return true
		elseif key.name == "s" and (field == "settingsRepos" or field == "settingsRoots" or field == "settingsAgent") then
			save_settings(state)
			return true
		end
		return false
	end
	local multiline = field == "comment" or field == "settingsRepos" or field == "settingsRoots" or field == "startPrompt"
	if field == "startPrompt" then
		local cur = get_field_text(state, field)
		local cursor = util.utf16_clamp(cur, state.startPromptCursor)
		local byte_cursor = util.utf16_to_byte(cur, cursor)
		local function prompt_changed(text: string, next_cursor: number)
			set_field_text(state, field, text)
			state.startPromptCursor = util.utf16_clamp(text, next_cursor)
			update_field_after_change(state, field)
			state.startCompDismissed = nil
			start_page.start_comp_sync(state)
		end
		local function insert_text(raw: string)
			if raw == "" then
				return
			end
			if #raw > 8192 then
				raw = string.sub(raw, 1, 8192)
			end
			local clean = util.safe_text(raw, true)
			clean = string.gsub(clean, "\r\n?", "\n")
			if clean == "" then
				return
			end
			local limit = max_len_for(field)
			local before = string.sub(cur, 1, byte_cursor)
			local after = string.sub(cur, byte_cursor + 1)
			local room = limit - (#before + #after)
			if room <= 0 then
				return
			end
			if #clean > room then
				clean = util.truncate_utf8(clean, room)
			end
			if clean == "" then
				return
			end
			local next_text, next_cursor = util.utf16_splice(cur, cursor, cursor, clean)
			prompt_changed(next_text, next_cursor)
		end
		if key.name == "paste" and start_page.start_paste_image(state, key.text) then
			cx:render()
			return true
		end
		if key.name == "enter" then
			if key.shift then
				insert_text("\n")
			else
				focus_field(state, cx, nil)
				start_submit(state)
			end
			return true
		elseif key.name == "left" then
			state.startPromptCursor = util.utf16_prev(cur, cursor)
			return true
		elseif key.name == "right" then
			state.startPromptCursor = util.utf16_next(cur, cursor)
			return true
		elseif key.name == "home" then
			local line_start = 0
			for i = byte_cursor, 1, -1 do
				if string.byte(cur, i) == 10 then
					line_start = i
					break
				end
			end
			state.startPromptCursor = util.byte_to_utf16(cur, line_start)
			return true
		elseif key.name == "end" then
			local nl = string.find(cur, "\n", byte_cursor + 1, true)
			local end_byte = if nl then nl - 1 else #cur
			state.startPromptCursor = util.byte_to_utf16(cur, end_byte)
			return true
		elseif key.name == "up" or key.name == "down" then
			local line_start = 0
			for i = byte_cursor, 1, -1 do
				if string.byte(cur, i) == 10 then
					line_start = i
					break
				end
			end
			local col = util.utf16_len(string.sub(cur, line_start + 1, byte_cursor))
			local target_byte = byte_cursor
			if key.name == "up" then
				if line_start > 0 then
					local prev_end = line_start - 1
					local prev_start = 0
					for i = prev_end, 1, -1 do
						if string.byte(cur, i) == 10 then
							prev_start = i
							break
						end
					end
					local text = string.sub(cur, prev_start + 1, prev_end)
					local units = math.min(col, util.utf16_len(text))
					target_byte = prev_start + util.utf16_to_byte(text, units)
				end
			else
				local nl = string.find(cur, "\n", byte_cursor + 1, true)
				if nl then
					local next_end = string.find(cur, "\n", nl + 1, true)
					local end_pos = if next_end then next_end - 1 else #cur
					local text = string.sub(cur, nl + 1, end_pos)
					local units = math.min(col, util.utf16_len(text))
					target_byte = nl + util.utf16_to_byte(text, units)
				end
			end
			state.startPromptCursor = util.byte_to_utf16(cur, target_byte)
			return true
		elseif key.name == "backspace" then
			if cursor > 0 then
				local from = util.utf16_prev(cur, cursor)
				local next_text, next_cursor = util.utf16_splice(cur, from, cursor, "")
				prompt_changed(next_text, next_cursor)
			end
			return true
		elseif key.name == "delete" then
			if cursor < util.utf16_len(cur) then
				local to = util.utf16_next(cur, cursor)
				local next_text, next_cursor = util.utf16_splice(cur, cursor, to, "")
				prompt_changed(next_text, next_cursor)
			end
			return true
		end
		local typed = key.text
		if (key.name == "space" or key.name == "paste") and (typed == nil or typed == "") then
			typed = " "
		end
		if typed and typed ~= "" and not key.alt then
			insert_text(typed)
			return true
		end
		return false
	end
	if key.name == "enter" then
		if multiline then
			local cur = get_field_text(state, field)
			if #cur < max_len_for(field) then
				set_field_text(state, field, cur .. "\n")
				update_field_after_change(state, field)
			end
		elseif field == "pickerQuery" then
			focus_field(state, cx, nil)
			if state.pickerSelected then
				toggle_repo(state, state.pickerSelected)
			end
		elseif state.mode == "setup" then
			focus_field(state, cx, nil)
			setup_primary(state)
		elseif state.mode == "newRepo" and field == "newRepoName" then
			focus_field(state, cx, nil)
			create_new_repo(state, true)
		elseif state.mode == "renameWorktree" and field == "renameText" then
			focus_field(state, cx, nil)
			rename_save(state, cx)
		else
			focus_field(state, cx, nil)
		end
		return true
	end
	if key.name == "backspace" then
		set_field_text(state, field, remove_last_char(get_field_text(state, field)))
		update_field_after_change(state, field)
		return true
	end
	local typed = key.text
	if (key.name == "space" or key.name == "paste") and (typed == nil or typed == "") then
		typed = " "
	end
	if typed and typed ~= "" and not key.alt then
		if not multiline then
			typed = string.gsub(typed, "[\r\n]+", " ")
		end
		local cur = get_field_text(state, field)
		local joined = cur .. typed
		local limit = max_len_for(field)
		if #joined > limit then
			joined = string.sub(joined, 1, limit)
		end
		set_field_text(state, field, joined)
		update_field_after_change(state, field)
		return true
	end
	return false
end

local function cycle(list: { string }, current: string): string
	for i, v in list do
		if v == current then
			return list[(i % #list) + 1]
		end
	end
	return list[1]
end

local function handle_list_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "n" then
		open_new_worktree(state)
		return true
	end
	if #state.repos == 0 then
		if k == "," then
			open_settings(state)
			return true
		end
		return false
	end
	if k == "up" or k == "k" then
		return move_selection(state, -1)
	elseif k == "down" or k == "j" then
		return move_selection(state, 1)
	elseif k == "home" then
		return move_selection(state, -100000)
	elseif k == "end" then
		return move_selection(state, 100000)
	elseif k == "page_up" then
		return move_selection(state, -10)
	elseif k == "page_down" then
		return move_selection(state, 10)
	elseif k == "enter" then
		local item = find_visible_item(state, state.selectedKey)
		if not item then
			return false
		end
		if item.kind == "worktree" then
			open_existing_worktree(state, item, item.path, item.branch)
		else
			open_detail(state, item)
		end
		return true
	elseif k == "d" then
		local item = find_visible_item(state, state.selectedKey)
		if item and item.kind == "worktree" then
			open_inline_diff(state, item.path, item)
			return true
		end
		return false
	elseif k == "r" then
		local selected = find_visible_item(state, state.selectedKey)
		if selected and selected.kind == "worktree" then
			open_rename_worktree(state, selected)
		else
			refresh_list(state, false, true)
		end
		return true
	elseif k == "/" then
		focus_field(state, cx, "query")
		return true
	elseif k == "f" then
		local list = { "open", "all", "closed", "changes" }
		state.filter.state = cycle(list, state.filter.state)
		persist_filter(state)
		state.selectedKey = nil
		switch_filter_bucket(state, cx)
		return true
	elseif k == "t" then
		local list = { "all", "pr", "issue", "worktree" }
		local previous = state.filter.kind
		state.filter.kind = cycle(list, previous)
		persist_filter(state)
		state.selectedKey = nil
		if state.filter.kind == "worktree" or previous == "worktree" then
			switch_filter_bucket(state, cx)
		else
			sync_selection(state)
			cx:render()
		end
		return true
	elseif k == "o" then
		local list = { "updated", "created", "repo" }
		state.filter.sort = cycle(list, state.filter.sort)
		persist_filter(state)
		sync_selection(state)
		return true
	elseif k == "g" then
		state.filter.group = not state.filter.group
		persist_filter(state)
		return true
	elseif k == "," then
		open_settings(state)
		return true
	elseif k == "w" then
		local item = find_visible_item(state, state.selectedKey)
		if item and item.kind ~= "worktree" then
			open_setup(state, item)
			return true
		end
		return false
	elseif k == "escape" then
		if state.query ~= "" then
			state.query = ""
			state.selectedKey = nil
			sync_selection(state)
			return true
		end
	end
	return false
end

local function handle_detail_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "d" then
		if type(state.detailWorktree) == "string" then
			open_inline_diff(state, state.detailWorktree, state.detailItem)
			return true
		end
		return false
	elseif k == "escape" then
		state.mode = "list"
		state.detailItem = nil
		state.focus = nil
		state.busy = false
		state.err = nil
		cx:frame({ { "focus", tern.json.null } })
		return true
	elseif k == "c" then
		focus_field(state, cx, "comment")
		return true
	elseif k == "w" then
		if state.detailItem then
			open_setup(state, state.detailItem)
			return true
		end
	elseif k == "p" and state.detailItem and state.detailItem.kind == "pr" then
		launch_pr_review(state, state.detailItem)
		return true
	elseif k == "r" then
		if state.detailItem then
			reload_detail(state)
			return true
		end
	end
	return false
end

local function leave_settings(state: State, cx: BlockCx)
	local target = state.returnMode or "list"
	state.returnMode = "list"
	state.mode = target
	state.focus = nil
	state.selectedKey = nil
	state.err = nil
	local dirty = state.settingsDirty == true
	state.settingsDirty = false
	cx:frame({ { "focus", tern.json.null } })
	if dirty then
		refresh_list(state, true, true)
	end
	if target == "start" then
		if start_page.start_enter then
			start_page.start_enter(state)
			return
		end
	end
	cx:render()
end

local function handle_settings_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if (key.ctrl or key.meta) and k == "s" then
		save_settings(state)
		return true
	end
	if k == "escape" then
		leave_settings(state, cx)
		return true
	elseif k == "tab" or k == "e" then
		focus_field(state, cx, "settingsRepos")
		return true
	elseif k == "r" then
		focus_field(state, cx, "settingsRoots")
		return true
	elseif k == "a" then
		focus_field(state, cx, "settingsAgent")
		return true
	elseif k == "p" then
		open_picker(state)
		return true
	end
	return false
end

local function picker_move(state: State, delta: number): boolean
	local vis = views.picker_visible(state)
	if #vis == 0 then
		return false
	end
	local idx = 0
	for i, r in vis do
		if r.repo == state.pickerSelected then
			idx = i
			break
		end
	end
	if idx == 0 then
		idx = 1
	end
	local target = math.clamp(idx + delta, 1, #vis)
	state.pickerSelected = vis[target].repo
	return true
end

local function handle_picker_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "escape" then
		picker_back(state)
		return true
	elseif k == "up" or k == "k" then
		return picker_move(state, -1)
	elseif k == "down" or k == "j" then
		return picker_move(state, 1)
	elseif k == "home" then
		return picker_move(state, -100000)
	elseif k == "end" then
		return picker_move(state, 100000)
	elseif k == "enter" then
		if state.pickerSelected then
			toggle_repo(state, state.pickerSelected)
			return true
		end
		return false
	elseif k == "/" then
		focus_field(state, cx, "pickerQuery")
		return true
	elseif k == "r" then
		open_picker(state)
		return true
	end
	return false
end

local function handle_setup_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "escape" then
		setup_back(state)
		return true
	elseif k == "tab" then
		focus_field(state, cx, "setupBranch")
		return true
	elseif k == "enter" then
		setup_primary(state)
		return true
	end
	return false
end

local function handle_new_worktree_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if state.nwRepoOpen then
		if k == "escape" then
			new_worktree_close_repo(state)
		elseif k == "up" then
			new_worktree_move_active(state, -1)
			cx:render()
		elseif k == "down" then
			new_worktree_move_active(state, 1)
			cx:render()
		elseif k == "enter" then
			if state.nwRepoActive then
				new_worktree_select_repo(state, state.nwRepoActive)
			else
				new_worktree_close_repo(state)
			end
		elseif k == "backspace" then
			state.nwRepoQuery = remove_last_char(state.nwRepoQuery or "")
			new_worktree_query_changed(state)
			cx:render()
		else
			local typed = key.text
			if (k == "space" or k == "paste") and (typed == nil or typed == "") then
				typed = " "
			end
			if typed and typed ~= "" and not key.ctrl and not key.meta and not key.alt then
				typed = string.gsub(typed, "[\r\n]+", " ")
				local q = (state.nwRepoQuery or "") .. typed
				if #q > 120 then
					q = string.sub(q, 1, 120)
				end
				state.nwRepoQuery = q
				new_worktree_query_changed(state)
				cx:render()
			end
		end
		return true
	end
	if k == "escape" then
		new_worktree_back(state)
		return true
	elseif k == "tab" then
		focus_field(state, cx, "newWorktreeNote")
		return true
	elseif k == "enter" or k == "space" or k == "down" then
		new_worktree_open_repo(state, "")
		return true
	elseif k == "/" then
		new_worktree_open_repo(state, "")
		return true
	end
	local typed = key.text
	if k == "paste" and (typed == nil or typed == "") then
		typed = nil
	end
	if typed and typed ~= "" and not key.ctrl and not key.meta and not key.alt then
		typed = string.gsub(typed, "[\r\n]+", " ")
		new_worktree_open_repo(state, string.sub(typed, 1, 120))
		return true
	end
	return false
end

local function handle_new_repo_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "escape" then
		new_repo_back(state)
		return true
	elseif k == "tab" then
		focus_field(state, cx, "newRepoName")
		return true
	elseif k == "enter" then
		create_new_repo(state, true)
		return true
	end
	return false
end

local function handle_rename_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "escape" then
		rename_back(state)
		return true
	elseif k == "tab" then
		focus_field(state, cx, "renameText")
		return true
	elseif k == "enter" then
		rename_save(state, cx)
		return true
	end
	return false
end

local function handle_cleanup_key(state: State, key: Key, _cx: BlockCx): boolean
	if key.name == "escape" then
		cleanup_back(state)
		return true
	end
	return false
end

local function handle_action(state: State, ev: UiEvent, cx: BlockCx)
	local act = ev.act
	local value = ev.value
	if act == nil then
		return
	end
	local item = state.detailItem

	if act == "refresh" then
		refresh_list(state, false, true)
	elseif act == "start.list" then
		state.mode = "list"
		state.focus = nil
		sync_selection(state)
		cx:render()
		refresh_list(state, false, true)
		arm_poll(state, POLL_MS)
	elseif act == "start.go" then
		start_submit(state)
	elseif act == "start.mode" and type(value) == "string" then
		if value == "pr" or value == "worktree" or value == "repo" then
			state.startMode = value
			state.startError = nil
			clipboard.cancel(state)
			if value ~= "worktree" then
				state.startImages = {}
				state.startImageSeq = 0
			end
			state.startRepoOpen = false
			state.startRepoQuery = ""
			state.startRepoActive = nil
			start_page.start_comp_clear(state)
			state.startCompDismissed = nil
			state.focus = "startPrompt"
			if FIELD_IDS.startPrompt then
				cx:frame({ { "focus", FIELD_IDS.startPrompt } })
			end
			cx:render()
		end
	elseif act == "start.skills" then
		start_page.start_comp_open(state, "skill")
	elseif act == "start.files" then
		start_page.start_comp_open(state, "file")
	elseif act == "start.recent" and type(value) == "string" then
		start_page.start_select_repo(state, value)
	elseif act == "newWorktree" then
		open_new_worktree(state)
	elseif act == "newWorktree.back" then
		new_worktree_back(state)
	elseif act == "newWorktree.cloneFirst" then
		new_worktree_clone_first(state)
	elseif act == "newWorktree.createOpen" then
		create_new_worktree(state, true)
	elseif act == "newWorktree.createOnly" then
		create_new_worktree(state, false)
	elseif act == "newRepo" then
		open_new_repo(state)
	elseif act == "newRepo.back" then
		new_repo_back(state)
	elseif act == "newRepo.createOpen" then
		create_new_repo(state, true)
	elseif act == "newRepo.createOnly" then
		create_new_repo(state, false)
	elseif act == "openSettings" then
		open_settings(state)
	elseif act == "openPicker" then
		open_picker(state)
	elseif string.sub(act, 1, 8) == "wt.diff:" then
		local it = find_item_by_token(state, string.sub(act, 9))
		if it and it.kind == "worktree" then
			open_inline_diff(state, it.path, it)
		end
	elseif act == "detail.diff" then
		if type(state.detailWorktree) == "string" then
			open_inline_diff(state, state.detailWorktree, state.detailItem)
		end
	elseif string.sub(act, 1, 10) == "wt.rename:" then
		local it = find_item_by_token(state, string.sub(act, 11))
		if it and it.kind == "worktree" then
			open_rename_worktree(state, it)
		end
	elseif string.sub(act, 1, 13) == "wt.resetName:" then
		local it = find_item_by_token(state, string.sub(act, 14))
		if it and it.kind == "worktree" then
			reset_worktree_name(state, it)
		end
	elseif string.sub(act, 1, 11) == "wt.cleanup:" then
		local it = find_item_by_token(state, string.sub(act, 12))
		if it and it.kind == "worktree" then
			open_cleanup(state, it)
		end
	elseif string.sub(act, 1, 8) == "wt.keep:" then
		local it = find_item_by_token(state, string.sub(act, 9))
		if it and it.kind == "worktree" then
			local meta = worktree_meta_for_item(it)
			dismiss_cleanup_prompt(state, it.path, meta)
		end
	elseif act == "wt.renameSave" then
		rename_save(state, cx)
	elseif act == "wt.renameCancel" then
		rename_back(state)
	elseif act == "wt.renameReset" then
		rename_reset(state, cx)
	elseif act == "cleanup.cancel" then
		cleanup_back(state)
	elseif act == "cleanup.delete" then
		cleanup_delete(state, cx, false)
	elseif act == "cleanup.force" then
		cleanup_delete(state, cx, true)
	elseif act == "detail.cleanupWorktree" then
		if type(state.detailWorktree) == "string" then
			open_cleanup(state, { path = state.detailWorktree, repo = item and item.repo or "", repoRoot = state.detailCloneRoot or "" }, state.detailWorktree)
		end
	elseif act == "detail.keepWorktree" then
		if type(state.detailWorktree) == "string" then
			local meta = state.detailWorktreeMeta or worktree.get_meta(state.detailWorktree)
			dismiss_cleanup_prompt(state, state.detailWorktree, meta)
		end
	elseif string.sub(act, 1, 5) == "open:" then
		local it = find_item_by_token(state, string.sub(act, 6))
		if it then
			state.selectedKey = util.item_key(it)
			if it.kind == "worktree" then
				open_existing_worktree(state, it, it.path, it.branch)
			else
				open_detail(state, it)
			end
		end
	elseif act == "detail.back" then
		state.mode = "list"
		state.detailItem = nil
		state.focus = nil
		state.busy = false
		state.err = nil
		cx:frame({ { "focus", tern.json.null } })
	elseif act == "detail.reload" then
		reload_detail(state)
	elseif act == "detail.copyCheckout" then
		copy_checkout_command(state)
	elseif act == "detail.openGitHub" then
		if not item then
			return
		end
		local target = util.external_url(item.url)
		if target then
			cx:open(target)
		else
			cx:toast("error", "Refusing to open a non-GitHub URL.")
		end
	elseif act == "detail.requestApprove" then
		state.pendingApprove = true
	elseif act == "detail.cancelApprove" then
		state.pendingApprove = false
	elseif act == "detail.approve" then
		if not item or state.busy or not state.pendingApprove then
			return
		end
		state.busy = true
		state.err = nil
		local gen = state.detailGen
		gh.approve_pr(item, function(err: string?)
			if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.pendingApprove = false
				state.err = nil
				cx:toast("success", "Approved " .. util.item_ref(item))
				fetch_detail(state, item)
				refresh_item_repo(state, item)
			end
			cx:render()
		end)
	elseif act == "detail.closeItem" or act == "detail.reopenItem" then
		if not item or state.busy then
			return
		end
		local reopen = act == "detail.reopenItem" or item.state ~= "OPEN"
		state.busy = true
		state.err = nil
		local gen = state.detailGen
		gh.close_item(item, reopen, function(err: string?)
			if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.err = nil
				cx:toast("success", (if reopen then "Reopened " else "Closed ") .. util.item_ref(item))
				fetch_detail(state, item)
				refresh_item_repo(state, item)
			end
			cx:render()
		end)
	elseif act == "detail.merge" and type(value) == "string" then
		if value == "merge" or value == "squash" or value == "rebase" then
			state.pendingMerge = value
		end
	elseif act == "detail.cancelMerge" then
		state.pendingMerge = nil
	elseif act == "detail.confirmMerge" then
		if not item or state.busy or not state.pendingMerge then
			return
		end
		local method = state.pendingMerge
		state.busy = true
		state.err = nil
		local gen = state.detailGen
		gh.merge_pr(item, method, function(err: string?)
			if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.pendingMerge = nil
				state.err = nil
				cx:toast("success", "Merged " .. util.item_ref(item) .. " (" .. method .. ")")
				sync_pr_state_to_worktree_meta(state, item, "MERGED")
				local path = state.detailWorktree
				local base = tostring(item.baseRefName or "")
				if base == "" and type(state.detailCheckout) == "table" then
					base = tostring(state.detailCheckout.base or "")
				end
				if base == "" then
					base = "main"
				end
				local function refresh_after_merge()
					if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
						return
					end
					fetch_detail(state, item)
					refresh_item_repo(state, item)
					cx:render()
				end
				if type(path) == "string" and path ~= "" then
					git.fetch_base(path, base, function()
						refresh_after_merge()
					end)
				else
					refresh_after_merge()
				end
			end
			cx:render()
		end)
	elseif act == "detail.comment" then
		submit_comment(state)
	elseif act == "detail.setupWorktree" then
		if item then
			open_setup(state, item)
		end
	elseif act == "detail.openWorktree" then
		if item and type(state.detailWorktree) == "string" then
			local branch = if type(state.detailCheckout) == "table" and state.detailCheckout.branch ~= "" then state.detailCheckout.branch else (if item.headRefName and item.headRefName ~= "" then item.headRefName else util.derive_branch_name(item))
			open_existing_worktree(state, item, state.detailWorktree, branch)
		end
	elseif act == "detail.reviewWorktree" then
		launch_pr_review(state, item)
	elseif act == "detail.openCheckoutFiles" then
		if type(state.detailWorktree) == "string" then
			cx:open(state.detailWorktree)
		end
	elseif act == "detail.openPrUrl" then
		local pr = state.detailCheckoutPr
		local target = util.external_url(pr and pr.url)
		if target then
			cx:open(target)
		else
			cx:toast("error", "No GitHub PR URL to open.")
		end
	elseif act == "detail.checkoutAction" then
		if not item or state.busy or type(state.detailWorktree) ~= "string" or type(state.detailCheckout) ~= "table" then
			return
		end
		local st = state.detailCheckout
		local action = git.flow_for_state(st, { pr = state.detailCheckoutPr, canPr = util.repo_ok(item.repo) })
		if action.kind == "unavailable" then
			return
		end
		if action.kind == "view-pr" then
			local u = action.url or (state.detailCheckoutPr and state.detailCheckoutPr.url) or ""
			local target = util.external_url(u)
			if target then
				cx:open(target)
			else
				cx:toast("error", "No GitHub PR URL to open.")
			end
			return
		end
		state.busy = true
		state.err = nil
		local path = state.detailWorktree
		local gen = state.detailGen
		git.run_flow(item, path, st.branch, st, action, function(pr_url: string?, err: string?)
			if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item or state.mode ~= "detail" then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.err = nil
				if pr_url then
					local n = worktree.parse_pr_url(pr_url)
					if n then
						worktree.ensure_meta(path, {
							repo = item.repo,
							repoRoot = state.detailCloneRoot or "",
							displayName = worktree.initial_display_name("", item.repo),
							nameSource = "auto",
							provisionalBranch = false,
						})
						local updated = worktree.apply_pr_sync(path, {
							number = n,
							url = pr_url,
							title = git.commit_title(item, st.branch),
							state = "OPEN",
							headRefName = st.branch,
						}, function(): boolean
							return alive(state)
						end)
						if updated then
							sync_attached_meta(state, path, updated)
						end
					end
				end
				cx:toast("success", if pr_url then "PR created: " .. pr_url else "Checkout updated.")
				load_checkout(state, item, path, gen)
				refresh_item_repo(state, item)
			end
			cx:render()
		end, { agentCommand = state.agentCommand })
	elseif act == "settings.back" then
		leave_settings(state, cx)
	elseif act == "settings.save" then
		save_settings(state)
	elseif act == "settings.resetRoots" then
		state.settingsRootsText = table.concat(util.DEFAULT_CLONE_ROOTS, "\n")
		state.settingsSaved = false
		state.settingsDirty = true
	elseif act == "settings.clearRepos" then
		state.settingsReposText = ""
		state.settingsSaved = false
		state.settingsDirty = true
	elseif act == "settings.pickRepos" then
		open_picker(state)
	elseif act == "picker.back" then
		picker_back(state)
	elseif act == "picker.refresh" then
		state.pickerGen += 1
		local gen = state.pickerGen
		state.pickerLoading = true
		state.pickerError = nil
		cx:render()
		gh.list_user_repos(100, function(repos: any, err: string?)
			if not alive(state) or state.pickerGen ~= gen or state.mode ~= "picker" then
				return
			end
			state.pickerLoading = false
			if err then
				state.pickerError = err
			else
				state.pickerRepos = repos
				if not state.pickerSelected and repos[1] then
					state.pickerSelected = repos[1].repo
				end
			end
			cx:render()
		end)
	elseif act == "setup.back" then
		setup_back(state)
	elseif act == "setup.fresh" then
		state.setupExisting = nil
		state.setupExistingBranch = nil
		state.setupError = nil
	elseif act == "setup.openExisting" then
		setup_open_existing(state)
	elseif act == "setup.create" then
		setup_create(state)
	elseif act == "setup.clone" then
		setup_clone(state)
	end
end

local function handle_event(state: State, ev: UiEvent, cx: BlockCx)
	if state.mode == "diff" then
		diff_handle_event(state, ev, cx)
		return
	end
	if ev.ev == "action" and ev.act == "remove" and state.mode == "start" and type(ev.id) == "string" then
		local prefix = "main.startpage.startcomposer.startimages."
		if string.sub(ev.id, 1, #prefix) == prefix then
			local id = string.sub(ev.id, #prefix + 1)
			if start_page.start_image_remove(state, id) then
				state.focus = "startPrompt"
				if FIELD_IDS.startPrompt then
					cx:frame({ { "focus", FIELD_IDS.startPrompt } })
				end
				cx:render()
			end
			return
		end
	end
	if ev.ev == "toggle" and type(ev.open) == "boolean" and ev.open == true and state.focus then
		state.focus = nil
		cx:frame({ { "focus", tern.json.null } })
	end
	if ev.ev == "change" and type(ev.id) == "string" and ends_with(ev.id, "startRepo") then
		if type(ev.value) == "string" then
			start_page.start_select_repo(state, ev.value)
		end
		return
	end
	if ev.ev == "toggle" and type(ev.id) == "string" and ends_with(ev.id, "startRepo") then
		if type(ev.open) == "boolean" then
			if ev.open then
				start_page.start_repo_open(state)
			elseif state.startRepoOpen then
				start_page.start_repo_close(state)
			end
		end
		return
	end
	if state.mode == "start" and (ev.ev == "select" or ev.ev == "activate")
		and type(ev.id) == "string" and ends_with(ev.id, "startcomp")
		and type(ev.item) == "string" then
		local idx = tonumber(string.match(ev.item, "%.c(%d+)$") or "")
		if idx then
			state.startCompSelected = idx
			if ev.ev == "activate" then
				start_page.start_comp_apply(state)
			end
			state.focus = "startPrompt"
			if FIELD_IDS.startPrompt then
				cx:frame({ { "focus", FIELD_IDS.startPrompt } })
			end
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "startProvider") then
		if type(ev.value) == "string" then
			start_select_provider(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "startModel") then
		if type(ev.value) == "string" then
			start_select_model(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "nwRepo") then
		if type(ev.value) == "string" then
			new_worktree_select_repo(state, ev.value)
		end
		return
	end
	if ev.ev == "toggle" and ends_with(ev.id, "nwRepo") then
		if type(ev.open) == "boolean" then
			if ev.open then
				new_worktree_open_repo(state, "")
			elseif state.nwRepoOpen then
				new_worktree_close_repo(state)
			end
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "setupBase") then
		if type(ev.value) == "string" then
			local value = ev.value
			local valid = false
			for _, choice in (state.setupBaseChoices or {}) do
				if choice.value == value then
					valid = true
					break
				end
			end
			if valid then
				state.setupBase = value
				state.setupError = nil
				cx:render()
			end
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "nwBase") then
		if type(ev.value) == "string" then
			state.nwBase = ev.value
			state.nwError = nil
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "nwProvider") then
		if type(ev.value) == "string" then
			new_worktree_select_provider(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "setupProvider") then
		if type(ev.value) == "string" then
			setup_select_provider(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "setupModel") then
		if type(ev.value) == "string" then
			setup_select_model(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "nwModel") then
		if type(ev.value) == "string" then
			new_worktree_select_model(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "nrRoot") then
		if type(ev.value) == "string" then
			for _, root in (state.cloneRoots or {}) do
				if root == ev.value then
					state.nrRoot = ev.value
					state.nrError = nil
					break
				end
			end
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "nrProvider") then
		if type(ev.value) == "string" then
			new_repo_select_provider(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "nrModel") then
		if type(ev.value) == "string" then
			new_repo_select_model(state, ev.value)
		end
		return
	end
	if ev.ev == "change" and ev.id == "main.cleanupDeleteBranch" then
		if type(ev.value) == "boolean" then
			state.cleanupDeleteBranch = ev.value
			if not ev.value then
				state.cleanupForceBranchDelete = false
			end
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ev.id == "main.cleanupForceBranch" then
		if type(ev.value) == "boolean" then
			state.cleanupForceBranchDelete = ev.value
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "repo") then
		local picked = if type(ev.value) == "string" then ev.value else ""
		if picked == "" then
			state.repoFilter = {}
		else
			state.repoFilter = { [picked] = true }
		end
		sync_selection(state)
		cx:render()
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "sort") then
		if ev.value == "updated" or ev.value == "created" or ev.value == "repo" then
			state.filter.sort = ev.value
			persist_filter(state)
			sync_selection(state)
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "stateFilter") then
		if type(ev.value) == "string" then
			state.filter.state = util.parse_filter_state(ev.value)
			persist_filter(state)
			state.selectedKey = nil
			switch_filter_bucket(state, cx)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "kindFilter") then
		local previous = state.filter.kind
		if ev.value == "all" or ev.value == "pr" or ev.value == "issue" or ev.value == "worktree" then
			state.filter.kind = ev.value
			persist_filter(state)
			state.selectedKey = nil
			if ev.value == "worktree" or previous == "worktree" then
				switch_filter_bucket(state, cx)
			else
				sync_selection(state)
				cx:render()
			end
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "look") then
		if ev.value == "gui" or ev.value == "tui" then
			state.look = ev.value
			persist_look(state)
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "group") then
		if type(ev.value) == "boolean" then
			state.filter.group = ev.value
			persist_filter(state)
			cx:render()
		end
		return
	end
	if ev.ev == "focus" and ev.id then
		local name = ID_FIELDS[ev.id]
		if name then
			state.focus = name
			cx:frame({ { "focus", ev.id } })
		end
		return
	end
	if (ev.ev == "action" or ev.ev == "select" or ev.ev == "activate") and state.focus then
		state.focus = nil
		cx:frame({ { "focus", tern.json.null } })
	end
	if (ev.ev == "select" or ev.ev == "activate") and ev.item then
		if state.mode == "list" and ev.id == "main.items" then
			local prefix = "main.items.i"
			if string.sub(ev.item, 1, #prefix) == prefix then
				local token = string.sub(ev.item, #prefix + 1)
				local it = find_item_by_token(state, token)
				if it then
					state.selectedKey = util.item_key(it)
					if ev.ev == "activate" then
						if it.kind == "worktree" then
							open_existing_worktree(state, it, it.path, it.branch)
						else
							open_detail(state, it)
						end
					end
				end
			end
		elseif state.mode == "picker" and ev.id == "main.items" then
			local prefix = "main.items.r"
			if string.sub(ev.item, 1, #prefix) == prefix then
				local token = string.sub(ev.item, #prefix + 1)
				for _, r in (state.pickerRepos or {}) do
					if util.repo_token(r.repo) == token then
						state.pickerSelected = r.repo
						toggle_repo(state, r.repo)
						break
					end
				end
			end
		end
		return
	end
	if ev.ev == "action" then
		handle_action(state, ev, cx)
	end
end

local function block_key(state: State, key: Key, cx: BlockCx): boolean?
	if state.focus and not (state.mode == "start" and state.startRepoOpen) then
		return handle_focus_key(state, key, cx)
	end
	if state.mode == "start" then
		if state.startRepoOpen then
			local k = key.name
			if k == "escape" then
				start_page.start_repo_close(state)
				return true
			elseif k == "up" then
				if start_page.start_repo_move_active(state, -1) then
					cx:render()
				end
				return true
			elseif k == "down" then
				if start_page.start_repo_move_active(state, 1) then
					cx:render()
				end
				return true
			elseif k == "enter" then
				if state.startRepoActive then
					start_page.start_select_repo(state, state.startRepoActive)
				else
					start_page.start_repo_close(state)
				end
				return true
			elseif k == "backspace" then
				state.startRepoQuery = remove_last_char(state.startRepoQuery or "")
				start_page.start_repo_sync_active(state)
				cx:render()
				return true
			elseif k == "tab" then
				return true
			else
				local typed = key.text
				if (k == "space" or k == "paste") and (typed == nil or typed == "") then
					typed = " "
				end
				if typed and typed ~= "" and not key.ctrl and not key.meta and not key.alt then
					typed = string.gsub(typed, "[\r\n]+", " ")
					local q = (state.startRepoQuery or "") .. typed
					if #q > 120 then
						q = util.truncate_utf8(q, 120)
					end
					state.startRepoQuery = q
					state.startRepoActive = nil
					start_page.start_repo_sync_active(state)
					cx:render()
				end
				return true
			end
		end
		local k = key.name
		local printable = key.text and key.text ~= "" and not key.ctrl and not key.meta and not key.alt
		if printable or k == "enter" or k == "backspace" or k == "delete" or k == "left" or k == "right"
			or k == "up" or k == "down" or k == "home" or k == "end" or k == "space" or k == "paste" or k == "tab" then
			focus_field(state, cx, "startPrompt")
			return handle_focus_key(state, key, cx)
		end
		return false
	end
	if state.mode == "diff" then
		return diff_handle_key(state, key, cx)
	end
	if state.mode == "detail" then
		return handle_detail_key(state, key, cx)
	elseif state.mode == "settings" then
		return handle_settings_key(state, key, cx)
	elseif state.mode == "picker" then
		return handle_picker_key(state, key, cx)
	elseif state.mode == "setup" then
		return handle_setup_key(state, key, cx)
	elseif state.mode == "newWorktree" then
		return handle_new_worktree_key(state, key, cx)
	elseif state.mode == "newRepo" then
		return handle_new_repo_key(state, key, cx)
	elseif state.mode == "renameWorktree" then
		return handle_rename_key(state, key, cx)
	elseif state.mode == "cleanup" then
		return handle_cleanup_key(state, key, cx)
	end
	return handle_list_key(state, key, cx)
end

local def: BlockDef<State> = {
	font = "sans",
	init = function(cx: BlockCx, args: { string }, saved: any): State
		local previous = running[cx.pane]
		if previous then
			retire(previous)
		end
		local start_mode = type(args) == "table" and args[1] == "start"
		local repos, roots, filter, look, agentCommand = load_config()
		local state: State = {
			cx = cx,
			pane = cx.pane,
			retired = false,
			mode = if start_mode then "start" else "list",
			returnMode = "list",
			repos = repos,
			cloneRoots = roots,
			filter = filter,
			look = look,
			agentCommand = agentCommand,
			repoFilter = {},
			items = {},
			itemsLoading = false,
			itemsError = nil,
			itemsWarnings = {},
			listGen = 0,
			fetchedAt = nil,
			selectedKey = if type(saved) == "table" and type(saved.selectedKey) == "string" and saved.selectedKey ~= "" then saved.selectedKey else nil,
			query = "",
			focus = nil,
			nwScanGen = 0,
			nwDetectGen = 0,
			nwBaseGen = 0,
			nwLoading = false,
			nwEntries = {},
			nwRepo = "",
			nwRepoOpen = false,
			nwRepoQuery = "",
			nwRepoActive = nil,
			nwDetectedRepo = nil,
			nwBaseRefs = {},
			nwBase = "",
			nwBaseLoading = false,
			nwBaseError = nil,
			nwNote = "",
			nwProvider = providers.DEFAULT_ID,
			nwSandboxed = true,
			nwModel = "",
			nrName = "",
			nrRoot = "",
			nrProvider = providers.DEFAULT_ID,
			nrSandboxed = true,
			nrModel = "",
			nrBusy = false,
			nrError = nil,
			nwBusy = false,
			nwCloning = false,
			nwError = nil,
			wtCreateGen = 0,
			wtMetaGen = 0,
			renameReturnMode = "list",
			renamePath = nil,
			renameToken = nil,
			renameText = "",
			renameError = nil,
			cleanupGen = 0,
			cleanupReturnMode = "list",
			cleanupPath = nil,
			cleanupMeta = nil,
			cleanupItem = nil,
			cleanupLoading = false,
			cleanupBusy = false,
			cleanupError = nil,
			cleanupInspectError = nil,
			cleanupDirtyCount = 0,
			cleanupUnpushedCount = 0,
			cleanupBranch = "",
			cleanupUpstream = nil,
			cleanupBase = nil,
			cleanupActiveCount = 0,
			cleanupActiveTitles = {},
			cleanupDeleteBranch = false,
			cleanupForceBranchDelete = false,
			detailItem = nil,
			detail = nil,
			detailLoading = false,
			detailError = nil,
			detailGen = 0,
			detailWorktree = nil,
			detailWorktreeMeta = nil,
			detailCloneRoot = nil,
			detailCheckout = nil,
			detailCheckoutPr = nil,
			detailCheckoutLoading = false,
			pendingApprove = false,
			pendingMerge = nil,
			comment = "",
			busy = false,
			err = nil,
			settingsReposText = "",
			settingsRootsText = "",
			settingsAgentText = "",
			settingsSaved = false,
			settingsDirty = false,
			pickerDirty = false,
			itemsCache = {},
			repoRefreshGen = {},
			pickerRepos = nil,
			pickerLoading = false,
			pickerError = nil,
			pickerQuery = "",
			pickerSelected = nil,
			pickerReturn = "list",
			pickerGen = 0,
			setupItem = nil,
			setupReview = false,
			setupBranch = "",
			setupBase = "",
			setupBaseChoices = {},
			setupSkill = "",
			setupProvider = providers.DEFAULT_ID,
			setupSandboxed = true,
			setupModel = "",
			modelCatalog = {},
			modelLoading = {},
			setupTarget = "",
			setupExisting = nil,
			setupExistingBranch = nil,
			setupCloneRoot = nil,
			setupScanning = false,
			setupBusy = false,
			setupError = nil,
			setupGen = 0,
			timer = nil,
		}
		state.diffBlock = false
		state.diffReturnMode = "list"
		init_diff_fields(state)
		running[cx.pane] = state
		local allowed_repos = allowed_repo_set(state.repos)
		state.startMode = "worktree"
		state.startPrompt = ""
		state.startPromptCursor = 0
		state.startImages = {}
		state.startImageSeq = 0
		state.startClipGen = 0
		local start_provider_base, start_provider_sandboxed = providers.split(tern.kv.get(NW_PROVIDER_KEY))
		state.startProvider = start_provider_base
		state.startSandboxed = start_provider_sandboxed
		state.startModel = remembered_model(start_provider_base)
		state.startClipPending = false
		state.startError = nil
		state.startRepo = ""
		state.startRepoChosen = false
		state.startRepoOpen = false
		state.startRepoQuery = ""
		state.startRepoActive = nil
		state.startSkills = nil
		state.startClones = nil
		state.startCloneList = {}
		state.startCloneError = nil
		state.startCloneGen = 0
		state.startFilesRoot = nil
		state.startFiles = nil
		state.startFilesError = nil
		state.startFileLoadingRoot = nil
		state.startFilesGen = 0
		state.startCompKind = nil
		state.startCompQuery = ""
		state.startCompItems = {}
		state.startCompSelected = 1
		state.startCompLoading = false
		state.startCompMessage = nil
		state.startCompDismissed = nil
		state.startCompTriggerPos = nil
		state.startCompCursorByte = nil
		state.recentRepos = {}
		state.nrReturn = "newWorktree"
		state.itemsCache = load_items_cache(util.repos_signature(state.repos), allowed_repos)
		reconcile_settled()
		start_page.refresh_recent_repos(state)
		state.startRepo = start_page.start_default_repo(state)
		if start_mode then
			state.focus = "startPrompt"
			ensure_model_discovery(state, state.startProvider)
			start_page.start_scan_clones(state)
			cx:render()
			if FIELD_IDS.startPrompt then
				cx:frame({ { "focus", FIELD_IDS.startPrompt } })
			end
			return state
		end
		local bucket = current_bucket(state)
		local cached = find_cached_bucket(state, bucket)
		if cached then
			state.items = table.clone(cached.items)
			state.fetchedAt = cached.savedAt
		end
		sync_selection(state)
		if cached then
			publish_widget(state)
		end
		cx:render()
		local fresh = cache_entry_fresh(cached)
		if fresh then
			arm_poll(state, POLL_MS)
		else
			refresh_list(state, true)
		end
		return state
	end,

	title = function(state: State): string?
		if state.mode == "start" then
			return "Git Tasks · start"
		end
		if state.mode == "diff" then
			local name = worktree.safe_text(state.diffDisplayName, 60)
			return "Git Tasks · diff" .. (if name ~= "" then " " .. name else "")
		end
		if state.mode == "detail" and state.detailItem then
			return "Git Tasks · " .. util.item_ref(state.detailItem)
		elseif state.mode == "setup" and state.setupItem then
			return "Git Tasks · worktree " .. util.item_ref(state.setupItem)
		elseif state.mode == "settings" then
			return "Git Tasks · settings"
		elseif state.mode == "picker" then
			return "Git Tasks · repositories"
		elseif state.mode == "newWorktree" then
			return "Git Tasks · new worktree"
		elseif state.mode == "newRepo" then
			return "Git Tasks · new repo"
		elseif state.mode == "renameWorktree" then
			return "Git Tasks · rename worktree"
		elseif state.mode == "cleanup" then
			return "Git Tasks · clean up worktree"
		end
		if state.itemsLoading and #(state.items or {}) == 0 then
			return "Git Tasks"
		end
		local n = #visible(state)
		if #state.repos == 0 then
			return "Git Tasks"
		end
		return "Git Tasks (" .. tostring(n) .. ")"
	end,

	view = function(state: State, cx: BlockCx): BlockView
		return views.render(state, cx)
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		return block_key(state, key, cx)
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		handle_event(state, ev, cx)
	end,

	save = function(state: State): any
		if state.selectedKey then
			return { selectedKey = state.selectedKey }
		end
		return {}
	end,

	unmount = function(state: State, _cx: BlockCx)
		retire(state)
	end,
}

-- Keep the configured agent wrapper when Tern reopens a chat after a daemon
-- restart or Reopen closed tab. Tern knows `omp`, not the wrapper around it.
tern.on("reopen", function(ev: any): string?
	local command = util.clean_agent_command(tern.kv.get("agentCommand"))
	if command == "" or ev.agent ~= "omp" or ev.command == command then
		return nil
	end
	if ev.command == "omp" then
		return command
	end
	return nil
end)

tern.block.define("tasks", def)

-- Dedicated Start page block for the + button / new-tab default.
local start_def: BlockDef<State> = {}
for k, v in def do
	start_def[k] = v
end
start_def.init = function(cx: BlockCx, args: { string }, saved: any): State
	local with_start: { string } = { "start" }
	if type(args) == "table" then
		for _, a in args do
			table.insert(with_start, tostring(a))
		end
	end
	return def.init(cx, with_start, saved)
end
tern.block.define("start", start_def)

-- Dedicated side-by-side diff block, opened by `Pop out` through the
-- capability-checked `tern-git-tasks://diff?path=...` link.
local diff_def: BlockDef<State> = {
	font = "sans",
	init = function(cx: BlockCx, args: { string }, saved: any): State
		local state: State = {
			cx = cx,
			pane = cx.pane,
			retired = false,
			diffBlock = true,
			mode = "diff",
		}
		init_diff_fields(state)
		if type(saved) == "table" then
			if saved.scope == "uncommitted" or saved.scope == "branch" or saved.scope == "commits" then
				state.diffScope = saved.scope
			end
			if type(saved.base_ref) == "string" and (saved.base_ref == "" or diff.ref_ok(saved.base_ref)) then
				state.diffBaseRef = saved.base_ref
			end
			if type(saved.commit_sha) == "string" and diff.sha_ok(saved.commit_sha) then
				state.diffCommitSha = diff.normalize_sha(saved.commit_sha)
			end
			if saved.mode == "unified" or saved.mode == "split" then
				state.diffMode = saved.mode
			end
			if type(saved.wrap) == "boolean" then
				state.diffWrap = saved.wrap
			end
			if type(saved.hide_whitespace) == "boolean" then
				state.diffHideWhitespace = saved.hide_whitespace
			end
			if type(saved.hide_tests) == "boolean" then
				state.diffHideTests = saved.hide_tests
			end
			if type(saved.tree_open) == "boolean" then
				state.diffTreeOpen = saved.tree_open
			end
		end
		local raw_path = if type(args) == "table" then args[1] else nil
		local clean, err = validate_diff_target(raw_path)
		if not clean then
			state.diffPath = nil
			state.diffError = err or "invalid worktree path"
			state.diffPhase = "error"
			cx:render()
			return state
		end
		local meta = worktree.get_meta(clean)
		if not meta then
			state.diffPath = clean
			state.diffError = "Worktree is not registered"
			state.diffPhase = "error"
			cx:render()
			return state
		end
		state.diffPath = clean
		state.diffMeta = meta
		state.diffDisplayName = if meta.displayName and meta.displayName ~= "" then meta.displayName else worktree.fallback_display(meta.repo)
		state.diffBranch = ""
		cx:render()
		diff_start_load(state)
		return state
	end,

	title = function(state: State): string?
		local name = worktree.safe_text(state.diffDisplayName, 60)
		if name == "" and type(state.diffPath) == "string" then
			name = worktree.safe_text(util.basename(state.diffPath), 60)
		end
		if name == "" then
			return "Diff"
		end
		return "Diff · " .. name
	end,

	view = function(state: State, cx: BlockCx): BlockView
		return views.diff(state, cx, { popped = true })
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		return diff_handle_key(state, key, cx) == true
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		diff_handle_event(state, ev, cx)
	end,

	save = function(state: State): any
		return {
			scope = state.diffScope,
			base_ref = state.diffBaseRef,
			commit_sha = state.diffCommitSha,
			mode = state.diffMode,
			wrap = state.diffWrap,
			hide_whitespace = state.diffHideWhitespace,
			hide_tests = state.diffHideTests,
			tree_open = state.diffTreeOpen,
		}
	end,

	unmount = function(state: State, _cx: BlockCx)
		state.retired = true
		state.diffGen = (state.diffGen or 0) + 1
		state.diffLoading = false
	end,
}

tern.block.define("diff", diff_def)

-- Background cleanup for settled threads: a periodic scan reaps worktrees that
-- have stayed settled past the grace period (AUTO_CLEANUP_GRACE_S), performing
-- the same safe, non-force deletion once no live pane uses them. Recently
-- settled threads are left untouched until a later scan finds them old enough.
local CLEANUP_SCAN_MS = 10 * 60 * 1000
local CLEANUP_RETRY_TRANSIENT_S = 60 * 60
local CLEANUP_RETRY_KEPT_S = 6 * 60 * 60
local cleanup_worker_busy = false
local cleanup_worker_timer: any = nil
local cleanup_worker_unloaded = false
local cleanup_last_refresh = ""
local cleanup_defer_until: { [string]: number } = {}
local function cleanup_worker_live(): boolean
	return not cleanup_worker_unloaded
end

local function cleanup_refresh_if_changed(signature: string)
	if signature == cleanup_last_refresh then
		return
	end
	cleanup_last_refresh = signature
	pcall(function()
		tern.chrome.refresh()
	end)
end

local function schedule_cleanup_worker(ms: number, force: boolean?)
	if cleanup_worker_unloaded then
		return
	end
	if cleanup_worker_timer then
		if force ~= true then
			return
		end
		pcall(function()
			cleanup_worker_timer:cancel()
		end)
		cleanup_worker_timer = nil
	end
	local handle = tern.timer(ms, function()
		cleanup_worker_timer = nil
		if cleanup_worker_unloaded then
			return
		end
		if cleanup_worker_busy then
			schedule_cleanup_worker(300)
			return
		end
		local now = os.time()
		local due = worktree.cleanup_due_paths(now)
		local due_set: { [string]: boolean } = {}
		for _, p in due do
			due_set[p] = true
		end
		for p in cleanup_defer_until do
			if not due_set[p] then
				cleanup_defer_until[p] = nil
			end
		end
		local path: string? = nil
		local next_defer: number? = nil
		for _, p in due do
			local until_ts = cleanup_defer_until[p] or 0
			if until_ts <= now then
				path = p
				break
			elseif next_defer == nil or until_ts < next_defer then
				next_defer = until_ts
			end
		end
		if not path then
			local wait_ms = CLEANUP_SCAN_MS
			if next_defer ~= nil then
				wait_ms = math.max(1000, math.min(CLEANUP_SCAN_MS, (next_defer - now) * 1000))
			end
			schedule_cleanup_worker(wait_ms)
			return
		end
		cleanup_worker_busy = true
		worktree.settle_thread(path, {
			guard = cleanup_worker_live,
			get_panes = function(): any
				local ok, list = pcall(tern.pane.list)
				if ok then
					return list
				end
				return nil
			end,
		}, function(result: any, err: string?)
			cleanup_worker_busy = false
			if cleanup_worker_unloaded then
				return
			end
			local deleted = type(result) == "table" and result.deleted == true
			local note = if type(result) == "table" then tostring(result.note or "") else tostring(err or "")
			worktree.clear_cleanup_request(path)
			cleanup_refresh_if_changed(
				path
					.. "|"
					.. tostring(deleted)
					.. "|"
					.. note
			)
			if deleted then
				cleanup_defer_until[path] = nil
			else
				local transient = worktree.cleanup_note_is_transient(note)
				cleanup_defer_until[path] = os.time()
					+ (if transient then CLEANUP_RETRY_TRANSIENT_S else CLEANUP_RETRY_KEPT_S)
			end
			schedule_cleanup_worker(300)
		end)
	end)
	cleanup_worker_timer = handle
end

schedule_cleanup_worker(5000)
