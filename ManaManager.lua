--!nonstrict
--[[
	ManaManager
	Context-aware mana preparation for the local player's character.

	Responsibilities
	  * Read current mana (workspace.Live[<character>].Mana) and, if discoverable, max mana.
	  * Turn an intended spell (+ optional expected next spell) into a target mana amount.
	  * Decide whether charging right now is worth the movement penalty and the exposure.
	  * Fire Network:FireServer("Charge") / ("StopCharge") only on real state transitions.
	  * Report whether a mana shield would be available if the player blocked.

	It does NOT move, aim, cast or block. Other modules feed it context:

	  local ManaManager = require(path.to.ManaManager)
	  local mana = ManaManager.new({ Debug = { Enabled = true } }):Start()

	  -- combat module
	  mana:SetIntendedSpell("Gelidus")
	  mana:SetExpectedNextSpell("Snarvindur")
	  if mana:IsReadyFor("Gelidus") then castGelidus() end
	  local canShield = mana:CanManaShield()       -- before choosing to block

	  -- movement / threat module
	  mana:ReportDanger(0.8, "enemy dashing in", 0.5) -- level 0..1, expires after 0.5s
	  mana:SetMobilityRequired(true, "kiting")        -- hard veto on charging
	  mana:SetChargePermission(false, "in open lane") -- explicit veto (nil = no opinion)

	  -- preparation (CombatManager). Preparation and casting are separate: see SpellCaster.
	  mana:PrepareSpell("Viribus", "Snap", 3.0)     -- spell, "Normal"/"Snap", expected cast in ~3s
	  mana.PreparationComplete:Connect(function(spell, castType, manaNow) end)
	  mana:SetIntendedSpell("Gelidus", 3.0)         -- legacy: PrepareSpell with DefaultCastType
	  mana:SetCastTiming(1.5)                       -- revise the estimate later
	  mana:SetShielding(true)                       -- reported by BlockingManager; fires no remote
	  mana:NotifySpellCast("Gelidus")               -- the spend isn't mistaken for decay
	  mana:PredictMana(2, true)                     -- mana in 2s if shielded, not charging

	  mana.StateChanged:Connect(function(newState, oldState, reason) end)

	Confirmed mechanics
	  * Mana only rises while "Charge" is active. There is no passive regen.
	  * After "StopCharge" mana decays, at the same rate it rises (unless measured otherwise).
	  * While mana-shielding (blocking with mana) the decay is slower; rate not yet measured.
	  * Max mana is 100.
	  Consequence: mana is perishable. Charge just in time for the expected cast.
	  mana.ChargingChanged:Connect(function(isCharging, reason) end)

	States
	  Idle         nothing to prepare
	  Charging     charge remote active, working toward target
	  Ready        mana >= target for the intended spell
	  Conserving   mana is short, but charging is not worth it right now (moving, vetoed, too slow)
	  Defensive    under pressure: charging suppressed, shield availability reported
	  Interrupted  charge cancelled (stall, timeout, death, respawn, missing instances), cooling down
]]

local Players = game:GetService("Players")

local LocalPlayer = Players.LocalPlayer

---------------------------------------------------------------------------
-- Minimal signal (no Instances, no BindableEvent serialization)
---------------------------------------------------------------------------
local Signal = {}
Signal.__index = Signal

function Signal.new()
	return setmetatable({ _handlers = {} }, Signal)
end

function Signal:Connect(handler)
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

---------------------------------------------------------------------------
-- Config
-- `false` means "not set" (Lua tables cannot store nil).
---------------------------------------------------------------------------
local DEFAULT_CONFIG = {
	-- Observed target ranges on the 0-100 scale, per cast type.
	-- Max = false: single observed value, no known upper bound (treated as a minimum).
	-- Per entry overrides: SafetyBuffer, RangePosition, MaxIsHard.
	Spells = {
		Gelidus = { Normal = { Min = 85, Max = 100 }, Snap = { Min = 85, Max = 100 } },
		Ignis = { Normal = { Min = 85, Max = 100 }, Snap = { Min = 55, Max = false } },
		Snarvindur = { Normal = { Min = 60, Max = 75 }, Snap = { Min = 25, Max = 30 } },
		Viribus = { Normal = { Min = 25, Max = 35 }, Snap = { Min = 60, Max = 70 } },
		Telorum = { Normal = { Min = 80, Max = 90 }, Snap = { Min = 70, Max = 80 } },
		Armis = { Normal = { Min = 50, Max = false }, Snap = { Min = 70, Max = 80 } },
	},

	Targeting = {
		DefaultCastType = "Normal",
		RangePosition = 0.3, -- 0 = range minimum, 1 = range maximum; where mana should sit at cast time
		TreatMaxAsHard = true, -- UNVERIFIED: whether exceeding a range's max changes/fails the cast
	},

	Character = {
		LiveFolderName = "Live",
		ManaName = "Mana",
		NetworkName = "Network",
		WaitTimeout = 10,
	},

	MaxMana = {
		Override = 100, -- confirmed in-game
		AttributeNames = { "MaxMana", "ManaMax" }, -- checked on the character model and the Mana value
		ValueNames = { "MaxMana" }, -- sibling ValueBase instances under the character model
	},

	Remote = {
		ChargeCommand = "Charge",
		StopCommand = "StopCharge",
		MinStartInterval = 0.25, -- min seconds between a stop and the next start (stops are never delayed)
	},

	ChargeSettings = {
		UpdateInterval = 0.1,
		StopWhenReady = true, -- false: keep charging to confirmed MaxMana once started
		AllowChargeWhileMoving = true, -- charging only slows walking; set false to require standing still
		MovingThreshold = 0.1, -- Humanoid.MoveDirection magnitude counted as "moving"
		MaxChargeDuration = 8, -- hard cap on a single charge session (seconds)
		StallTimeout = 1.5, -- no mana gain for this long while charging => stop
		RetryCooldown = 1.0, -- wait after an interrupted charge before trying again
		MaxSafeChargeTime = 4, -- at danger 0, the longest charge we are willing to commit to
		RateSmoothing = 0.3, -- EMA weight for measured charge rate (mana/sec)
	},

	-- Mana per second. `false` = use the in-game measurement (logged as it is learned).
	-- No rates are assumed; fill these in once measured.
	Rates = {
		ChargeRate = false,
		DecayRate = false, -- normal post-charge decay
		ShieldDecayRate = false, -- decay while mana-shielding (expected < DecayRate)
		DecayMatchesChargeRate = true, -- confirmed: until decay is measured, use the charge rate
		DecaySampleMaxStep = 10, -- drops larger than this in one change are treated as spends, not decay
		CastIgnoreWindow = 0.3, -- after NotifySpellCast, ignore drops for this long when measuring decay
	},

	Planning = {
		PrepareForNextSpell = true,
		NextSpellDangerCeiling = 0.2, -- only pre-charge for the next spell when danger is this low
		ChainMode = "Max", -- "Max": requirements are thresholds. "Sum": casting consumes mana.
		JustInTimeMargin = 0.5, -- seconds of slack when scheduling a charge before the expected cast
		CastOverdueGrace = 1.0, -- cast timing this far overdue is dropped as stale
		HoldOvershoot = 5, -- timing unknown: overshoot the target so decay doesn't instantly re-trigger Charge
		HoldDangerCeiling = 0.3, -- at max mana with a cast pending, keep charging (decay frozen) only below this danger
		MaxHoldTime = 3, -- ...and only if the cast is at most this many seconds away
	},

	Defense = {
		ShieldReserve = false, -- false = lowest configured spell requirement
		ChargeReserveWhenIdle = false, -- with no intended spell, charge up to ShieldReserve
	},

	Danger = {
		StopThreshold = 0.6, -- enter Defensive at/above this
		ResumeThreshold = 0.35, -- leave Defensive at/below this (hysteresis)
		ExternalTTL = 0.5, -- default lifetime of ReportDanger() calls
		ProximityEnabled = true, -- built-in fallback threat sensor until a movement module exists
		ProximityRadius = 35, -- studs: anything closer starts raising danger
		CriticalRadius = 12, -- studs: danger = 1 at or inside this distance
		IgnoreNames = {}, -- [modelName] = true for allies / non-threats in workspace.Live
	},

	Debug = {
		Enabled = true,
		LogReasonChanges = false, -- also log when the reason changes within the same state (noisy)
		Prefix = "[ManaManager]",
	},
}

