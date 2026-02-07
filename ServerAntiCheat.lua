-- ServerAntiCheat.lua
-- Place this Script in ServerScriptService

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local EVENT_NAME = "AntiCheatEvent"
local remote = ReplicatedStorage:FindFirstChild(EVENT_NAME)
if not remote then
    remote = Instance.new("RemoteEvent")
    remote.Name = EVENT_NAME
    remote.Parent = ReplicatedStorage
end

local playerData = {}

local CONFIG = {
    -- thresholds
    MaxWalkSpeedFactor = 2.0, -- server allows some leeway
    AbsoluteMaxSpeed = 200,   -- studs/sec absolute fail-safe
    TeleportDelta = 100,      -- studs jump considered teleport
    SuspicionThreshold = 6,   -- accumulate before action
    KickOnThreshold = 12,
    DecayPerSecond = 0.5,
    HeartbeatInterval = 1/8,
    -- new options
    JumpGraceSeconds = 0.6,            -- allow vertical spikes within this time after a jump
    MaxAirTime = 3.0,                  -- seconds in air before potential fly suspicion
    -- fly detection tuning
    FlyVerticalSpeedLimit = 60,        -- vertical speed above this is suspicious
    HoverTimeThreshold = 1.0,          -- seconds hovering (low vertical vel) considered suspicious
    HoverVerticalTolerance = 2,        -- small vertical jitter allowed while hovering
    CFrameTeleportThreshold = 8,       -- sudden CFrame jump magnitude considered teleport/cframe exploit
    CFrameNoVelocityThreshold = 1.0,   -- low velocity while CFrame changes is suspicious
    FlySuspicionAmount = 3,
    RotationThresholdDot = 0.2,        -- orientation dot threshold (1.0 same, 0 very different)
    WalkSpeedTolerance = 6,            -- allowed difference between reported and server WalkSpeed
    RubberbandEnabled = true,
    RubberbandOffset = Vector3.new(0, 3, 0),
    WhitelistUserIds = {},
    ShiftToggleGrace = 0.8,
    SpawnGrace = 6, -- seconds after join where kicks are suppressed to avoid false positives
}

local function now() return tick() end

local function makePlayerState(player)
    playerData[player] = {
        lastPos = nil,
        lastTick = now(),
        suspicious = 0,
        warnings = 0,
        lastHealth = nil,
        lastHeartbeat = 0,
        remoteCalls = {},
        airTime = 0,
        lastOnGround = now(),
        lastCFrame = nil,
        lastJump = 0,
        jumpCount = 0,
        shiftLockIgnoreUntil = 0,
        aimbotWindowStart = 0,
        aimbotCount = 0,
        espCount = 0,
        lastEspTime = 0,
        killAuraCount = 0,
        spawnTime = now(),
        hoverCounter = 0,
    }
    player.CharacterAdded:Connect(function(char)
        local hrp = char:WaitForChild("HumanoidRootPart", 5)
        if hrp then
            playerData[player].lastPos = hrp.Position
            playerData[player].lastTick = now()
        end
    end)
end

local function addSuspicion(player, amount, reason)
    local st = playerData[player]
    if not st then return end
    -- whitelist check
    if table.find(CONFIG.WhitelistUserIds, player.UserId) then
        return
    end
    -- immediate kick for high severity reasons or explicit injections
    local lowreason = reason and tostring(reason):lower() or ""
    -- suppress immediate kicks during spawn grace period
    local inSpawnGrace = st.spawnTime and (now() - st.spawnTime) < CONFIG.SpawnGrace

    local function reasonMatches()
        return lowreason:find("inject") or lowreason:find("player_") or lowreason:find("gui") or lowreason:find("backpack") or lowreason:find("playerscripts") or lowreason:find("character") or lowreason:find("esp") or lowreason:find("aimbot") or lowreason:find("kill")
    end

    -- Immediate kick rules:
    -- - Always immediate if amount >= 5 and not in spawn grace
    -- - Immediate if amount >=3 AND reason matches strong injection/esp/aimbot patterns (but respect spawn grace)
    if not inSpawnGrace and (amount >= 5 or (amount >= 3 and reasonMatches())) then
        warn(("[AntiCheat] Immediate kick: %s (%s)"):format(player.Name, reason or "-"))
        pcall(function() player:Kick("Kicked by anti-cheat: "..(reason or "malicious activity")) end)
        return
    end

    st.suspicious = st.suspicious + amount
    warn(("[AntiCheat] %s -> +%.2f (%s) total=%.2f"):format(player.Name, amount, reason or "-", st.suspicious))
    if not inSpawnGrace and st.suspicious >= CONFIG.KickOnThreshold then
        warn("[AntiCheat] Kicking "..player.Name.." for repeated suspicious activity")
        pcall(function() player:Kick("Kicked by anti-cheat: repeated suspicious activity") end)
    elseif inSpawnGrace then
        warn(("[AntiCheat] %s in spawn grace (%.1fs left) - susp=%.2f"):format(player.Name, math.max(0, CONFIG.SpawnGrace - (now() - st.spawnTime)), st.suspicious))
    end
