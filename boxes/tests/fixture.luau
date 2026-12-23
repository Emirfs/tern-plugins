--!strict
-- Made-up boxes in the helper's `State` shape. `NOW` is the moment the tests look at them.

local fixture = {}

-- 2027-01-15T10:00:00Z
fixture.NOW = 1_800_007_200

local function iso(ago: number): string
	return os.date("!%Y-%m-%dT%H:%M:%S.000Z", fixture.NOW - ago)
end
fixture.iso = iso

--- A box that is online and well, heard 12 s ago.
function fixture.box(id: string, label: string, over: { [string]: any }?): any
	local device: { [string]: any } = {
		id = id,
		label = label,
		aliases = {},
		board = "lg",
		createdAt = iso(86400 * 30),
		online = true,
		lastSeen = iso(12),
		info = {
			firmware = "0.8.2",
			ssid = "workshop",
			rssi = -58,
			ip = "192.0.2.17",
			uptimeMs = 3_600_000,
			bootCount = 14,
			romReset = 1,
			idfReset = 3,
			usbHost = false,
			stm = { alive = true, version = "2.1.0", board = "lg", good_version = "2.0.9", watch = true },
		},
		faults = {},
		home = "C:\\boxes\\" .. label,
		events = {
			{ name = "online", at = iso(3600), text = label .. " is online: Wi-Fi workshop (RSSI -58 dBm), firmware 0.8.2." },
		},
	}
	for k, v in over or {} do
		device[k] = v
	end
	return device
end

function fixture.offline(id: string, label: string, ago: number, over: { [string]: any }?): any
	local device = fixture.box(id, label, { online = false, lastSeen = iso(ago) })
	for k, v in over or {} do
		device[k] = v
	end
	return device
end

function fixture.fault(code: string, title: string, ago: number): any
	return { code = code, name = string.lower(code), title = title, since = iso(ago), count = 3, detail = "no frame for 40 s" }
end

function fixture.state(rev: number, devices: { any }): any
	return {
		rev = rev,
		brokers = {
			{ host = "broker-a.example.net", port = 8883, state = "connected" },
			{ host = "broker-b.example.net", port = 8883, state = "connecting", error = "timed out" },
		},
		signingKey = true,
		releasesDir = "C:\\releases",
		homesDir = "C:\\boxes",
		devices = devices,
	}
end

--- Three boxes: one well, one with a fault, one offline for two hours.
function fixture.fleet(rev: number): any
	return fixture.state(rev, {
		fixture.box("fa-0000aaaa", "Bench"),
		fixture.box("fa-0000bbbb", "Kitchen", { faults = { fixture.fault("F01", "The STM32 is silent", 600) } }),
		fixture.offline("fa-0000cccc", "Roof", 7200),
	})
end

--- What the helper answers about a box's home: two protocol cards, three journal days, documents, files.
function fixture.home(label: string): any
	local path = "C:\\boxes\\" .. label
	return {
		path = path,
		journal = { os.date("%Y-%m-%d", fixture.NOW), "2027-01-12", "2027-01-10" },
		documents = { { name = "NOTES.md", size = 610, changedAt = iso(3600) }, { name = "README.md", size = 800, changedAt = iso(86400) } },
		photos = { { path = path .. "\\camera\\unit-on.png", name = "unit-on.png", size = 3, at = iso(7200) } },
		files = {
			{ path = "camera", name = "camera", dir = true, changedAt = iso(7200), children = {
				{ path = "camera/unit-on.png", name = "unit-on.png", dir = false, size = 3, changedAt = iso(7200) },
			} },
			{ path = "events", name = "events", dir = true, changedAt = iso(60), children = {}, more = 12 },
			{ path = "NOTES.md", name = "NOTES.md", dir = false, size = 610, changedAt = iso(3600) },
		},
		cards = {
			{ id = "c0ffee01", title = "Wired remote bus", medium = "bus", brand = "Northwind", confidence = "partial", commands = 4, verified = 2, fields = 2, examples = 2, updatedAt = iso(7200) },
			{ id = "c0ffee02", title = "Infrared remote", medium = "ir", confidence = "guess", commands = 0, verified = 0, fields = 0, examples = 1, updatedAt = iso(86400 * 3) },
		},
	}
end

function fixture.card(id: string, title: string, label: string): any
	return {
		id = id,
		title = title,
		confidence = "partial",
		commands = 4,
		verified = 2,
		fields = 2,
		examples = 2,
		updatedAt = iso(7200),
		markdown = `# {title}\n\nProtocol card of {label}.\n`,
		file = `C:\\boxes\\{label}\\protocols\\{id}.md`,
		sheet = `C:\\boxes\\{label}\\protocols\\{id}.xlsx`,
	}
end

function fixture.journal(day: string): any
	return {
		days = { day },
		day = day,
		file = "C:\\boxes\\Bench\\journal\\" .. day .. ".md",
		truncated = false,
		entries = {
			{
				time = "09:12:40",
				trigger = "message",
				prompt = "Why did the bus go quiet?",
				steps = {
					{ kind = "tool", time = "09:12:44", name = "device_status", text = '{"device":"Bench"}' },
					{ kind = "tool", time = "09:12:51", name = "device_command", text = '{"cmd":"STM BUS STATUS"}', failed = "Bench did not answer within 8 s (offline?)." },
					{ kind = "peer", time = "09:13:02", name = "Roof", direction = "in", text = "I see the same frames here." },
				},
				answer = "The outdoor unit is off: no frame since 08:40.",
			},
		},
	}
end

function fixture.wire(): any
	return {
		port = "COM7",
		lines = {
			{ at = iso(60), kind = "event", text = "heartbeat rssi=-58 uptime_ms=3600000" },
			{ at = iso(30), kind = "tx", text = "GPIO READ 5" },
			{ at = iso(29), kind = "rx", text = '{"pin":5,"level":1}' },
			{ at = iso(20), kind = "serial-rx", text = "I (812) wifi: connected" },
		},
	}
end

function fixture.signal(): any
	local points = {}
	for i = 12, 1, -1 do
		table.insert(points, { at = iso(i * 1800), value = -55 - i })
	end
	return { hours = 6, signal = points, drops = 2 }
end

fixture.FAULTS = {
	faults = {
		F01 = { title = "The STM32 does not answer", hint = "Its supply and the UART wires.", severity = "critical" },
		F11 = { title = "Weak Wi-Fi for 5 minutes", hint = "Antenna direction.", severity = "info" },
	},
}

fixture.RELEASES = {
	releases = {
		{ kind = "esp", target = "esp32-lg", version = "0.9.0", size = 981000, path = "C:\\releases\\esp32-lg-0.9.0.bin" },
		{ kind = "esp", target = "esp32-lg", version = "0.8.2", size = 978400, path = "C:\\releases\\esp32-lg-0.8.2.bin" },
	},
}

return fixture