local function deepCopy(source)
	local copy = {}
	for key, value in pairs(source) do
		copy[key] = if type(value) == "table" then deepCopy(value) else value
	end
	return copy
end

local function deepMerge(base, overrides)
	local merged = deepCopy(base)
	if overrides then
		for key, value in pairs(overrides) do
			if type(value) == "table" and type(merged[key]) == "table" then
				merged[key] = deepMerge(merged[key], value)
			else
				merged[key] = if type(value) == "table" then deepCopy(value) else value
			end
		end
	end
	return merged
end

---------------------------------------------------------------------------
-- Module
---------------------------------------------------------------------------
local States = table.freeze({
	Idle = "Idle",
	Charging = "Charging",
	Ready = "Ready",
	Conserving = "Conserving",
	Defensive = "Defensive",
	Interrupted = "Interrupted",
})

local ManaManager = {}
ManaManager.__index = ManaManager
ManaManager.States = States
ManaManager.DefaultConfig = DEFAULT_CONFIG
ManaManager.Util = { Signal = Signal, deepMerge = deepMerge } -- shared with SpellCaster / BlockingManager

function ManaManager.new(configOverrides)
	local self = setmetatable({}, ManaManager)

	self.Config = deepMerge(DEFAULT_CONFIG, configOverrides)
	self.State = States.Idle
	self.StateReason = "initialised"

	self.StateChanged = Signal.new()
	self.ChargingChanged = Signal.new()
	self.PreparationChanged = Signal.new() -- (spell, castType, ready, mana, reason)
	self.PreparationComplete = Signal.new() -- (spell, castType, mana)
	self.CharacterChanged = Signal.new() -- (model | nil, network | nil)

	self._intendedCastType = nil
	self._nextCastType = nil
	self._preparation = nil
	self._holdingAtCap = false

	-- context from other modules
	self._intendedSpell = nil
	self._nextSpell = nil
	self._externalDanger = 0
	self._externalDangerReason = nil
	self._externalDangerExpiresAt = 0
	self._chargePermission = nil
	self._chargePermissionReason = nil
	self._mobilityRequired = false
	self._mobilityReason = nil
	self._castAt = nil -- os.clock() when the intended spell is expected to be cast
	self._shielding = false
	self._shieldingReason = nil

	-- bound instances
	self._liveFolder = nil
	self._character = nil
	self._manaValue = nil
	self._network = nil
	self._humanoid = nil
	self._bindToken = 0
	self._bindConnections = {}
	self._globalConnections = {}

	-- charge tracking
	self._remoteCharging = false
	self._lastStopAt = -math.huge
	self._chargeStartedAt = 0
	self._lastGainAt = 0
	self._lastManaSample = nil
	self._lastManaSampleAt = 0
	self._chargeRate = nil
	self._decayRateNormal = nil
	self._decayRateShield = nil
	self._loggedRates = {}
	self._ignoreDropsUntil = 0
	self._observedPeakMana = 0
	self._suspectedCap = nil
	self._retryAfter = 0
	self._interruptReason = nil

	self._underPressure = false
	self._updating = false
	self._running = false
	self._destroyed = false

	return self
end

---------------------------------------------------------------------------
-- Logging
---------------------------------------------------------------------------
function ManaManager:_log(fmt, ...)
	if self.Config.Debug.Enabled then
		print(self.Config.Debug.Prefix .. " " .. string.format(fmt, ...))
	end
end

function ManaManager:_warn(fmt, ...)
	warn(self.Config.Debug.Prefix .. " " .. string.format(fmt, ...))
end

function ManaManager:_setState(newState, reason)
	local oldState = self.State
	local stateChanged = oldState ~= newState
	local reasonChanged = self.StateReason ~= reason

	self.State = newState
	self.StateReason = reason

	if stateChanged then
		self:_log("%s -> %s: %s", oldState, newState, reason)
		self.StateChanged:Fire(newState, oldState, reason)
	elseif reasonChanged and self.Config.Debug.LogReasonChanges then
		self:_log("%s (unchanged): %s", newState, reason)
	end
end

---------------------------------------------------------------------------
-- Character binding (auto-detect name, survive respawns)
---------------------------------------------------------------------------
function ManaManager:_resolveCharacterName()
	local character = LocalPlayer.Character
	return if character then character.Name else LocalPlayer.Name
end

function ManaManager:_disconnectBindings()
	for _, connection in ipairs(self._bindConnections) do
		connection:Disconnect()
	end
	table.clear(self._bindConnections)
end

function ManaManager:_resetChargeTracking()
	self._chargeStartedAt = 0
	self._lastGainAt = 0
	self._lastManaSample = nil
	self._lastManaSampleAt = 0
	self._suspectedCap = nil
	-- _chargeRate is intentionally kept: the regen rate usually survives a respawn
end

function ManaManager:_unbind(reason)
	if self._character == nil then
		return
	end

	self:_log("Unbinding from %s: %s", self._character.Name, reason)
	self:_disconnectBindings()

	self._character = nil
	self._manaValue = nil
	self._network = nil
	self._humanoid = nil

	-- The server-side charge belonged to the old character; it can't be stopped
	-- through a destroyed remote, so just drop our local flag.
	if self._remoteCharging then
		self._remoteCharging = false
		self.ChargingChanged:Fire(false, "character removed")
	end

	self:_resetChargeTracking()
	self._observedPeakMana = 0
	self._shielding = false
	self.CharacterChanged:Fire(nil, nil)
	self:_setState(States.Interrupted, "character unavailable: " .. reason)
end

