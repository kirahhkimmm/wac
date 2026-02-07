-- ClientAntiCheat.lua
-- Place this LocalScript in StarterPlayerScripts

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local EVENT_NAME = "AntiCheatEvent"
local remote = ReplicatedStorage:WaitForChild(EVENT_NAME)

local player = Players.LocalPlayer
local heartbeatInterval = 0.125

-- Loading screen (brief) to show UI is active
local function showLoadingScreen()
    local gui = Instance.new("ScreenGui")
    gui.Name = "AntiCheat_Loading"
    gui.ResetOnSpawn = false
    local img = Instance.new("ImageLabel")
    img.Name = "AntiCheatImage"
    img.Size = UDim2.new(0, 256, 0, 256)
    img.Position = UDim2.new(0.5, -128, 0.5, -128)
    img.BackgroundTransparency = 1
    img.Image = "rbxassetid://12345678" -- replace with your asset id
    img.Parent = gui
    gui.Parent = player:WaitForChild("PlayerGui")
    delay(2, function()
        pcall(function() gui:Destroy() end)
    end)
end

-- Detection windows / counters
local aimbotWindowStart, aimbotCount = 0, 0
local killAuraWindowStart, killAuraCount = 0, 0


-- Baseline detection: gather allowed children at startup so later additions are suspicious
local baseline = {
    PlayerGui = {},
    Backpack = {},
    PlayerScripts = {},
    Character = {},
}

local function keyFor(inst)
    return inst.Name.."|"..inst.ClassName
end

local function recordBaseline(container, map)
    if not container then return end
    for _,c in ipairs(container:GetChildren()) do
        map[keyFor(c)] = true
    end
end

local function startBaseline()
    recordBaseline(player:FindFirstChild("PlayerGui"), baseline.PlayerGui)
    recordBaseline(player:FindFirstChild("Backpack"), baseline.Backpack)
    recordBaseline(player:FindFirstChild("PlayerScripts"), baseline.PlayerScripts)
    if player.Character then
        recordBaseline(player.Character, baseline.Character)
    end
end

-- helper to report unexpected additions
local function reportAddition(area, inst)
    local reason = area.."_inject:"..inst.ClassName..":"..inst.Name
    pcall(function() remote:FireServer("clientDetect", {reason = reason, severity = 3}) end)
end

-- attach watchers after baseline is taken
local function attachWatchers()
    local pg = player:FindFirstChild("PlayerGui")
    if pg then
        pg.ChildAdded:Connect(function(child)
            if not baseline.PlayerGui[keyFor(child)] then
                reportAddition("gui", child)
            end
        end)
    end

    local bp = player:FindFirstChild("Backpack")
    if bp then
        bp.ChildAdded:Connect(function(child)
            if not baseline.Backpack[keyFor(child)] then
                reportAddition("backpack", child)
            end
        end)
    end

    local ps = player:FindFirstChild("PlayerScripts")
    if ps then
        ps.ChildAdded:Connect(function(child)
            if not baseline.PlayerScripts[keyFor(child)] then
                reportAddition("playerscripts", child)
            end
        end)
    end

    player.CharacterAdded:Connect(function(char)
        -- record existing children for this new character as baseline for this session
        baseline.Character = {}
        recordBaseline(char, baseline.Character)
        -- watch for script/folder injection into character
        char.ChildAdded:Connect(function(child)
            if not baseline.Character[keyFor(child)] then
                reportAddition("character", child)
            end
        end)
        -- detect jumps from humanoid and report to server
        local hum = char:FindFirstChildOfClass("Humanoid")
        if hum then
            hum.Jumping:Connect(function(active)
                if active then
                    pcall(function() remote:FireServer("playerJump", {t = tick()}) end)
                end
            end)
        end
    end)
end

-- bootstrap baseline once LocalPlayer is ready
spawn(function()
    -- wait for player containers
    local startTime = tick()
    while tick() - startTime < 5 do
        if player:FindFirstChild("PlayerGui") and player:FindFirstChild("Backpack") then break end
        wait(0.1)
    end
    startBaseline()
    -- show loading UI once baseline recorded
    pcall(showLoadingScreen)
    attachWatchers()
end)

-- helper: quick descendant scan to detect common ESP classes or names
local function scanForEsp()
    local pg = player:FindFirstChild("PlayerGui")
    if not pg then return end
    for _,d in ipairs(pg:GetDescendants()) do
        if d:IsA("BillboardGui") or d:IsA("SurfaceGui") or d:IsA("Highlight") then
            if not baseline.PlayerGui[keyFor(d)] then
                pcall(function() remote:FireServer("clientDetect", {reason = "esp_detect:"..d.ClassName..":"..d.Name, severity = 3}) end)
            end
        elseif d:IsA("TextLabel") or d:IsA("ImageLabel") then
            local lname = (d.Name or ""):lower()
            if lname:find("esp") or lname:find("wall") or lname:find("player") then
                if not baseline.PlayerGui[keyFor(d)] then
                    pcall(function() remote:FireServer("clientDetect", {reason = "esp_detect:"..d.ClassName..":"..d.Name, severity = 3}) end)
                end
            end
        end
    end
