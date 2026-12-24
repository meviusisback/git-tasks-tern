-- Deterministic runtime probes for PR #1 round-1 security fixes F1–F7.
-- Run from the repository root via:
--   bash tests/run_security_probes.sh
-- (the runner injects plugin/lib sources because the Luau CLI has no
-- file-read API; modules are loaded with loadstring in this script's global
-- environment so the fake `tern` runtime is visible to all of them).

local sources = PROBE_SOURCES
if type(sources) ~= "table" or type(sources.modules) ~= "table" then
	error("run via bash tests/run_security_probes.sh (PROBE_SOURCES missing)")
end

local module_cache: { [string]: any } = {}
local function module_require(name: string): any
	local key = string.match(name, "([^/]+)$") or name
	if module_cache[key] ~= nil then
		return module_cache[key]
	end
	local src = sources.modules[key]
	if type(src) ~= "string" then
		error("probe loader: unknown module " .. tostring(name))
	end
	local chunk, err = loadstring(src, "@" .. key .. ".luau")
	if not chunk then
		error("probe loader compile " .. key .. ": " .. tostring(err))
	end
	local result = chunk()
	module_cache[key] = result
	return result
end
require = module_require

local util = require("util")
local url = require("url")

local passed = 0
local failed = 0
local failures: { string } = {}

local function check(name: string, cond: boolean, detail: string?)
	if cond then
		passed += 1
	else
		failed += 1
		local msg = name .. (if detail then ": " .. detail else "")
		table.insert(failures, msg)
		print("FAIL " .. msg)
	end
end

local function eq(name: string, got: any, want: any)
	local gs, ws = tostring(got), tostring(want)
	check(name, got == want, "got=" .. string.format("%q", gs) .. " want=" .. string.format("%q", ws))
end

local function has(name: string, haystack: string, needle: string)
	check(name, string.find(haystack, needle, 1, true) ~= nil, "missing " .. string.format("%q", needle) .. " in " .. string.format("%q", haystack))
end

local function lacks(name: string, haystack: string, needle: string)
	check(name, string.find(haystack, needle, 1, true) == nil, "unexpected " .. string.format("%q", needle) .. " in " .. string.format("%q", haystack))
end

local function valid_utf8(s: string): boolean
	return utf8.len(s) ~= nil
end

local function argv_has(argv: { string }, token: string): boolean
	for _, a in ipairs(argv) do
		if a == token then
			return true
		end
	end
	return false
end

local function find_argv(calls: { { string } }, predicate: (string) -> boolean): { string }?
	for _, argv in calls do
		if predicate(argv[1] or "") then
			return argv
		end
	end
	return nil
end

-- ---------------------------------------------------------------------------
-- F1: Markdown file: links (inline, angle, autolink, reference, HTML)
-- ---------------------------------------------------------------------------
do
	local md = function(s: string): string
		return util.sanitize_markdown(s)
	end
	eq("F1 inline file link stripped", md("[click](file:///etc/passwd)"), "click")
	eq("F1 angle inline file link stripped", md("[click](<file:///etc/passwd>)"), "click")
	eq("F1 uppercase/spaced inline file link stripped", md("[click]( FILE:///etc/passwd )"), "click")
	lacks("F1 autolink file link stripped", md("see <file:///etc/passwd> now"), "file:")
	lacks("F1 reference definition file link stripped", md("[click][ref]\n\n[ref]: file:///etc/passwd\n\nafter"), "file:")
	lacks("F1 reference angle definition file link stripped", md("[click][ref]\n[ref]: <file:///etc/passwd>\n"), "file:")
	lacks("F1 reference uppercase file link stripped", string.lower(md("[ref]: FILE:///etc/passwd")), "file:")
	lacks("F1 reference multiline file link stripped", string.lower(md("[ref]:\n  file:///etc/passwd\n")), "file:")
	lacks("F1 quoted reference definition file link stripped", string.lower(md("> [ref]: <FILE:///etc/passwd>")), "file:")
	lacks("F1 HTML file href stripped", md('<a href="file:///etc/passwd">click</a>'), "file:")
	lacks("F1 image remote beacon stripped", md("![alt](https://example.com/x.png)"), "![")

	local legit = "[docs](https://github.com/a/b) <https://github.com/a/b>\n[ref]: https://github.com/a/b\n![alt](https://github.com/a/b.png)\n**bold**"
	local out = md(legit)
	has("F1 legit inline github link kept", out, "[docs](https://github.com/a/b)")
	has("F1 legit autolink github kept", out, "<https://github.com/a/b>")
	has("F1 legit reference github kept", out, "[ref]: https://github.com/a/b")
	has("F1 image alt kept", out, "alt")
	has("F1 ordinary markdown kept", out, "**bold**")

	local utf = md("[é](file:///tmp/é)\n**héllo 😀**")
	check("F1 markdown output valid UTF-8", valid_utf8(utf))
	eq("F1 markdown UTF-8 text kept", utf, "é\n**héllo 😀**")

	-- Round-2 bypass classes: single-pass assembly, nested/escaped labels,
	-- entity/backslash/percent-obfuscated schemes and reference definitions.
	eq("F1 assembly inline resolves to label", md("[click](fi<file:///tmp/x>le:///etc/passwd)"), "click")
	local asm = md("<fi<file:///tmp/x>le:///etc/passwd>")
	lacks("F1 assembly autolink fixpoint", asm, "file:")
	eq("F1 assembly autolink emptied", asm, "")
	eq("F1 nested label stripped", md("[a [b] c](file:///etc/passwd)"), "a [b] c")
	local escaped = md("[a\\]b](file:///etc/passwd)")
	lacks("F1 escaped label file stripped", escaped, "file:")
	lacks("F1 escaped label link syntax gone", escaped, "](")
	has("F1 escaped label text kept", escaped, "a")
	has("F1 escaped label text b kept", escaped, "b")
	eq("F1 entity decimal scheme stripped", md("[x](&#102;ile:///etc/passwd)"), "x")
	eq("F1 entity hex scheme stripped", md("[x](&#x66;ile:///etc/passwd)"), "x")
	eq("F1 backslash scheme stripped", md("[x](file\\:///etc/passwd)"), "x")
	eq("F1 angle entity scheme stripped", md("[x](<&#102;ile:///etc/passwd>)"), "x")
	eq("F1 named entity colon stripped", md("[x](file&colon;///etc/passwd)"), "x")
	eq("F1 percent scheme stripped", md("[x](%66ile:///etc/passwd)"), "x")
	lacks("F1 entity reference definition stripped", string.lower(md("[x][r]\n[r]: &#102;ile:///etc/passwd")), "file:")
	lacks("F1 backslash reference definition stripped", string.lower(md("[x][r]\n[r]: file\\:///etc/passwd")), "file:")
	lacks("F1 nested reference label stripped", string.lower(md("[x][r]\n[a [b] c]: file:///etc/passwd")), "file:")
	lacks("F1 escaped reference label stripped", string.lower(md("[x][r]\n[a\\]b]: file:///etc/passwd")), "file:")
	lacks("F1 HTML entity href stripped", string.lower(md('<a href="&#102;ile:///etc/passwd">click</a>')), "file:")
	has("F1 HTML entity href text kept", md('<a href="&#102;ile:///etc/passwd">click</a>'), "click")
	lacks("F1 HTML unquoted href stripped", string.lower(md('<a href=file:///etc/passwd>click</a>')), "file:")
	lacks("F1 HTML spaced href stripped", string.lower(md('<a href = "&#102;ile:///etc/passwd">click</a>')), "file:")
	lacks("F1 entity autolink stripped", string.lower(md("see <&#102;ile:///etc/passwd> now")), "file:")
	lacks("F1 backslash autolink stripped", string.lower(md("see <file\\:///etc/passwd> now")), "file:")
	eq("F1 image inside allowed link alt kept", md("[x ![alt](https://example.com/x.png)](https://github.com/a)"), "[x alt](https://github.com/a)")
	-- Deeply nested images fail closed instead of returning unsanitized alt.
	local deep = "[click](file:///etc/passwd)"
	for _ = 1, 70 do
		deep = "![" .. deep .. "](https://attacker.example/x.png)"
	end
	local deep_out = md(deep)
	lacks("F1 deep nested image fails closed link syntax", deep_out, "](")
	lacks("F1 deep nested image leaves no image", deep_out, "![")
	-- CR-only line endings still split and strip a disallowed reference definition.
	lacks("F1 CR-only bad reference definition stripped", md("x\r\r[ref]: file:///etc/passwd\r\r[click][ref]"), "file:")
	lacks("F1 CR-only reference destination stripped", md("x\r\r[click][ref]\r\r[ref]: file:///etc/passwd"), "file:")
	lacks("F1 Unicode-space HTML bad href stripped", md('<a' .. utf8.char(0x2000) .. 'href="file:///etc/passwd">click</a>'), "file:")