function ManaManager:_bindAsync(model)
	self._bindToken += 1
	local token = self._bindToken

	task.spawn(function()
		local cfg = self.Config.Character
		local manaValue = model:WaitForChild(cfg.ManaName, cfg.WaitTimeout)
		local network = model:WaitForChild(cfg.NetworkName, cfg.WaitTimeout)

		if token ~= self._bindToken or self._destroyed then
			return -- a newer bind superseded this one
		end
		if not model:IsDescendantOf(workspace) then
			self:_warn("Character %s left workspace before binding finished", model.Name)
			return
		end
		if not manaValue then
			self:_warn("%s has no '%s' after %ds; mana is unreadable, module paused", model:GetFullName(), cfg.ManaName, cfg.WaitTimeout)
			return
		end
		if not (manaValue:IsA("IntValue") or manaValue:IsA("NumberValue")) then
			self:_warn("%s is a %s, expected IntValue or NumberValue; refusing to bind", manaValue:GetFullName(), manaValue.ClassName)
			return
		end
		if not network then
			self:_warn("%s has no '%s' after %ds; charging disabled until it appears", model:GetFullName(), cfg.NetworkName, cfg.WaitTimeout)
			return
		end
		if not network:IsA("BaseRemoteEvent") then
			self:_warn("%s is a %s, expected a RemoteEvent; refusing to bind", network:GetFullName(), network.ClassName)
			return
		end

		if self._character and self._character ~= model then
			self:_unbind("replaced by new character model")
		end

		self._character = model
		self._manaValue = manaValue
		self._network = network
		self._humanoid = model:FindFirstChildOfClass("Humanoid")
		self:_resetChargeTracking()
		self._observedPeakMana = manaValue.Value

		table.insert(self._bindConnections, manaValue.Changed:Connect(function(value)
			self:_onManaChanged(value)
		end))
		table.insert(self._bindConnections, model.AncestryChanged:Connect(function()
			if not model:IsDescendantOf(workspace) then
				self:_unbind("character model removed")
			end
		end))
		table.insert(self._bindConnections, manaValue.AncestryChanged:Connect(function()
			if not manaValue:IsDescendantOf(model) then
				self:_unbind("Mana value removed")
			end
		end))
		table.insert(self._bindConnections, network.AncestryChanged:Connect(function()
			if not network:IsDescendantOf(model) then
				self:_unbind("Network remote removed")
			end
		end))
		if self._humanoid then
			table.insert(self._bindConnections, self._humanoid.Died:Connect(function()
				self:StopCharging("character died")
				self:_setState(States.Interrupted, "character died")
			end))
		end

		local maxMana, maxSource = self:GetMaxMana()
		self:_log(
			"Bound to %s (mana=%d, maxMana=%s via %s)",
			model.Name,
			manaValue.Value,
			if maxMana then tostring(maxMana) else "unknown",
			maxSource
		)
		self.CharacterChanged:Fire(model, network)
		self:_setState(States.Idle, "bound to " .. model.Name)
		self:Update()
	end)
end

function ManaManager:_watchCharacter()
	local cfg = self.Config.Character
	local live = workspace:WaitForChild(cfg.LiveFolderName, cfg.WaitTimeout)
	if not live then
		self:_warn("workspace.%s not found after %ds; still waiting", cfg.LiveFolderName, cfg.WaitTimeout)
		live = workspace:WaitForChild(cfg.LiveFolderName)
	end
	if self._destroyed then
		return
	end
	self._liveFolder = live

	local function consider(child)
		if child:IsA("Model") and child.Name == self:_resolveCharacterName() and child ~= self._character then
			self:_bindAsync(child)
		end
	end

	table.insert(self._globalConnections, live.ChildAdded:Connect(consider))
	table.insert(self._globalConnections, LocalPlayer.CharacterAdded:Connect(function(character)
		local model = live:FindFirstChild(character.Name)
		if model then
			consider(model)
		end -- otherwise ChildAdded catches it when it lands in Live
	end))

	local existing = live:FindFirstChild(self:_resolveCharacterName())
	if existing then
		consider(existing)
	end
end

---------------------------------------------------------------------------
-- Readings
---------------------------------------------------------------------------
function ManaManager:GetMana()
	local manaValue = self._manaValue
	if manaValue and manaValue.Parent then
		return manaValue.Value
	end
	return nil
end

-- Returns maxMana, source. Only confirmed sources count; the observed peak
-- is a lower bound and is never treated as the maximum.
function ManaManager:GetMaxMana()
	local cfg = self.Config.MaxMana
	if type(cfg.Override) == "number" then
		return cfg.Override, "config override"
	end

	local model = self._character
	if model then
		for _, name in ipairs(cfg.AttributeNames) do
			local fromModel = model:GetAttribute(name)
			if type(fromModel) == "number" then
				return fromModel, "attribute " .. name
			end
			if self._manaValue then
				local fromMana = self._manaValue:GetAttribute(name)
				if type(fromMana) == "number" then
					return fromMana, "Mana attribute " .. name
				end
			end
		end
		for _, name in ipairs(cfg.ValueNames) do
			local valueObject = model:FindFirstChild(name)
			if valueObject and (valueObject:IsA("IntValue") or valueObject:IsA("NumberValue")) then
				return valueObject.Value, "value " .. name
			end
		end
	end

	return nil, "unknown"
end

function ManaManager:GetNetwork()
	local network = self._network
	return if network and network.Parent then network else nil
end

function ManaManager:GetCharacter()
	return self._character
end

function ManaManager:IsMobilityRequired()
	return self._mobilityRequired, self._mobilityReason
end

function ManaManager:HasMeasuredShieldDecay()
	return type(self.Config.Rates.ShieldDecayRate) == "number" or self._decayRateShield ~= nil
end

function ManaManager:GetObservedPeakMana()
	return self._observedPeakMana, self._suspectedCap
end

function ManaManager:IsMoving()
	local humanoid = self._humanoid
	if not humanoid or not humanoid.Parent then
		humanoid = self._character and self._character:FindFirstChildOfClass("Humanoid")
		self._humanoid = humanoid
	end
	return humanoid ~= nil and humanoid.MoveDirection.Magnitude > self.Config.ChargeSettings.MovingThreshold
end

function ManaManager:EstimateChargeTime(fromMana, toMana)
	if toMana <= fromMana then
		return 0
	end
	local rate = self:GetChargeRate()
	if rate and rate > 0 then
		return (toMana - fromMana) / rate
	end
	return nil
end

local RATE_FIELDS = { Charge = "_chargeRate", Decay = "_decayRateNormal", ShieldDecay = "_decayRateShield" }

function ManaManager:_recordRate(kind, sample)
	local field = RATE_FIELDS[kind]
	local alpha = self.Config.ChargeSettings.RateSmoothing
	local previous = self[field]
	local smoothed = if previous then previous + alpha * (sample - previous) else sample
	self[field] = smoothed

	local logged = self._loggedRates[kind]
	if logged == nil or math.abs(smoothed - logged) > logged * 0.1 then
		self._loggedRates[kind] = smoothed
		self:_log("Measured %s rate: %.2f mana/s", kind, smoothed)
		if kind == "ShieldDecay" and self._decayRateNormal then
			self:_log("Shield slows decay to %.0f%% of normal (%.2f vs %.2f)", smoothed / self._decayRateNormal * 100, smoothed, self._decayRateNormal)
		end
	end
end

function ManaManager:GetChargeRate()
	local configured = self.Config.Rates.ChargeRate
	if type(configured) == "number" then
		return configured, "config"
	end
	if self._chargeRate then
		return self._chargeRate, "measured"
	end
	return nil, "unmeasured"
