--!strict
-- Git object ids and a cautious three-way text merge.
local EncodingService = game:GetService("EncodingService")

local Git = {}

--- The id git gives a file with this content, so files compare without downloads.
function Git.blobSha(content: string): string
	local digest = EncodingService:ComputeStringHash(`blob {#content}\0{content}`, Enum.HashAlgorithm.Sha1)
	return (string.gsub(digest, ".", function(c)
		return string.format("%02x", string.byte(c))
	end))
end

type Span = { first: number, last: number, lines: { string } }

-- The one stretch of `base` that differs in `other`.
local function changedSpan(base: { string }, other: { string }): Span
	local prefix = 0
	local shortest = math.min(#base, #other)
	while prefix < shortest and base[prefix + 1] == other[prefix + 1] do
		prefix += 1
	end
	local suffix = 0
	while suffix < shortest - prefix and base[#base - suffix] == other[#other - suffix] do
		suffix += 1
	end
	return {
		first = prefix + 1,
		last = #base - suffix,
		lines = table.move(other, prefix + 1, #other - suffix, 1, {}),
	}
end

--- Combines two edits of `base`, or returns nil unless they are clearly apart.
function Git.merge(base: string, mine: string, theirs: string): string?
	local baseLines = string.split(base, "\n")
	local a = changedSpan(baseLines, string.split(mine, "\n"))
	local b = changedSpan(baseLines, string.split(theirs, "\n"))
	if b.first < a.first then
		a, b = b, a
	end
	if a.last + 1 >= b.first then
		return nil
	end
	local out = table.move(baseLines, 1, a.first - 1, 1, {})
	table.move(a.lines, 1, #a.lines, #out + 1, out)
	table.move(baseLines, a.last + 1, b.first - 1, #out + 1, out)
	table.move(b.lines, 1, #b.lines, #out + 1, out)
	table.move(baseLines, b.last + 1, #baseLines, #out + 1, out)
	return table.concat(out, "\n")
end

return Git
