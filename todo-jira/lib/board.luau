--!strict
-- The Jira board's parts that need no `tern`: which column an issue is in, what a filter keeps, where the
-- selection goes on an arrow key, and the words and marks a card shows.
local Board = {}

export type Comment = { id: string, author: string, mine: boolean, created: string, edited: boolean, text: string, url: string }
export type Issue = {
	key: string,
	id: string,
	title: string,
	lane: string,
	-- The status: its id, its name, and Jira's category of it (new | indeterminate | done).
	status: string,
	status_name: string,
	category: string,
	-- Dates are "YYYY-MM-DD" (`due`, `resolved`) or "YYYY-MM-DD HH:MM"; "" when Jira has none.
	due: string,
	updated: string,
	created: string,
	resolved: string,
	url: string,
	description: string,
	comments: { Comment },
	-- The card note in the vault (`jira/<KEY>.md`): its filled sections and its path.
	memory: string?,
	note: string?,
	type: string,
	subtask: boolean,
	priority: string,
	labels: { string },
	project: string,
	project_name: string,
	parent: { key: string, title: string }?,
	reporter: string,
	assignee: string,
}
export type Column = { name: string, statuses: { string } }
export type Sprint = { id: number, name: string, start: string, ["end"]: string }
export type View = {
	projects: { { key: string, name: string } },
	project: string,
	-- The site has Jira Software; `board` is the project's board there, nil when it has none.
	agile: boolean,
	boards: { { id: number, name: string, type: string } },
	board: { id: number, name: string, type: string }?,
	sprints: { Sprint },
	columns: { Column },
	-- The issues on the board, in its order, and those in its backlog.
	keys: { string },
	backlog: { string },
}
export type Data = { site: string, me: string, issues: { Issue }, board: View }
export type Placed = { column: Column, issues: { Issue } }

local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

function Board.index(issues: { Issue }): { [string]: Issue }
	local by: { [string]: Issue } = {}
	for _, issue in issues do
		by[issue.key] = issue
	end
	return by
end

--- Whether a filter keeps the issue: every word of it is in the key, the summary, a label, the type or the
--- status, whatever the case.
function Board.matches(issue: Issue, query: string): boolean
	local hay = string.lower(table.concat({ issue.key, issue.title, issue.type, issue.status_name, table.concat(issue.labels, " ") }, " "))
	for word in string.gmatch(string.lower(query), "%S+") do
		if not string.find(hay, word, 1, true) then
			return false
		end
	end
	return true
end

--- The board's columns in its order, each with the issues it holds. An issue whose status no column holds is
--- left out, as Jira leaves it off the board. `moved` (key -> column name) puts an issue where it is going
--- while its move is on the way.
function Board.place(view: View, by: { [string]: Issue }, moved: { [string]: string }, query: string): { Placed }
	local placed: { Placed } = {}
	for i, column in view.columns do
		placed[i] = { column = column, issues = {} }
	end
	for _, key in view.keys do
		local issue = by[key]
		if issue and Board.matches(issue, query) then
			for _, into in placed do
				-- "" is a move whose column is not known: the card waits where it is.
				local target = moved[key]
				local here = if target and target ~= "" then into.column.name == target else table.find(into.column.statuses, issue.status) ~= nil
				if here then
					table.insert(into.issues, issue)
					break
				end
			end
		end
	end
	return placed
end

function Board.backlog(view: View, by: { [string]: Issue }, query: string): { Issue }
	local out: { Issue } = {}
	for _, key in view.backlog do
		local issue = by[key]
		if issue and Board.matches(issue, query) then
			table.insert(out, issue)
		end
	end
	return out
end

--- Where a card is: its column's index and its row in it.
function Board.find(placed: { Placed }, key: string?): (number?, number?)
	for c, into in placed do
		for r, issue in into.issues do
			if issue.key == key then
				return c, r
			end
		end
	end
	return nil, nil
end