end

remote.OnServerEvent:Connect(function(player, action, payload)
    local st = playerData[player]
    if not st then return end
    if action == "heartbeat" then
        -- payload: {pos=Vector3, vel=Vector3, walkSpeed=number, jumpPower=number, onGround=bool, t=number}
        local nowt = now()
        local dt = math.clamp(nowt - (st.lastHeartbeat or 0), 0.001, 2)
        st.lastHeartbeat = nowt

        local char = player.Character
        if char and char.Parent then
            local hrp = char:FindFirstChild("HumanoidRootPart")
            local hum = char:FindFirstChildOfClass("Humanoid")
            if hrp and hum then
                local serverPos = hrp.Position
                local reportedPos = payload.pos or serverPos
                local displacement = (serverPos - reportedPos).magnitude
                if displacement > math.max(10, hum.WalkSpeed * 5) then
                    addSuspicion(player, 1.5, "pos_mismatch")
                    -- rubberband on big mismatch
                    if CONFIG.RubberbandEnabled and st.lastPos then
                        pcall(function()
                            if hrp and hrp.Parent then
                                hrp.CFrame = CFrame.new(st.lastPos + CONFIG.RubberbandOffset)
                                hrp.Velocity = Vector3.new()
                            end
                        end)
                    end
                end
                -- check reported velocity vs server
                local reportedVel = payload.vel or Vector3.new()
                local serverVel = hrp.Velocity
                -- separate horizontal/vertical checks
                local horizReported = Vector3.new(reportedVel.X, 0, reportedVel.Z)
                local horizServer = Vector3.new(serverVel.X, 0, serverVel.Z)
                if (horizReported - horizServer).magnitude > math.max(20, hum.WalkSpeed * 2) then
                    addSuspicion(player, 1.0, "vel_mismatch_horiz")
                end
                local vertReported = reportedVel.Y
                local vertServer = serverVel.Y
                -- ignore vertical mismatches that match recent jumps
                local timeSinceJump = nowt - (st.lastJump or 0)
                if timeSinceJump <= CONFIG.JumpGraceSeconds then
                    -- recent jump: do not penalize vertical mismatch
                else
                    if math.abs(vertReported - vertServer) > math.max(30, hum.WalkSpeed) then
                        addSuspicion(player, 0.8, "vel_mismatch_vert")
                    end
                end

                -- Fly / CFrame manipulation detection (server-side heuristics)
                -- 1) Hover detection: in-air but near-zero vertical velocity for a sustained time
                local state = hum:GetState()
                local inAir = not (state == Enum.HumanoidStateType.Landed or state == Enum.HumanoidStateType.Running or state == Enum.HumanoidStateType.Seated)
                local absVertServer = math.abs(serverVel.Y)
                if inAir then
                    if absVertServer <= CONFIG.CFrameNoVelocityThreshold and math.abs(vertReported) <= CONFIG.CFrameNoVelocityThreshold then
                        st.hoverCounter = (st.hoverCounter or 0) + dt
                    else
                        st.hoverCounter = 0
                    end
                    if (st.hoverCounter or 0) > CONFIG.HoverTimeThreshold then
                        addSuspicion(player, CONFIG.FlySuspicionAmount, "hover_fly")
                    end
                else
                    st.hoverCounter = 0
                end

                -- 2) CFrame teleport while velocity low
                if st.lastCFrame then
                    local cfdiff = (hrp.CFrame.p - st.lastCFrame.p).magnitude
                    if cfdiff > CONFIG.CFrameTeleportThreshold and serverVel.magnitude <= CONFIG.CFrameNoVelocityThreshold then
                        addSuspicion(player, CONFIG.FlySuspicionAmount, "cframe_fly")
                    end
                end

                -- reported WalkSpeed tampering
                if payload.walkSpeed and math.abs(payload.walkSpeed - hum.WalkSpeed) > CONFIG.WalkSpeedTolerance then
                    addSuspicion(player, 1.5, "walkspeed_mismatch")
                end

                -- CFrame rotation / orientation change detection
                if st.lastCFrame then
                    -- skip rotation checks if player recently toggled shift-lock
                    if nowt <= (st.shiftLockIgnoreUntil or 0) then
                        -- do nothing (ignore rotation spike during grace window)
                    else
                        local lastLook = st.lastCFrame.LookVector
                        local curLook = hrp.CFrame.LookVector
                        local dot = lastLook:Dot(curLook)
                        if dot < CONFIG.RotationThresholdDot then
                            addSuspicion(player, 1.2, "cframe_rot_change")
                        end
                    end
                end
                st.lastCFrame = hrp.CFrame
            end
        end
    elseif action == "shiftToggle" then
        -- client reported a shift-lock toggle; give a short grace window and reduce suspicion a bit
        st.shiftLockIgnoreUntil = now() + CONFIG.ShiftToggleGrace
        st.suspicious = math.max(0, st.suspicious - 0.5)
    elseif action == "playerJump" then
        -- client reports jump; update lastJump and relax suspicion slightly
        st.lastJump = now()
        st.jumpCount = (st.jumpCount or 0) + 1
        st.suspicious = math.max(0, (st.suspicious or 0) - 0.3)
    elseif action == "clientDetect" then
        addSuspicion(player, payload.severity or 1, payload.reason or "client_report")
    elseif action == "aimbotLock" then
        -- client reports repeated lock-on to head
        local nowt = now()
        if nowt - st.aimbotWindowStart > 10 then
            st.aimbotWindowStart = nowt
            st.aimbotCount = 0
        end
        st.aimbotCount = st.aimbotCount + 1
        warn("[AntiCheat] aimbotLock from "..player.Name.." -> "..tostring(st.aimbotCount))
        if st.aimbotCount >= 6 then
            addSuspicion(player, 4, "aimbot")
        end
    elseif action == "esp_detect" then
        -- client found an ESP GUI/adornment
        local nowt = now()
        if nowt - st.lastEspTime > 15 then
            st.espCount = 0
        end
        st.lastEspTime = nowt
        st.espCount = st.espCount + 1
        -- immediate kick for very new accounts
        if player.AccountAge and player.AccountAge < 7 and st.espCount >= 1 then
            addSuspicion(player, 4, "esp_newaccount")
        else
            addSuspicion(player, 3, "esp")
        end
    elseif action == "kill_aura" then
        local nowt = now()
        if nowt - st.lastEspTime > 10 then
            st.killAuraCount = 0
        end
        st.killAuraCount = st.killAuraCount + 1
        if st.killAuraCount >= 5 then
            addSuspicion(player, 3.5, "kill_aura")
        end
    elseif action == "remoteCall" then
        -- tracking remote-call rates from client for suspicious flooding
        local name = payload and payload.name
        if name then
            st.remoteCalls[name] = (st.remoteCalls[name] or 0) + 1
            if st.remoteCalls[name] > 100 then
                addSuspicion(player, 2, "remote_spam:"..name)
            end
        end
    end
