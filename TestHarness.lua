--!nonstrict
--[[
	TestHarness (Live Entry Point)
	Runs against real game instances in a private server.
	No mocks. Real mana, real remotes, real character.

	Loads production modules, wires DiagnosticUI and KeyboardHandler,
	and gives F1-F9 control over the live automation system.

	Execute via loadstring or place as a LocalScript.
]]

local Players = game:GetService("Players")
local LocalPlayer = Players.LocalPlayer

-- Resolve module location
-- When loaded via loadstring loader, testFolder is patched in
-- When placed as a script, it's script.Parent
local testFolder = script.Parent

local DiagnosticUI = require(testFolder:WaitForChild("DiagnosticUI"))
local KeyboardHandler = require(testFolder:WaitForChild("KeyboardHandler"))
local AutomatedTests = require(testFolder:WaitForChild("AutomatedTests"))

-- Production modules — same folder or ReplicatedStorage.src
local srcFolder = testFolder:FindFirstChild("src") or testFolder.Parent:FindFirstChild("src")
if not srcFolder then
	srcFolder = game:GetService("ReplicatedStorage"):FindFirstChild("src")
end

local ManaManagerModule, SpellCasterModule, BlockingManagerModule

if srcFolder then
	ManaManagerModule = require(srcFolder:WaitForChild("ManaManager"))
	SpellCasterModule = require(srcFolder:WaitForChild("SpellCaster"))
	BlockingManagerModule = require(srcFolder:WaitForChild("BlockingManager"))
else
	-- When loaded via the loadstring loader, modules are siblings in the container
	ManaManagerModule = require(testFolder:WaitForChild("ManaManager"))
	SpellCasterModule = require(testFolder:WaitForChild("SpellCaster"))
	BlockingManagerModule = require(testFolder:WaitForChild("BlockingManager"))
end

---------------------------------------------------------------------------
-- Harness
---------------------------------------------------------------------------
local TestHarness = {}
TestHarness.__index = TestHarness

function TestHarness.new()
	local self = setmetatable({}, TestHarness)
	self.ui = DiagnosticUI.new()
	self.keyboard = KeyboardHandler.new()
	self.autoTests = nil
	self.manaManager = nil
	self.spellCaster = nil
	self.blockingManager = nil
	self.remoteLog = {}
	self._running = false
	return self
end

function TestHarness:Init()
	-- 1. Create and start ManaManager against the live game
	self.manaManager = ManaManagerModule.new()
	self:_log("ManaManager created")

	-- Hook _fire to log remotes (still fires for real)
	self:_hookRemotes(self.manaManager, "ManaManager")

	self.manaManager:Start()
	self:_log("ManaManager started — binding to live character")
	task.wait(1) -- give it time to find the character in workspace.Live

	-- 2. SpellCaster
	self.spellCaster = SpellCasterModule.new(self.manaManager)
	self:_hookRemotes(self.spellCaster, "SpellCaster")
	self.spellCaster:Start()
	self:_log("SpellCaster created and started")

	-- 3. BlockingManager
	self.blockingManager = BlockingManagerModule.new(self.manaManager)
	self:_hookRemotes(self.blockingManager, "BlockingManager")
	self.blockingManager:Start()
	self:_log("BlockingManager created and started")

	-- 4. Automated tests
	self.autoTests = AutomatedTests.new(self)

	-- 5. UI
	self.ui:Create()
	self:_log("UI created")

	-- 6. Keyboard
	self:_bindKeyboard()
	self.keyboard:Start()
	self:_log("Keyboard active (F1-F9)")

	-- 7. Signals → UI
	self:_wireSignals()

	-- 8. Update loop
	self:_startUpdateLoop()

	self:_log("Harness live. Private server detected.")
	self:_log("F1-F9 controls. F10 run-block. F11 run-shield. F7 test suite.")
end

---------------------------------------------------------------------------
-- Hook _fire for logging (still fires the real remote)
---------------------------------------------------------------------------
function TestHarness:_hookRemotes(module, sourceName)
	local original = module._fire
	local harness = self
	module._fire = function(self2, command, ...)
		local entry = {
			Command = command,
			Source = sourceName,
			Tick = os.clock(),
		}
		table.insert(harness.remoteLog, entry)
		harness:_log("Remote: " .. command .. " [" .. sourceName .. "]")
		-- Fire for real
		return original(self2, command, ...)
	end
end

