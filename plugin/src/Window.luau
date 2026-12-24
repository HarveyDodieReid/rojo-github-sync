--!strict
-- What the GitHub page says and does, and the loop that drives Engine.
-- Rojo's App calls start() once. The page (StatusPages/GitHub.lua) draws view()
-- with Rojo's own components and redraws when subscribe() tells it to.
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local StudioService = game:GetService("StudioService")

local Engine = require(script.Parent.Engine)
local Card = require(script.Parent.Card)
local GitHub = require(script.Parent.GitHub)
local Team = require(script.Parent.Team)

-- Studio silently drops names with a dot in them, both here and inside saved
-- tables. File paths have dots, so the place's record is saved as JSON text.
local TOKEN_KEY = "GitHubSync_Token"
-- Unpublished places all share id 0, so nothing is remembered for them.
local PLACE_KEY = if game.PlaceId ~= 0 then `GitHubSync_Place_{game.PlaceId}` else nil

export type Hooks = {
	rojoConnected: () -> boolean,
	notify: (text: string) -> (),
	openPage: () -> (),
	windowOpen: () -> boolean,
	quiet: () -> boolean, -- Rojo's "show notifications" setting is off
}

export type Button = { text: string, main: boolean?, onClick: () -> () }
export type Item = {
	id: string,
	kind: "text" | "field" | "box" | "buttons",
	text: string?,
	tone: ("bold" | "dim" | "warn")?,
	key: string?, -- fields: which part of the draft it edits
	hint: string?,
	buttons: { Button }?,
}

local Window = {}
local plugin: any = nil
local hooks: Hooks = { rojoConnected = function() return false end, notify = function() end, openPage = function() end, windowOpen = function() return false end, quiet = function() return true end }

local saved: any = {}
local token = ""
local engine: any = nil
local paused = false
local formError = ""
local activity: { string } = {}
local draft = { link = "", branch = "", token = "" }

local function remember()
	if PLACE_KEY then
		plugin:SetSetting(PLACE_KEY, HttpService:JSONEncode(saved))
	end
end

-- The folder on this computer -------------------------------------------------
-- A plugin cannot write files, so Team Sync (tools/team-sync, started with
-- --studio) does that part and listens here.
local FOLDER_URL = "http://localhost:34871"
local folder: { git: string, link: string, rojo: boolean? }? = nil
local me = ""
local myId: number? = nil

local function callFolder(method: string, path: string): any
	local ok, response = pcall(HttpService.RequestAsync, HttpService, {
		Url = FOLDER_URL .. path,
		Method = method,
		Headers = { ["x-team-sync"] = "studio", ["x-roblox-user"] = me },
		Body = if method == "POST" then "{}" else nil,
	} :: any)
	if not ok or not response.Success then
		return nil
	end
	local decoded, data = pcall(HttpService.JSONDecode, HttpService, response.Body)
	return if decoded then data else nil
end

local function sameRepository(a: string, b: string): boolean
	local first, second = GitHub.parseLink(a), GitHub.parseLink(b)
	return first ~= nil
		and second ~= nil
		and string.lower(first.owner .. "/" .. first.repo) == string.lower(second.owner .. "/" .. second.repo)
end

local render: () -> ()
local asked = ""
local askedHead = ""

local function lookForFolder()
	local found = callFolder("GET", "/status")
	folder = if found and sameRepository(found.link or "", saved.link or "") then found else nil
	if engine and folder then
		engine.mine[folder.git] = true -- edits made in the folder are mine too
	end
end

-- Rojo connected --------------------------------------------------------------
-- A folder is driving Studio, so Team Sync does the uploading. It says which saved
-- scripts GitHub does not have yet, and the ticks in Rojo's pages come from that.

export type Sync = {
	state: "off" | "syncing" | "synced" | "problem",
	text: string,
	checked: boolean, -- false while the newest change has not been asked about yet
	pending: { [string]: boolean }, -- places in the game, like ServerScriptService/Main
	places: { string },
	link: string,
	recent: { string },
}

local function noSync(text: string): Sync
	return { state = "off", text = text, checked = false, pending = {}, places = {}, link = "", recent = {} }
end

local NOT_RUNNING = "Not uploading. Open 'Start Rojo + GitHub' in your project folder"
local sync = noSync("Checking GitHub")
sync.state = "syncing"
local watchers: { [any]: (Sync) -> () } = {}
local changedAt = 0
local misses = 0

