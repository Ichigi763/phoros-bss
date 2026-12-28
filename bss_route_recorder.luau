-- ============================================================================
-- Phoros / BSS Route Recorder & Observer (Open-Source, No Obfuscation)
-- Works standalone OR alongside Atlas / Phoros for any player!
--
-- Features:
--   * Auto-saves every 5s & on important events (CANNON/PORTAL/MASK/STOP)
--     to Phoros/crowd_recorder_archive.json — long sessions are NEVER lost!
--   * Session counter & saved history list: #1, #2, ... with COPY button
--     and safe 2-step DELETE (DEL -> SURE? for 3s, prevents accidental loss!).
--   * COPY ALL button to export all saved sessions as one JSON bundle.
--   * Collapsible draggable UI -> tiny 52x52 floating pill (pulses red on REC).
--   * One-time indexed semantic tagging (NO per-frame GetDescendants!):
--     FlowerZones (fields), Toys (Cannons/Portals/Dispensers/Boosters),
--     Shops, Gifts/Presents, Masks (equip/unequip/change + shop approach).
--   * Passive Observer + optional fast other-player shortcut detection.
-- ============================================================================

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")

local lp = Players.LocalPlayer
local OUT_DIR = "Phoros"
local ARCHIVE_FILE = OUT_DIR .. "/crowd_recorder_archive.json"
local AUTOSAVE_FILE = OUT_DIR .. "/crowd_recorder_autosave.json"
local MAX_EVENTS = 4000
local SAMPLE_INTERVAL = 0.09 -- ~11 Hz
local AUTOSAVE_INTERVAL = 5.0

if _G.__phorosCrowdRecCleanup then
	pcall(_G.__phorosCrowdRecCleanup)
end

-- ============================================================================
-- Helpers
-- ============================================================================
local function r2(n)
	if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
		return 0
	end
	return math.floor(n * 100 + 0.5) / 100
end

local function v3t(v)
	return { r2(v.X), r2(v.Y), r2(v.Z) }
end

local function getChar()
	local ch = lp and lp.Character
	if not ch then return nil, nil, nil end
	return ch, ch:FindFirstChildOfClass("Humanoid"), ch:FindFirstChild("HumanoidRootPart")
end

local function getEquippedChute(ch)
	if not ch then return "None" end
	if ch:FindFirstChild("Glider") then return "Glider" end
	if ch:FindFirstChild("Parachute") then return "Parachute" end
	return "None"
end

local MASK_KEYWORDS = {
	"Demon Mask", "Diamond Mask", "Gummy Mask", "Honey Mask",
	"Bubble Mask", "Fire Mask", "Beekeeper's Mask", "Helmet", "Mask",
}
local function getEquippedMask(ch)
	if not ch then return nil end
	for _, child in ipairs(ch:GetChildren()) do
		if child:IsA("Accessory") or child:IsA("Model") or child:IsA("Tool") then
			for _, kw in ipairs(MASK_KEYWORDS) do
				if string.find(child.Name, kw, 1, true) then
					return child.Name
				end
			end
		end
	end
	return nil
end

local function ensureDir()
	pcall(function()
		if typeof(isfolder) == "function" and typeof(makefolder) == "function" and not isfolder(OUT_DIR) then
			makefolder(OUT_DIR)
		end
	end)
end

local function copyClipboard(txt)
	return pcall(function()
		if typeof(setclipboard) == "function" then
			setclipboard(txt)
		else
			error("no_setclipboard")
		end
	end)
end

local function writeFileSafe(path, txt)
	ensureDir()
	return pcall(function()
		if typeof(writefile) == "function" then
			writefile(path, txt)
		else
			error("no_writefile")
		end
	end)
end

local function readFileSafe(path)
	local ok, res = pcall(function()
		if typeof(isfile) == "function" and typeof(readfile) == "function" and isfile(path) then
			return readfile(path)
		end
		return nil
	end)
	return ok and res or nil
end

-- ============================================================================
-- Local Persistent Archive (survives rejoins & crashes!)
-- ============================================================================
local archive = { nextId = 1, sessions = {} }

