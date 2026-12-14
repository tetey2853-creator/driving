local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local TeleportService = game:GetService("TeleportService")
local GuiService = game:GetService("GuiService")
local CoreGui = game:GetService("CoreGui")
local Workspace = game:GetService("Workspace")

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local LocalPlayer = Players.LocalPlayer or Players.PlayerAdded:Wait()
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
local RemotesFolder = ReplicatedStorage:WaitForChild("Remotes")

local function safeRequire(mod)
	if not mod then return nil end
	local ok, res = pcall(require, mod)
	return ok and res or nil
end

local Remotes = require(ReplicatedStorage.Modules.Shared.Remotes)
local GameConstants = safeRequire(ReplicatedStorage.Modules.Shared:FindFirstChild("Game") and ReplicatedStorage.Modules.Shared.Game:FindFirstChild("GameConstants"))
local JobsController = require(ReplicatedStorage.Modules.Client.Jobs.JobsController)
local JobsUtil = require(ReplicatedStorage.Modules.Shared.Jobs.JobsUtil)
local JobsConstants = require(ReplicatedStorage.Modules.Shared.Jobs.JobsConstants)
local DeliveryJobTask = require(ReplicatedStorage.Modules.Client.Jobs.Tasks.DeliveryJobTask)
local DeliveryConstants = require(ReplicatedStorage.Modules.Shared.Jobs.Delivery.DeliveryConstants)
local DeliveryUtil = require(ReplicatedStorage.Modules.Shared.Jobs.Delivery.DeliveryUtil)
local TowablesController = require(ReplicatedStorage.Modules.Client.Towables.TowablesController)
local CarTrailerUtil = require(ReplicatedStorage.Modules.Shared.Vehicles.CarTrailerUtil)
local VehicleUtil = require(ReplicatedStorage.Modules.Shared.Vehicles.VehicleUtil)

local Env = (type(getgenv) == "function" and getgenv()) or _G
local CurrentSessionId = os.clock()
Env.AutoDeliverySession = CurrentSessionId
Env.AutoDelivery = true

if type(Env.DE_Connections) == "table" then
	for _, conn in ipairs(Env.DE_Connections) do
		pcall(function() conn:Disconnect() end)
	end
end
Env.DE_Connections = {}

local function trackConnection(conn)
	table.insert(Env.DE_Connections, conn)
	return conn
end

local HIGH_RISK_MODE = (DeliveryConstants.DeliveryModes and (DeliveryConstants.DeliveryModes.HighRisk or DeliveryConstants.DeliveryModes.Risky)) or "HighRisk"
local MAIN_PLACE_ID = 3351674303
local AFK_PLACE_ID = (GameConstants and GameConstants.PlaceIds and GameConstants.PlaceIds.AFK) or 99421106727783
local DELIVERY_TAG = DeliveryConstants.Tags.DeliveryLocation

local CONFIG = {
	TruckId = "Ford-LTL9000-1989",
	TrailerId = "FlatBedSemi",
	DeliveryMode = HIGH_RISK_MODE,
	ExactPadRadius = 55,
	FallbackPadRadius = 175,
	InZoneRadiusXZ = 22,
	StallRetryTime = 7.0,
	AutoStartOnLoad = true,
	AutoClickPlay = true,
	AutoSpawnSetup = true,
	AutoReconnect = true,
	AntiAFK = true,
	ScriptUrl = "",
	WorkspaceFileName = "DE_AutoDelivery.lua",
}

Env.AutoDelivery = CONFIG.AutoStartOnLoad

local RUNTIME = {
	isDeliveringLatch = false,
	trailerRelativeCF = CFrame.new(0, 0, 23),
	hasCalibratedOffset = false,
	requeueArmed = false,
	reconnecting = false,
}

-- ================= ระบบรันสคริปต์ซ้ำเมื่อเซิร์ฟรี / ย้ายเซิร์ฟ =================
local function getQueueTeleportFn()
	if type(queue_on_teleport) == "function" then
		return queue_on_teleport
	end
	if type(syn) == "table" and type(syn.queue_on_teleport) == "function" then
		return syn.queue_on_teleport
	end
	if type(fluxus) == "table" and type(fluxus.queue_on_teleport) == "function" then
		return fluxus.queue_on_teleport
	end
	return nil
end

local function armAutoRequeue()
	if RUNTIME.requeueArmed then return end
	local queueFn = getQueueTeleportFn()
	if not queueFn then return end

	local loaderCode = nil
	if type(CONFIG.ScriptUrl) == "string" and CONFIG.ScriptUrl ~= "" then
		loaderCode = string.format('loadstring(game:HttpGet(%q))()', CONFIG.ScriptUrl)
	elseif type(isfile) == "function" and type(readfile) == "function" and isfile(CONFIG.WorkspaceFileName) then
		loaderCode = string.format('loadstring(readfile(%q))()', CONFIG.WorkspaceFileName)
	elseif type(Env.DE_ScriptSource) == "string" and Env.DE_ScriptSource ~= "" then
		loaderCode = Env.DE_ScriptSource
	end

	if loaderCode then
		local ok = pcall(queueFn, loaderCode)
		if ok then
			RUNTIME.requeueArmed = true
		end
	end
end

armAutoRequeue()

trackConnection(LocalPlayer.OnTeleport:Connect(function()
	armAutoRequeue()
end))

local function triggerServerRejoin()
	if not CONFIG.AutoReconnect or RUNTIME.reconnecting then return end
	RUNTIME.reconnecting = true
	armAutoRequeue()
	task.spawn(function()
		while RUNTIME.reconnecting do
			pcall(function()
				TeleportService:Teleport(MAIN_PLACE_ID, LocalPlayer)
			end)
			task.wait(6)
		end
	end)
end

trackConnection(GuiService.ErrorMessageChanged:Connect(function()
	local msg = GuiService:GetErrorMessage()
	if msg and msg ~= "" then
		triggerServerRejoin()
	end
end))

pcall(function()
	local promptOverlay = CoreGui:WaitForChild("RobloxPromptGui", 5):WaitForChild("promptOverlay", 5)
	if promptOverlay then
		trackConnection(promptOverlay.ChildAdded:Connect(function(child)
			if child.Name == "ErrorPrompt" then
				task.wait(1.5)
				triggerServerRejoin()
			end
		end))
	end
end)

-- ================= ระบบกดหน้า Play ตอนเข้าเกม =================
local function clickGuiButton(btn)
	if not btn or not btn.Parent then return end
	pcall(function()
		if type(firesignal) == "function" then
			firesignal(btn.MouseButton1Click)
			firesignal(btn.Activated)
		end
	end)
	pcall(function()
		local vim = game:GetService("VirtualInputManager")
		local pos = btn.AbsolutePosition + (btn.AbsoluteSize * 0.5)
		vim:SendMouseButtonEvent(pos.X, pos.Y, 0, true, game, 1)
		task.wait(0.04)
		vim:SendMouseButtonEvent(pos.X, pos.Y, 0, false, game, 1)
	end)
end

local function findStartPlayButton()
	for _, gui in ipairs(PlayerGui:GetChildren()) do
		if gui:IsA("ScreenGui") and gui.Enabled and gui.Name ~= "DE_AutoDelivery_UI" then
			local guiName = gui.Name:lower()
			local isIntroContainer = guiName:find("intro") or guiName:find("menu") or guiName:find("title") or guiName:find("play") or guiName:find("start") or guiName:find("load")
			for _, desc in ipairs(gui:GetDescendants()) do
				if desc:IsA("GuiButton") and desc.Visible and desc.Active then
					local rawText = ""
					if desc:IsA("TextButton") then
						rawText = desc.Text
					else
						local lbl = desc:FindFirstChildWhichIsA("TextLabel", true)
						if lbl then rawText = lbl.Text end
					end
					local cleanText = rawText:gsub("%s+", ""):lower()
					local btnName = desc.Name:lower()
					if cleanText == "play" or cleanText == "play!" or cleanText == "start" or (isIntroContainer and btnName:find("play")) then
						return desc
					end
				end
			end
		end
	end
	return nil
