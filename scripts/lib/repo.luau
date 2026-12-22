--!strict
-- What every script of this repository shares: finding the plugins, running programs, and reporting.
local fs = require("@lune/fs")
local process = require("@lune/process")
local stdio = require("@lune/stdio")

local Repo = {}

export type Result = { ok: boolean, code: number, stdout: string, stderr: string }
export type Report = {
	failures: { string },
	skipped: { string },
	ok: (self: Report, what: string) -> (),
	fail: (self: Report, what: string, detail: string?) -> (),
	skip: (self: Report, what: string) -> (),
	run: (self: Report, what: string, program: string, args: { string }, cwd: string?) -> boolean,
	finish: (self: Report, done: string) -> (),
}

local WINDOWS = process.os == "windows"
local HOME = process.env.USERPROFILE or process.env.HOME or "."

local function paint(color: "green" | "red" | "yellow", text: string): string
	return stdio.color(color) .. text .. stdio.color("reset")
end

--- Runs a program and waits for it; `nil` when it could not be started at all. `env` adds variables to this
--- process's own.
function Repo.exec(program: string, args: { string }, cwd: string?, shell: boolean?, env: { [string]: string }?): Result?
	-- lune takes `shell = true` or a shell name; `false` is rejected.
	local ok, result = pcall(process.exec, program, args, { cwd = cwd, shell = if shell then true else nil, env = env })
	if not ok then
		return nil
	end
	return { ok = result.ok, code = result.code, stdout = result.stdout, stderr = result.stderr }
end

--- Runs the Tern command line. On Windows it is `tern.com`, which only a shell finds on PATH; inside Tern,
--- TERN_EXE names it.
function Repo.tern(args: { string }, cwd: string?, env: { [string]: string }?): Result?
	local exe = process.env.TERN_EXE
	return Repo.exec(exe or "tern", args, cwd, exe == nil and WINDOWS, env)
end

