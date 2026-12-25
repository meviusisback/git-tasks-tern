-- Agent provider catalog for worktree tabs. Commands are static and validated:
-- user input only selects an id, never raw shell text. Sandboxed entries use
-- the installed wrapper or the provider's native sandbox/restricted mode.

local util = require("./util")

local providers = {}

providers.DEFAULT_ID = "default"

providers.LIST = {
	{
		id = "default",
		label = "Default (configured agent)",
		group = "Default",
		command = "",
		detail = "Uses Settings agent command or Tern's default agent",
	},
	{
		id = "codex-sandboxed",
		label = "Codex (sandboxed)",
		group = "Sandboxed",
		command = "codex --sandbox workspace-write",
	},
	{
		id = "claude-restricted",
		label = "Claude (sandboxed / restricted)",
		group = "Sandboxed / restricted",
		command = "claude --restricted",
	},
	{
		id = "omp-sandboxed",
		label = "OMP (sandboxed)",
		group = "Sandboxed",
		command = "omp-sandboxed",
	},
	{
		id = "pi-sandboxed",
		label = "Pi (sandboxed)",
		group = "Sandboxed",
		command = "pi-sandboxed",
	},
	{
		id = "agy-sandboxed",
		label = "agy (sandboxed)",
		group = "Sandboxed",
		command = "agy-sandboxed",
	},
	{
		id = "opencode-sandboxed",
		label = "OpenCode (sandboxed)",
		group = "Sandboxed",
		command = "opencode-sandboxed",
	},
	{
		id = "hermes-sandboxed",
		label = "Hermes (sandboxed)",
		group = "Sandboxed",
		command = "hermes-sandboxed",
	},
	{
		id = "codex",
		label = "Codex",
		group = "Not sandboxed",
		command = "codex",
	},
	{
		id = "claude",
		label = "Claude",
		group = "Not sandboxed",
		command = "claude",
	},
	{
		id = "omp",
		label = "OMP",
		group = "Not sandboxed",
		command = "omp",
	},
	{
		id = "pi",
		label = "Pi",
		group = "Not sandboxed",
		command = "pi",
	},
	{
		id = "agy",
		label = "agy",
		group = "Not sandboxed",
		command = "agy",
	},
	{
		id = "opencode",
		label = "OpenCode",
		group = "Not sandboxed",
		command = "opencode",
	},
	{
		id = "hermes",
		label = "Hermes",
		group = "Not sandboxed",
		command = "hermes",
	},
	{
		id = "copilot",
		label = "Copilot",
		group = "Not sandboxed",
		command = "copilot",
	},
}

local BY_ID: { [string]: any } = {}
for _, provider in providers.LIST do
	BY_ID[provider.id] = provider
end

function providers.is_id(raw: any): boolean
	return type(raw) == "string" and BY_ID[raw] ~= nil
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

function providers.label(raw: any): string
	local provider = providers.get(raw)
	return if provider then provider.label else providers.DEFAULT_ID
end

return providers
