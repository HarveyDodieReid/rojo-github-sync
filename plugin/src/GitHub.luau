--!strict
-- The few GitHub REST calls the plugin needs. Failures are thrown as
-- { status, message } tables; status 0 means the request never got through.
local HttpService = game:GetService("HttpService")

local GitHub = {}
GitHub.__index = GitHub

-- HttpService refuses bodies over 1 MiB.
local MAX_BODY = 1_000_000
GitHub.MAX_ENTRY = MAX_BODY - 2_000

--- Accepts the links people copy from GitHub. localhost is for the tests.
function GitHub.parseLink(link: string): { api: string, owner: string, repo: string }?
	local text = string.gsub(link, "%s", "")
	local port, localOwner, localRepo = string.match(text, "^http://localhost:(%d+)/([%w%-_%.]+)/([%w%-_%.]+)$")
	if port then
		return { api = `http://localhost:{port}`, owner = localOwner :: string, repo = localRepo :: string }
	end
	local rest = string.match(text, "^https?://github%.com/(.+)$")
		or string.match(text, "^https?://www%.github%.com/(.+)$")
		or string.match(text, "^git@github%.com:(.+)$")
		or string.match(text, "^github%.com/(.+)$")
	local owner, repo = string.match(rest or "", "^([%w%-_]+)/([%w%-_%.]+)")
	if not owner or not repo then
		return nil
	end
	return { api = "https://api.github.com", owner = owner, repo = (string.gsub(repo, "%.git$", "")) }
end

function GitHub.new(link: { api: string, owner: string, repo: string }, token: string)
	return setmetatable({ base = `{link.api}/repos/{link.owner}/{link.repo}`, token = token }, GitHub)
end

function GitHub.request(self: any, method: string, path: string, body: string?, accept: string?): (string, any)
	local ok, response = pcall(HttpService.RequestAsync, HttpService, {
		Url = self.base .. path,
		Method = method,
		Headers = {
			["authorization"] = `Bearer {self.token}`,
			["accept"] = accept or "application/vnd.github+json",
			["x-github-api-version"] = "2022-11-28",
			["content-type"] = if body then "application/json" else nil,
			["cache-control"] = "no-cache",
		},
		Body = body,
	} :: any)
	if not ok then
		error({ status = 0, message = `Could not reach GitHub: {response}` }, 0)
	end
	if not response.Success then
		local decoded, data = pcall(HttpService.JSONDecode, HttpService, response.Body)
		local reason = if decoded and type(data) == "table" and data.message then data.message else response.StatusMessage
		local wait = tonumber(response.Headers["retry-after"])
		if not wait and response.Headers["x-ratelimit-remaining"] == "0" then
			wait = (tonumber(response.Headers["x-ratelimit-reset"]) or 0) - os.time()
		end
		error({ status = response.StatusCode, message = tostring(reason), wait = wait }, 0)
	end
	return response.Body, response.Headers
end

function GitHub.json(self: any, method: string, path: string, body: string?): any
	return HttpService:JSONDecode((self:request(method, path, body)))
end

function GitHub.info(self: any): any
	return self:json("GET", "")
end

--- The branch's newest commit id, or nil when the repository has no commits.
function GitHub.head(self: any, branch: string): string?
	local ok, result = pcall(function()
		return self:json("GET", `/git/ref/heads/{branch}`).object.sha
	end)
	if ok then
		return result
	end
	if type(result) == "table" and result.status == 409 then
		return nil
	end
	error(result, 0)
end

function GitHub.tree(self: any, commit: string): (string, { [string]: string })
	local treeSha = self:json("GET", `/git/commits/{commit}`).tree.sha
	local listing = self:json("GET", `/git/trees/{treeSha}?recursive=1`)
	if listing.truncated then
		error({ status = 1, message = "This repository has too many files for the plugin." }, 0)
	end
	local files = {}
	for _, entry in listing.tree do
		if entry.type == "blob" then
			files[entry.path] = entry.sha
		end
	end
	return treeSha, files
end

function GitHub.blob(self: any, sha: string): string
	return (self:request("GET", `/git/blobs/{sha}`, nil, "application/vnd.github.raw+json"))
end

--- Git's data API rejects empty repositories, so the first file goes this way.
function GitHub.createFirstFile(self: any, branch: string, path: string, content: string)
	self:json(
		"PUT",
		`/contents/{path}`,
		HttpService:JSONEncode({
			message = "Start Studio sync",
			content = buffer.tostring(
				game:GetService("EncodingService"):Base64Encode(buffer.fromstring(content))
			),
			branch = branch,
		})
	)
end

--- One changed file as JSON. JSONEncode cannot write null, which means delete.
function GitHub.entry(path: string, content: string?): string
	local name = HttpService:JSONEncode(path)
	local value = if content then `"content":{HttpService:JSONEncode(content)}` else `"sha":null`
	return `\{"path":{name},"mode":"100644","type":"blob",{value}\}`
end

-- Commits carry the Roblox username, which the GitHub account would not show.
local function signed(self: any, message: string): string
	return if self.user then `{message}\n\nRoblox-User: {self.user}` else message
end

local function makeCommit(self: any, parent: string, tree: string, entries: { string }, message: string)
	local batch, size = {}, 0
	local function flush()
		if #batch > 0 then
			tree = self:json("POST", "/git/trees", `\{"base_tree":"{tree}","tree":[{table.concat(batch, ",")}]\}`).sha
			batch, size = {}, 0
		end
	end
	for _, entry in entries do
		if size + #entry + 200 > MAX_BODY then
			flush()
		end
		table.insert(batch, entry)
		size += #entry + 1
	end
	flush()
	local commit = self:json(
		"POST",
		"/git/commits",
		HttpService:JSONEncode({ message = signed(self, message), tree = tree, parents = { parent } })
	).sha
	return commit, tree
end

--- Commits entries on top of `parent`. Throws status 422 if a teammate got in first.
function GitHub.commit(self: any, branch: string, parent: string, tree: string, entries: { string }, message: string)
	local commit, newTree = makeCommit(self, parent, tree, entries, message)
	self:json("PATCH", `/git/refs/heads/{branch}`, HttpService:JSONEncode({ sha = commit, force = false }))
	return commit, newTree
end

--- Who changed which files between two commits, newest first. Best effort: a
--- long absence is cut to the last 20 commits.
function GitHub.changes(self: any, old: string, new: string): { { who: string, roblox: boolean, files: { string } } }
	local commits = self:json("GET", `/compare/{old}...{new}?per_page=100`).commits
	local found = {}
	for index = #commits, math.max(1, #commits - 19), -1 do
		local item = commits[index]
		if #item.parents < 2 then
			local files = {}
			for _, file in self:json("GET", `/commits/{item.sha}`).files or {} do
				table.insert(files, file.filename)
				if file.previous_filename then
					table.insert(files, file.previous_filename)
				end
			end
			local user = string.match(item.commit.message, "Roblox%-User: ([%w_]+)")
			table.insert(found, { who = user or item.commit.author.name, roblox = user ~= nil, files = files })
		end
	end
	return found
end

--- Puts entries on a branch of their own, leaving the shared branch alone.
function GitHub.backup(self: any, name: string, parent: string, tree: string, entries: { string })
	local commit = makeCommit(self, parent, tree, entries, "Studio versions that were replaced")
	self:json("POST", "/git/refs", HttpService:JSONEncode({ ref = `refs/heads/{name}`, sha = commit }))
end

return GitHub