end

local function handleStartPlayScreen()
	if not CONFIG.AutoClickPlay then return end
	local deadline = os.clock() + 18
	local clickedPlay = false

	while os.clock() < deadline do
		local playBtn = findStartPlayButton()
		if playBtn then
			clickGuiButton(playBtn)
			clickedPlay = true
			task.wait(0.6)
		elseif clickedPlay then
			break
		elseif LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart") then
			break
		end
		task.wait(0.35)
	end

	local charDeadline = os.clock() + 15
	while os.clock() < charDeadline do
		local char = LocalPlayer.Character
		if char and char:FindFirstChild("HumanoidRootPart") then
			break
		end
		task.wait(0.25)
	end

	if clickedPlay then
		task.wait(1.5)
	end
end

-- ================= ระบบ Cache ลดการสร้างขยะในแรม =================
local CACHE = {
	vehicle = nil,
	vehicleRoot = nil,
	vehicleSeat = nil,
	trailer = nil,
	trailerRoot = nil,
	lastStreamPos = nil,
	lastStreamTime = 0,
	locations = CollectionService:GetTagged(DELIVERY_TAG),
	locationsDirty = false,
}

trackConnection(CollectionService:GetInstanceAddedSignal(DELIVERY_TAG):Connect(function()
	CACHE.locationsDirty = true
end))

trackConnection(CollectionService:GetInstanceRemovedSignal(DELIVERY_TAG):Connect(function()
	CACHE.locationsDirty = true
end))

local function getTaggedLocations()
	if CACHE.locationsDirty then
		CACHE.locations = CollectionService:GetTagged(DELIVERY_TAG)
		CACHE.locationsDirty = false
	end
	return CACHE.locations
end

local SharedRaycastParams = RaycastParams.new()
SharedRaycastParams.FilterType = Enum.RaycastFilterType.Exclude
SharedRaycastParams.RespectCanCollide = true

local function getRootPart(model)
	if not model or not model.Parent then return nil end
	local primary = model.PrimaryPart or model:FindFirstChild("Weight") or model:FindFirstChildWhichIsA("BasePart", true)
	if primary and primary.AssemblyRootPart then
		return primary.AssemblyRootPart
	end
	return primary
end

local function isValidPart(part)
	return part ~= nil and typeof(part) == "Instance" and part.Parent ~= nil and part:IsDescendantOf(Workspace)
end

local function flatDistanceXZ(posA, posB)
	local dx = posA.X - posB.X
	local dz = posA.Z - posB.Z
	return math.sqrt(dx * dx + dz * dz)
end

local function safeRequestStream(pos, timeoutWait)
	if not pos then return end
	local now = os.clock()
	if CACHE.lastStreamPos and (CACHE.lastStreamPos - pos).Magnitude < 35 and (now - CACHE.lastStreamTime) < 0.8 then
		return
	end
	CACHE.lastStreamPos = pos
	CACHE.lastStreamTime = now

	local done = false
	task.spawn(function()
		pcall(function()
			LocalPlayer:RequestStreamAroundAsync(pos, timeoutWait or 1.6)
		end)
		done = true
	end)
	local deadline = os.clock() + (timeoutWait or 1.4)
	while not done and os.clock() < deadline do
		task.wait(0.05)
	end
end

-- ================= ระบบบล็อกการย้ายไปด่าน AFK =================
local function isAFKTeleportCall(remoteName, ...)
	local nameLower = tostring(remoteName):lower()
	if nameLower:find("afk") then
		return true
	end
	local count = select("#", ...)
	for i = 1, count do
		local v = select(i, ...)
		local s = tostring(v):lower()
		if s == "afk" or s:find("afk") or v == AFK_PLACE_ID or s == tostring(AFK_PLACE_ID) then
			return true
		end
	end
	return false
end

if Remotes and not Env.DE_AFKHooked then
	Env.DE_AFKHooked = true
	local oldFireServer = Remotes.fireServer
	if type(oldFireServer) == "function" then
		Remotes.fireServer = function(remoteName, ...)
			if CONFIG.AntiAFK and isAFKTeleportCall(remoteName, ...) then
				return
			end
			return oldFireServer(remoteName, ...)
		end
	end

	local oldInvokeServer = Remotes.invokeServer
	if type(oldInvokeServer) == "function" then
		Remotes.invokeServer = function(remoteName, ...)
			if CONFIG.AntiAFK and isAFKTeleportCall(remoteName, ...) then
				return nil
			end
			return oldInvokeServer(remoteName, ...)
		end
	end
end

pcall(function()
	local clientFolder = ReplicatedStorage.Modules:FindFirstChild("Client")
	if clientFolder then
		for _, desc in ipairs(clientFolder:GetDescendants()) do
			if desc:IsA("ModuleScript") and desc.Name:lower():find("afk") then
				local mod = safeRequire(desc)
				if type(mod) == "table" then
					for k, v in pairs(mod) do
						if type(v) == "function" and k ~= "FrameworkInit" and k ~= "FrameworkStart" then
							mod[k] = function() return false end
						end
					end
				end
			end
		end
		local ptc = clientFolder:FindFirstChild("PlaceTeleportController", true)
		local ptcMod = safeRequire(ptc)
		if type(ptcMod) == "table" and type(ptcMod.TeleportToPlace) == "function" and not ptcMod._afkHooked then
			ptcMod._afkHooked = true
			local oldTp = ptcMod.TeleportToPlace
			ptcMod.TeleportToPlace = function(placeKey, ...)
				if CONFIG.AntiAFK and tostring(placeKey):lower():find("afk") then
					return
				end
				return oldTp(placeKey, ...)
			end
		end
	end
end)

-- ================= ระบบค้นหาหัวลากและพ่วงหลังแบบหลายชั้น =================
local VehiclesFolder = Workspace:FindFirstChild("Vehicles")

local function getMyVehicle()
	local v = VehicleUtil.GetPlayerSpawnedVehicle(LocalPlayer)
	if not v then
		if not VehiclesFolder or not VehiclesFolder.Parent then
			VehiclesFolder = Workspace:FindFirstChild("Vehicles")
		end
		if VehiclesFolder then
			v = VehiclesFolder:FindFirstChild(LocalPlayer.Name)
		end
	end
	if v and v.Parent and v:GetPivot().Position.Y < -50 then
		return nil
	end
	return v
end

local function resolveModelFromInstance(inst, excludeVehicle)
	if typeof(inst) ~= "Instance" then return nil end
	local model = inst:IsA("Model") and inst or inst:FindFirstAncestorOfClass("Model")
	if model and model.Parent and model:IsDescendantOf(Workspace) and model ~= excludeVehicle and model ~= LocalPlayer.Character then
		return model
	end
	return nil
end

local function extractTrailerInstance(raw, excludeVehicle)
	if typeof(raw) == "Instance" then
		return resolveModelFromInstance(raw, excludeVehicle)
	elseif type(raw) == "table" then
		for _, key in ipairs({ "Model", "Trailer", "Instance", "Vehicle", "Root" }) do
			if typeof(raw[key]) == "Instance" then
				local m = resolveModelFromInstance(raw[key], excludeVehicle)
				if m then return m end
			end
		end
	end
	return nil
end