local function setSync(new: Sync)
	local same = new.state == sync.state
		and new.text == sync.text
		and new.checked == sync.checked
		and table.concat(new.places, "\n") == table.concat(sync.places, "\n")
	sync = new
	-- Teammates may only connect beside me while my work reaches GitHub
	Team.uploadsTo(if new.link ~= "" then new.link else nil)
	if not same then
		for _, watcher in table.clone(watchers) do
			task.spawn(watcher, new)
		end
	end
end

local function checkSync()
	local began = os.clock()
	local found = callFolder("GET", "/status")
	if not hooks.rojoConnected() then
		return
	end
	if not found then
		misses += 1
		if misses >= 3 then
			setSync(noSync(NOT_RUNNING))
		end
		return
	end
	misses = 0
	if saved.link and saved.link ~= "" and not sameRepository(found.link or "", saved.link) then
		setSync(noSync("This folder uploads to a different repository"))
		return
	elseif not found.pending then
		setSync(noSync("Close and reopen 'Start Rojo + GitHub' to update it"))
		return
	end
	local new: Sync = {
		state = "synced",
		text = "Synced to GitHub",
		checked = began >= changedAt,
		pending = {},
		places = found.pending,
		link = found.link or "",
		recent = found.recent or {},
	}
	for _, place in found.pending do
		new.pending[place] = true
	end
	if found.conflict then
		new.state = "problem"
		new.text = "A teammate changed the same lines. Choose in the Start Rojo + GitHub window"
	elseif #found.pending > 0 and (found.problem or "") ~= "" then
		new.state, new.text = "problem", found.problem
	elseif #found.pending > 0 then
		new.state, new.text = "syncing", `Syncing {#found.pending} script{if #found.pending == 1 then "" else "s"} to GitHub`
	elseif not new.checked then
		new.state, new.text = "syncing", "Checking GitHub"
	end
	setSync(new)
end

--- Connects to a place teammates may be connected to. Returns why not, if it cannot.
function Window.joinTeam(): string?
	return Team.join(function()
		-- `fresh` makes Team Sync fetch and take in their newest work before answering
		local found = callFolder("GET", "/status?fresh=1")
		task.wait(1) -- Rojo needs a moment to read the files that just arrived
		return found
	end, sameRepository)
end

function Window.sync(): Sync
	return sync
end

function Window.onSync(watcher: (Sync) -> ()): () -> ()
	local key = {}
	watchers[key] = watcher
	return function()
		watchers[key] = nil
	end
end

--- True while scripts from the folder are still on their way to GitHub.
function Window.unsent(): boolean
	return sync.state == "syncing" or sync.state == "problem"
end

function Window.scriptStatus(now: Sync, place: string): string
	if now.state == "off" or now.state == "synced" then
		return now.state
	elseif now.pending[place] then
		return now.state
	end
	return if now.checked then "synced" else "syncing"
end

--- Rojo has just put changes from the folder into Studio. Nothing counts as synced
--- until Team Sync has been asked again after this moment.
function Window.folderChanged()
	changedAt = os.clock()
	if sync.state ~= "off" then
		local new = table.clone(sync)
		new.checked = false
		if new.state == "synced" then
			new.state, new.text = "syncing", "Checking GitHub"
		end
		setSync(new)
	end
end

-- The card -------------------------------------------------------------------

local function plural(count: number): string
	return `{count} script{if count == 1 then "" else "s"}`
end

local function myself(): { Card.Person }
	return { { name = if me ~= "" then me else "You", id = myId } }
end

local function describe(people: { any }): ({ Card.Person }, string, { string })
	local faces, files, seen = {}, {}, {}
	for _, person in people do
		table.insert(faces, if person.who == me then myself()[1] else { name = person.who, roblox = person.roblox } :: any)
		for _, line in person.files do
			if not seen[line] then
				seen[line] = true
				table.insert(files, line)
			end
		end
	end
	local name = if people[1].who == me then "You" else people[1].who
	if #people == 2 then
		name ..= ` and {people[2].who}`
	elseif #people > 2 then
		name ..= ` and {#people - 1} others`
	end
	return faces, name, files
end

local function show(model: any)
	if not hooks.quiet() then
		Card.show(model)
	end