---------------------------------------------------------------------------
-- Sprint: double-tap W to trigger Rogue Lineage sprint
-- Uses executor globals (keypress/keyrelease) or VirtualInputManager
---------------------------------------------------------------------------
function TestHarness:_startSprinting()
	-- Executor globals (Synapse, Script-Ware, Fluxus, etc.)
	if keypress and keyrelease then
		keypress(0x57) -- W down
		task.wait()
		keyrelease(0x57) -- W up
		task.wait()
		keypress(0x57) -- W down again = sprint trigger
		self:_log("Sprint started (keypress)")
		return true
	end
	-- Fallback: VirtualInputManager
	local ok, vim = pcall(game.GetService, game, "VirtualInputManager")
	if ok and vim then
		vim:SendKeyEvent(true, Enum.KeyCode.W, false, game)
		task.wait()
		vim:SendKeyEvent(false, Enum.KeyCode.W, false, game)
		task.wait()
		vim:SendKeyEvent(true, Enum.KeyCode.W, false, game)
		self:_log("Sprint started (VIM)")
		return true
	end
	-- Last resort: Humanoid:MoveTo (not a real sprint, but moves)
	local character = LocalPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local rootPart = character and character:FindFirstChild("HumanoidRootPart")
	if humanoid and rootPart then
		humanoid:MoveTo(rootPart.Position + rootPart.CFrame.LookVector * 100)
		self:_log("Sprint started (MoveTo fallback)")
		return true
	end
	self:_log("Cannot sprint — no input method available")
	return false
end

function TestHarness:_stopMovement()
	if keyrelease then
		keyrelease(0x57) -- release W
		return
	end
	local ok, vim = pcall(game.GetService, game, "VirtualInputManager")
	if ok and vim then
		vim:SendKeyEvent(false, Enum.KeyCode.W, false, game)
		return
	end
	local character = LocalPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local rootPart = character and character:FindFirstChild("HumanoidRootPart")
	if humanoid and rootPart then
		humanoid:MoveTo(rootPart.Position)
	end
end

---------------------------------------------------------------------------
-- Equip a spell tool if it's in Backpack (game ignores casts on
-- unequipped tools). Returns true if equipped or already equipped.
---------------------------------------------------------------------------
function TestHarness:_ensureEquipped(spellName)
	if not self.spellCaster then return false end
	local tool, location = self.spellCaster:ResolveTool(spellName)
	if not tool then
		self:_log("Tool not found: " .. spellName)
		return false
	end
	if location == "equipped" then
		return true
	end
	-- Tool is in Backpack — equip it via Humanoid
	local character = LocalPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		self:_log("No Humanoid — cannot equip " .. spellName)
		return false
	end
	humanoid:EquipTool(tool)
	self:_log("Equipped " .. spellName .. " from Backpack")
	task.wait(0.15) -- let the equip replicate
	return true
end

---------------------------------------------------------------------------
-- Wait for PreparationComplete before casting. Kills the charge loop.
---------------------------------------------------------------------------
function TestHarness:_prepareAndCast(spellName, castType)
	local mm = self.manaManager
	local sc = self.spellCaster
	if not mm or not sc then
		self:_log("Missing ManaManager or SpellCaster")
		return false
	end

	-- Equip the tool first — game ignores cast remotes on backpack tools
	if not self:_ensureEquipped(spellName) then
		self:_log("Cannot equip " .. spellName .. " — aborting cast")
		return false
	end

	-- Start the preparation (triggers charge cycle)
	mm:PrepareSpell(spellName, castType)

	-- Check if already ready (mana already in range, not charging)
	local _, _, isReady = mm:GetPreparation()
	if isReady then
		self:_log("Already ready — casting immediately")
		local ok, err = sc:Cast(spellName, castType)
		if ok then
			self:_log("Cast fired: " .. spellName .. " " .. castType)
		else
			self:_log("Cast failed: " .. tostring(err))
		end
		mm:CancelPreparation("cast attempted")
		return ok
	end

	-- Wait for PreparationComplete signal (mana reaches range, charging stops)
	local ready = false
	local conn
	conn = mm.PreparationComplete:Connect(function(spell, ct)
		if spell == spellName and ct == castType then
			ready = true
		end
	end)

	local timeout = os.clock() + 12
	while not ready and os.clock() < timeout do
		-- Bail if preparation was cancelled externally (F6 reset)
		if not mm:GetPreparation() then
			self:_log("Preparation cancelled externally")
			conn:Disconnect()
			return false
		end
		task.wait(0.05)
	end
	conn:Disconnect()

	if not ready then
		self:_log("Preparation timed out after 12s")
		mm:CancelPreparation("timeout")
		return false
	end

	-- Mana is in range, charging stopped — cast now
	local ok, err = sc:Cast(spellName, castType)
	if ok then
		self:_log("Cast fired: " .. spellName .. " " .. castType)
	else
		self:_log("Cast failed: " .. tostring(err))
	end

	-- Kill the preparation so charge loop stops
	mm:CancelPreparation("cast attempted")
	return ok
