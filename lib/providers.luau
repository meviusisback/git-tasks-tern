-- Agent provider catalog for worktree tabs. Commands are static and validated:
-- user input only selects an id, never raw shell text. Every concrete agent
-- has both a sandboxed and a not-sandboxed entry; sandboxed entries use the
-- installed wrapper or the provider's native sandbox/restricted mode.

local util = require("./util")

local providers = {}

providers.DEFAULT_ID = "default"

-- Provider choices shown in the form (base id). The mode (sandboxed or not)
-- is a separate control, so every agent stays visible in both modes.
providers.BASES = {
	{ id = "default", label = "Default (configured agent)", detail = "Uses Settings agent command or Tern's default agent" },
	{ id = "codex", label = "Codex" },
	{ id = "claude", label = "Claude" },
	{ id = "omp", label = "OMP" },
	{ id = "pi", label = "Pi" },
	{ id = "agy", label = "agy" },
	{ id = "opencode", label = "OpenCode" },
	{ id = "hermes", label = "Hermes" },
	{ id = "copilot", label = "Copilot" },
}

providers.LIST = {
	{
		id = "default",
		base = "default",
		sandboxed = false,
		label = "Default (configured agent)",
		group = "Default",
		command = "",
		detail = "Uses Settings agent command or Tern's default agent",
	},
	{
		id = "codex-sandboxed",
		base = "codex",
		sandboxed = true,
		label = "Codex (sandboxed)",
		group = "Sandboxed",
		command = "codex --sandbox workspace-write",
	},
	{
		id = "claude-restricted",
		base = "claude",
		sandboxed = true,
		label = "Claude (sandboxed / restricted)",
		group = "Sandboxed / restricted",
		command = "claude --restricted",
	},
	{
		id = "omp-sandboxed",
		base = "omp",
		sandboxed = true,
		label = "OMP (sandboxed)",
		group = "Sandboxed",
		command = "omp-sandboxed",
	},
	{
		id = "pi-sandboxed",
		base = "pi",
		sandboxed = true,
		label = "Pi (sandboxed)",
		group = "Sandboxed",
		command = "pi-sandboxed",
	},
	{
		id = "agy-sandboxed",
		base = "agy",
		sandboxed = true,
		label = "agy (sandboxed)",
		group = "Sandboxed",
		command = "agy-sandboxed",
	},
	{
		id = "opencode-sandboxed",
		base = "opencode",
		sandboxed = true,
		label = "OpenCode (sandboxed)",
		group = "Sandboxed",
		command = "opencode-sandboxed",
	},
	{
		id = "hermes-sandboxed",
		base = "hermes",
		sandboxed = true,
		label = "Hermes (sandboxed)",
		group = "Sandboxed",
		command = "hermes-sandboxed",
	},
	{
		id = "copilot-sandboxed",
		base = "copilot",
		sandboxed = true,
		label = "Copilot (sandboxed)",
		group = "Sandboxed",
		command = "copilot --sandbox",
	},
	{
		id = "codex",
		base = "codex",
		sandboxed = false,
		label = "Codex",
		group = "Not sandboxed",
		command = "codex",
	},
	{
		id = "claude",
		base = "claude",
		sandboxed = false,
		label = "Claude",
		group = "Not sandboxed",
		command = "claude",
	},
	{
		id = "omp",
		base = "omp",
		sandboxed = false,
		label = "OMP",
		group = "Not sandboxed",
		command = "omp",
	},
	{
		id = "pi",
		base = "pi",
		sandboxed = false,
		label = "Pi",
		group = "Not sandboxed",
		command = "pi",
	},
	{
		id = "agy",
		base = "agy",
		sandboxed = false,
		label = "agy",
		group = "Not sandboxed",
		command = "agy",
	},
	{
		id = "opencode",
		base = "opencode",
		sandboxed = false,
		label = "OpenCode",
		group = "Not sandboxed",
		command = "opencode",
	},
	{
		id = "hermes",
		base = "hermes",
		sandboxed = false,
		label = "Hermes",
		group = "Not sandboxed",
		command = "hermes",
	},
	{
		id = "copilot",
		base = "copilot",
		sandboxed = false,
		label = "Copilot",
		group = "Not sandboxed",
		command = "copilot",
	},
}

local BY_ID: { [string]: any } = {}
local BY_BASE: { [string]: any } = {}
for _, provider in providers.LIST do
	BY_ID[provider.id] = provider
end
for _, base in providers.BASES do
	BY_BASE[base.id] = base
end

function providers.is_id(raw: any): boolean
	return type(raw) == "string" and BY_ID[raw] ~= nil
end

function providers.is_base_id(raw: any): boolean
	return type(raw) == "string" and BY_BASE[raw] ~= nil
end