end

-- ---------------------------------------------------------------------------
-- F3: safe_text format/control coverage and helper application
-- ---------------------------------------------------------------------------
do
	local dirty = "A"
		.. utf8.char(0xFEFF)
		.. utf8.char(0x2060)
		.. utf8.char(0x00AD)
		.. utf8.char(0x061C)
		.. utf8.char(0x180E)
		.. utf8.char(0xFFF9)
		.. utf8.char(0xE0001)
		.. utf8.char(0x202E)
		.. utf8.char(0x200B)
		.. utf8.char(0x2066)
		.. utf8.char(0x009B)
		.. "B"
	local clean = util.safe_text(dirty, true)
	eq("F3 safe_text strips format/C1 chars", clean, "AB")
	check("F3 safe_text output valid UTF-8", valid_utf8(clean))
	eq("F3 safe_text keeps accents/emoji", util.safe_text("héllo 😀", true), "héllo 😀")
	eq("F3 safe_text keeps newlines when asked", util.safe_text("a\nb", true), "a\nb")
	eq("F3 safe_text collapses breaks when asked", util.safe_text("a\n\nb\tc", false), "a b c")

	local md_clean = util.sanitize_markdown("a" .. utf8.char(0xFEFF) .. "b" .. utf8.char(0x2060) .. "c" .. utf8.char(0x202E) .. "d")
	eq("F3 sanitize_markdown strips invisible chars", md_clean, "abcd")
	check("F3 sanitize_markdown output valid UTF-8", valid_utf8(md_clean))

	local unicode_spaces = {
		utf8.char(0x00A0), utf8.char(0x1680), utf8.char(0x2000),
		utf8.char(0x200A), utf8.char(0x202F), utf8.char(0x205F), utf8.char(0x3000),
	}
	for i, sp in unicode_spaces do
		eq("F3 safe_text normalizes Unicode space " .. tostring(i), util.safe_text("a" .. sp .. "b", false), "a b")
		eq("F3 neutralize Unicode-space tag " .. tostring(i), util.neutralize_untrusted("<" .. sp .. "/untrusted-issue-content>"), "[/untrusted-issue-content]")
	end
	local red = util.redact_secrets("fatal: https://user:ghp_SECRET123@github.com/o/r.git and github_pat_ABC_123")
	lacks("F3 redact URL credentials", red, "SECRET123")
	lacks("F3 redact GitHub token", red, "ghp_SECRET123")
	lacks("F3 redact fine-grained token", red, "github_pat_ABC_123")
	has("F3 redact keeps host", red, "[redacted]@github.com")
	eq("F3 agent command rejects non-string", util.clean_agent_command({}), "")
	eq("F3 agent command rejects controls", util.clean_agent_command("omp\nx"), "")
	eq("F3 agent command trims", util.clean_agent_command("  omp-sandboxed  "), "omp-sandboxed")

	local neutral = util.neutralize_untrusted("x" .. utf8.char(0xFEFF) .. "< /untrusted-issue-content>y", 100)
	lacks("F3 neutralize_untrusted strips BOM", neutral, utf8.char(0xFEFF))
	has("F3 neutralize_untrusted neutralizes tag", neutral, "[/untrusted-issue-content]")

	local trunc = util.neutralize_untrusted(string.rep("😀", 4), 10)
	check("F3 neutralize truncation is UTF-8 safe", valid_utf8(trunc) and #trunc <= 10)
	eq("F3 neutralize truncation cuts on codepoint boundary", trunc, string.rep("😀", 2))

	local seed = util.format_seed_message({
		kind = "issue",
		repo = "owner/repo",
		number = 1,
		title = "T" .. utf8.char(0xFEFF),
		url = "https://github.com/owner/repo/issues/1",
	}, "", "Body" .. utf8.char(0x202E) .. " < /untrusted-issue-content>", "feature/x")
	check("F3 seed output valid UTF-8", valid_utf8(seed))
	lacks("F3 seed strips BOM", seed, utf8.char(0xFEFF))
	lacks("F3 seed strips bidi", seed, utf8.char(0x202E))
	local close_count = 0
	for _ in string.gmatch(seed, "</untrusted%-issue%-content>") do
		close_count += 1
	end
	eq("F3 seed has only the wrapper closing tag", close_count, 1)
	has("F3 seed neutralizes injected closing tag", seed, "[/untrusted-issue-content]")
end

-- ---------------------------------------------------------------------------
-- F4: spacing/case variants in untrusted tag neutralization
-- ---------------------------------------------------------------------------
do
	eq("F4 spaced slash partial tag", util.neutralize_untrusted("< /untrusted"), "[/untrusted]")
	eq("F4 spaced slash partial before tag", util.neutralize_untrusted("< /untrusted <b>ok</b>"), "[/untrusted]<b>ok</b>")
	eq("F4 repeated slash tag", util.neutralize_untrusted("<//untrusted-pr-content>"), "[/untrusted-pr-content]")
	eq("F4 spaced repeated slash tag", util.neutralize_untrusted("< / / untrusted-pr-content >"), "[/untrusted-pr-content]")
	eq("F4 spaced slash closed tag", util.neutralize_untrusted("< / untrusted-pr-content >"), "[/untrusted-pr-content]")
	eq("F4 internal spacing tag", util.neutralize_untrusted("<u n t r u s t e d-issue-content>"), "[untrusted-issue-content]")
	eq("F4 uppercase tag", util.neutralize_untrusted("</UNTRUSTED-PR-CONTENT>"), "[/untrusted-pr-content]")
	eq("F4 ordinary HTML and comparison untouched", util.neutralize_untrusted("<b>bold</b> and a < b > c"), "<b>bold</b> and a < b > c")
	eq("F4 ordinary untrusted-prefixed word untouched", util.neutralize_untrusted("<untrustedly> ok"), "<untrustedly> ok")
end

-- ---------------------------------------------------------------------------
-- F2: pendingOpen TTL helpers, window route, and host queue cleanup
-- ---------------------------------------------------------------------------
do
	local now = 100000
	check("F2 valid fresh payload", util.pending_open_valid({ at = now }, now))
	check("F2 rejects expired payload", not util.pending_open_valid({ at = now - util.PENDING_OPEN_TTL - 1 }, now))
	check("F2 rejects legacy payload without at", not util.pending_open_valid({ prompt = "" }, now))
	check("F2 rejects non-table payload", not util.pending_open_valid("x", now))
	check("F2 rejects future timestamp", not util.pending_open_valid({ at = now + 10 }, now))
	check("F2 accepts exact TTL edge", util.pending_open_valid({ at = now - util.PENDING_OPEN_TTL }, now))

	local pending = {
		fresh = { at = now },
		expired = { at = now - util.PENDING_OPEN_TTL - 1 },
		legacy = { prompt = "" },
	}
	local queued = util.pending_open_prune(pending, now)
	eq("F2 prune keeps fresh count", #queued, 1)
	check("F2 prune keeps fresh entry", pending.fresh ~= nil)
	check("F2 prune drops expired entry", pending.expired == nil)
	check("F2 prune drops legacy entry", pending.legacy == nil)

	-- Load window.luau with a fake Tern window API and exercise the real route.
	local win = {
		kv = {},
		toasts = {},
		opened = {},
		agent_starts = {},
		exists_paths = {},
		handler = nil,
	}
	local function fake_tern_window()
		return {
			command = function() end,
			bind = function() end,
			chrome = {
				tab_title = function() end,
				refresh = function() end,
			},
			on = function() end,
			timer = function()
				return { cancel = function() end }
			end,
			fs = {
				exists = function(path)
					return win.exists_paths[path] == true
				end,
			},
			route = {
				link = function(fn)
					win.handler = fn
				end,
			},
			kv = {
				get = function(k)
					return win.kv[k]
				end,
				set = function(k, v)
					win.kv[k] = v
				end,
			},
		}
	end
	local win_cx = {
		settings = { get = function() return nil end },
		session = {
			panes = function() return {} end,
			tabs = function() return {} end,
		},
		layout = {
			focus = function() end,
			new_tab = function(_, opts)
				table.insert(win.opened, opts)
				return { pane = 1 }
			end,
		},
		agents = {
			start = function(_, opts)
				table.insert(win.agent_starts, opts)
				return { pane = 2 }
			end,
		},
		toast = function(_, tone, title, detail)
			table.insert(win.toasts, { tone = tone, title = title, detail = detail })
		end,
		open = function() end,
	}
	tern = fake_tern_window()
	local win_chunk, win_err = loadstring(sources and sources.window or "", "@window.luau")
	check("F2 window source compiles", win_chunk ~= nil, tostring(win_err))
	if win_chunk then
		win_chunk()
	end
	check("F2 window route registered", type(win.handler) == "function")

	local function reset_win()
		win.kv = {}
		win.toasts = {}
		win.opened = {}
		win.agent_starts = {}
		win.exists_paths = {}
	end

	local function add_win_meta(path: string)
		win.exists_paths[path] = true
		win.kv.worktreeMeta = win.kv.worktreeMeta or {}
		win.kv.worktreeMeta[path] = {
			repo = "owner/repo",
			repoRoot = "/tmp/repo",
			displayName = "worktree",
			nameSource = "auto",
			provisionalBranch = false,
			createdAt = 1,
		}
	end

	-- valid fresh pending -> opens idle tab and consumes entry
	local path_ok = "/tmp/worktrees/ok"
	reset_win()
	add_win_meta(path_ok)
	win.kv.pendingOpen = { [path_ok] = { prompt = "", at = os.time() } }
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode(path_ok) }, win_cx)
	eq("F2 window opens fresh pending tab", #win.opened, 1)
	eq("F2 window opens requested path", win.opened[1] and win.opened[1].cwd, path_ok)
	check("F2 window consumes fresh entry", win.kv.pendingOpen == nil)

	-- stale entry -> refused, removed, no tab
	local path_stale = "/tmp/worktrees/stale"
	reset_win()
	add_win_meta(path_stale)
	win.kv.pendingOpen = { [path_stale] = { prompt = "", at = os.time() - util.PENDING_OPEN_TTL - 5 } }
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode(path_stale) }, win_cx)
	eq("F2 window refuses expired link", #win.opened, 0)
	check("F2 window removes expired entry", win.kv.pendingOpen == nil)
	eq("F2 window expired toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link has expired")

	-- legacy entry without timestamp -> refused, removed, no tab
	local path_legacy = "/tmp/worktrees/legacy"
	reset_win()
	add_win_meta(path_legacy)
	win.kv.pendingOpen = { [path_legacy] = { prompt = "" } }
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode(path_legacy) }, win_cx)
	eq("F2 window refuses legacy pending entry", #win.opened, 0)
	check("F2 window removes legacy entry", win.kv.pendingOpen == nil)
	eq("F2 window legacy toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link has expired")

	-- crafted unqueued path -> refused
	local path_crafted = "/tmp/worktrees/crafted"
	reset_win()
	add_win_meta(path_crafted)
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode(path_crafted) }, win_cx)
	eq("F2 window refuses unqueued crafted link", #win.opened, 0)
	eq("F2 window unqueued toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link is not pending")

	-- pending path unknown to disk/meta metadata is still refused (PR #2 fail-closed).
	local path_unknown = "/tmp/worktrees/unknown"
	reset_win()
	win.kv.pendingOpen = { [path_unknown] = { prompt = "", at = os.time() } }
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode(path_unknown) }, win_cx)
	eq("F2 window refuses unknown worktree path", #win.opened, 0)
	eq("F2 window unknown path toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link points to an unknown worktree path")

	-- unsafe canonical path is refused before opening (PR #2 fail-closed).
	reset_win()
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode("/tmp/worktrees/../evil") }, win_cx)
	eq("F2 window refuses dotdot path", #win.opened, 0)
	eq("F2 window unsafe path toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link has an unsafe worktree path")

	-- fresh pending with prompt starts agent and consumes
	local path_prompt = "/tmp/worktrees/prompt"
	reset_win()
	add_win_meta(path_prompt)
	win.kv.pendingOpen = { [path_prompt] = { prompt = "do the task", at = os.time() } }
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode(path_prompt) }, win_cx)
	eq("F2 window starts queued agent prompt", #win.agent_starts, 1)
	eq("F2 window agent prompt cwd", win.agent_starts[1] and win.agent_starts[1].cwd, path_prompt)
	eq("F2 window agent prompt text", win.agent_starts[1] and win.agent_starts[1].prompt, "do the task")
	check("F2 window consumes prompt entry", win.kv.pendingOpen == nil)

	-- Diff pop-out link: capability-checked pending entry (`kind = "diff"`).
	local path_diff = "/tmp/worktrees/diff"
	reset_win()
	add_win_meta(path_diff)
	win.kv.pendingOpen = { [path_diff] = { prompt = "", kind = "diff", at = os.time() } }
	local diff_decision = win.handler({ url = "tern-git-tasks://diff?path=" .. url.encode(path_diff) }, win_cx)
	check("F2 window diff route returns block decision", type(diff_decision) == "table" and diff_decision.block == "git-tasks.diff", tostring(diff_decision and diff_decision.block))
	check("F2 window diff route passes path arg", type(diff_decision) == "table" and type(diff_decision.args) == "table" and diff_decision.args[1] == path_diff)
	check("F2 window diff route consumes pending entry", win.kv.pendingOpen == nil)
	eq("F2 window diff route opens no agent tab", #win.opened, 0)

	-- crafted diff link without pending -> refused, handled
	reset_win()
	add_win_meta(path_diff)
	local d_unq = win.handler({ url = "tern-git-tasks://diff?path=" .. url.encode(path_diff) }, win_cx)
	check("F2 window diff unqueued refused", type(d_unq) == "table" and d_unq.handled == true and d_unq.block == nil)
	eq("F2 window diff unqueued toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link is not pending")

	-- open payload cannot be used as a diff capability and is not consumed
	reset_win()
	add_win_meta(path_diff)
	win.kv.pendingOpen = { [path_diff] = { prompt = "", at = os.time() } }
	local d_wrong = win.handler({ url = "tern-git-tasks://diff?path=" .. url.encode(path_diff) }, win_cx)
	check("F2 window diff rejects open-kind payload", type(d_wrong) == "table" and d_wrong.handled == true and d_wrong.block == nil)
	eq("F2 window diff wrong-kind toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link is not pending")
	check("F2 window diff wrong-kind keeps open entry", win.kv.pendingOpen and win.kv.pendingOpen[path_diff] ~= nil)

	-- diff payload cannot be used as an open capability and is not consumed
	reset_win()
	add_win_meta(path_diff)
	win.kv.pendingOpen = { [path_diff] = { prompt = "", kind = "diff", at = os.time() } }
	win.handler({ url = "tern-git-tasks://open?path=" .. url.encode(path_diff) }, win_cx)
	eq("F2 window open rejects diff-kind payload", #win.opened, 0)
	eq("F2 window open no agent on diff payload", #win.agent_starts, 0)
	eq("F2 window open wrong-kind toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link is not pending")
	check("F2 window open wrong-kind keeps diff entry", win.kv.pendingOpen and win.kv.pendingOpen[path_diff] ~= nil)

	-- expired diff payload is refused and removed
	reset_win()
	add_win_meta(path_diff)
	win.kv.pendingOpen = { [path_diff] = { prompt = "", kind = "diff", at = os.time() - util.PENDING_OPEN_TTL - 5 } }
	local d_exp = win.handler({ url = "tern-git-tasks://diff?path=" .. url.encode(path_diff) }, win_cx)
	check("F2 window diff expired refused", type(d_exp) == "table" and d_exp.handled == true and d_exp.block == nil)
	eq("F2 window diff expired toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link has expired")
	check("F2 window diff expired removed", win.kv.pendingOpen == nil)

	-- diff link unknown worktree metadata fails closed (PR #1 capability check kept)
	reset_win()
	win.kv.pendingOpen = { [path_diff] = { prompt = "", kind = "diff", at = os.time() } }
	local d_unknown = win.handler({ url = "tern-git-tasks://diff?path=" .. url.encode(path_diff) }, win_cx)
	check("F2 window diff unknown meta refused", type(d_unknown) == "table" and d_unknown.handled == true and d_unknown.block == nil)
	eq("F2 window diff unknown meta toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link points to an unknown worktree path")

	-- diff link unsafe traversal is refused before pending checks
	reset_win()
	local d_unsafe = win.handler({ url = "tern-git-tasks://diff?path=" .. url.encode("/tmp/worktrees/../evil") }, win_cx)
	check("F2 window diff unsafe refused", type(d_unsafe) == "table" and d_unsafe.handled == true and d_unsafe.block == nil)
	eq("F2 window diff unsafe toast", win.toasts[1] and win.toasts[1].title, "Git Tasks link has an unsafe worktree path")

	-- Load host.luau with a fake Tern host API.
	local host_rt = {
		kv = {},
		toasts = {},
		opened = {},
		removes = {},
		mkdirs = {},
		panes = { { pane = 77 } },
		remove_error = nil,
		mkdir_error = nil,
		def = nil,
		process_handler = nil,
		exists = function() return false end,
	}
	local host_cx = {
		pane = 77,
		render = function() end,
		frame = function() end,
		toast = function(_, tone, title, detail)
			table.insert(host_rt.toasts, { tone = tone, title = title, detail = detail })
		end,
		open = function(_, target)
			table.insert(host_rt.opened, target)
		end,
	}
	local function fake_tern_host()
		return {
			ui = {},
			kv = {
				get = function(k)
					return host_rt.kv[k]
				end,
				set = function(k, v)
					host_rt.kv[k] = v
				end,
			},
			json = {
				null = "null",
				array = function(t) return t end,
				decode = function() return {} end,
			},
			chrome = {
				widget = function() end,
				refresh = function() end,
			},
			on = function() end,
			block = {
				define = function(id, def)
					host_rt.defs = host_rt.defs or {}
					host_rt.defs[id] = def
					if id == "tasks" then
						host_rt.def = def
					end
				end,
			},
			pane = {
				list = function()
					return host_rt.panes
				end,
			},
			timer = function()
				return { cancel = function() end }
			end,
			getenv = function(name)
				if name == "HOME" then
					return "/tmp/home"
				end
				return nil
			end,
			fs = {
				exists = function(path)
					return host_rt.exists(path)
				end,
				mkdir = function(path)
					table.insert(host_rt.mkdirs, path)
					if host_rt.mkdir_error then
						error(host_rt.mkdir_error, 0)
					end
				end,
				remove = function(path)
					table.insert(host_rt.removes, path)
					if host_rt.remove_error then
						error(host_rt.remove_error, 0)
					end
				end,
			},
			process = {
				run = function(argv, opts, cb)
					if host_rt.process_handler then
						host_rt.process_handler(argv, opts, cb)
					else
						cb({ status = 0, stdout = "", stderr = "", timed_out = false })
					end
				end,
			},
		}
	end
	tern = fake_tern_host()
	local host_chunk, host_err = loadstring(sources and sources.host or "", "@host.luau")
	check("F2 host source compiles", host_chunk ~= nil, tostring(host_err))
	if host_chunk then
		host_chunk()
	end
	check("F2 host block defined", host_rt.def ~= nil)
	local host_state = host_rt.def.init(host_cx, {}, nil)
	host_state.cx = host_cx

	-- Host queue cleanup: prune stale/legacy, cap at PENDING_OPEN_MAX.
	local qnow = os.time()
	local pending_box = {}
	for i = 1, 21 do
		pending_box["/tmp/old" .. tostring(i)] = { prompt = "", at = qnow - (22 - i) }
	end
	pending_box["/tmp/legacy"] = { prompt = "" }
	pending_box["/tmp/expired"] = { prompt = "", at = qnow - util.PENDING_OPEN_TTL - 10 }
	host_rt.kv.pendingOpen = pending_box
	host_rt.opened = {}
	host_rt.toasts = {}
	host_state.mode = "detail"
	host_state.detailItem = { kind = "pr", repo = "owner/repo", number = 2, title = "x" }
	host_state.detailWorktree = "/tmp/new-worktree"
	host_state.detailCheckout = { branch = "feature/new" }
	host_rt.def.event(host_state, { ev = "action", act = "detail.openWorktree" }, host_cx)
	local after_box = host_rt.kv.pendingOpen
	check("F2 host queue exists", type(after_box) == "table")
	local count = 0
	for _ in pairs(after_box or {}) do
		count += 1
	end
	eq("F2 host queue capped at 20 including new", count, 20)
	check("F2 host queue new entry present", after_box and after_box["/tmp/new-worktree"] ~= nil)
	check("F2 host queue new entry fresh", after_box and util.pending_open_valid(after_box["/tmp/new-worktree"], os.time()))
	check("F2 host queue dropped legacy", after_box and after_box["/tmp/legacy"] == nil)
	check("F2 host queue dropped expired", after_box and after_box["/tmp/expired"] == nil)
	check("F2 host queue dropped oldest fresh", after_box and after_box["/tmp/old1"] == nil and after_box["/tmp/old2"] == nil)
	check("F2 host queue kept newer fresh", after_box and after_box["/tmp/old3"] ~= nil)
	eq("F2 host opened link count", #host_rt.opened, 1)
	has("F2 host opened encoded link", host_rt.opened[1] or "", "tern-git-tasks://open?path=")

	-- F6: failed-clone cleanup ordering, error reporting and cleanup failure.
	local function setup_clone_scenario(mode: string, opts: { remove_error: string?, mkdir_error: string?, clone_ok: boolean? }?)
		host_rt.toasts = {}
		host_rt.removes = {}
		host_rt.mkdirs = {}
		host_rt.opened = {}
		host_rt.remove_error = opts and opts.remove_error or nil
		host_rt.mkdir_error = opts and opts.mkdir_error or nil
		host_rt.exists = function() return false end
		host_rt.process_handler = function(argv, _, cb)
			if argv[1] == "gh" and argv[2] == "repo" and argv[3] == "clone" then
				if opts and opts.clone_ok then
					cb({ status = 0, stdout = "", stderr = "", timed_out = false })
				else
					cb({ status = 1, stdout = "", stderr = "fatal: clone failed", timed_out = false })
				end
				return
			end
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		end
		host_state.mode = mode
		host_state.setupItem = { kind = "issue", repo = "owner/repo", number = 3, title = "Task" }
		host_state.setupBranch = "issue/3-task"
		host_state.setupBase = ""
		host_state.setupSkill = ""
		host_state.setupTarget = "/tmp/target"
		host_state.cloneRoots = { "/tmp/clones" }
		host_state.setupBusy = false
		host_state.setupError = nil
		host_state.setupExisting = nil
		host_state.setupExistingBranch = nil
		host_state.setupCloneRoot = nil
		host_state.setupReview = false
		host_state.retired = false
	end

	-- Live failure: cleaned up and reported.
	setup_clone_scenario("setup")
	host_rt.def.event(host_state, { ev = "action", act = "setup.clone" }, host_cx)
	eq("F6 live failed clone removes new destRoot", #host_rt.removes, 1)
	eq("F6 cleanup target path", host_rt.removes[1], "/tmp/target/repo")
	eq("F6 live clone failure clears busy", host_state.setupBusy, false)
	has("F6 live clone failure reported", tostring(host_state.setupError or ""), "Clone failed")
	has("F6 live clone error detail kept", tostring(host_state.setupError or ""), "fatal: clone failed")
	eq("F6 live clone error toasted", host_rt.toasts[1] and host_rt.toasts[1].tone, "error")

	-- Stale setup mode: cleanup still happens before alive/mode guard.
	setup_clone_scenario("list")
	host_rt.def.event(host_state, { ev = "action", act = "setup.clone" }, host_cx)
	eq("F6 stale-mode failed clone still cleans destRoot", #host_rt.removes, 1)
	eq("F6 stale-mode cleanup target", host_rt.removes[1], "/tmp/target/repo")

	-- Cleanup failure is surfaced instead of swallowed.
	setup_clone_scenario("setup", { remove_error = "disk busy" })
	host_rt.def.event(host_state, { ev = "action", act = "setup.clone" }, host_cx)
	eq("F6 cleanup attempted on cleanup error", #host_rt.removes, 1)
	has("F6 cleanup failure appended to error", tostring(host_state.setupError or ""), "cleanup failed: disk busy")
	eq("F6 cleanup failure clears busy", host_state.setupBusy, false)

	-- mkdir failure is reported rather than swallowed and does not start clone.
	local clone_started = false
	setup_clone_scenario("setup", { mkdir_error = "read-only" })
	local base_handler = host_rt.process_handler
	host_rt.process_handler = function(argv, opts, cb)
		if argv[1] == "gh" then
			clone_started = true
		end
		base_handler(argv, opts, cb)
	end
	host_rt.def.event(host_state, { ev = "action", act = "setup.clone" }, host_cx)
	check("F6 mkdir failure stops before clone", not clone_started)
	has("F6 mkdir failure reported", tostring(host_state.setupError or ""), "Could not create clone folder")
	eq("F6 mkdir failure clears busy", host_state.setupBusy, false)

	-- Stale setup worktree callback must not mutate a newer setup screen.
	setup_clone_scenario("setup")
	host_rt.toasts = {}
	host_rt.opened = {}
	host_state.setupCloneRoot = "/tmp/clones"
	local deferred_add: any = nil
	host_rt.process_handler = function(argv, _, cb)
		if argv[1] == "sh" then
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		elseif argv_has(argv, "list") and argv_has(argv, "worktree") then
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		elseif argv_has(argv, "rev-parse") then
			cb({ status = 128, stdout = "", stderr = "", timed_out = false })
		elseif argv_has(argv, "add") and argv_has(argv, "worktree") then
			deferred_add = cb
		else
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		end
	end
	host_rt.def.event(host_state, { ev = "action", act = "setup.create" }, host_cx)
	check("F6 setup.create defers worktree add", deferred_add ~= nil)
	local old_item = host_state.setupItem
	local new_item = { kind = "issue", repo = "owner/repo", number = 4, title = "Other" }
	host_state.setupGen += 1
	host_state.setupItem = new_item
	host_state.setupBusy = true
	host_state.mode = "setup"
	host_rt.toasts = {}
	host_rt.opened = {}
	host_rt.kv.pendingOpen = nil
	if deferred_add then
		deferred_add({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	check("F6 stale setup callback keeps new item", host_state.setupItem == new_item and old_item ~= new_item)
	eq("F6 stale setup callback keeps setup mode", host_state.mode, "setup")
	eq("F6 stale setup callback keeps busy", host_state.setupBusy, true)
	eq("F6 stale setup callback opens no link", #host_rt.opened, 0)
	eq("F6 stale setup callback toasts nothing", #host_rt.toasts, 0)
	eq("F6 stale setup callback queues no pending open", host_rt.kv.pendingOpen, nil)

	-- PR 2 diff guard: diffGen generation abort + alive(state) fail-closed.
	do
		local diff_path = "/tmp/repo/.worktrees/w1"
		host_rt.panes = { { pane = 77 } }
		host_rt.toasts = {}
		host_rt.opened = {}
		host_rt.exists = function(path)
			return path == diff_path or path == "/tmp/repo"
		end
		host_rt.kv = {
			worktreeMeta = {
				[diff_path] = {
					repo = "owner/repo",
					repoRoot = "/tmp/repo",
					displayName = "Diff worktree",
					nameSource = "auto",
					provisionalBranch = true,
					createdAt = 1,
				},
			},
		}
		tern.sha256 = function(_s) return string.rep("a", 64) end
		local calls: { { argv: { string }, cb: (any) -> () } } = {}
		host_rt.process_handler = function(argv, _opts, cb)
			table.insert(calls, { argv = argv, cb = cb })
		end
		host_state.retired = false
		host_state.mode = "list"
		host_state.focus = nil
		host_state.items = {
			{ kind = "worktree", repo = "owner/repo", repoRoot = "/tmp/repo", path = diff_path, branch = "wt/w1", title = "wt/w1", number = 0, state = "OPEN" },
		}
		host_state.filter = { state = "open", kind = "all", sort = "updated", group = false }
		local token = util.item_token(host_state.items[1])
		host_rt.def.event(host_state, { ev = "action", act = "wt.diff:" .. token }, host_cx)
		eq("diff mode opens inline", host_state.mode, "diff")
		check("diff phase 1 starts", #calls >= 1 and host_state.diffPhase == "phase1")
		local gen1 = host_state.diffGen
		-- The Phase 1 numstat callback is the third pending process.
		local old_cb = calls[3] and calls[3].cb
		-- Refresh bumps diffGen; fire old callback and assert it is ignored.
		host_rt.def.key(host_state, { name = "r", ctrl = false, alt = false, shift = false, meta = false }, host_cx)
		check("diff refresh bumps generation", host_state.diffGen > gen1)
		local calls_after_refresh = #calls
		host_state.diffFiles = {}
		host_state.diffError = nil
		host_state.diffPhase = "phase1"
		if old_cb then
			old_cb({ status = 0, stdout = "1\t0\tstale.txt\0", stderr = "", timed_out = false })
		end
		if not old_cb then
			check("diff phase1 numstat callback captured", false)
		end
		eq("stale diff callback does not add files", #host_state.diffFiles, 0)
		eq("stale diff callback does not launch work", #calls, calls_after_refresh)
		eq("stale diff callback keeps phase", host_state.diffPhase, "phase1")
		-- Alive fail-closed: pane gone rejects current generation callback and retires.
		local dead_cb = calls[#calls] and calls[#calls].cb
		host_rt.panes = {}
		if dead_cb then
			dead_cb({ status = 0, stdout = "1\t0\tdead.txt\0", stderr = "", timed_out = false })
		end
		eq("dead pane diff callback does not add files", #host_state.diffFiles, 0)
		eq("dead pane diff retires block", host_state.retired, true)
		-- Popout queues a diff capability and opens the diff link.
		host_rt.panes = { { pane = 77 } }
		host_state.retired = false
		host_rt.kv.pendingOpen = nil
		host_state.mode = "diff"
		host_state.diffBlock = false
		host_state.diffPath = diff_path
		host_state.diffBranch = "wt/w1"
		host_rt.def.event(host_state, { ev = "action", act = "diff.popout" }, host_cx)
		local q = host_rt.kv.pendingOpen and host_rt.kv.pendingOpen[diff_path]
		check("diff popout queue kind diff", type(q) == "table" and q.kind == "diff", tostring(q and q.kind))
		check("diff popout link opened", type(host_rt.opened[1]) == "string" and string.find(host_rt.opened[1], "tern-git-tasks://diff?path=", 1, true) ~= nil)

		-- F4: unregistered-but-existing path must fail closed on refresh/scope load.
		local unreg = "/tmp/repo/.worktrees/unregistered"
		host_rt.exists = function(path)
			return path == diff_path or path == "/tmp/repo" or path == unreg
		end
		calls = {}
		host_state.diffPath = unreg
		host_state.diffFiles = {}
		host_state.diffError = nil
		host_rt.def.key(host_state, { name = "r", ctrl = false, alt = false, shift = false, meta = false }, host_cx)
		eq("unregistered diff refresh phase error", host_state.diffPhase, "error")
		has("unregistered diff refresh error", tostring(host_state.diffError or ""), "not registered")
		eq("unregistered diff refresh launches no git", #calls, 0)
		if host_rt.defs and host_rt.defs.diff then
			local bad_diff = host_rt.defs.diff.init(host_cx, { unreg }, nil)
			has("unregistered diff block init error", tostring(bad_diff.diffError or ""), "not registered")
		end
	end
end

-- ---------------------------------------------------------------------------
-- F2 residual: scan_clones protocol flattening / control dir names
-- ---------------------------------------------------------------------------
do
	local git = require("git")
	local captured_script: string? = nil
	local stdout = table.concat({
		"/tmp/good\thttps://github.com/owner/repo",
		"/tmp/bad\27name\thttps://github.com/owner/repo2",
		"/tmp/cr\rname\thttps://github.com/owner/repo4",
		"/tmp/tab\tname\thttps://github.com/owner/repo3",
		"no-tab-path",
	}, "\n")
	tern = {
		getenv = function(name)
			if name == "HOME" then
				return "/tmp/home"
			end
			return nil
		end,
		process = {
			run = function(argv, _, cb)
				captured_script = argv[3]
				cb({ status = 0, stdout = stdout, stderr = "", timed_out = false })
			end,
		},
	}
	local clones: any = nil
	local scan_err: string? = nil
	git.scan_clones({ "/tmp/roots" }, function(list, err)
		clones = list
		scan_err = err
	end)
	check("F2 scan_clones succeeds", clones ~= nil and scan_err == nil, tostring(scan_err))
	local script = captured_script or ""
	has("F2 scan script flattens LF/CR/TAB", script, "tr '\\n\\r\\t' '   '")
	has("F2 scan script skips control dir names", script, "*[[:cntrl:]]*) continue")
	eq("F2 scan rejects control-char path/remote lines", clones and #clones, 1)
	eq("F2 scan keeps good clone path", clones and clones[1] and clones[1].path, "/tmp/good")
	eq("F2 scan keeps good clone repo", clones and clones[1] and clones[1].repo, "owner/repo")
end

-- ---------------------------------------------------------------------------
-- F5: worktree suffix and argv coherence (fake git runner)
-- ---------------------------------------------------------------------------
do
	local git = require("git")

	local function run_create_worktree(opts: { branch_exists: boolean, base: string?, exists: (string) -> boolean, list_stdout: string? })
		local calls: { { string } } = {}
		local add_argv: { string }? = nil
		local done = false
		local result: any = nil
		tern = {
			fs = {
				exists = function(path)
					return opts.exists(path)
				end,
			},
			process = {
				run = function(argv, _, cb)
					table.insert(calls, argv)
					if argv_has(argv, "list") and argv_has(argv, "worktree") then
						cb({ status = 0, stdout = opts.list_stdout or "", stderr = "", timed_out = false })
					elseif argv_has(argv, "rev-parse") then
						cb({ status = if opts.branch_exists then 0 else 128, stdout = "", stderr = "", timed_out = false })
					elseif argv_has(argv, "fetch") then
						cb({ status = 0, stdout = "", stderr = "", timed_out = false })
					elseif argv_has(argv, "add") and argv_has(argv, "worktree") then
						add_argv = argv
						cb({ status = 0, stdout = "", stderr = "", timed_out = false })
					else
						cb({ status = 0, stdout = "", stderr = "", timed_out = false })
					end
				end,
			},
		}
		git.create_worktree("/tmp/root", "issue/1-fix", opts.base, function(path: string?, branch: string?, err: string?)
			result = { path = path, branch = branch, err = err }
			done = true
		end)
		check("F5 create_worktree callback fired", done)
		return result, calls, add_argv
	end

	-- Branch collision + slug path collision: branch suffix and path suffix must agree.
	local res, calls, add = run_create_worktree({
		branch_exists = true,
		exists = function(path)
			return string.match(path, "^/tmp/root/%.worktrees/issue%-1%-fix%-%d+$") ~= nil
		end,
		list_stdout = "worktree /tmp/root\nbranch refs/heads/main\n",
	})
	check("F5 branch collision succeeds", res and res.err == nil)
	check("F5 branch collision has timestamp suffix", res and string.match(res.branch or "", "^issue/1%-fix%-%d+$") ~= nil)
	local expected_dir = ".worktrees/" .. string.gsub(res.branch or "", "/", "-") .. "-1"
	eq("F5 path collision suffix matches branch suffix", res and res.path, "/tmp/root/" .. expected_dir)
	check("F5 worktree add argv captured", add ~= nil)
	if add then
		eq("F5 argv[1]", add[1], "git")
		eq("F5 argv[2]", add[2], "-C")
		eq("F5 argv[3]", add[3], "/tmp/root")
		eq("F5 argv[4]", add[4], "worktree")
		eq("F5 argv[5]", add[5], "add")
		eq("F5 argv[6] is -b before path", add[6], "-b")
		eq("F5 argv[7] is used branch", add[7], res and res.branch)
		eq("F5 argv[8] is requested dir", add[8], expected_dir)
		eq("F5 argv path length", #add, 8)
	end

	-- Normal no-collision path with base ref: git worktree add -b branch dir base.
	local res2, _, add2 = run_create_worktree({
		branch_exists = false,
		base = "origin/main",
		exists = function() return false end,
		list_stdout = "worktree /tmp/root\nbranch refs/heads/main\n",
	})
	check("F5 normal create succeeds", res2 and res2.err == nil)
	eq("F5 normal branch kept", res2 and res2.branch, "issue/1-fix")
	eq("F5 normal path", res2 and res2.path, "/tmp/root/.worktrees/issue-1-fix")
	if add2 then
		eq("F5 normal argv option before path", add2[6] .. add2[7], "-bissue/1-fix")
		eq("F5 normal argv path", add2[8], ".worktrees/issue-1-fix")
		eq("F5 normal argv base last", add2[9], "origin/main")
		eq("F5 normal argv length", #add2, 9)
	end

	-- Existing worktree on the branch is reused without an add.
	local add_calls = 0
	tern = {
		fs = { exists = function() return true end },
		process = {
			run = function(argv, _, cb)
				if argv_has(argv, "add") and argv_has(argv, "worktree") then
					add_calls += 1
				end
				if argv_has(argv, "list") and argv_has(argv, "worktree") then
					cb({ status = 0, stdout = "worktree /tmp/root/.worktrees/existing\nbranch refs/heads/issue/1-fix\n", stderr = "", timed_out = false })
				else
					cb({ status = 0, stdout = "", stderr = "", timed_out = false })
				end
			end,
		},
	}
	local reused_path: string? = nil
	git.create_worktree("/tmp/root", "issue/1-fix", "", function(path: string?, branch: string?, err: string?)
		reused_path = path
		check("F5 reuse no error", err == nil and branch == "issue/1-fix", tostring(err))
	end)
	eq("F5 reuse existing worktree path", reused_path, "/tmp/root/.worktrees/existing")
	eq("F5 reuse does not run worktree add", add_calls, 0)

	-- A symlinked .worktrees parent is rejected before any worktree add runs.
	local guard_result: any = nil
	local guard_add_ran = false
	local function guard_runner(argv, _, cb)
		if argv[1] == "sh" then
			cb({ status = 42, stdout = "", stderr = "", timed_out = false })
		elseif argv_has(argv, "add") and argv_has(argv, "worktree") then
			guard_add_ran = true
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		else
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		end
	end
	tern = {
		fs = { exists = function() return false end },
		process = { run = guard_runner },
	}
	git.create_worktree("/tmp/root", "issue/9-guard", "", function(path: string?, branch: string?, err: string?)
		guard_result = { path = path, branch = branch, err = err }
	end)
	check("F5 symlinked .worktrees rejected", guard_result ~= nil and guard_result.err ~= nil and string.find(tostring(guard_result.err), "unsafe .worktrees", 1, true) ~= nil, tostring(guard_result and guard_result.err))
	check("F5 symlinked .worktrees runs no worktree add", not guard_add_ran)

	local iso_result: any = nil
	local iso_add_ran = false
	local function iso_runner(argv, _, cb)
		if argv[1] == "sh" then
			cb({ status = 42, stdout = "", stderr = "", timed_out = false })
		elseif argv_has(argv, "add") and argv_has(argv, "worktree") then
			iso_add_ran = true
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		else
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		end
	end
	tern.process.run = iso_runner
	git.create_isolated_worktree("/tmp/root", { short_id = "abc", branch = "wt/guard" }, function(path: string?, err: string?)
		iso_result = { path = path, err = err }
	end)
	check("F5 isolated symlinked .worktrees rejected", iso_result ~= nil and iso_result.err ~= nil and string.find(tostring(iso_result.err), "unsafe .worktrees", 1, true) ~= nil, tostring(iso_result and iso_result.err))
	check("F5 isolated symlinked .worktrees runs no add", not iso_add_ran)
end

-- ---------------------------------------------------------------------------
-- F7: comment retention cap and check name sanitization in gh.view_item
-- ---------------------------------------------------------------------------
do
	local gh = require("gh")
	local gh_rt = { data = nil }
	tern = {
		getenv = function() return nil end,
		fs = { exists = function() return false end },
		json = {
			decode = function()
				return gh_rt.data
			end,
		},
		process = {
			run = function(_, _, cb)
				cb({ status = 0, stdout = "{\"ok\":true}", stderr = "", timed_out = false })
			end,
		},
	}
	local raw_comments = {}
	for i = 1, 40 do
		table.insert(raw_comments, {
			author = { login = "u" .. tostring(i) .. utf8.char(0x202E) },
			body = "c" .. tostring(i) .. utf8.char(0xFEFF),
			createdAt = "2025-01-01T00:00:00Z",
		})
	end
	gh_rt.data = {
		number = 5,
		title = "Title" .. utf8.char(0xFEFF),
		body = "Body" .. utf8.char(0x202E),
		state = "OPEN",
		author = { login = "alice" .. utf8.char(0x2060) },
		createdAt = "2025-01-01T00:00:00Z",
		updatedAt = "2025-01-01T00:00:00Z",
		url = "https://github.com/owner/repo/pull/5",
		labels = { { name = "bug" .. utf8.char(0x202E) } },
		assignees = {},
		reviewRequests = {},
		comments = raw_comments,
		statusCheckRollup = {
			{ name = "build" .. utf8.char(0xFEFF) .. " < /untrusted-pr-content>", conclusion = "SUCCESS", status = "COMPLETED" },
			{ context = "lint" .. utf8.char(0x200B), conclusion = "FAILURE", status = "COMPLETED" },
			{ name = "<untrustedly> ok", conclusion = "SUCCESS", status = "COMPLETED" },
		},
	}
	local detail: any = nil
	local detail_err: string? = nil
	gh.view_item({ kind = "pr", repo = "owner/repo", number = 5 }, function(d, err)
		detail = d
		detail_err = err
	end)
	check("F7 view_item succeeds", detail ~= nil and detail_err == nil, tostring(detail_err))
	if detail then
		eq("F7 comments capped in data path", #detail.comments, gh.MAX_COMMENTS)
		eq("F7 comment cap is 30", gh.MAX_COMMENTS, 30)
		eq("F7 first comment body sanitized", detail.comments[1].body, "c1")
		eq("F7 first comment author sanitized", detail.comments[1].author, "u1")
		local joined_comments = {}
		for _, c in detail.comments do
			table.insert(joined_comments, c.body)
		end
		check("F7 later comments not stored", string.find(table.concat(joined_comments, "\n"), "c31", 1, true) == nil)
		eq("F7 check name sanitized and neutralized", detail.checks[1].name, "build [/untrusted-pr-content]")
		eq("F7 check context fallback sanitized", detail.checks[2].name, "lint")
		eq("F7 ordinary check name untouched", detail.checks[3].name, "<untrustedly> ok")
		eq("F7 title sanitized", detail.title, "Title")
		eq("F7 author sanitized", detail.author, "alice")

		-- Round-2: individual comment body length is bounded too.
		gh_rt.data = {
			number = 6,
			title = "Long",
			body = "",
			state = "OPEN",
			author = { login = "alice" },
			createdAt = "2025-01-01T00:00:00Z",
			updatedAt = "2025-01-01T00:00:00Z",
			url = "https://github.com/owner/repo/pull/6",
			labels = {},
			assignees = {},
			reviewRequests = {},
			comments = {
				{ author = { login = "bob" }, body = string.rep("é", 3000) .. "TAIL", createdAt = "2025-01-01T00:00:00Z" },
			},
			statusCheckRollup = {},
		}
		local long_detail: any = nil
		local long_err: string? = nil
		gh.view_item({ kind = "pr", repo = "owner/repo", number = 6 }, function(d, err)
			long_detail = d
			long_err = err
		end)
			check("F7 long comment view succeeds", long_detail ~= nil and long_err == nil, tostring(long_err))
			if long_detail then
				local body = long_detail.comments[1] and long_detail.comments[1].body or ""
				check("F7 comment body length capped", #body <= gh.MAX_COMMENT_CHARS, "len=" .. tostring(#body))
				check("F7 capped body valid UTF-8", valid_utf8(body))
				has("F7 capped body ends with ellipsis", body, "…")
				lacks("F7 long comment tail dropped", body, "TAIL")
			end

			-- Detail body and list arrays are bounded at ingestion.
			local many_labels: { any } = {}
			local many_assignees: { any } = {}
			local many_reviewers: { any } = {}
			local many_checks: { any } = {}
			for i = 1, 150 do
				table.insert(many_labels, { name = "label" .. tostring(i) })
				table.insert(many_assignees, { login = "assignee" .. tostring(i) })
				table.insert(many_reviewers, { requestedReviewer = { login = "reviewer" .. tostring(i) } })
				table.insert(many_checks, { name = "check" .. tostring(i), conclusion = "SUCCESS", status = "COMPLETED" })
			end
			gh_rt.data = {
				number = 7,
				title = "Big detail",
				body = string.rep("é", 20000) .. "BODYTAIL",
				state = "OPEN",
				author = { login = "alice" },
				createdAt = "2025-01-01T00:00:00Z",
				updatedAt = "2025-01-01T00:00:00Z",
				url = "https://github.com/owner/repo/pull/7",
				labels = many_labels,
				assignees = many_assignees,
				reviewRequests = many_reviewers,
				comments = {},
				statusCheckRollup = many_checks,
			}
			local big_detail: any = nil
			local big_err: string? = nil
			gh.view_item({ kind = "pr", repo = "owner/repo", number = 7 }, function(d, err)
				big_detail = d
				big_err = err
			end)
			check("F7 large detail view succeeds", big_detail ~= nil and big_err == nil, tostring(big_err))
			if big_detail then
				check("F7 body length capped", #big_detail.body <= gh.MAX_BODY_CHARS, "len=" .. tostring(#big_detail.body))
				check("F7 capped body valid UTF-8", valid_utf8(big_detail.body))
				has("F7 body ends with ellipsis", big_detail.body, "…")
				lacks("F7 body tail dropped", big_detail.body, "BODYTAIL")
				eq("F7 labels capped", #big_detail.labels, gh.MAX_LABELS)
				eq("F7 assignees capped", #big_detail.assignees, gh.MAX_ASSIGNEES)
				eq("F7 reviewers capped", #big_detail.reviewers, gh.MAX_REVIEWERS)
				eq("F7 checks capped", #big_detail.checks, gh.MAX_CHECKS)
			end
	end
end

print(string.format("security_probes: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("security probes failed:\n" .. table.concat(failures, "\n"))
end
