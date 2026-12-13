local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local TeleportService = game:GetService("TeleportService")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer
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
Env.AutoDelivery = false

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
	FallbackPadRadius = 165,
	InZoneRadiusXZ = 18,
	StallRetryTime = 6.5,
	WatchdogTimeout = 40.0,
	AutoSpawnSetup = true,
	AntiAFK = true,
}

local RUNTIME = {
	isDeliveringLatch = false,
	hasEnforcedHighRisk = false,
	trailerRelativeCF = CFrame.new(-0.1818, -0.1875, 30.0364),
	hasCapturedTrailerOffset = false,
	lastProgressTime = os.clock(),
	lastObservedCarried = -1,
	triedStartParts = {},
}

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

	if trailer ~= CACHE.trailer or not (CACHE.trailerRoot and CACHE.trailerRoot.Parent) then
		CACHE.trailer = trailer
		if trailer and trailer.Parent then
			CACHE.trailerRoot = getRootPart(trailer)
		else
			CACHE.trailerRoot = nil
		end
	end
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
	if CACHE.lastStreamPos and (CACHE.lastStreamPos - pos).Magnitude < 35 and (now - CACHE.lastStreamTime) < 0.7 then
		return
	end
	CACHE.lastStreamPos = pos
	CACHE.lastStreamTime = now

	local done = false
	task.spawn(function()
		pcall(function()
			LocalPlayer:RequestStreamAroundAsync(pos, timeoutWait or 2.0)
		end)
		done = true
	end)
	local deadline = os.clock() + (timeoutWait or 1.8)
	while not done and os.clock() < deadline do
		task.wait(0.05)
	end
end

-- ================= ระบบป้องกันการเด้งไปด่าน AFK =================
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

-- ================= ระบบตรวจจับรถและพ่วงจากโครงสร้างจริง =================
local VehiclesFolder = Workspace:FindFirstChild("Vehicles")
local TowablesFolder = Workspace:FindFirstChild("Towables")

local function getMyVehicle()
	local v = nil
	pcall(function()
		v = VehicleUtil.GetPlayerSpawnedVehicle(LocalPlayer)
	end)
	if not v or not v.Parent then
		if not VehiclesFolder or not VehiclesFolder.Parent then
			VehiclesFolder = Workspace:FindFirstChild("Vehicles")
		end
		if VehiclesFolder then
			v = VehiclesFolder:FindFirstChild(LocalPlayer.Name)
		end
	end
	if not v or not v.Parent then
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local seat = hum and hum.SeatPart
		if seat then
			local cur = seat.Parent
			while cur and cur ~= Workspace do
				if cur:IsA("Model") and (cur:GetAttribute("VehicleId") or cur.Name == LocalPlayer.Name) then
					v = cur
					break
				end
				cur = cur.Parent
			end
		end
	end
	return v
end

local function getMyTrailerModel()
	local t = nil
	pcall(function()
		t = TowablesController.GetAttachedTrailer()
	end)
	if t and t.Parent and t:IsDescendantOf(Workspace) then
		return t
	end
	if not TowablesFolder or not TowablesFolder.Parent then
		TowablesFolder = Workspace:FindFirstChild("Towables")
	end
	if TowablesFolder then
		local owned = TowablesFolder:FindFirstChild(LocalPlayer.Name)
		if owned and owned:IsDescendantOf(Workspace) then
			return owned
		end
	end
	return nil
end

local function isTrailerAttached(vehicle)
	if not vehicle or not vehicle.Parent then return false end
	local trailer = getMyTrailerModel()
	if not trailer or not trailer.Parent then return false end

	local towingUtilCheck = false
	if DeliveryUtil.IsPlayerTowing then
		pcall(function()
			towingUtilCheck = DeliveryUtil.IsPlayerTowing(LocalPlayer) == true
		end)
	end

	local trlBody = trailer:FindFirstChild("Body")
	local trlHitch = trlBody and trlBody:FindFirstChild("TrailerHitch")
	local trlAtt = trlHitch and trlHitch:FindFirstChild("SemiHitchAttachment")
	local constraint = trlAtt and trlAtt:FindFirstChild("TrailerHitchConstraint")

	local constraintValid = constraint ~= nil
		and constraint:IsA("BallSocketConstraint")
		and constraint.Attachment0 ~= nil
		and constraint.Attachment1 ~= nil
		and trlHitch:GetAttribute("IsAttached") == true

	if towingUtilCheck or constraintValid then
		return true
	end

	local okChain, chain = pcall(CarTrailerUtil.GetTrailerChain, vehicle)
	if okChain and type(chain) == "table" and #chain > 0 then
		return true
	end

	return false
