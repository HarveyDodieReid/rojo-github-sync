--!strict
-- The animated card: who changed what, and how far it has got between Studio,
-- GitHub and the folder on this computer. There is only ever one. It sits inside
-- the GitHub page while that is open, and in the viewport's corner otherwise.
-- Only draws. Window.luau decides what it says.
local CoreGui = game:GetService("CoreGui")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local StudioService = game:GetService("StudioService")
local TweenService = game:GetService("TweenService")

export type State = "idle" | "busy" | "done" | "off" | "warn"
export type Person = { name: string, id: number?, roblox: boolean? }
export type Model = {
	key: string, -- the same key updates the card; another key replaces it
	people: { Person },
	title: string,
	status: string,
	files: { string }?, -- "changed  path"
	studio: State,
	github: State,
	pc: State,
	from: "studio" | "github", -- which way the dots travel
	buttons: { { text: string, main: boolean?, onClick: () -> (), only: ("page" | "corner")? } }?,
	hold: number?, -- seconds before it leaves; nil stays
}

local WIDTH = 340
local MARGIN = 14
local SHOWN_FILES = 5
local MIN_RESULT = 2.5 -- a finished card stays readable at least this long
local MAX_SETTLE = 10 -- and the next card waits this long for a result
local BRAND = Color3.fromHex("E13835")
local GREEN = Color3.fromHex("35B36A")
local AMBER = Color3.fromHex("E0A030")
local BLUE = Color3.fromHex("4C8DFF")
local GREY = Color3.fromHex("8A8A8A")
local WHITE = Color3.new(1, 1, 1)
local KIND_COLORS = { new = GREEN, changed = BLUE, deleted = BRAND }
local STATE_COLORS = { idle = GREY, busy = BLUE, done = GREEN, off = GREY, warn = AMBER }
local MEDIUM = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Medium)
local BOLD = Font.new("rbxasset://fonts/families/Montserrat.json", Enum.FontWeight.Bold)

local Card = {}
local current: any = nil
local waiting: Model? = nil
local host: any = nil
local hostWanted: any = nil
local hostWatch: any = nil
local userIds: { [string]: number } = {}

local function make(class: string, props: { [string]: any }, parent: Instance?): any
	local object = Instance.new(class) :: any
	if object:IsA("GuiObject") then
		object.BorderSizePixel = 0
		object.BackgroundTransparency = 1
	end
	for name, value in props do
		object[name] = value
	end
	object.Parent = parent
	return object
end

local function round(parent: Instance, radius: UDim?)
	make("UICorner", { CornerRadius = radius or UDim.new(1, 0) }, parent)
end

local function animate(object: Instance, time: number, goal: any, style: Enum.EasingStyle?, direction: Enum.EasingDirection?): Tween
	local info = TweenInfo.new(time, style or Enum.EasingStyle.Quint, direction or Enum.EasingDirection.Out)
	local tween = TweenService:Create(object, info, goal)
	tween:Play()
	return tween
end

local function pop(object: GuiObject)
	local scale = object:FindFirstChildOfClass("UIScale") or make("UIScale", {}, object)
	scale.Scale = 0.4
	animate(scale, 0.45, { Scale = 1 }, Enum.EasingStyle.Back)
end

local function label(props: { [string]: any }, parent: Instance): TextLabel
	local all: { [string]: any } = {
		FontFace = MEDIUM,
		TextSize = 14,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}
	for name, value in props do
		all[name] = value
	end
	return make("TextLabel", all, parent)
end

-- Pictures --------------------------------------------------------------------

local function bar(parent: Instance, x: number, y: number, w: number, h: number, turn: number?)
	return make("Frame", {
		Name = "Ink",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromOffset(x, y),
		Size = UDim2.fromOffset(w, h),
		Rotation = turn or 0,
		BackgroundTransparency = 0,
		BackgroundColor3 = WHITE,
	}, parent)
end