local function getTrailerFromHitch(vehicle)
	if not vehicle or not vehicle.Parent then return nil end
	local char = LocalPlayer.Character

	local okHitch, hitch = pcall(function()
		return CarTrailerUtil.GetHitchPart(vehicle, false)
	end)
	if not okHitch or not hitch then
		for _, d in ipairs(vehicle:GetDescendants()) do
			if d:IsA("BasePart") then
				local n = d.Name:lower()
				if n:find("hitch") or n:find("fifthwheel") or n:find("coupler") then
					hitch = d
					break
				end
			end
		end
	end

	if hitch and hitch:IsA("BasePart") then
		for _, part in ipairs(hitch:GetConnectedParts(true)) do
			if not part:IsDescendantOf(vehicle) and (not char or not part:IsDescendantOf(char)) then
				local m = resolveModelFromInstance(part, vehicle)
				if m then return m end
			end
		end
	end

	for _, d in ipairs(vehicle:GetDescendants()) do
		if d:IsA("Constraint") then
			local p0 = d.Attachment0 and d.Attachment0.Parent
			local p1 = d.Attachment1 and d.Attachment1.Parent
			for _, p in ipairs({ p0, p1 }) do
				if p and p:IsA("BasePart") and not p:IsDescendantOf(vehicle) and (not char or not p:IsDescendantOf(char)) then
					local m = resolveModelFromInstance(p, vehicle)
					if m then return m end
				end
			end
		elseif d:IsA("JointInstance") then
			for _, p in ipairs({ d.Part0, d.Part1 }) do
				if p and p:IsA("BasePart") and not p:IsDescendantOf(vehicle) and (not char or not p:IsDescendantOf(char)) then
					local m = resolveModelFromInstance(p, vehicle)
					if m then return m end
				end
			end
		end
	end

	return nil
end

local function isOwnedTrailerModel(model, vehicle)
	if not model or not model:IsA("Model") or model == vehicle or model == LocalPlayer.Character then
		return false
	end

	local mName = model.Name
	local pName = LocalPlayer.Name
	local pId = LocalPlayer.UserId

	if mName == pName or mName == (pName .. "_Trailer") or mName == (pName .. "_Towable") then
		return true
	end

	for _, attrName in ipairs({ "Owner", "OwnerName", "Player", "PlayerName", "Driver" }) do
		local val = model:GetAttribute(attrName)
		if val ~= nil and tostring(val) == pName then
			return true
		end
	end

	for _, attrId in ipairs({ "OwnerId", "UserId", "PlayerId" }) do
		local val = model:GetAttribute(attrId)
		if val ~= nil and tonumber(val) == pId then
			return true
		end
	end

	local vId = model:GetAttribute("VehicleId") or model:GetAttribute("TowableId") or model:GetAttribute("TrailerId")
	if (vId == CONFIG.TrailerId or mName == CONFIG.TrailerId) and vehicle and vehicle.Parent then
		if (model:GetPivot().Position - vehicle:GetPivot().Position).Magnitude <= 65 then
			return true
		end
	end

	return false
end

local function getMyTrailer(vehicle)
	vehicle = vehicle or getMyVehicle()

	if TowablesController then
		for _, fnName in ipairs({ "GetAttachedTrailer", "GetSpawnedTrailer", "GetTowable", "GetPlayerTrailer" }) do
			local fn = TowablesController[fnName]
			if type(fn) == "function" then
				local ok1, res1 = pcall(fn)
				local m1 = ok1 and extractTrailerInstance(res1, vehicle)
				if m1 then return m1 end

				local ok2, res2 = pcall(fn, TowablesController)
				local m2 = ok2 and extractTrailerInstance(res2, vehicle)
				if m2 then return m2 end

				local ok3, res3 = pcall(fn, LocalPlayer)
				local m3 = ok3 and extractTrailerInstance(res3, vehicle)
				if m3 then return m3 end
			end
		end
	end

	if CarTrailerUtil and vehicle then
		for _, fnName in ipairs({ "GetAttachedTrailer", "GetTrailer", "GetTowedVehicle" }) do
			local fn = CarTrailerUtil[fnName]
			if type(fn) == "function" then
				local ok, res = pcall(fn, vehicle)
				local m = ok and extractTrailerInstance(res, vehicle)
				if m then return m end
			end
		end
	end

	local hitchTrailer = getTrailerFromHitch(vehicle)
	if hitchTrailer then
		return hitchTrailer
	end

	for _, folderName in ipairs({ "Towables", "Trailers", "Vehicles" }) do
		local folder = Workspace:FindFirstChild(folderName)
		if folder then
			local byName = folder:FindFirstChild(LocalPlayer.Name)
			if byName and byName ~= vehicle and byName:IsA("Model") then
				return byName
			end
			for _, child in ipairs(folder:GetChildren()) do
				if isOwnedTrailerModel(child, vehicle) then
					return child
				end
			end
		end
	end

	for _, child in ipairs(Workspace:GetChildren()) do
		if isOwnedTrailerModel(child, vehicle) then
			return child
		end
	end

	if CACHE.trailer and CACHE.trailer.Parent and CACHE.trailer:IsDescendantOf(Workspace) and CACHE.trailer ~= vehicle then
		if not vehicle or (CACHE.trailer:GetPivot().Position - vehicle:GetPivot().Position).Magnitude <= 65 then
			return CACHE.trailer
		end
	end

	return nil
end

local function refreshVehicleCache(vehicle, trailer)
	if vehicle ~= CACHE.vehicle or not (CACHE.vehicleRoot and CACHE.vehicleRoot.Parent) then
		CACHE.vehicle = vehicle
		if vehicle and vehicle.Parent then
			CACHE.vehicleRoot = getRootPart(vehicle)
			CACHE.vehicleSeat = vehicle:FindFirstChildOfClass("VehicleSeat", true)
		else
			CACHE.vehicleRoot = nil
			CACHE.vehicleSeat = nil
		end
	elseif vehicle and vehicle.Parent and not (CACHE.vehicleSeat and CACHE.vehicleSeat.Parent) then
		CACHE.vehicleSeat = vehicle:FindFirstChildOfClass("VehicleSeat", true)
	end

	if trailer and trailer.Parent then
		if trailer ~= CACHE.trailer or not (CACHE.trailerRoot and CACHE.trailerRoot.Parent) then
			CACHE.trailer = trailer
			CACHE.trailerRoot = getRootPart(trailer)
		end
	elseif CACHE.trailer and not CACHE.trailer.Parent then
		CACHE.trailer = nil
		CACHE.trailerRoot = nil
	end
end

local function isTrailerAttached(vehicle)
	if not vehicle or not vehicle.Parent then return false end
	local trailer = getMyTrailer(vehicle)
	if trailer and trailer.Parent then
		local dist = (trailer:GetPivot().Position - vehicle:GetPivot().Position).Magnitude
		if dist <= 55 then
			return true
		end
	end
	local ok, hitch = pcall(function()
		return CarTrailerUtil.GetHitchPart(vehicle, false)
	end)
	return ok and hitch and hitch:GetAttribute("IsAttached") == true
end

local function calibrateTrailerOffset(vehicle, trailer)
	if not vehicle or not vehicle.Parent or not trailer or not trailer.Parent then
		return
	end
	local vPivot = vehicle:GetPivot()
	local tPivot = trailer:GetPivot()
	local dist = (vPivot.Position - tPivot.Position).Magnitude
	if dist >= 10 and dist <= 48 then
		RUNTIME.trailerRelativeCF = vPivot:ToObjectSpace(tPivot)
		RUNTIME.hasCalibratedOffset = true
	end
end

-- ================= ระบบควบคุมรถและฟิสิกส์ =================
local function zeroVelocity(model)
	if not model or not model.Parent then return end
	local seenRoots = {}
	for _, desc in ipairs(model:GetDescendants()) do
		if desc:IsA("BasePart") then
			local asmRoot = desc.AssemblyRootPart or desc
			if not seenRoots[asmRoot] then
				seenRoots[asmRoot] = true
				asmRoot.AssemblyLinearVelocity = Vector3.zero
				asmRoot.AssemblyAngularVelocity = Vector3.zero
			end
		end
	end
end

