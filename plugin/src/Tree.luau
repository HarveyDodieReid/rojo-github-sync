--!strict
-- Turns scripts in the game into file paths and back, using Rojo's file names.
local ScriptEditorService = game:GetService("ScriptEditorService")

local Project = require(script.Parent.Project)
local Git = require(script.Parent.Git)

export type Scan = {
	files: { [string]: LuaSourceContainer },
	blocked: { [string]: string }, -- path without extension -> why it is skipped
}

local Tree = {}
Tree.__index = Tree

function Tree.new(root: Instance, project: Project.Project)
	return setmetatable({ root = root, project = project, shas = {}, connections = {} }, Tree)
end

function Tree.destroy(self: any)
	for _, connection in self.connections do
		connection:Disconnect()
	end
	table.clear(self.connections)
end

function Tree.suffix(self: any, instance: Instance): string?
	if instance:IsA("ModuleScript") then
		return ""
	elseif instance:IsA("LocalScript") then
		return if self.project.legacyScripts then ".client" else nil
	elseif instance:IsA("Script") then
		local context = (instance :: any).RunContext
		if context == Enum.RunContext.Plugin then
			return ".plugin"
		elseif self.project.legacyScripts then
			return if context == Enum.RunContext.Legacy then ".server" else nil
		elseif context == Enum.RunContext.Server then
			return ".server"
		elseif context == Enum.RunContext.Client then
			return ".client"
		end
	end
	return nil
end

local function classFor(self: any, suffix: string): (string, Enum.RunContext?)
	if suffix == "" then
		return "ModuleScript", nil
	elseif suffix == ".plugin" then
		return "Script", Enum.RunContext.Plugin
	elseif suffix == ".server" then
		return "Script", if self.project.legacyScripts then Enum.RunContext.Legacy else Enum.RunContext.Server
	elseif self.project.legacyScripts then
		return "LocalScript", nil
	end
	return "Script", Enum.RunContext.Client
end

--- Hashing a big script is slow, so a hash is kept until its Source changes.
function Tree.sha(self: any, instance: LuaSourceContainer): string
	if not self.shas[instance] then
		if not self.connections[instance] then
			self.connections[instance] = instance:GetPropertyChangedSignal("Source" :: any):Connect(function()
				self.shas[instance] = nil
			end)
		end
		self.shas[instance] = Git.blobSha((instance :: any).Source)
	end
	return self.shas[instance]
end

local function hasScripts(instance: Instance): boolean
	return instance:IsA("LuaSourceContainer") or instance:FindFirstChildWhichIsA("LuaSourceContainer", true) ~= nil
end

local function nameProblem(name: string): string?
	local lower = string.lower(name)
	if name == "" or string.find(name, '[<>:"/\\|%?%*%c]') or string.find(name, "[%. ]$") or string.sub(name, 1, 1) == "." then
		return "its name cannot be a file name"
	elseif lower == "init" or string.find(lower, "%.server$") or string.find(lower, "%.client$") or string.find(lower, "%.plugin$") then
		return "its name has a special meaning in files"
	end
	return nil
end

local function mountInstance(self: any, mount: Project.Mount, create: boolean): Instance?
	local at: Instance = self.root
	for index, name in mount.segments do
		local child = at:FindFirstChild(name)
		if not child and index == 1 and at == game then
			child = (game :: any):GetService(name)
		end
		if not child then
			if not create then
				return nil
			end
			local folder = Instance.new("Folder")
			folder.Name = name
			folder.Parent = at
			child = folder
		end
		at = child :: Instance
	end
	return at
end