-- Drawn from frames on a 34 px circle, so no uploaded images are needed.
local ICONS: { [string]: (Instance) -> () } = {
	studio = function(parent)
		local outer = bar(parent, 17, 17, 14, 14, 15)
		round(outer, UDim.new(0, 2))
		local hole = bar(parent, 17, 17, 5, 5, 15)
		hole.Name = "Hole"
	end,
	github = function(parent)
		bar(parent, 13, 17, 2, 12)
		bar(parent, 18, 17, 10, 2, -35)
		for _, spot in { Vector2.new(13, 11), Vector2.new(13, 23), Vector2.new(22, 14) } do
			round(bar(parent, spot.X, spot.Y, 6, 6))
		end
	end,
	pc = function(parent)
		round(bar(parent, 17, 15, 18, 12), UDim.new(0, 2))
		local screen = bar(parent, 17, 15, 14, 8)
		screen.Name = "Hole"
		bar(parent, 17, 22, 3, 3)
		bar(parent, 17, 24, 10, 2)
	end,
	done = function(parent)
		round(bar(parent, 13, 19, 9, 3, 45))
		round(bar(parent, 19, 17, 15, 3, -45))
	end,
	warn = function(parent)
		round(bar(parent, 17, 14, 3, 11))
		round(bar(parent, 17, 23, 3, 3))
	end,
}

local function drawIcon(node: any, name: string, color: Color3)
	node.icon:ClearAllChildren()
	ICONS[name](node.icon)
	for _, piece in node.icon:GetChildren() do
		if piece.Name == "Hole" then
			piece.BackgroundColor3 = color
		end
	end
end

local function findUserId(name: string): number?
	for attempt = 1, 4 do -- Roblox limits these lookups, so a miss is retried
		if userIds[name] then
			return userIds[name]
		end
		local ok, id = pcall(Players.GetUserIdFromNameAsync, Players, name)
		if ok then
			userIds[name] = id
			return id
		elseif not string.find(tostring(id), "429") then
			return nil
		end
		task.wait(3 * attempt)
	end
	return nil
end