local function setVehicleAnchored(vehicle, trailer, anchored)
	trailer = trailer or getMyTrailer(vehicle)
	refreshVehicleCache(vehicle, trailer)
	if CACHE.vehicleRoot and CACHE.vehicleRoot.Parent then
		CACHE.vehicleRoot.Anchored = anchored
	end
	if CACHE.trailerRoot and CACHE.trailerRoot.Parent then
		CACHE.trailerRoot.Anchored = anchored
	end
end

local function wakeVehiclePhysics(vehicle, trailer)
	if not vehicle or not vehicle.Parent then return end
	trailer = trailer or getMyTrailer(vehicle)
	refreshVehicleCache(vehicle, trailer)
	setVehicleAnchored(vehicle, trailer, false)

	local root = CACHE.vehicleRoot
	if root and root.Parent then
		root.AssemblyLinearVelocity = Vector3.new(0, -0.4, 0)
		root.AssemblyAngularVelocity = Vector3.zero
	end
	if CACHE.trailerRoot and CACHE.trailerRoot.Parent then
		CACHE.trailerRoot.AssemblyLinearVelocity = Vector3.new(0, -0.4, 0)
		CACHE.trailerRoot.AssemblyAngularVelocity = Vector3.zero
	end

	local seat = CACHE.vehicleSeat
	if seat and seat.Parent then
		pcall(function()
			seat.ThrottleFloat = 0.01
			task.delay(0.05, function()
				if seat and seat.Parent then
					seat.ThrottleFloat = 0
					seat.Throttle = 0
				end
			end)
		end)
	end
end

local function dampSlidingIfNeeded()
	local vehicle = CACHE.vehicle or getMyVehicle()
	if not vehicle or not vehicle.Parent then return end
	local trailer = getMyTrailer(vehicle)
	refreshVehicleCache(vehicle, trailer)

	local vRoot = CACHE.vehicleRoot
	if vRoot and vRoot.Parent then
		local vel = vRoot.AssemblyLinearVelocity
		local horizSpeedSq = (vel.X * vel.X) + (vel.Z * vel.Z)
		if horizSpeedSq > 4.0 or vRoot.AssemblyAngularVelocity.Magnitude > 1.0 then
			vRoot.AssemblyLinearVelocity = Vector3.new(0, vel.Y * 0.5, 0)
			vRoot.AssemblyAngularVelocity = Vector3.zero
			if CACHE.trailerRoot and CACHE.trailerRoot.Parent then
				local tVel = CACHE.trailerRoot.AssemblyLinearVelocity
				CACHE.trailerRoot.AssemblyLinearVelocity = Vector3.new(0, tVel.Y * 0.5, 0)
				CACHE.trailerRoot.AssemblyAngularVelocity = Vector3.zero
			end
		end
	end
end

local function ensurePlayerSeated(vehicle)
	if not vehicle or not vehicle.Parent then return false end
	local char = LocalPlayer.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not hum or hum.Health <= 0 then return false end

	refreshVehicleCache(vehicle, getMyTrailer(vehicle))
	local seat = CACHE.vehicleSeat
	if not seat or not seat.Parent then return false end

	if hum.SeatPart ~= seat then
		setVehicleAnchored(vehicle, getMyTrailer(vehicle), false)
		zeroVelocity(vehicle)
		pcall(function() seat:Sit(hum) end)
		task.wait(0.08)
		if hum.SeatPart ~= seat then
			char:PivotTo(seat.CFrame)
			task.wait(0.08)
			pcall(function() seat:Sit(hum) end)
			task.wait(0.15)
		end
	end
	return hum.SeatPart == seat
end

local function getParkingProfile(attemptIndex)
	local mode = (attemptIndex or 0) % 3
	if mode == 1 then
		-- เลื่อนให้ตัวพ่วงหลังอยู่กลางจุดส่ง
		return false, -17
	elseif mode == 2 then
		-- กลับหัวรถ 180 องศาและเอาพ่วงวางกลางจุดส่ง
		return true, -17
	end
	return false, -6
end

local function getSlopeAlignedGroundCFrame(targetCF, char, vehicle, trailer, attemptIndex)
	local pos = targetCF.Position
	local _, yaw, _ = targetCF:ToEulerAnglesYXZ()
	local flipYaw, forwardOffset = getParkingProfile(attemptIndex)
	if flipYaw then
		yaw = yaw + math.pi
	end

	local exclusions = { char, vehicle, trailer }
	local taggedPads = getTaggedLocations()
	for i = 1, #taggedPads do
		exclusions[#exclusions + 1] = taggedPads[i]
	end
	SharedRaycastParams.FilterDescendantsInstances = exclusions

	local function castGround(checkPos)
		local hit = Workspace:Raycast(checkPos + Vector3.new(0, 18, 0), Vector3.new(0, -80, 0), SharedRaycastParams)
		if not hit then
			hit = Workspace:Raycast(checkPos + Vector3.new(0, 55, 0), Vector3.new(0, -150, 0), SharedRaycastParams)
		end
		return hit and hit.Position.Y or checkPos.Y
	end

	local flatRot = CFrame.Angles(0, yaw, 0)
	local lookVec = flatRot.LookVector

	local frontCheck = pos + (lookVec * 6)
	local backCheck = pos - (lookVec * 22)
	local centerY = castGround(pos)
	local frontY = castGround(frontCheck)
	local backY = castGround(backCheck)

	local pitch = math.atan2(frontY - backY, 28)
	pitch = math.clamp(pitch, math.rad(-20), math.rad(20))

	local baseHeight = math.max(centerY, frontY, backY) + 2.5
	return CFrame.new(pos.X, baseHeight, pos.Z) * CFrame.Angles(0, yaw, 0) * CFrame.Angles(pitch, 0, 0) * CFrame.new(0, 0, forwardOffset)
end

local function getDeliveryLocationPart(targetPos, customRadius)
	local locations = getTaggedLocations()

	if targetPos then
		local closestPart = nil
		local closestDist = math.huge
		local radiusLimit = customRadius or CONFIG.ExactPadRadius

		for i = 1, #locations do
			local part = locations[i]
			if isValidPart(part) then
				local dist = flatDistanceXZ(part.Position, targetPos)
				if dist < closestDist then
					closestDist = dist
					closestPart = part
				end
			end
		end
		if closestPart and closestDist <= radiusLimit then
			return closestPart
		end
		return nil
	end

	local fallbackPart = nil
	for i = 1, #locations do
		local part = locations[i]
		if isValidPart(part) then
			local canInteract = DeliveryUtil.CanPlayerInteractWithDeliveryLocation(LocalPlayer, part)
			local isLast = DeliveryUtil.IsLastDeliveryLocation(LocalPlayer, part)
			local towableOk = part:GetAttribute(DeliveryConstants.LocationAttributes.TowableAllowed) == true
				or part:GetAttribute(DeliveryConstants.LocationAttributes.TowableExclusive) == true

			if canInteract and not isLast and towableOk then
				return part
			end
			if towableOk and not isLast then
				fallbackPart = fallbackPart or part
			end
		end
	end

	return fallbackPart or locations[1]
end

local function isVehicleOrTrailerNearPad(vehicle, trailer, padPos, radius)
	if vehicle and vehicle.Parent and flatDistanceXZ(vehicle:GetPivot().Position, padPos) <= radius then
		return true
	end
	if trailer and trailer.Parent and flatDistanceXZ(trailer:GetPivot().Position, padPos) <= radius then
		return true
	end
	return false
end

local function pivotTruckAndTrailerAligned(vehicle, trailer, cabCF)
	if not vehicle or not vehicle.Parent then return end
	trailer = trailer or getMyTrailer(vehicle)
	refreshVehicleCache(vehicle, trailer)

	if trailer and trailer.Parent then
		calibrateTrailerOffset(vehicle, trailer)
	end

	setVehicleAnchored(vehicle, trailer, false)

	zeroVelocity(vehicle)
	if trailer and trailer.Parent then
		zeroVelocity(trailer)
	end

	local targetTrailerCF = cabCF * RUNTIME.trailerRelativeCF

	vehicle:PivotTo(cabCF)
	if trailer and trailer.Parent then
		trailer:PivotTo(targetTrailerCF)
		zeroVelocity(trailer)
	end
	zeroVelocity(vehicle)
	wakeVehiclePhysics(vehicle, trailer)

	task.defer(function()
		local t = (trailer and trailer.Parent) and trailer or getMyTrailer(vehicle)
		if t and t.Parent and vehicle and vehicle.Parent then
			if (t:GetPivot().Position - vehicle:GetPivot().Position).Magnitude > 52 then
				t:PivotTo(vehicle:GetPivot() * RUNTIME.trailerRelativeCF)
				zeroVelocity(t)
			end
		end
	end)
end

local function teleportTruckAndTrailer(targetCFrame, waitForStreamPos, attemptIndex)
	local vehicle = getMyVehicle()
	local trailer = getMyTrailer(vehicle)
	local char = LocalPlayer.Character
	local destPos = waitForStreamPos or targetCFrame.Position

	refreshVehicleCache(vehicle, trailer)
	if vehicle and trailer then
		calibrateTrailerOffset(vehicle, trailer)
	end

	if vehicle then
		ensurePlayerSeated(vehicle)
	end

	local readyPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
	if isValidPart(readyPart) and vehicle then
		local cleanCabCF = getSlopeAlignedGroundCFrame(readyPart.CFrame, char, vehicle, trailer, attemptIndex)
		pivotTruckAndTrailerAligned(vehicle, trailer, cleanCabCF)
		return readyPart
	end

	safeRequestStream(destPos, 1.8)

	local waitDeadline = os.clock() + 1.5
	local streamedPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
	while not isValidPart(streamedPart) and os.clock() < waitDeadline do
		task.wait(0.08)
		streamedPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
	end

	streamedPart = streamedPart or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)

	if not isValidPart(streamedPart) and vehicle and vehicle.Parent then
		trailer = trailer or getMyTrailer(vehicle)
		local tempCF = CFrame.new(destPos + Vector3.new(0, 12, 0))
		vehicle:PivotTo(tempCF)
		if trailer and trailer.Parent then
			trailer:PivotTo(tempCF * RUNTIME.trailerRelativeCF)
		end
		zeroVelocity(vehicle)
		if trailer then zeroVelocity(trailer) end
		setVehicleAnchored(vehicle, trailer, true)

		local padWait = os.clock() + 1.2
		while not isValidPart(streamedPart) and os.clock() < padWait do
			task.wait(0.08)
			streamedPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
				or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)
		end
		setVehicleAnchored(vehicle, trailer, false)
	end

	if vehicle and vehicle.Parent then
		trailer = trailer or getMyTrailer(vehicle)
		local finalTargetCF = isValidPart(streamedPart) and streamedPart.CFrame or CFrame.new(destPos)
		local cleanCabCF = getSlopeAlignedGroundCFrame(finalTargetCF, char, vehicle, trailer, attemptIndex)
		pivotTruckAndTrailerAligned(vehicle, trailer, cleanCabCF)
		return streamedPart
	elseif char then
		char:PivotTo(CFrame.new(destPos + Vector3.new(0, 6, 0)))
	end
	return nil
