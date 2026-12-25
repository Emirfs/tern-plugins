--!strict
-- "Hand to agent", the parts that need no `tern`: the link the pane asks the window half with, the folder
-- remembered for each card and each Jira project (the plugin's `folders` setting: card or project -> the last
-- folder an agent got), and the places the picker offers.
local Hand = {}

-- What backend.py's `places` and `github` answer: the project folders on this computer (`repo` is "owner/name",
-- "" when the folder is no clone of a GitHub project), and the account's GitHub projects.
export type Folder = { path: string, name: string, repo: string }
export type Places = { roots: { string }, folders: { Folder } }
export type Repo = { name: string, about: string, private: boolean }
-- A row of the picker: a folder to work in, a GitHub project to clone first, why GitHub's are not listed, or,
-- with none of these, the way to type another place.
export type Row = {
	label: string,
	detail: string?,
	group: string?,
	icon: string,
	current: boolean?,
	folder: string?,
	repo: string?,
	why: string?,
}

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

-- One spelling for a folder however it was typed: Windows takes either slash and any case.
local function same(folder: string): string
	local path = string.gsub(folder, "\\", "/")
	path = string.gsub(path, "(.)/+$", "%1")
	return if string.find(path, "^%a:") then string.lower(path) else path
end

-- The folder the last agent on this card got, else the last one on a card of its project.
function Hand.last(stored: any, key: string): string?
	local folders = known(stored)
	return folders[key] or folders[Hand.project(key)]
end

-- The remembered folders to offer for a card: its own, its project's, then the others, each once.
function Hand.folders(stored: any, key: string): { string }
	local folders = known(stored)
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(folder: string?)
		if folder and not seen[same(folder)] then
			seen[same(folder)] = true
			table.insert(out, folder)
		end
	end
	add(folders[key])
	add(folders[Hand.project(key)])
	local rest: { string } = {}
	for _, folder in folders do
		table.insert(rest, folder)
	end
	table.sort(rest)
	for _, folder in rest do
		add(folder)
	end
	return out
end

-- The setting after an agent got `folder` for a card.
function Hand.remember(stored: any, key: string, folder: string): { [string]: string }
	local folders = known(stored)
	folders[key] = folder
	folders[Hand.project(key)] = folder
	return folders
end

-- What was typed as a place: a folder, or a GitHub project as "owner/name" or by its address.
function Hand.typed(text: string): (string?, string?)
	local clean = Hand.clean(text)
	if clean == "" then
		return nil, nil
	end
	local rest = string.gsub(string.gsub(clean, "^https?://", ""), "^www%.", "")
	local path = string.match(rest, "^github%.com/(.+)$") or string.match(clean, "^git@github%.com:(.+)$")
	local repo = if path then string.match(path, "^%w[%w%-]*/[%w%.%-_]+") else string.match(clean, "^%w[%w%-]*/[%w%.%-_]+$")
	if repo then
		return nil, (string.gsub(repo, "%.git$", ""))
	end
	return clean, nil
end

-- The folder on this computer that is a clone of the GitHub project.
function Hand.here(places: Places, repo: string): string?
	for _, folder in places.folders do
		if string.lower(folder.repo) == string.lower(repo) then
			return folder.path
		end
	end
	return nil
end

-- Where to clone a GitHub project: beside most of its owner's other clones, else under the first root.
function Hand.clone_to(places: Places, repo: string): string
	local owner = string.match(repo, "^[^/]+") or repo
	local name = string.match(repo, "/(.+)$") or repo
	local count: { [string]: number } = {}
	local beside: string? = nil
	for _, folder in places.folders do
		local parent = string.match(folder.path, "^(.+)/[^/]+$")
		if parent and string.lower(string.match(folder.repo, "^[^/]+") or "") == string.lower(owner) then
			count[parent] = (count[parent] or 0) + 1
			if beside == nil or count[parent] > count[beside] then
				beside = parent
			end
		end
	end
	if beside then
		return `{beside}/{name}`
	end
	return if places.roots[1] then `{places.roots[1]}/{owner}/{name}` else `~/{name}`
end

-- The picker's rows for a card: the folders agents got before, the other project folders on this computer, the
-- GitHub projects that are not on it yet (or `why` they could not be read), and a way to type any other place.
function Hand.rows(stored: any, key: string, places: Places, repos: { Repo }, why: string?): { Row }
	local rows: { Row } = {}
	local found: { [string]: Folder } = {}
	for _, folder in places.folders do
		found[same(folder.path)] = folder
	end
	local listed: { [string]: boolean } = {}
	local last = Hand.last(stored, key)
	local function add(path: string, group: string)
		if listed[same(path)] then
			return
		end
		listed[same(path)] = true
		local folder = found[same(path)]
		local repo = if folder and folder.repo ~= "" then folder.repo else nil
		table.insert(rows, {
			label = if folder then folder.name else path,
			detail = if repo then `{repo} · {path}` elseif folder then path else nil,
			group = group,
			icon = if repo then "branch" else "folder",
			current = if path == last then true else nil,
			folder = path,
		})
	end
	for _, path in Hand.folders(stored, key) do
		add(path, "Used before")
	end
	for _, folder in places.folders do
		add(folder.path, "On this computer")
	end
	for _, repo in repos do
		if not Hand.here(places, repo.name) then
			table.insert(rows, {
				label = repo.name,
				detail = (if repo.private then "private" else "public") .. (if repo.about ~= "" then " · " .. repo.about else ""),
				group = "On GitHub, cloned first",
				icon = "download",
				repo = repo.name,
			})
		end
	end
	if why then
		table.insert(rows, { label = "GitHub projects could not be read", detail = why, group = "On GitHub, cloned first", icon = "warn", why = why })
	end
	table.insert(rows, { label = "Another folder or GitHub project…", group = "Somewhere else", icon = "folder-open" })
	return rows
end

return Hand