end

---------------------------------------------------------------------------
-- Keyboard bindings — real actions, real remotes
---------------------------------------------------------------------------
function TestHarness:_bindKeyboard()
	local kb = self.keyboard

	-- F1: Gelidus Normal cast
	kb:Bind(Enum.KeyCode.F1, "Gelidus Normal", function()
		self:_log("F1: Gelidus Normal")
		self.ui:SetActiveTest("Gelidus Normal")
		self:_prepareAndCast("Gelidus", "Normal")
		task.wait(0.5)
		self.ui:SetActiveTest("None")
	end)

	-- F2: Snarvindur Snap cast
	kb:Bind(Enum.KeyCode.F2, "Snarvindur Snap", function()
		self:_log("F2: Snarvindur Snap")
		self.ui:SetActiveTest("Snarvindur Snap")
		self:_prepareAndCast("Snarvindur", "Snap")
		task.wait(0.5)
		self.ui:SetActiveTest("None")
	end)

	-- F3: Mana shield (equip spell + charge if needed + block)
	kb:Bind(Enum.KeyCode.F3, "Mana Shield", function()
		self:_log("F3: Mana Shield")
		self.ui:SetActiveTest("Mana Shield")
		local mm = self.manaManager
		local bm = self.blockingManager
		if not mm or not bm then
			self:_log("Missing ManaManager or BlockingManager")
			self.ui:SetActiveTest("None")
			return
		end
		-- Shield requires a spell tool equipped on the character
		if not self:_ensureEquipped("Gelidus") then
			self:_log("No spell to equip — shield unavailable")
			self.ui:SetActiveTest("None")
			return
		end
		-- Shield requires mana — charge to threshold if not enough
		local shieldMin = bm:GetShieldMinMana() or 25
		local currentMana = mm:GetMana() or 0
		if currentMana < shieldMin then
			self:_log(string.format("Mana %d < shield min %d — charging", currentMana, shieldMin))
			mm:StartCharging("shield")
			local timeout = os.clock() + 8
			while (mm:GetMana() or 0) < shieldMin and os.clock() < timeout do
				task.wait(0.05)
			end
			mm:StopCharging("shield ready")
			if (mm:GetMana() or 0) < shieldMin then
				self:_log("Could not reach shield mana — blocking as normal")
			end
		end
		local predicted = bm:PredictBlockKind()
		self:_log("Block prediction: " .. tostring(predicted))
		bm:RequestBlock("Defend")
		self:_log("Mana Shield active")
		task.wait(3)
		bm:ReleaseBlock()
		self.ui:SetActiveTest("None")
	end)

	-- F4: Normal block (release shield first → unequip spell → re-block)
	kb:Bind(Enum.KeyCode.F4, "Normal Block", function()
		self:_log("F4: Normal Block")
		self.ui:SetActiveTest("Normal Block")
		local bm = self.blockingManager
		if not bm then
			self:_log("No BlockingManager")
			self.ui:SetActiveTest("None")
			return
		end
		-- If currently blocking (mana shield or otherwise), release first
		if bm.State ~= "Idle" then
			bm:ReleaseBlock()
			self:_log("Released existing block")
			task.wait()
		end
		-- Unequip any spell so the game gives normal block, not shield
		local character = LocalPlayer.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		if humanoid then
			humanoid:UnequipTools()
			self:_log("Unequipped tools for normal block")
			task.wait()
		end
		bm:RequestBlock("Defend")
		self:_log("Normal Block active")
		task.wait(3)
		bm:ReleaseBlock()
		self.ui:SetActiveTest("None")
	end)

	-- F5: Run-cast (double-tap W to sprint → cast while sprinting)
	-- Same sprint mechanic as the AHK run-block macro
	kb:Bind(Enum.KeyCode.F5, "Run-Cast", function()
		self:_log("F5: Run-Cast (sprint → cast)")
		self.ui:SetActiveTest("Run-Cast")
		local mm = self.manaManager
		local sc = self.spellCaster
		if not mm or not sc then
			self:_log("Missing ManaManager or SpellCaster")
			self.ui:SetActiveTest("None")
			return
		end
		-- Equip the spell
		if not self:_ensureEquipped("Gelidus") then
			self:_log("Cannot equip Gelidus — aborting run-cast")
			self.ui:SetActiveTest("None")
			return
		end
		-- Charge mana to cast range (standing still, before sprinting)
		mm:PrepareSpell("Gelidus", "Normal")
		local ready = false
		local conn
		conn = mm.PreparationComplete:Connect(function(spell, ct)
			if spell == "Gelidus" and ct == "Normal" then
				ready = true
			end
		end)
		local _, _, isReady = mm:GetPreparation()
		if isReady then ready = true end
		local timeout = os.clock() + 12
		while not ready and os.clock() < timeout do
			if not mm:GetPreparation() then break end
			task.wait(0.05)
		end
		conn:Disconnect()
		if not ready then
			self:_log("Run-Cast charge timed out")
			mm:CancelPreparation("timeout")
			self.ui:SetActiveTest("None")
			return
		end
		-- Mana ready — double-tap W to sprint, then cast while moving
		self:_startSprinting()
		task.wait(0.01)
		local ok, err = sc:Cast("Gelidus", "Normal")
		if ok then
			self:_log("Run-Cast fired: Gelidus Normal while sprinting")
		else
			self:_log("Run-Cast failed: " .. tostring(err))
		end
		task.wait(1)
		self:_stopMovement()
		mm:CancelPreparation("run-cast done")
		self.ui:SetActiveTest("None")
	end)

	-- F6: Cancel everything
	kb:Bind(Enum.KeyCode.F6, "Reset", function()
		self:_log("F6: Reset")
		self:ResetState()
	end)

	-- F7: Run test suite
	kb:Bind(Enum.KeyCode.F7, "Auto Tests", function()
		self:_log("F7: Running tests...")
		self.ui:SetActiveTest("Auto Tests")
		self.keyboard:SetEnabled(false)
		self.autoTests:RunAll(function(msg)
			self:_log(msg)
		end)
		self.keyboard:SetEnabled(true)
		self.ui:SetActiveTest("None")
		self:_log(self.autoTests:GetSummary())
	end)

	-- F8: Start charging
	kb:Bind(Enum.KeyCode.F8, "Charge", function()
		self:_log("F8: Start Charging")
		self.manaManager:StartCharging("manual")
	end)

	-- F9: Stop charging
	kb:Bind(Enum.KeyCode.F9, "Stop Charge", function()
		self:_log("F9: Stop Charging")
		self.manaManager:StopCharging("manual")
	end)

	-- F10: Run-Block (sprint + block — same mechanic as the AHK macro)
	-- Double-tap W to sprint, then block while running
	kb:Bind(Enum.KeyCode.F10, "Run-Block", function()
		self:_log("F10: Run-Block (sprint → block)")
		self.ui:SetActiveTest("Run-Block")
		local bm = self.blockingManager
		if not bm then
			self:_log("No BlockingManager")
			self.ui:SetActiveTest("None")
			return
		end
		-- Double-tap W to sprint
		if not self:_startSprinting() then
			self:_log("Cannot sprint — aborting run-block")
			self.ui:SetActiveTest("None")
			return
		end
		task.wait(0.01) -- match AHK HyperSleep(10) ≈ 10ms
		-- Block while sprinting
		bm:RequestBlock("Defend")
		self:_log("Run-Block active — sprinting + blocking")
		task.wait(3)
		bm:ReleaseBlock()
		self:_stopMovement()
		self.ui:SetActiveTest("None")
	end)

	-- F11: Run-Shield (sprint + mana shield — equip spell, sprint, block)
	kb:Bind(Enum.KeyCode.F11, "Run-Shield", function()
		self:_log("F11: Run-Shield (sprint → mana shield)")
		self.ui:SetActiveTest("Run-Shield")
		local bm = self.blockingManager
		if not bm then
			self:_log("No BlockingManager")
			self.ui:SetActiveTest("None")
			return
		end
		-- Need a spell equipped for shield
		if not self:_ensureEquipped("Gelidus") then
			self:_log("No spell for shield — aborting run-shield")
			self.ui:SetActiveTest("None")
			return
		end
		-- Sprint
		if not self:_startSprinting() then
			self:_log("Cannot sprint — aborting run-shield")
			self.ui:SetActiveTest("None")
			return
		end
		task.wait(0.01)
		-- Shield while sprinting
		bm:RequestBlock("Defend")
		self:_log("Run-Shield active — sprinting + mana shield")
		task.wait(3)
		bm:ReleaseBlock()
		self:_stopMovement()
		self.ui:SetActiveTest("None")
	end)