end

local function setupTruckAndTrailer()
	if not CONFIG.AutoSpawnSetup then return end
	local vehicle = getMyVehicle()

	if not vehicle or not vehicle.Parent or vehicle:GetAttribute("VehicleId") ~= CONFIG.TruckId then
		local args = {
			[1] = "Spawn",
			[2] = CONFIG.TruckId,
			[5] = Vector3.new(-0.1908005177974701, 0, -0.9816288352012634)
		}
		pcall(function()
			RemotesFolder:WaitForChild("VehicleEvent"):FireServer(unpack(args))
		end)

		local timeout = os.clock() + 10
		repeat
			task.wait(0.15)
			vehicle = getMyVehicle()
		until (vehicle and vehicle:FindFirstChild("Weight")) or os.clock() > timeout
		task.wait(0.4)
		CACHE.vehicle = nil
		CACHE.trailer = nil
		RUNTIME.hasCalibratedOffset = false
		refreshVehicleCache(vehicle, getMyTrailer(vehicle))
	end

	if vehicle then
		ensurePlayerSeated(vehicle)
	end

	local trailer = getMyTrailer(vehicle)
	if vehicle and (not isTrailerAttached(vehicle) or not trailer) then
		pcall(function()
			TowablesController.AttemptToSpawnTowable(CONFIG.TrailerId)
		end)

		local timeout = os.clock() + 8
		repeat
			task.wait(0.15)
			trailer = getMyTrailer(vehicle)
		until (isTrailerAttached(vehicle) and trailer ~= nil) or os.clock() > timeout
		task.wait(0.35)

		trailer = getMyTrailer(vehicle)
		CACHE.trailer = nil
		refreshVehicleCache(vehicle, trailer)
		calibrateTrailerOffset(vehicle, trailer)
	elseif vehicle and trailer then
		calibrateTrailerOffset(vehicle, trailer)
	end
end

local function getDeliveryMetrics(state)
	local carried = (state and state.ItemsCarried)
		or (DeliveryUtil.GetItemsCarried and DeliveryUtil.GetItemsCarried(LocalPlayer))
		or LocalPlayer:GetAttribute("ItemsCarried")
		or 0

	local maxCap = (state and state.MaxCapacity)
		or (DeliveryUtil.GetMaxCapacity and DeliveryUtil.GetMaxCapacity(LocalPlayer))
		or LocalPlayer:GetAttribute("MaxCapacity")
		or 8

	local remAtPickup = (state and state.PackagesRemainingAtPickup)
		or (DeliveryUtil.GetPackagesRemainingAtPickup and DeliveryUtil.GetPackagesRemainingAtPickup(LocalPlayer))
		or LocalPlayer:GetAttribute("PackagesRemainingAtPickup")

	return tonumber(carried) or 0, tonumber(maxCap) or 8, remAtPickup ~= nil and tonumber(remAtPickup) or nil
end

-- ไม่สั่งจบงานอัตโนมัติ เพื่อรักษาเลเวลอาชีพสะสม (เช่น เวล 30+) ไม่ให้รีเซ็ต
local function ensureDeliveryJobStarted()
	local state = DeliveryJobTask.GetCurrentDeliveryState()
	local carried = getDeliveryMetrics(state)

	if not JobsUtil.DoesPlayerHaveJob(LocalPlayer, JobsConstants.JobIds.Delivery) then
		pcall(function()
			Remotes.fireServer(
				JobsConstants.Remotes.RequestStartJobSession,
				JobsConstants.JobIds.Delivery,
				"jobPad",
				CONFIG.DeliveryMode
			)
		end)
		RUNTIME.isDeliveringLatch = false
		task.wait(0.9)
	end

	if carried == 0 and DeliveryConstants.RemoteEvents and DeliveryConstants.RemoteEvents.SetDeliveryMode then
		pcall(function()
			Remotes.fireServer(DeliveryConstants.RemoteEvents.SetDeliveryMode, CONFIG.DeliveryMode)
		end)
	end
end

-- ================= UI คลีน =================
local OldGui = PlayerGui:FindFirstChild("DE_AutoDelivery_UI")
if OldGui then
	OldGui:Destroy()
end

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "DE_AutoDelivery_UI"
ScreenGui.ResetOnSpawn = false
ScreenGui.IgnoreGuiInset = true
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.DisplayOrder = 999
ScreenGui.Parent = PlayerGui