local function loadArchive()
	local raw = readFileSafe(ARCHIVE_FILE)
	if not raw or raw == "" then return end
	local ok, dec = pcall(function() return HttpService:JSONDecode(raw) end)
	if ok and type(dec) == "table" and type(dec.sessions) == "table" then
		archive.nextId = tonumber(dec.nextId) or (#dec.sessions + 1)
		archive.sessions = dec.sessions
	end
end

local function saveArchive()
	local ok, js = pcall(function() return HttpService:JSONEncode(archive) end)
	if ok and js then
		writeFileSafe(ARCHIVE_FILE, js)
		return true
	end
	return false
end

loadArchive()

-- ============================================================================
-- One-Time Spatial Index (fields, toys, shops, gifts, mask shops)
-- ============================================================================
local zoneIndex = { fields = {}, pois = {} }

local function addPoi(kind, name, pos, radius)
	zoneIndex.pois[#zoneIndex.pois + 1] = { k = kind, n = name, pos = pos, rSq = radius * radius }
end

local function buildZoneIndex()
	zoneIndex.fields = {}
	zoneIndex.pois = {}

	local fz = workspace:FindFirstChild("FlowerZones")
	if fz then
		for _, f in ipairs(fz:GetChildren()) do
			if f:IsA("BasePart") then
				zoneIndex.fields[#zoneIndex.fields + 1] = {
					name = f.Name,
					pos = f.Position,
					half = f.Size * 0.5 + Vector3.new(2, 14, 2),
				}
			end
		end
	end

	local toys = workspace:FindFirstChild("Toys")
	if toys then
		for _, t in ipairs(toys:GetChildren()) do
			local plat = t:FindFirstChild("Platform")
			local pos = nil
			if plat and plat:IsA("BasePart") then
				pos = plat.Position
			else
				local okP, cf = pcall(function()
					return t:IsA("Model") and t:GetPivot() or (t:IsA("BasePart") and t.CFrame or nil)
				end)
				if okP and cf then pos = cf.Position end
			end
			if pos then
				local lnm = string.lower(t.Name)
				local kind = (string.find(lnm, "gift", 1, true) or string.find(lnm, "present", 1, true) or string.find(lnm, "box", 1, true)) and "gift" or "toy"
				addPoi(kind, t.Name, pos, 16)
			end
		end
	end

	local shops = workspace:FindFirstChild("Shops")
	if shops then
		for _, sh in ipairs(shops:GetChildren()) do
			local okP, cf = pcall(function()
				return sh:IsA("Model") and sh:GetPivot() or (sh:IsA("BasePart") and sh.CFrame or nil)
			end)
			if okP and cf then
				local lnm = string.lower(sh.Name)
				local kind = (string.find(lnm, "mask", 1, true) or string.find(lnm, "demon", 1, true)
					or string.find(lnm, "diamond", 1, true) or string.find(lnm, "gummy", 1, true)) and "mask" or "shop"
				addPoi(kind, sh.Name, cf.Position, 20)
			end
		end
	end

	for _, nm in ipairs({ "BearShop1", "RoboBearBooth", "Wind Shrine Model", "Badge Guild" }) do
		local obj = workspace:FindFirstChild(nm)
		if obj then
			local okP, cf = pcall(function()
				return obj:IsA("Model") and obj:GetPivot() or (obj:IsA("BasePart") and obj.CFrame or nil)
			end)
			if okP and cf then addPoi("shop", nm, cf.Position, 20) end
		end
	end
end

local function detectZone(pos)
	local bestPoi, bestDSq = nil, math.huge
	for i = 1, #zoneIndex.pois do
		local poi = zoneIndex.pois[i]
		local dx, dy, dz = pos.X - poi.pos.X, pos.Y - poi.pos.Y, pos.Z - poi.pos.Z
		local dSq = dx * dx + dy * dy + dz * dz
		if dSq <= poi.rSq and dSq < bestDSq then
			bestDSq = dSq; bestPoi = poi
		end
	end
	if bestPoi then return { k = bestPoi.k, n = bestPoi.n } end
	for i = 1, #zoneIndex.fields do
		local f = zoneIndex.fields[i]
		if math.abs(pos.X - f.pos.X) <= f.half.X
			and math.abs(pos.Y - f.pos.Y) <= f.half.Y
			and math.abs(pos.Z - f.pos.Z) <= f.half.Z then
			return { k = "field", n = f.name }
		end
	end
	return nil
end

local function isCannonName(name)
	if not name then return false end
	local l = string.lower(name)
	return string.find(l, "cannon", 1, true) ~= nil or string.find(l, "slingshot", 1, true) ~= nil
end

local function isPortalName(name)
	if not name then return false end
	return string.find(string.lower(name), "portal", 1, true) ~= nil
end

-- ============================================================================
-- State & Runtime
-- ============================================================================
local recording = false
local observerMode = false
local observeOthers = false
local showTrail = true
local collapsed = false
local destroyed = false
local routeLabel = "Route1"

local recStartAt = 0
local events = {}
local lastSampleAt = 0
local lastAutosaveAt = 0
local lastZoneKey = ""
local lastPhKey = ""
local lastEvPos = nil
local lastWasAir = false
local lastVy = 0
local lastChute = "None"
local lastMask = nil
local glideFrames = 0
local isGliding = false
local pendingCannon = nil
local cannonCooldownUntil = 0
local lastPosSample = nil
local otherObsCooldown = {}
local visFolder = nil
local conns = {}
local charConns = {}
local deleteConfirm = {} -- [sessionId] = expireTime
local miniLines = {}
local ui = {}

local function clearTrail()
	if visFolder and visFolder.Parent then visFolder:Destroy() end
	visFolder = nil
end

local TRAIL_COLORS = {
	START     = Color3.fromRGB(70, 255, 120),
	WALK      = Color3.fromRGB(0, 215, 255),
	JUMP      = Color3.fromRGB(255, 220, 60),
	FALL      = Color3.fromRGB(255, 150, 70),
	GLIDE_ON  = Color3.fromRGB(165, 110, 255),
	GLIDE_OFF = Color3.fromRGB(210, 165, 255),
	LAND      = Color3.fromRGB(255, 160, 90),
	CANNON    = Color3.fromRGB(255, 70, 70),
	PORTAL    = Color3.fromRGB(80, 240, 255),
	MASK      = Color3.fromRGB(255, 100, 215),
	MARK      = Color3.fromRGB(255, 255, 255),
	END       = Color3.fromRGB(255, 85, 195),
}

local function drawTrailDot(p, ty)
	if not showTrail then return end
	if not visFolder then
		visFolder = Instance.new("Folder")
		visFolder.Name = "PhorosCrowdRecVis"
		visFolder.Parent = workspace
	end
	local col = TRAIL_COLORS[ty] or Color3.fromRGB(180, 220, 255)
	local sz = (ty == "START" or ty == "END" or ty == "MARK" or ty == "CANNON" or ty == "PORTAL" or ty == "MASK") and 1.8 or (ty == "WALK" and 0.7 or 1.2)
	local b = Instance.new("Part")
	b.Anchored = true; b.CanCollide = false; b.CanQuery = false; b.CanTouch = false
	b.Material = Enum.Material.Neon; b.Shape = Enum.PartType.Ball
	b.Color = col; b.Transparency = 0.2; b.Size = Vector3.new(sz, sz, sz)
	b.Position = p; b.Parent = visFolder
	if lastEvPos then
		local d = (p - lastEvPos).Magnitude
		if d > 0.2 and d < 120 then
			local l = Instance.new("Part")
			l.Anchored = true; l.CanCollide = false; l.CanQuery = false; l.CanTouch = false
			l.Material = Enum.Material.Neon; l.Color = col; l.Transparency = 0.35
			l.Size = Vector3.new(0.18, 0.18, d)
			local u = (p - lastEvPos).Unit
			local up = math.abs(u.Y) > 0.99 and Vector3.new(1, 0, 0) or Vector3.new(0, 1, 0)
			l.CFrame = CFrame.lookAt((lastEvPos + p) * 0.5, p, up)
			l.Parent = visFolder
		end
	end
end

local function pushMini(text)
	miniLines[#miniLines + 1] = text
	if #miniLines > 3 then table.remove(miniLines, 1) end
	if ui.miniLog then ui.miniLog.Text = table.concat(miniLines, "\n") end
end

local function formatCopyText(sess)
	local titleStr = tostring(sess.label or sess.title or ("Route #" .. tostring(sess.id or 0)))
	local header = string.format("=== %s (#%d | %d ev | %s) ===\n",
		titleStr, tonumber(sess.id) or 0, tonumber(sess.n) or 0, tostring(sess.date or ""))
	local okE, js = pcall(function() return HttpService:JSONEncode(sess) end)
	if not okE or not js then return nil, "encode_failed" end
	return header .. js, nil
end

local function buildSessionObject(idOpt, labelOpt)
	local ch, hum = getChar()
	local nameStr = tostring(labelOpt or routeLabel)
	return {
		v = 1,
		id = idOpt or 0,
		ts = os.time(),
		date = os.date("%Y-%m-%d %H:%M:%S"),
		title = nameStr,
		label = nameStr,
		place = game.PlaceId,
		pv = game.PlaceVersion,
		player = lp and lp.Name or "unknown",
		mode = observerMode and "observer" or "manual",
		ws = hum and r2(hum.WalkSpeed) or 0,
		jp = hum and r2(hum.JumpPower) or 0,
		g = r2(workspace.Gravity),
		mask = getEquippedMask(ch),
		n = #events,
		ev = events,
	}
end

local function autosaveNow()
	if #events == 0 then return end
	local ok, js = pcall(function() return HttpService:JSONEncode(buildSessionObject(0, routeLabel)) end)
	if ok and js then
		writeFileSafe(AUTOSAVE_FILE, js)
		lastAutosaveAt = os.clock()
	end
end

local function emitEvent(ty, nameOpt, metaOpt, forceKeep)
	if not (recording or observerMode) then return nil end
	local ch, hum, hrp = getChar()
	if not ch or not hum or not hrp then return nil end
	local p, v, md = hrp.Position, hrp.AssemblyLinearVelocity, hum.MoveDirection
	local z = detectZone(p)
	local zKey = z and (z.k .. ":" .. z.n) or ""

	if (not forceKeep) and ty == "WALK" and zKey == lastZoneKey and lastEvPos and (p - lastEvPos).Magnitude < 3.5 then
		return nil
	end

	if #events >= MAX_EVENTS then
		if ty == "WALK" then return nil end
		for i = #events, 1, -1 do
			if events[i].ty == "WALK" then
				table.remove(events, i)
				break
			end
		end
	end

	local chute = getEquippedChute(ch)
	local phKey = string.format("%.1f|%.1f|%.1f|%s", hum.WalkSpeed, hum.JumpPower, workspace.Gravity, chute)
	local ev = {
		t = math.floor((os.clock() - recStartAt) * 1000),
		ty = ty,
		p = v3t(p),
		v = v3t(v),
		f = hum.FloorMaterial.Name,
	}
	if md.Magnitude > 0.05 then ev.d = { r2(md.X), r2(md.Z) } end
	if phKey ~= lastPhKey then
		ev.ph = { ws = r2(hum.WalkSpeed), jp = r2(hum.JumpPower), g = r2(workspace.Gravity), ch = chute }
		lastPhKey = phKey
	end
	if z then ev.z = z end
	if nameOpt then ev.n = nameOpt end
	if metaOpt then ev.m = metaOpt end

	events[#events + 1] = ev
	drawTrailDot(p, ty)
	lastEvPos = p
	lastZoneKey = zKey

	if ty ~= "WALK" then
		local extra = nameOpt and (" " .. nameOpt) or (z and (" @" .. z.n) or "")
		pushMini(string.format("[%ds] %s%s", math.floor(ev.t / 1000), ty, extra))
		if ty == "CANNON" or ty == "PORTAL" or ty == "MASK" then
			autosaveNow()
		end
	end
	return #events
end

local function commitCurrentSession()
	if #events == 0 then return nil end
	local sid = archive.nextId
	archive.nextId += 1
	local sess = buildSessionObject(sid, routeLabel)
	archive.sessions[#archive.sessions + 1] = sess
	saveArchive()
	autosaveNow()
	if ui.refreshList then ui.refreshList() end
	return sess
end

local function startRec()
	if recording then return end
	local ch, hum = getChar()
	if not ch or not hum then
		if ui.status then ui.status.Text = "No character!" end
		return
	end
	buildZoneIndex()
	clearTrail()
	events = {}
	miniLines = {}
	recStartAt = os.clock()
	lastAutosaveAt = recStartAt
	lastPhKey = ""
	lastZoneKey = ""
	lastEvPos = nil
	lastWasAir = (hum.FloorMaterial == Enum.Material.Air)
	lastVy = 0
	lastChute = getEquippedChute(ch)
	lastMask = getEquippedMask(ch)
	isGliding = (lastChute ~= "None")
	glideFrames = 0
	pendingCannon = nil
	recording = true
	emitEvent("START", routeLabel, lastMask and { mask = lastMask } or nil, true)
	autosaveNow()
	if ui.setRecording then ui.setRecording(true) end
end

local function stopRec()
	if not recording then return end
	recording = false
	emitEvent("END", routeLabel, nil, true)
	local sess = commitCurrentSession()
	if ui.setRecording then ui.setRecording(false) end
	if sess and ui.status then
		ui.status.Text = string.format("SAVED #%d (%d ev) -> local archive!", sess.id, sess.n)
	end
end

-- ============================================================================
-- Character / Mask / Key Listeners
-- ============================================================================
local function clearCharConns()
	for i = #charConns, 1, -1 do
		pcall(function() charConns[i]:Disconnect() end)
		charConns[i] = nil
	end
end

local function bindCharacter(ch)
	clearCharConns()
	if not ch then return end
	lastMask = getEquippedMask(ch)
	local function onChildChange(child, added)
		if not (recording or observerMode) then return end
		if child:IsA("Accessory") or child:IsA("Model") or child:IsA("Tool") then
			for _, kw in ipairs(MASK_KEYWORDS) do
				if string.find(child.Name, kw, 1, true) then
					local cur = getEquippedMask(ch)
					if cur ~= lastMask then
						emitEvent("MASK", child.Name, { state = added and "equip" or "remove", mask = cur }, true)
						lastMask = cur
					end
					break
				end
			end
		end
	end
	charConns[#charConns + 1] = ch.ChildAdded:Connect(function(c) onChildChange(c, true) end)
	charConns[#charConns + 1] = ch.ChildRemoved:Connect(function(c) onChildChange(c, false) end)
end

if lp.Character then bindCharacter(lp.Character) end
conns[#conns + 1] = lp.CharacterAdded:Connect(bindCharacter)

conns[#conns + 1] = UserInputService.InputBegan:Connect(function(inp, gpe)
	if destroyed or gpe then return end
	local kc = inp.KeyCode
	if kc == Enum.KeyCode.M and (recording or observerMode) then
		emitEvent("MARK", "manual", nil, true)
		return
	end
	if not (recording or observerMode) then return end
	if kc == Enum.KeyCode.Space or kc == Enum.KeyCode.E or kc == Enum.KeyCode.LeftShift or kc == Enum.KeyCode.F then
		emitEvent("KEY", kc.Name, { k = kc.Name }, true)
	end
end)

-- ============================================================================
-- Main Sampling Loop + Periodic Local Autosave
-- ============================================================================
conns[#conns + 1] = RunService.Heartbeat:Connect(function()
	if destroyed then return end
	local now = os.clock()

	if ui.pill and collapsed and (recording or observerMode) then
		local pulse = (math.floor(now * 3) % 2 == 0)
		ui.pill.BackgroundColor3 = pulse and Color3.fromRGB(220, 55, 55) or Color3.fromRGB(135, 35, 35)
	end

	if not (recording or observerMode) then return end

	if (now - lastAutosaveAt) >= AUTOSAVE_INTERVAL and #events > 0 then
		autosaveNow()
	end

	if (now - lastSampleAt) < SAMPLE_INTERVAL then return end
	lastSampleAt = now

	local ch, hum, hrp = getChar()
	if not ch or not hum or not hrp or hum.Health <= 0 then return end
	local p, v = hrp.Position, hrp.AssemblyLinearVelocity
	local isAir = (hum.FloorMaterial == Enum.Material.Air)
	local z = detectZone(p)
	local zKey = z and (z.k .. ":" .. z.n) or ""

	if pendingCannon and p.Y > pendingCannon.apexY then
		pendingCannon.apexY = p.Y
	end

	if lastPosSample and (p - lastPosSample).Magnitude > 140 then
		local prevZ = detectZone(lastPosSample)
		local pName = (prevZ and isPortalName(prevZ.n)) and prevZ.n or (z and z.n or "Portal")
		emitEvent("PORTAL", pName, { from = v3t(lastPosSample), exit = v3t(p) }, true)
	end

	local jp = math.max(40, hum.JumpPower)
	if now > cannonCooldownUntil and (v.Y > jp * 1.65 or (v.Y - lastVy) > jp * 1.5) then
		local nearCannon = (z and z.k == "toy" and isCannonName(z.n)) and z.n or nil
		if not nearCannon and lastPosSample then
			local prevZ = detectZone(lastPosSample)
			if prevZ and prevZ.k == "toy" and isCannonName(prevZ.n) then nearCannon = prevZ.n end
		end
		if nearCannon or v.Y > 140 then
			cannonCooldownUntil = now + 1.5
			local cName = nearCannon or "Cannon"
			local idx = emitEvent("CANNON", cName, { vel0 = v3t(v), apex = r2(p.Y) }, true)
			if idx then pendingCannon = { evIdx = idx, name = cName, apexY = p.Y } end
		end
	end

	if zKey ~= "" and zKey ~= lastZoneKey then
		emitEvent("WALK", nil, { enter = z.n, zk = z.k }, true)
	end

	if (not lastWasAir) and isAir then
		emitEvent(v.Y > 6 and "JUMP" or "FALL", nil, nil, true)
	elseif lastWasAir and (not isAir) then
		if pendingCannon and events[pendingCannon.evIdx] then
			events[pendingCannon.evIdx].m = events[pendingCannon.evIdx].m or {}
			events[pendingCannon.evIdx].m.apex = r2(pendingCannon.apexY)
			events[pendingCannon.evIdx].m.land = v3t(p)
			pendingCannon = nil
		end
		emitEvent("LAND", nil, nil, true)
	end

	local chute = getEquippedChute(ch)
	if isAir and v.Y < -5 and math.abs(v.Y) < 34 then glideFrames += 1 else glideFrames = 0 end
	local glideNow = (chute ~= "None") or (isAir and glideFrames >= 3 and v.Y > -34)
	if glideNow and (not isGliding) then
		emitEvent("GLIDE_ON", chute ~= "None" and chute or "Chute", nil, true)
	elseif (not glideNow) and isGliding then
		emitEvent("GLIDE_OFF", lastChute ~= "None" and lastChute or "Chute", nil, true)
	end
	isGliding = glideNow
	lastChute = chute

	if (not lastEvPos) or (p - lastEvPos).Magnitude >= (isAir and 8.0 or 5.5) then
		emitEvent("WALK", nil, nil, false)
	end

	if observeOthers then
		for _, pl in ipairs(Players:GetPlayers()) do
			if pl ~= lp and pl.Character then
				local oHrp = pl.Character:FindFirstChild("HumanoidRootPart")
				if oHrp then
					local ov = oHrp.AssemblyLinearVelocity
					local ohs = math.sqrt(ov.X * ov.X + ov.Z * ov.Z)
					if ohs >= 62 and (not otherObsCooldown[pl.Name] or otherObsCooldown[pl.Name] < now) then
						otherObsCooldown[pl.Name] = now + 2.0
						local oz = detectZone(oHrp.Position)
						emitEvent("MARK", "other_fast:" .. pl.Name, {
							who = pl.Name, op = v3t(oHrp.Position), ov = v3t(ov),
							hSpd = r2(ohs), oz = oz and oz.n or nil,
						}, true)
					end
				end
			end
		end
	end

	lastWasAir = isAir
	lastVy = v.Y
	lastPosSample = p

	if ui.status and recording then
		ui.status.Text = string.format("REC %ds | %d/%d ev | Saved: %d",
			math.floor(now - recStartAt), #events, MAX_EVENTS, #archive.sessions)
	end
end)

-- ============================================================================
-- Collapsible UI with Session Archive & Safe 2-Step Delete
-- ============================================================================
local gui = Instance.new("ScreenGui")
gui.Name = "PhorosCrowdRouteRecorder"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
pcall(function() gui.Parent = CoreGui end)
if not gui.Parent then gui.Parent = lp:WaitForChild("PlayerGui") end

local EXPANDED_SIZE = UDim2.fromOffset(316, 368)
local PILL_SIZE = UDim2.fromOffset(52, 52)

local root = Instance.new("Frame")
root.Name = "Root"
root.Size = EXPANDED_SIZE
root.Position = UDim2.new(0, 14, 0.5, -184)
root.BackgroundColor3 = Color3.fromRGB(20, 22, 30)
root.BorderSizePixel = 0
root.Active = true
root.Parent = gui
local rootCorner = Instance.new("UICorner", root)
rootCorner.CornerRadius = UDim.new(0, 10)
local rootStroke = Instance.new("UIStroke", root)
rootStroke.Color = Color3.fromRGB(90, 195, 255)
rootStroke.Thickness = 1.2

local header = Instance.new("Frame")
header.Size = UDim2.new(1, 0, 0, 28)
header.BackgroundColor3 = Color3.fromRGB(28, 32, 44)
header.BorderSizePixel = 0
header.Parent = root
Instance.new("UICorner", header).CornerRadius = UDim.new(0, 10)

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, -68, 1, 0)
title.Position = UDim2.new(0, 10, 0, 0)
title.BackgroundTransparency = 1
title.Font = Enum.Font.GothamBold
title.TextSize = 12
title.TextColor3 = Color3.fromRGB(238, 244, 255)
title.TextXAlignment = Enum.TextXAlignment.Left
title.Text = "BSS Route Recorder (Auto-Save)"
title.Parent = header

local function mkHdrBtn(txt, xOff, bg)
	local b = Instance.new("TextButton")
	b.Size = UDim2.fromOffset(26, 20)
	b.Position = UDim2.new(1, xOff, 0, 4)
	b.BackgroundColor3 = bg; b.BorderSizePixel = 0
	b.Font = Enum.Font.GothamBold; b.TextSize = 12; b.TextColor3 = Color3.new(1, 1, 1)
	b.Text = txt; b.Parent = header
	Instance.new("UICorner", b).CornerRadius = UDim.new(0, 5)
	return b
end
local btnMin = mkHdrBtn("-", -58, Color3.fromRGB(58, 72, 100))
local btnClose = mkHdrBtn("X", -29, Color3.fromRGB(165, 52, 52))

local content = Instance.new("Frame")
content.Size = UDim2.new(1, -16, 1, -36)
content.Position = UDim2.new(0, 8, 0, 32)
content.BackgroundTransparency = 1
content.Parent = root

local labelBox = Instance.new("TextBox")
labelBox.Size = UDim2.new(1, 0, 0, 26)
labelBox.BackgroundColor3 = Color3.fromRGB(32, 36, 48); labelBox.BorderSizePixel = 0
labelBox.Font = Enum.Font.Code; labelBox.TextSize = 11; labelBox.TextColor3 = Color3.fromRGB(230, 238, 255)
labelBox.PlaceholderText = "Label (e.g. Mtn->Dand, Mask, RedCannon)"
labelBox.Text = routeLabel; labelBox.ClearTextOnFocus = false; labelBox.Parent = content
Instance.new("UICorner", labelBox).CornerRadius = UDim.new(0, 6)
labelBox.FocusLost:Connect(function()
	local t = string.gsub(labelBox.Text or "", "^%s*(.-)%s*$", "%1")
	routeLabel = (t ~= "") and t or "Route"
end)

local function mkBtn(txt, x, y, w, h, bg)
	local b = Instance.new("TextButton")
	b.Size = UDim2.fromOffset(w, h); b.Position = UDim2.fromOffset(x, y)
	b.BackgroundColor3 = bg; b.BorderSizePixel = 0
	b.Font = Enum.Font.GothamBold; b.TextSize = 11; b.TextColor3 = Color3.new(1, 1, 1)
	b.Text = txt; b.Parent = content
	Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
	return b
end

local btnRec     = mkBtn("REC",       0,   32, 96,  28, Color3.fromRGB(40, 165, 85))
local btnMark    = mkBtn("MARK (M)",  102, 32, 96,  28, Color3.fromRGB(95, 110, 195))
local btnCopyAll = mkBtn("COPY ALL",  204, 32, 96,  28, Color3.fromRGB(48, 125, 215))

local btnObs    = mkBtn("OBSERVER: OFF", 0,   66, 96, 22, Color3.fromRGB(52, 58, 76))
local btnOthers = mkBtn("OTHERS: OFF",   102, 66, 96, 22, Color3.fromRGB(52, 58, 76))
local btnTrail  = mkBtn("TRAIL: ON",     204, 66, 96, 22, Color3.fromRGB(42, 115, 130))

local statusLbl = Instance.new("TextLabel")
statusLbl.Size = UDim2.new(1, 0, 0, 24)
statusLbl.Position = UDim2.fromOffset(0, 94)
statusLbl.BackgroundColor3 = Color3.fromRGB(14, 16, 22); statusLbl.BorderSizePixel = 0
statusLbl.Font = Enum.Font.Code; statusLbl.TextSize = 10; statusLbl.TextColor3 = Color3.fromRGB(165, 235, 190)
statusLbl.TextXAlignment = Enum.TextXAlignment.Left
statusLbl.Text = string.format("Loaded %d saved session(s) from disk!", #archive.sessions)
statusLbl.Parent = content
Instance.new("UICorner", statusLbl).CornerRadius = UDim.new(0, 5)

local miniLog = Instance.new("TextLabel")
miniLog.Size = UDim2.new(1, 0, 0, 40)
miniLog.Position = UDim2.fromOffset(0, 122)
miniLog.BackgroundColor3 = Color3.fromRGB(12, 14, 20); miniLog.BorderSizePixel = 0
miniLog.Font = Enum.Font.Code; miniLog.TextSize = 10; miniLog.TextColor3 = Color3.fromRGB(205, 215, 235)
miniLog.TextWrapped = true; miniLog.TextXAlignment = Enum.TextXAlignment.Left; miniLog.TextYAlignment = Enum.TextYAlignment.Top
miniLog.Text = ""
miniLog.Parent = content
Instance.new("UICorner", miniLog).CornerRadius = UDim.new(0, 5)

-- Archive header + Scrolling list (with safe 2-step DELETE!)
local archHdr = Instance.new("TextLabel")
archHdr.Size = UDim2.new(1, 0, 0, 16)
archHdr.Position = UDim2.fromOffset(0, 166)
archHdr.BackgroundTransparency = 1
archHdr.Font = Enum.Font.GothamBold; archHdr.TextSize = 10; archHdr.TextColor3 = Color3.fromRGB(140, 210, 255)
archHdr.TextXAlignment = Enum.TextXAlignment.Left
archHdr.Text = "Saved Sessions (auto-saved locally; DEL twice to delete):"
archHdr.Parent = content

local listFrame = Instance.new("ScrollingFrame")
listFrame.Size = UDim2.new(1, 0, 0, 142)
listFrame.Position = UDim2.fromOffset(0, 184)
listFrame.BackgroundColor3 = Color3.fromRGB(13, 15, 21); listFrame.BorderSizePixel = 0
listFrame.AutomaticCanvasSize = Enum.AutomaticSize.Y
listFrame.CanvasSize = UDim2.new(0, 0, 0, 0)
listFrame.ScrollBarThickness = 5
listFrame.Parent = content
Instance.new("UICorner", listFrame).CornerRadius = UDim.new(0, 6)
local listLayout = Instance.new("UIListLayout", listFrame)
listLayout.Padding = UDim.new(0, 4)
listLayout.SortOrder = Enum.SortOrder.LayoutOrder

local function refreshList()
	for _, ch in ipairs(listFrame:GetChildren()) do
		if ch:IsA("Frame") then ch:Destroy() end
	end
	for idx = #archive.sessions, 1, -1 do
		local sess = archive.sessions[idx]
		local row = Instance.new("Frame")
		row.Size = UDim2.new(1, -6, 0, 28)
		row.BackgroundColor3 = Color3.fromRGB(26, 30, 42)
		row.BorderSizePixel = 0
		row.LayoutOrder = #archive.sessions - idx + 1
		row.Parent = listFrame
		Instance.new("UICorner", row).CornerRadius = UDim.new(0, 5)

		local nameBox = Instance.new("TextBox")
		nameBox.Size = UDim2.new(1, -104, 1, -4)
		nameBox.Position = UDim2.fromOffset(6, 2)
		nameBox.BackgroundColor3 = Color3.fromRGB(20, 24, 34)
		nameBox.BorderSizePixel = 0
		nameBox.ClearTextOnFocus = false
		nameBox.Font = Enum.Font.Code; nameBox.TextSize = 10; nameBox.TextColor3 = Color3.fromRGB(235, 242, 255)
		nameBox.TextXAlignment = Enum.TextXAlignment.Left
		nameBox.Text = tostring(sess.label or sess.title or "Route")
		nameBox.PlaceholderText = string.format("#%d name...", tonumber(sess.id) or idx)
		nameBox.Parent = row
		Instance.new("UICorner", nameBox).CornerRadius = UDim.new(0, 4)
		nameBox.FocusLost:Connect(function()
			local t = string.gsub(nameBox.Text or "", "^%s*(.-)%s*$", "%1")
			if t == "" then t = "Route #" .. tostring(sess.id or idx) end
			sess.label = t
			sess.title = t
			nameBox.Text = t
			saveArchive()
			statusLbl.Text = string.format("Renamed #%d -> %s", tonumber(sess.id) or idx, t)
		end)

		local bCopy = Instance.new("TextButton")
		bCopy.Size = UDim2.fromOffset(44, 20); bCopy.Position = UDim2.new(1, -94, 0, 4)
		bCopy.BackgroundColor3 = Color3.fromRGB(48, 125, 215); bCopy.BorderSizePixel = 0
		bCopy.Font = Enum.Font.GothamBold; bCopy.TextSize = 9; bCopy.TextColor3 = Color3.new(1, 1, 1)
		bCopy.Text = "COPY"; bCopy.Parent = row
		Instance.new("UICorner", bCopy).CornerRadius = UDim.new(0, 4)
		bCopy.MouseButton1Click:Connect(function()
			local liveName = string.gsub(nameBox.Text or "", "^%s*(.-)%s*$", "%1")
			if liveName ~= "" then sess.label = liveName; sess.title = liveName; saveArchive() end
			local txt, err = formatCopyText(sess)
			if txt then
				local okC = copyClipboard(txt)
				statusLbl.Text = okC and string.format("Copied '%s' (%d B)!", tostring(sess.label), #txt) or "No clipboard API"
			else
				statusLbl.Text = "Copy error: " .. tostring(err)
			end
		end)

		local bDel = Instance.new("TextButton")
		bDel.Size = UDim2.fromOffset(44, 20); bDel.Position = UDim2.new(1, -46, 0, 4)
		bDel.BackgroundColor3 = Color3.fromRGB(130, 50, 55); bDel.BorderSizePixel = 0
		bDel.Font = Enum.Font.GothamBold; bDel.TextSize = 9; bDel.TextColor3 = Color3.new(1, 1, 1)
		bDel.Text = "DEL"; bDel.Parent = row
		Instance.new("UICorner", bDel).CornerRadius = UDim.new(0, 4)
		bDel.MouseButton1Click:Connect(function()
			local now = os.clock()
			local key = sess.id
			if deleteConfirm[key] and deleteConfirm[key] > now then
				deleteConfirm[key] = nil
				for i = #archive.sessions, 1, -1 do
					if archive.sessions[i].id == key then
						table.remove(archive.sessions, i)
						break
					end
				end
				saveArchive()
				refreshList()
				statusLbl.Text = string.format("Deleted #%d (remaining: %d)", key, #archive.sessions)
			else
				deleteConfirm[key] = now + 3.0
				bDel.Text = "SURE?"
				bDel.BackgroundColor3 = Color3.fromRGB(220, 45, 45)
				statusLbl.Text = string.format("Press SURE? within 3s to delete #%d", key)
				task.delay(3.05, function()
					if deleteConfirm[key] and os.clock() >= deleteConfirm[key] then
						deleteConfirm[key] = nil
						if bDel and bDel.Parent then
							bDel.Text = "DEL"
							bDel.BackgroundColor3 = Color3.fromRGB(130, 50, 55)
						end
					end
				end)
			end
		end)
	end
end

-- Collapsed Floating Pill
local pill = Instance.new("TextButton")
pill.Name = "Pill"; pill.Size = UDim2.fromScale(1, 1)
pill.BackgroundColor3 = Color3.fromRGB(32, 42, 62); pill.BorderSizePixel = 0
pill.Font = Enum.Font.GothamBold; pill.TextSize = 11; pill.TextColor3 = Color3.new(1, 1, 1)
pill.Text = "REC"; pill.Visible = false; pill.Parent = root
Instance.new("UICorner", pill).CornerRadius = UDim.new(1, 0)

ui.status = statusLbl
ui.miniLog = miniLog
ui.pill = pill
ui.refreshList = refreshList
ui.setRecording = function(on)
	btnRec.Text = on and "STOP" or "REC"
	btnRec.BackgroundColor3 = on and Color3.fromRGB(210, 55, 55) or Color3.fromRGB(40, 165, 85)
	rootStroke.Color = on and Color3.fromRGB(255, 90, 90) or Color3.fromRGB(90, 195, 255)
	pill.Text = on and "●" or "REC"
	pill.BackgroundColor3 = on and Color3.fromRGB(200, 50, 50) or Color3.fromRGB(32, 42, 62)
end

local function setCollapsed(state)
	collapsed = state
	header.Visible = not state
	content.Visible = not state
	pill.Visible = state
	root.Size = state and PILL_SIZE or EXPANDED_SIZE
	rootCorner.CornerRadius = UDim.new(state and 1 or 0, state and 0 or 10)
end

-- Drag handler
local dragging, dragStart, startPos, movedDist = false, nil, nil, 0
local function beginDrag(inp)
	if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
		dragging = true; dragStart = inp.Position; startPos = root.Position; movedDist = 0
	end
end
header.InputBegan:Connect(beginDrag)
pill.InputBegan:Connect(beginDrag)
conns[#conns + 1] = UserInputService.InputChanged:Connect(function(inp)
	if dragging and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
		local d = inp.Position - dragStart
		movedDist = math.max(movedDist, d.Magnitude)
		root.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
	end
end)
conns[#conns + 1] = UserInputService.InputEnded:Connect(function(inp)
	if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
		dragging = false
	end
end)

btnMin.MouseButton1Click:Connect(function() setCollapsed(true) end)
pill.MouseButton1Click:Connect(function() if movedDist < 6 then setCollapsed(false) end end)

btnRec.MouseButton1Click:Connect(function() if recording then stopRec() else startRec() end end)
btnMark.MouseButton1Click:Connect(function() if recording or observerMode then emitEvent("MARK", "manual", nil, true) end end)
btnCopyAll.MouseButton1Click:Connect(function()
	if #archive.sessions == 0 then statusLbl.Text = "Archive is empty!"; return end
	local titles = {}
	for i, s in ipairs(archive.sessions) do
		titles[#titles + 1] = string.format("#%d %s (%d)", tonumber(s.id) or i, tostring(s.label or s.title or "Route"), tonumber(s.n) or 0)
	end
	local topHdr = string.format("=== BSS Routes Archive (%d): %s ===\n", #archive.sessions, table.concat(titles, ", "))
	local okE, js = pcall(function() return HttpService:JSONEncode(archive) end)
	if okE and js then
		saveArchive()
		local full = topHdr .. js
		local okC = copyClipboard(full)
		statusLbl.Text = okC and string.format("COPIED ALL %d sessions (%d B)!", #archive.sessions, #full) or "Saved locally!"
	end
end)
btnObs.MouseButton1Click:Connect(function()
	observerMode = not observerMode
	btnObs.Text = observerMode and "OBSERVER: ON" or "OBSERVER: OFF"
	btnObs.BackgroundColor3 = observerMode and Color3.fromRGB(45, 155, 90) or Color3.fromRGB(52, 58, 76)
	if observerMode and not recording then
		buildZoneIndex(); events = {}; recStartAt = os.clock(); lastEvPos = nil
		emitEvent("START", "observer", nil, true)
	elseif (not observerMode) and (not recording) and #events > 1 then
		commitCurrentSession()
	end
end)
btnOthers.MouseButton1Click:Connect(function()
	observeOthers = not observeOthers
	btnOthers.Text = observeOthers and "OTHERS: ON" or "OTHERS: OFF"
	btnOthers.BackgroundColor3 = observeOthers and Color3.fromRGB(125, 85, 195) or Color3.fromRGB(52, 58, 76)
end)
btnTrail.MouseButton1Click:Connect(function()
	showTrail = not showTrail
	btnTrail.Text = showTrail and "TRAIL: ON" or "TRAIL: OFF"
	btnTrail.BackgroundColor3 = showTrail and Color3.fromRGB(42, 115, 130) or Color3.fromRGB(52, 58, 76)
	if not showTrail then clearTrail() end
end)

local function cleanup()
	if destroyed then return end
	destroyed = true
	if recording and #events > 0 then commitCurrentSession() end
	recording = false; observerMode = false
	clearCharConns()
	for i = #conns, 1, -1 do
		pcall(function() conns[i]:Disconnect() end)
		conns[i] = nil
	end
	clearTrail()
	if gui and gui.Parent then gui:Destroy() end
	_G.__phorosCrowdRecCleanup = nil
end
_G.__phorosCrowdRecCleanup = cleanup
btnClose.MouseButton1Click:Connect(cleanup)

buildZoneIndex()
refreshList()
print(string.format("[BSS Route Recorder] Ready | saved=%d fields=%d pois=%d", #archive.sessions, #zoneIndex.fields, #zoneIndex.pois))