end

---------------------------------------------------------------------------
-- Wire signals to UI
---------------------------------------------------------------------------
function TestHarness:_wireSignals()
	local mm = self.manaManager

	if mm.StateChanged then
		mm.StateChanged:Connect(function(newState, oldState)
			self:_log("ManaState: " .. tostring(oldState) .. " → " .. tostring(newState))
		end)
	end

	if mm.PreparationChanged then
		mm.PreparationChanged:Connect(function(spell, castType)
			if spell then
				self:_log("Prepared: " .. spell .. " (" .. tostring(castType) .. ")")
			else
				self:_log("Preparation cleared")
			end
		end)
	end

	if mm.PreparationComplete then
		mm.PreparationComplete:Connect(function(spell, castType)
			self:_log("Ready: " .. spell .. " " .. tostring(castType))
		end)
	end

	if mm.ChargingChanged then
		mm.ChargingChanged:Connect(function(isCharging)
			self:_log("Charging: " .. tostring(isCharging))
		end)
	end

	if self.blockingManager and self.blockingManager.BlockStateChanged then
		self.blockingManager.BlockStateChanged:Connect(function(newState, oldState)
			self:_log("Block: " .. tostring(oldState) .. " → " .. tostring(newState))
		end)
	end

	if self.spellCaster and self.spellCaster.CastFired then
		self.spellCaster.CastFired:Connect(function(spell, castType, phase)
			self:_log("Cast: " .. spell .. " " .. castType .. " " .. phase)
		end)
	end
