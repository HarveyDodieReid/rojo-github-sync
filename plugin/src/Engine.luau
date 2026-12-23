--!strict
-- Decides, file by file, whether Studio or GitHub has the newer version.
--
-- `base` remembers the version both sides last agreed on, as { r, l }: its hash
-- on GitHub and in Studio. (They can differ if Studio changes line endings.)
local ChangeHistoryService = game:GetService("ChangeHistoryService")

local Git = require(script.Parent.Git)
local GitHub = require(script.Parent.GitHub)
local Project = require(script.Parent.Project)
local Tree = require(script.Parent.Tree)

local Engine = {}
Engine.__index = Engine

local SETTLE = 3 -- seconds without edits before uploading
local POLL = 6 -- seconds between looks at GitHub
local MANY_DELETES = 5 -- more than this at once needs a yes

-- What just happened, for the card. `people` is who made changes that arrived;
-- "shared" means Studio already had them, as in Team Create.
export type Event = {
	kind: "uploading" | "uploaded" | "stalled" | "received" | "shared",
	files: { string }?,
	people: { any }?,
	head: string?,
}

export type Options = {
	link: any,
	token: string,
	branch: string?,
	root: Instance?,
	placeId: number?,
	base: { [string]: any }?,
	synced: string?, -- the last commit this Studio was fully level with
	save: ((base: { [string]: any }, synced: string?) -> ())?,
	changed: (() -> ())?,
	log: ((text: string) -> ())?,
	event: ((event: Event) -> ())?,
}

function Engine.new(options: Options)
	return setmetatable({
		root = options.root or game,
		placeId = options.placeId or game.PlaceId,
		api = GitHub.new(options.link, options.token),
		branch = options.branch,
		base = options.base or {},
		firstTime = options.base == nil,
		save = options.save or function() end,
		changed = options.changed or function() end,
		log = options.log or function() end,
		event = options.event or function() end,
		matched = {}, -- paths a teammate uploaded that Studio already had
		seen = {},
		synced = options.synced,
		mine = {}, -- names whose changes need no question
		acceptAll = false,
		incoming = nil,
		unwritable = {}, -- path -> GitHub hash Studio refused
		choices = {},
		state = "connecting", -- connecting, review, running, error
		message = "Connecting to GitHub",
		conflicts = {},
		notices = {},
		unshared = {},
		pendingDeletes = nil,
		lastFetch = 0,
		lastEdit = 0,
		retryAt = 0,
	}, Engine)
end