end

-- Aimbot detection: monitor mouse target locks to other players' Heads
local camera = workspace.CurrentCamera
local mouse = player:GetMouse()
mouse.Move:Connect(function()
    local target = mouse.Target
    if target and target.Parent then
        local targetHum = target.Parent:FindFirstChildOfClass("Humanoid")
        if targetHum and target.Parent ~= player.Character then
            local partName = target.Name:lower()
            if partName == "head" then
                local nowt = tick()
                if nowt - aimbotWindowStart > 3 then
                    aimbotWindowStart = nowt
                    aimbotCount = 0
                end
                aimbotCount = aimbotCount + 1
                if aimbotCount >= 5 then
                    -- report aimbot lock to server
                    pcall(function() remote:FireServer("aimbotLock", {target = target.Parent.Name, t = nowt}) end)
                    pcall(function() remote:FireServer("clientDetect", {reason = "aimbot_lock:"..target.Parent.Name, severity = 3}) end)
                    aimbotCount = 0
                    aimbotWindowStart = nowt
                end
            end
        end
    end
end)

-- Kill-aura heuristic: detect rapid tool activations aimed at other players
local function watchTools()
    local backpack = player:FindFirstChild("Backpack")
    local function watchTool(tool)
        if not tool or not tool:IsA("Tool") then return end
        tool.Activated:Connect(function()
            local target = mouse.Target
            if target and target.Parent then
                local targetHum = target.Parent:FindFirstChildOfClass("Humanoid")
                if targetHum and target.Parent ~= player.Character then
                    local nowt = tick()
                    if nowt - killAuraWindowStart > 3 then
                        killAuraWindowStart = nowt
                        killAuraCount = 0
                    end
                    killAuraCount = killAuraCount + 1
                    if killAuraCount >= 6 then
                        pcall(function() remote:FireServer("clientDetect", {reason = "kill_aura", severity = 3}) end)
                        killAuraCount = 0
                    end
                end
            end
        end)
    end
    if backpack then
        for _,t in ipairs(backpack:GetChildren()) do watchTool(t) end
        backpack.ChildAdded:Connect(function(t) watchTool(t) end)
    end
    -- also watch equipped tools on character
    player.CharacterAdded:Connect(function(char)
        char.ChildAdded:Connect(function(c)
            if c:IsA("Tool") then watchTool(c) end
        end)
    end)
end
watchTools()

-- periodic scans
spawn(function()
    while true do
        pcall(scanForEsp)
        wait(0.6)
    end
end)

local function vec3ToTable(v)
    return {x = v.X, y = v.Y, z = v.Z}
end

local function sendHeartbeat(char)
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum then return end
    local payload = {
        pos = hrp.Position,
        vel = hrp.Velocity,
        walkSpeed = hum.WalkSpeed,
        jumpPower = hum.JumpPower or 0,
        onGround = hum:GetState() ~= Enum.HumanoidStateType.Freefall,
        t = tick(),
    }
    remote:FireServer("heartbeat", payload)
end

local function clientDetect(reason, severity)
    remote:FireServer("clientDetect", {reason = reason, severity = severity or 1})
end

-- report shift-lock toggles so server can ignore orientation spikes
UserInputService.InputBegan:Connect(function(input, gameProcessed)
    if gameProcessed then return end
    if input.UserInputType == Enum.UserInputType.Keyboard then
        if input.KeyCode == Enum.KeyCode.LeftShift or input.KeyCode == Enum.KeyCode.RightShift then
            pcall(function()
                remote:FireServer("shiftToggle", {t = tick()})
            end)
        end
    end
end)

-- local detection (best-effort): detect obvious speed/fly
local lastPos, lastTick = nil, tick()
RunService.RenderStepped:Connect(function()
    local char = player.Character
    if not char or not char.Parent then
        lastPos = nil
        lastTick = tick()
        return
    end
    local hrp = char:FindFirstChild("HumanoidRootPart")
    local hum = char:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum then return end

    local nowt = tick()
    local dt = math.max(0.001, nowt - lastTick)
    lastTick = nowt
    if lastPos then
        local dist = (hrp.Position - lastPos).magnitude
        local speed = dist / dt
        if speed > math.max(100, hum.WalkSpeed * 3) then
            clientDetect("client_speed:"..math.floor(speed), 2)
        end
        if dist > 120 then
            clientDetect("client_teleport:"..math.floor(dist), 3)
        end
    end
    lastPos = hrp.Position
end)

-- periodic heartbeat
spawn(function()
    while true do
        local char = player.Character
        if char and char.Parent then
            pcall(sendHeartbeat, char)
        end
        wait(heartbeatInterval)
    end
end)