end

-- Finishes a card. The PC tick waits until the folder says it has the commit.
local function finish(model: any, head: string?)
	local place = if model.key == "upload" then "GitHub" else "Studio"
	if model.key == "shared" then
		place = "GitHub"
	end
	model.studio, model.github = "done", "done"
	if not folder or not head then
		model.pc, model.status, model.hold = "off", `Successfully synced to {place}`, 7
		show(model)
		return
	end
	model.pc, model.status = "busy", "Updating the folder on your PC"
	show(model)
	task.spawn(function()
		local result: any = nil
		for _ = 1, 20 do
			result = callFolder("GET", `/status?has={head}`)
			if not result or result.has or result.conflict then
				break
			end
			task.wait(1)
		end
		model = table.clone(model)
		if result and result.has then
			model.pc, model.status, model.hold = "done", `Synced to {place} and your PC`, 7
		elseif result and result.conflict then
			model.pc, model.status, model.hold = "warn", "Your PC folder needs a choice: see its window", 15
		else
			model.pc, model.status, model.hold = "warn", `Synced to {place}. Your PC has not updated yet`, 10
		end
		Card.update(model)
	end)
end

local function onEvent(event: any)
	if event.kind == "uploading" or event.kind == "uploaded" then
		local model = {
			key = "upload",
			people = myself(),
			title = `You changed {plural(#event.files)}`,
			status = "Uploading to GitHub",
			files = event.files,
			studio = "done",
			github = "busy",
			pc = if folder then "idle" else "off",
			from = "studio",
		}
		if event.kind == "uploaded" then
			finish(model, event.head)
		else
			show(model)
		end
	elseif event.kind == "stalled" then
		Card.hide("upload") -- it is retried, and a lasting problem shows on the page
	elseif event.kind == "received" then
		local people, name, files = myself(), nil, event.files
		if event.people and #event.people > 0 then
			people, name = describe(event.people)
		end
		finish({
			key = "incoming",
			people = people,
			title = if name then `{name} changed {plural(#files)}` else `Got {plural(#files)} from GitHub`,
			files = files,
			from = "github",
		}, event.head)
	elseif event.kind == "shared" then
		-- Team Create: the edit was already here, and whoever's plugin was first
		-- uploaded it, so this says who synced rather than who typed.
		local people, name, files = describe(event.people)
		finish({
			key = "shared",
			people = people,
			title = `{name} synced {plural(#files)}`,
			files = files,
			from = "studio",
		}, event.head)
	end
end

local function showConnecting(status: string)
	show({
		key = "connect",
		people = myself(),
		title = "Connecting to GitHub",
		status = status,
		studio = "done",
		github = "busy",
		pc = "idle",
		from = "studio",
	})
end

-- Keeps the connecting card honest as the first pass succeeds or fails.
local function followConnection()
	local latest = Card.latest()
	if not latest or latest.key ~= "connect" or latest.hold then
		return
	end
	if engine.state == "connecting" then
		showConnecting(engine.message)
	elseif engine.state == "error" then
		Card.hide("connect")
	else
		show({
			key = "connect",
			people = myself(),
			title = "Connected to GitHub",
			status = if engine.state == "review" then "Check the first sync on the GitHub page" else (string.gsub(saved.link, "^https?://", "")),
			studio = "done",
			github = "done",
			pc = if folder then "done" else "off",
			from = "studio",
			hold = 6,
		})
	end
end

local function syncNow(always: boolean?)
	if engine then
		local latest = Card.latest()
		if engine.incoming and latest and latest.key == "incoming" then
			local people, name, files = describe(engine.incoming.people)
			show({
				key = "incoming",
				people = people,
				title = `{name} changed {plural(#files)}`,
				status = "Syncing",
				files = files,
				studio = "busy",
				github = "done",
				pc = if folder then "busy" else "off",
				from = "github",
			})
		end
		engine:accept(always)
		if folder then
			task.spawn(callFolder, "POST", if always then "/sync?always=1" else "/sync")
		end
		render()
	end
end