local FloatBtn = Instance.new("TextButton")
FloatBtn.Size = UDim2.fromOffset(40, 40)
FloatBtn.Position = UDim2.new(0, 18, 0.5, -20)
FloatBtn.BackgroundColor3 = Color3.fromRGB(20, 22, 30)
FloatBtn.Text = "UI"
FloatBtn.TextSize = 13
FloatBtn.Font = Enum.Font.GothamBold
FloatBtn.TextColor3 = Color3.fromRGB(240, 245, 255)
FloatBtn.Parent = ScreenGui
Instance.new("UICorner", FloatBtn).CornerRadius = UDim.new(0, 8)
local FloatStroke = Instance.new("UIStroke", FloatBtn)
FloatStroke.Color = Color3.fromRGB(55, 65, 90)
FloatStroke.Thickness = 1.5

local MainFrame = Instance.new("Frame")
MainFrame.Size = UDim2.fromOffset(310, 266)
MainFrame.Position = UDim2.new(0.5, -155, 0.5, -133)
MainFrame.BackgroundColor3 = Color3.fromRGB(15, 17, 24)
MainFrame.BorderSizePixel = 0
MainFrame.Parent = ScreenGui
Instance.new("UICorner", MainFrame).CornerRadius = UDim.new(0, 10)
local MainStroke = Instance.new("UIStroke", MainFrame)
MainStroke.Color = Color3.fromRGB(45, 55, 80)
MainStroke.Thickness = 1.5

local function makeDraggable(handle, frame)
	local dragging = false
	local dragInput = nil
	local dragStart = nil
	local startPos = nil

	trackConnection(handle.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
		end
	end))

	trackConnection(handle.InputChanged:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
			dragInput = input
		end
	end))

	trackConnection(UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = false
		end
	end))

	trackConnection(UserInputService.InputChanged:Connect(function(input)
		if input == dragInput and dragging and dragStart and startPos then
			local delta = input.Position - dragStart
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
		end
	end))
end
makeDraggable(FloatBtn, FloatBtn)

local TopBar = Instance.new("Frame")
TopBar.Size = UDim2.new(1, 0, 0, 34)
TopBar.BackgroundColor3 = Color3.fromRGB(22, 25, 36)
TopBar.BorderSizePixel = 0
TopBar.Parent = MainFrame
Instance.new("UICorner", TopBar).CornerRadius = UDim.new(0, 10)
makeDraggable(TopBar, MainFrame)

local TitleLabel = Instance.new("TextLabel")
TitleLabel.Size = UDim2.new(1, -60, 1, 0)
TitleLabel.Position = UDim2.fromOffset(12, 0)
TitleLabel.BackgroundTransparency = 1
TitleLabel.Text = "Auto Delivery"
TitleLabel.TextColor3 = Color3.fromRGB(240, 245, 255)
TitleLabel.Font = Enum.Font.GothamBold
TitleLabel.TextSize = 13
TitleLabel.TextXAlignment = Enum.TextXAlignment.Left
TitleLabel.Parent = TopBar

local MinBtn = Instance.new("TextButton")
MinBtn.Size = UDim2.fromOffset(24, 22)
MinBtn.Position = UDim2.new(1, -30, 0.5, -11)
MinBtn.BackgroundColor3 = Color3.fromRGB(35, 40, 58)
MinBtn.Text = "-"
MinBtn.TextColor3 = Color3.fromRGB(210, 220, 240)
MinBtn.Font = Enum.Font.GothamBold
MinBtn.TextSize = 14
MinBtn.Parent = TopBar
Instance.new("UICorner", MinBtn).CornerRadius = UDim.new(0, 5)

local function toggleWindow()
	MainFrame.Visible = not MainFrame.Visible
end
MinBtn.MouseButton1Click:Connect(toggleWindow)
FloatBtn.MouseButton1Click:Connect(toggleWindow)

local Container = Instance.new("Frame")
Container.Size = UDim2.new(1, -20, 1, -46)
Container.Position = UDim2.fromOffset(10, 40)
Container.BackgroundTransparency = 1
Container.Parent = MainFrame

local Layout = Instance.new("UIListLayout", Container)
Layout.Padding = UDim.new(0, 6)
Layout.SortOrder = Enum.SortOrder.LayoutOrder

local ToggleTweenInfo = TweenInfo.new(0.15)

local function addToggle(title, defaultVal, callback)
	local Row = Instance.new("Frame")
	Row.Size = UDim2.new(1, 0, 0, 32)
	Row.BackgroundColor3 = Color3.fromRGB(22, 25, 36)
	Row.Parent = Container
	Instance.new("UICorner", Row).CornerRadius = UDim.new(0, 6)

	local T = Instance.new("TextLabel")
	T.Size = UDim2.new(1, -64, 1, 0)
	T.Position = UDim2.fromOffset(12, 0)
	T.BackgroundTransparency = 1
	T.Text = title
	T.TextColor3 = Color3.fromRGB(235, 240, 255)
	T.Font = Enum.Font.GothamMedium
	T.TextSize = 12
	T.TextXAlignment = Enum.TextXAlignment.Left
	T.Parent = Row

	local Sw = Instance.new("TextButton")
	Sw.Size = UDim2.fromOffset(42, 20)
	Sw.Position = UDim2.new(1, -50, 0.5, -10)
	Sw.BackgroundColor3 = defaultVal and Color3.fromRGB(0, 190, 125) or Color3.fromRGB(50, 55, 75)
	Sw.Text = ""
	Sw.Parent = Row
	Instance.new("UICorner", Sw).CornerRadius = UDim.new(1, 0)

	local Knob = Instance.new("Frame")
	Knob.Size = UDim2.fromOffset(14, 14)
	Knob.Position = defaultVal and UDim2.fromOffset(25, 3) or UDim2.fromOffset(3, 3)
	Knob.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	Knob.Parent = Sw
	Instance.new("UICorner", Knob).CornerRadius = UDim.new(1, 0)

	local state = defaultVal
	Sw.MouseButton1Click:Connect(function()
		state = not state
		TweenService:Create(Sw, ToggleTweenInfo, {
			BackgroundColor3 = state and Color3.fromRGB(0, 190, 125) or Color3.fromRGB(50, 55, 75)
		}):Play()
		TweenService:Create(Knob, ToggleTweenInfo, {
			Position = state and UDim2.fromOffset(25, 3) or UDim2.fromOffset(3, 3)
		}):Play()
		callback(state)
	end)
end

local function addButton(title, btnLabel, callback)
	local Row = Instance.new("Frame")
	Row.Size = UDim2.new(1, 0, 0, 32)
	Row.BackgroundColor3 = Color3.fromRGB(22, 25, 36)
	Row.Parent = Container
	Instance.new("UICorner", Row).CornerRadius = UDim.new(0, 6)

	local T = Instance.new("TextLabel")
	T.Size = UDim2.new(1, -110, 1, 0)
	T.Position = UDim2.fromOffset(12, 0)
	T.BackgroundTransparency = 1
	T.Text = title
	T.TextColor3 = Color3.fromRGB(235, 240, 255)
	T.Font = Enum.Font.GothamMedium
	T.TextSize = 12
	T.TextXAlignment = Enum.TextXAlignment.Left
	T.Parent = Row

	local B = Instance.new("TextButton")
	B.Size = UDim2.fromOffset(88, 22)
	B.Position = UDim2.new(1, -96, 0.5, -11)
	B.BackgroundColor3 = Color3.fromRGB(40, 95, 180)
	B.Text = btnLabel
	B.TextColor3 = Color3.fromRGB(255, 255, 255)
	B.Font = Enum.Font.GothamBold
	B.TextSize = 11
	B.Parent = Row
	Instance.new("UICorner", B).CornerRadius = UDim.new(0, 5)

	B.MouseButton1Click:Connect(function()
		callback(B)
	end)
end

