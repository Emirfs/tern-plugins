--!strict
-- Reads Tern's generated type file (`tern plugin types`) as a flat list of API entries, and finds which of them
-- a plugin's sources use. `scripts/upkeep.luau` compares the entries the plugins use with the ones recorded for
-- the Tern version they were last checked against, so a Tern update says which plugin to look at and why.
local Api = {}

export type Index = {
	--- "AgentsCx.try_ask" -> its declaration on one line; "tern.process.run" -> its type.
	entries: { [string]: string },
	--- Declared with `declare extern type`: their members are methods and fields of a `cx`.
	externs: { [string]: boolean },
}

local function squeeze(parts: { string }): string
	local text = string.gsub(table.concat(parts, " "), "%s+", " ")
	return (string.gsub(text, "[,%s]+$", ""))
end

--- The name a top-level line declares, and whether it is an extern type.
local function declared(body: string): (string?, boolean)
	local extern = string.match(body, "^declare extern type ([%w_]+)") or string.match(body, "^declare class ([%w_]+)")
	if extern then
		return extern, true
	end
	return string.match(body, "^export type ([%w_]+)")
		or string.match(body, "^type ([%w_]+)")
		or string.match(body, "^declare function ([%w_]+)")
		or string.match(body, "^declare ([%w_]+)%s*:"),
		false
end

--- The member a line inside a declaration starts, and whether it is a function.
local function member(body: string): (string?, boolean)
	local fn = string.match(body, "^function ([%w_]+)%s*[%(<]")
	if fn then
		return fn, true
	end
	return string.match(body, "^([%a_][%w_]*)%s*:") or string.match(body, '^%["([^"]+)"%]%s*:'), false
end

function Api.index(source: string): Index
	local entries: { [string]: string } = {}
	local externs: { [string]: boolean } = {}
	-- Names of the tables the current line sits in, with the indent each was opened at.
	local stack: { { name: string, indent: number } } = {}
	local current: { path: string, indent: number, fn: boolean, parts: { string } }? = nil

	local function flush()
		if current then
			entries[current.path] = squeeze(current.parts)
			current = nil
		end
	end

	for raw in string.gmatch(source, "[^\n]*") do
		local line = string.gsub(raw, "%s+$", "")
		local tabs = #(string.match(line, "^\t*") :: string)
		local body = string.sub(line, tabs + 1)
		if body == "" or string.sub(body, 1, 2) == "--" then
			continue
		end
		local closes = string.match(body, "^[%}%)]") ~= nil or body == "end"
		if tabs == 0 and not closes then
			flush()
			table.clear(stack)
			local name, extern = declared(body)
			if name then
				externs[name] = extern or nil
				-- A declaration's own entry is what stands before its first member (a union's lines, say); what it
				-- holds are entries of their own.
				current = { path = name, indent = 0, fn = false, parts = { body } }
				table.insert(stack, { name = name, indent = 0 })
			end
		elseif closes then
			if current and current.fn and tabs == current.indent then
				table.insert(current.parts, body) -- the end of a signature that spans lines: `}): number`
			else
				flush()
				while #stack > 0 and stack[#stack].indent >= tabs and tabs > 0 do
					table.remove(stack)
				end
			end
		else
			local name, fn = member(body)
			-- A line continues the entry above it when that entry is a signature spanning lines, or when it is no
			-- member at all (`& (…)` overloads, a wrapped union).
			local continues = current ~= nil and (name == nil or (current.fn and tabs > current.indent))
			if continues and current then
				table.insert(current.parts, body)
			elseif name and #stack > 0 then
				flush()
				while #stack > 1 and stack[#stack].indent >= tabs do
					table.remove(stack)
				end
				local names: { string } = {}
				for _, open in stack do
					table.insert(names, open.name)
				end
				table.insert(names, name)
				current = { path = table.concat(names, "."), indent = tabs, fn = fn, parts = { body } }
				if not fn and string.match(body, "{$") then
					table.insert(stack, { name = name, indent = tabs }) -- a table of members: `process: {`
				end
			end
		end
	end
	flush()
	return { entries = entries, externs = externs }
end

