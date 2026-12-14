--!nonstrict
--[[
	Util
	Small helpers shared by every module. Nothing game-specific belongs here.

	  local config = Util.deepMerge(DefaultConfig, overridesFromConfigFolder)
]]

local Util = {}

function Util.deepCopy(source)
	local copy = {}
	for key, value in pairs(source) do
		copy[key] = if type(value) == "table" then Util.deepCopy(value) else value
	end
	return copy
end

-- Returns a new table: `base` with `overrides` applied on top, recursively.
-- Neither input is modified, so a module's DefaultConfig is never mutated.
function Util.deepMerge(base, overrides)
	local merged = Util.deepCopy(base)
	if overrides then
		for key, value in pairs(overrides) do
			if type(value) == "table" and type(merged[key]) == "table" then
				merged[key] = Util.deepMerge(merged[key], value)
			else
				merged[key] = if type(value) == "table" then Util.deepCopy(value) else value
			end
		end
	end
	return merged
end

return Util
