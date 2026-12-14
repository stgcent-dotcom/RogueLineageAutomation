--!nonstrict
--[[
	Logger
	Prefixed logging. Every module logs *why* it made a decision, so the
	output reads like a decision trail.

	  local log = Logger.new("[ManaManager]", true)
	  log:Info("Charge ON: %d/%d", mana, target)   -- printed only when enabled
	  log:Warn("Network missing on %s", name)       -- always printed (problems are never hidden)
	  log:WarnOnce("inferred-Viribus", "Using default remotes for %s", "Viribus")
	  log:SetEnabled(false)
]]

local Logger = {}
Logger.__index = Logger

function Logger.new(prefix, enabled)
	return setmetatable({
		Prefix = prefix or "[Bot]",
		Enabled = enabled ~= false,
		_once = {},
	}, Logger)
end

function Logger:_format(fmt, ...)
	local ok, message = pcall(string.format, fmt, ...)
	if not ok then
		-- A bad format string shouldn't crash the module that's trying to report something.
		message = tostring(fmt) .. " [log format error: " .. tostring(message) .. "]"
	end
	return self.Prefix .. " " .. message
end

function Logger:Info(fmt, ...)
	if self.Enabled then
		print(self:_format(fmt, ...))
	end
end

function Logger:Warn(fmt, ...)
	warn(self:_format(fmt, ...))
end

-- Warns the first time `key` is seen, then stays quiet (avoids log spam in update loops).
function Logger:WarnOnce(key, fmt, ...)
	if self._once[key] then
		return
	end
	self._once[key] = true
	self:Warn(fmt, ...)
end

function Logger:SetEnabled(enabled)
	self.Enabled = enabled == true
end

return Logger
