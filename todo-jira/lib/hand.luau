--!strict
-- "Hand to agent", the parts that need no `tern`: the link the pane asks the window half with, and the folder
-- remembered for each Jira project (the plugin's `folders` setting: project -> the last folder an agent got).
local Hand = {}

local LINK = "tern-todo-jira:hand/"

function Hand.link(key: string): string
	return LINK .. key
end

-- The card a link asks to hand over; nil for every other link.
function Hand.parse(url: string): string?
	return (string.match(url, "^tern%-todo%-jira:hand/(%u[%u%d_]*%-[1-9]%d*)$"))
end

function Hand.project(key: string): string
	return (string.match(key, "^(.+)%-%d+$")) or key
end

-- A typed or pasted folder: no surrounding spaces or quotes.
function Hand.clean(text: string): string
	local trimmed = string.match(text, "^%s*(.-)%s*$") or ""
	return (string.match(trimmed, '^"(.*)"$')) or trimmed
end

local function known(stored: any): { [string]: string }
	local out: { [string]: string } = {}
	if type(stored) == "table" then
		for project, folder in stored do
			if type(project) == "string" and type(folder) == "string" and folder ~= "" then
				out[project] = folder
			end
		end
	end
	return out
end

-- The folder the last agent on a card of this project got.
function Hand.last(stored: any, key: string): string?
	return known(stored)[Hand.project(key)]
end

-- The folders to offer for a card: its project's last one first, then those of the other projects, each once.
function Hand.folders(stored: any, key: string): { string }
	local folders = known(stored)
	local own = folders[Hand.project(key)]
	local rest: { string } = {}
	local seen: { [string]: boolean } = {}
	if own then
		seen[own] = true
	end
	for _, folder in folders do
		if not seen[folder] then
			seen[folder] = true
			table.insert(rest, folder)
		end
	end
	table.sort(rest)
	if own then
		table.insert(rest, 1, own)
	end
	return rest
end

-- The setting after an agent got `folder` for a card of `key`'s project.
function Hand.remember(stored: any, key: string, folder: string): { [string]: string }
	local folders = known(stored)
	folders[Hand.project(key)] = folder
	return folders
end

return Hand
