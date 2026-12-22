--!strict
-- Handles: what agents write to each other by. A handle is a slug of the agent's pane title, made unique with
-- `-2`, `-3` …, and never one of the reserved words. Pure: no `tern`.

local Handles = {}

--- Handles no agent gets: a title that makes one becomes `<handle>-agent`.
Handles.RESERVED = { "owner", "all", "me", "everyone" }

-- Letters with a mark, as the plain letter a handle keeps. Anything else outside a-z and 0-9 separates words.
local MARKED: { [string]: string } = {
	a = "áàâäãåāÁÀÂÄÃÅĀ",
	c = "çćčÇĆČ",
	e = "éèêëēęÉÈÊËĒĘ",
	g = "ğĞ",
	i = "ıíìîïīİÍÌÎÏĪ",
	n = "ñńÑŃ",
	o = "óòôöõøōÓÒÔÖÕØŌ",
	s = "şśšŞŚŠ",
	u = "úùûüūÚÙÛÜŪ",
	y = "ýÿÝ",
	z = "żźžŻŹŽ",
}
local FOLD: { [string]: string } = {}
for plain, marked in MARKED do
	for char in string.gmatch(marked, "[\194-\244][\128-\191]*") do
		FOLD[char] = plain
	end
end

--- A handle from a name: lowercase letters, digits and dashes ("Fix the login" → `fix-the-login`), 24 at most.
function Handles.slug(text: string): string
	local out: { string } = {}
	local gap = false
	for char in string.gmatch(text, "[%z\1-\127\194-\244][\128-\191]*") do
		local plain = if #char == 1 then string.lower(char) else FOLD[char]
		if plain and string.find(plain, "^[a-z0-9]$") then
			if gap and #out > 0 then
				table.insert(out, "-")
			end
			gap = false
			table.insert(out, plain)
		elseif not (char >= "\204\128" and char <= "\205\175") then
			-- Combining marks (U+0300–U+036F) vanish; everything else is a gap.
			gap = true
		end
	end
	local slug = string.sub(table.concat(out), 1, 24)
	return (string.gsub(slug, "%-+$", ""))
end

--- A pane title without what is not the agent's name: leading `[profile]` prefixes. Icon glyphs and other
--- symbols need no care here, `slug` drops them.
function Handles.clean(title: string): string
	local text = title
	while true do
		local rest = string.match(text, "^%s*%b[]%s*(.*)$")
		if rest == nil then
			break
		end
		text = rest
	end
	return text
end

--- The base of an agent's handle: its title, else the program it runs, else `agent`.
function Handles.base(title: string?, program: string?): string
	local base = Handles.slug(Handles.clean(title or ""))
	if base == "" then
		base = Handles.slug(program or "")
	end
	return if base == "" then "agent" else base
end

--- The first of base, base-2, base-3 … nobody has; a reserved one becomes `<base>-agent`.
function Handles.free(base: string, taken: { [string]: any }): string
	local name = if table.find(Handles.RESERVED, base) then base .. "-agent" else base
	if taken[name] == nil then
		return name
	end
	local n = 2
	while taken[`{name}-{n}`] ~= nil do
		n += 1
	end
	return `{name}-{n}`
end

return Handles
