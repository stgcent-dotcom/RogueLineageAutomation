--!nonstrict
--[[
	BlockingManager
	Normal blocking and mana shielding through the one confirmed Block remote.

	CONFIRMED
	  Block     Network:FireServer("Block", false)
	  Unblock   Network:FireServer("Unblock")
	  With a spell equipped and mana available, that same Block becomes a mana shield,
	  and mana decays more slowly while shielding after charging stops.
	UNVERIFIED (all configurable)
	  * how "equipped" is detected     default: a Tool named after a configured spell is parented to the character
	  * what counts as "mana available" default: ManaManager:GetShieldReserve() (lowest configured range minimum)
	  * what the `false` argument means   sent exactly as observed
	  * whether blocking and charging can overlap
	The Normal / Shield split is inferred from those conditions. The server decides what really happens.

	Purposes
	  "Defend"    block now; it's a shield if the conditions hold, otherwise a normal block
	  "Preserve"  block only if it would be a shield; a normal block preserves no mana

	Usage
	  local blocking = BlockingManager.new(manaManager):Start()
	  blocking:RequestBlock("Defend", "incoming swing")
	  local worth, why = blocking:EvaluateShieldPreservation()
	  if worth then blocking:RequestBlock("Preserve", why) end
	  blocking:ReleaseBlock("swing over")
	  blocking.BlockStateChanged:Connect(function(newState, oldState, reason) end)
]]

local Players = game:GetService("Players")

local LocalPlayer = Players.LocalPlayer

local DEFAULT_CONFIG = {
	Remotes = {
		Block = "Block",
		BlockArgs = { false }, -- as observed
		Unblock = "Unblock",
	},
	ShieldMinMana = false, -- false = ManaManager:GetShieldReserve(); set once the real threshold is known
	MinBlockInterval = 0.15, -- minimum gap between Unblock and the next Block (Unblock is never delayed)
	UpdateInterval = 0.1,
	Preservation = {
		RequireMeasuredShieldRate = true, -- don't recommend shielding for its decay benefit until that benefit is measured
	},
	Debug = { Enabled = true, Prefix = "[BlockingManager]" },
}

local BlockStates = table.freeze({ Idle = "Idle", Blocking = "Blocking", Shielding = "Shielding" })

local BlockingManager = {}
BlockingManager.__index = BlockingManager
BlockingManager.States = BlockStates
BlockingManager.DefaultConfig = DEFAULT_CONFIG

function BlockingManager.new(manaManager, configOverrides)
	assert(manaManager, "BlockingManager.new requires a ManaManager")
	local util = manaManager.Util
	local self = setmetatable({}, BlockingManager)
	self.Mana = manaManager
	self.Config = util.deepMerge(DEFAULT_CONFIG, configOverrides)
	self.State = BlockStates.Idle
	self.StateReason = "initialised"
	self.BlockStateChanged = util.Signal.new()

	self._request = nil -- { Purpose, Reason }
	self._remoteBlocking = false
	self._lastUnblockAt = -math.huge
	self._equippedProvider = nil
	self._connections = {}
	self._running = false
	self._destroyed = false
	self._updating = false
	return self
end

function BlockingManager:_log(fmt, ...)
	if self.Config.Debug.Enabled then
		print(self.Config.Debug.Prefix .. " " .. string.format(fmt, ...))
	end
end

function BlockingManager:_warn(fmt, ...)
	warn(self.Config.Debug.Prefix .. " " .. string.format(fmt, ...))
end

function BlockingManager:_setState(newState, reason)
	local oldState = self.State
	self.State = newState
	self.StateReason = reason
	if oldState ~= newState then
		self:_log("%s -> %s: %s", oldState, newState, reason)
		self.BlockStateChanged:Fire(newState, oldState, reason)
	end
	-- ManaManager plans decay with the shield rate only while we believe a shield is up.
	self.Mana:SetShielding(newState == BlockStates.Shielding, reason)
end

---------------------------------------------------------------------------
-- Conditions
---------------------------------------------------------------------------
-- Optional override once the game's real "equipped spell" signal is known.
function BlockingManager:SetEquippedSpellProvider(provider)
	self._equippedProvider = provider