function providers.is_worktree_provider(raw: any): boolean
	return providers.is_id(raw) and raw ~= providers.DEFAULT_ID
end

function providers.normalize_id(raw: any): string
	if providers.is_id(raw) then
		return raw
	end
	return providers.DEFAULT_ID
end

function providers.normalize_base(raw: any): string
	if providers.is_base_id(raw) then
		return raw
	end
	if providers.is_id(raw) then
		return BY_ID[raw].base
	end
	return providers.DEFAULT_ID
end

-- Splits a stored combined id into its base provider and sandboxed flag.
-- Unknown or default values yield the default provider with sandboxing on, so
-- choosing a concrete provider from the default lands on its sandboxed entry.
function providers.split(raw: any): (string, boolean)
	local entry = if type(raw) == "string" then BY_ID[raw] else nil
	if entry then
		if entry.base == providers.DEFAULT_ID then
			return providers.DEFAULT_ID, true
		end
		return entry.base, entry.sandboxed == true
	end
	return providers.DEFAULT_ID, true
end

function providers.combine(base_raw: any, sandboxed: any): string
	local base = providers.normalize_base(base_raw)
	if base == providers.DEFAULT_ID then
		return providers.DEFAULT_ID
	end
	if sandboxed == true then
		for _, provider in providers.LIST do
			if provider.base == base and provider.sandboxed == true then
				return provider.id
			end
		end
	end
	return base
end

function providers.get(raw: any): any?
	if not providers.is_id(raw) then
		return nil
	end
	return BY_ID[raw]
end

-- Model picker seam (see docs/model-picker.md). Only verified interactive
-- flags are recorded: opencode's TUI has no --model, hermes -m applies only
-- to -z/--tui, and Default's CLI is unknown, so those bases have no flag and
-- never receive a model token. Catalogs are alias seeds where the vendor
-- documents stable aliases, otherwise discovered at runtime (omp/pi); a
-- base with a flag but no catalog (codex, agy) shows no picker.
providers.MODEL_FLAGS = {
	omp = "--model=",
	pi = "--model",
	claude = "--model",
	codex = "--model",
	agy = "--model",
	copilot = "--model",
}

providers.MODEL_SEEDS = {
	claude = {
		{ value = "sonnet", label = "Sonnet (alias)" },
		{ value = "opus", label = "Opus (alias)" },
		{ value = "fable", label = "Fable (alias)" },
		{ value = "haiku", label = "Haiku (alias)" },
	},
	copilot = {
		{ value = "auto", label = "Auto (Copilot picks)" },
	},
}

providers.MODEL_DISCOVER_MAX = 300

local function model_base(raw: any): string
	if providers.is_base_id(raw) then
		return raw
	end
	local provider = providers.get(raw)
	return if provider then provider.base else providers.DEFAULT_ID
end

-- Validates a model token for a provider id/base. Returns "" for the
-- provider default, unknown/default providers, flag-less bases, and any
-- token outside the safe charset (no spaces or shell metacharacters).
function providers.normalize_model(provider_raw: any, model_raw: any): string
	local base = model_base(provider_raw)
	if base == providers.DEFAULT_ID or providers.MODEL_FLAGS[base] == nil then
		return ""
	end
	if type(model_raw) ~= "string" then
		return ""
	end
	local model = util.trim(model_raw)
	if model == "" or #model > 128 then
		return ""
	end
	if string.sub(model, 1, 1) == "-" then
		return ""
	end
	if not string.match(model, "^[%w._%-%/:@+]+$") then
		return ""
	end
	return model
end

function providers.model_flag(provider_raw: any): string?
	return providers.MODEL_FLAGS[model_base(provider_raw)]
end

-- True when the picker should be enabled for this base: a flag exists and
-- there is at least one selectable model beyond the provider default.
function providers.has_model_catalog(base_raw: any, discovered: any): boolean
	local base = model_base(base_raw)
	if providers.MODEL_FLAGS[base] == nil then
		return false
	end
	if providers.MODEL_SEEDS[base] ~= nil and #(providers.MODEL_SEEDS[base] or {}) > 0 then
		return true
	end
	return type(discovered) == "table" and #discovered > 0
end

function providers.model_options(base_raw: any, discovered: any): { any }
	local base = model_base(base_raw)
	local out: { any } = { { value = "", label = "Provider default" } }
	local seen: { [string]: boolean } = { [""] = true }
	for _, seed in (providers.MODEL_SEEDS[base] or {}) do
		local id = providers.normalize_model(base, seed.value)
		if id ~= "" and not seen[id] then
			seen[id] = true
			table.insert(out, { value = id, label = tostring(seed.label or id) })
		end
	end
	if type(discovered) == "table" then
		for _, raw_id in discovered do
			local id = providers.normalize_model(base, raw_id)
			if id ~= "" and not seen[id] then
				seen[id] = true
				table.insert(out, { value = id, label = id })
			end
		end
	end
	return out