--- What a Luau source reaches of the API: `tern.…` chains, `:method(` calls and `.field` reads, by name.
function Api.uses(source: string): { chains: { [string]: boolean }, methods: { [string]: boolean }, fields: { [string]: boolean } }
	local code = string.gsub(source, "%-%-[^\n]*", "")
	local chains: { [string]: boolean } = {}
	local methods: { [string]: boolean } = {}
	local fields: { [string]: boolean } = {}
	local function reach(chain: string)
		local path = string.gsub(chain, "%.+$", "")
		while path ~= "tern" do
			chains[path] = true
			path = string.match(path, "^(.*)%.[^%.]*$") :: string
		end
	end
	for chain in string.gmatch(code, "%f[%w_]tern%.[%a_][%w_%.]*") do
		reach(chain)
	end
	-- `local ui = tern.ui` and then `ui.col(…)`: the usual way a plugin names a table of the API.
	for alias, target in string.gmatch(code, "local%s+([%a_][%w_]*)%s*=%s*(tern%.[%a_][%w_%.]*)%s*\n") do
		for name in string.gmatch(code, "%f[%w_]" .. alias .. "%.([%a_][%w_]*)") do
			reach(`{target}.{name}`)
		end
	end
	for name in string.gmatch(code, ":([%a_][%w_]*)%s*[%({\"]") do
		methods[name] = true
	end
	for name in string.gmatch(code, "%.([%a_][%w_]*)") do
		fields[name] = true
	end
	return { chains = chains, methods = methods, fields = fields }
end

--- The entries of `index` the given sources depend on: every `tern.…` path they name (through a member that
--- only names its type, as `tern.ui: Ui` would, into that type), and every member of an extern type (a `cx`, a
--- handle) whose name they call or read. Matching is by name, so it errs on the side of listing an entry of a
--- type the plugin never holds.
function Api.surface(index: Index, sources: { string }): { [string]: string }
	local chains: { [string]: boolean } = {}
	local methods: { [string]: boolean } = {}
	local fields: { [string]: boolean } = {}
	for _, source in sources do
		local uses = Api.uses(source)
		for name in uses.chains do
			chains[name] = true
		end
		for name in uses.methods do
			methods[name] = true
		end
		for name in uses.fields do
			fields[name] = true
		end
	end
	local surface: { [string]: string } = {}
	for chain in chains do
		-- `tern.ui.col` where the file says `ui: Ui` and declares `Ui.col`.
		local parent, last = string.match(chain, "^(.*)%.([%w_]+)$")
		local named = parent and index.entries[parent] and string.match(index.entries[parent], "^[%w_]+%s*:%s*([%u][%w_]*)%??$")
		if named and last and index.entries[`{named}.{last}`] then
			surface[`{named}.{last}`] = index.entries[`{named}.{last}`]
		end
	end
	for path, text in index.entries do
		if chains[path] then
			surface[path] = text
		else
			local owner, name = string.match(path, "^([%w_]+)%.([%w_]+)$")
			if owner and name and index.externs[owner] then
				local method = string.match(text, "^function ") ~= nil
				if (method and methods[name]) or (not method and fields[name]) then
					surface[path] = text
				end
			end
		end
	end
	return surface
end

export type Change = { path: string, was: string?, now: string? }

--- Entries of `before` that are gone or read differently in `after`, sorted by path.
function Api.changes(before: { [string]: string }, after: { [string]: string }): { Change }
	local changes: { Change } = {}
	for path, was in before do
		local now = after[path]
		if now ~= was then
			table.insert(changes, { path = path, was = was, now = now })
		end
	end
	table.sort(changes, function(a, b)
		return a.path < b.path
	end)
	return changes
end

--- One entry per line, `path = declaration`, sorted: the form kept in git.
function Api.write(surface: { [string]: string }): string
	local paths: { string } = {}
	for path in surface do
		table.insert(paths, path)
	end
	table.sort(paths)
	local lines: { string } = {}
	for _, path in paths do
		table.insert(lines, `{path} = {surface[path]}`)
	end
	return table.concat(lines, "\n") .. "\n"
end

function Api.read(text: string): { [string]: string }
	local surface: { [string]: string } = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		local path, declaration = string.match(line, "^(%S+) = (.*)$")
		if path and declaration then
			surface[path] = declaration
		end
	end
	return surface
end

return Api