end

function BlockingManager:GetEquippedSpell()
	if self._equippedProvider then
		return self._equippedProvider()
	end
	local character = LocalPlayer.Character
	if not character then
		return nil
	end
	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") and self.Mana.Config.Spells[child.Name] then
			return child.Name
		end
	end
	return nil
end

function BlockingManager:GetShieldMinMana()
	local configured = self.Config.ShieldMinMana
	if type(configured) == "number" then
		return configured, "config"
	end
	return self.Mana:GetShieldReserve(), "ManaManager shield reserve (unverified)"
end

-- Predicts what Block would produce right now: "Shield" or "Normal", plus why.
function BlockingManager:PredictBlockKind()
	local spell = self:GetEquippedSpell()
	if not spell then
		return "Normal", "no spell equipped"
	end
	local mana = self.Mana:GetMana()
	local minMana, source = self:GetShieldMinMana()
	if mana == nil then
		return "Normal", "mana unreadable"
	end
	if minMana and mana < minMana then
		return "Normal", string.format("%s equipped but mana %d < %d (%s)", spell, mana, minMana, source)
	end
	return "Shield", string.format("%s equipped, mana %d >= %s (%s)", spell, mana, tostring(minMana), source)
end

-- Is shielding worth it purely to slow decay of mana prepared for the upcoming cast?
-- Deliberately strict: shielding just because mana exists is not a reason.
function BlockingManager:EvaluateShieldPreservation()
	local mana = self.Mana
	local spell, castType = mana:GetPreparation()
	if not spell then
		return false, "no spell being prepared; nothing to preserve"
	end
	if mana:IsCharging() then
		return false, "still charging; shielded decay only applies once charging stops"
	end
	local mobility, mobilityReason = mana:IsMobilityRequired()
	if mobility then
		return false, "mobility required: " .. tostring(mobilityReason)
	end
	local castIn = mana:GetTimeUntilCast()
	if castIn == nil then
		return false, "cast timing unknown; the shield's value can't be estimated"
	end
	if self.Config.Preservation.RequireMeasuredShieldRate and not mana:HasMeasuredShieldDecay() then
		return false, "shield decay rate unmeasured; its benefit is unknown"
	end
	local normalRate = mana:GetDecayRate(false)
	local shieldRate = mana:GetDecayRate(true)
	if normalRate == nil or shieldRate == nil then
		return false, "decay rates unmeasured"
	end
	if shieldRate >= normalRate then
		return false, string.format("no measured benefit (shield %.2f/s vs normal %.2f/s)", shieldRate, normalRate)
	end
	local kind, kindReason = self:PredictBlockKind()
	if kind ~= "Shield" then
		return false, "block would be a normal block: " .. kindReason
	end

	local min = mana:GetSpellRequirement(spell, castType)
	local unshielded = mana:PredictMana(castIn, false)
	local shielded = mana:PredictMana(castIn, true)
	if min == nil or unshielded == nil or shielded == nil then
		return false, "mana or range unavailable"
	end
	if unshielded >= min then
		return false, string.format("mana holds without shielding (~%.0f >= %d at cast in %.1fs)", unshielded, min, castIn)
	end
	if shielded < min then
		return false, string.format("even shielded mana falls to ~%.0f < %d; a just-in-time recharge is better", shielded, min)
	end
	return true, string.format(
		"shield keeps %s %s castable: ~%.0f shielded vs ~%.0f unshielded at cast in %.1fs (min %d)",
		spell,
		castType,
		shielded,
		unshielded,
		castIn,
		min
	)
end

---------------------------------------------------------------------------
-- Requests (CombatManager -> BlockingManager)
---------------------------------------------------------------------------
function BlockingManager:RequestBlock(purpose, reason)
	if purpose ~= "Defend" and purpose ~= "Preserve" then
		self:_warn("RequestBlock: unknown purpose %q (use Defend or Preserve)", tostring(purpose))
		return false
	end
	local current = self._request
	if not current or current.Purpose ~= purpose then
		self:_log("Block requested (%s): %s", purpose, reason or "no reason given")
	end
	self._request = { Purpose = purpose, Reason = reason or purpose }
	self:Update()
	return true