--- The card `dx` columns and `dy` rows from the selected one: a sideways step skips empty columns and keeps the
--- row when the column is long enough. Nothing selected: the first card. Nowhere to go: the same card.
function Board.step(placed: { Placed }, selected: string?, dx: number, dy: number): string?
	local c, r = Board.find(placed, selected)
	if not c or not r then
		for _, into in placed do
			if into.issues[1] then
				return into.issues[1].key
			end
		end
		return nil
	end
	if dy ~= 0 then
		return placed[c].issues[math.clamp(r + dy, 1, #placed[c].issues)].key
	end
	local at = c + dx
	while placed[at] do
		local issues = placed[at].issues
		if #issues > 0 then
			return issues[math.min(r, #issues)].key
		end
		at += dx
	end
	return selected
end

--- The column next to the one the issue is in (`dir` -1 or 1), for a move by key; nil at the board's edge.
function Board.beside(placed: { Placed }, key: string, dir: number): Column?
	local c = Board.find(placed, key)
	local into = if c then placed[c + dir] else nil
	return if into then into.column else nil
end

--- What a drop names: the column a card was dropped on (its index among the columns) and the card's key.
--- A column's node is keyed `c<index>` and a card by its issue key, somewhere under it.
function Board.dropped(target: string, item: string): (number?, string?)
	local column = tonumber(string.match(target, "%.c(%d+)$") or string.match(target, "%.c(%d+)%."))
	local key = string.match(item, "([^%.]+)$")
	return column, key
end

--- An issue type's icon and tone, as Jira colours them.
function Board.type_mark(kind: string, subtask: boolean): (string, string)
	local name = string.lower(kind)
	if subtask then
		return "corner-down-right", "info"
	elseif string.find(name, "bug", 1, true) then
		return "bug", "error"
	elseif string.find(name, "epic", 1, true) then
		return "bolt", "pending"
	elseif string.find(name, "story", 1, true) or string.find(name, "hikaye", 1, true) then
		return "note", "success"
	end
	return "check", "info"
end

--- A priority's icon and tone; nil for none and for the middle one, which a card does not mark.
function Board.priority_mark(priority: string): (string?, string?)
	local name = string.lower(priority)
	if name == "highest" or name == "blocker" or name == "critical" then
		return "arrow-up", "error"
	elseif name == "high" or name == "major" then
		return "arrow-up", "warning"
	elseif name == "low" or name == "minor" then
		return "arrow-down", "info"
	elseif name == "lowest" or name == "trivial" then
		return "arrow-down", "muted"
	end
	return nil, nil
end

-- Days since a fixed day for a civil date, so two dates subtract.
local function day_number(year: number, month: number, day: number): number
	local y = if month <= 2 then year - 1 else year
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (month + (if month > 2 then -3 else 9)) + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe
end

local function parse(date: string): (number?, number?, number?)
	local y, m, d = string.match(date, "^(%d%d%d%d)%-(%d%d)%-(%d%d)")
	return tonumber(y), tonumber(m), tonumber(d)
end

--- Whole days from `from` to `to` ("YYYY-MM-DD…"); nil when either is no date.
function Board.days(from: string, to: string): number?
	local y1, m1, d1 = parse(from)
	local y2, m2, d2 = parse(to)
	if not (y1 and m1 and d1 and y2 and m2 and d2) then
		return nil
	end
	return day_number(y2, m2, d2) - day_number(y1, m1, d1)
end

--- "2026-12-24" as "24 Dec" (with the year when it is not `today`'s); the text itself when it is no date.
function Board.short_date(date: string, today: string?): string
	local y, m, d = parse(date)
	if not (y and m and d) or not MONTHS[m] then
		return date
	end
	local this = if today then parse(today) else nil
	return if this and this ~= y then `{d} {MONTHS[m]} {y}` else `{d} {MONTHS[m]}`
end

--- A due date as a card shows it and how urgent it is: past due is an error, due within two days a warning.
--- A finished issue's date is only a fact.
function Board.due(issue: Issue, today: string): (string?, string?)
	if issue.due == "" then
		return nil, nil
	end
	local left = Board.days(today, issue.due)
	local text = Board.short_date(issue.due, today)
	if issue.category == "done" or not left then
		return text, "muted"
	elseif left < 0 then
		return text, "error"
	elseif left <= 2 then
		return text, "warning"
	end
	return text, "muted"
end

--- A sprint in one line: its dates and how long it still runs.
function Board.sprint_line(sprint: Sprint, today: string): string
	local parts: { string } = {}
	if sprint.start ~= "" and sprint["end"] ~= "" then
		table.insert(parts, `{Board.short_date(sprint.start, today)} – {Board.short_date(sprint["end"], today)}`)
	end
	local left = if sprint["end"] ~= "" then Board.days(today, sprint["end"]) else nil
	if left then
		table.insert(parts, if left > 1 then `{left} days left` elseif left == 1 then "1 day left" elseif left == 0 then "ends today" else "past its end")
	end
	return table.concat(parts, " · ")
end

return Board