end

-- Returns decay rate (mana/s) after charging stops, and where it came from.
function ManaManager:GetDecayRate(shielded)
	local rates = self.Config.Rates
	local note = ""
	if shielded then
		if type(rates.ShieldDecayRate) == "number" then
			return rates.ShieldDecayRate, "config shield rate"
		end
		if self._decayRateShield then
			return self._decayRateShield, "measured shield rate"
		end
		-- Unmeasured shield benefit: plan with the normal rate so we never over-promise.
		note = ", shield rate unmeasured"
	end
	if type(rates.DecayRate) == "number" then
		return rates.DecayRate, "config" .. note
	end
	if self._decayRateNormal then
		return self._decayRateNormal, "measured" .. note
	end
	if rates.DecayMatchesChargeRate then
		local chargeRate, source = self:GetChargeRate()
		if chargeRate then
			return chargeRate, "= charge rate (" .. source .. ")" .. note
		end
	end
	return nil, "unmeasured"
end

-- Mana `seconds` from now if not charging. nil if decay is unknown.
function ManaManager:PredictMana(seconds, shielded)
	local mana = self:GetMana()
	if shielded == nil then
		shielded = self._shielding
	end
	local rate = self:GetDecayRate(shielded)
	if mana == nil or rate == nil then
		return nil
	end
	return math.max(mana - rate * seconds, 0)
end

-- Seconds until mana decays below `threshold` (0 if already below, nil if unknown).
function ManaManager:GetTimeUntilBelow(threshold, shielded)
	local mana = self:GetMana()
	local rate = self:GetDecayRate(if shielded == nil then self._shielding else shielded)
	if mana == nil or rate == nil or rate <= 0 then
		return nil
	end
	return math.max(mana - threshold, 0) / rate
end

function ManaManager:GetTimeUntilCast()
	if self._castAt == nil then
		return nil
	end
	local remaining = self._castAt - os.clock()
	if remaining < -self.Config.Planning.CastOverdueGrace then
		self:_log("Expected cast is %.1fs overdue; timing dropped, treating cast as imminent", -remaining)
		self._castAt = nil
		return nil
	end
	return math.max(remaining, 0)
end

function ManaManager:_onManaChanged(value)
	local now = os.clock()

	if value > self._observedPeakMana then
		self._observedPeakMana = value
	end
	if self._suspectedCap and value > self._suspectedCap then
		self:_log("Mana %d exceeded suspected cap %d; cap discarded", value, self._suspectedCap)
		self._suspectedCap = nil
	end

	local previous = self._lastManaSample
	local elapsed = now - self._lastManaSampleAt
	if previous and elapsed > 0 then
		if self._remoteCharging and value > previous then
			self:_recordRate("Charge", (value - previous) / elapsed)
			self._lastGainAt = now
		elseif not self._remoteCharging and value < previous and now >= self._ignoreDropsUntil then
			local drop = previous - value
			if drop <= self.Config.Rates.DecaySampleMaxStep then
				self:_recordRate(if self._shielding then "ShieldDecay" else "Decay", drop / elapsed)
			else
				self:_log("Mana dropped %d at once; treated as a spend, not decay", drop)
			end
		end
	end

	self._lastManaSample = value
	self._lastManaSampleAt = now

	-- React immediately so we stop on the exact tick the target is hit.
	if self._remoteCharging then
		self:Update()
	end
end

---------------------------------------------------------------------------
-- Requirements and targets
-- Each spell has a mana range per cast type (Normal = left click, Snap = right click).
-- Ranges are observed target windows, not verified activation thresholds.
---------------------------------------------------------------------------
local CAST_TYPES = { Normal = true, Snap = true }
ManaManager.CastTypes = table.freeze({ Normal = "Normal", Snap = "Snap" })

function ManaManager:_resolveCastType(castType)
	castType = castType or self.Config.Targeting.DefaultCastType
	if CAST_TYPES[castType] then
		return castType
	end
	return nil
end

function ManaManager:_isHardMax(entry)
	if entry.MaxIsHard ~= nil then
		return entry.MaxIsHard
	end
	return self.Config.Targeting.TreatMaxAsHard
end

-- Returns min, max (nil = no known upper bound), entry, description.
function ManaManager:GetSpellRange(spellName, castType)
	local spell = self.Config.Spells[spellName]
	if not spell then
		return nil, nil, nil, "unknown spell " .. tostring(spellName)
	end
	local resolved = self:_resolveCastType(castType)
	if not resolved then
		return nil, nil, nil, "unknown cast type " .. tostring(castType)
	end
	local entry = spell[resolved]
	if type(entry) ~= "table" or type(entry.Min) ~= "number" then
		return nil, nil, nil, string.format("%s %s has no Min configured", spellName, resolved)
	end
	local max = if type(entry.Max) == "number" then entry.Max else nil
	return entry.Min, max, entry, string.format("%s %s range %d-%s", spellName, resolved, entry.Min, if max then tostring(max) else "?")
end

function ManaManager:GetSpellRequirement(spellName, castType)
	local min, _, _, description = self:GetSpellRange(spellName, castType)
	return min, description
end