-- The page may be closed when a choice is needed, so say it in Studio too.
local function askForAttention()
	local text = ""
	local incoming = engine.incoming
	if incoming and engine.message ~= "Syncing" then
		if askedHead ~= incoming.head then
			askedHead = incoming.head
			if hooks.windowOpen() then
				hooks.openPage() -- ask in the window that is already open
			end
			local people, name, files = describe(incoming.people)
			show({
				key = "incoming",
				people = people,
				title = `{name} changed {plural(#files)}`,
				status = if folder then "Sync to your Studio and your PC?" else "Sync to your Studio?",
				files = files,
				studio = "idle",
				github = "done",
				pc = if folder then "idle" else "off",
				from = "github",
				buttons = {
					{ text = "View", only = "corner", onClick = hooks.openPage },
					{ text = "Always", only = "page", onClick = function() syncNow(true) end },
					{ text = "Sync", main = true, onClick = function() syncNow() end },
				},
			})
		end
	elseif not incoming and askedHead ~= "" then
		askedHead = ""
		local latest = Card.latest()
		if latest and latest.key == "incoming" and not latest.hold and latest.studio ~= "done" then
			Card.hide("incoming") -- it needed a choice, or there was nothing left to bring in
		end
	end
	if engine.state == "error" then
		text = `GitHub sync stopped: {engine.message}`
	elseif engine.state == "review" then
		text = "GitHub sync is ready. Open Rojo > GitHub to check the first sync."
	elseif engine.pendingDeletes then
		text = "GitHub sync is waiting: many scripts would be deleted. Open Rojo > GitHub."
	elseif #engine.conflicts > 0 then
		text = `{#engine.conflicts} script(s) were changed here and on GitHub. Open Rojo > GitHub to choose.`
	end
	if text ~= asked then
		asked = text
		hooks.notify(text) -- an empty text takes the last popup away
	end
end

local function connect()
	local link = GitHub.parseLink(draft.link)
	if draft.token ~= "" then
		token = string.gsub(draft.token, "%s", "")
	end
	if not link then
		formError = "Paste a link like https://github.com/name/game"
	elseif token == "" then
		formError = "Paste a GitHub token first"
	else
		formError = ""
		local branch = string.gsub(draft.branch, "%s", "")
		-- What both sides last agreed on only applies to the same repository.
		local same = saved.link == draft.link and saved.branch == branch
		saved = { link = draft.link, branch = branch, base = if same then saved.base else nil, synced = if same then saved.synced else nil, on = true }
		draft.token = ""
		paused = false
		engine = Engine.new({
			link = link,
			token = token,
			branch = if branch ~= "" then branch else nil,
			base = saved.base,
			synced = saved.synced,
			save = function(base, synced)
				saved.base, saved.synced = base, synced
				plugin:SetSetting(TOKEN_KEY, token)
				remember()
			end,
			changed = function()
				followConnection()
				askForAttention()
				render()
			end,
			log = function(text)
				table.insert(activity, 1, `{os.date("%H:%M")}  {text}`)
				activity[13] = nil
			end,
			event = onEvent,
		})
		if me ~= "" then
			engine.api.user = me
			engine.mine[me] = true
		end
		if not hooks.rojoConnected() then
			showConnecting("Checking your repository")
		end
		task.spawn(lookForFolder)
	end
	render()
end

local function stop()
	if engine then
		engine:stop()
		engine = nil
	end
	askedHead = ""
	Card.destroy()
	saved.on = false
	remember()
	render()
end

-- Page -----------------------------------------------------------------------

local items: { Item } = {}

local function text(id: string, value: string, tone: any)
	table.insert(items, { id = id, kind = "text", text = value, tone = tone })
end

local function field(key: string, title: string, hint: string)
	text(`{key}Title`, title)
	table.insert(items, { id = `{key}Field`, kind = "field", key = key, text = (draft :: any)[key], hint = hint })
end

local function buttons(id: string, list: { Button })
	table.insert(items, { id = id, kind = "buttons", buttons = list })
end

