--!strict
-- Where the memory vault is. One rule, shared with the launcher (`vault_mcp.py` implements the same steps):
--   1. HAFIZA_DIR, when set;
--   2. `vault` in <plugin data>/config.json, when set;
--   3. <home>/GitHub/araclar/hafiza, when it holds `.tools/hafiza_mcp.py`;
--   4. <system drive>/GitHub/araclar/hafiza (C:\GitHub\araclar\hafiza), when it holds `.tools/hafiza_mcp.py`.
-- A setting (1, 2) is taken as given and never skipped: a wrong setting must fail, not open another vault. For
-- the same reason a config.json that exists but cannot be read stops the lookup at step 2.

local Vault = {}

export type Where = {
	-- HAFIZA_DIR
	env: string?,
	-- `vault` of config.json (`Vault.setting`), nil when the file or the key is missing.
	config: string?,
	-- Why config.json could not be used, when it exists but is unreadable; names the file.
	problem: string?,
	-- The user's home folder.
	home: string?,
	-- Windows' system drive ("C:"), nil elsewhere.
	drive: string?,
}

local SUFFIX = "/GitHub/araclar/hafiza"
local BOM = "\239\187\191"

--- The vault's server, the file that makes a folder a vault.
Vault.SERVER = ".tools/hafiza_mcp.py"

local function trimmed(v: string?): string?
	local text = if v then string.match(v, "^%s*(.-)%s*$") else nil
	return if text ~= nil and text ~= "" then text else nil
end

--- `vault` of config.json's `text`, or nil when the key is missing or blank; the second value says what is wrong
--- with the file. A leading UTF-8 byte-order mark is skipped, as editors on Windows write one.
function Vault.setting(text: string, decode: (text: string) -> any): (string?, string?)
	if string.sub(text, 1, #BOM) == BOM then
		text = string.sub(text, #BOM + 1)
	end
	local ok, value = pcall(decode, text)
	if not ok or type(value) ~= "table" then
		return nil, "is not a JSON object"
	end
	if value.vault == nil then
		return nil, nil
	end
	if type(value.vault) ~= "string" then
		return nil, "has a \"vault\" that is not a string"
	end
	return trimmed(value.vault), nil
end

--- The vault's folder, or nil and one sentence that says where it was looked for or what stopped the lookup.
function Vault.find(where: Where, exists: (path: string) -> boolean): (string?, string?)
	local setting = trimmed(where.env)
	if setting then
		return setting, nil
	end
	if where.problem then
		return nil, "Cannot find the memory vault: " .. where.problem .. "; fix the file or set HAFIZA_DIR."
	end
	setting = trimmed(where.config)
	if setting then
		return setting, nil
	end
	local looked: { string } = {}
	for _, base in { trimmed(where.home) or "", trimmed(where.drive) or "" } do
		if base ~= "" then
			local candidate = base .. SUFFIX
			table.insert(looked, candidate)
			if exists(candidate .. "/" .. Vault.SERVER) then
				return candidate, nil
			end
		end
	end
	return nil, "No memory vault found: looked for " .. Vault.SERVER .. " under " .. table.concat(looked, ", then ")
		.. "; set HAFIZA_DIR or \"vault\" in the plugin's config.json."
end

return Vault
