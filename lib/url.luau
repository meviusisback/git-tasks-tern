-- Percent-encoding for the small custom links the host half opens and the
-- window half claims (`tern-git-tasks://open?path=...`).

local url = {}

local function hex(n: number): string
	return string.format("%%%02X", n)
end

function url.encode(s: string): string
	return (string.gsub(s, "([^A-Za-z0-9_%-%./~])", function(ch: string): string
		return hex(string.byte(ch) :: number)
	end))
end

function url.decode(s: string): string
	return (string.gsub(s, "%%(%x%x)", function(h: string): string
		return string.char(tonumber(h, 16) :: number)
	end))
end

function url.parse_query(q: string?): { [string]: string }
	local out: { [string]: string } = {}
	if not q or q == "" then
		return out
	end
	for part in string.gmatch(q, "([^&]+)") do
		local k, v = string.match(part, "^([^=]*)=(.*)$")
		if k then
			out[url.decode(k)] = url.decode(v)
		else
			out[url.decode(part)] = ""
		end
	end
	return out
end

return url