addToggle("ออโต้ส่งของ", Env.AutoDelivery, function(val)
	Env.AutoDelivery = val
	if not val then
		local v = getMyVehicle()
		local t = getMyTrailer(v)
		setVehicleAnchored(v, t, false)
	end
end)

addToggle("เสกรถและพ่วงอัตโนมัติ", CONFIG.AutoSpawnSetup, function(val)
	CONFIG.AutoSpawnSetup = val
end)

addToggle("ป้องกันด่าน AFK", CONFIG.AntiAFK, function(val)
	CONFIG.AntiAFK = val
end)

addButton("บังคับไปจุดส่งทันที", "ส่งทันที", function(btn)
	RUNTIME.isDeliveringLatch = true
	btn.Text = "สำเร็จ"
	task.delay(0.8, function()
		if btn and btn.Parent then btn.Text = "ส่งทันที" end
	end)
end)

addButton("เสกรถและพ่วง", "เสกใหม่", function(btn)
	btn.Text = "กำลังเสก"
	task.spawn(function()
		setupTruckAndTrailer()
		if btn and btn.Parent then btn.Text = "เสกใหม่" end
	end)
end)

addButton("รีเซ็ตอาชีพใหม่", "รีเซ็ต", function(btn)
	btn.Text = "รอสักครู่"
	task.spawn(function()
		pcall(function() JobsController.RequestEndJobSession("jobPad") end)
		RUNTIME.isDeliveringLatch = false
		task.wait(0.8)
		ensureDeliveryJobStarted()
		if btn and btn.Parent then btn.Text = "รีเซ็ต" end
	end)
end)

-- ================= ลูปป้องกันด่าน AFK =================
trackConnection(LocalPlayer.Idled:Connect(function()
	if CONFIG.AntiAFK then
		pcall(function()
			VirtualUser:CaptureController()
			VirtualUser:ClickButton2(Vector2.zero)
		end)
	end
end))

task.spawn(function()
	while ScreenGui and ScreenGui.Parent and Env.AutoDeliverySession == CurrentSessionId do
		if CONFIG.AntiAFK then
			if game.PlaceId == AFK_PLACE_ID then
				armAutoRequeue()
				pcall(function()
					TeleportService:Teleport(MAIN_PLACE_ID, LocalPlayer)
				end)
				task.wait(5)
			end

			local vehicle = CACHE.vehicle or getMyVehicle()
			if vehicle and vehicle.Parent then
				if vehicle:GetAttribute("IdleStartedTimestamp") ~= nil then
					pcall(vehicle.SetAttribute, vehicle, "IdleStartedTimestamp", nil)
				end
				if vehicle:GetAttribute("AFKTimestamp") ~= nil then
					pcall(vehicle.SetAttribute, vehicle, "AFKTimestamp", nil)
				end
			end

			if LocalPlayer:GetAttribute("IdleStartedTimestamp") ~= nil then
				pcall(LocalPlayer.SetAttribute, LocalPlayer, "IdleStartedTimestamp", nil)
			end
			if LocalPlayer:GetAttribute("IsAFK") ~= nil then
				pcall(LocalPlayer.SetAttribute, LocalPlayer, "IsAFK", false)
			end
		end
		task.wait(5)
	end
end)

