--!strict
-- A form a block drives from its `key` handler: fields of text (one line or several) and of choices, one of
-- them with the keys. Tab and Shift+Tab move between the fields that show, the arrows change a choice, Enter
-- goes on (and sends from the last field), Ctrl+Enter sends from anywhere, Escape leaves. No `tern` here.

local Edit = require("./edit")

local Form = {}

export type Option = { id: string, label: string, about: string? }
export type Field = {
	id: string,
	label: string,
	kind: "line" | "area" | "choice",
	hint: string?,
	placeholder: string?,
	required: boolean?,
	-- A machine value (a command, a path, a spec): drawn in the mono face.
	mono: boolean?,
	edit: Edit.Edit?,
	value: string?,
	options: { Option }?,
	-- It shows only while the choice field `field` holds `is`.
	only: { field: string, is: string }?,
}
export type Form = {
	kind: string,
	title: string,
	submit: string,
	fields: { Field },
	-- The field that has the keys, by id.
	focus: string,
	-- What is wrong, under the field it is wrong in.
	error: { field: string, text: string }?,
	-- What the form is about: a bot, one of its routines.
	handle: string?,
	target: string?,
}

function Form.line(id: string, label: string, text: string?, more: { [string]: any }?): Field
	local field: any = { id = id, label = label, kind = "line", edit = Edit.new(text, false) }
	if more then
		for key, value in more do
			field[key] = value
		end
	end
	return field
end

function Form.area(id: string, label: string, text: string?, more: { [string]: any }?): Field
	local field: any = { id = id, label = label, kind = "area", edit = Edit.new(text, true) }
	if more then
		for key, value in more do
			field[key] = value
		end
	end
	return field
end

function Form.choice(id: string, label: string, value: string, options: { Option }, more: { [string]: any }?): Field
	local field: any = { id = id, label = label, kind = "choice", value = value, options = options }
	if more then
		for key, extra in more do
			field[key] = extra
		end
	end
	return field
end

function Form.field(form: Form, id: string): Field?
	for _, field in form.fields do
		if field.id == id then
			return field
		end
	end
	return nil
end

--- What a field holds: its text, or its choice. "" for a field the form does not have.
function Form.value(form: Form, id: string): string
	local field = Form.field(form, id)
	if not field then
		return ""
	end
	local edit = field.edit
	return if edit then edit.text else (field.value or "")
end

function Form.set(form: Form, id: string, value: string)
	local field = Form.field(form, id)
	if not field then
		return
	end
	local edit = field.edit
	if edit then
		Edit.set(edit, value)
	else
		field.value = value
	end
end

--- Whether a field shows now.
function Form.shows(form: Form, field: Field): boolean
	local only = field.only
	return only == nil or Form.value(form, only.field) == only.is
end

--- The fields that show, in order.
function Form.shown(form: Form): { Field }
	local out: { Field } = {}
	for _, field in form.fields do
		if Form.shows(form, field) then
			table.insert(out, field)
		end
	end
	return out
end

-- Moves the keys `step` fields on among the ones that show, around the ends.
local function move(form: Form, step: number)
	local shown = Form.shown(form)
	local at = 1
	for i, field in shown do
		if field.id == form.focus then
			at = i
		end
	end
	local to = shown[(at - 1 + step) % #shown + 1]
	form.focus = to.id
end

--- Gives the keys to a field (a click on it).
function Form.focus_on(form: Form, id: string)
	local field = Form.field(form, id)
	if field and Form.shows(form, field) then
		form.focus = id
	end
end

--- Picks a choice (a click on it).
function Form.pick(form: Form, id: string, value: string)
	local field = Form.field(form, id)
	if field and field.kind == "choice" then
		field.value = value
		form.focus = id
		form.error = nil
		-- The field that had the keys may not show any more.
		local focused = Form.field(form, form.focus)
		if not focused or not Form.shows(form, focused) then
			form.focus = id
		end
	end
end

--- Applies a key. "submit" and "cancel" say the form is done; true says the key changed something, false
--- that it is no key of the form's.
function Form.key(
	form: Form,
	key: { name: string, text: string?, ctrl: boolean, alt: boolean, shift: boolean, meta: boolean }
): boolean | "submit" | "cancel"
	local focused = Form.field(form, form.focus)
	local field: Field = if focused and Form.shows(form, focused) then focused else Form.shown(form)[1]
	form.focus = field.id
	local name = key.name
	if name == "escape" then
		return "cancel"
	elseif name == "enter" and (key.ctrl or key.meta) then
		return "submit"
	elseif name == "tab" then
		move(form, if key.shift then -1 else 1)
		return true
	elseif key.ctrl or key.alt or key.meta then
		if name == "backspace" and field.edit then
			form.error = nil
			return Edit.key(field.edit, name, nil, false, true)
		end
		return false
	end
	if field.kind == "choice" then
		local options: { Option } = field.options or {}
		local at = 1
		for i, option in options do
			if option.id == field.value then
				at = i
			end
		end
		if name == "left" or name == "right" or name == "space" then
			local step = if name == "left" then -1 else 1
			field.value = options[(at - 1 + step) % #options + 1].id
			form.error = nil
			return true
		elseif name == "enter" or name == "down" then
			move(form, 1)
			return true
		elseif name == "up" then
			move(form, -1)
			return true
		end
		return false
	end
	local edit = field.edit :: Edit.Edit
	if name == "enter" then
		if field.kind == "area" then
			form.error = nil
			return Edit.key(edit, name, nil, true)
		end
		local shown = Form.shown(form)
		if shown[#shown].id == field.id then
			return "submit"
		end
		move(form, 1)
		return true
	elseif field.kind == "line" and (name == "up" or name == "down") then
		move(form, if name == "up" then -1 else 1)
		return true
	end
	if Edit.key(edit, name, key.text) then
		form.error = nil
		return true
	end
	return false
end

return Form