end)

Players.PlayerAdded:Connect(function(player)
    makePlayerState(player)
    player.CharacterAdded:Connect(function(char)
        local hum = char:FindFirstChildOfClass("Humanoid")
        if hum then
            playerData[player].lastHealth = hum.Health
        end
    end)
end)

Players.PlayerRemoving:Connect(function(player)
    playerData[player] = nil
end)

-- Periodic server-side movement checks
local accumulator = 0
RunService.Heartbeat:Connect(function(dt)
    accumulator = accumulator + dt
    if accumulator < CONFIG.HeartbeatInterval then return end
    accumulator = 0

    for player, st in pairs(playerData) do
        local char = player.Character
        if char and char.Parent then
            local hrp = char:FindFirstChild("HumanoidRootPart")
            local hum = char:FindFirstChildOfClass("Humanoid")
            if hrp and hum then
                local nowt = now()
                local lastPos = st.lastPos
                local dt2 = math.max(0.001, nowt - (st.lastTick or nowt))
                st.lastTick = nowt
                st.lastPos = hrp.Position

                if lastPos then
                    local delta = hrp.Position - lastPos
                    local dist = delta.magnitude
                    local speed = dist / dt2
                    local horizDist = Vector3.new(delta.X, 0, delta.Z).magnitude
                    local horizSpeed = horizDist / dt2
                    local allowed = math.max(hum.WalkSpeed * CONFIG.MaxWalkSpeedFactor, 16)

                    -- Absolute speed
                    if speed > CONFIG.AbsoluteMaxSpeed then
                        addSuspicion(player, 4, "abs_speed")
                        if CONFIG.RubberbandEnabled and st.lastPos then
                            pcall(function()
                                hrp.CFrame = CFrame.new(st.lastPos + CONFIG.RubberbandOffset)
                                hrp.Velocity = Vector3.new()
                            end)
                        end
                    else
                        -- Ignore vertical-only spikes if they match recent jump
                        local isJumping = hum:GetState() == Enum.HumanoidStateType.Jumping
                        if horizSpeed > allowed then
                            addSuspicion(player, math.clamp((horizSpeed - allowed)/allowed * 2, 0.5, 3), "speed_horiz")
                        end
                        if dist > CONFIG.TeleportDelta then
                            addSuspicion(player, 3, "teleport")
                            if CONFIG.RubberbandEnabled and st.lastPos then
                                pcall(function()
                                    hrp.CFrame = CFrame.new(st.lastPos + CONFIG.RubberbandOffset)
                                    hrp.Velocity = Vector3.new()
                                end)
                            end
                        end
                        -- update air time
                        if hum:GetState() ~= Enum.HumanoidStateType.Landed and hum:GetState() ~= Enum.HumanoidStateType.Running then
                            st.airTime = st.airTime + dt2
                        else
                            st.airTime = 0
                            st.lastOnGround = nowt
                        end
                        if st.airTime > CONFIG.MaxAirTime then
                            addSuspicion(player, 2.5, "fly_suspect")
                        end
                    end
                end

                -- health checks
                if st.lastHealth and hum.Health > st.lastHealth + 50 then
                    addSuspicion(player, 2, "health_gain")
                end
                st.lastHealth = hum.Health
                -- Additional server-side fly heuristics in heartbeat loop:
                -- If player has been in-air for awhile but vertical velocity is near-zero (hover), flag.
                local state = hum:GetState()
                local inAir = not (state == Enum.HumanoidStateType.Landed or state == Enum.HumanoidStateType.Running or state == Enum.HumanoidStateType.Seated)
                if inAir then
                    local absVy = math.abs(hrp.Velocity.Y)
                    if absVy <= CONFIG.CFrameNoVelocityThreshold and st.airTime > CONFIG.HoverTimeThreshold then
                        addSuspicion(player, CONFIG.FlySuspicionAmount, "hover_fly_loop")
                    end
                end
            end
        end

        -- decay suspicion slowly
        st.suspicious = math.max(0, st.suspicious - CONFIG.DecayPerSecond * CONFIG.HeartbeatInterval)

        -- decay remote call counters gradually
        for name, cnt in pairs(st.remoteCalls) do
            st.remoteCalls[name] = math.max(0, cnt - 1)
            if st.remoteCalls[name] == 0 then st.remoteCalls[name] = nil end
        end
    end
end)

-- Lightweight API for other server scripts to report suspicious actions
local serverAPI = {}
function serverAPI.Report(player, amount, reason)
    if playerData[player] then addSuspicion(player, amount or 1, reason) end
end

return serverAPI