local function box(id: string, title: string, lines: { string })
	if #lines == 0 then
		return
	end
	local shown = table.move(lines, 1, math.min(8, #lines), 1, {})
	for index, line in shown do
		shown[index] = string.gsub(string.gsub(line, "^src/", ""), "^(%l+  )src/", "%1")
	end
	if #lines > 8 then
		table.insert(shown, `and {#lines - 8} more`)
	end
	text(`{id}Title`, title)
	table.insert(items, { id = id, kind = "box", text = table.concat(shown, "\n") })
end

local function drawForm()
	field("link", "Repository link", "https://github.com/name/game")
	field("token", "Your GitHub token", if token ~= "" then "Saved. Leave empty to keep it" else "github_pat_...")
	text(
		"tokenHelp",
		"Your repository: github.com/settings/personal-access-tokens/new, only this repository, Contents set to Read and write.\n\nSomeone else's repository: github.com/settings/tokens/new, with repo ticked. Never share a token.",
		"dim"
	)
	field("branch", "Branch (optional)", "main")
	if formError ~= "" then
		text("formError", formError, "warn")
	end
	buttons("connect", { { text = "Connect", main = true, onClick = connect } })
end

local function drawReview()
	local review = engine.review
	local function answer(choice: string?)
		return function()
			engine:approve(choice)
			render()
		end
	end
	text("reviewHelp", "Nothing has changed yet. Syncing will do this:")
	box("up", `Upload {#review.up} to GitHub`, review.up)
	box("down", `Add {#review.down} to Studio`, review.down)
	box("both", `{#review.both} are different in each place`, review.both)
	if #review.both > 0 then
		text("bothHelp", "Which version of the different ones should everyone get?")
		buttons("answer", {
			{ text = "Use Studio's", onClick = answer("mine") },
			{ text = "Use GitHub's", onClick = answer("theirs") },
		})
	else
		buttons("answer", { { text = "Start syncing", main = true, onClick = answer(nil) } })
	end
end

local function drawIncoming()
	for index, person in engine.incoming.people do
		box(`person{index}`, `{person.who} changed {#person.files}`, person.files)
	end
	text(
		"incomingHelp",
		if folder
			then "Sync updates your Studio and the folder on this PC. Your own edits upload after that."
			else "Sync updates your Studio. Your own edits upload after that. To update a folder on this PC too, start Team Sync with --studio.",
		"dim"
	)
	buttons("incomingAnswer", {
		{ text = "Always sync", onClick = function() syncNow(true) end },
		{ text = "Sync", main = true, onClick = function() syncNow() end },
	})
end

local function drawRunning()
	if engine.incoming then
		local latest = Card.latest()
		if latest and latest.key == "incoming" and latest.buttons and #(latest.files or {}) <= 5 then
			return -- the card on this page already lists them and asks
		end
		drawIncoming()
		return
	end
	local deletes = engine.pendingDeletes
	if deletes then
		text(
			"deletes",
			`{deletes.studio} scripts were deleted on GitHub and {deletes.github} in Studio. Delete them on the other side too?`,
			"warn"
		)
		buttons("deletesAnswer", {
			{ text = "Delete them", onClick = function() engine:allowDeletes() end },
			{ text = "Bring them back", main = true, onClick = function() engine:restoreDeletes() end },
		})
	end
	for _, path in engine.conflicts do
		local function keep(choice: string)
			return function()
				engine:choose(path, choice)
			end
		end
		text(`clash {path}`, `{string.match(path, "([^/]+)$")} was changed here and on GitHub`, "warn")
		buttons(`keep {path}`, {
			{ text = "Keep Studio's", onClick = keep("mine") },
			{ text = "Keep GitHub's", onClick = keep("theirs") },
		})
	end
	if #engine.unshared > 0 then
		local names = {}
		for _, item in engine.unshared do
			table.insert(names, table.concat(item.segments, "/"))
		end
		box("unshared", "Not shared yet", names)
		buttons("share", { { text = "Share these too", onClick = function() engine:shareRest() end } })
	end
	local skipped = {}
	for path, reason in engine.scanned and engine.scanned.blocked or {} do
		table.insert(skipped, `{path}: {reason}`)
	end
	for path, reason in engine.notices do
		table.insert(skipped, `{path}: {reason}`)
	end
	table.sort(skipped)
	box("skipped", "Cannot be synced", skipped)
	box("activity", "Recent", activity)
end

local function drawConnected()
	text("status", sync.text, if sync.state == "off" or sync.state == "problem" then "warn" else "bold")
	if sync.link ~= "" then
		text("repository", (string.gsub(string.gsub(sync.link, "^https?://", ""), "%.git$", "")), "dim")
	end
	box("pending", "Not on GitHub yet", sync.places)
	box("activity", "Recent", sync.recent)
	text("connectedHelp", "Rojo is connected, so scripts you save in your folder go to Studio and GitHub.", "dim")
end

local listener: (() -> ())? = nil
local drawn = ""

function render()
	items = {}
	if hooks.rojoConnected() then
		drawConnected()
	elseif not engine then
		drawForm()
	else
		text("status", if paused then "Paused" else engine.message, if engine.state == "error" then "warn" else "bold")
		text("repository", (string.gsub(saved.link, "^https?://", "")), "dim")
		local last: { Button } = {
			{ text = if engine.state == "error" then "Back" else "Disconnect", onClick = stop },
		}
		if engine.state == "review" then
			drawReview()
		elseif engine.state == "running" then
			drawRunning()
			table.insert(last, 1, {
				text = if paused then "Resume" else "Pause",
				onClick = function()
					paused = not paused
					render()
				end,
			})
		end
		buttons("session", last)
	end
	-- The loop calls this every second; only redraw when something reads differently.
	local parts = {}
	for _, item in items do
		table.insert(parts, item.id .. (item.text or ""))
		for _, button in item.buttons or {} do
			table.insert(parts, button.text)
		end
	end
	local now = table.concat(parts, "\n")
	if now ~= drawn then
		drawn = now
		if listener then
			listener()
		end
	end
end

function Window.view(): { Item }
	return items
end

--- Records typing in a field. Does not redraw, so the cursor stays put.
function Window.type(key: string, value: string)
	(draft :: any)[key] = value
end

--- The page gives the card a place to sit, and nil when it closes.
Window.setCardHost = Card.setHost

function Window.subscribe(callback: (() -> ())?)
	listener = callback
end

--- True when this place is set to sync with GitHub, even while paused or offline.
function Window.isOn(): boolean
	return engine ~= nil or saved.on == true
end

--- Rojo has started sending a folder to Studio. GitHub sync here waits until it
--- disconnects (see the loop in start), and Team Sync uploads the folder instead.
function Window.rojoStarted()
	misses = 0
	sync = noSync("Checking GitHub")
	sync.state = "syncing"
	Window.folderChanged()
	render()
	if not Window.isOn() then
		return
	end
	askedHead = ""
	Card.destroy()
	task.spawn(function()
		lookForFolder()
		hooks.notify(
			if folder
				then "Your folder now updates Studio and GitHub."
				else "Your folder now updates Studio, but NOT GitHub. To do both, stop 'rojo serve' and start Team Sync (tools/team-sync) instead."
		)
	end)
end

function Window.start(owner: any, given: Hooks)
	if RunService:IsRunning() or not RunService:IsEdit() then
		return -- playtests use a copy of the game; only sync the real one
	end
	plugin, hooks = owner, given
	local record = PLACE_KEY and plugin:GetSetting(PLACE_KEY)
	if type(record) == "string" then
		local ok, decoded = pcall(HttpService.JSONDecode, HttpService, record)
		saved = if ok and type(decoded) == "table" then decoded else {}
	end
	token = plugin:GetSetting(TOKEN_KEY) or ""
	draft.link, draft.branch = saved.link or "", saved.branch or ""
	saved.on = saved.on and token ~= ""
	render()

	local running = true
	plugin.Unloading:Connect(function()
		running = false
		Card.destroy()
		if engine then
			engine:stop()
		end
	end)
	task.spawn(function()
		if not game:IsLoaded() then
			game.Loaded:Wait() -- a half-loaded place would look like deleted scripts
		end
		local ok, name = pcall(function()
			myId = StudioService:GetUserId()
			return Players:GetNameFromUserIdAsync(myId :: number)
		end)
		me = if ok then name else ""
		if saved.on and not engine then
			connect()
		end
		task.spawn(function()
			while running do
				if engine and not paused and not hooks.rojoConnected() then
					lookForFolder()
				end
				task.wait(10)
			end
		end)
		task.spawn(function()
			local wasConnected = false
			while running do
				local connected = hooks.rojoConnected()
				if connected then
					checkSync()
				end
				if connected or wasConnected then
					render()
				end
				wasConnected = connected
				task.wait(if connected and sync.state ~= "syncing" then 2 else 0.7)
			end
		end)
		while running do
			if engine and not paused and not hooks.rojoConnected() then
				engine:step()
			end
			task.wait(1)
		end
	end)
end

return Window
