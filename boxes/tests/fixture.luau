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

return fixture