end

function BlockingManager:ReleaseBlock(reason)
	if self._request then
		self:_log("Block release requested: %s", reason or "no reason given")
	end
	self._request = nil
	self:Update()
end

---------------------------------------------------------------------------
-- Remotes (only on transitions)
---------------------------------------------------------------------------
function BlockingManager:_fire(command, ...)
	local network = self.Mana:GetNetwork()
	if not network then
		return false, "Network remote unavailable"
	end
	local ok, err = pcall(network.FireServer, network, command, ...)
	if not ok then
		self:_warn("FireServer(%q) failed: %s", command, tostring(err))
		return false, tostring(err)
	end
	return true
end

function BlockingManager:_activate(reason)
	if self._remoteBlocking then
		return true
	end
	local sinceUnblock = os.clock() - self._lastUnblockAt
	if sinceUnblock < self.Config.MinBlockInterval then
		return false, "block rate-limited"
	end
	local remotes = self.Config.Remotes
	local ok, err = self:_fire(remotes.Block, table.unpack(remotes.BlockArgs))
	if not ok then
		return false, err
	end
	self._remoteBlocking = true
	self:_log("Block ON: %s", reason)
	return true
end

function BlockingManager:_deactivate(reason)
	if not self._remoteBlocking then
		return true
	end
	local ok, err = self:_fire(self.Config.Remotes.Unblock)
	if not ok and self.Mana:GetNetwork() then
		return false, err -- keep the flag; retry next tick
	end
	self._remoteBlocking = false
	self._lastUnblockAt = os.clock()
	self:_log("Block OFF: %s", reason)
	return true
end

function BlockingManager:IsBlocking()
	return self._remoteBlocking
end

---------------------------------------------------------------------------
-- Decision loop
---------------------------------------------------------------------------
function BlockingManager:_step()
	local request = self._request
	local kind, kindReason = self:PredictBlockKind()

	if not request then
		self:_deactivate("no block requested")
		self:_setState(BlockStates.Idle, "no block requested")
		return
	end

	if request.Purpose == "Preserve" and kind ~= "Shield" then
		self:_deactivate("preserve requested but " .. kindReason)
		self:_setState(BlockStates.Idle, string.format(
			"not blocking: a normal block preserves no mana (%s)",
			kindReason
		))
		return
	end

	self:_activate(string.format("%s: %s (expect %s: %s)", request.Purpose, request.Reason, kind, kindReason))
	if not self._remoteBlocking then
		return -- rate-limited or failed; try again next tick
	end

	if kind == "Shield" then
		self:_setState(BlockStates.Shielding, string.format("%s; %s", request.Reason, kindReason))
	else
		self:_setState(BlockStates.Blocking, string.format("%s; normal block (%s)", request.Reason, kindReason))
	end
end

function BlockingManager:Update()
	if self._updating or self._destroyed then
		return
	end
	self._updating = true
	local ok, err = xpcall(self._step, debug.traceback, self)
	self._updating = false
	if not ok then
		self:_warn("Update failed:\n%s", tostring(err))
	end
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------
function BlockingManager:Start()
	if self._running or self._destroyed then
		return self
	end
	self._running = true

	-- New character = fresh server-side block state. Don't fire Unblock at a dead remote.
	table.insert(self._connections, self.Mana.CharacterChanged:Connect(function(model)
		if self._remoteBlocking then
			self:_log("Character changed while blocking; block state reset")
		end
		self._remoteBlocking = false
		self._request = nil
		self:_setState(BlockStates.Idle, if model then "new character" else "character removed")
	end))

	task.spawn(function()
		while self._running do
			self:Update()
			task.wait(self.Config.UpdateInterval)
		end
	end)
	return self
end

function BlockingManager:Destroy()
	if self._destroyed then
		return
	end
	self._request = nil
	self:_deactivate("BlockingManager destroyed")
	self.Mana:SetShielding(false, "BlockingManager destroyed")
	self._running = false
	self._destroyed = true
	for _, connection in ipairs(self._connections) do
		connection:Disconnect()
	end
	table.clear(self._connections)
	self.BlockStateChanged:DisconnectAll()
end

return BlockingManager