local function drawPeople(card: any, people: { Person })
	card.avatars:ClearAllChildren()
	local count = math.min(3, #people)
	for index = 1, count do
		local person = people[index]
		local size = if count == 1 then 52 else 36
		local circle = make("Frame", {
			Size = UDim2.fromOffset(size, size),
			Position = if count == 1
				then UDim2.fromOffset(0, 0)
				else UDim2.fromOffset((index - 1) * (if count == 2 then 16 else 8), (index - 1) * (if count == 2 then 16 else 8)),
			BackgroundTransparency = 0,
			-- A steady color per name, for people without a Roblox picture.
			BackgroundColor3 = Color3.fromHSV((#person.name * 37 + (string.byte(person.name) or 0) * 11) % 360 / 360, 0.45, 0.6),
			ZIndex = 10 - index,
		}, card.avatars)
		round(circle)
		make("UIStroke", { Color = card.background, Thickness = 2 }, circle)
		label({
			Text = string.upper(string.sub(person.name, 1, 1)),
			FontFace = BOLD,
			TextSize = size * 0.45,
			TextColor3 = WHITE,
			TextXAlignment = Enum.TextXAlignment.Center,
			Size = UDim2.fromScale(1, 1),
			ZIndex = 10 - index,
		}, circle)
		local picture = make("ImageLabel", { Size = UDim2.fromScale(1, 1), ZIndex = 10 - index }, circle)
		round(picture)
		task.spawn(function()
			-- A git name is not a Roblox name: looking it up could show a stranger.
			local id = person.id or (person.roblox and findUserId(person.name))
			if id and picture.Parent then
				picture.Image = `rbxthumb://type=AvatarHeadShot&id={id}&w=150&h=150`
				picture:GetPropertyChangedSignal("IsLoaded"):Once(function()
					if picture.Parent then
						picture.BackgroundTransparency = 0
						picture.BackgroundColor3 = card.raised
					end
				end)
			end
		end)
		pop(circle)
	end
end

-- Parts of the card -----------------------------------------------------------

local function makeNode(card: any, name: string, title: string, x: number): any
	local circle = make("Frame", {
		Name = name,
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(x, 0, 0, 2),
		Size = UDim2.fromOffset(34, 34),
		BackgroundTransparency = 0,
		BackgroundColor3 = GREY,
		ZIndex = 3,
	}, card.route)
	round(circle)
	local text = label({
		Text = title,
		TextSize = 12,
		TextColor3 = card.dim,
		TextXAlignment = Enum.TextXAlignment.Center,
		AnchorPoint = Vector2.new(0.5, 0),
		Position = UDim2.new(x, 0, 0, 40),
		Size = UDim2.fromOffset(96, 14),
	}, card.route)
	local icon = make("Frame", { Size = UDim2.fromScale(1, 1), ZIndex = 4 }, circle)
	return { name = name, title = title, circle = circle, icon = icon, text = text, state = "" }
end

local function setNode(node: any, state: State)
	if node.state == state then
		return
	end
	local first = node.state == ""
	node.state = state
	local color = STATE_COLORS[state]
	node.circle.BackgroundTransparency = if state == "off" then 0.6 else 0
	drawIcon(node, if state == "done" or state == "warn" then state else node.name, color)
	node.text.Text = if state == "off" then `{node.title} off` else node.title
	if first then
		node.circle.BackgroundColor3 = color
	else
		animate(node.circle, 0.25, { BackgroundColor3 = color })
	end
	if state == "done" or state == "warn" then
		pop(node.circle)
		-- A ring that spreads out and fades.
		local ring = make("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromScale(1, 1),
		}, node.circle)
		round(ring)
		local stroke = make("UIStroke", { Color = color, Thickness = 3 }, ring)
		animate(ring, 0.6, { Size = UDim2.fromScale(1.7, 1.7) })
		animate(stroke, 0.6, { Transparency = 1 }).Completed:Once(function()
			ring:Destroy()
		end)
	end
end

local function makeLink(card: any, from: number, to: number): any
	local line = make("Frame", {
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.new(from, 23, 0, 19),
		Size = UDim2.new(to - from, -46, 0, 2),
		BackgroundTransparency = 0.7,
		BackgroundColor3 = GREY,
	}, card.route)
	local dots = {}
	for index = 1, 3 do
		local dot = make("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0, 0.5),
			Size = UDim2.fromOffset(6, 6),
			BackgroundColor3 = BLUE,
			ZIndex = 2,
		}, line)
		round(dot)
		dots[index] = dot
	end
	return { line = line, dots = dots, busy = false, reverse = false }
end

local function setLink(link: any, busy: boolean, done: boolean, reverse: boolean)
	link.busy, link.reverse = busy, reverse
	animate(link.line, 0.3, {
		BackgroundColor3 = if done then GREEN else GREY,
		BackgroundTransparency = if done then 0.2 else 0.7,
	})
	if not busy then
		for _, dot in link.dots do
			dot.BackgroundTransparency = 1
		end
	end
end

local function drawFiles(card: any, files: { string })
	card.files:ClearAllChildren()
	card.files.Visible = #files > 0
	make("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, card.files)
	for index = 1, math.min(SHOWN_FILES, #files) do
		local kind, path = string.match(files[index], "^(%l+)  (.+)$")
		local row = make("Frame", { Size = UDim2.new(1, 0, 0, 20), LayoutOrder = index, ClipsDescendants = true }, card.files)
		local inside = make("Frame", { Size = UDim2.fromScale(1, 1), Position = UDim2.fromScale(-1.1, 0) }, row)
		local tag = label({
			Text = kind or "changed",
			FontFace = BOLD,
			TextSize = 11,
			TextColor3 = WHITE,
			TextXAlignment = Enum.TextXAlignment.Center,
			Size = UDim2.fromOffset(58, 18),
			Position = UDim2.fromOffset(0, 1),
			BackgroundTransparency = 0,
			BackgroundColor3 = KIND_COLORS[kind] or BLUE,
		}, inside)
		round(tag, UDim.new(0, 5))
		label({
			Text = string.match(path or files[index], "([^/]+)$") or files[index],
			TextSize = 13,
			TextColor3 = card.text,
			Position = UDim2.fromOffset(66, 0),
			Size = UDim2.new(1, -66, 1, 0),
		}, inside)
		task.delay(0.15 + index * 0.07, animate, inside, 0.45, { Position = UDim2.fromScale(0, 0) })
	end
	if #files > SHOWN_FILES then
		label({
			Text = `and {#files - SHOWN_FILES} more`,
			TextSize = 12,
			TextColor3 = card.dim,
			Size = UDim2.new(1, 0, 0, 16),
			LayoutOrder = 100,
		}, card.files)
	end
end

local function drawButtons(card: any, buttons: { any })
	card.buttons:ClearAllChildren()
	card.buttons.Visible = #buttons > 0
	make("UIListLayout", {
		FillDirection = Enum.FillDirection.Horizontal,
		HorizontalAlignment = Enum.HorizontalAlignment.Right,
		Padding = UDim.new(0, 8),
		SortOrder = Enum.SortOrder.LayoutOrder,
	}, card.buttons)
	for index, button in buttons do
		if button.only and button.only ~= (if card.inPage then "page" else "corner") then
			continue
		end
		local object = make("TextButton", {
			Name = button.text,
			Text = button.text,
			FontFace = BOLD,
			TextSize = 14,
			TextColor3 = if button.main then WHITE else card.text,
			Size = UDim2.fromOffset(84, 30),
			BackgroundTransparency = if button.main then 0 else 1,
			BackgroundColor3 = BRAND,
			AutoButtonColor = button.main == true,
			LayoutOrder = index,
		}, card.buttons)
		round(object, UDim.new(0, 6))
		if not button.main then
			make("UIStroke", {
				Color = card.dim,
				Transparency = 0.5,
				ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
			}, object)
		end
		object.Activated:Connect(button.onClick)
	end
end

-- Where the panel rests, and where it waits off to the left.
local function restAt(card: any): UDim2
	return if card.inPage then UDim2.fromOffset(0, 0) else UDim2.new(0, MARGIN, 1, -MARGIN)
end

local function awayAt(card: any): UDim2
	return if card.inPage then UDim2.fromScale(-1.1, 0) else UDim2.new(0, -WIDTH - 30, 1, -MARGIN)
end

local function place(card: any)
	if card.slide then
		card.slide:Cancel() -- it was heading for the other place's spot
	end
	card.inPage = host ~= nil
	card.panel.AnchorPoint = Vector2.new(0, if card.inPage then 0 else 1)
	card.panel.Size = if card.inPage then UDim2.fromScale(1, 0) else UDim2.fromOffset(WIDTH, 0)
	card.panel.BackgroundColor3 = if card.inPage then card.inset else card.background
	card.panel.Parent = host or card.gui
	card.panel.Position = restAt(card)
	if host then
		host.Visible = true
	end
end

local function remove(card: any)
	card.beat:Disconnect()
	card.panel:Destroy()
	card.gui:Destroy()
	if host and current == nil then
		host.Visible = false
	end
end

local function leave(card: any)
	if card.leaving then
		return
	end
	card.leaving = true
	if current == card then
		current = nil
	end
	animate(card.panel, 0.35, { Position = awayAt(card) }, Enum.EasingStyle.Quint, Enum.EasingDirection.In).Completed:Once(function()
		remove(card)
	end)
end

local function build(): any
	local theme = (settings() :: any).Studio.Theme
	local card: any = {
		background = theme:GetColor(Enum.StudioStyleGuideColor.MainBackground),
		text = theme:GetColor(Enum.StudioStyleGuideColor.MainText),
		dim = theme:GetColor(Enum.StudioStyleGuideColor.SubText),
		shownAt = os.clock(),
	}
	card.inset = card.background:Lerp(card.text, 0.05)
	card.raised = card.background:Lerp(card.text, 0.12)
	card.gui = make("ScreenGui", {
		Name = "RojoGitHubCard",
		DisplayOrder = 101,
		ResetOnSpawn = false,
		Archivable = false,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	})
	card.panel = make("Frame", {
		Name = "Panel",
		AnchorPoint = Vector2.new(0, 1),
		Size = UDim2.fromOffset(WIDTH, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundTransparency = 0,
		BackgroundColor3 = card.background,
		Active = true, -- clicks on the card do not select parts behind it
	}, card.gui)
	round(card.panel, UDim.new(0, 10))
	make("UIStroke", { Color = card.text, Transparency = 0.85 }, card.panel)
	make("UIPadding", {
		PaddingTop = UDim.new(0, 14),
		PaddingBottom = UDim.new(0, 14),
		PaddingLeft = UDim.new(0, 14),
		PaddingRight = UDim.new(0, 14),
	}, card.panel)
	make("UIListLayout", { Padding = UDim.new(0, 12), SortOrder = Enum.SortOrder.LayoutOrder }, card.panel)

	local head = make("Frame", { Size = UDim2.new(1, 0, 0, 52), LayoutOrder = 1 }, card.panel)
	card.avatars = make("Frame", { Size = UDim2.fromOffset(52, 52) }, head)
	local halo = make("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromOffset(26, 26),
		Size = UDim2.fromOffset(56, 56),
	}, head)
	round(halo)
	card.ring = make("UIStroke", { Color = WHITE, Thickness = 2.5 }, halo)
	card.spin = make("UIGradient", {}, card.ring)
	card.title = label({
		FontFace = BOLD,
		TextSize = 16,
		TextColor3 = card.text,
		TextWrapped = true,
		TextYAlignment = Enum.TextYAlignment.Bottom,
		Position = UDim2.fromOffset(66, 0),
		Size = UDim2.new(1, -86, 0, 32),
	}, head)
	card.status = label({
		TextSize = 13,
		TextColor3 = card.dim,
		Position = UDim2.fromOffset(66, 34),
		Size = UDim2.new(1, -66, 0, 18),
	}, head)
	local close = make("TextButton", {
		Name = "Close",
		Text = "×",
		FontFace = MEDIUM,
		TextSize = 20,
		TextColor3 = card.dim,
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, 6, 0, -8),
		Size = UDim2.fromOffset(24, 24),
	}, head)
	close.Activated:Connect(function()
		leave(card)
	end)

	card.files = make("Frame", { Size = UDim2.fromScale(1, 0), AutomaticSize = Enum.AutomaticSize.Y, LayoutOrder = 2 }, card.panel)
	card.route = make("Frame", { Size = UDim2.new(1, 0, 0, 54), LayoutOrder = 3 }, card.panel)
	card.links = { makeLink(card, 0.14, 0.5), makeLink(card, 0.5, 0.86) }
	card.nodes = {
		studio = makeNode(card, "studio", "Studio", 0.14),
		github = makeNode(card, "github", "GitHub", 0.5),
		pc = makeNode(card, "pc", "Your PC", 0.86),
	}
	card.buttons = make("Frame", { Size = UDim2.new(1, 0, 0, 30), LayoutOrder = 4 }, card.panel)

	card.beat = RunService.Heartbeat:Connect(function(delta)
		local now = os.clock()
		for _, link in card.links do
			if link.busy then
				for index, dot in link.dots do
					local along = (now * 0.9 + index / 3) % 1
					dot.Position = UDim2.fromScale(if link.reverse then 1 - along else along, 0.5)
					dot.BackgroundTransparency = 1 - math.sin(along * math.pi)
				end
			end
		end
		if card.busy then
			card.spin.Rotation = now * 240 % 360
		end
		-- The viewport is hidden behind an open script, so do not count that time.
		if card.left and (card.inPage or StudioService.ActiveScript == nil) then
			card.left -= delta
			if card.left <= 0 then
				leave(card)
			end
		end
	end)
	card.gui.Parent = CoreGui
	return card
end

local function draw(card: any, model: Model)
	local before: Model? = card.model
	card.model = model
	local names = {}
	for _, person in model.people do
		table.insert(names, `{person.name}{person.id or ""}`)
	end
	local people = table.concat(names, ",")
	if card.people ~= people then
		card.people = people
		drawPeople(card, model.people)
	end
	card.title.Text = model.title
	if card.status.Text ~= model.status then
		card.status.Text = model.status
		if before then
			card.status.TextTransparency = 1
			animate(card.status, 0.35, { TextTransparency = 0 })
		end
	end
	local files = table.concat(model.files or {}, "\n")
	if card.fileText ~= files then
		card.fileText = files
		drawFiles(card, model.files or {})
	end
	setNode(card.nodes.studio, model.studio)
	setNode(card.nodes.github, model.github)
	setNode(card.nodes.pc, model.pc)
	local outward = model.from == "github"
	local first = if outward then model.studio else model.github
	setLink(card.links[1], first == "busy", model.studio == "done" and model.github == "done", outward)
	setLink(card.links[2], model.pc == "busy" and model.github ~= "idle", model.pc == "done" and model.github == "done", false)

	local states = { model.studio, model.github, model.pc }
	card.busy = table.find(states, "busy") ~= nil
	local color = if card.busy then BLUE elseif table.find(states, "warn") then AMBER elseif model.buttons then BRAND else GREEN
	card.ring.Color = color
	card.spin.Transparency = if card.busy
		then NumberSequence.new({ NumberSequenceKeypoint.new(0, 0), NumberSequenceKeypoint.new(1, 1) })
		else NumberSequence.new(0)
	drawButtons(card, model.buttons or {})
	card.left = model.hold
	if model.hold and not card.finishedAt then
		card.finishedAt = os.clock()
	elseif not model.hold then
		card.finishedAt = nil
	end
	local settling = not model.hold and not model.buttons and model.studio == "done" and model.github == "done"
	card.settlingAt = if settling then card.settlingAt or os.clock() else nil
end

-- True while a card is about to give its result, or has only just given it.
local function stillReading(card: any): boolean
	local now = os.clock()
	if card.finishedAt then
		return now - card.finishedAt < MIN_RESULT
	end
	return card.settlingAt ~= nil and now - card.settlingAt < MAX_SETTLE
end

--- Shows the card, or changes what it says. News waits for a result to be read.
function Card.show(model: Model)
	if current and current.model.key ~= model.key and stillReading(current) then
		local alreadyWaiting = waiting ~= nil
		waiting = model
		if not alreadyWaiting then
			task.spawn(function()
				while waiting and current and stillReading(current) do
					task.wait(0.1)
				end
				local following = waiting
				waiting = nil
				if following then
					Card.show(following)
				end
			end)
		end
		return
	end
	if current then
		if current.model.key ~= model.key then
			current.finishedAt, current.settlingAt = nil, nil
		end
		draw(current, model)
		return
	end
	local card = build()
	current = card
	place(card)
	draw(card, model)
	card.panel.Position = awayAt(card)
	card.slide = animate(card.panel, 0.6, { Position = restAt(card) }, if card.inPage then Enum.EasingStyle.Quint else Enum.EasingStyle.Back)
end

--- Moves the card into the GitHub page's frame, or back to the corner with nil.
function Card.setHost(frame: Frame?)
	if hostWatch then
		hostWatch:Disconnect()
		hostWatch = nil
	end
	local function use(now: Frame?)
		host = now
		if current then
			place(current)
			drawButtons(current, current.model.buttons or {})
		elseif now then
			now.Visible = false
		end
	end
	if not frame then
		hostWanted = nil
		use(nil)
		return
	end
	hostWanted = frame
	task.defer(function() -- the page is not inside its window yet
		local window = frame:FindFirstAncestorWhichIsA("PluginGui") :: any
		if not window or hostWanted ~= frame then
			return
		end
		-- The page stays loaded while its window is closed.
		hostWatch = window:GetPropertyChangedSignal("Enabled"):Connect(function()
			use(if window.Enabled then frame else nil)
		end)
		use(if window.Enabled then frame else nil)
	end)
end

--- Updates a card that is showing or waiting; does nothing if it has gone.
function Card.update(model: Model)
	if waiting and waiting.key == model.key and waiting.title == model.title then
		waiting = model
	elseif current and current.model.key == model.key and current.model.title == model.title then
		draw(current, model)
	end
end

--- The newest card's model, shown or about to be.
function Card.latest(): Model?
	return waiting or (current and current.model)
end

--- Takes the card away. With a key, only if that is the card.
function Card.hide(key: string?)
	if waiting and (key == nil or waiting.key == key) then
		waiting = nil
	end
	if current and (key == nil or current.model.key == key) then
		leave(current)
	end
end

function Card.destroy()
	waiting = nil
	if current then
		local card = current
		current = nil
		remove(card)
	end
end

return Card
