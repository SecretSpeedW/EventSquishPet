
-- ============================================================================
-- панель
-- ============================================================================

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local LP = Players.LocalPlayer

local FARM_SRC = [=[
--[[
    squishy_farm.lua — PS99 «Squishy Trading!» (MysteryStore) — авто-фарм плота.

    Проверено живьём 29.11.2026:
      брейкаблы:  __THINGS.Breakables, ParentID == "MysteryStore", 1 удар = труп
      урон:       Network.Breakables_PlayerDealDamage:FireServer(uid)
      петы:       __THINGS.Pets, Model с одной BasePart, летают рядом со мной
      коробки:    Items.Lootbox("MysteryStore Box N"):CountAny() — НЕ LootboxItem:All()
      склейка:    plot:Invoke("BX_Merge", uid, sets) -> true, n  (проверено: Box1 -5, Box2 +1)

    Запуск:  loadstring(readfile("squishy_farm.lua"))()
    Стоп:    getgenv().SquishyFarm.stop()      -- или getgenv().__squishyAlive = false
    Статус:  getgenv().SquishyFarm.status()
]]

local G = getgenv and getgenv() or _G
local GEN = (G.__squishyGen or 0) + 1
G.__squishyGen = GEN
G.__squishyAlive = true

-- getgenv() в этом экзекуторе НЕ общий между запусками: старые копии живут дальше.
-- Поэтому единственный надёжный kill-switch — атрибут на workspace.
local RUNID = tostring(os.time()) .. "-" .. tostring(math.random(1, 1000000))
pcall(function() workspace:SetAttribute("SquishyRunId", RUNID) end)

local function ALIVE()
    local ok, v = pcall(function() return workspace:GetAttribute("SquishyRunId") end)
    if ok then return v == RUNID end
    return G.__squishyAlive == true and G.__squishyGen == GEN
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local RS = game:GetService("ReplicatedStorage")
local LP = Players.LocalPlayer

local Network = RS:WaitForChild("Network")
local DamageRemote = Network:WaitForChild("Breakables_PlayerDealDamage")
local L = RS:WaitForChild("Library")

local ClientPlot = require(L.Client.PlotCmds.ClientPlot)
local MysteryStore = require(L.Types.MysteryStore)
local CurrencyCmds = require(L.Client.CurrencyCmds)
local Items = require(L.Items)

-- ============================================================================
-- config
-- ============================================================================

local cfg = {
    breakables = true,    -- ломать брейкаблы плота
    roundWait  = 0,       -- 0 = каждый кадр (task.wait())
    burst      = 1,       -- ударов на брейкабл за один «залп»
    refireMs   = 0.08,    -- не долбить один uid чаще, чем раз в N сек
    firesPerSecond = 120, -- общий бюджет выстрелов (сервер больше 20 брейков/с не даёт)

    petSpeed   = true,    -- держать петов у цели
    petSpread  = true,    -- по одному пету на брейкабл, а не все на один
    petBulk    = true,    -- FireServer Breakables_JoinPetBulk {[petId]=breakableUid}
    petRange   = 150,     -- «свои» петы = ближе этого к персонажу
    petRadius  = 3,       -- радиус кольца вокруг брейкабла

    station    = "zone",  -- "zone" — стоять в куче брейкаблов | "none" — не трогать персонажа

    craft      = true,    -- авто-склейка коробок
    craftEvery = 2,
    craftMaxSets = 50,    -- потолок sets на тир за один проход (игра разрешает до 1000)

    verbose    = true,
}

-- ============================================================================
-- utils
-- ============================================================================

local function log(...)
    if cfg.verbose then print("[SquishyFarm]", ...) end
end

local function char()
    local c = LP.Character
    return c and c:FindFirstChild("HumanoidRootPart") or nil
end

local plotCache, plotCacheAt = nil, 0
local function plot()
    local now = os.clock()
    if plotCache and now - plotCacheAt < 1 then return plotCache end
    plotCacheAt = now
    local ok, p = pcall(ClientPlot.GetLocal, MysteryStore.PLOT_DIR)
    if not ok then ok, p = pcall(ClientPlot.GetLocal) end
    plotCache = ok and p or nil
    return plotCache
end

local stats = {
    hits = 0, broken = 0, coinsGained = 0,
    merges = 0, merged = 0, petsLocked = 0, petTargets = 0, lastError = nil,
}

local function boothSlots()
    local p = plot()
    if not p then return 0 end
    local ok, b = pcall(function() return p:Save("Booth") end)
    local n = 0
    if ok and type(b) == "table" then
        for _ in pairs(b) do n = n + 1 end
    end
    return n
end

-- В инстансе живут несколько плотов сразу (наблюдал 3, 4, 5), они стоят вплотную.
-- Поэтому брейкабл считаем «своим» по ближайшему центру плота, а не по bbox.
local centresCache, centresAt = nil, 0

local function plotCentres()
    local now = os.clock()
    if centresCache and now - centresAt < 10 then return centresCache end
    centresAt = now

    local out = {}
    local plots = workspace.__THINGS and workspace.__THINGS:FindFirstChild("Plots")
    if plots then
        for _, c in ipairs(plots:GetChildren()) do
            local ok, cf, size = pcall(function() return c:GetBoundingBox() end)
            if ok then
                out[#out + 1] = {
                    id = tostring(c.Name),
                    centre = cf.Position,
                    halfX = size.X / 2,
                    halfZ = size.Z / 2,
                }
            end
        end
    end
    centresCache = out
    return out
end

local function inMyPlot(pos, margin)
    local p = plot()
    if not p or not pos then return false end
    local mine = tostring(p.Id)
    local best, bestD
    for _, r in ipairs(plotCentres()) do
        local d = (pos - r.centre).Magnitude
        if not bestD or d < bestD then best, bestD = r, d end
    end
    return best ~= nil and best.id == mine
end

-- ============================================================================
-- breakables
-- ============================================================================

local breakFolder, registry = nil, {}
local cacheList, cacheAt = nil, 0

local function folder()
    local things = workspace:FindFirstChild("__THINGS")
    return things and things:FindFirstChild("Breakables") or nil
end

local function entryFor(m)
    if not (typeof(m) == "Instance" and m:IsA("Model")) then return nil end
    if m:GetAttribute("ParentID") ~= MysteryStore.INSTANCE_ID then return nil end
    local uid = m:GetAttribute("BreakableUID")
    if not uid then return nil end
    local ok, pos = pcall(function() return m:GetPivot().Position end)
    if not ok then return nil end
    if not inMyPlot(pos, 40) then return nil end
    return { model = m, uid = tostring(uid), pos = pos }
end

local function rescan(force)
    local now = os.clock()
    if not force and cacheList and now - cacheAt < 0.1 then return cacheList end

    local f = folder()
    local list = {}
    if f then
        if f ~= breakFolder then breakFolder, registry = f, {} end
        for _, m in ipairs(f:GetChildren()) do
            local e = registry[m]
            if e == nil then
                e = entryFor(m) or false
                registry[m] = e
            elseif e then
                local ok, pos = pcall(function() return m:GetPivot().Position end)
                if ok then e.pos = pos end
            end
            if e then list[#list + 1] = e end
        end
    end
    cacheList, cacheAt = list, now
    return list
end

local conns = {}
local function watch()
    local f = folder()
    if not f or f == breakFolder then return end
    for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
    conns = {}
    breakFolder, registry, cacheList = f, {}, nil
    conns[1] = f.ChildAdded:Connect(function(m) registry[m] = nil; cacheList = nil end)
    conns[2] = f.ChildRemoved:Connect(function(m)
        registry[m] = nil
        cacheList = nil
        -- считаем только свои: чужие плоты рядом ломают свои брейкаблы
        if m:GetAttribute("ParentID") == MysteryStore.INSTANCE_ID then
            local ok, pos = pcall(function() return m:GetPivot().Position end)
            if not ok or inMyPlot(pos, 60) then
                stats.broken = stats.broken + 1
            end
        end
    end)
end

-- ============================================================================
-- pets: по одному на брейкабл + Breakables_JoinPetBulk
--
-- Игра сама копит {[petEuid] = breakableUid} и шлёт это в
-- Breakables_JoinPetBulk каждый RenderStepped (Client.PlayerPet, строка ~757).
-- Мы делаем то же руками — сервер считает, что пет уже дошёл до цели.
-- ============================================================================

local petCache, petCacheAt = {}, 0

local function pets()
    local now = os.clock()
    if now - petCacheAt < 2 and #petCache > 0 then return petCache end
    petCacheAt = now

    local out = {}
    local hrp = char()
    local things = workspace:FindFirstChild("__THINGS")
    local pf = things and things:FindFirstChild("Pets")
    if pf and hrp then
        for _, m in ipairs(pf:GetChildren()) do
            if m:IsA("Model") then
                local root = m.PrimaryPart or m:FindFirstChildWhichIsA("BasePart")
                if root then
                    local ok, d = pcall(function() return (root.Position - hrp.Position).Magnitude end)
                    if ok and d <= cfg.petRange then
                        out[#out + 1] = { model = m, root = root, id = m.Name }
                    end
                end
            end
        end
    end
    petCache = out
    return out
end

local petBulk = Network:FindFirstChild("Breakables_JoinPetBulk")

local function petSpeedStep()
    if not cfg.petSpeed then return end
    local list = rescan()
    local ps = pets()
    if #list == 0 or #ps == 0 then return end

    local used, bulk = {}, {}

    for i, p in ipairs(ps) do
        local idx = cfg.petSpread and (((i - 1) % #list) + 1) or 1
        local target = list[idx]
        if target then
            local layer = used[idx] or 0
            used[idx] = layer + 1

            -- статичное кольцо 1.5..4 studs: пет сидит на брейкабле, не кружит
            local ang = (layer * 2.399) + (i * 0.7)
            local r = 1.5 + layer * 1.2
            local pos = target.pos + Vector3.new(math.cos(ang) * r, 1.5, math.sin(ang) * r)
            pcall(function()
                p.root.CFrame = CFrame.new(pos)
                p.root.AssemblyLinearVelocity = Vector3.zero
                p.root.AssemblyAngularVelocity = Vector3.zero
            end)

            bulk[p.id] = target.uid
        end
    end

    if cfg.petBulk and petBulk then
        pcall(function() petBulk:FireServer(bulk) end)
        stats.bulkSends = (stats.bulkSends or 0) + 1
    end

    stats.petsLocked = #ps
    local n = 0
    for _ in pairs(used) do n = n + 1 end
    stats.petTargets = n
end

-- ============================================================================
-- стоянка: персонаж просто живёт в куче брейкаблов (пад не трогаем)
-- ============================================================================

local stationState, stationAt = "zone", 0
local zoneCache, zoneAt = nil, 0

local function breakCluster()
    local now = os.clock()
    if zoneCache and now - zoneAt < 10 then return zoneCache end
    zoneAt = now

    local list = rescan(true)
    if #list == 0 then zoneCache = nil; return nil end
    local sum = Vector3.zero
    for _, e in ipairs(list) do sum = sum + e.pos end
    local c = sum / #list
    if not inMyPlot(c, 40) then zoneCache = nil; return nil end
    zoneCache = c
    return c
end

local function standStep()
    if cfg.station == "none" then return end
    local hrp = char()
    if not hrp then return end

    local now = os.clock()
    local pos = breakCluster()
    if not pos then return end
    pos = pos + Vector3.new(0, 4, 0)

    stationState = "zone"
    if now - stationAt < 0.4 then return end
    if (hrp.Position - pos).Magnitude < 6 then return end

    stationAt = now
    pcall(function()
        hrp.CFrame = CFrame.new(pos)
        hrp.AssemblyLinearVelocity = Vector3.zero
        hrp.AssemblyAngularVelocity = Vector3.zero
    end)
end

-- ============================================================================
-- tap
--
-- Замер живьём: сервер не даёт больше ~19..21 брейка в секунду.
--   1 удар на UID + пауза 0.05 : 22.0/s,  2 823 выстрела
--   1 удар на UID без паузы    : 21.7/s, 16 446 выстрелов
--   3 удара на UID             : 19.2/s, 48 333 выстрела
--   10 ударов на UID           : 17.7/s, 139 670 выстрелов
--   автотаппер игры            : 16.1/s (не куплен, вернул false)
--   петы в кольце / выключены  : 20.9 / 21.5 — разницы нет
--
-- Поэтому: жжём ровно столько, сколько нужно (1 удар на живой брейкабл,
-- повтор через refireMs), и держим общий бюджет firesPerSecond.
-- ============================================================================

local lastCoinsAt = 0
local firedAt = {}          -- uid -> os.clock() последнего удара
local fireTokens, fireStamp = 0, os.clock()
local firesWindow, firesWindowAt, firesPerSec = 0, os.clock(), 0

local function canFire(n)
    local now = os.clock()
    local budget = math.max(20, tonumber(cfg.firesPerSecond) or 120)
    fireTokens = math.min(budget, fireTokens + (now - fireStamp) * budget)
    fireStamp = now
    if fireTokens < n then return false end
    fireTokens = fireTokens - n
    return true
end

local function tapRound()
    local now = os.clock()
    local refire = math.max(0.02, tonumber(cfg.refireMs) or 0.08)
    local list = rescan()
    local burst = math.max(1, math.floor(tonumber(cfg.burst) or 1))

    for _, e in ipairs(list) do
        if e.model.Parent then
            local last = firedAt[e.uid]
            if not last or now - last >= refire then
                if canFire(burst) then
                    firedAt[e.uid] = now
                    for _ = 1, burst do
                        pcall(function() DamageRemote:FireServer(e.uid) end)
                    end
                    stats.hits = stats.hits + burst
                    firesWindow = firesWindow + burst
                end
            end
        else
            firedAt[e.uid] = nil
        end
    end

    if now - firesWindowAt >= 1 then
        firesPerSec = firesWindow / (now - firesWindowAt)
        firesWindow, firesWindowAt = 0, now
    end
end

local function coinTick()
    local now = os.clock()
    if now - lastCoinsAt < 5 then return end
    lastCoinsAt = now
    local ok, c = pcall(function() return CurrencyCmds.Get(MysteryStore.COIN) end)
    if ok and type(c) == "number" then
        if not stats.baseCoins then stats.baseCoins = c end
        stats.coinsGained = c - stats.baseCoins
    end
end

-- ============================================================================
-- auto craft
-- ============================================================================

local function boxCount(tier)
    local ok, n = pcall(function()
        return Items.Lootbox("MysteryStore Box " .. tier):CountAny()
    end)
    return ok and type(n) == "number" and n or 0
end

local function boxUid(tier)
    local ok, list = pcall(function()
        return Items.Lootbox("MysteryStore Box " .. tier):FindAny()
    end)
    if ok and type(list) == "table" and list[1] then
        local okU, uid = pcall(function() return list[1]:GetUID() end)
        if okU then return uid end
    end
    return nil
end

local function craftOnce()
    if not cfg.craft then return end
    local p = plot()
    if not p then return end

    local Combine = require(L.Util.MysteryStoreCombine)

    -- с высших тиров вниз: склейка не каскадит за один проход
    for tier = 4, 1, -1 do
        local have = boxCount(tier)
        if have > 0 then
            local okR, ratio = pcall(Combine.Ratio, tier)
            local need = (okR and type(ratio) == "number" and ratio > 0) and math.floor(ratio) or 5
            local sets = math.min(math.floor(have / need), cfg.craftMaxSets)
            if sets >= 1 then
                local uid = boxUid(tier)
                if uid then
                    local okC, res = pcall(function()
                        return p:Invoke(MysteryStore.NET.CombineBoxes, uid, sets)
                    end)
                    if okC and res == true then
                        stats.merges = stats.merges + 1
                        stats.merged = stats.merged + sets
                        log(("merge %dx Box%d -> Box%d (было %d)"):format(sets, tier, tier + 1, have))
                    elseif not okC then
                        stats.lastError = tostring(res)
                    end
                end
            end
        end
    end
end

-- ============================================================================
-- loops
-- ============================================================================

local renderConn

local function start()
    watch()

    renderConn = RunService.RenderStepped:Connect(function()
        if not ALIVE() then return end
        pcall(petSpeedStep)
        pcall(standStep)
    end)

    task.spawn(function()
        while ALIVE() do
            watch()
            local ok, err = pcall(tapRound)
            if not ok then
                stats.lastError = tostring(err)
                task.wait(0.5)
            else
                pcall(coinTick)
                if (tonumber(cfg.roundWait) or 0) > 0 then
                    task.wait(cfg.roundWait)
                else
                    task.wait()
                end
            end
        end
    end)

    task.spawn(function()
        while ALIVE() do
            local ok, err = pcall(craftOnce)
            if not ok then stats.lastError = tostring(err) end
            task.wait(math.max(1, cfg.craftEvery))
        end
    end)

    task.spawn(function()
        local lastBroken, lastAt = 0, os.clock()
        local ticks = 0
        while ALIVE() do
            task.wait(1)
            ticks = ticks + 1
            local now = os.clock()
            stats.brokenPerSec = (stats.broken - lastBroken) / math.max(0.001, now - lastAt)
            lastBroken, lastAt = stats.broken, now

            -- публикуем наружу: getgenv() не общий, а атрибуты видят все чанки и UI
            pcall(function()
                workspace:SetAttribute("SquishyBroken", stats.broken)
                workspace:SetAttribute("SquishyRate", math.floor((stats.brokenPerSec or 0) * 10) / 10)
                workspace:SetAttribute("SquishyCoins", stats.coinsGained or 0)
                workspace:SetAttribute("SquishyStand", stationState)
                workspace:SetAttribute("SquishyBooth", boothSlots())
                workspace:SetAttribute("SquishyPets", stats.petTargets)
            end)

            if ticks % 10 == 0 then
                log(("#%s hits=%d (%.0f/s) broken=%d (%.1f/s) coins+%s | brk=%d pets=%d targets=%d merges=%d (x%d) | stand=%s booth=%d")
                    :format(RUNID:sub(-5), stats.hits, firesPerSec, stats.broken, stats.brokenPerSec,
                            tostring(stats.coinsGained), #rescan(true), stats.petsLocked,
                            stats.petTargets, stats.merges, stats.merged,
                            stationState, boothSlots()))
            end
        end
    end)
end

local function stop()
    pcall(function() workspace:SetAttribute("SquishyRunId", "stopped") end)
    G.__squishyAlive = false
    G.__squishyGen = (G.__squishyGen or 0) + 1
    if renderConn then pcall(function() renderConn:Disconnect() end) end
    for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
    conns = {}
    log("stopped")
end

G.SquishyFarm = {
    cfg = cfg,
    stats = stats,
    stop = stop,
    status = function()
        local p = plot()
        return {
            plotId = p and p.Id,
            breakables = #rescan(true),
            pets = #pets(),
            petTargets = stats.petTargets,
            hits = stats.hits,
            firesPerSec = firesPerSec,
            broken = stats.broken,
            brokenPerSec = stats.brokenPerSec,
            coinsGained = stats.coinsGained,
            merges = stats.merges,
            merged = stats.merged,
            station = stationState,
            booth = boothSlots(),
            box1 = boxCount(1), box2 = boxCount(2), box3 = boxCount(3),
            box4 = boxCount(4), box5 = boxCount(5),
            lastError = stats.lastError,
        }
    end,
}

start()
log("up — breakables=" .. tostring(cfg.breakables)
    .. " pets=" .. tostring(cfg.petSpeed) .. "/spread=" .. tostring(cfg.petSpread)
    .. " craft=" .. tostring(cfg.craft))
]=]

local old = LP:FindFirstChild("SquishyFarmUI")
if old then old:Destroy() end

local gui = Instance.new("ScreenGui")
gui.Name = "SquishyFarmUI"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
do
    local ok, hui = pcall(function() return gethui and gethui() end)
    gui.Parent = (ok and typeof(hui) == "Instance") and hui or LP:WaitForChild("PlayerGui")
end

local frame = Instance.new("Frame")
frame.Size = UDim2.new(0, 240, 0, 196)
frame.Position = UDim2.new(0, 24, 0, 120)
frame.BackgroundColor3 = Color3.fromRGB(22, 22, 26)
frame.BorderSizePixel = 0
frame.Active = true
frame.Draggable = true
frame.Parent = gui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 10)
corner.Parent = frame

local stroke = Instance.new("UIStroke")
stroke.Color = Color3.fromRGB(60, 60, 70)
stroke.Transparency = 0.3
stroke.Parent = frame

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, -16, 0, 28)
title.Position = UDim2.new(0, 12, 0, 6)
title.BackgroundTransparency = 1
title.Font = Enum.Font.GothamBold
title.TextSize = 14
title.TextColor3 = Color3.fromRGB(240, 240, 245)
title.TextXAlignment = Enum.TextXAlignment.Left
title.Text = "Squishy Farm"
title.Parent = frame

local dot = Instance.new("Frame")
dot.Size = UDim2.new(0, 8, 0, 8)
dot.Position = UDim2.new(1, -22, 0, 16)
dot.BackgroundColor3 = Color3.fromRGB(120, 120, 130)
dot.BorderSizePixel = 0
dot.Parent = frame
local dotCorner = Instance.new("UICorner")
dotCorner.CornerRadius = UDim.new(1, 0)
dotCorner.Parent = dot

local function mkButton(name, text, color, y)
    local b = Instance.new("TextButton")
    b.Name = name
    b.Size = UDim2.new(1, -24, 0, 34)
    b.Position = UDim2.new(0, 12, 0, y)
    b.BackgroundColor3 = color
    b.BorderSizePixel = 0
    b.Font = Enum.Font.GothamBold
    b.TextSize = 14
    b.TextColor3 = Color3.fromRGB(255, 255, 255)
    b.Text = text
    b.Parent = frame
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 8)
    c.Parent = b
    return b
end

local startBtn = mkButton("Start", "ВКЛЮЧИТЬ", Color3.fromRGB(38, 148, 84), 40)
local stopBtn = mkButton("Stop", "ВЫКЛЮЧИТЬ", Color3.fromRGB(176, 48, 48), 80)

local status = Instance.new("TextLabel")
status.Size = UDim2.new(1, -24, 0, 66)
status.Position = UDim2.new(0, 12, 0, 122)
status.BackgroundTransparency = 1
status.Font = Enum.Font.Code
status.TextSize = 12
status.TextColor3 = Color3.fromRGB(190, 190, 200)
status.TextXAlignment = Enum.TextXAlignment.Left
status.TextYAlignment = Enum.TextYAlignment.Top
status.Text = "статус: —"
status.Parent = frame

local function running()
    local v = workspace:GetAttribute("SquishyRunId")
    return v ~= nil and v ~= "stopped"
end

local function numAttr(name)
    local v = workspace:GetAttribute(name)
    if type(v) == "number" then return v end
    return nil
end

local function refresh()
    local on = running()
    dot.BackgroundColor3 = on and Color3.fromRGB(60, 210, 120) or Color3.fromRGB(120, 120, 130)
    if on then
        local run = tostring(workspace:GetAttribute("SquishyRunId") or "")
        status.Text = string.format(
            "работает  #%s\nсломано %d  (%.1f/с)\nмонет +%s\nстойка %s • %d слотов\nпетов на цели %d",
            run:sub(-5), numAttr("SquishyBroken") or 0, numAttr("SquishyRate") or 0,
            tostring(numAttr("SquishyCoins") or 0),
            tostring(workspace:GetAttribute("SquishyStand") or "?"),
            numAttr("SquishyBooth") or 0, numAttr("SquishyPets") or 0)
        status.TextColor3 = Color3.fromRGB(190, 190, 200)
    else
        status.Text = "остановлен\n\nзапусти — и он станет\nв зону брейкаблов"
        status.TextColor3 = Color3.fromRGB(140, 140, 150)
    end
end

local function startFarm()
    local fn, err = loadstring(FARM_SRC)
    if not fn then return false, err end
    local ok, runErr = pcall(fn)
    if not ok then return false, runErr end
    return true
end

startBtn.MouseButton1Click:Connect(function()
    if running() then
        status.Text = "уже работает"
        return
    end
    local ok, err = startFarm()
    if not ok then
        status.Text = "ошибка запуска:\n" .. tostring(err)
        return
    end
    task.wait(0.4)
    refresh()
end)

stopBtn.MouseButton1Click:Connect(function()
    workspace:SetAttribute("SquishyRunId", "stopped")
    local G = getgenv and getgenv() or _G
    if G.SquishyFarm and type(G.SquishyFarm.stop) == "function" then
        pcall(G.SquishyFarm.stop)
    end
    task.wait(0.3)
    refresh()
end)

local acc = 0
RunService.Heartbeat:Connect(function(dt)
    if not gui.Parent then return end
    acc = acc + dt
    if acc < 0.5 then return end
    acc = 0
    pcall(refresh)
end)

refresh()
print("[SquishyUI] панель открыта — ВКЛЮЧИТЬ поднимает фарм, ВЫКЛЮЧИТЬ гасит")