--- Runs the Tern command line with everything it prints written to `file`, and says whether it succeeded
--- (`nil`: it could not be started). Nothing is read through a pipe: a program Tern leaves running behind it
--- (a plugin's helper daemon) inherits the pipe, and a reader would wait for it to end, not for Tern. On
--- Windows the redirection is cmd's (PowerShell's reads a pipe itself), from a batch file so that no quoting
--- has to survive two command lines.
function Repo.ternToFile(args: { string }, env: { [string]: string }?, file: string): boolean?
	local words = { process.env.TERN_EXE or "tern" }
	table.move(args, 1, #args, 2, words)
	local program: string, line: { string }
	if WINDOWS then
		for i, word in words do
			words[i] = '"' .. string.gsub(word, "%%", "%%%%") .. '"'
		end
		local batch = file .. ".cmd"
		local target = string.gsub(file, "%%", "%%%%")
		fs.writeFile(batch, `@{table.concat(words, " ")} > "{target}" 2>&1\r\n@exit /b %errorlevel%\r\n`)
		program = "cmd"
		line = { "/d", "/c", (string.gsub(batch, "/", "\\")) }
	else
		for i, word in words do
			words[i] = "'" .. string.gsub(word, "'", "'\\''") .. "'"
		end
		local quoted = "'" .. string.gsub(file, "'", "'\\''") .. "'"
		program = "sh"
		line = { "-c", `{table.concat(words, " ")} > {quoted} 2>&1` }
	end
	local ok, result = pcall(process.exec, program, line, { env = env, stdio = "none" })
	if not ok then
		return nil
	end
	return result.ok
end

--- A development tool by name: on PATH, else where rokit or a hand install put it. `nil` when it is nowhere.
function Repo.tool(name: string): string?
	local file = if WINDOWS then name .. ".exe" else name
	local found = Repo.exec(name, { "--version" })
	if found and found.ok then
		return name
	end
	for _, dir in { HOME .. "/.rokit/bin", HOME .. "/.local/tools", HOME .. "/.local/bin" } do
		if fs.isFile(`{dir}/{file}`) then
			return `{dir}/{file}`
		end
	end
	return nil
end

--- The first line a program prints for `--version`, or nil.
function Repo.version(program: string, args: { string }?, viaTern: boolean?): string?
	local result = if viaTern then Repo.tern(args or { "--version" }) else Repo.exec(program, args or { "--version" })
	if not result or not result.ok then
		return nil
	end
	local line = string.match(result.stdout .. result.stderr, "[^\r\n]+")
	return line and (string.gsub(line, "^%s+", ""))
end

--- Folders with a `plugin.toml`, sorted. `only` (names) narrows them; an unknown name is an error.
function Repo.plugins(only: { string }?): { string }
	local all: { string } = {}
	for _, name in fs.readDir(".") do
		if fs.isFile(`{name}/plugin.toml`) then
			table.insert(all, name)
		end
	end
	table.sort(all)
	if not only or #only == 0 then
		return all
	end
	local wanted: { string } = {}
	for _, name in only do
		if not table.find(all, name) then
			error(`{name} is not a plugin folder here ({table.concat(all, ", ")})`, 0)
		end
		table.insert(wanted, name)
	end
	return wanted
end

--- A plugin's own Luau sources, without its tests (they run under lune, not Tern), docs and helper programs.
function Repo.sources(dir: string, into: { string }?): { string }
	local files = into or {}
	for _, name in fs.readDir(dir) do
		local path = `{dir}/{name}`
		if fs.isDir(path) then
			if name ~= "tests" and name ~= "docs" and name ~= "helper" and name ~= "node_modules" then
				Repo.sources(path, files)
			end
		elseif string.sub(name, -5) == ".luau" then
			table.insert(files, path)
		end
	end
	table.sort(files)
	return files
end

--- Whether `dir` holds a file whose name matches the Lua pattern, at any depth.
function Repo.holds(dir: string, pattern: string): boolean
	if not fs.isDir(dir) then
		return false
	end
	for _, name in fs.readDir(dir) do
		local path = `{dir}/{name}`
		if fs.isDir(path) then
			if name ~= "node_modules" and Repo.holds(path, pattern) then
				return true
			end
		elseif string.match(name, pattern) then
			return true
		end
	end
	return false
end

--- `plugin.toml`'s `version = "…"`.
function Repo.pluginVersion(dir: string): string?
	return string.match(fs.readFile(`{dir}/plugin.toml`), '\nversion%s*=%s*"([^"]*)"')
end

--- Where Tern keeps its state on this machine (`<state>` in its manual); plugin data is `<state>/plugin-data/<id>`.
function Repo.ternState(): string
	local env = process.env
	if env.TERN_CONFIG_DIR and env.TERN_CONFIG_DIR ~= "" then
		return env.TERN_CONFIG_DIR
	elseif WINDOWS then
		return (env.LOCALAPPDATA or (HOME .. "/AppData/Local")) .. "/Tern"
	elseif process.os == "macos" then
		return HOME .. "/Library/Application Support/Tern"
	end
	return (if env.XDG_STATE_HOME and env.XDG_STATE_HOME ~= "" then env.XDG_STATE_HOME else HOME .. "/.local/state") .. "/tern"
end

function Repo.home(): string
	return HOME
end

--- Collects results line by line, as `ok`, `FAIL` (with the program's output) or `skip`.
function Repo.report(): Report
	local report = { failures = {}, skipped = {} } :: any
	function report.ok(self: Report, what: string)
		print(paint("green", "ok   ") .. what)
	end
	function report.fail(self: Report, what: string, detail: string?)
		print(paint("red", "FAIL ") .. what)
		if detail and detail ~= "" then
			print(detail)
		end
		table.insert(self.failures, what)
	end
	function report.skip(self: Report, what: string)
		print(paint("yellow", "skip ") .. what)
		table.insert(self.skipped, what)
	end
	function report.run(self: Report, what: string, program: string, args: { string }, cwd: string?): boolean
		local result = Repo.exec(program, args, cwd)
		if not result then
			self:skip(`{what} (could not start {program})`)
			return false
		elseif result.ok then
			self:ok(what)
			return true
		end
		self:fail(what, result.stdout .. result.stderr)
		return false
	end
	function report.finish(self: Report, done: string)
		if #self.failures > 0 then
			print(`\n{#self.failures} failed: {table.concat(self.failures, ", ")}`)
			process.exit(1)
		end
		print("\n" .. done .. (if #self.skipped > 0 then ` ({#self.skipped} skipped)` else ""))
	end
	return report
end

return Repo
