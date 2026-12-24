--!strict
-- Lets several people in one Team Create place be connected to Rojo at once.
-- Rojo itself allows one, using an ObjectValue in ServerStorage. That value stays, so
-- people with the ordinary Rojo plugin are still kept out, and each connected person
-- also gets an entry inside it.
--
-- Joining someone is only safe when both folders follow the same repository, and mine
-- has everything on it. Otherwise connecting would put my old scripts over their work.
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")

local LOCK = "__Rojo_SessionLock"
local REPOSITORY = "Repository" -- on an entry, once that person's Team Sync has answered
local STARTER = "'Start Rojo + GitHub'"

local Team = {}

export type Teammate = { name: string, repository: string? }

--- Everyone else who is connected now, given the lock and me.
function Team.others(lock: Instance?, me: Instance?): { Teammate }
	local found: { Teammate } = {}
	if not lock then
		return found
	end
	local seen: { [Instance]: boolean } = {}
	for _, entry in lock:GetChildren() do
		local person = entry:IsA("ObjectValue") and entry.Value
		-- Someone who left without disconnecting has no Parent any more
		if person and person ~= me and person.Parent and not seen[person] then
			seen[person] = true
			table.insert(found, { name = person.Name, repository = entry:GetAttribute(REPOSITORY) :: any })
		end
	end
	local holder = (lock :: ObjectValue).Value
	if holder and holder ~= me and holder.Parent and not seen[holder] then
		table.insert(found, { name = holder.Name }) -- the ordinary Rojo plugin
	end
	return found
end

--- Why I cannot join them, or nil when I can. `folder` is what my Team Sync answered.
function Team.refusal(others: { Teammate }, folder: any, sameRepository: (string, string) -> boolean): string?
	if #others == 0 then
		return nil
	end
	local first = others[1].name
	if not folder or not folder.rojo then
		return `{first} is already syncing. To sync at the same time, close your Rojo window and open {STARTER} in your project folder, then connect again.`
	elseif folder.ready == nil then
		return `Close and reopen {STARTER} to update it, then connect again.`
	end
	for _, other in others do
		if not other.repository then
			return `{other.name} is syncing without GitHub, so connecting now could undo their work. Ask them to update this plugin and use {STARTER}, then connect again.`
		elseif not sameRepository(folder.link or "", other.repository) then
			return `{other.name} is syncing a different GitHub repository, so you cannot both sync this place.`
		end
	end
	if folder.conflict then
		return `You and a teammate changed the same lines. Choose in the {STARTER} window, then connect again.`
	elseif not folder.ready then
		return "Your folder does not have your team's newest scripts yet. Wait a few seconds, then connect again."
	end
	return nil
end

--- Adds me to the lock. Holding its own Value keeps ordinary Rojo plugins out.
function Team.enter(lock: ObjectValue, me: Instance)
	Team.leave(lock, me)
	if not lock.Value or not lock.Value.Parent then
		lock.Value = me
	end
	local entry = Instance.new("ObjectValue")
	entry.Name = me.Name
	entry.Archivable = false
	entry.Value = me
	entry.Parent = lock
end

--- Removes me, and hands the lock to someone who is still connected.
function Team.leave(lock: ObjectValue, me: Instance)
	local heir: Instance? = nil
	for _, entry in lock:GetChildren() do
		local person = entry:IsA("ObjectValue") and entry.Value
		if not person or person == me or not person.Parent then
			entry:Destroy()
		else
			heir = person
		end
	end
	if lock.Value == me then
		lock.Value = heir
	end
end

--- Notes which repository my Team Sync uploads to, or nil when it is not running.
function Team.mark(lock: Instance, me: Instance, repository: string?)
	for _, entry in lock:GetChildren() do
		if entry:IsA("ObjectValue") and entry.Value == me and entry:GetAttribute(REPOSITORY) ~= repository then
			entry:SetAttribute(REPOSITORY, repository)
		end
	end
end

local function getLock(): ObjectValue?
	return ServerStorage:FindFirstChild(LOCK) :: ObjectValue?
end

--- False outside Team Create, where nobody else can be connected.
function Team.isTeamCreate(): boolean
	return #Players:GetPlayers() > 0
end

function Team.isAnyoneElse(): boolean
	return Team.isTeamCreate() and #Team.others(getLock(), Players.LocalPlayer) > 0
end

--- Connects me, or says why not. Only waits when someone else is connected.
function Team.join(askFolder: () -> any, sameRepository: (string, string) -> boolean): string?
	if not Team.isTeamCreate() then
		return nil
	end
	if Team.isAnyoneElse() then
		local folder = askFolder()
		local reason = Team.refusal(Team.others(getLock(), Players.LocalPlayer), folder, sameRepository)
		if reason then
			return reason
		end
	end
	local lock = getLock()
	if not lock then
		local new = Instance.new("ObjectValue")
		new.Name = LOCK
		new.Archivable = false
		new.Parent = ServerStorage
		lock = new
	end
	Team.enter(lock :: ObjectValue, Players.LocalPlayer)
	return nil
end

function Team.disconnect()
	local lock = getLock()
	if lock and Players.LocalPlayer then
		Team.leave(lock, Players.LocalPlayer)
	end
end

function Team.uploadsTo(repository: string?)
	local lock = getLock()
	if lock and Players.LocalPlayer then
		Team.mark(lock, Players.LocalPlayer, repository)
	end
end

return Team