end

---------------------------------------------------------------------------
-- UI update loop — reads real game state
---------------------------------------------------------------------------
function TestHarness:_startUpdateLoop()
	self._running = true
	task.spawn(function()
		while self._running do
			local mm = self.manaManager
			if mm then
				local snap = mm:GetSnapshot()
				self.ui:SetMana(snap.Mana or 0, snap.MaxMana or 100)
				self.ui:SetValue("manaState", snap.State or "?")
				local prep = snap.Preparation
				self.ui:SetValue("spell", prep and prep.Spell or "None")
				self.ui:SetValue("castType", prep and prep.CastType or "—")
				self.ui:SetValue("danger", string.format("%.2f", snap.Danger or 0))
				self.ui:SetValue("moving", snap.Moving and "Yes" or "No")
			end

			if self.blockingManager then
				local blockState = self.blockingManager.State
				self.ui:SetValue("blocking", blockState or "?")
				local isShielding = blockState == "Shielding"
				self.ui:SetValue("shielding", isShielding and "Yes" or "No",
					isShielding and DiagnosticUI.Colors.Green or nil)
			end

			if self.spellCaster then
				local isCasting = self.spellCaster:IsCasting()
				self.ui:SetValue("casting", isCasting and "Yes" or "No",
					isCasting and DiagnosticUI.Colors.Yellow or nil)
			end

			task.wait(0.1)
		end
	end)
end

---------------------------------------------------------------------------
-- Reset
---------------------------------------------------------------------------
function TestHarness:ResetState()
	if self.manaManager then
		self.manaManager:CancelPreparation()
		self.manaManager:StopCharging("reset")
		self.manaManager:SetMobilityRequired(false)
	end
	if self.blockingManager then
		pcall(function() self.blockingManager:ReleaseBlock() end)
	end
	-- Stop any active sprint
	self:_stopMovement()
	-- Unequip tools
	local character = LocalPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if humanoid then
		pcall(function() humanoid:UnequipTools() end)
	end
	table.clear(self.remoteLog)
	self.ui:SetActiveTest("None")
	self.ui:ClearLog()
	self:_log("Reset")
end

function TestHarness:Destroy()
	self._running = false
	self.keyboard:Destroy()
	self.ui:Destroy()
end

function TestHarness:_log(message)
	self.ui:Log(message)
	print("[Harness] " .. message)
end

---------------------------------------------------------------------------
-- Boot
---------------------------------------------------------------------------
local harness = TestHarness.new()
harness:Init()
