--!strict
-- Vault search as the pane sees it: the one `tools/call` sent to the vault's MCP server, its answer line turned
-- into rows, and the query line's editing. No `tern` access; the JSON decoder is passed in.

local Search = {}

export type Row = { path: string, title: string, summary: string }
export type Answer = { rows: { Row }?, err: string? }
export type KeyLike = { name: string, text: string?, ctrl: boolean, alt: boolean, meta: boolean }

local PATH_SEP = " · "
local SUMMARY_SEP = " — "

function Search.trim(text: string): string
	return (string.match(text, "^%s*(.-)%s*$")) or ""
end

--- The JSON-RPC message that asks the server for `query`.
function Search.request(query: string, limit: number): any
	return {
		jsonrpc = "2.0",
		id = 1,
		method = "tools/call",
		params = { name = "memory_search", arguments = { query = query, limit = limit } },
	}
end

--- Rows of the server's text: one `- path · title — summary` line per note. "No notes match." gives none.
function Search.parse(text: string): { Row }
	local rows: { Row } = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		local body = string.match(line, "^%- (.+)$")
		if body ~= nil then
			local path, rest = body, ""
			local at, upto = string.find(body, PATH_SEP, 1, true)
			if at and upto then
				path, rest = string.sub(body, 1, at - 1), string.sub(body, upto + 1)
			end
			local title, summary = rest, ""
			local s_at, s_upto = string.find(rest, SUMMARY_SEP, 1, true)
			if s_at and s_upto then
				title, summary = string.sub(rest, 1, s_at - 1), string.sub(rest, s_upto + 1)
			end
			table.insert(rows, { path = path, title = title, summary = summary })
		end
	end
	return rows
end

local function tail(text: string): string
	local last = ""
	for line in string.gmatch(text, "[^\r\n]+") do
		if string.find(line, "%S") then
			last = line
		end
	end
	return string.sub(last, -200)
end

--- What a finished server process said: rows, or the line to show as an error.
function Search.answer(status: number, stdout: string, stderr: string, decode: (text: string) -> any): Answer
	local line = string.match(stdout, "[^\r\n]+")
	local ok, reply = false, nil
	if line ~= nil then
		ok, reply = pcall(decode, line)
	end
	if not ok or type(reply) ~= "table" then
		local why = tail(stderr)
		return { err = "Vault search did not answer" .. (if why ~= "" then ": " .. why elseif status ~= 0 then `: exit {status}` else ".") }
	end
	if type(reply.error) == "table" then
		return { err = "Vault search failed: " .. tostring(reply.error.message) }
	end
	local result = reply.result
	local content = if type(result) == "table" then result.content else nil
	local first = if type(content) == "table" then content[1] else nil
	local text = if type(first) == "table" and type(first.text) == "string" then first.text else nil
	if text == nil then
		return { err = "Vault search sent an answer without text." }
	end
	if result.isError == true then
		return { err = (string.gsub(text, "^Error: ", "")) }
	end
	return { rows = Search.parse(text) }
end

--- The query after `key`, or nil when the key does not edit it. The caret stays at the end of the line.
function Search.edit(query: string, key: KeyLike): string?
	if key.name == "backspace" then
		if key.ctrl or key.alt or key.meta then
			-- the last word and the blanks after it
			return (string.gsub(query, "%S*%s*$", "", 1))
		end
		local at = utf8.offset(query, -1)
		return if at then string.sub(query, 1, at - 1) else query
	end
	if key.ctrl or key.alt or key.meta then
		return nil
	end
	local text = key.text
	if text == nil or text == "" then
		return nil
	end
	if key.name == "paste" then
		text = Search.trim((string.gsub(text, "%s+", " ")))
	elseif string.find(text, "%c") then
		return nil
	end
	return query .. text
end

--- The path selected after moving `delta` rows from `selected` (the first row when nothing was selected).
function Search.move(rows: { Row }, selected: string?, delta: number): string?
	if #rows == 0 then
		return nil
	end
	local index = 0
	for i, row in rows do
		if row.path == selected then
			index = i
		end
	end
	if index == 0 then
		return rows[1].path
	end
	return rows[math.clamp(index + delta, 1, #rows)].path
end

--- `selected` when it is still among `rows`, else the first row.
function Search.keep(rows: { Row }, selected: string?): string?
	for _, row in rows do
		if row.path == selected then
			return selected
		end
	end
	return if rows[1] then rows[1].path else nil
end

--- The note file of a row.
function Search.file(vault: string, path: string): string
	return vault .. "/" .. path
end

return Search
