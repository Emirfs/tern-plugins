--!strict
-- The suggestion inbox as data: what `.tools/inbox.py list` returns, and the rows the pane draws from it.
-- No `tern` access.

local Inbox = {}

export type Proposal = { file: string, target: string, kind: string, source: string, why: string, text: string, when: string }
export type Row = { id: string, when: string, target: string, kind: string, tone: string, text: string }

local KIND_LABEL: { [string]: string } = {
	summary = "summary", decision = "decision", lesson = "lesson", profile = "profile", rule = "rule idea", open = "open task",
}

function Inbox.label(kind: string): string
	return KIND_LABEL[kind] or kind
end

local function str(v: any): string
	return if type(v) == "string" then v else ""
end

--- The proposals of a `list` answer; entries without a file are dropped, missing fields become "".
function Inbox.items(data: any): { Proposal }
	local out: { Proposal } = {}
	if type(data) ~= "table" then
		return out
	end
	for _, it in data do
		if type(it) == "table" and type(it.file) == "string" and it.file ~= "" then
			table.insert(out, {
				file = it.file, target = str(it.target), kind = str(it.kind), source = str(it.source),
				why = str(it.why), text = str(it.text), when = str(it.when),
			})
		end
	end
	return out
end

--- One table row per proposal; rule ideas are toned as a warning (they never reach the rule files on their own).
function Inbox.rows(items: { Proposal }): { Row }
	local rows: { Row } = {}
	for _, it in items do
		table.insert(rows, {
			id = it.file,
			when = it.when,
			target = it.target,
			kind = Inbox.label(it.kind),
			tone = if it.kind == "rule" then "warning" else "accent",
			text = it.text,
		})
	end
	return rows
end

function Inbox.find(items: { Proposal }, file: string?): Proposal?
	for _, it in items do
		if it.file == file then
			return it
		end
	end
	return nil
end

--- `selected` when that proposal is still pending, else the first one.
function Inbox.keep(items: { Proposal }, selected: string?): string?
	if Inbox.find(items, selected) then
		return selected
	end
	return if items[1] then items[1].file else nil
end

--- The note a proposal would change.
function Inbox.target_file(vault: string, item: Proposal): string
	return vault .. "/" .. item.target .. ".md"
end

return Inbox