end

local function zeroModelVelocity(model)
	if not model or not model.Parent then return end
	for _, desc in ipairs(model:GetDescendants()) do
		if desc:IsA("BasePart") then
			desc.AssemblyLinearVelocity = Vector3.zero
			desc.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

local function setVehicleAnchored(vehicle, trailer, anchored)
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
	refreshVehicleCache(vehicle, trailer)
	setVehicleAnchored(vehicle, trailer, false)

	if CACHE.vehicleRoot and CACHE.vehicleRoot.Parent then
		CACHE.vehicleRoot.AssemblyLinearVelocity = Vector3.new(0, -0.25, 0)
		CACHE.vehicleRoot.AssemblyAngularVelocity = Vector3.zero
	end
	if CACHE.trailerRoot and CACHE.trailerRoot.Parent then
		CACHE.trailerRoot.AssemblyLinearVelocity = Vector3.new(0, -0.25, 0)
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

local function isVehicleBrokenOrUnderMap(vehicle)
	if not vehicle or not vehicle.Parent or not vehicle:IsDescendantOf(Workspace) then
		return true
	end
	local trailer = getMyTrailerModel()
	refreshVehicleCache(vehicle, trailer)
	local root = CACHE.vehicleRoot
	local seat = CACHE.vehicleSeat
	if not root or not root.Parent or not seat or not seat.Parent then
		return true
	end

	local minHeight = (Workspace.FallenPartsDestroyHeight or -500) + 40
	if root.Position.Y < minHeight then
		return true
	end
	if trailer and CACHE.trailerRoot and CACHE.trailerRoot.Parent and CACHE.trailerRoot.Position.Y < minHeight then
		return true
	end
	if root.CFrame.UpVector.Y < 0.25 then
		return true
	end

	return false
end

local function dampSlidingIfNeeded()
	local vehicle = CACHE.vehicle or getMyVehicle()
	if not vehicle or not vehicle.Parent then return end
	local trailer = CACHE.trailer or getMyTrailerModel()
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

	refreshVehicleCache(vehicle, getMyTrailerModel())
	local seat = CACHE.vehicleSeat
	if not seat or not seat.Parent then return false end

	if hum.SeatPart ~= seat then
		setVehicleAnchored(vehicle, CACHE.trailer, false)
		zeroModelVelocity(vehicle)
		pcall(function() seat:Sit(hum) end)
		task.wait(0.1)
		if hum.SeatPart ~= seat then
			char:PivotTo(seat.CFrame + Vector3.new(0, 2.5, 0))
			task.wait(0.1)
			pcall(function() seat:Sit(hum) end)
			task.wait(0.18)
		end
	end
	return hum.SeatPart == seat
end