local function shortNames(paths: { string }): string
	local names = {}
	for _, path in paths do
		table.insert(names, (string.match(path, "([^/]+)$")))
	end
	table.sort(names)
	local text = table.concat(names, ", ", 1, math.min(3, #names))
	return if #names > 3 then `{text} and {#names - 3} more` else text
end

function Engine.loadProject(self: any)
	local text = self.api:blob(self.remoteAll[Project.FILE])
	local project = Project.parse(text)
	if project.placeIds and not table.find(project.placeIds, self.placeId) then
		error({ status = 401, message = "This repository belongs to a different Roblox place." }, 0)
	end
	if self.tree then
		self.tree:destroy()
	end
	self.project = project
	self.projectSha = self.remoteAll[Project.FILE]
	self.tree = Tree.new(self.root, project)
end

--- Gets GitHub's current files. Cheap when nothing has changed.
function Engine.fetch(self: any)
	self.lastFetch = os.clock()
	local head = self.api:head(self.branch)
	if not head then
		error({ status = 1, message = "The repository is empty." }, 0)
	end
	if head ~= self.head then
		local treeSha, files = self.api:tree(head)
		if not files[Project.FILE] then
			error({ status = 1, message = `The repository has no {Project.FILE}.` }, 0)
		end
		self.treeSha, self.remoteAll = treeSha, files
		if files[Project.FILE] ~= self.projectSha then
			self:loadProject()
		end
		self.remote = {}
		for path, sha in files do
			if self.tree:locate(path) then
				self.remote[path] = sha
			end
		end
		self.head = head
	end
end

function Engine.connect(self: any)
	local info = self.api:info()
	if info.permissions and not info.permissions.push then
		error({ status = 401, message = "This token can read the repository but not write to it." }, 0)
	end
	self.branch = self.branch or info.default_branch
	if not self.api:head(self.branch) then
		-- Brand new repository: describe this game in it first.
		local raw = Project.blank(if self.root == game then game.Name else "Game")
		local blank = Project.parse(Project.encode(raw))
		self:addShares(raw, blank)
		self.api:createFirstFile(self.branch, Project.FILE, Project.encode(raw) .. "\n")
	end
	self:fetch()
end

function Engine.addShares(self: any, raw: any, project: any)
	local naming = Tree.new(self.root, project)
	Project.share(raw, Project.unshared(self.root, project), function(instance, base)
		local suffix = naming:suffix(instance)
		return suffix and `{base}{suffix}.luau`
	end)
end

--- Looks at the scripts in Studio and notes what changed since last time.
function Engine.look(self: any)
	local scan = self.tree:scan(self.remote)
	local now = {}
	for path, instance in scan.files do
		now[path] = self.tree:sha(instance)
	end
	local before = self.localShas
	if before then
		for path, sha in now do
			if before[path] ~= sha then
				self.lastEdit = os.clock()
			end
		end
		for path in before do
			if not now[path] then
				self.lastEdit = os.clock()
			end
		end
	end
	for path, sha in now do
		self.seen[path] = self.seen[path] or {}
		self.seen[path][sha] = true
	end
	self.scanned, self.localShas = scan, now
end

function Engine.agree(self: any, path: string, remote: string?, here: string?)
	self.base[path] = if remote then { r = remote, l = here } else nil
	self.seen[path] = nil
	self.choices[path] = nil
	self.notices[path] = nil
	self.dirty = true
end

local function isBlocked(path: string, blocked: { [string]: string }): boolean
	for base in blocked do
		if string.sub(path, 1, #base) == base and string.find(string.sub(path, #base + 1), "^[%./]") then
			return true
		end
	end
	return false
end

--- Sorts every file into upload, download or both-changed.
function Engine.compare(self: any)
	local up, down, both = {}, {}, {}
	local all = {}
	for _, set in { self.localShas, self.remote, self.base } do
		for path in set do
			all[path] = true
		end
	end
	for path in all do
		-- Leave a file Studio refused alone until GitHub has another version.
		local refused = self.unwritable[path] and self.unwritable[path] == self.remote[path]
		if refused or isBlocked(path, self.scanned.blocked) then
			continue
		end
		local here, there = self.localShas[path], self.remote[path]
		local base = self.base[path] or {}
		if here == there then
			if base.r ~= there or base.l ~= here then
				if not self.firstTime and base.r ~= there then
					self.matched[path] = true
				end
				self:agree(path, there, here)
			end
			continue
		end
		local hereChanged, thereChanged = here ~= base.l, there ~= base.r
		if hereChanged and thereChanged and there and self.seen[path] and self.seen[path][there] then
			-- In Team Create a teammate's plugin uploads the same edits. GitHub
			-- holding a version this Studio already moved on from is no clash.
			thereChanged = false
		end
		if hereChanged and thereChanged then
			local choice = self.choices[path]
			if choice == "mine" then
				table.insert(up, path)
			elseif choice == "theirs" then
				table.insert(down, path)
			else
				table.insert(both, path)
			end
		elseif hereChanged then
			table.insert(up, path)
		elseif thereChanged then
			table.insert(down, path)
		end
	end
	table.sort(up)
	table.sort(down)
	table.sort(both)
	return up, down, both
end

function Engine.edit(self: any, action: () -> ())
	local recording = if self.root == game then ChangeHistoryService:TryBeginRecording("GitHub sync") else nil
	local ok, problem = pcall(action)
	if recording then
		ChangeHistoryService:FinishRecording(recording, Enum.FinishRecordingOperation.Commit)
	end
	if not ok then
		error(problem, 0)
	end
end

function Engine.line(_: any, path: string, before: string?, after: string?): string
	return `{if not after then "deleted" elseif not before then "new" else "changed"}  {path}`
end

--- Before "keep the GitHub version" replaces work, saves it on a backup branch.
function Engine.backUp(self: any, paths: { string })
	local entries, names = {}, {}
	for _, path in paths do
		local instance = self.scanned.files[path] :: any
		if self.choices[path] == "theirs" and instance then
			table.insert(entries, GitHub.entry(path, instance.Source))
			table.insert(names, path)
		end
	end
	if #entries > 0 then
		local branch = `studio-backup/{os.date("!%Y-%m-%d-%H%M%S")}-{math.random(1000, 9999)}`
		self.api:backup(branch, self.head, self.treeSha, entries)
		self.log(`Saved your {shortNames(names)} on branch {branch}`)
	end
end

function Engine.download(self: any, paths: { string })
	local contents, failed, running = {}, nil, 0
	for _, path in paths do
		local sha = self.remote[path]
		if sha then
			while running >= 8 do
				task.wait()
			end
			running += 1
			task.spawn(function()
				local ok, result = pcall(self.api.blob, self.api, sha)
				if ok then
					contents[path] = result
				else
					failed = result
				end
				running -= 1
			end)
		end
	end
	while running > 0 do
		task.wait()
	end
	if failed then
		error(failed, 0)
	end

	self:backUp(paths)

	local written, removals, done = {}, {}, {}
	local lines = {}
	for _, path in paths do
		lines[path] = self:line(path, self.localShas[path], self.remote[path])
	end
	self:edit(function()
		for _, path in paths do
			if self.remote[path] then
				local ok, target = pcall(self.tree.write, self.tree, path, contents[path], self.localShas[path])
				if not ok then
					local problem = target :: any
					self.notices[path] = if type(problem) == "table" then problem.message else tostring(problem)
					self.unwritable[path] = self.remote[path]
				elseif target then
					self.notices[path], self.unwritable[path] = nil, nil
					written[target] = true
					self:agree(path, self.remote[path], Git.blobSha(target.Source))
					table.insert(done, path)
				end
			else
				table.insert(removals, path)
			end
		end
		-- Deepest first, and a folder's own script after the scripts inside it.
		table.sort(removals, function(a, b)
			local function rank(path)
				local depth = select(2, string.gsub(path, "/", ""))
				return depth * 2 + (if string.find(path, "/init[%.%a]*$") then 0 else 1)
			end
			return rank(a) > rank(b)
		end)
		for _, path in removals do
			local instance = self.scanned.files[path]
			if not instance or Git.blobSha((instance :: any).Source) == self.localShas[path] then
				self.tree:remove(path, written)
				self:agree(path, nil, nil)
				table.insert(done, path)
			end
		end
	end)
	if #done > 0 then
		self.log(`Received {shortNames(done)}`)
		local files = {}
		for _, path in done do
			table.insert(files, lines[path])
		end
		self.event({ kind = "received", files = files, people = self.arriving, head = self.head })
	end
end

function Engine.upload(self: any, paths: { string })
	local entries, sent = {}, {}
	for _, path in paths do
		local instance = self.scanned.files[path] :: any
		if not instance then
			table.insert(entries, GitHub.entry(path, nil))
			table.insert(sent, { path = path })
			continue
		end
		local source = instance.Source
		if not utf8.len(source) then
			self.notices[path] = "it has characters GitHub cannot store as text"
			continue
		end
		local entry = GitHub.entry(path, source)
		if #entry > GitHub.MAX_ENTRY then
			self.notices[path] = "it is over Roblox's 1 MB upload limit"
			continue
		end
		self.notices[path] = nil
		table.insert(entries, entry)
		table.insert(sent, { path = path, sha = Git.blobSha(source) })
	end
	if #entries == 0 then
		return
	end
	local names, files = {}, {}
	for _, item in sent do
		table.insert(names, item.path)
		table.insert(files, self:line(item.path, self.remote[item.path], item.sha))
	end
	self.event({ kind = "uploading", files = files })
	local ok, commit, treeSha = pcall(function()
		return self.api:commit(self.branch, self.head, self.treeSha, entries, `Studio: {shortNames(names)}`)
	end)
	if not ok then
		self.event({ kind = "stalled" })
		local problem = commit :: any
		if type(problem) == "table" and problem.status == 422 then
			self.lastFetch = 0 -- a teammate uploaded first; look again
			return
		end
		error(problem, 0)
	end
	if self.accepted == self.head then
		self.accepted = commit
	end
	self.head, self.treeSha = commit, treeSha
	for _, item in sent do
		self.remote[item.path] = item.sha
		self.remoteAll[item.path] = item.sha
		self:agree(item.path, item.sha, item.sha)
	end
	self.log(`Uploaded {shortNames(names)}`)
	self.event({ kind = "uploaded", files = files, head = commit })
end

--- Combines edits to separate parts of a script. Returns what is left to ask about.
function Engine.combine(self: any, paths: { string }): { string }
	local clashes = {}
	for _, path in paths do
		local instance = self.scanned.files[path] :: any
		local base, there = self.base[path], self.remote[path]
		local merged = nil
		if instance and base and there then
			local theirs = self.api:blob(there)
			merged = Git.merge(self.api:blob(base.r), instance.Source, theirs)
		end
		if merged then
			self:edit(function()
				if self.tree:write(path, merged, self.localShas[path]) then
					self:agree(path, there, there) -- the merged text now uploads as an edit
					self.log(`Combined two edits of {shortNames({ path })}`)
				end
			end)
		else
			table.insert(clashes, path)
		end
	end
	return clashes
end

--- Works out who changed these files since this Studio was last level.
function Engine.whoChanged(self: any, paths: { string }): { any }
	local waiting = {}
	for _, path in paths do
		waiting[path] = true
	end
	local people, order, roblox = {}, {}, {}
	local function note(who: string, path: string)
		if not people[who] then
			people[who] = {}
			table.insert(order, who)
		end
		table.insert(people[who], self:line(path, self.localShas[path], self.remote[path]))
	end
	local ok, changes = pcall(function()
		return if self.synced then self.api:changes(self.synced, self.head) else {}
	end)
	local claimed = {}
	for _, change in if ok then changes else {} do
		roblox[change.who] = roblox[change.who] or change.roblox
		for _, path in change.files do
			if waiting[path] and not (claimed[path] and claimed[path][change.who]) then
				claimed[path] = claimed[path] or {}
				claimed[path][change.who] = true
				note(change.who, path)
			end
		end
	end
	for _, path in paths do
		if not claimed[path] then
			note("Someone", path)
		end
	end
	local list = {}
	for _, who in order do
		table.sort(people[who])
		table.insert(list, { who = who, roblox = roblox[who], files = people[who], mine = self.mine[who] == true })
	end
	return list
end

--- Fills `incoming` for the changes that are waiting, once per new commit.
function Engine.describe(self: any, paths: { string })
	if self.incoming and self.incoming.head == self.head then
		return
	end
	local list, onlyMine = self:whoChanged(paths), true
	for _, person in list do
		onlyMine = onlyMine and person.mine
	end
	self.incoming = { head = self.head, people = list, onlyMine = onlyMine }
end

--- Says yes to the changes being shown. `always` stops asking until Studio closes.
function Engine.accept(self: any, always: boolean?)
	if self.incoming then
		self.accepted = self.incoming.head
	end
	self.acceptAll = self.acceptAll or always == true
	self.message = "Syncing"
end

local function countDeletes(paths: { string }, source: { [string]: any }): number
	local total = 0
	for _, path in paths do
		if not source[path] then
			total += 1
		end
	end
	return total
end

function Engine.pass(self: any)
	if not self.head then
		self:connect()
	end
	self:look()
	local up, down, both = self:compare()
	local settled = os.clock() - self.lastEdit >= SETTLE
	local waiting = settled and #up > 0 and self.state == "running"
	-- Always look again before acting: another plugin may have just uploaded.
	if waiting or os.clock() - self.lastFetch >= POLL then
		self:fetch()
		self:look()
		up, down, both = self:compare()
	end

	self.unshared = Project.unshared(self.root, self.project)
	self.conflicts = both
	if self.firstTime and #up + #down + #both == 0 then
		self.approved = true
	end
	if self.stopped then
		return
	end
	if self.firstTime and not self.approved then
		self.state = "review"
		self.review = { up = up, down = down, both = both }
		self.message = "Check before the first sync"
		return
	end
	if self.firstTime then
		self.accepted = self.accepted or self.head -- the review already showed these
	end
	self.review = nil
	self.state = "running"

	-- Other people's work comes in first, and only after a yes. Nothing is
	-- uploaded while it waits, so newer work is never covered by older.
	if #down + #both > 0 and self.accepted ~= self.head then
		local paths = table.move(both, 1, #both, #down + 1, table.clone(down))
		self:describe(paths)
		if not self.incoming.onlyMine and not self.acceptAll then
			self.conflicts = {}
			self.message = "New changes to sync"
			return
		end
	end
	if self.incoming then
		self.arriving = self.incoming.people
	end
	self.incoming = nil

	local downDeletes, upDeletes = countDeletes(down, self.remote), countDeletes(up, self.localShas)
	if not self.deletesOk and (downDeletes > MANY_DELETES or upDeletes > MANY_DELETES) then
		self.pendingDeletes = { studio = downDeletes, github = upDeletes }
		self.message = "Waiting for you: many scripts would be deleted"
		return
	end
	self.pendingDeletes = nil

	if #down > 0 then
		self:download(down)
	elseif next(self.matched) and #both == 0 then
		local paths = {}
		for path in self.matched do
			table.insert(paths, path)
		end
		local others = {}
		for _, person in self:whoChanged(paths) do
			if not person.mine and person.who ~= "Someone" then
				table.insert(others, person)
			end
		end
		if #others > 0 then
			self.event({ kind = "shared", people = others, head = self.head })
		end
	end
	self.arriving = nil
	self.matched = {}
	if settled and not self.stopped then
		self.conflicts = self:combine(both)
		local ready = {}
		for _, path in up do
			-- A file that can never be sent should not be retried all the time.
			if not self.notices[path] or self.noticeSha[path] ~= self.localShas[path] then
				table.insert(ready, path)
			end
		end
		if #ready > 0 then
			self:upload(ready)
			for _, path in ready do
				self.noticeSha[path] = self.localShas[path]
			end
		end
		self.deletesOk = false
	end
	if settled and #self.conflicts == 0 and self.synced ~= self.head then
		self.synced = self.head
		self.dirty = true
	end
	if self.dirty then
		self.dirty = false
		self.firstTime = false
		self.save(self.base, self.synced)
	end
	self.message = if #self.conflicts > 0
		then "Some scripts need your choice"
		elseif not settled and #up > 0 then "Waiting for typing to stop"
		else "Up to date"
end

--- Runs one pass and turns failures into a message and a retry time.
function Engine.step(self: any)
	if self.busy or os.clock() < self.retryAt or self.state == "error" then
		return
	end
	self.busy = true
	self.noticeSha = self.noticeSha or {}
	local ok, problem = pcall(self.pass, self)
	self.busy = false
	if not ok then
		local info = if type(problem) == "table" then problem else { status = -1, message = tostring(problem) }
		self.message = info.message
		if info.status == 401 or info.status == 404 then
			self.state = "error"
			if info.status == 404 then
				self.message = "GitHub cannot find that repository or branch. Check the link, and that the token has access to it."
			elseif info.message == "Bad credentials" then
				self.message = "GitHub did not accept the token. It may be wrong or expired."
			end
		else
			self.retryAt = os.clock() + math.clamp(info.wait or 15, 5, 3600)
		end
	end
	if not self.stopped then
		self.changed()
	end
end

--- Answers the first-time review. `choice` settles scripts that differ.
function Engine.approve(self: any, choice: string?)
	for _, path in self.review and self.review.both or {} do
		self.choices[path] = choice
	end
	self.approved = true
	self.state = "running"
	self.message = "Syncing"
end

function Engine.choose(self: any, path: string, choice: string)
	self.choices[path] = choice
end

function Engine.allowDeletes(self: any)
	self.deletesOk = true
end

--- Undoes a surprising mass delete by treating the missing files as new again.
function Engine.restoreDeletes(self: any)
	for path in table.clone(self.base) do
		if not self.localShas[path] or not self.remote[path] then
			self.base[path] = nil
			self.seen[path] = nil
		end
	end
	self.pendingDeletes = nil
end

--- Adds scripts outside the shared folders to the project file on GitHub.
function Engine.shareRest(self: any)
	while self.busy do
		task.wait()
	end
	self.busy = true
	local ok, problem = pcall(function()
		self:fetch()
		local raw = Project.parse(self.api:blob(self.projectSha)).raw
		self:addShares(raw, self.project)
		local text = Project.encode(raw) .. "\n"
		self.api:commit(self.branch, self.head, self.treeSha, { GitHub.entry(Project.FILE, text) }, "Studio: share more scripts")
		self.lastFetch = 0
	end)
	self.busy = false
	if not ok then
		self.message = if type(problem) == "table" then problem.message else tostring(problem)
		self.changed()
	end
end

function Engine.stop(self: any)
	self.stopped = true
	if self.tree then
		self.tree:destroy()
	end
end

return Engine
