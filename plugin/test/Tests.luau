-- Simulated Studios sharing an in-memory GitHub, so no network is needed.
-- Only the test place loads this.
return function(source: Instance)
	local HttpService = game:GetService("HttpService")
	local Engine = require(source.Engine)
	local GitHub = require(source.GitHub)
	local Git = require(source.Git)
	local results = {}
	local function check(name, value)
		table.insert(results, `{if value then "ok  " else "FAIL"} {name}`)
	end
	-- Stands in for GitHub.luau: same methods, same errors, commits kept in a table.
	local repos = {}
	local function repository(name)
		repos[name] = repos[name] or { commits = {}, blobs = {}, count = 0 }
		return repos[name]
	end
	local function record(repo, parent, changes, who)
		if parent ~= repo.head then
			error({ status = 422, message = "Update is not a fast forward" }, 0)
		end
		local files = if parent then table.clone(repo.commits[parent]) else {}
		for _, change in changes do
			files[change.path] = nil
			if change.content then
				local sha = Git.blobSha(change.content)
				repo.blobs[sha] = change.content
				files[change.path] = sha
			end
		end
		repo.count += 1
		repo.head = `c{repo.count}`
		repo.history = repo.history or {}
		local names = {}
		for _, change in changes do
			table.insert(names, change.path)
		end
		repo.history[repo.count] = { who = who or "Dev", files = names }
		repo.commits[repo.head] = files
		return repo.head, "t"
	end
	local function memory(name, token)
		local repo = repository(name)
		local api = {}
		function api:info()
			if token ~= "good-token" then
				error({ status = 401, message = "Bad credentials" }, 0)
			end
			return { default_branch = "main", permissions = { push = true } }
		end
		function api:head()
			return repo.head
		end
		function api:tree(commit)
			return "t", table.clone(repo.commits[commit])
		end
		function api:blob(sha)
			task.wait() -- like the network, let other things happen meanwhile
			return repo.blobs[sha]
		end
		function api:createFirstFile(_, path, content)
			record(repo, nil, { { path = path, content = content } })
		end
		function api:changes(old, new)
			local list = {}
			for index = tonumber(string.sub(new, 2)), tonumber(string.sub(old, 2)) + 1, -1 do
				table.insert(list, repo.history[index])
			end
			return list
		end
		function api:backup(name, _, _, entries)
			repo.backups = repo.backups or {}
			for _, entry in entries do
				local change = HttpService:JSONDecode(entry)
				repo.backups[change.path] = change.content
			end
		end
		function api:commit(_, parent, _, entries)
			local changes = {}
			for _, entry in entries do
				table.insert(changes, HttpService:JSONDecode(entry))
			end
			return record(repo, parent, changes, api.user)
		end
		return api
	end
	local function teammate(name, files, deletes)
		local changes = {}
		for path, content in files do
			table.insert(changes, { path = path, content = content })
		end
		for _, path in deletes or {} do
			table.insert(changes, { path = path })
		end
		local repo = repository(name)
		record(repo, repo.head, changes, "VsCodeDev")
	end
	local function make(class, name, parent, text)
		local item = Instance.new(class)
		item.Name = name
		if text then
			item.Source = text
		end
		item.Parent = parent
		return item
	end
	local function studio()
		local root = Instance.new("Folder")
		for _, name in { "ReplicatedStorage", "ServerScriptService", "StarterPlayer" } do
			make("Folder", name, root)
		end
		make("Folder", "StarterPlayerScripts", root.StarterPlayer)
		return root
	end
	local function open(repo, root, options)
		local engine = Engine.new({
			link = GitHub.parseLink(`https://github.com/t/{repo}`),
			token = (options and options.token) or "good-token",
			root = root,
			placeId = 1,
			base = options and options.base,
			save = options and options.save,
		})
		engine.acceptAll = true
		engine.api = memory(repo, (options and options.token) or "good-token")
		return engine
	end
	-- One pass with the waiting removed.
	local function sync(engine, times)
		for _ = 1, times or 1 do
			engine.lastFetch, engine.retryAt = 0, 0
			engine:step()
			engine.lastEdit = 0
		end
	end
	local function run(name, body)
		local ok, problem = pcall(body)
		if not ok then
			check(`{name}: {if type(problem) == "table" then problem.message else problem}`, false)
		end
	end

	check("git ids match git", Git.blobSha("hello\n") == "ce013625030ba8dba906f756967f9e9ca394464a")
	check("separate edits merge", Git.merge("a\nb\nc\nd\ne", "A\nb\nc\nd\ne", "a\nb\nc\nd\nE\nf") == "A\nb\nc\nd\nE\nf")
	check("same line does not merge", Git.merge("a\nb\nc", "a\nX\nc", "a\nY\nc") == nil)
	check("neighbouring lines do not merge", Git.merge("a\nb\nc", "X\nb\nc", "a\nY\nc") == nil)
	check("links", GitHub.parseLink("https://github.com/A-b/c.d.git").repo == "c.d" and GitHub.parseLink("https://evil.com/github.com/a/b") == nil)

	run("empty repository", function()
		local a = studio()
		local shared = make("Folder", "Shared", a.ReplicatedStorage)
		make("ModuleScript", "Util", shared, 'return "é \\ / \t"\n')
		make("RemoteEvent", "Ping", shared)
		local parent = make("ModuleScript", "Lib", shared, "return 1\n")
		make("ModuleScript", "Part", parent, "return 2\n")
		make("Script", "Main", a.ServerScriptService, "print(1)\n")
		make("LocalScript", "Hud", a.StarterPlayer.StarterPlayerScripts, "print(2)\n")
		local one = open("game", a)
		sync(one)
		check("asks before the first upload", one.state == "review" and #one.review.up == 5)
		one:approve()
		sync(one, 2)
		check("uploads with Rojo file names", one.remote["src/ReplicatedStorage/Shared/Lib/init.luau"]
			and one.remote["src/ReplicatedStorage/Shared/Lib/Part.luau"]
			and one.remote["src/ServerScriptService/Main.server.luau"]
			and one.remote["src/StarterPlayer/StarterPlayerScripts/Hud.client.luau"] ~= nil)

		local b = studio()
		local base
		local two = open("game", b, { save = function(value) base = value end })
		sync(two)
		two:approve()
		sync(two, 2)
		check("a second Studio gets everything", b.ReplicatedStorage.Shared.Util.Source == shared.Util.Source
			and b.ReplicatedStorage.Shared.Lib.Part.Source == "return 2\n"
			and b.ServerScriptService.Main:IsA("Script")
			and b.StarterPlayer.StarterPlayerScripts.Hud:IsA("LocalScript"))

		b.ServerScriptService.Main.Source = "print('two')\n"
		sync(two, 2)
		sync(one, 2)
		check("an edit travels", a.ServerScriptService.Main.Source == "print('two')\n")

		teammate("game", { ["src/ReplicatedStorage/Shared/New/Deep.luau"] = "return 'vscode'\n" })
		sync(one, 2)
		check("a VS Code file arrives", shared.New.Deep.Source == "return 'vscode'\n")
		teammate("game", {}, { "src/ReplicatedStorage/Shared/New/Deep.luau" })
		sync(one, 2)
		check("its deletion arrives and tidies up", shared:FindFirstChild("New") == nil and shared:FindFirstChild("Ping") ~= nil)

		make("ModuleScript", "Child", shared.Util, "return 3\n")
		sync(one, 2)
		sync(two, 2)
		check("a script gaining children keeps its identity", b.ReplicatedStorage.Shared.Util.Child.Source == "return 3\n"
			and #b.ReplicatedStorage.Shared.Util.Source > 0 and one.remote["src/ReplicatedStorage/Shared/Util.luau"] == nil)

		local long = "l1\nl2\nl3\nl4\nl5\nl6\n"
		shared.Lib.Source = long
		sync(one, 2)
		sync(two, 2)
		shared.Lib.Source = string.gsub(long, "l1", "ONE")
		b.ReplicatedStorage.Shared.Lib.Source = string.gsub(long, "l6", "SIX")
		sync(one, 2)
		sync(two, 4)
		sync(one, 2)
		check("edits to separate lines combine", shared.Lib.Source == "ONE\nl2\nl3\nl4\nl5\nSIX\n" and b.ReplicatedStorage.Shared.Lib.Source == shared.Lib.Source)

		shared.Lib.Source = "mine\n"
		b.ReplicatedStorage.Shared.Lib.Source = "yours\n"
		sync(one, 2)
		sync(two, 2)
		check("a clash is reported and nothing is lost", #two.conflicts == 1 and b.ReplicatedStorage.Shared.Lib.Source == "yours\n")
		two:choose(two.conflicts[1], "mine")
		sync(two, 2)
		sync(one, 2)
		check("choosing Studio settles it", shared.Lib.Source == "yours\n" and #two.conflicts == 0)

		shared.Lib.Source = "keep me\n"
		teammate("game", { ["src/ReplicatedStorage/Shared/Lib/init.luau"] = "from github\n" })
		sync(one, 2)
		one:choose(one.conflicts[1], "theirs")
		sync(one, 2)
		check("choosing GitHub backs up the Studio version", shared.Lib.Source == "from github\n"
			and repos.game.backups["src/ReplicatedStorage/Shared/Lib/init.luau"] == "keep me\n")
		sync(two, 2)

		-- Team Create: a second plugin watching the same instances.
		local echo = open("game", a, { base = table.clone(one.base) })
		sync(echo, 1)
		shared.Lib.Source = "v1\n"
		echo:look()
		sync(one, 2)
		shared.Lib.Source = "v2\n"
		sync(echo, 1)
		check("two plugins in one Team Create place do not clash", #echo.conflicts == 0 and shared.Lib.Source == "v2\n")
		sync(echo, 1)
		sync(one, 2)
		check("and agree afterwards", echo.head == one.head and #one.conflicts == 0)
		sync(two, 2)

		b.ServerScriptService.Main:Destroy()
		sync(two, 2)
		sync(one, 2)
		check("deleting in Studio travels", a.ServerScriptService:FindFirstChild("Main") == nil)

		-- Asking first: who changed what, and nothing moves until the yes.
		one.acceptAll = false
		two.api.user = "Teammate"
		b.ReplicatedStorage.Shared.Lib.Source = "return 'from Teammate'\n"
		make("ModuleScript", "Gift", b.ReplicatedStorage.Shared, "return 'gift'\n")
		sync(two, 2)
		local mineBefore = shared.Lib.Part.Source
		shared.Lib.Part.Source = "return 'waiting to upload'\n"
		local headBefore = repos.game.head
		sync(one, 3)
		local shown = one.incoming and one.incoming.people[1]
		check("shows who changed what", shown and shown.who == "Teammate" and #shown.files == 2
			and table.find(shown.files, "new  src/ReplicatedStorage/Shared/Gift.luau") ~= nil)
		check("nothing comes in or goes out before the yes", shared:FindFirstChild("Gift") == nil
			and shared.Lib.Source ~= "return 'from Teammate'\n" and repos.game.head == headBefore)
		local events = {}
		one.event = function(event)
			table.insert(events, event)
		end
		one:accept()
		sync(one, 2)
		check("the card hears who it came from, then my upload", #events == 3
			and events[1].kind == "received" and events[1].people[1].who == "Teammate" and #events[1].files == 2
			and events[2].kind == "uploading" and events[3].kind == "uploaded"
			and events[3].files[1] == "changed  src/ReplicatedStorage/Shared/Lib/Part.luau"
			and events[3].head == repos.game.head)
		check("after the yes it comes in, then mine goes out", shared.Gift.Source == "return 'gift'\n"
			and shared.Lib.Source == "return 'from Teammate'\n" and repos.game.head ~= headBefore)
		sync(two, 2)
		b.ReplicatedStorage.Shared.Lib.Source = "return 'again'\n"
		sync(two, 2)
		sync(one, 2)
		check("later changes ask again", one.incoming ~= nil and shared.Lib.Source == "return 'from Teammate'\n")
		one.mine.Teammate = true
		one.incoming = nil
		sync(one, 2)
		check("my own changes from elsewhere do not ask", shared.Lib.Source == "return 'again'\n")
		shared.Lib.Part.Source = mineBefore
		one.acceptAll = true
		sync(one, 2)
		sync(two, 2)

		-- Team Create: the teammate's edit is already here when their plugin uploads it.
		table.clear(events)
		one.mine.Teammate = nil
		b.ReplicatedStorage.Shared.Gift.Source = "return 'live'\n"
		sync(two, 2)
		shared.Gift.Source = "return 'live'\n"
		sync(one, 2)
		check("a teammate's live edit is credited to them", #events == 1 and events[1].kind == "shared"
			and events[1].people[1].who == "Teammate" and #events[1].people[1].files == 1)
		one.event = function() end

		make("Folder", "Tools", a.ServerScriptService)
		make("Script", "Admin", a.ServerScriptService.Tools, "print('admin')\n")
		sync(one)
		check("new top-level scripts are pointed out", #one.unshared == 1)
		one:shareRest()
		sync(one, 2)
		sync(two, 2)
		check("and can be shared", b.ServerScriptService.Tools.Admin.Source == "print('admin')\n")

		two:stop()
		local again = open("game", b, { base = base })
		b.ServerScriptService.Tools.Admin.Source = "print('while closed')\n"
		sync(again, 2)
		sync(one, 2)
		check("reopening carries on without a review", a.ServerScriptService.Tools.Admin.Source == "print('while closed')\n")

		-- Coming back after others worked: their edits land before anything uploads.
		local away = { base = nil }
		again:stop()
		away.base = table.clone(again.base)
		a.ServerScriptService.Tools.Admin.Source = "print('teammate, while you were away')\n"
		make("ModuleScript", "Added", shared, "return 'added'\n")
		sync(one, 2)
		b.ReplicatedStorage.Shared.Lib.Part.Source = "return 'my offline edit'\n"
		again = open("game", b, away)
		local order = {}
		again.log = function(text)
			table.insert(order, text)
		end
		sync(again, 3)
		check("coming back receives first", string.find(order[1] or "", "^Received") ~= nil and string.find(order[2] or "", "^Uploaded") ~= nil)
		check("and nobody's work is lost", b.ServerScriptService.Tools.Admin.Source == "print('teammate, while you were away')\n"
			and b.ReplicatedStorage.Shared.Added.Source == "return 'added'\n"
			and b.ReplicatedStorage.Shared.Lib.Part.Source == "return 'my offline edit'\n")
		sync(one, 2)
		check("on either side", shared.Lib.Part.Source == "return 'my offline edit'\n")

		for i = 1, 8 do
			make("ModuleScript", `M{i}`, shared, `return {i}\n`)
		end
		sync(one, 2)
		sync(again, 2)
		for i = 1, 8 do
			shared[`M{i}`]:Destroy()
		end
		sync(one, 2)
		check("many deletes wait for a yes", one.pendingDeletes ~= nil and one.remote["src/ReplicatedStorage/Shared/M1.luau"] ~= nil)
		one:restoreDeletes()
		sync(one, 2)
		check("and can be brought back", shared.M8.Source == "return 8\n")

		make("ModuleScript", "Twin", shared, "return 'a'\n")
		sync(one, 2)
		make("ModuleScript", "Twin", shared, "return 'b'\n")
		sync(one, 2)
		check("ambiguous names are skipped, not deleted", one.remote["src/ReplicatedStorage/Shared/Twin.luau"] ~= nil and next(one.scanned.blocked) ~= nil)

		make("Model", "Rig", shared)
		teammate("game", { ["src/ReplicatedStorage/Shared/Rig.luau"] = "return 1\n", ["src/ReplicatedStorage/Shared/Fine.luau"] = "return 2\n" })
		sync(one, 3)
		check("a file with nowhere to go does not hold up others", shared.Fine.Source == "return 2\n")
		check("and leaves both copies alone", shared.Rig:IsA("Model") or one.remote["src/ReplicatedStorage/Shared/Rig.luau"] ~= nil)

		local before = one.head
		sync(one, 3)
		check("idle means no commits", one.head == before)
	end)

	run("wrong place", function()
		teammate("other", { ["default.project.json"] = '{"name":"x","servePlaceIds":[999],"tree":{"$className":"DataModel","ReplicatedStorage":{"Shared":{"$path":"src"}}}}' })
		local engine = open("other", studio())
		sync(engine)
		check("refuses another game's repository", engine.state == "error")
		local bad = open("game", studio(), { token = "bad" })
		sync(bad)
		check("a bad token is explained", bad.state == "error" and string.find(bad.message, "token") ~= nil)
	end)
	return results
end
