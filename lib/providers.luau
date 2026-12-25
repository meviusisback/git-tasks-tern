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

providers.MODES = {
	{ value = "sandboxed", label = "Sandboxed" },
	{ value = "plain", label = "Not sandboxed" },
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

-- Returns the static command for a non-default provider, or nil for the
-- default/unknown id (so callers use the configured agent command fallback).
function providers.command_for(raw: any): string?
	local provider = providers.get(raw)
	if not provider or provider.id == providers.DEFAULT_ID then
		return nil
	end
	local command = util.clean_agent_command(provider.command)
	if command == "" or command ~= provider.command then
		return nil
	end
	return command
end

function providers.resolve_command(raw: any, fallback: any): string?
	local command = providers.command_for(raw)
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

function providers.provider_options(): { any }
	local out: { any } = {}
	for _, base in providers.BASES do
		local option: any = { value = base.id, label = base.label }
		if base.detail ~= nil then
			option.detail = base.detail
		end
		table.insert(out, option)
	end
	return out
end

function providers.mode_options(): { any }
	local out: { any } = {}
	for _, mode in providers.MODES do
		table.insert(out, { value = mode.value, label = mode.label })
	end
	return out
end

function providers.label(raw: any): string
	local provider = providers.get(raw)
	return if provider then provider.label else providers.DEFAULT_ID
end

return providers
