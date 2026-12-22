--!strict
-- Window half: the palette commands that open the Memory panel (or focus it if already open).
local KIND = "hafiza.panel"

-- Focuses the open panel or opens one beside the focused pane; `search` puts it in its query line.
local function open(cx: WindowCx, search: boolean)
	for _, pane in cx.session:panes() do
		if pane.block == KIND and not pane.parked then
			cx.layout:focus(pane.pane)
			if search then
				cx.hosts:send(nil, { op = "search", pane = pane.pane })
			end
			return
		end
	end
	if cx:new_block(KIND, if search then { "search" } else nil, "beside") == nil then
		cx:toast("error", "Could not open the Memory panel", "The plugin's host half is not loaded; check `tern plugin list`.")
	end
end

tern.command({
	id = "open",
	title = "Memory: suggestions and today",
	run = function(cx: WindowCx)
		open(cx, false)
	end,
})

tern.command({
	id = "search",
	title = "Memory: search",
	run = function(cx: WindowCx)
		open(cx, true)
	end,
})