local function buildExclusionList(char, vehicle, trailer)
	local exclusions = {}
	if char then exclusions[#exclusions + 1] = char end
	if vehicle then exclusions[#exclusions + 1] = vehicle end
	if trailer then exclusions[#exclusions + 1] = trailer end
	local taggedPads = getTaggedLocations()
	for i = 1, #taggedPads do
		exclusions[#exclusions + 1] = taggedPads[i]
	end
	return exclusions
end

local function castSolidGroundY(checkPos)
	local hit = Workspace:Raycast(checkPos + Vector3.new(0, 35, 0), Vector3.new(0, -120, 0), SharedRaycastParams)
	if not hit then
		hit = Workspace:Raycast(checkPos + Vector3.new(0, 90, 0), Vector3.new(0, -240, 0), SharedRaycastParams)
	end
	return hit and hit.Position.Y or nil
end

local function getSlopeAlignedGroundCFrame(targetCF, char, vehicle, trailer, flipYaw)
	local pos = targetCF.Position
	local _, yaw, _ = targetCF:ToEulerAnglesYXZ()
	if flipYaw then
		yaw = yaw + math.pi
	end

	SharedRaycastParams.FilterDescendantsInstances = buildExclusionList(char, vehicle, trailer)

	local flatRot = CFrame.Angles(0, yaw, 0)
	local lookVec = flatRot.LookVector
	local rightVec = flatRot.RightVector

	local centerY = castSolidGroundY(pos)
	local frontY = castSolidGroundY(pos + (lookVec * 6))
	local backY = castSolidGroundY(pos - (lookVec * 32))
	local leftY = castSolidGroundY(pos - (rightVec * 4))
	local rightY = castSolidGroundY(pos + (rightVec * 4))

	if not centerY or not backY then
		return nil
	end

	local validFront = frontY or centerY
	local validLeft = leftY or centerY
	local validRight = rightY or centerY

	local pitch = math.atan2(validFront - backY, 38)
	pitch = math.clamp(pitch, math.rad(-16), math.rad(16))

	local highestY = math.max(centerY, validFront, backY, validLeft, validRight)
	local baseHeight = highestY + 3.6

	return CFrame.new(pos.X, baseHeight, pos.Z) * CFrame.Angles(0, yaw, 0) * CFrame.Angles(pitch, 0, 0) * CFrame.new(0, 0, -4)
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
	local untriedPart = nil
	for i = 1, #locations do
		local part = locations[i]
		if isValidPart(part) then
			local canInteract = DeliveryUtil.CanPlayerInteractWithDeliveryLocation(LocalPlayer, part)
			local isLast = DeliveryUtil.IsLastDeliveryLocation(LocalPlayer, part)
			local towableOk = part:GetAttribute(DeliveryConstants.LocationAttributes.TowableAllowed) == true
				or part:GetAttribute(DeliveryConstants.LocationAttributes.TowableExclusive) == true

			if DeliveryUtil.IsLocationAllowedForTrailer then
				local okAllow, resAllow = pcall(DeliveryUtil.IsLocationAllowedForTrailer, part)
				if okAllow and resAllow ~= nil then
					towableOk = resAllow == true
				end
			end

			if canInteract and not isLast and towableOk then
				if not RUNTIME.triedStartParts[part] then
					return part
				end
				untriedPart = untriedPart or part
			end
			if towableOk and not isLast then
				fallbackPart = fallbackPart or part
			end
		end
	end

	if untriedPart then
		table.clear(RUNTIME.triedStartParts)
		return untriedPart
	end

	return fallbackPart or locations[1]
end

local function pivotTruckAndTrailerAligned(vehicle, trailer, cabCF)
	if not vehicle or not vehicle.Parent then return end
	refreshVehicleCache(vehicle, trailer)

	setVehicleAnchored(vehicle, trailer, true)
	zeroModelVelocity(vehicle)
	if trailer and trailer.Parent then
		zeroModelVelocity(trailer)
	end

	vehicle:PivotTo(cabCF)

	if trailer and trailer.Parent then
		local desiredTrailerCF = cabCF * RUNTIME.trailerRelativeCF
		SharedRaycastParams.FilterDescendantsInstances = buildExclusionList(LocalPlayer.Character, vehicle, trailer)
		local trailerGroundY = castSolidGroundY(desiredTrailerCF.Position)
		if trailerGroundY then
			local minSafeY = trailerGroundY + 3.4
			if desiredTrailerCF.Position.Y < minSafeY then
				desiredTrailerCF = desiredTrailerCF + Vector3.new(0, minSafeY - desiredTrailerCF.Position.Y, 0)
			end
		end
		trailer:PivotTo(desiredTrailerCF)
		zeroModelVelocity(trailer)
	end

	zeroModelVelocity(vehicle)
	task.wait(0.08)
	wakeVehiclePhysics(vehicle, trailer)
end

local function teleportTruckAndTrailer(targetCFrame, waitForStreamPos, flipYaw)
	local vehicle = getMyVehicle()
	local trailer = getMyTrailerModel()
	local char = LocalPlayer.Character
	local destPos = waitForStreamPos or targetCFrame.Position

	refreshVehicleCache(vehicle, trailer)

	if vehicle then
		ensurePlayerSeated(vehicle)
	end

	local readyPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
	if isValidPart(readyPart) and vehicle then
		local cleanCabCF = getSlopeAlignedGroundCFrame(readyPart.CFrame, char, vehicle, trailer, flipYaw)
		if cleanCabCF then
			pivotTruckAndTrailerAligned(vehicle, trailer, cleanCabCF)
			return readyPart
		end
	end

	safeRequestStream(destPos, 2.0)

	local waitDeadline = os.clock() + 2.0
	local streamedPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
	while not isValidPart(streamedPart) and os.clock() < waitDeadline do
		task.wait(0.1)
		streamedPart = getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
	end

	streamedPart = streamedPart or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)

	if vehicle and vehicle.Parent then
		local hoverCF = CFrame.new(destPos + Vector3.new(0, 26, 0))
		setVehicleAnchored(vehicle, trailer, true)
		zeroModelVelocity(vehicle)
		vehicle:PivotTo(hoverCF)
		if trailer and trailer.Parent then
			zeroModelVelocity(trailer)
			trailer:PivotTo(hoverCF * RUNTIME.trailerRelativeCF)
		end

		local groundDeadline = os.clock() + 2.8
		local finalTargetCF = isValidPart(streamedPart) and streamedPart.CFrame or CFrame.new(destPos)
		local cleanCabCF = nil

		while os.clock() < groundDeadline do
			streamedPart = streamedPart
				or getDeliveryLocationPart(destPos, CONFIG.ExactPadRadius)
				or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)
			finalTargetCF = isValidPart(streamedPart) and streamedPart.CFrame or CFrame.new(destPos)
			cleanCabCF = getSlopeAlignedGroundCFrame(finalTargetCF, char, vehicle, trailer, flipYaw)
			if cleanCabCF then
				break
			end
			safeRequestStream(destPos, 0.8)
			task.wait(0.12)
		end

		if not cleanCabCF then
			cleanCabCF = CFrame.new(finalTargetCF.Position + Vector3.new(0, 9, 0))
		end

		pivotTruckAndTrailerAligned(vehicle, trailer, cleanCabCF)
		return streamedPart
	elseif char then
		char:PivotTo(CFrame.new(destPos + Vector3.new(0, 8, 0)))
	end
	return nil
end

local function captureTrailerRelativeOffset(vehicle, trailer)
	if not vehicle or not vehicle.Parent or not trailer or not trailer.Parent then
		return
	end
	pcall(function()
		local rel = vehicle:GetPivot():ToObjectSpace(trailer:GetPivot())
		if rel.Position.Magnitude >= 20 and rel.Position.Magnitude <= 42 then
			RUNTIME.trailerRelativeCF = rel
			RUNTIME.hasCapturedTrailerOffset = true
		end
	end)
end

local function tryManualCoupleExistingTrailer(vehicle, trailer)
	if not vehicle or not trailer then return false end
	local vehBody = vehicle:FindFirstChild("Body")
	local vehHitch = vehBody and vehBody:FindFirstChild("TrailerHitch")
	local trlBody = trailer:FindFirstChild("Body")
	local trlHitch = trlBody and trlBody:FindFirstChild("TrailerHitch")
	if not vehHitch or not trlHitch then return false end

	setVehicleAnchored(vehicle, trailer, true)
	zeroModelVelocity(vehicle)
	zeroModelVelocity(trailer)
	trailer:PivotTo(vehicle:GetPivot() * RUNTIME.trailerRelativeCF)
	task.wait(0.05)

	pcall(function()
		CarTrailerUtil.Attach(vehHitch, trlHitch)
	end)
	setVehicleAnchored(vehicle, trailer, false)
	task.wait(0.25)
	return isTrailerAttached(vehicle)
end

local function setupTruckAndTrailer(forceRespawn)
	if not CONFIG.AutoSpawnSetup and not forceRespawn then return end
	local vehicle = getMyVehicle()

	if forceRespawn or not vehicle or not vehicle.Parent or vehicle:GetAttribute("VehicleId") ~= CONFIG.TruckId or isVehicleBrokenOrUnderMap(vehicle) then
		pcall(function()
			TowablesController.RequestDeleteAllTowables()
		end)
		task.wait(0.2)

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
		until (vehicle and vehicle:FindFirstChild("Weight") and not isVehicleBrokenOrUnderMap(vehicle)) or os.clock() > timeout
		task.wait(0.5)
		CACHE.vehicle = nil
		CACHE.trailer = nil
		RUNTIME.hasCapturedTrailerOffset = false
		refreshVehicleCache(vehicle, getMyTrailerModel())
	end

	if vehicle then
		ensurePlayerSeated(vehicle)
	end

	if vehicle and not isTrailerAttached(vehicle) then
		local existingTrailer = getMyTrailerModel()
		if existingTrailer and not tryManualCoupleExistingTrailer(vehicle, existingTrailer) then
			pcall(function()
				TowablesController.RequestDeleteAllTowables()
			end)
			pcall(function()
				if RemotesFolder:FindFirstChild("DetachTowable") then
					RemotesFolder.DetachTowable:InvokeServer()
				end
			end)
			task.wait(0.4)
		end

		for attempt = 1, 3 do
			if isTrailerAttached(vehicle) then break end

			-- ยกหัวลากลอยขึ้นชั่วคราวในที่โล่งเพื่อให้พ่วงยาว 53.8 studs เสกและต่อเข้าข้อต่อได้โดยไม่ติดกำแพง
			local origCF = vehicle:GetPivot()
			local clearAirCF = CFrame.new(origCF.Position + Vector3.new(0, 45, 0)) * CFrame.Angles(0, select(2, origCF:ToEulerAnglesYXZ()), 0)
			setVehicleAnchored(vehicle, nil, true)
			zeroModelVelocity(vehicle)
			vehicle:PivotTo(clearAirCF)
			task.wait(0.15)
			setVehicleAnchored(vehicle, nil, false)

			pcall(function()
				TowablesController.AttemptToSpawnTowable(CONFIG.TrailerId)
			end)

			local timeout = os.clock() + 6.5
			repeat
				task.wait(0.15)
			until isTrailerAttached(vehicle) or os.clock() > timeout

			local spawnedTrl = getMyTrailerModel()
			if not isTrailerAttached(vehicle) and spawnedTrl then
				tryManualCoupleExistingTrailer(vehicle, spawnedTrl)
			end

			if isTrailerAttached(vehicle) then
				task.wait(0.3)
				spawnedTrl = getMyTrailerModel()
				captureTrailerRelativeOffset(vehicle, spawnedTrl)
				local groundCF = getSlopeAlignedGroundCFrame(origCF, LocalPlayer.Character, vehicle, spawnedTrl, false) or origCF
				pivotTruckAndTrailerAligned(vehicle, spawnedTrl, groundCF)
				break
			else
				local groundCF = getSlopeAlignedGroundCFrame(origCF, LocalPlayer.Character, vehicle, nil, false) or origCF
				pivotTruckAndTrailerAligned(vehicle, nil, groundCF)
				pcall(function()
					TowablesController.RequestDeleteAllTowables()
				end)
				task.wait(0.5)
			end
		end
	end

	local trailer = getMyTrailerModel()
	CACHE.trailer = nil
	refreshVehicleCache(vehicle, trailer)
	if vehicle and trailer and isTrailerAttached(vehicle) then
		captureTrailerRelativeOffset(vehicle, trailer)
	end
end

local function getDeliveryMetrics(state)
	local carried = (state and state.ItemsCarried)
		or (DeliveryUtil.GetItemsCarried and DeliveryUtil.GetItemsCarried(LocalPlayer))
		or LocalPlayer:GetAttribute("ItemsCarried")
		or 0

	local maxCap = (DeliveryUtil.GetMaxCarryCapacity and DeliveryUtil.GetMaxCarryCapacity(LocalPlayer))
		or (state and state.MaxCapacity)
		or (DeliveryUtil.GetMaxCapacity and DeliveryUtil.GetMaxCapacity(LocalPlayer))
		or LocalPlayer:GetAttribute("MaxCapacity")
		or 8

	local remAtPickup = (state and state.PackagesRemainingAtPickup)
		or (DeliveryUtil.GetPackagesRemainingAtPickup and DeliveryUtil.GetPackagesRemainingAtPickup(LocalPlayer))
		or LocalPlayer:GetAttribute("PackagesRemainingAtPickup")

	return tonumber(carried) or 0, tonumber(maxCap) or 8, remAtPickup ~= nil and tonumber(remAtPickup) or nil
end

local function triggerPadInteract(padPart)
	if not isValidPart(padPart) then return end
	pcall(function()
		if DeliveryJobTask.LeaveDeliveryLocation then
			DeliveryJobTask.LeaveDeliveryLocation(padPart)
		end
	end)
	task.wait(0.05)
	pcall(function()
		DeliveryJobTask.InteractWithDeliveryLocation(padPart)
	end)
end

local function resetJobSessionClean()
	pcall(function()
		if DeliveryJobTask.LeaveDeliveryLocation then
			DeliveryJobTask.LeaveDeliveryLocation()
		end
	end)
	pcall(function()
		JobsController.RequestEndJobSession("jobPad")
	end)
	RUNTIME.hasEnforcedHighRisk = false
	RUNTIME.isDeliveringLatch = false
	table.clear(RUNTIME.triedStartParts)
	task.wait(0.9)
end

local function ensureDeliveryJobStarted()
	local state = DeliveryJobTask.GetCurrentDeliveryState()
	local carried = getDeliveryMetrics(state)

	local needInitialHighRisk = (not RUNTIME.hasEnforcedHighRisk and JobsUtil.DoesPlayerHaveJob(LocalPlayer, JobsConstants.JobIds.Delivery) and carried == 0)

	if needInitialHighRisk then
		resetJobSessionClean()
	end

	if not JobsUtil.DoesPlayerHaveJob(LocalPlayer, JobsConstants.JobIds.Delivery) then
		pcall(function()
			Remotes.fireServer(
				JobsConstants.Remotes.RequestStartJobSession,
				JobsConstants.JobIds.Delivery,
				"jobPad",
				CONFIG.DeliveryMode
			)
		end)
		RUNTIME.hasEnforcedHighRisk = true
		RUNTIME.isDeliveringLatch = false
		task.wait(0.9)
	else
		RUNTIME.hasEnforcedHighRisk = true
	end

	if carried == 0 and DeliveryConstants.RemoteEvents and DeliveryConstants.RemoteEvents.SetDeliveryMode then
		pcall(function()
			Remotes.fireServer(DeliveryConstants.RemoteEvents.SetDeliveryMode, CONFIG.DeliveryMode)
		end)
	end
end

-- ================= UI ควบคุม =================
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
	RUNTIME.lastProgressTime = os.clock()
	if not val then
		local v = getMyVehicle()
		local t = getMyTrailerModel()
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
		setupTruckAndTrailer(true)
		if btn and btn.Parent then btn.Text = "เสกใหม่" end
	end)
end)

