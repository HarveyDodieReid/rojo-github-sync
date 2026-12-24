-- Two people connected to Rojo in one place. Only the test place loads this.
return function(rojo: Instance)
	local Team = require(rojo.GitHub.Team)
	local InstanceMap = require(rojo.Plugin.InstanceMap)
	local applyPatch = require(rojo.Plugin.Reconciler.applyPatch)
	local PatchSet = require(rojo.Plugin.PatchSet)
	local results = {}
	local function check(name, value)
		table.insert(results, `{if value then "ok  " else "FAIL"} {name}`)
	end

	-- Joining ----------------------------------------------------------------
	local room = Instance.new("Folder")
	local function person(name)
		local new = Instance.new("Folder")
		new.Name, new.Parent = name, room
		return new
	end
	local ann, bob, cat = person("Ann"), person("Bob"), person("Cat")
	local lock = Instance.new("ObjectValue")
	local function same(a, b)
		return a == b
	end
	local good = { rojo = true, ready = true, conflict = false, link = "repo" }
	local function with(changes)
		local new = table.clone(good)
		for key, value in changes do
			new[key] = value
		end
		return new
	end
	local function refusal(folder)
		return Team.refusal(Team.others(lock, bob), folder, same)
	end

	check("the first person needs no GitHub", refusal(nil) == nil)
	Team.enter(lock, ann)
	check("the ordinary plugin sees the lock as taken", lock.Value == ann)
	check("nobody joins someone who is not uploading", string.find(refusal(good) or "", "Ann is syncing without GitHub") ~= nil)
	Team.mark(lock, ann, "repo")
	check("an up to date folder can join", refusal(good) == nil)
	check("plain rojo serve cannot", string.find(refusal(nil) or "", "Start Rojo") ~= nil)
	check("nor a Team Sync that did not start Rojo", refusal(with({ rojo = false })) ~= nil)
	check("nor an old folder", string.find(refusal(with({ ready = false })) or "", "newest") ~= nil)
	check("nor one with a clash", string.find(refusal(with({ conflict = true, ready = false })) or "", "same lines") ~= nil)
	check("nor another repository", string.find(refusal(with({ link = "else" })) or "", "different") ~= nil)
	local old = with({})
	old.ready = nil
	check("an old Team Sync is told to update", string.find(refusal(old) or "", "update it") ~= nil)

	Team.enter(lock, bob)
	Team.mark(lock, bob, "repo")
	check("both are connected", #Team.others(lock, cat) == 2 and lock.Value == ann)
	Team.enter(lock, bob)
	check("connecting again adds no second entry", #lock:GetChildren() == 2)
	Team.leave(lock, ann)
	check("leaving hands the lock over", lock.Value == bob and #Team.others(lock, cat) == 1)
	bob.Parent = nil
	check("someone who closed Studio does not block", #Team.others(lock, cat) == 0)
	Team.enter(lock, cat)
	check("and is tidied away", lock.Value == cat and #lock:GetChildren() == 1)
	Team.leave(lock, cat)
	check("the last one out frees it", lock.Value == nil and #lock:GetChildren() == 0)
	lock.Value = ann
	check("someone on the ordinary plugin is not joined", refusal(good) ~= nil)

	-- Both Rojos applying the same change ---------------------------------------
	local root = Instance.new("Folder")
	local function map(adopt)
		local new = InstanceMap.new()
		new.adopt = adopt
		new:insert("ROOT", root)
		return new
	end
	local one, two = map(true), map(true)
	local function item(id, name, class, source, parent, children)
		return { Id = id, Name = name, ClassName = class, Parent = parent, Children = children or {}, Properties = { Source = source and { String = source } } }
	end
	local function both(make)
		local clean = true
		for index, target in { one, two } do
			clean = PatchSet.isEmpty(applyPatch(target, make(tostring(index)))) and clean
		end
		return clean
	end
	local function patch(fields)
		return PatchSet.assign(PatchSet.newEmpty(), fields)
	end

	check("adding applies", both(function(n)
		return patch({ removed = {}, updated = {}, added = {
			["F" .. n] = item("F" .. n, "Area", "Folder", nil, "ROOT", { "S" .. n }),
			["S" .. n] = item("S" .. n, "Script", "ModuleScript", "return 1", "F" .. n),
		} })
	end))
	check("a new folder is not doubled", #root:GetChildren() == 1 and #root.Area:GetChildren() == 1)
	check("both follow the same script", one.fromIds.S1 == root.Area.Script and two.fromIds.S2 == root.Area.Script)

	both(function(n)
		return patch({ removed = {}, added = {}, updated = { { id = "S" .. n, changedProperties = { Source = { String = "return 2" } } } } })
	end)
	check("an edit reaches it", root.Area.Script.Source == "return 2")

	both(function(n)
		return patch({ removed = {}, added = {}, updated = { { id = "F" .. n, changedClassName = "ModuleScript", changedProperties = { Source = { String = "return 3" } } } } })
	end)
	check("a folder that becomes a script is not doubled", #root:GetChildren() == 1 and root.Area.ClassName == "ModuleScript" and #root.Area:GetChildren() == 1)
	check("both follow the new one", one.fromIds.F1 == root.Area and two.fromIds.F2 == root.Area)
	both(function(n)
		return patch({ removed = {}, updated = {}, added = { ["N" .. n] = item("N" .. n, "Late", "ModuleScript", "return 4", "F" .. n) } })
	end)
	check("and can add inside it", #root.Area:GetChildren() == 2)

	both(function(n)
		return patch({ removed = { "S" .. n }, updated = {}, added = { ["T" .. n] = item("T" .. n, "Script", "Script", "print(1)", "F" .. n) } })
	end)
	local found = root.Area:FindFirstChild("Script")
	check("a script that changes kind is not doubled", #root.Area:GetChildren() == 2 and found and found.ClassName == "Script")
	check("deleting applies", both(function(n)
		return patch({ removed = { "F" .. n }, updated = {}, added = {} })
	end) and #root:GetChildren() == 0)

	local twins = map(true)
	applyPatch(twins, patch({ removed = {}, updated = {}, added = { A = item("A", "Twin", "Folder", nil, "ROOT"), B = item("B", "Twin", "Folder", nil, "ROOT") } }))
	check("two scripts meant to share a name stay two", #root:GetChildren() == 2)
	root:ClearAllChildren()
	local alone = map(false)
	Instance.new("Folder", root).Name = "Mine"
	applyPatch(alone, patch({ removed = {}, updated = {}, added = { A = item("A", "Mine", "Folder", nil, "ROOT") } }))
	check("outside Team Create Rojo is unchanged", #root:GetChildren() == 2)
	return results
end