--- Every synced script by path. `known` is the set of paths on GitHub: a script
--- keeps the file layout it already has there.
function Tree.scan(self: any, known: { [string]: any }): Scan
	local files, blocked = {}, {}
	local mounted = {}
	for _, mount in self.project.mounts do
		local instance = mountInstance(self, mount, false)
		if instance then
			mounted[instance] = mount
		end
	end

	local function pick(base: string, suffix: string, forceInit: boolean): string
		for _, extension in { ".luau", ".lua" } do
			if known[`{base}/init{suffix}{extension}`] then
				return `{base}/init{suffix}{extension}`
			elseif not forceInit and known[`{base}{suffix}{extension}`] then
				return `{base}{suffix}{extension}`
			end
		end
		return if forceInit then `{base}/init{suffix}.luau` else `{base}{suffix}.luau`
	end

	local function visit(instance: Instance, base: string, isMount: boolean)
		local children, counts = {}, {}
		for _, child in instance:GetChildren() do
			if not mounted[child] and hasScripts(child) then
				table.insert(children, child)
				local key = string.lower(child.Name)
				counts[key] = (counts[key] or 0) + 1
			end
		end
		if instance:IsA("LuaSourceContainer") then
			local suffix = self:suffix(instance)
			if not suffix then
				blocked[base] = "its RunContext or type has no file name"
				return
			end
			if suffix == "" then
				for _, extension in { ".json", ".jsonc", ".toml", ".yaml", ".yml" } do
					if known[base .. extension] then
						blocked[base] = "it is made from a data file by Rojo"
						return
					end
				end
			end
			files[pick(base, suffix, isMount or #children > 0)] = instance
		end
		for _, child in children do
			local path = `{base}/{child.Name}`
			local problem = nameProblem(child.Name)
				or (if counts[string.lower(child.Name)] > 1 then "two things there share its name" else nil)
			if problem then
				blocked[path] = problem
			else
				visit(child, path, false)
			end
		end
	end

	for instance, mount in mounted do
		local stem = string.match(mount.path, "^(.*)%.luau?$")
		if not stem then
			visit(instance, mount.path, true)
		elseif instance:IsA("LuaSourceContainer") then
			local suffix = self:suffix(instance)
			local expected = string.match(stem, "%.server$") or string.match(stem, "%.client$") or string.match(stem, "%.plugin$") or ""
			if suffix == expected then
				files[mount.path] = instance
			else
				blocked[stem] = `it no longer matches {mount.path}`
			end
		end
	end

	-- Forget scripts that are gone.
	local live = {}
	for _, instance in files do
		live[instance] = true
	end
	for instance, connection in self.connections do
		if not live[instance] then
			connection:Disconnect()
			self.connections[instance] = nil
			self.shas[instance] = nil
		end
	end
	return { files = files, blocked = blocked }
end

--- The mount holding a script file, with the rest of its path; nil if not synced.
function Tree.locate(self: any, path: string): (Project.Mount?, string?)
	if not string.match(path, "%.luau?$") then
		return nil, nil
	end
	local best: Project.Mount?, rest: string? = nil, nil
	for _, mount in self.project.mounts do
		local inside = mount.path == path or string.sub(path, 1, #mount.path + 1) == mount.path .. "/"
		if inside and (not best or #mount.path > #best.path) then
			best, rest = mount, string.sub(path, #mount.path + 2)
		end
	end
	return best, rest
end

local function childNamed(parent: Instance, name: string, wantScript: boolean): Instance?
	local fallback: Instance? = nil
	for _, child in parent:GetChildren() do
		if child.Name == name then
			if if wantScript then child:IsA("LuaSourceContainer") else hasScripts(child) then
				return child
			elseif not wantScript or child:IsA("Folder") then
				fallback = fallback or child
			end
		end
	end
	return fallback
end

-- Splits a path into the instance's parent, name and script kind.
local function resolve(self: any, path: string, create: boolean): (Instance?, Instance?, string, string)
	local mount, rest = self:locate(path)
	assert(mount and rest, `{path} is not synced`)
	local stem = string.match(path, "([^/]+)%.luau?$") :: string
	local suffix = string.match(stem, "%.server$") or string.match(stem, "%.client$") or string.match(stem, "%.plugin$") or ""
	stem = string.sub(stem, 1, #stem - #suffix)

	if rest == "" then
		local parent = mountInstance(self, { path = "", segments = table.move(mount.segments, 1, #mount.segments - 1, 1, {}) }, create)
		local name = mount.segments[#mount.segments]
		return parent, parent and childNamed(parent, name, true), name, suffix
	end
	local at = mountInstance(self, mount, create)
	local folders = string.split(rest, "/")
	table.remove(folders)
	for _, name in folders do
		if not at then
			return nil, nil, stem, suffix
		end
		local child = childNamed(at, name, false)
		if not child and create then
			local folder = Instance.new("Folder")
			folder.Name = name
			folder.Parent = at
			child = folder
		end
		at = child
	end
	if stem == "init" then
		return at and at.Parent, at, if at then at.Name else "", suffix
	end
	return at, at and childNamed(at, stem, true), stem, suffix
end

local function replace(old: Instance, new: Instance)
	new.Name = old.Name
	for _, child in old:GetChildren() do
		child.Parent = new
	end
	local parent = old.Parent
	old.Parent = nil
	new.Parent = parent
end

-- Assigning Source only works below this size; the script editor has no limit.
local MAX_ASSIGN = 199_999

--- Writes a file into the game. `expected` is the hash the script must still
--- have, so typing that happened meanwhile is not lost. Returns the script.
function Tree.write(self: any, path: string, content: string, expected: string?): LuaSourceContainer?
	local parent, current, name, suffix = resolve(self, path, true)
	local class, context = classFor(self, suffix)
	if not current or not current:IsA(class) then
		if current and not current:IsA("Folder") and not current:IsA("LuaSourceContainer") then
			error({ status = 1, message = `{current:GetFullName()} is a {current.ClassName}, but GitHub has a script there.` }, 0)
		end
		local created = Instance.new(class) :: any
		created.Name = name
		local large = #content > MAX_ASSIGN
		if not large then
			created.Source = content
		end
		if context then
			created.RunContext = context
		end
		if current then
			replace(current, created)
		else
			created.Parent = parent
		end
		if large then
			ScriptEditorService:UpdateSourceAsync(created, function()
				return content
			end)
		end
		return created
	end
	local target = current :: any
	if context and target.RunContext ~= context then
		target.RunContext = context
	end
	if expected and Git.blobSha(target.Source) ~= expected then
		return nil
	end
	if target:IsDescendantOf(game) then
		local stale = false
		ScriptEditorService:UpdateSourceAsync(target, function(old)
			stale = expected ~= nil and Git.blobSha(old) ~= expected
			return if stale then old else content
		end)
		if stale then
			return nil
		end
	else
		target.Source = content
	end
	return target
end

--- Removes a deleted file's script, keeping anything else stored inside it.
function Tree.remove(self: any, path: string, written: { [Instance]: boolean })
	local _, current, _, suffix = resolve(self, path, false)
	if not current or written[current] or not current:IsA("LuaSourceContainer") or self:suffix(current) ~= suffix then
		return
	end
	if #current:GetChildren() > 0 then
		replace(current, Instance.new("Folder"))
		return
	end
	local parent = current.Parent
	current.Parent = nil
	-- Files have no empty folders, so clear the ones this leaves behind.
	local mount, rest = self:locate(path)
	if rest == "" then
		return
	end
	local top = mountInstance(self, mount, false)
	while parent and parent ~= top and parent:IsA("Folder") and #parent:GetChildren() == 0 do
		local above = parent.Parent
		parent.Parent = nil
		parent = above
	end
end

return Tree
