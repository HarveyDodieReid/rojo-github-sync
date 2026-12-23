--!strict
-- Reads, writes and extends default.project.json, the file that says which
-- folder belongs to which place in the game. Same format as Rojo.
local HttpService = game:GetService("HttpService")

export type Mount = { segments: { string }, path: string }
export type Project = { mounts: { Mount }, legacyScripts: boolean, placeIds: { number }?, raw: any }

local Project = {}
Project.FILE = "default.project.json"

-- Where scripts normally live. The map (Workspace) is left to Team Create.
local HOMES = {
	{ "ReplicatedFirst" },
	{ "ReplicatedStorage" },
	{ "ServerScriptService" },
	{ "ServerStorage" },
	{ "StarterGui" },
	{ "StarterPack" },
	{ "StarterPlayer", "StarterPlayerScripts" },
	{ "StarterPlayer", "StarterCharacterScripts" },
}

local ARRAY_KEYS = { globIgnorePaths = true, servePlaceIds = true, serveAllowedHosts = true, syncRules = true }

function Project.parse(text: string): Project
	local ok, raw = pcall(HttpService.JSONDecode, HttpService, text)
	if not ok or type(raw) ~= "table" or type(raw.tree) ~= "table" then
		error({ status = 1, message = `{Project.FILE} on GitHub is not valid.` }, 0)
	end
	if raw.tree["$className"] ~= "DataModel" then
		error({ status = 1, message = `{Project.FILE} on GitHub is not for a whole game.` }, 0)
	end
	local mounts: { Mount } = {}
	local function walk(node: any, segments: { string })
		local path = node["$path"]
		if type(path) == "table" then
			path = path.optional
		end
		if type(path) == "string" and #segments > 0 then
			path = string.gsub(string.gsub(path, "^%./", ""), "/+$", "")
			local extension = string.match(path, "%.(%w+)$")
			local usable = extension == nil or extension == "luau" or extension == "lua"
			if usable and path ~= "" and path ~= "." and not string.find(path, "..", 1, true) then
				table.insert(mounts, { segments = segments, path = path })
			end
		end
		for key, child in node do
			if type(child) == "table" and string.sub(key, 1, 1) ~= "$" then
				local deeper = table.clone(segments)
				table.insert(deeper, key)
				walk(child, deeper)
			end
		end
	end
	walk(raw.tree, {})
	return { mounts = mounts, legacyScripts = raw.emitLegacyScripts ~= false, placeIds = raw.servePlaceIds, raw = raw }
end

function Project.encode(value: any, key: string?, indent: string?): string
	local pad = indent or ""
	if type(value) == "number" and value % 1 == 0 then
		return string.format("%d", value)
	elseif type(value) ~= "table" then
		return HttpService:JSONEncode(value)
	end
	local inner = pad .. "  "
	local parts = {}
	if #value > 0 or (key and ARRAY_KEYS[key]) then
		if #value == 0 then
			return "[]"
		end
		for _, item in value do
			table.insert(parts, inner .. Project.encode(item, nil, inner))
		end
		return `[\n{table.concat(parts, ",\n")}\n{pad}]`
	end
	local keys = {}
	for name in value do
		table.insert(keys, name)
	end
	table.sort(keys)
	for _, name in keys do
		table.insert(parts, `{inner}{HttpService:JSONEncode(name)}: {Project.encode(value[name], name, inner)}`)
	end
	return if #parts == 0 then "{}" else `\{\n{table.concat(parts, ",\n")}\n{pad}\}`
end

function Project.blank(name: string): any
	return { name = name, tree = { ["$className"] = "DataModel" } }
end

local function find(root: Instance, segments: { string }): Instance?
	local at: Instance? = root
	for _, name in segments do
		at = at and at:FindFirstChild(name)
	end
	return at
end

--- Top-level scripts and folders of scripts that no mount covers yet.
function Project.unshared(root: Instance, project: Project): { { segments: { string }, instance: Instance } }
	local found = {}
	for _, home in HOMES do
		local parent = find(root, home)
		for _, child in if parent then parent:GetChildren() else {} do
			local isScript = child:IsA("LuaSourceContainer")
			if not isScript and not child:FindFirstChildWhichIsA("LuaSourceContainer", true) then
				continue
			end
			local segments = table.clone(home)
			table.insert(segments, child.Name)
			local covered = false
			for _, mount in project.mounts do
				local same = true
				for i = 1, math.min(#segments, #mount.segments) do
					same = same and segments[i] == mount.segments[i]
				end
				covered = covered or same
			end
			if not covered and not string.find(child.Name, '[<>:"/\\|%?%*%.%c]') and string.sub(child.Name, 1, 1) ~= "$" then
				table.insert(found, { segments = segments, instance = child })
			end
		end
	end
	return found
end

--- Adds mounts to the raw project. `pathFor` gives a lone script its file name.
function Project.share(raw: any, found: { { segments: { string }, instance: Instance } }, pathFor: (Instance, string) -> string?)
	for _, item in found do
		local base = `src/{table.concat(item.segments, "/")}`
		local path: string? = base
		if item.instance:IsA("LuaSourceContainer") and not item.instance:FindFirstChildWhichIsA("LuaSourceContainer", true) then
			path = pathFor(item.instance, base)
		end
		if not path then
			continue
		end
		local node = raw.tree
		for index, name in item.segments do
			node[name] = node[name] or {}
			node = node[name]
			if index < #item.segments or string.sub(path, -5) ~= ".luau" then
				-- Keeps Rojo users from deleting models that only exist in Studio.
				node["$ignoreUnknownInstances"] = true
			end
		end
		node["$path"] = path
	end
end

return Project
