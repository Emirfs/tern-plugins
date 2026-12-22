--!strict
-- The vault lookup rule: HAFIZA_DIR, config.json, the home folder, the system drive.
local serde = require("@lune/serde")
local check = require("./check")
local Vault = require("../lib/vault")

local function exists_in(set: { string }): (string) -> boolean
	return function(path: string): boolean
		return table.find(set, path) ~= nil
	end
end

local function decode(text: string): any
	return serde.decode("json", text)
end

local HOME = "C:\\Users\\sam"
local AT_HOME = HOME .. "/GitHub/araclar/hafiza"
local AT_DRIVE = "C:/GitHub/araclar/hafiza"
local SERVER = "/.tools/hafiza_mcp.py"

-- Both default places hold a vault: every earlier step still wins over them
do
	local both = exists_in({ AT_HOME .. SERVER, AT_DRIVE .. SERVER })
	check.eq(Vault.find({ env = "D:/vault", config = "E:/notes", home = HOME, drive = "C:" }, both), "D:/vault", "HAFIZA_DIR wins")
	check.eq(Vault.find({ env = "", config = "E:/notes", home = HOME, drive = "C:" }, both), "E:/notes", "an empty HAFIZA_DIR counts as unset; config.json is next")
	check.eq(Vault.find({ config = "  ", home = HOME, drive = "C:" }, both), AT_HOME, "a blank config value is no setting; home is next")
	check.eq(Vault.find({ home = HOME, drive = "C:" }, exists_in({ AT_DRIVE .. SERVER })), AT_DRIVE, "the system drive is last")
end

-- A default place counts only when the vault's server is in it, as for the launcher
do
	local found, why = Vault.find({ home = HOME, drive = "C:" }, exists_in({ AT_HOME, AT_HOME .. "/.tools", AT_DRIVE .. SERVER }))
	check.eq(found, AT_DRIVE, "a folder without .tools/hafiza_mcp.py is passed over")
	check.eq(why, nil, "and that is no problem")
end

-- A setting is never skipped for a default that happens to exist
do
	local found = Vault.find({ env = "D:/gone", home = HOME, drive = "C:" }, exists_in({ AT_HOME .. SERVER }))
	check.eq(found, "D:/gone", "a wrong HAFIZA_DIR is not replaced by another vault")
end

-- A config.json that cannot be used stops the lookup, unless HAFIZA_DIR already answered
do
	local both = exists_in({ AT_HOME .. SERVER, AT_DRIVE .. SERVER })
	local problem = "D:/data/config.json is not a JSON object"
	local found, why = Vault.find({ problem = problem, home = HOME, drive = "C:" }, both)
	check.eq(found, nil, "no default vault is opened behind a broken config.json")
	check.eq(why, "Cannot find the memory vault: D:/data/config.json is not a JSON object; fix the file or set HAFIZA_DIR.", "the sentence names the file and what is wrong")
	check.eq(Vault.find({ env = "D:/vault", problem = problem, home = HOME, drive = "C:" }, both), "D:/vault", "HAFIZA_DIR does not need config.json")
end

-- Nothing found: the sentence names every place looked in
do
	local found, why = Vault.find({ home = HOME, drive = "C:" }, exists_in({}))
	check.eq(found, nil, "no vault")
	check.eq(why, "No memory vault found: looked for .tools/hafiza_mcp.py under " .. AT_HOME .. ", then " .. AT_DRIVE
		.. "; set HAFIZA_DIR or \"vault\" in the plugin's config.json.", "home first, then the drive")
	local _, linux = Vault.find({ home = "/home/sam" }, exists_in({}))
	check.truthy(linux and string.find(linux, "under /home/sam/GitHub/araclar/hafiza;", 1, true), "no system drive outside Windows")
end

-- config.json's text
do
	check.eq(Vault.setting('{"vault": " E:/notes "}', decode), "E:/notes", "the setting, trimmed")
	local with_bom, bom_problem = Vault.setting('\239\187\191{"vault": "E:/notes"}', decode)
	check.eq(with_bom, "E:/notes", "a byte-order mark before the object is skipped")
	check.eq(bom_problem, nil, "and is no problem")

	local none, no_problem = Vault.setting('{"other": 1}', decode)
	check.eq(none, nil, "no vault key is no setting")
	check.eq(no_problem, nil, "and no problem")
	check.eq(Vault.setting('{"vault": ""}', decode), nil, "an empty value is no setting")

	for text, want in { ["{not json"] = "is not a JSON object", ["[1]x"] = "is not a JSON object", ['"E:/notes"'] = "is not a JSON object", [""] = "is not a JSON object", ['{"vault": 5}'] = 'has a "vault" that is not a string' } do
		local setting, problem = Vault.setting(text, decode)
		check.eq(setting, nil, "no setting from " .. text)
		check.eq(problem, want, "what is wrong with " .. text)
	end
end
