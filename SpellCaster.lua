--!nonstrict
--[[
	SpellCaster
	Fires the cast remotes for a spell tool. Execution only: it doesn't decide what or when
	to cast (CombatManager) and doesn't charge (ManaManager).

	Remote status (RemoteSpy observations from the test environment)
	  CONFIRMED  Normal press    Network:FireServer("Click",        { Tool = <spell tool> })   seen on Gelidus
	  CONFIRMED  Normal release  Network:FireServer("ClickRelease", { Tool = <spell tool> })   seen on Gelidus
	  CONFIRMED  Snap press      Network:FireServer("Click2",       { Tool = <spell tool> })   seen on Snarvindur only
	  UNKNOWN    Snap release    none observed, so none is ever sent
	A spell/cast type with no configured remote is refused, not guessed.
	Using the Normal default on a spell it wasn't observed on is allowed but logged once.

	Usage
	  local caster = SpellCaster.new(manaManager):Start()
	  caster:Cast("Snarvindur", "Snap")                 -- press only (no Snap release known)
	  caster:Cast("Gelidus", "Normal", { HoldTime = 0.4 })
	  caster:Press("Gelidus", "Normal") ... caster:Release()  -- caller controls the hold
	  caster.CastFired:Connect(function(spell, castType, phase) end)  -- phase "Press" / "Release"
]]

local Players = game:GetService("Players")

local LocalPlayer = Players.LocalPlayer

local DEFAULT_CONFIG = {
	Remotes = {
		Default = {
			Normal = { Press = "Click", Release = "ClickRelease", ObservedOn = { Gelidus = true } },
			-- Intentionally no default Snap: "Click2" is only confirmed for Snarvindur.
		},
		Spells = {
			Snarvindur = {
				Snap = { Press = "Click2", Release = false, ObservedOn = { Snarvindur = true } },
			},
			-- Add entries here as RemoteSpy confirms them, e.g.
			-- Viribus = { Snap = { Press = "Click2", Release = false, ObservedOn = { Viribus = true } } },
		},
	},
	ToolNames = {}, -- [spellName] = tool name, if the tool isn't named after the spell
	RequireManaReady = true, -- refuse a cast while mana is outside the spell's range
	StopChargeBeforeCast = true, -- ASSUMPTION: untested whether a cast works while charging
	DefaultHoldTime = 0, -- seconds between Click and ClickRelease when Cast() gets no HoldTime (unmeasured)
	MinCastInterval = 0.2, -- remote spam guard between presses
	Debug = { Enabled = true, Prefix = "[SpellCaster]" },
}

local SpellCaster = {}
SpellCaster.__index = SpellCaster
SpellCaster.DefaultConfig = DEFAULT_CONFIG

function SpellCaster.new(manaManager, configOverrides)
	assert(manaManager, "SpellCaster.new requires a ManaManager")
	local util = manaManager.Util
	local self = setmetatable({}, SpellCaster)
	self.Mana = manaManager
	self.Config = util.deepMerge(DEFAULT_CONFIG, configOverrides)
	self.CastFired = util.Signal.new()
	self._active = nil -- { Spell, CastType, Tool, Spec, PressedAt }
	self._lastPressAt = -math.huge
	self._warnedInferred = {}
	self._connections = {}
	return self
end

function SpellCaster:_log(fmt, ...)
	if self.Config.Debug.Enabled then
		print(self.Config.Debug.Prefix .. " " .. string.format(fmt, ...))
	end
end

function SpellCaster:_warn(fmt, ...)
	warn(self.Config.Debug.Prefix .. " " .. string.format(fmt, ...))
end

function SpellCaster:Start()
	table.insert(self._connections, self.Mana.CharacterChanged:Connect(function()
		if self._active then
			self:_log("Character changed mid-cast; dropping %s %s (its tool is gone)", self._active.Spell, self._active.CastType)
			self._active = nil
		end
	end))
	return self
end

-- Returns tool, location ("equipped" / "backpack") or nil, reason.
function SpellCaster:ResolveTool(spellName)
	local toolName = self.Config.ToolNames[spellName] or spellName
	local character = LocalPlayer.Character
	local equipped = character and character:FindFirstChild(toolName)
	if equipped then
		return equipped, "equipped"
	end
	local backpack = LocalPlayer:FindFirstChildOfClass("Backpack")
	local stored = backpack and backpack:FindFirstChild(toolName)
	if stored then
		return stored, "backpack"
	end
	return nil, string.format("no '%s' tool in Character or Backpack", toolName)
end