-- ================= ลูปฟาร์มส่งของหลัก =================
task.spawn(function()
	handleStartPlayScreen()

	local startAttemptIndex = 0
	local lastStartInteractTime = 0

	while ScreenGui and ScreenGui.Parent and Env.AutoDeliverySession == CurrentSessionId do
		if not Env.AutoDelivery then
			task.wait(0.35)
			continue
		end

		local success, err = pcall(function()
			local char = LocalPlayer.Character
			if not char or not char:FindFirstChild("HumanoidRootPart") then
				task.wait(0.4)
				return
			end

			local vehicle = getMyVehicle()
			local trailer = getMyTrailer(vehicle)
			if not vehicle or not isTrailerAttached(vehicle) or not trailer then
				setupTruckAndTrailer()
				vehicle = getMyVehicle()
				trailer = getMyTrailer(vehicle)
			end
			refreshVehicleCache(vehicle, trailer)
			if vehicle and trailer then
				calibrateTrailerOffset(vehicle, trailer)
			end

			if vehicle then
				ensurePlayerSeated(vehicle)
			end

			ensureDeliveryJobStarted()

			local state = DeliveryJobTask.GetCurrentDeliveryState()

			if not state and JobsUtil.DoesPlayerHaveJob(LocalPlayer, JobsConstants.JobIds.Delivery) then
				local waitTransition = os.clock() + 1.0
				while Env.AutoDelivery and not state and os.clock() < waitTransition do
					task.wait(0.15)
					state = DeliveryJobTask.GetCurrentDeliveryState()
				end
			end

			if not state then
				RUNTIME.isDeliveringLatch = false
				local startPart = getDeliveryLocationPart(nil)
				if isValidPart(startPart) and vehicle then
					local needMove = not isVehicleOrTrailerNearPad(vehicle, trailer, startPart.Position, CONFIG.InZoneRadiusXZ)
					if needMove or (os.clock() - lastStartInteractTime) >= CONFIG.StallRetryTime then
						if not needMove then
							startAttemptIndex += 1
						else
							startAttemptIndex = 0
						end
						teleportTruckAndTrailer(startPart.CFrame, startPart.Position, startAttemptIndex)
						task.wait(0.22)
						lastStartInteractTime = os.clock()
					end

					DeliveryJobTask.InteractWithDeliveryLocation(startPart)
					local waitStart = os.clock() + 2.2
					while Env.AutoDelivery and os.clock() < waitStart do
						if DeliveryJobTask.GetCurrentDeliveryState() ~= nil then
							startAttemptIndex = 0
							break
						end
						dampSlidingIfNeeded()
						task.wait(0.2)
					end
				else
					task.wait(0.4)
				end
				return
			end

			startAttemptIndex = 0
			local carried, maxCap, remAtPickup = getDeliveryMetrics(state)

			if carried == 0 then
				RUNTIME.isDeliveringLatch = false
			end

			local isCargoReadyToDeliver = carried > 0 and (
				carried >= maxCap
				or (remAtPickup ~= nil and remAtPickup <= 0)
				or (state.PickupPosition == nil and state.DestinationPosition ~= nil)
			)

			if isCargoReadyToDeliver and state.DestinationPosition ~= nil then
				RUNTIME.isDeliveringLatch = true
			end

			-- ================= 1. โหมดไปจุดส่งของ =================
			if RUNTIME.isDeliveringLatch and state.DestinationPosition ~= nil then
				local destPos = state.DestinationPosition
				local dropoffPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
				local curVeh = getMyVehicle()
				local curTrailer = getMyTrailer(curVeh)
				local dropAttemptIndex = 0

				local trailerFar = curVeh and curTrailer and (curTrailer:GetPivot().Position - curVeh:GetPivot().Position).Magnitude > 50
				if not curVeh or not isVehicleOrTrailerNearPad(curVeh, curTrailer, destPos, CONFIG.InZoneRadiusXZ) or trailerFar then
					local targetCF = isValidPart(dropoffPart) and dropoffPart.CFrame or CFrame.new(destPos)
					local streamedDrop = teleportTruckAndTrailer(targetCF, destPos, dropAttemptIndex)
					dropoffPart = isValidPart(streamedDrop) and streamedDrop or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)
					task.wait(0.2)
				else
					dropoffPart = dropoffPart or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)
				end

				if isValidPart(dropoffPart) then
					DeliveryJobTask.InteractWithDeliveryLocation(dropoffPart)
				end

				local lastDropCarried = carried
				local lastProgressTime = os.clock()
				local lastInteractTime = os.clock()
				local dropTimeout = os.clock() + 36

				while Env.AutoDelivery and Env.AutoDeliverySession == CurrentSessionId and os.clock() < dropTimeout do
					dampSlidingIfNeeded()

					local current = DeliveryJobTask.GetCurrentDeliveryState()
					local curCarried = getDeliveryMetrics(current)

					if not current or curCarried == 0 then
						RUNTIME.isDeliveringLatch = false
						task.wait(0.25)
						break
					end

					if curCarried < lastDropCarried then
						lastDropCarried = curCarried
						lastProgressTime = os.clock()
						dropTimeout = os.clock() + 20
					end

					local curDestPos = current.DestinationPosition or destPos
					if not isValidPart(dropoffPart) and curDestPos then
						dropoffPart = getDeliveryLocationPart(curDestPos, CONFIG.ExactPadRadius)
							or getDeliveryLocationPart(curDestPos, CONFIG.FallbackPadRadius)
					end

					curVeh = getMyVehicle()
					curTrailer = getMyTrailer(curVeh)
					if isValidPart(dropoffPart) and curVeh then
						ensurePlayerSeated(curVeh)

						local isTrailerSeparated = curTrailer and (curTrailer:GetPivot().Position - curVeh:GetPivot().Position).Magnitude > 50
						local stalledTooLong = (os.clock() - lastProgressTime) >= CONFIG.StallRetryTime

						if not current.IsDropping and (not isVehicleOrTrailerNearPad(curVeh, curTrailer, dropoffPart.Position, CONFIG.InZoneRadiusXZ) or isTrailerSeparated) then
							teleportTruckAndTrailer(dropoffPart.CFrame, curDestPos, dropAttemptIndex)
							task.wait(0.2)
							lastProgressTime = os.clock()
							lastInteractTime = os.clock()
							DeliveryJobTask.InteractWithDeliveryLocation(dropoffPart)
						elseif stalledTooLong then
							lastProgressTime = os.clock()
							dropAttemptIndex += 1
							teleportTruckAndTrailer(dropoffPart.CFrame, curDestPos, dropAttemptIndex)
							task.wait(0.22)
							lastInteractTime = os.clock()
							DeliveryJobTask.InteractWithDeliveryLocation(dropoffPart)
						elseif not current.IsDropping and (os.clock() - lastInteractTime) >= 1.5 then
							lastInteractTime = os.clock()
							DeliveryJobTask.InteractWithDeliveryLocation(dropoffPart)
						end
					elseif curDestPos and curVeh then
						safeRequestStream(curDestPos, 1.4)
						if flatDistanceXZ(curVeh:GetPivot().Position, curDestPos) > 25 then
							teleportTruckAndTrailer(CFrame.new(curDestPos), curDestPos, dropAttemptIndex)
							task.wait(0.2)
						end
					end

					task.wait(current.IsDropping and 0.25 or 0.16)
				end

			-- ================= 2. โหมดไปจุดรับของ =================
			elseif state.PickupPosition ~= nil then
				local pickupPos = state.PickupPosition
				local pickupPart = getDeliveryLocationPart(pickupPos, CONFIG.ExactPadRadius)
				local curVeh = getMyVehicle()
				local curTrailer = getMyTrailer(curVeh)
				local pickupAttemptIndex = 0

				local trailerFar = curVeh and curTrailer and (curTrailer:GetPivot().Position - curVeh:GetPivot().Position).Magnitude > 50
				if not curVeh or not isVehicleOrTrailerNearPad(curVeh, curTrailer, pickupPos, CONFIG.InZoneRadiusXZ) or trailerFar then
					local targetCF = isValidPart(pickupPart) and pickupPart.CFrame or CFrame.new(pickupPos)
					local streamedPick = teleportTruckAndTrailer(targetCF, pickupPos, pickupAttemptIndex)
					pickupPart = isValidPart(streamedPick) and streamedPick or getDeliveryLocationPart(pickupPos, CONFIG.FallbackPadRadius)
					task.wait(0.2)
				else
					pickupPart = pickupPart or getDeliveryLocationPart(pickupPos, CONFIG.FallbackPadRadius)
				end

				if isValidPart(pickupPart) and not state.IsCollecting then
					DeliveryJobTask.InteractWithDeliveryLocation(pickupPart)
				end

				local lastCarried = carried
				local lastIncreaseTime = os.clock()
				local lastInteractTime = os.clock()
				local collectTimeout = os.clock() + 36
				local preStreamedDest = false

				while Env.AutoDelivery and Env.AutoDeliverySession == CurrentSessionId and os.clock() < collectTimeout do
					dampSlidingIfNeeded()

					local current = DeliveryJobTask.GetCurrentDeliveryState()
					if not current then break end

					local curCarried, curMaxCap, curRem = getDeliveryMetrics(current)

					if curCarried > lastCarried then
						lastCarried = curCarried
						lastIncreaseTime = os.clock()
						collectTimeout = os.clock() + 20
					end

					if not preStreamedDest and curCarried >= (curMaxCap - 1) and current.DestinationPosition then
						preStreamedDest = true
						local dPos = current.DestinationPosition
						task.spawn(function()
							safeRequestStream(dPos, 1.8)
						end)
					end

					local fullNow = (curCarried >= curMaxCap)
					local pickupDepleted = (curRem ~= nil and curRem <= 0 and curCarried > 0)
					local noPickupPos = (curCarried > 0 and current.PickupPosition == nil)

					if (fullNow or pickupDepleted or noPickupPos) and current.DestinationPosition ~= nil then
						RUNTIME.isDeliveringLatch = true
						task.wait(0.18)
						break
					end

					local curPickPos = current.PickupPosition or pickupPos
					if not isValidPart(pickupPart) and curPickPos then
						pickupPart = getDeliveryLocationPart(curPickPos, CONFIG.ExactPadRadius)
							or getDeliveryLocationPart(curPickPos, CONFIG.FallbackPadRadius)
					end

					curVeh = getMyVehicle()
					curTrailer = getMyTrailer(curVeh)
					if isValidPart(pickupPart) and curVeh then
						ensurePlayerSeated(curVeh)

						local isTrailerSeparated = curTrailer and (curTrailer:GetPivot().Position - curVeh:GetPivot().Position).Magnitude > 50
						local stalledTooLong = (os.clock() - lastIncreaseTime) >= CONFIG.StallRetryTime

						if not current.IsCollecting and (not isVehicleOrTrailerNearPad(curVeh, curTrailer, pickupPart.Position, CONFIG.InZoneRadiusXZ) or isTrailerSeparated) then
							teleportTruckAndTrailer(pickupPart.CFrame, curPickPos, pickupAttemptIndex)
							task.wait(0.2)
							lastIncreaseTime = os.clock()
							lastInteractTime = os.clock()
							DeliveryJobTask.InteractWithDeliveryLocation(pickupPart)
						elseif stalledTooLong then
							lastIncreaseTime = os.clock()
							pickupAttemptIndex += 1
							teleportTruckAndTrailer(pickupPart.CFrame, curPickPos, pickupAttemptIndex)
							task.wait(0.22)
							lastInteractTime = os.clock()
							DeliveryJobTask.InteractWithDeliveryLocation(pickupPart)
						elseif not current.IsCollecting and (os.clock() - lastInteractTime) >= 1.5 then
							lastInteractTime = os.clock()
							DeliveryJobTask.InteractWithDeliveryLocation(pickupPart)
						end
					elseif curPickPos and curVeh then
						safeRequestStream(curPickPos, 1.4)
						if flatDistanceXZ(curVeh:GetPivot().Position, curPickPos) > 25 then
							teleportTruckAndTrailer(CFrame.new(curPickPos), curPickPos, pickupAttemptIndex)
							task.wait(0.2)
						end
					end

					task.wait(current.IsCollecting and 0.25 or 0.16)
				end
			end
		end)

		if not success then
			local v = getMyVehicle()
			local t = getMyTrailer(v)
			setVehicleAnchored(v, t, false)
			warn("[AutoDelivery Error]:", err)
		end
		task.wait(0.15)
	end
end)