addButton("รีเซ็ตอาชีพใหม่", "รีเซ็ต", function(btn)
	btn.Text = "รอสักครู่"
	task.spawn(function()
		resetJobSessionClean()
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
	while ScreenGui and ScreenGui.Parent and Env.AutoDeliverySession == CurrentSessionId do
		if not Env.AutoDelivery then
			task.wait(0.35)
			continue
		end

		local success, err = pcall(function()
			local vehicle = getMyVehicle()
			if isVehicleBrokenOrUnderMap(vehicle) then
				setupTruckAndTrailer(true)
				vehicle = getMyVehicle()
			elseif not isTrailerAttached(vehicle) then
				setupTruckAndTrailer(false)
				vehicle = getMyVehicle()
			end

			refreshVehicleCache(vehicle, getMyTrailerModel())

			if vehicle then
				ensurePlayerSeated(vehicle)
			end

			ensureDeliveryJobStarted()

			local state = DeliveryJobTask.GetCurrentDeliveryState()
			local carried, maxCap, remAtPickup = getDeliveryMetrics(state)

			if carried ~= RUNTIME.lastObservedCarried then
				RUNTIME.lastObservedCarried = carried
				RUNTIME.lastProgressTime = os.clock()
			end

			-- ระบบ Watchdog: หากยืนนิ่งหรือค้างเกิน 40 วินาทีโดยไม่ได้ของเพิ่ม/ไม่ได้ส่ง ให้รีเซ็ตอาชีพและเสกรถ+พ่วงใหม่ทันที
			if (os.clock() - RUNTIME.lastProgressTime) >= CONFIG.WatchdogTimeout then
				RUNTIME.lastProgressTime = os.clock()
				resetJobSessionClean()
				setupTruckAndTrailer(true)
				ensureDeliveryJobStarted()
				return
			end

			if not state and JobsUtil.DoesPlayerHaveJob(LocalPlayer, JobsConstants.JobIds.Delivery) then
				local waitTransition = os.clock() + 1.2
				while Env.AutoDelivery and not state and os.clock() < waitTransition do
					task.wait(0.15)
					state = DeliveryJobTask.GetCurrentDeliveryState()
				end
			end

			if not state then
				RUNTIME.isDeliveringLatch = false
				if CONFIG.AutoSpawnSetup and vehicle and not isTrailerAttached(vehicle) then
					setupTruckAndTrailer(false)
					vehicle = getMyVehicle()
				end

				local startPart = getDeliveryLocationPart(nil)
				if isValidPart(startPart) and vehicle and ensurePlayerSeated(vehicle) then
					RUNTIME.triedStartParts[startPart] = true
					teleportTruckAndTrailer(startPart.CFrame, startPart.Position, false)
					task.wait(0.25)
					triggerPadInteract(startPart)

					local waitStart = os.clock() + 2.5
					while Env.AutoDelivery and os.clock() < waitStart do
						if DeliveryJobTask.GetCurrentDeliveryState() ~= nil then
							RUNTIME.lastProgressTime = os.clock()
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

			carried, maxCap, remAtPickup = getDeliveryMetrics(state)

			if isTrailerAttached(vehicle) and maxCap < 8 and carried >= 4 and carried < 8 then
				task.wait(0.5)
				state = DeliveryJobTask.GetCurrentDeliveryState() or state
				carried, maxCap, remAtPickup = getDeliveryMetrics(state)
			end

			if carried == 0 then
				RUNTIME.isDeliveringLatch = false
			end

			local effectiveMaxCap = (CONFIG.AutoSpawnSetup and isTrailerAttached(vehicle)) and math.max(maxCap, 8) or maxCap
			local isCargoReadyToDeliver = carried > 0 and (
				carried >= effectiveMaxCap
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

				if not curVeh or flatDistanceXZ(curVeh:GetPivot().Position, destPos) > CONFIG.InZoneRadiusXZ then
					local targetCF = isValidPart(dropoffPart) and dropoffPart.CFrame or CFrame.new(destPos)
					local streamedDrop = teleportTruckAndTrailer(targetCF, destPos, false)
					dropoffPart = isValidPart(streamedDrop) and streamedDrop or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)
					task.wait(0.2)
				else
					dropoffPart = dropoffPart or getDeliveryLocationPart(destPos, CONFIG.FallbackPadRadius)
				end

				if isValidPart(dropoffPart) and curVeh and ensurePlayerSeated(curVeh) then
					triggerPadInteract(dropoffPart)
				end

				local lastDropCarried = carried
				local lastProgressTime = os.clock()
				local lastInteractTime = os.clock()
				local dropTimeout = os.clock() + 30
				local flipDropYaw = false

				while Env.AutoDelivery and Env.AutoDeliverySession == CurrentSessionId and os.clock() < dropTimeout do
					dampSlidingIfNeeded()

					local current = DeliveryJobTask.GetCurrentDeliveryState()
					local curCarried = getDeliveryMetrics(current)

					if not current or curCarried == 0 then
						RUNTIME.isDeliveringLatch = false
						RUNTIME.lastProgressTime = os.clock()
						task.wait(0.25)
						break
					end

					if curCarried < lastDropCarried then
						lastDropCarried = curCarried
						lastProgressTime = os.clock()
						RUNTIME.lastProgressTime = os.clock()
						dropTimeout = os.clock() + 18
					end

					if current.IsDropping then
						lastProgressTime = os.clock()
						RUNTIME.lastProgressTime = os.clock()
					end

					local curDestPos = current.DestinationPosition or destPos
					if not isValidPart(dropoffPart) and curDestPos then
						dropoffPart = getDeliveryLocationPart(curDestPos, CONFIG.ExactPadRadius)
							or getDeliveryLocationPart(curDestPos, CONFIG.FallbackPadRadius)
					end

					curVeh = getMyVehicle()
					if isVehicleBrokenOrUnderMap(curVeh) then
						setupTruckAndTrailer(true)
						break
					end

					if isValidPart(dropoffPart) and curVeh then
						ensurePlayerSeated(curVeh)

						if not current.IsDropping then
							if flatDistanceXZ(curVeh:GetPivot().Position, dropoffPart.Position) > CONFIG.InZoneRadiusXZ then
								teleportTruckAndTrailer(dropoffPart.CFrame, curDestPos, flipDropYaw)
								task.wait(0.2)
								lastProgressTime = os.clock()
								lastInteractTime = os.clock()
								triggerPadInteract(dropoffPart)
							elseif (os.clock() - lastProgressTime) >= CONFIG.StallRetryTime then
								lastProgressTime = os.clock()
								flipDropYaw = not flipDropYaw
								teleportTruckAndTrailer(dropoffPart.CFrame, curDestPos, flipDropYaw)
								task.wait(0.22)
								lastInteractTime = os.clock()
								triggerPadInteract(dropoffPart)
							elseif (os.clock() - lastInteractTime) >= 1.5 then
								lastInteractTime = os.clock()
								triggerPadInteract(dropoffPart)
							end
						end
					elseif curDestPos and curVeh and not current.IsDropping then
						safeRequestStream(curDestPos, 1.4)
						if flatDistanceXZ(curVeh:GetPivot().Position, curDestPos) > 25 then
							teleportTruckAndTrailer(CFrame.new(curDestPos), curDestPos, flipDropYaw)
							task.wait(0.2)
						end
					end

					task.wait(current.IsDropping and 0.28 or 0.16)
				end

			-- ================= 2. โหมดไปจุดรับของ =================
			elseif state.PickupPosition ~= nil then
				if CONFIG.AutoSpawnSetup and vehicle and not isTrailerAttached(vehicle) and carried == 0 then
					setupTruckAndTrailer(false)
				end

				local pickupPos = state.PickupPosition
				local pickupPart = getDeliveryLocationPart(pickupPos, CONFIG.ExactPadRadius)
				local curVeh = getMyVehicle()

				if not curVeh or flatDistanceXZ(curVeh:GetPivot().Position, pickupPos) > CONFIG.InZoneRadiusXZ then
					local targetCF = isValidPart(pickupPart) and pickupPart.CFrame or CFrame.new(pickupPos)
					local streamedPick = teleportTruckAndTrailer(targetCF, pickupPos, false)
					pickupPart = isValidPart(streamedPick) and streamedPick or getDeliveryLocationPart(pickupPos, CONFIG.FallbackPadRadius)
					task.wait(0.2)
				else
					pickupPart = pickupPart or getDeliveryLocationPart(pickupPos, CONFIG.FallbackPadRadius)
				end

				if isValidPart(pickupPart) and not state.IsCollecting and curVeh and ensurePlayerSeated(curVeh) then
					triggerPadInteract(pickupPart)
				end

				local lastCarried = carried
				local lastIncreaseTime = os.clock()
				local lastInteractTime = os.clock()
				local collectTimeout = os.clock() + 34
				local preStreamedDest = false
				local flipPickupYaw = false

				while Env.AutoDelivery and Env.AutoDeliverySession == CurrentSessionId and os.clock() < collectTimeout do
					dampSlidingIfNeeded()

					local current = DeliveryJobTask.GetCurrentDeliveryState()
					if not current then break end

					local curCarried, curMaxCap, curRem = getDeliveryMetrics(current)

					if curCarried > lastCarried then
						lastCarried = curCarried
						lastIncreaseTime = os.clock()
						RUNTIME.lastProgressTime = os.clock()
						collectTimeout = os.clock() + 20
					end

					if current.IsCollecting then
						lastIncreaseTime = os.clock()
						RUNTIME.lastProgressTime = os.clock()
					end

					curVeh = getMyVehicle()
					if CONFIG.AutoSpawnSetup and curVeh and not isTrailerAttached(curVeh) and curCarried < 8 then
						setupTruckAndTrailer(false)
					end

					if not preStreamedDest and curCarried >= (curMaxCap - 1) and current.DestinationPosition then
						preStreamedDest = true
						local dPos = current.DestinationPosition
						task.spawn(function()
							safeRequestStream(dPos, 1.8)
						end)
					end

					local effectiveMax = (CONFIG.AutoSpawnSetup and isTrailerAttached(curVeh)) and math.max(curMaxCap, 8) or curMaxCap
					local fullNow = (curCarried >= effectiveMax)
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

					if isVehicleBrokenOrUnderMap(curVeh) then
						setupTruckAndTrailer(true)
						break
					end

					if isValidPart(pickupPart) and curVeh then
						ensurePlayerSeated(curVeh)

						if not current.IsCollecting then
							if flatDistanceXZ(curVeh:GetPivot().Position, pickupPart.Position) > CONFIG.InZoneRadiusXZ then
								teleportTruckAndTrailer(pickupPart.CFrame, curPickPos, flipPickupYaw)
								task.wait(0.2)
								lastIncreaseTime = os.clock()
								lastInteractTime = os.clock()
								triggerPadInteract(pickupPart)
							elseif (os.clock() - lastIncreaseTime) >= CONFIG.StallRetryTime then
								lastIncreaseTime = os.clock()
								flipPickupYaw = not flipPickupYaw
								teleportTruckAndTrailer(pickupPart.CFrame, curPickPos, flipPickupYaw)
								task.wait(0.22)
								lastInteractTime = os.clock()
								triggerPadInteract(pickupPart)
							elseif (os.clock() - lastInteractTime) >= 1.5 then
								lastInteractTime = os.clock()
								triggerPadInteract(pickupPart)
							end
						end
					elseif curPickPos and curVeh and not current.IsCollecting then
						safeRequestStream(curPickPos, 1.4)
						if flatDistanceXZ(curVeh:GetPivot().Position, curPickPos) > 25 then
							teleportTruckAndTrailer(CFrame.new(curPickPos), curPickPos, flipPickupYaw)
							task.wait(0.2)
						end
					end

					task.wait(current.IsCollecting and 0.28 or 0.16)
				end

			-- ================= 3. กรณี state ค้างไม่มีทั้งจุดรับและจุดส่ง =================
			else
				task.wait(1.0)
				local checkAgain = DeliveryJobTask.GetCurrentDeliveryState()
				if checkAgain and checkAgain.PickupPosition == nil and checkAgain.DestinationPosition == nil then
					resetJobSessionClean()
				end
			end
		end)

		if not success then
			local v = getMyVehicle()
			local t = getMyTrailerModel()
			setVehicleAnchored(v, t, false)
			warn("[AutoDelivery Error]:", err)
		end
		task.wait(0.15)
	end
end)