-- Returns spec, source or nil, reason. Per-spell entries beat the default.
function SpellCaster:GetRemoteSpec(spellName, castType)
	local remotes = self.Config.Remotes
	local perSpell = remotes.Spells[spellName]
	if perSpell and perSpell[castType] then
		return perSpell[castType], "spell-specific"
	end
	local default = remotes.Default[castType]
	if default then
		if not (default.ObservedOn and default.ObservedOn[spellName]) and not self._warnedInferred[spellName .. castType] then
			self._warnedInferred[spellName .. castType] = true
			self:_warn("Using default %s remotes for %s; observed on other spells only, verify with RemoteSpy", castType, spellName)
		end
		return default, "default"
	end
	return nil, string.format("no %s remote confirmed for %s; add it to Config.Remotes.Spells once observed", castType, spellName)
end

function SpellCaster:CanCast(spellName, castType)
	local spec, specReason = self:GetRemoteSpec(spellName, castType)
	if not spec then
		return false, specReason
	end
	local tool, toolReason = self:ResolveTool(spellName)
	if not tool then
		return false, toolReason
	end
	if not self.Mana:GetNetwork() then
		return false, "Network remote unavailable"
	end
	if self._active then
		return false, string.format("%s %s still held; Release() first", self._active.Spell, self._active.CastType)
	end
	local sinceLast = os.clock() - self._lastPressAt
	if sinceLast < self.Config.MinCastInterval then
		return false, string.format("cast rate-limited (%.2fs since last press)", sinceLast)
	end
	if self.Config.RequireManaReady and not self.Mana:IsReadyFor(spellName, castType) then
		local min, max = self.Mana:GetSpellRange(spellName, castType)
		return false, string.format(
			"mana %s outside %s %s range %s-%s",
			tostring(self.Mana:GetMana()),
			spellName,
			castType,
			tostring(min),
			if max then tostring(max) else "?"
		)
	end
	return true, tool
end

function SpellCaster:_fire(command, tool)
	local network = self.Mana:GetNetwork()
	if not network then
		return false, "Network remote unavailable"
	end
	local ok, err = pcall(network.FireServer, network, command, { Tool = tool })
	if not ok then
		self:_warn("FireServer(%q) failed: %s", command, tostring(err))
		return false, tostring(err)
	end
	return true
end

function SpellCaster:Press(spellName, castType)
	castType = castType or "Normal"
	local ok, toolOrReason = self:CanCast(spellName, castType)
	if not ok then
		self:_log("Cast %s %s refused: %s", tostring(spellName), castType, toolOrReason)
		return false, toolOrReason
	end
	local tool = toolOrReason
	local spec = self:GetRemoteSpec(spellName, castType)

	if self.Config.StopChargeBeforeCast and self.Mana:IsCharging() then
		self.Mana:ForceStop(string.format("casting %s %s", spellName, castType))
	end

	local mana = self.Mana:GetMana()
	local fired, err = self:_fire(spec.Press, tool)
	if not fired then
		return false, err
	end

	self._lastPressAt = os.clock()
	self._active = { Spell = spellName, CastType = castType, Tool = tool, Spec = spec, PressedAt = self._lastPressAt }
	self:_log("%s %s: %s at mana %s (tool in %s)", spellName, castType, spec.Press, tostring(mana), tool.Parent and tool.Parent.Name or "?")
	self.Mana:NotifySpellCast(spellName, castType)
	self.CastFired:Fire(spellName, castType, "Press")

	if not spec.Release then
		self:_log("%s %s has no confirmed release remote; cast treated as complete on press", spellName, castType)
		self._active = nil
	end
	return true
end

function SpellCaster:Release()
	local active = self._active
	if not active then
		return false, "nothing held"
	end
	self._active = nil
	local tool = active.Tool
	if not tool.Parent then
		self:_warn("%s tool disappeared before release; ClickRelease not sent", active.Spell)
		return false, "tool gone"
	end
	local fired, err = self:_fire(active.Spec.Release, tool)
	if not fired then
		return false, err
	end
	self:_log("%s %s: %s after %.2fs", active.Spell, active.CastType, active.Spec.Release, os.clock() - active.PressedAt)
	self.Mana:NotifySpellCast(active.Spell, active.CastType) -- spend may land on release; keep decay sampling paused
	self.CastFired:Fire(active.Spell, active.CastType, "Release")
	return true
end

-- Press, then release after HoldTime when a release remote exists.
function SpellCaster:Cast(spellName, castType, options)
	local pressed, err = self:Press(spellName, castType)
	if not pressed then
		return false, err
	end
	if self._active then
		local holdTime = (options and options.HoldTime) or self.Config.DefaultHoldTime
		local active = self._active
		task.delay(holdTime, function()
			if self._active == active then
				self:Release()
			end
		end)
	end
	return true
end

function SpellCaster:IsCasting()
	return self._active ~= nil
end

function SpellCaster:Destroy()
	for _, connection in ipairs(self._connections) do
		connection:Disconnect()
	end
	table.clear(self._connections)
	self.CastFired:DisconnectAll()
	self._active = nil
end

return SpellCaster
