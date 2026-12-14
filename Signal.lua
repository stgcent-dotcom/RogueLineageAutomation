--!nonstrict
--[[
	Signal
	Lightweight event object used by every module to report results upward
	(e.g. ManaManager.PreparationComplete). No Instances, no BindableEvents.

	  local changed = Signal.new()
	  local connection = changed:Connect(function(a, b) end)
	  changed:Fire(1, 2)          -- each handler runs in its own thread
	  connection:Disconnect()
	  changed:DisconnectAll()
]]

local Signal = {}
Signal.__index = Signal

function Signal.new()
	return setmetatable({ _handlers = {} }, Signal)
end

function Signal:Connect(handler)
	assert(type(handler) == "function", "Signal:Connect expects a function")
	local handlers = self._handlers
	handlers[handler] = true
	return {
		Disconnect = function()
			handlers[handler] = nil
		end,
	}
end

function Signal:Fire(...)
	for handler in pairs(self._handlers) do
		task.spawn(handler, ...)
	end
end

function Signal:DisconnectAll()
	table.clear(self._handlers)
end

return Signal