-- Where in the range mana should sit at the moment of the cast. Deliberately not the top:
-- every point above the minimum costs charge time, slowed movement and more to lose to decay.
-- Returns target, hardMax (nil if the ceiling isn't enforced/known), description.
function ManaManager:GetSpellTarget(spellName, castType)
	local min, max, entry, description = self:GetSpellRange(spellName, castType)
	if not min then
		return nil, nil, description
	end
	local buffer = entry.SafetyBuffer or 0
	local target
	if max then
		local position = if type(entry.RangePosition) == "number" then entry.RangePosition else self.Config.Targeting.RangePosition
		target = math.min(math.ceil(min + math.clamp(position, 0, 1) * (max - min)) + buffer, max)
	else
		target = min + buffer
	end
	local hardMax = if max and self:_isHardMax(entry) then max else nil
	return target, hardMax, description
end

function ManaManager:IsReadyFor(spellName, castType)
	local mana = self:GetMana()
	local min, max, entry = self:GetSpellRange(spellName, castType)
	if mana == nil or min == nil or mana < min then
		return false
	end
	if max and self:_isHardMax(entry) and mana > max then
		return false
	end
	return true
end

-- Returns target, description, upper (hard ceiling for this preparation, or nil).
function ManaManager:CalculateTargetMana(danger)
	danger = danger or (self:GetDanger())
	local planning = self.Config.Planning
	local spell, castType = self._intendedSpell, self._intendedCastType
	local target, upper, reason = nil, nil, nil

	if spell then
		local spellTarget, hardMax, description = self:GetSpellTarget(spell, castType)
		if spellTarget then
			target, upper = spellTarget, hardMax
			reason = string.format("%s %s -> aim %d (%s)", spell, castType, spellTarget, description)
		else
			self:_warn("No usable range for %s %s: %s", tostring(spell), tostring(castType), description)
		end
	end

	-- Pre-charge for the follow-up only when nobody is close enough to punish the slowdown,
	-- and never past the current spell's ceiling (that would ruin the current cast).
	local nextSpell, nextType = self._nextSpell, self._nextCastType
	if nextSpell and planning.PrepareForNextSpell and danger <= planning.NextSpellDangerCeiling then
		local nextTarget, nextUpper = self:GetSpellTarget(nextSpell, nextType)
		if nextTarget then
			local combined
			if target and planning.ChainMode == "Sum" then
				combined = (self:GetSpellRequirement(spell, castType)) + nextTarget
			else
				combined = math.max(target or 0, nextTarget)
			end
			if upper and combined > upper then
				reason = string.format("%s; %s %s not pre-charged (needs %d, ceiling %d)", reason, nextSpell, nextType, combined, upper)
			elseif combined ~= target then
				reason = string.format("%s; +%s %s -> %d (%s chain)", reason or "no current spell", nextSpell, nextType, combined, planning.ChainMode)
				if target == nil then
					upper = nextUpper
				end
				target = combined
			end
		end
	end

	if target == nil and self.Config.Defense.ChargeReserveWhenIdle then
		local reserve = self:GetShieldReserve()
		if reserve then
			target = reserve
			reason = string.format("idle shield reserve %d", reserve)
		end
	end

	if target then
		local maxMana = self:GetMaxMana()
		if maxMana and target > maxMana then
			reason = string.format("%s (clamped %d -> max %d)", reason, target, maxMana)
			target = maxMana
		end
	end

	return target, reason, upper
end

---------------------------------------------------------------------------
-- Preparation interface (CombatManager -> ManaManager)
---------------------------------------------------------------------------
-- castIn: seconds until the cast is expected (nil = unknown, treated as imminent).
function ManaManager:PrepareSpell(spellName, castType, castIn)
	local resolved = self:_resolveCastType(castType)
	if not resolved then
		self:_warn("PrepareSpell rejected: unknown cast type %q (use Normal or Snap)", tostring(castType))
		return false, "unknown cast type"
	end
	local min, max, _, description = self:GetSpellRange(spellName, resolved)
	if not min then
		self:_warn("PrepareSpell rejected: %s", description)
		return false, description
	end

	local changed = self._intendedSpell ~= spellName or self._intendedCastType ~= resolved
	if changed then
		local target = self:GetSpellTarget(spellName, resolved)
		self:_log("PrepareSpell %s %s: %s, aiming for %d", spellName, resolved, description, target)
		self._intendedSpell = spellName
		self._intendedCastType = resolved
		self._castAt = nil -- timing belonged to the previous request
		self._preparation = { Spell = spellName, CastType = resolved, RequestedAt = os.clock(), Ready = false }
	end
	if castIn ~= nil then
		self:_setCastTiming(castIn)
	end
	if changed or castIn ~= nil then
		self:Update()
	end
	return true
end

function ManaManager:CancelPreparation(reason)
	if self._preparation then
		self:_log("Preparation for %s %s cancelled: %s", self._preparation.Spell, self._preparation.CastType, reason or "no reason given")
	end
	self._preparation = nil
	self._intendedSpell = nil
	self._intendedCastType = nil
	self._castAt = nil
	self:Update()
end

function ManaManager:GetPreparation()
	local prep = self._preparation
	if not prep then
		return nil
	end
	return prep.Spell, prep.CastType, prep.Ready
end

-- Ready = mana inside the spell's window and charging finished (or pinned at max for the cast).
function ManaManager:_refreshPreparation()
	local prep = self._preparation
	if not prep then
		return
	end

	local mana = self:GetMana()
	local min, max = self:GetSpellRange(prep.Spell, prep.CastType)
	local ready, why
	if mana == nil or min == nil then
		ready, why = false, "mana or range unavailable"
	elseif not self:IsReadyFor(prep.Spell, prep.CastType) then
		ready = false
		why = if mana < min
			then string.format("mana %d below %d", mana, min)
			else string.format("mana %d above ceiling %d", mana, max)
	elseif self._remoteCharging and not self._holdingAtCap then
		ready, why = false, string.format("mana %d in range, still charging to stop point", mana)
	else
		ready = true
		local castIn = self:GetTimeUntilCast()
		local predicted = if castIn then self:PredictMana(castIn) else nil
		why = if predicted
			then string.format("mana %d in range; ~%.0f expected at cast in %.1fs", mana, predicted, castIn)
			else string.format("mana %d in range (it decays from here)", mana)
	end

	if ready ~= prep.Ready then
		prep.Ready = ready
		self:_log("Preparation %s %s %s: %s", prep.Spell, prep.CastType, if ready then "COMPLETE" else "lost", why)
		self.PreparationChanged:Fire(prep.Spell, prep.CastType, ready, mana, why)
		if ready then
			self.PreparationComplete:Fire(prep.Spell, prep.CastType, mana)
		end
	end
end

---------------------------------------------------------------------------
-- Danger and defence
---------------------------------------------------------------------------
function ManaManager:_proximityDanger()
	local cfg = self.Config.Danger
	local model = self._character
	local live = self._liveFolder
	if not cfg.ProximityEnabled or not model or not live then
		return 0, nil
	end

	local root = model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
	if not root or not root:IsA("BasePart") then
		return 0, nil
	end

	local nearestDistance, nearestName = math.huge, nil
	for _, other in ipairs(live:GetChildren()) do
		if other ~= model and other:IsA("Model") and not cfg.IgnoreNames[other.Name] then
			local otherRoot = other:FindFirstChild("HumanoidRootPart") or other.PrimaryPart
			if otherRoot and otherRoot:IsA("BasePart") then
				local otherHumanoid = other:FindFirstChildOfClass("Humanoid")
				if not otherHumanoid or otherHumanoid.Health > 0 then
					local distance = (otherRoot.Position - root.Position).Magnitude
					if distance < nearestDistance then
						nearestDistance, nearestName = distance, other.Name
					end
				end
			end
		end
	end

	if nearestName == nil or nearestDistance >= cfg.ProximityRadius then
		return 0, nil
	end
	local span = math.max(cfg.ProximityRadius - cfg.CriticalRadius, 1e-3)
	local level = math.clamp((cfg.ProximityRadius - nearestDistance) / span, 0, 1)
	return level, string.format("%s at %.1f studs", nearestName, nearestDistance)
end

-- Returns level (0..1), reason. Highest of external report and proximity.
function ManaManager:GetDanger()
	local level, reason = 0, "clear"

	if os.clock() < self._externalDangerExpiresAt and self._externalDanger > level then
		level, reason = self._externalDanger, self._externalDangerReason or "reported"
	end

	local proximity, proximityReason = self:_proximityDanger()
	if proximity > level then
		level, reason = proximity, proximityReason
	end

	return level, reason
end

function ManaManager:_updatePressure(danger)
	local cfg = self.Config.Danger
	if self._underPressure then
		if danger <= cfg.ResumeThreshold then
			self._underPressure = false
		end
	elseif danger >= cfg.StopThreshold then
		self._underPressure = true
	end
	return self._underPressure
end

function ManaManager:GetShieldReserve()
	local configured = self.Config.Defense.ShieldReserve
	if type(configured) == "number" then
		return configured
	end
	-- UNVERIFIED: "mana available for a spell" read as the lowest minimum of any configured cast.
	local lowest = nil
	for spellName in pairs(self.Config.Spells) do
		for castType in pairs(CAST_TYPES) do
			local requirement = self:GetSpellRequirement(spellName, castType)
			if requirement and (lowest == nil or requirement < lowest) then
				lowest = requirement
			end
		end
	end
	return lowest
end

-- How long the shield reserve survives decay, blocking vs. not. Pure information for
-- the combat module; nothing here assumes how or when the shield actually triggers.
function ManaManager:_describeShieldWindow()
	local reserve = self:GetShieldReserve()
	if reserve == nil then
		return "shield window unknown (no reserve)"
	end
	local normal = self:GetTimeUntilBelow(reserve, false)
	local shielded, shieldSource = self:GetTimeUntilBelow(reserve, true), select(2, self:GetDecayRate(true))
	if normal == nil then
		return "shield window unknown (decay unmeasured)"
	end
	return string.format("above reserve for ~%.1fs unshielded / ~%.1fs shielded (%s)", normal, shielded or normal, shieldSource)
end

-- For the future combat module: is blocking backed by a mana shield right now?
function ManaManager:CanManaShield()
	local mana = self:GetMana()
	local reserve = self:GetShieldReserve()
	if mana == nil then
		return false, "mana unreadable"
	end
	if reserve == nil then
		return false, "no shield reserve configured"
	end
	if mana >= reserve then
		return true, string.format("mana %d >= shield reserve %d", mana, reserve)
	end
	return false, string.format("mana %d < shield reserve %d", mana, reserve)
end

---------------------------------------------------------------------------
-- Safety gate
---------------------------------------------------------------------------
function ManaManager:CanSafelyCharge(mana, target, danger)
	local chargeSettings = self.Config.ChargeSettings

	if not self._network or not self._network.Parent then
		return false, "Network remote unavailable"
	end
	if self._humanoid and self._humanoid.Health <= 0 then
		return false, "character is dead"
	end
	if self._underPressure then
		return false, "under pressure"
	end
	if self._chargePermission == false then
		return false, "charging vetoed: " .. (self._chargePermissionReason or "no reason given")
	end
	if self._mobilityRequired then
		return false, "mobility required: " .. (self._mobilityReason or "no reason given")
	end
	if not chargeSettings.AllowChargeWhileMoving and self:IsMoving() then
		return false, "player is moving (AllowChargeWhileMoving = false)"
	end
	if self._suspectedCap and target > self._suspectedCap and mana >= self._suspectedCap then
		return false, string.format("target %d is above the suspected mana cap %d", target, self._suspectedCap)
	end

	local eta = self:EstimateChargeTime(mana, target)
	if eta then
		local dangerScale = math.clamp(1 - danger / self.Config.Danger.StopThreshold, 0, 1)
		local allowed = chargeSettings.MaxSafeChargeTime * dangerScale
		if eta > allowed and not self._remoteCharging then
			return false, string.format("charge needs ~%.1fs, only %.1fs is acceptable at danger %.2f", eta, allowed, danger)
		end
		return true, string.format("ETA ~%.1fs at danger %.2f", eta, danger)
	end
	return true, "charge rate not measured yet"
end

---------------------------------------------------------------------------
-- Remote control (only on transitions)
---------------------------------------------------------------------------
function ManaManager:_fire(command)
	local network = self._network
	if not network or not network.Parent then
		return false, "Network remote missing"
	end
	local ok, err = pcall(network.FireServer, network, command)
	if not ok then
		self:_warn("FireServer(%q) failed: %s", command, tostring(err))
		return false, tostring(err)
	end
	return true
end

function ManaManager:StartCharging(reason)
	if self._remoteCharging then
		return true
	end

	local now = os.clock()
	if now - self._lastStopAt < self.Config.Remote.MinStartInterval then
		return false, "start rate-limited"
	end

	local ok, err = self:_fire(self.Config.Remote.ChargeCommand)
	if not ok then
		self._retryAfter = now + self.Config.ChargeSettings.RetryCooldown
		self._interruptReason = "Charge remote failed: " .. err
		return false, err
	end

	self._remoteCharging = true
	self._chargeStartedAt = now
	self._lastGainAt = now
	self._lastManaSample = self:GetMana()
	self._lastManaSampleAt = now
	self:_log("Charge ON: %s", reason)
	self.ChargingChanged:Fire(true, reason)
	return true
end

-- Stopping is never rate-limited: lingering in the slowed state is the costly failure.
function ManaManager:StopCharging(reason)
	if not self._remoteCharging then
		return true
	end

	local ok, err = self:_fire(self.Config.Remote.StopCommand)
	if not ok and self._network and self._network.Parent then
		-- Remote exists but the call errored: keep the flag so the next tick retries.
		return false, err
	end

	self._remoteCharging = false
	self._lastStopAt = os.clock()
	-- decay starts now; measure it from here, not from the last gain
	self._lastManaSample = self:GetMana()
	self._lastManaSampleAt = self._lastStopAt
	self:_log("Charge OFF: %s (mana now decays)", reason)
	self.ChargingChanged:Fire(false, reason)
	return true
end

function ManaManager:IsCharging()
	return self._remoteCharging
end

---------------------------------------------------------------------------
-- Decision loop
---------------------------------------------------------------------------
function ManaManager:_checkChargeHealth(mana)
	if not self._remoteCharging then
		return true
	end
	local chargeSettings = self.Config.ChargeSettings
	local now = os.clock()

	if now - self._chargeStartedAt > chargeSettings.MaxChargeDuration then
		return false, string.format("charge exceeded %.1fs cap", chargeSettings.MaxChargeDuration)
	end

	if now - self._lastGainAt > chargeSettings.StallTimeout then
		local maxMana = self:GetMaxMana()
		if maxMana and mana >= maxMana then
			return true -- pinned at max; whether to keep holding is the planner's call
		end
		if mana > 0 and mana >= self._observedPeakMana then
			self._suspectedCap = mana
			self:_warn("Mana plateaued at %d while charging; this may be max mana. Set Config.MaxMana.Override once confirmed.", mana)
		end
		return false, string.format("no mana gain for %.1fs (server may have rejected Charge, or mana is capped)", chargeSettings.StallTimeout)
	end

	return true
end

-- Mana is perishable: once charging stops it decays. The plan answers three questions:
--   stopAt          where charging should stop so the mana still covers `target` at cast time
--   needsMana       will mana be short at cast time if we do nothing?
--   startIn         how long we can wait before charging and still make it (just in time)
function ManaManager:_planCharge(mana, target, upper)
	local planning = self.Config.Planning
	local maxMana = self:GetMaxMana()
	local castIn = self:GetTimeUntilCast()
	local decayRate, decaySource = self:GetDecayRate(self._shielding)
	local plan = { castIn = castIn, decayRate = decayRate, startIn = 0, capped = false }

	if castIn ~= nil and decayRate ~= nil then
		plan.timed = true
		plan.stopAt = target + math.ceil(decayRate * castIn)
		plan.predictedAtCast = mana - decayRate * castIn
		plan.needsMana = plan.predictedAtCast < target
		plan.why = string.format(
			"cast in %.1fs, decay %.2f/s (%s%s) -> ~%.0f at cast",
			castIn,
			decayRate,
			decaySource,
			if self._shielding then ", shielding" else "",
			math.max(plan.predictedAtCast, 0)
		)
	else
		-- No timing: treat the cast as imminent. While charging, overshoot a little so
		-- the first second of decay doesn't immediately drop us under and re-fire Charge.
		plan.timed = false
		plan.stopAt = target + (if self._remoteCharging then planning.HoldOvershoot else 0)
		plan.predictedAtCast = mana
		plan.needsMana = mana < target
		plan.why = if castIn == nil
			then "cast timing unknown, treated as imminent (mana will decay if unused)"
			else "decay rate unmeasured, decay ignored"
	end

	if self._remoteCharging and not self.Config.ChargeSettings.StopWhenReady and maxMana then
		plan.stopAt = maxMana
	end
	if maxMana and plan.stopAt >= maxMana then
		plan.stopAt = maxMana
		plan.capped = true
	end
	-- The spell's ceiling beats decay compensation: arriving early with too much mana
	-- is a broken cast, arriving a little low is fixed by a just-in-time top-up.
	if upper and plan.stopAt > upper then
		plan.why = string.format("%s; stop point %d limited to range ceiling %d", plan.why, plan.stopAt, upper)
		plan.stopAt = upper
		plan.capped = maxMana ~= nil and upper >= maxMana
	end

	-- Just in time: every second charged early is a second of decay (and slowed movement) wasted.
	if plan.timed and not self._remoteCharging then
		local chargeRate = self:GetChargeRate()
		if chargeRate and chargeRate > 0 then
			local eta = math.max(plan.stopAt - mana, 0) / chargeRate
			plan.startIn = castIn - eta - planning.JustInTimeMargin
		end
	end

	return plan
end

-- At max mana with the cast still too far away to survive decay: keep charging
-- (mana frozen at max, movement slowed) or stop and top up again later?
function ManaManager:_shouldHoldAtCap(mana, target, plan, danger)
	local planning = self.Config.Planning
	if danger > planning.HoldDangerCeiling then
		return false, string.format("danger %.2f > %.2f, mobility wins over preserving mana", danger, planning.HoldDangerCeiling)
	end
	if plan.castIn > planning.MaxHoldTime then
		return false, string.format("cast %.1fs away > MaxHoldTime %.1fs; will top up again just in time", plan.castIn, planning.MaxHoldTime)
	end
	local safe, safeReason = self:CanSafelyCharge(mana, plan.stopAt, danger)
	if not safe then
		return false, safeReason
	end
	return true, string.format(
		"cast in %.1fs; stopping now leaves ~%.0f < %d at cast",
		plan.castIn,
		math.max(plan.predictedAtCast, 0),
		target
	)
end

function ManaManager:_step()
	self._holdingAtCap = false
	local mana = self:GetMana()
	if mana == nil then
		self:StopCharging("mana unreadable")
		self:_setState(States.Interrupted, "mana value unavailable")
		return
	end

	local now = os.clock()
	local chargeSettings = self.Config.ChargeSettings
	local danger, dangerReason = self:GetDanger()
	local pressured = self:_updatePressure(danger)
	local target, targetReason, upper = self:CalculateTargetMana(danger)

	-- 1. Survival beats preparation.
	if pressured then
		self:StopCharging(string.format("pressure %.2f: %s", danger, dangerReason))
		local canShield, shieldReason = self:CanManaShield()
		self:_setState(States.Defensive, string.format(
			"danger %.2f (%s); shield %s, %s; %s",
			danger,
			dangerReason,
			if canShield then "available" else "unavailable",
			shieldReason,
			self:_describeShieldWindow()
		))
		return
	end

	-- 2. A charge that isn't producing mana is pure exposure.
	local healthy, healthReason = self:_checkChargeHealth(mana)
	if not healthy then
		self:StopCharging(healthReason)
		self._retryAfter = now + chargeSettings.RetryCooldown
		self._interruptReason = healthReason
		self:_setState(States.Interrupted, healthReason)
		return
	end

	-- 3. Nothing to prepare, or already prepared.
	if target == nil then
		self:StopCharging("no mana target")
		self:_setState(States.Idle, "no intended spell and no idle reserve requested")
		return
	end

	-- Too much mana for this cast (e.g. switched from Gelidus to Viribus Normal). Mana can't be
	-- dumped on command, so the only lever is letting it decay into the window.
	if upper and mana > upper then
		self:StopCharging(string.format("mana %d above ceiling %d", mana, upper))
		local wait = self:GetTimeUntilBelow(upper)
		self:_setState(States.Conserving, string.format(
			"mana %d above %s ceiling %d; waiting %s for decay to bring it into range",
			mana,
			targetReason,
			upper,
			if wait then string.format("~%.1fs", wait) else "(decay unmeasured)"
		))
		return
	end

	local plan = self:_planCharge(mana, target, upper)
	local readyState = if self._intendedSpell then States.Ready else States.Idle

	if mana >= plan.stopAt then
		if self._remoteCharging and plan.capped and plan.needsMana then
			local hold, holdReason = self:_shouldHoldAtCap(mana, target, plan, danger)
			if hold then
				self._holdingAtCap = true
				self:_setState(States.Charging, "holding at max mana: " .. holdReason)
				return
			end
			self:StopCharging("at max mana, not holding: " .. holdReason)
		else
			self:StopCharging(string.format("stop point reached (%d/%d): %s", mana, plan.stopAt, plan.why))
		end
		self:_setState(readyState, string.format("mana %d (target %d): %s; %s", mana, target, targetReason, plan.why))
		return
	end

	-- 4. Mana is short now or will be by the cast. When should we charge?
	if not self._remoteCharging then
		if not plan.needsMana then
			self:_setState(readyState, string.format("mana %d covers %d through the cast: %s", mana, target, plan.why))
			return
		end
		if plan.startIn > 0 then
			local waitingState = if mana >= target then readyState else States.Conserving
			self:_setState(waitingState, string.format(
				"delaying charge %.1fs: need %d by cast, charging now would only decay (%s)",
				plan.startIn,
				target,
				plan.why
			))
			return
		end
	end

	if now < self._retryAfter then
		self:_setState(States.Interrupted, string.format(
			"retrying in %.1fs after: %s",
			self._retryAfter - now,
			self._interruptReason or "interruption"
		))
		return
	end

	local safe, safeReason = self:CanSafelyCharge(mana, plan.stopAt, danger)
	if not safe then
		self:StopCharging(safeReason)
		self:_setState(States.Conserving, string.format(
			"need %d by cast, have %d; not charging: %s (mana keeps decaying)",
			target,
			mana,
			safeReason
		))
		return
	end

	local decision = string.format("%d -> %d; %s; %s; %s", mana, plan.stopAt, targetReason, plan.why, safeReason)
	self:StartCharging(decision)
	if self._remoteCharging then
		self:_setState(States.Charging, decision)
	end
end

function ManaManager:Update()
	if self._updating or self._destroyed then
		return
	end
	self._updating = true
	local ok, err = xpcall(function()
		self:_step()
		self:_refreshPreparation()
	end, debug.traceback)
	self._updating = false
	if not ok then
		self:_warn("Update failed:\n%s", tostring(err))
	end
end

---------------------------------------------------------------------------
-- Inputs from other modules
---------------------------------------------------------------------------
-- Kept for compatibility: PrepareSpell with the default cast type (nil cancels).
function ManaManager:SetIntendedSpell(spellName, castIn)
	if spellName == nil then
		self:CancelPreparation("intended spell cleared")
		return true
	end
	return self:PrepareSpell(spellName, nil, castIn)
end

function ManaManager:_setCastTiming(castIn)
	if castIn == nil then
		if self._castAt then
			self:_log("Cast timing cleared; treating cast as imminent")
		end
		self._castAt = nil
		return
	end
	castIn = math.max(tonumber(castIn) or 0, 0)
	self._castAt = os.clock() + castIn
	self:_log("Expect to cast %s in %.1fs", tostring(self._intendedSpell), castIn)
end

-- Revise when the intended spell is expected to be cast (seconds from now, nil = unknown).
function ManaManager:SetCastTiming(castIn)
	self:_setCastTiming(castIn)
	self:Update()
end

-- Reported by the combat module while the player blocks with mana. No remote is fired;
-- this only switches which decay rate predictions (and measurements) use.
function ManaManager:SetShielding(active, reason)
	active = active == true
	if self._shielding ~= active then
		self._shielding = active
		self._shieldingReason = reason
		-- don't let one decay sample straddle both regimes
		self._lastManaSample = self:GetMana()
		self._lastManaSampleAt = os.clock()
		local rate, source = self:GetDecayRate(active)
		self:_log(
			"Shielding %s%s; planning with decay %s (%s)",
			if active then "ON" else "OFF",
			if reason then " (" .. reason .. ")" else "",
			if rate then string.format("%.2f/s", rate) else "unknown",
			source
		)
		self:Update()
	end
end

-- Call right after casting so the mana spend isn't learned as decay and stale timing is cleared.
function ManaManager:NotifySpellCast(spellName, castType)
	local now = os.clock()
	self._ignoreDropsUntil = now + self.Config.Rates.CastIgnoreWindow
	self._lastManaSample = nil
	local prep = self._preparation
	if prep and (spellName == nil or (spellName == prep.Spell and (castType == nil or castType == prep.CastType))) then
		-- The prepared mana has been spent; don't keep charging for a cast that already happened.
		self._preparation = nil
		self._intendedSpell = nil
		self._intendedCastType = nil
		self._castAt = nil
		self.PreparationChanged:Fire(prep.Spell, prep.CastType, false, self:GetMana(), "cast fired")
	end
	self:_log(
		"Spell cast: %s %s; decay sampling paused %.1fs",
		tostring(spellName),
		tostring(castType),
		self.Config.Rates.CastIgnoreWindow
	)
	self:Update()
end

function ManaManager:SetExpectedNextSpell(spellName, castType)
	if spellName == nil then
		if self._nextSpell then
			self:_log("Expected next spell cleared")
		end
		self._nextSpell, self._nextCastType = nil, nil
		self:Update()
		return true
	end
	local resolved = self:_resolveCastType(castType)
	if not resolved or not self:GetSpellRange(spellName, resolved) then
		self:_warn("SetExpectedNextSpell: no range for %s %s", tostring(spellName), tostring(castType))
		return false
	end
	if self._nextSpell ~= spellName or self._nextCastType ~= resolved then
		self:_log("Expected next spell: %s %s", spellName, resolved)
		self._nextSpell, self._nextCastType = spellName, resolved
		self:Update()
	end
	return true
end

-- level 0..1; expires after `duration` so a stalled caller can't freeze charging forever.
function ManaManager:ReportDanger(level, reason, duration)
	self._externalDanger = math.clamp(tonumber(level) or 0, 0, 1)
	self._externalDangerReason = reason
	self._externalDangerExpiresAt = os.clock() + (duration or self.Config.Danger.ExternalTTL)
	self:Update()
end

-- true / false / nil (no opinion). False is a hard veto.
function ManaManager:SetChargePermission(allowed, reason)
	self._chargePermission = allowed
	self._chargePermissionReason = reason
	self:Update()
end

function ManaManager:SetMobilityRequired(required, reason)
	self._mobilityRequired = required == true
	self._mobilityReason = reason
	self:Update()
end

function ManaManager:ForceStop(reason)
	return self:StopCharging(reason or "forced stop")
end

function ManaManager:GetState()
	return self.State, self.StateReason
end

function ManaManager:GetSnapshot()
	local mana = self:GetMana()
	local maxMana, maxSource = self:GetMaxMana()
	local danger, dangerReason = self:GetDanger()
	local target, targetReason, upper = self:CalculateTargetMana(danger)
	local canShield = self:CanManaShield()
	local prepSpell, prepType, prepReady = self:GetPreparation()
	return {
		IntendedCastType = self._intendedCastType,
		TargetCeiling = upper,
		Preparation = if prepSpell then { Spell = prepSpell, CastType = prepType, Ready = prepReady } else nil,
		HoldingAtCap = self._holdingAtCap,
		State = self.State,
		Reason = self.StateReason,
		Mana = mana,
		MaxMana = maxMana,
		MaxManaSource = maxSource,
		ObservedPeakMana = self._observedPeakMana,
		SuspectedCap = self._suspectedCap,
		Target = target,
		TargetReason = targetReason,
		IntendedSpell = self._intendedSpell,
		NextSpell = self._nextSpell,
		Danger = danger,
		DangerReason = dangerReason,
		UnderPressure = self._underPressure,
		Charging = self._remoteCharging,
		ChargeRate = (self:GetChargeRate()),
		DecayRate = (self:GetDecayRate(false)),
		ShieldDecayRate = (self:GetDecayRate(true)),
		MeasuredDecayRate = self._decayRateNormal,
		MeasuredShieldDecayRate = self._decayRateShield,
		Shielding = self._shielding,
		CastIn = self:GetTimeUntilCast(),
		PredictedManaAtCast = if self:GetTimeUntilCast() then self:PredictMana(self:GetTimeUntilCast()) else nil,
		CanManaShield = canShield,
		Moving = self:IsMoving(),
	}
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------
function ManaManager:Start()
	if self._running or self._destroyed then
		return self
	end
	self._running = true

	task.spawn(function()
		local ok, err = xpcall(self._watchCharacter, debug.traceback, self)
		if not ok then
			self:_warn("Character watcher failed:\n%s", tostring(err))
		end
	end)

	task.spawn(function()
		while self._running do
			self:Update()
			task.wait(self.Config.ChargeSettings.UpdateInterval)
		end
	end)

	return self
end

function ManaManager:Destroy()
	if self._destroyed then
		return
	end
	self:StopCharging("ManaManager destroyed")
	self._running = false
	self._destroyed = true
	self._bindToken += 1
	self:_disconnectBindings()
	for _, connection in ipairs(self._globalConnections) do
		connection:Disconnect()
	end
	table.clear(self._globalConnections)
	self.StateChanged:DisconnectAll()
	self.ChargingChanged:DisconnectAll()
	self.PreparationChanged:DisconnectAll()
	self.PreparationComplete:DisconnectAll()
	self.CharacterChanged:DisconnectAll()
end

return ManaManager