end

-- The selectable model for a form: the normalized choice if it is among the
-- seed/discovered catalog, else "" (provider default). Stale remembered ids
-- silently degrade to the default instead of rendering a dangling value.
function providers.effective_model(base_raw: any, model_raw: any, discovered: any): string
	local base = model_base(base_raw)
	local model = providers.normalize_model(base, model_raw)
	if model == "" then
		return ""
	end
	for _, seed in (providers.MODEL_SEEDS[base] or {}) do
		if seed.value == model then
			return model
		end
	end
	if type(discovered) == "table" then
		for _, raw_id in discovered do
			if providers.normalize_model(base, raw_id) == model then
				return model
			end
		end
	end
	return ""
end

function providers.model_ids_from_omp_json(decoded: any): { string }
	local out: { string } = {}
	if type(decoded) ~= "table" or type(decoded.models) ~= "table" then
		return out
	end
	local seen: { [string]: boolean } = {}
	for _, entry in decoded.models do
		if type(entry) == "table" and entry.kind == "chat" then
			local id = providers.normalize_model("omp", entry.selector)
			if id ~= "" and not seen[id] then
				seen[id] = true
				table.insert(out, id)
				if #out >= providers.MODEL_DISCOVER_MAX then
					break
				end
			end
		end
	end
	return out
end

function providers.model_ids_from_pi_table(text: any): { string }
	local out: { string } = {}
	if type(text) ~= "string" then
		return out
	end
	local seen: { [string]: boolean } = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		local provider, model = string.match(line, "^%s*(%S+)%s+(%S+)")
		if provider and provider ~= "provider" and model then
			local id = providers.normalize_model("pi", provider .. "/" .. model)
			if id ~= "" and not seen[id] then
				seen[id] = true
				table.insert(out, id)
				if #out >= providers.MODEL_DISCOVER_MAX then
					break
				end
			end
		end
	end
	return out
end

-- Thin process adapter behind the parsers. Only omp/pi publish a list;
-- every failure (missing CLI, timeout, bad output) yields {} so forms fall
-- back to seed/default options.
function providers.discover(base_raw: any, cb: (any) -> ())
	local base = providers.normalize_base(base_raw)
	local argv: { string }? = nil
	if base == "omp" then
		argv = { "omp", "models", "--json" }
	elseif base == "pi" then
		argv = { "pi", "--list-models" }
	end
	if argv == nil then
		cb({})
		return
	end
	local done = false
	local function finish(ids: any)
		if not done then
			done = true
			cb(ids)
		end
	end
	local ok = pcall(function()
		tern.process.run(argv, { timeout_ms = 15000, env = { NO_COLOR = "1" } }, function(result: any)
			if type(result) ~= "table" or result.status ~= 0 then
				finish({})
				return
			end
			if base == "omp" then
				local decoded_ok, decoded = pcall(tern.json.decode, result.stdout or "")
				finish(if decoded_ok then providers.model_ids_from_omp_json(decoded) else {})
			else
				finish(providers.model_ids_from_pi_table(result.stdout))
			end
		end)
	end)
	if not ok then
		finish({})
	end
end

-- Returns the static command for a non-default provider, or nil for the
-- default/unknown id (so callers use the configured agent command fallback).
-- A valid model appends the provider's flag token; flag-less bases ignore it.
function providers.command_for(raw: any, model_raw: any): string?
	local provider = providers.get(raw)
	if not provider or provider.id == providers.DEFAULT_ID then
		return nil
	end
	local command = util.clean_agent_command(provider.command)
	if command == "" or command ~= provider.command then
		return nil
	end
	local model = providers.normalize_model(provider.id, model_raw)
	if model ~= "" then
		local flag = providers.MODEL_FLAGS[provider.base]
		if flag then
			command ..= if string.sub(flag, -1) == "=" then " " .. flag .. model else " " .. flag .. " " .. model
		end
	end
	return command
end

function providers.resolve_command(raw: any, fallback: any, model_raw: any): string?
	local command = providers.command_for(raw, model_raw)
	if command then
		return command
	end
	local cleaned = util.clean_agent_command(fallback)
	return if cleaned ~= "" then cleaned else nil
end

function providers.options(): { any }
	local out: { any } = {}
	for _, provider in providers.LIST do
		table.insert(out, {
			value = provider.id,
			label = provider.label,
			detail = if provider.command ~= "" then provider.command else provider.detail,
		})
	end
	return out
end

function providers.label(raw: any): string
	local provider = providers.get(raw)
	return if provider then provider.label else providers.DEFAULT_ID
end

return providers
