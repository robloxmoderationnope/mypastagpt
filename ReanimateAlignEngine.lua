--[[
    Rephoria Engine (RPE) 2.1.0
    Single-file, client-side R6 rig, part-binding and procedural animation engine.

    This is a ModuleScript. Require it from a LocalScript, then call :Start().
    The module does not start itself on require; configure it first if needed.

    Supported rig contract: classic R6 only.
    No executor APIs, hidden-property writes, or server-replication workarounds.
    Client-created instances and constraints remain subject to Roblox ownership,
    filtering, replication and server-side game rules.

    Main API:
      :Initialize(), :Start(), :Stop(), :Restart(), :Shutdown()
      :AttachPart(part, options), :AttachParts(parts, options)
      :DetachPart(part), :DetachAllParts(), :GetAttachedParts()
      :SetAlignMode("TwoAttachment" | "OneAttachment"), :GetAlignMode()
      :SetMotorTransform(), :SetMotorAngles(), :OffsetMotor()
      :CapturePose(), :SavePose(), :ApplyPose(), :BlendPose()
      :PlayProceduralAnimation(), :StopAnimation(), :GetActiveAnimations()

    AttachPart expects an R6 slot in options.slot/options.rigPart unless the
    BasePart name maps unambiguously to a slot (e.g. "Right Arm" -> "RightArm").
    One binding may occupy each FakeRig slot at a time.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local localPlayer = Players.LocalPlayer
assert(localPlayer, "Rephoria Engine must be required from a client LocalScript")

local VERSION = "2.1.0"
local IDENTITY = CFrame.identity

local ERROR_CODES = table.freeze({
    INVALID_PART = "INVALID_PART",
    ALREADY_ATTACHED = "ALREADY_ATTACHED",
    SLOT_OCCUPIED = "SLOT_OCCUPIED",
    ENGINE_NOT_RUNNING = "ENGINE_NOT_RUNNING",
    INVALID_RIG = "INVALID_RIG",
    MISSING_MOTOR = "MISSING_MOTOR",
    RESOURCE_DESTROYED = "RESOURCE_DESTROYED",
    INVALID_ARGUMENT = "INVALID_ARGUMENT",
    NOT_ATTACHED = "NOT_ATTACHED",
    NOT_FOUND = "NOT_FOUND",
    UNSUPPORTED_API = "UNSUPPORTED_API",
})

local DEFAULT_CONFIG = {
    autoRespawn = true,
    waitTimeout = 10,

    rig = {
        name = "RephoriaFakeRig",
        parentToCharacter = true,
        rootSize = Vector3.new(2, 2, 1),
        torsoSize = Vector3.new(2, 2, 1),
        headSize = Vector3.new(2, 1, 1),
        limbSize = Vector3.new(1, 2, 1),
        hiddenTransparency = 0.99,
        invisibleTransparency = 1,
        rootToTorsoOffset = nil,
        limbColorFromBodyColors = true,
        fallbackColor = Color3.fromRGB(204, 163, 132),
    },

    align = {
        mode = "TwoAttachment",
        rigidityEnabled = false,
        reactionForceEnabled = false,
        reactionTorqueEnabled = false,
        applyAtCenterOfMass = true,
        -- Tunable starting points, not universal physical constants. For
        -- heavier assemblies increase force/torque gradually and profile them.
        maxForce = 50000,
        maxTorque = 50000,
        maxVelocity = 80,
        maxAngularVelocity = 40,
        responsiveness = 35,
        allowAnchoredTargets = true,
        allowCharacterTargets = true,
        rejectFullyTransparent = true,
        targetProperties = {
            Anchored = false,
            Massless = true,
            CanCollide = false,
        },
    },

    tools = {
        enabled = true,
        parentToBackpack = true,
        tooltipPrefix = "Select a part for Rephoria ",
        names = { "LeftArm", "RightArm", "LeftLeg", "RightLeg", "Torso", "Head" },
    },

    animations = {
        enabled = true,
        fadeTime = 0.12,
        idleAltChance = 0.10,
        walkReferenceSpeed = 14.5,
        locomotionInterval = 0.12,
        tracks = {
            Idle     = { id = "180435571", priority = Enum.AnimationPriority.Idle,     looped = true },
            IdleAlt  = { id = "180435792", priority = Enum.AnimationPriority.Idle,     looped = true },
            Walk     = { id = "180426354", priority = Enum.AnimationPriority.Movement, looped = true },
            Jump     = { id = "125750702", priority = Enum.AnimationPriority.Action,   looped = false },
            Fall     = { id = "180436148", priority = Enum.AnimationPriority.Movement, looped = true },
            Climb    = { id = "180436334", priority = Enum.AnimationPriority.Movement, looped = true },
            Swim     = { id = "180426354", priority = Enum.AnimationPriority.Movement, looped = true },
            SwimIdle = { id = "180435571", priority = Enum.AnimationPriority.Movement, looped = true },
            Sit      = { id = "178130996", priority = Enum.AnimationPriority.Action,   looped = true },
        },
    },

    motorControl = {
        enabled = true,
        defaultMode = "override",
        defaultWeight = 1,
        defaultDuration = 0,
        easingStyle = Enum.EasingStyle.Quad,
        easingDirection = Enum.EasingDirection.Out,
    },

    mirror = {
        enabled = false,
        copyToolPose = true,
        rootTranslationLimit = 0.65,
    },

    debug = {
        printStatus = true,
        warnOnAnimationLoadFailure = true,
    },
}

local JOINT_FOR_SLOT = {
    Torso = "RootJoint",
    Head = "Neck",
    RightArm = "Right Shoulder",
    LeftArm = "Left Shoulder",
    RightLeg = "Right Hip",
    LeftLeg = "Left Hip",
}

local SLOT_ALIASES = {
    Torso = "Torso",
    Root = "Torso",
    RootJoint = "Torso",
    Head = "Head",
    Neck = "Head",
    RightArm = "RightArm",
    RightShoulder = "RightArm",
    ["Right Arm"] = "RightArm",
    ["Right Shoulder"] = "RightArm",
    LeftArm = "LeftArm",
    LeftShoulder = "LeftArm",
    ["Left Arm"] = "LeftArm",
    ["Left Shoulder"] = "LeftArm",
    RightLeg = "RightLeg",
    RightHip = "RightLeg",
    ["Right Leg"] = "RightLeg",
    ["Right Hip"] = "RightLeg",
    LeftLeg = "LeftLeg",
    LeftHip = "LeftLeg",
    ["Left Leg"] = "LeftLeg",
    ["Left Hip"] = "LeftLeg",
}

local PART_NAME_TO_SLOT = {
    ["Torso"] = "Torso",
    ["Head"] = "Head",
    ["Right Arm"] = "RightArm",
    ["Left Arm"] = "LeftArm",
    ["Right Leg"] = "RightLeg",
    ["Left Leg"] = "LeftLeg",
}

local SLOT_ORDER = { "Torso", "Head", "RightArm", "LeftArm", "RightLeg", "LeftLeg" }
local MOTOR_ORDER = { "RootJoint", "Neck", "Right Shoulder", "Left Shoulder", "Right Hip", "Left Hip" }

local REQUIRED_MOTOR_PARTS = {
    RootJoint = { "HumanoidRootPart", "Torso" },
    Neck = { "Torso", "Head" },
    ["Right Shoulder"] = { "Torso", "Right Arm" },
    ["Left Shoulder"] = { "Torso", "Left Arm" },
    ["Right Hip"] = { "Torso", "Right Leg" },
    ["Left Hip"] = { "Torso", "Left Leg" },
}

local MOTOR_ALIASES = {
    Root = "RootJoint", Torso = "RootJoint", RootJoint = "RootJoint",
    Head = "Neck", Neck = "Neck",
    RightArm = "Right Shoulder", RightShoulder = "Right Shoulder",
    ["Right Shoulder"] = "Right Shoulder",
    LeftArm = "Left Shoulder", LeftShoulder = "Left Shoulder",
    ["Left Shoulder"] = "Left Shoulder",
    RightLeg = "Right Hip", RightHip = "Right Hip", ["Right Hip"] = "Right Hip",
    LeftLeg = "Left Hip", LeftHip = "Left Hip", ["Left Hip"] = "Left Hip",
}

local function deepCopy(value)
    if type(value) ~= "table" then
        return value
    end
    local copy = {}
    for key, child in pairs(value) do
        copy[key] = deepCopy(child)
    end
    return copy
end

local function makeError(code, message)
    return { code = code, message = message }
end

local function fail(code, message)
    return false, makeError(code, message)
end

local function isBasePart(value)
    return typeof(value) == "Instance" and value:IsA("BasePart")
end

local function isCFrame(value)
    return typeof(value) == "CFrame"
end

local function normalizeAnimationId(id)
    local value = tostring(id or ""):gsub("%s+", "")
    value = value:gsub("^rbxassetid://", "")
    if value == "" or not value:match("^%d+$") then
        return nil
    end
    return value
end

local function countKeys(dictionary)
    local count = 0
    for _ in pairs(dictionary) do
        count += 1
    end
    return count
end

local function copyMap(source)
    local result = {}
    for key, value in pairs(source) do
        result[key] = value
    end
    return result
end

local Engine = {}
Engine.__index = Engine

function Engine.new(options)
    local config = deepCopy(DEFAULT_CONFIG)
    if type(options) == "table" then
        for key, value in pairs(options) do
            if type(value) == "table" and type(config[key]) == "table" then
                for childKey, childValue in pairs(value) do
                    config[key][childKey] = deepCopy(childValue)
                end
            else
                config[key] = deepCopy(value)
            end
        end
    end

    local self = setmetatable({
        version = VERSION,
        player = localPlayer,
        character = nil,
        config = config,
        errorCodes = ERROR_CODES,

        _state = "stopped",
        _status = "Not initialized",
        _started = false,
        _shutdown = false,
        _generation = 0,

        _character = nil,
        _humanoid = nil,
        _rig = nil,
        _fakeRootPart = nil,
        _fakeTorso = nil,
        _fakeHead = nil,
        _rootWeld = nil,
        _animationController = nil,
        _animator = nil,
        _parts = {},
        _motors = {},
        _motorDefaults = {},

        _bindings = {},
        _bindingsBySlot = {},
        _constraints = {},
        _tools = {},
        _toolConnections = {},
        _connections = {},
        _schedulerConnection = nil,
        _characterConnection = nil,
        _humanoidDiedConnection = nil,
        _rigConnections = {},
        _rigRecoveryPending = false,

        _nativeTracks = {},
        _nativeAnimations = {},
        _externalTracks = {},
        _defaultTrackName = nil,
        _autoLocomotion = true,
        _locomotionAccumulator = 0,

        _layers = {},
        _orderedLayers = {},
        _layerOrder = 0,
        _animationCounter = 0,
        _proceduralAnimations = {},
        _lastApplied = {},
        _poseLibrary = {},

        _playerMirrorEnabled = false,
        _sourceMotors = nil,
        _mirrorConnections = {},
        _toolHoldAlpha = 0,

        _warnings = {},
    }, Engine)

    return self
end

-- Core / resource ownership -------------------------------------------------

function Engine:_SetStatus(message)
    self._status = tostring(message)
    if self.config.debug.printStatus then
        print("[RephoriaEngine] " .. self._status)
    end
end

function Engine:_Warn(message)
    table.insert(self._warnings, tostring(message))
    warn("[RephoriaEngine] " .. tostring(message))
end

function Engine:_Connect(signal, callback)
    local connection = signal:Connect(callback)
    self._connections[connection] = true
    return connection
end

function Engine:_Disconnect(connection)
    if connection then
        connection:Disconnect()
        self._connections[connection] = nil
    end
end

function Engine:_DisconnectAll()
    for connection in pairs(self._connections) do
        connection:Disconnect()
        self._connections[connection] = nil
    end
    self._schedulerConnection = nil
    self._characterConnection = nil
    self._humanoidDiedConnection = nil
    table.clear(self._toolConnections)
    table.clear(self._mirrorConnections)
    table.clear(self._rigConnections)
end

function Engine:_DestroyOwned(instance)
    if instance and instance.Parent then
        instance:Destroy()
    end
end

function Engine:GetConfig()
    return deepCopy(self.config)
end

function Engine:Configure(path, value)
    if self._started then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Configure is only available while the engine is stopped")
    end

    if type(path) == "table" then
        for key, nextValue in pairs(path) do
            if self.config[key] == nil then
                return fail(ERROR_CODES.INVALID_ARGUMENT, "Unknown configuration section: " .. tostring(key))
            end
            if type(self.config[key]) == "table" and type(nextValue) == "table" then
                for childKey, childValue in pairs(nextValue) do
                    self.config[key][childKey] = deepCopy(childValue)
                end
            else
                self.config[key] = deepCopy(nextValue)
            end
        end
        return true
    end

    if type(path) ~= "string" or path == "" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Configure expects a dotted path or a table")
    end

    local cursor = self.config
    local keys = {}
    for key in path:gmatch("[^%.]+") do
        table.insert(keys, key)
    end
    for index = 1, #keys - 1 do
        cursor = cursor[keys[index]]
        if type(cursor) ~= "table" then
            return fail(ERROR_CODES.INVALID_ARGUMENT, "Invalid configuration path: " .. path)
        end
    end
    if #keys == 0 then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Configuration path is empty")
    end
    local schemaCursor = DEFAULT_CONFIG
    for index = 1, #keys - 1 do
        schemaCursor = type(schemaCursor) == "table" and schemaCursor[keys[index]] or nil
    end
    local leaf = keys[#keys]
    local knownLeaf = type(schemaCursor) == "table" and schemaCursor[leaf] ~= nil
    if path == "rig.rootToTorsoOffset" then
        knownLeaf = true
    end
    if not knownLeaf then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Unknown configuration path: " .. path)
    end
    cursor[leaf] = value
    return true
end

function Engine:GetStatus()
    return self._status
end

function Engine:GetCharacter()
    return self._character
end

function Engine:GetHumanoid()
    return self._humanoid
end

function Engine:GetRootPart()
    return self._character and self._character:FindFirstChild("HumanoidRootPart") or nil
end

function Engine:GetRig()
    return self._rig
end

function Engine:GetAnimator()
    return self._animator
end

function Engine:IsReady()
    return self._started and self._state == "running"
        and self._character ~= nil and self._character.Parent ~= nil
        and self._humanoid ~= nil and self._humanoid.Parent ~= nil
        and self._rig ~= nil and self._rig.Parent ~= nil
        and self._animator ~= nil and self._animator.Parent ~= nil
        and self._fakeTorso ~= nil and self._fakeTorso.Parent ~= nil
end

function Engine:IsR6Character(model)
    model = model or self._character or localPlayer.Character
    if not model or not model:IsA("Model") then
        return false, "Character model is missing"
    end

    local humanoid = model:FindFirstChildOfClass("Humanoid")
    if not humanoid then
        return false, "Character has no Humanoid"
    end
    if humanoid.RigType ~= Enum.HumanoidRigType.R6 then
        return false, "R6 only: Humanoid.RigType is " .. tostring(humanoid.RigType)
    end

    local bodyParts = {}
    for _, name in ipairs({ "HumanoidRootPart", "Torso", "Head", "Right Arm", "Left Arm", "Right Leg", "Left Leg" }) do
        local part = model:FindFirstChild(name)
        if not isBasePart(part) then
            return false, "R6 body part is missing or invalid: " .. name
        end
        bodyParts[name] = part
    end

    local foundMotors = {}
    for _, descendant in ipairs(model:GetDescendants()) do
        if descendant:IsA("Motor6D") and REQUIRED_MOTOR_PARTS[descendant.Name] then
            local expected = REQUIRED_MOTOR_PARTS[descendant.Name]
            if descendant.Part0 == bodyParts[expected[1]] and descendant.Part1 == bodyParts[expected[2]] then
                foundMotors[descendant.Name] = descendant
            end
        end
    end

    for motorName in pairs(REQUIRED_MOTOR_PARTS) do
        if not foundMotors[motorName] then
            return false, "Required R6 Motor6D is missing or has invalid endpoints: " .. motorName
        end
    end
    return true
end

function Engine:_WaitForCharacter(timeout, requestedModel)
    local deadline = os.clock() + math.max(0, tonumber(timeout) or self.config.waitTimeout)
    local model = requestedModel or localPlayer.Character
    while not model and os.clock() < deadline do
        task.wait(0.05)
        model = localPlayer.Character
    end
    if not model then
        return nil, makeError(ERROR_CODES.INVALID_RIG, "LocalPlayer.Character did not appear before timeout")
    end

    local function waitChild(parent, name)
        if not parent then
            return nil
        end
        local remaining = math.max(0, deadline - os.clock())
        return parent:FindFirstChild(name) or parent:WaitForChild(name, remaining)
    end

    local humanoid = waitChild(model, "Humanoid")
    if not humanoid then
        return nil, makeError(ERROR_CODES.INVALID_RIG, "Humanoid did not load before timeout")
    end
    for _, name in ipairs({ "HumanoidRootPart", "Torso", "Head", "Right Arm", "Left Arm", "Right Leg", "Left Leg" }) do
        if not waitChild(model, name) then
            return nil, makeError(ERROR_CODES.INVALID_RIG, "R6 body part did not load: " .. name)
        end
    end
    for motorName, endpoints in pairs(REQUIRED_MOTOR_PARTS) do
        local parent = endpoints[1] == "HumanoidRootPart" and model:FindFirstChild("HumanoidRootPart") or model:FindFirstChild("Torso")
        if not waitChild(parent, motorName) then
            return nil, makeError(ERROR_CODES.INVALID_RIG, "R6 Motor6D did not load: " .. motorName)
        end
    end

    local valid, reason = self:IsR6Character(model)
    if not valid then
        return nil, makeError(ERROR_CODES.INVALID_RIG, reason)
    end
    return model
end

-- Rig Management -----------------------------------------------------------

function Engine:_GetMotorByName(model, motorName)
    if not model then
        return nil
    end
    for _, descendant in ipairs(model:GetDescendants()) do
        if descendant:IsA("Motor6D") and descendant.Name == motorName then
            return descendant
        end
    end
    return nil
end

function Engine:_GetRootToTorsoOffset(rootPart)
    if isCFrame(self.config.rig.rootToTorsoOffset) then
        return self.config.rig.rootToTorsoOffset
    end

    local rootJoint = self:_GetMotorByName(self._character, "RootJoint")
    if rootJoint and rootJoint.Part0 == rootPart then
        -- Neutral R6 joint placement: Part1 = Part0 * C0 * inverse(C1).
        return rootJoint.C0 * rootJoint.C1:Inverse()
    end
    local torso = self._character and self._character:FindFirstChild("Torso")
    if isBasePart(torso) then
        return rootPart.CFrame:ToObjectSpace(torso.CFrame)
    end
    return CFrame.new(0, 1, 0)
end

function Engine:_MakeRigPart(name, size, frame, parent, transparency)
    local part = Instance.new("Part")
    part.Name = name
    part.Size = size
    part.CFrame = frame
    part.Transparency = transparency
    part.LocalTransparencyModifier = transparency
    part.CanCollide = false
    part.CanTouch = false
    part.CanQuery = false
    part.Massless = true
    part.CastShadow = false
    part.TopSurface = Enum.SurfaceType.Smooth
    part.BottomSurface = Enum.SurfaceType.Smooth
    part.Material = Enum.Material.SmoothPlastic
    part.Parent = parent
    return part
end

function Engine:_HasIntactRig()
    if not self._rig or not self._rig.Parent or not self._fakeRootPart or not self._fakeRootPart.Parent
        or not self._fakeRootPart:IsDescendantOf(self._rig)
        or not self._fakeTorso or not self._fakeTorso.Parent or not self._fakeHead or not self._fakeHead.Parent
        or not self._rootWeld or not self._rootWeld.Parent
        or not self._animationController or not self._animationController.Parent
        or not self._animationController:IsDescendantOf(self._rig)
        or not self._animator or not self._animator.Parent or not self._animator:IsDescendantOf(self._rig) then
        return false
    end

    local expectedParts = {
        Torso = self._fakeTorso,
        Head = self._fakeHead,
        RightArm = self._parts.RightArm,
        LeftArm = self._parts.LeftArm,
        RightLeg = self._parts.RightLeg,
        LeftLeg = self._parts.LeftLeg,
    }
    for slot, part in pairs(expectedParts) do
        if not part or not part.Parent or not part:IsDescendantOf(self._rig) then
            return false
        end
        local motorName = JOINT_FOR_SLOT[slot]
        local motor = self._motors[motorName]
        if not motor or not motor.Parent then
            return false
        end
        local expectedPart0 = slot == "Torso" and self._fakeRootPart or self._fakeTorso
        if motor.Part0 ~= expectedPart0 or motor.Part1 ~= part then
            return false
        end
    end

    return self._rootWeld.Part0 == self:GetRootPart()
        and self._rootWeld.Part1 == self._fakeRootPart
end

function Engine:_WatchRigIntegrity()
    local rig = self._rig
    if not rig then
        return
    end
    for _, connection in ipairs(self._rigConnections) do
        self:_Disconnect(connection)
    end
    table.clear(self._rigConnections)

    local function scheduleCheck()
        task.defer(function()
            if self._rig ~= rig or not self._started or self._shutdown or self._state ~= "running" then
                return
            end
            if not self:_HasIntactRig() then
                self:_RecoverRig(rig)
            end
        end)
    end

    table.insert(self._rigConnections, self:_Connect(rig.DescendantRemoving, function(descendant)
        if descendant:IsA("BasePart") or descendant:IsA("Motor6D")
            or descendant:IsA("Animator") or descendant:IsA("AnimationController") then
            scheduleCheck()
        end
    end))
    table.insert(self._rigConnections, self:_Connect(rig.AncestryChanged, function(_, parent)
        if parent == nil then
            scheduleCheck()
        end
    end))
end

function Engine:_RecoverRig(damagedRig)
    if self._rigRecoveryPending or not self._started or self._shutdown
        or self._state ~= "running" or self._rig ~= damagedRig then
        return
    end
    if self:_HasIntactRig() then
        return
    end

    self._rigRecoveryPending = true
    self._generation += 1
    local generation = self._generation
    local character = self._character or localPlayer.Character
    local resumeMirror = self._playerMirrorEnabled
    local resumeLocomotion = self._autoLocomotion

    task.spawn(function()
        if not self._started or self._shutdown or self._generation ~= generation then
            self._rigRecoveryPending = false
            return
        end
        self._state = "recovering"
        self:_SetStatus("FakeRig structure changed; rebuilding owned rig resources")
        self:_CleanupCharacterResources()

        local model = localPlayer.Character or character
        local ok, result = self:_InitializeCharacter(model, self.config.waitTimeout, generation)
        if self._generation ~= generation or not self._started or self._shutdown then
            self._rigRecoveryPending = false
            return
        end
        if not ok then
            self:_CleanupCharacterResources()
            self._state = "waiting_for_respawn"
            self:_Warn("FakeRig recovery failed: " .. tostring(result.message))
            self._rigRecoveryPending = false
            return
        end

        self._state = "running"
        self._autoLocomotion = resumeLocomotion
        self._locomotionAccumulator = 0
        self:LoadDefaultAnimations()
        self:_ConnectHumanoidDeath()
        if self.config.tools.enabled then
            self:CreateSelectionTools()
        end
        if resumeMirror then
            local mirrorOk, mirrorError = self:StartPlayerMirror()
            if not mirrorOk then
                self:_Warn("Player Mirror could not resume after rig recovery: " .. tostring(mirrorError.message))
            end
        end
        self:_SetStatus("FakeRig recovered; previous part bindings were detached")
        self._rigRecoveryPending = false
    end)
end

function Engine:_EnsureRig()
    local valid, reason = self:IsR6Character(self._character)
    if not valid then
        return nil, makeError(ERROR_CODES.INVALID_RIG, reason)
    end

    local rootJoint = self._motors.RootJoint
    if self._rig and self._rig.Parent and self._fakeRootPart and self._fakeTorso
        and self._fakeRootPart.Parent and self._fakeTorso.Parent
        and self._rootWeld and self._rootWeld.Parent
        and rootJoint and rootJoint.Parent and rootJoint.Part0 == self._fakeRootPart
        and rootJoint.Part1 == self._fakeTorso
        and self._animationController and self._animationController.Parent
        and self._animator and self._animator.Parent then
        return self._rig
    end

    if self._rig then
        self:DetachAllParts()
        self:StopAnimations(0)
        self:_DestroyDefaultTracks()
        for track, record in pairs(self._externalTracks) do
            self:_Disconnect(record.destroyConnection)
            if track then
                track:Destroy()
            end
            if record.animation and record.animation.Parent then
                record.animation:Destroy()
            end
            self._externalTracks[track] = nil
        end
        self:_DestroyRig()
    end

    local playerRoot = self:GetRootPart()
    if not playerRoot then
        return nil, makeError(ERROR_CODES.INVALID_RIG, "HumanoidRootPart is missing")
    end

    local rig = Instance.new("Model")
    rig.Name = self.config.rig.name
    rig.Parent = self.config.rig.parentToCharacter and self._character or workspace

    local rootToTorso = self:_GetRootToTorsoOffset(playerRoot)
    local fakeRoot = self:_MakeRigPart(
        "HumanoidRootPart", self.config.rig.rootSize,
        playerRoot.CFrame, rig, self.config.rig.invisibleTransparency
    )
    local fakeTorso = self:_MakeRigPart(
        "Torso", self.config.rig.torsoSize,
        playerRoot.CFrame * rootToTorso, rig, self.config.rig.invisibleTransparency
    )

    local rootWeld = Instance.new("Weld")
    rootWeld.Name = "RPE_RootWeld"
    rootWeld.Part0 = playerRoot
    rootWeld.Part1 = fakeRoot
    rootWeld.C0 = IDENTITY
    rootWeld.C1 = IDENTITY
    rootWeld.Parent = playerRoot

    local rootMotor = Instance.new("Motor6D")
    rootMotor.Name = "RootJoint"
    rootMotor.Part0 = fakeRoot
    rootMotor.Part1 = fakeTorso
    rootMotor.C0 = rootToTorso
    rootMotor.C1 = IDENTITY
    rootMotor.Transform = IDENTITY
    rootMotor.Parent = fakeRoot

    local controller = Instance.new("AnimationController")
    controller.Name = "AnimationController"
    controller.Parent = rig

    local animator = Instance.new("Animator")
    animator.Name = "Animator"
    animator.Parent = controller

    self._rig = rig
    self._fakeRootPart = fakeRoot
    self._fakeTorso = fakeTorso
    self._rootWeld = rootWeld
    self._animationController = controller
    self._animator = animator
    self._parts = { Torso = fakeTorso }
    self._motors = { RootJoint = rootMotor }

    return rig
end

function Engine:_GetLimbColor(side)
    if self.config.rig.limbColorFromBodyColors then
        local bodyColors = self._character and self._character:FindFirstChildOfClass("BodyColors")
        if bodyColors then
            local color = side == "Left" and bodyColors.LeftArmColor3 or bodyColors.RightArmColor3
            if typeof(color) == "Color3" then
                return color
            end
        end
    end

    local head = self._character and self._character:FindFirstChild("Head")
    if isBasePart(head) then
        return head.Color
    end
    return self.config.rig.fallbackColor
end

function Engine:_EnsureLimb(slot)
    if slot ~= "RightArm" and slot ~= "LeftArm" and slot ~= "RightLeg" and slot ~= "LeftLeg" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Unknown R6 limb slot: " .. tostring(slot))
    end
    local rig, rigError = self:_EnsureRig()
    if not rig then
        return nil, rigError
    end

    local existingPart = self._parts[slot]
    local jointName = JOINT_FOR_SLOT[slot]
    local existingMotor = self._motors[jointName]
    if existingPart and existingPart.Parent and existingMotor and existingMotor.Parent then
        return existingPart, existingMotor
    end

    local names = {
        RightArm = { "Right Arm", "Right", CFrame.new(1, 0.5, 0) * CFrame.Angles(0, math.rad(90), 0), CFrame.new(-0.5, 0.5, 0) * CFrame.Angles(0, math.rad(90), 0) },
        LeftArm = { "Left Arm", "Left", CFrame.new(-1, 0.5, 0) * CFrame.Angles(0, math.rad(-90), 0), CFrame.new(0.5, 0.5, 0) * CFrame.Angles(0, math.rad(-90), 0) },
        RightLeg = { "Right Leg", "Right", CFrame.new(1, -1, 0) * CFrame.Angles(0, math.rad(90), 0), CFrame.new(0.5, 1, 0) * CFrame.Angles(0, math.rad(90), 0) },
        LeftLeg = { "Left Leg", "Left", CFrame.new(-1, -1, 0) * CFrame.Angles(0, math.rad(-90), 0), CFrame.new(-0.5, 1, 0) * CFrame.Angles(0, math.rad(-90), 0) },
    }
    local data = names[slot]
    local fakePart = existingPart and existingPart.Parent and existingPart or self:_MakeRigPart(
        data[1], self.config.rig.limbSize, self._fakeTorso.CFrame,
        rig, self.config.rig.hiddenTransparency
    )
    fakePart.Color = self:_GetLimbColor(data[2])

    if existingMotor and existingMotor.Parent then
        existingMotor:Destroy()
    end
    local motor = Instance.new("Motor6D")
    motor.Name = jointName
    motor.Part0 = self._fakeTorso
    motor.Part1 = fakePart
    motor.C0 = data[3]
    motor.C1 = data[4]
    motor.Transform = IDENTITY
    motor.Parent = self._fakeTorso

    self._parts[slot] = fakePart
    self._motors[jointName] = motor
    return fakePart, motor
end

function Engine:_EnsureHead()
    local rig, rigError = self:_EnsureRig()
    if not rig then
        return nil, rigError
    end
    if self._fakeHead and self._fakeHead.Parent and self._motors.Neck and self._motors.Neck.Parent then
        return self._fakeHead, self._motors.Neck
    end

    local head = self._fakeHead and self._fakeHead.Parent and self._fakeHead or self:_MakeRigPart(
        "Head", self.config.rig.headSize,
        self._fakeTorso.CFrame * CFrame.new(0, 1.5, 0),
        rig, self.config.rig.invisibleTransparency
    )
    local sourceHead = self._character and self._character:FindFirstChild("Head")
    if isBasePart(sourceHead) then
        head.Color = sourceHead.Color
    end

    local oldNeck = self._motors.Neck
    if oldNeck and oldNeck.Parent then
        oldNeck:Destroy()
    end
    local neck = Instance.new("Motor6D")
    neck.Name = "Neck"
    neck.Part0 = self._fakeTorso
    neck.Part1 = head
    neck.C0 = CFrame.new(0, 1, 0)
    neck.C1 = CFrame.new(0, -0.5, 0)
    neck.Transform = IDENTITY
    neck.Parent = self._fakeTorso

    self._fakeHead = head
    self._parts.Head = head
    self._motors.Neck = neck
    return head, neck
end

function Engine:_EnsureAllParts()
    local rig, rigError = self:_EnsureRig()
    if not rig then
        return false, rigError
    end
    for _, slot in ipairs({ "RightArm", "LeftArm", "RightLeg", "LeftLeg" }) do
        local part, motorError = self:_EnsureLimb(slot)
        if not part then
            return false, motorError
        end
    end
    local head, headError = self:_EnsureHead()
    if not head then
        return false, headError
    end

    for _, motorName in ipairs(MOTOR_ORDER) do
        local motor = self._motors[motorName]
        if motor and not self._motorDefaults[motorName] then
            self._motorDefaults[motorName] = {
                C0 = motor.C0,
                C1 = motor.C1,
                Enabled = motor.Enabled,
            }
        end
    end
    self:_WatchRigIntegrity()
    return true
end

function Engine:EnsureRig()
    return self:_EnsureRig()
end

function Engine:EnsureLimb(name)
    local slot = SLOT_ALIASES[name] or name
    local part, motorOrError = self:_EnsureLimb(slot)
    if not part then
        return nil, motorOrError
    end
    return part, motorOrError
end

function Engine:EnsureHead()
    return self:_EnsureHead()
end

function Engine:EnsureAllParts()
    return self:_EnsureAllParts()
end

function Engine:_DestroyRig()
    for _, connection in ipairs(self._rigConnections) do
        self:_Disconnect(connection)
    end
    table.clear(self._rigConnections)
    if self._rig then
        self._rig:Destroy()
    end
    if self._rootWeld then
        self._rootWeld:Destroy()
    end
    self._rig = nil
    self._fakeRootPart = nil
    self._fakeTorso = nil
    self._fakeHead = nil
    self._rootWeld = nil
    self._animationController = nil
    self._animator = nil
    self._parts = {}
    self._motors = {}
    self._motorDefaults = {}
    table.clear(self._lastApplied)
end

-- Constraint Manager / Part Binding ---------------------------------------

function Engine:_GetRigPartForSlot(slot)
    if slot == "Torso" then
        return self._fakeTorso
    elseif slot == "Head" then
        return self._fakeHead
    end
    return self._parts[slot]
end

function Engine:_NormalizeSlot(slot, part)
    local normalized = slot and (SLOT_ALIASES[slot] or (JOINT_FOR_SLOT[slot] and slot)) or nil
    if normalized then
        return normalized
    end
    if part and PART_NAME_TO_SLOT[part.Name] then
        return PART_NAME_TO_SLOT[part.Name]
    end
    return nil
end

local TARGET_PART_PROPERTIES = {
    Anchored = "boolean",
    Massless = "boolean",
    CanCollide = "boolean",
    CanTouch = "boolean",
    CanQuery = "boolean",
}

local function isFiniteNumber(value)
    return type(value) == "number" and value == value
        and value > -math.huge and value < math.huge
end

local function validNonNegativeNumber(value)
    return isFiniteNumber(value) and value >= 0
end

function Engine:_ResolveAlignSettings(options)
    local settings = copyMap(self.config.align)
    for key, value in pairs(options.align or {}) do
        settings[key] = value
    end

    if settings.mode ~= "TwoAttachment" and settings.mode ~= "OneAttachment" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT,
            "align.mode must be 'TwoAttachment' or 'OneAttachment'")
    end

    local boolKeys = {
        "rigidityEnabled", "reactionForceEnabled", "reactionTorqueEnabled",
        "applyAtCenterOfMass", "allowAnchoredTargets", "allowCharacterTargets",
        "rejectFullyTransparent",
    }
    for _, key in ipairs(boolKeys) do
        if settings[key] ~= nil and type(settings[key]) ~= "boolean" then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "align." .. key .. " must be a boolean")
        end
    end

    for _, key in ipairs({ "maxForce", "maxTorque", "maxVelocity", "maxAngularVelocity", "responsiveness" }) do
        if settings[key] ~= nil and not validNonNegativeNumber(settings[key]) then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "align." .. key .. " must be a non-negative number")
        end
    end
    if settings.responsiveness ~= nil
        and (settings.responsiveness < 5 or settings.responsiveness > 200) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT,
            "align.responsiveness must be between 5 and 200")
    end

    return settings
end

function Engine:_TrackConstraint(constraint)
    self._constraints[constraint] = true
    return constraint
end

function Engine:_UntrackConstraint(constraint)
    self._constraints[constraint] = nil
end

function Engine:_DestroyBindingResources(binding, restoreProperties)
    if binding.destroyConnection then
        self:_Disconnect(binding.destroyConnection)
        binding.destroyConnection = nil
    end
    if binding.ancestryConnection then
        self:_Disconnect(binding.ancestryConnection)
        binding.ancestryConnection = nil
    end
    for _, connection in ipairs(binding.resourceConnections or {}) do
        self:_Disconnect(connection)
    end
    binding.resourceConnections = {}

    for _, constraint in ipairs(binding.constraints) do
        self:_UntrackConstraint(constraint)
        if constraint.Parent then
            constraint:Destroy()
        end
    end
    for _, attachment in ipairs(binding.attachments) do
        if attachment.Parent then
            attachment:Destroy()
        end
    end

    local target = binding.part
    if restoreProperties and target and binding.originalProperties then
        for property, oldValue in pairs(binding.originalProperties) do
            -- Cleanup must continue even if the target begins destruction while
            -- a property is being restored.
            pcall(function()
                target[property] = oldValue
            end)
        end
    end
end

function Engine:_DetachBinding(part, restoreProperties)
    local binding = self._bindings[part]
    if not binding then
        return false
    end

    self._bindings[part] = nil
    if self._bindingsBySlot[binding.slot] == binding then
        self._bindingsBySlot[binding.slot] = nil
    end
    self:_DestroyBindingResources(binding, restoreProperties ~= false)
    self:_SetStatus("Detached " .. part.Name .. " from FakeRig." .. binding.slot)
    return true
end

function Engine:_ValidatePartBinding(part, options)
    if not isBasePart(part) then
        return nil, makeError(ERROR_CODES.INVALID_PART, "AttachPart expects a BasePart Instance")
    end
    if not part.Parent then
        return nil, makeError(ERROR_CODES.RESOURCE_DESTROYED, "The BasePart has no parent and may have been destroyed")
    end
    if not self:IsReady() then
        return nil, makeError(ERROR_CODES.ENGINE_NOT_RUNNING, "Call :Start() before attaching parts")
    end
    if self._bindings[part] then
        return nil, makeError(ERROR_CODES.ALREADY_ATTACHED, "This BasePart is already registered")
    end
    if self._character and part:IsDescendantOf(self._character) then
        return nil, makeError(ERROR_CODES.INVALID_PART, "Parts belonging to the local character cannot be attached as targets")
    end
    if self._rig and part:IsDescendantOf(self._rig) then
        return nil, makeError(ERROR_CODES.INVALID_PART, "FakeRig-owned parts cannot be registered as external targets")
    end

    local humanoidModel = part:FindFirstAncestorOfClass("Model")
    local targetHumanoid = humanoidModel and humanoidModel:FindFirstChildOfClass("Humanoid")
    if targetHumanoid and not self.config.align.allowCharacterTargets then
        return nil, makeError(ERROR_CODES.INVALID_PART, "Character targets are disabled by align.allowCharacterTargets")
    end
    if self.config.align.rejectFullyTransparent and part.Transparency >= 1 then
        return nil, makeError(ERROR_CODES.INVALID_PART, "Fully transparent BaseParts are not selectable targets")
    end

    local slot = self:_NormalizeSlot(options.slot or options.rigPart, part)
    if not slot then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT,
            "Cannot infer an R6 slot from " .. part.Name .. "; pass options.slot (for example {slot = 'RightArm'})")
    end
    if self._bindingsBySlot[slot] then
        return nil, makeError(ERROR_CODES.SLOT_OCCUPIED, "FakeRig slot " .. slot .. " already has a registered target")
    end

    if options.align ~= nil and type(options.align) ~= "table" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "options.align must be a table")
    end
    if options.enabled ~= nil and type(options.enabled) ~= "boolean" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "options.enabled must be a boolean")
    end
    if options.modifyTargetProperties ~= nil and type(options.modifyTargetProperties) ~= "boolean" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "options.modifyTargetProperties must be a boolean")
    end

    local settings, settingsError = self:_ResolveAlignSettings(options)
    if not settings then
        return nil, settingsError
    end
    if part.Anchored and not settings.allowAnchoredTargets then
        return nil, makeError(ERROR_CODES.INVALID_PART, "Anchored targets are disabled by align.allowAnchoredTargets")
    end

    local targetOffset = options.targetAttachmentCFrame
    local rigOffset = options.rigAttachmentCFrame or options.limbAttachmentCFrame
    if targetOffset ~= nil and not isCFrame(targetOffset) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "targetAttachmentCFrame must be a CFrame")
    end
    if rigOffset ~= nil and not isCFrame(rigOffset) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "rigAttachmentCFrame must be a CFrame")
    end

    local modifyTargetProperties = options.modifyTargetProperties ~= false
    if modifyTargetProperties then
        if settings.targetProperties ~= nil and type(settings.targetProperties) ~= "table" then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "align.targetProperties must be a table")
        end
        for property, value in pairs(settings.targetProperties or {}) do
            local expectedType = TARGET_PART_PROPERTIES[property]
            if not expectedType or type(value) ~= expectedType then
                return nil, makeError(ERROR_CODES.INVALID_ARGUMENT,
                    "Unsupported target property or value: " .. tostring(property))
            end
        end
    end

    return {
        slot = slot,
        settings = settings,
        mode = settings.mode,
        targetOffset = targetOffset or IDENTITY,
        rigOffset = rigOffset or IDENTITY,
        modifyTargetProperties = modifyTargetProperties,
        enabled = options.enabled ~= false,
    }
end

function Engine:_CreateBindingResources(part, rigPart, prepared)
    local slot = prepared.slot
    local settings = prepared.settings
    local mode = prepared.mode or settings.mode or "TwoAttachment"

    local targetAttachment = Instance.new("Attachment")
    targetAttachment.Name = "RPE_TargetAttachment_" .. slot
    targetAttachment.CFrame = prepared.targetOffset
    targetAttachment.Parent = part

    local rigAttachment
    if mode == "TwoAttachment" then
        rigAttachment = Instance.new("Attachment")
        rigAttachment.Name = "RPE_RigAttachment_" .. slot
        rigAttachment.CFrame = prepared.rigOffset
        rigAttachment.Parent = rigPart
    end

    local alignPosition = Instance.new("AlignPosition")
    alignPosition.Name = "RPE_AlignPosition_" .. slot
    alignPosition.Mode = mode == "OneAttachment"
        and Enum.PositionAlignmentMode.OneAttachment
        or Enum.PositionAlignmentMode.TwoAttachment
    alignPosition.Attachment0 = targetAttachment
    alignPosition.Attachment1 = rigAttachment
    alignPosition.RigidityEnabled = settings.rigidityEnabled
    alignPosition.ReactionForceEnabled = settings.reactionForceEnabled
    alignPosition.ApplyAtCenterOfMass = settings.applyAtCenterOfMass
    alignPosition.MaxForce = settings.maxForce
    alignPosition.MaxVelocity = settings.maxVelocity
    alignPosition.Responsiveness = settings.responsiveness
    if mode == "OneAttachment" then
        local initialGoal = rigPart.CFrame * prepared.rigOffset
        alignPosition.Position = initialGoal.Position
    end
    alignPosition.Enabled = prepared.enabled
    alignPosition.Parent = rigPart

    local alignOrientation = Instance.new("AlignOrientation")
    alignOrientation.Name = "RPE_AlignOrientation_" .. slot
    alignOrientation.Mode = mode == "OneAttachment"
        and Enum.OrientationAlignmentMode.OneAttachment
        or Enum.OrientationAlignmentMode.TwoAttachment
    alignOrientation.Attachment0 = targetAttachment
    alignOrientation.Attachment1 = rigAttachment
    alignOrientation.RigidityEnabled = settings.rigidityEnabled
    alignOrientation.ReactionTorqueEnabled = settings.reactionTorqueEnabled
    alignOrientation.MaxTorque = settings.maxTorque
    alignOrientation.MaxAngularVelocity = settings.maxAngularVelocity
    alignOrientation.Responsiveness = settings.responsiveness
    if mode == "OneAttachment" then
        local initialGoal = rigPart.CFrame * prepared.rigOffset
        alignOrientation.CFrame = initialGoal.Rotation
    end
    alignOrientation.Enabled = prepared.enabled
    alignOrientation.Parent = rigPart

    self:_TrackConstraint(alignPosition)
    self:_TrackConstraint(alignOrientation)

    local attachments = { targetAttachment }
    if rigAttachment then
        table.insert(attachments, rigAttachment)
    end
    return {
        mode = mode,
        attachments = attachments,
        targetAttachment = targetAttachment,
        rigAttachment = rigAttachment,
        alignPosition = alignPosition,
        alignOrientation = alignOrientation,
        constraints = { alignPosition, alignOrientation },
    }
end

function Engine:_DestroyUnregisteredBindingResources(resources)
    for _, constraint in ipairs(resources.constraints) do
        self:_UntrackConstraint(constraint)
        if constraint.Parent then
            constraint:Destroy()
        end
    end
    for _, attachment in ipairs(resources.attachments) do
        if attachment.Parent then
            attachment:Destroy()
        end
    end
end

function Engine:_ApplyBindingTargetProperties(part, prepared)
    local originalProperties = {}
    local targetProperties = {}
    if not prepared.modifyTargetProperties then
        return originalProperties, targetProperties
    end

    for property, value in pairs(prepared.settings.targetProperties or {}) do
        originalProperties[property] = part[property]
        targetProperties[property] = value
    end

    local applied = {}
    for property, newValue in pairs(targetProperties) do
        local ok, propertyError = pcall(function()
            part[property] = newValue
        end)
        if not ok then
            for appliedProperty in pairs(applied) do
                pcall(function()
                    part[appliedProperty] = originalProperties[appliedProperty]
                end)
            end
            return nil, nil, makeError(ERROR_CODES.INVALID_PART,
                "Could not set target property " .. property .. ": " .. tostring(propertyError))
        end
        applied[property] = true
    end
    return originalProperties, targetProperties
end

function Engine:_WatchBindingResources(part, binding)
    binding.destroyConnection = self:_Connect(part.Destroying, function()
        -- Destroying fires while the object is being removed. Do not write its
        -- saved properties back to an object whose lifetime is ending.
        self:_DetachBinding(part, false)
    end)
    binding.ancestryConnection = self:_Connect(part.AncestryChanged, function(_, parent)
        if parent == nil then
            task.defer(function()
                if self._bindings[part] == binding and part.Parent == nil then
                    self:_DetachBinding(part, true)
                end
            end)
        end
    end)

    self:_WatchBindingOwnedResources(part, binding)
end

function Engine:_WatchBindingOwnedResources(part, binding)
    for _, connection in ipairs(binding.resourceConnections or {}) do
        self:_Disconnect(connection)
    end
    binding.resourceConnections = {}

    local function handleOwnedResourceDestroyed()
        task.defer(function()
            if self._bindings[part] == binding then
                self:_DetachBinding(part, true)
            end
        end)
    end
    for _, resource in ipairs(binding.constraints) do
        table.insert(binding.resourceConnections,
            self:_Connect(resource.Destroying, handleOwnedResourceDestroyed))
    end
    for _, resource in ipairs(binding.attachments) do
        table.insert(binding.resourceConnections,
            self:_Connect(resource.Destroying, handleOwnedResourceDestroyed))
    end
end

function Engine:AttachPart(part, options)
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end

    local prepared, validationError = self:_ValidatePartBinding(part, options)
    if not prepared then
        return false, validationError
    end

    local ready, rigError = self:_EnsureAllParts()
    if not ready then
        return false, rigError
    end
    local rigPart = self:_GetRigPartForSlot(prepared.slot)
    if not rigPart or not rigPart.Parent then
        return fail(ERROR_CODES.INVALID_RIG, "FakeRig slot could not be created: " .. prepared.slot)
    end

    local resources = self:_CreateBindingResources(part, rigPart, prepared)
    local originalProperties, targetProperties, propertyError = self:_ApplyBindingTargetProperties(part, prepared)
    if not originalProperties then
        self:_DestroyUnregisteredBindingResources(resources)
        return false, propertyError
    end

    local savedSettings = copyMap(prepared.settings)
    savedSettings.targetProperties = copyMap(prepared.settings.targetProperties or {})
    local binding = {
        part = part,
        slot = prepared.slot,
        rigPart = rigPart,
        mode = resources.mode,
        attachments = resources.attachments,
        targetOffset = prepared.targetOffset,
        rigOffset = prepared.rigOffset,
        targetAttachment = resources.targetAttachment,
        rigAttachment = resources.rigAttachment,
        alignPosition = resources.alignPosition,
        alignOrientation = resources.alignOrientation,
        constraints = resources.constraints,
        originalProperties = originalProperties,
        targetProperties = targetProperties,
        settings = savedSettings,
        modifyTargetProperties = prepared.modifyTargetProperties,
        enabled = prepared.enabled,
    }

    self._bindings[part] = binding
    self._bindingsBySlot[prepared.slot] = binding
    self:_WatchBindingResources(part, binding)

    self:_SetStatus("Attached " .. part.Name .. " to FakeRig." .. prepared.slot)
    return true, self:GetPartBinding(part)
end

function Engine:AttachParts(parts, options)
    if type(parts) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "AttachParts expects an array of BasePart Instances")
    end
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    if options.byPart ~= nil and type(options.byPart) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options.byPart must be a table")
    end
    if options.slotByPart ~= nil and type(options.slotByPart) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options.slotByPart must be a table")
    end
    if options.atomic ~= nil and type(options.atomic) ~= "boolean" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options.atomic must be a boolean")
    end

    local commonOptions = copyMap(options)
    commonOptions.byPart = nil
    commonOptions.slotByPart = nil
    commonOptions.atomic = nil

    local results = {}
    local attached = {}
    local allOk = true
    for index, part in ipairs(parts) do
        local itemOptions = copyMap(commonOptions)
        local specific = options.byPart and options.byPart[part]
        if specific ~= nil then
            if type(specific) ~= "table" then
                local errorValue = makeError(ERROR_CODES.INVALID_ARGUMENT,
                    "options.byPart entries must be option tables")
                results[index] = { part = part, ok = false, result = errorValue }
                allOk = false
                if options.atomic then
                    for _, addedPart in ipairs(attached) do
                        self:DetachPart(addedPart)
                    end
                    break
                end
                continue
            end
            for key, value in pairs(specific) do
                itemOptions[key] = value
            end
        end
        if options.slotByPart and options.slotByPart[part] then
            itemOptions.slot = options.slotByPart[part]
        end

        local ok, result = self:AttachPart(part, itemOptions)
        results[index] = { part = part, ok = ok, result = result }
        if ok then
            table.insert(attached, part)
        else
            allOk = false
            if options.atomic then
                for _, addedPart in ipairs(attached) do
                    self:DetachPart(addedPart)
                end
                break
            end
        end
    end
    return allOk, results
end

function Engine:DetachPart(part)
    if not isBasePart(part) then
        return fail(ERROR_CODES.INVALID_PART, "DetachPart expects a BasePart Instance")
    end
    if not self._bindings[part] then
        return fail(ERROR_CODES.NOT_ATTACHED, "This BasePart is not registered")
    end
    self:_DetachBinding(part, true)
    return true
end

function Engine:DetachAllParts()
    local parts = {}
    for part in pairs(self._bindings) do
        table.insert(parts, part)
    end
    for _, part in ipairs(parts) do
        self:_DetachBinding(part, true)
    end
    return true, #parts
end

function Engine:GetAttachedParts()
    local parts = {}
    for part in pairs(self._bindings) do
        if part.Parent then
            table.insert(parts, part)
        end
    end
    table.sort(parts, function(a, b)
        return a:GetFullName() < b:GetFullName()
    end)
    return parts
end

function Engine:GetPartBinding(part)
    local binding = self._bindings[part]
    if not binding then
        return nil
    end
    return {
        part = binding.part,
        slot = binding.slot,
        rigPart = binding.rigPart,
        targetAttachment = binding.targetAttachment,
        rigAttachment = binding.rigAttachment,
        alignPosition = binding.alignPosition,
        alignOrientation = binding.alignOrientation,
        enabled = binding.enabled,
        mode = binding.mode,
        state = (not binding.part.Parent or not binding.rigPart.Parent
            or not binding.alignPosition.Parent or not binding.alignOrientation.Parent)
            and "degraded" or (binding.enabled and "active" or "disabled"),
        targetOffset = binding.targetOffset,
        rigOffset = binding.rigOffset,
        attachmentCount = #binding.attachments,
        targetProperties = copyMap(binding.targetProperties),
    }
end

function Engine:GetActiveConstraints()
    local result = {}
    for constraint in pairs(self._constraints) do
        if constraint.Parent and constraint.Enabled then
            table.insert(result, constraint)
        end
    end
    return result
end

-- OneAttachment goals are world-space targets. Position is a Vector3 while
-- AlignOrientation.CFrame contributes orientation only in OneAttachment mode.
-- The rigPart frame is cached once per frame for every binding using that part.
function Engine:_UpdateBindingGoals()
    local rigFrames = {}
    local staleParts = nil

    for part, binding in pairs(self._bindings) do
        if not part.Parent or not binding.rigPart or not binding.rigPart.Parent
            or not binding.alignPosition.Parent or not binding.alignOrientation.Parent
            or not binding.targetAttachment.Parent then
            staleParts = staleParts or {}
            table.insert(staleParts, part)
            continue
        end

        if binding.enabled and binding.mode == "OneAttachment" then
            local rigPart = binding.rigPart
            local rigFrame = rigFrames[rigPart]
            if not rigFrame then
                rigFrame = rigPart.CFrame
                rigFrames[rigPart] = rigFrame
            end
            local goal = rigFrame * binding.rigOffset
            binding.alignPosition.Position = goal.Position
            binding.alignOrientation.CFrame = goal.Rotation
        end
    end

    if staleParts then
        for _, part in ipairs(staleParts) do
            self:_DetachBinding(part, part.Parent ~= nil)
        end
    end
end

-- Rebuilds the owned constraint set synchronously. Existing bindings remain
-- registered in the same slot and retain their target-property snapshots.
function Engine:SetAlignMode(mode)
    if mode ~= "TwoAttachment" and mode ~= "OneAttachment" then
        return fail(ERROR_CODES.INVALID_ARGUMENT,
            "mode must be 'TwoAttachment' or 'OneAttachment'")
    end
    if self.config.align.mode == mode then
        return true, mode
    end

    local staged = {}
    for part, binding in pairs(self._bindings) do
        if not part.Parent or not binding.rigPart or not binding.rigPart.Parent then
            for _, item in ipairs(staged) do
                self:_DestroyUnregisteredBindingResources(item.resources)
            end
            return fail(ERROR_CODES.RESOURCE_DESTROYED,
                "Cannot change align mode while a binding resource is missing")
        end
        local settings = copyMap(binding.settings)
        settings.mode = mode
        local resources = self:_CreateBindingResources(part, binding.rigPart, {
            slot = binding.slot,
            settings = settings,
            mode = mode,
            targetOffset = binding.targetOffset,
            rigOffset = binding.rigOffset,
            enabled = binding.enabled,
        })
        table.insert(staged, { part = part, binding = binding, resources = resources, settings = settings })
    end

    self.config.align.mode = mode
    for _, item in ipairs(staged) do
        local binding = item.binding
        for _, connection in ipairs(binding.resourceConnections or {}) do
            self:_Disconnect(connection)
        end
        for _, constraint in ipairs(binding.constraints) do
            self:_UntrackConstraint(constraint)
            if constraint.Parent then constraint:Destroy() end
        end
        for _, attachment in ipairs(binding.attachments) do
            if attachment.Parent then attachment:Destroy() end
        end

        local resources = item.resources
        binding.mode = mode
        binding.settings = item.settings
        binding.attachments = resources.attachments
        binding.targetAttachment = resources.targetAttachment
        binding.rigAttachment = resources.rigAttachment
        binding.alignPosition = resources.alignPosition
        binding.alignOrientation = resources.alignOrientation
        binding.constraints = resources.constraints
        self:_WatchBindingOwnedResources(item.part, binding)
    end

    self:_SetStatus("Alignment mode changed to " .. mode)
    return true, mode
end

function Engine:GetAlignMode()
    return self.config.align.mode
end

function Engine:SetBindingEnabled(part, enabled)
    if not isBasePart(part) then
        return fail(ERROR_CODES.INVALID_PART, "SetBindingEnabled expects a BasePart Instance")
    end
    if type(enabled) ~= "boolean" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "enabled must be a boolean")
    end
    local binding = self._bindings[part]
    if not binding then
        return fail(ERROR_CODES.NOT_ATTACHED, "This BasePart is not registered")
    end
    if not binding.alignPosition.Parent or not binding.alignOrientation.Parent then
        return fail(ERROR_CODES.RESOURCE_DESTROYED, "One or more alignment constraints were destroyed")
    end
    binding.enabled = enabled
    binding.alignPosition.Enabled = enabled
    binding.alignOrientation.Enabled = enabled
    if enabled and binding.mode == "OneAttachment" then
        local goal = binding.rigPart.CFrame * binding.rigOffset
        binding.alignPosition.Position = goal.Position
        binding.alignOrientation.CFrame = goal.Rotation
    end
    return true
end

function Engine:Detach(partOrSlot)
    if isBasePart(partOrSlot) then
        return self:DetachPart(partOrSlot)
    end
    local slot = SLOT_ALIASES[partOrSlot] or partOrSlot
    local binding = self._bindingsBySlot[slot]
    if not binding then
        return fail(ERROR_CODES.NOT_ATTACHED, "No binding occupies FakeRig slot " .. tostring(partOrSlot))
    end
    return self:DetachPart(binding.part)
end

function Engine:DetachAll()
    return self:DetachAllParts()
end

function Engine:Attach(slot, target, targetAttachmentCFrame, rigAttachmentCFrame, overrides)
    local normalized = self:_NormalizeSlot(slot)
    if not normalized then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Unknown FakeRig slot: " .. tostring(slot))
    end
    if not isBasePart(target) then
        return fail(ERROR_CODES.INVALID_PART, "Attach expects a BasePart target")
    end
    if type(overrides) ~= "table" and overrides ~= nil then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "align overrides must be a table")
    end
    if targetAttachmentCFrame ~= nil and not isCFrame(targetAttachmentCFrame) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "targetAttachmentCFrame must be a CFrame")
    end
    if rigAttachmentCFrame ~= nil and not isCFrame(rigAttachmentCFrame) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "rigAttachmentCFrame must be a CFrame")
    end
    if not self:IsReady() then
        return fail(ERROR_CODES.ENGINE_NOT_RUNNING, "Call :Start() before attaching parts")
    end
    if not target.Parent or (self._character and target:IsDescendantOf(self._character))
        or (self._rig and target:IsDescendantOf(self._rig)) then
        return fail(ERROR_CODES.INVALID_PART, "Target must be a live BasePart outside this FakeRig and character")
    end
    if target.Transparency >= 1 and self.config.align.rejectFullyTransparent then
        return fail(ERROR_CODES.INVALID_PART, "Fully transparent BaseParts are not selectable targets")
    end

    local settings, settingsError = self:_ResolveAlignSettings({ align = overrides or {} })
    if not settings then
        return false, settingsError
    end
    if target.Anchored and not settings.allowAnchoredTargets then
        return fail(ERROR_CODES.INVALID_PART, "Anchored targets are disabled by align.allowAnchoredTargets")
    end

    local oldBinding = self._bindingsBySlot[normalized]
    local currentBinding = self._bindings[target]
    if currentBinding and currentBinding ~= oldBinding then
        return fail(ERROR_CODES.ALREADY_ATTACHED, "This BasePart is already registered in another FakeRig slot")
    end
    if oldBinding and oldBinding.part == target then
        return true, self:GetPartBinding(target)
    end

    local oldOptions
    if oldBinding then
        oldOptions = {
            slot = normalized,
            targetAttachmentCFrame = oldBinding.targetOffset,
            rigAttachmentCFrame = oldBinding.rigOffset,
            align = copyMap(oldBinding.settings or settings),
            modifyTargetProperties = oldBinding.modifyTargetProperties,
            enabled = oldBinding.enabled,
        }
        self:DetachPart(oldBinding.part)
    end

    local ok, result = self:AttachPart(target, {
        slot = normalized,
        targetAttachmentCFrame = targetAttachmentCFrame,
        rigAttachmentCFrame = rigAttachmentCFrame,
        align = overrides,
    })
    if not ok and oldBinding and oldBinding.part.Parent and not self._bindingsBySlot[normalized] then
        self:AttachPart(oldBinding.part, oldOptions)
    end
    return ok, result
end

function Engine:AttachByName(slot, targetName, recursive)
    if type(targetName) ~= "string" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "targetName must be a string")
    end
    local target = workspace:FindFirstChild(targetName, recursive == true)
    if not isBasePart(target) then
        return fail(ERROR_CODES.INVALID_PART, "Workspace BasePart was not found: " .. targetName)
    end
    return self:Attach(slot, target)
end

function Engine:AttachToMouseTarget(slot, options)
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    local target = options.target or self:PickPartFromMouse(options.maxDistance)
    if not isBasePart(target) then
        return fail(ERROR_CODES.INVALID_PART, "No selectable BasePart was found under the mouse cursor")
    end
    return self:Attach(slot, target,
        options.targetAttachmentCFrame,
        options.rigAttachmentCFrame or options.limbAttachmentCFrame,
        options.align)
end

function Engine:AttachMany(mapping, options)
    if type(mapping) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "AttachMany expects a slot-to-BasePart table")
    end
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    local results = {}
    local allOk = true
    for slot, target in pairs(mapping) do
        local itemOptions = options
        local ok, result = self:Attach(slot, target,
            itemOptions.targetAttachmentCFrame,
            itemOptions.rigAttachmentCFrame or itemOptions.limbAttachmentCFrame,
            itemOptions.align)
        results[slot] = { ok = ok, result = result }
        if not ok then
            allOk = false
        end
    end
    return allOk, results
end

function Engine:SetAlignOffsets(slot, targetOffset, rigOffset)
    local normalized = SLOT_ALIASES[slot] or slot
    local binding = self._bindingsBySlot[normalized]
    if not binding then
        return fail(ERROR_CODES.NOT_ATTACHED, "No binding occupies FakeRig slot " .. tostring(slot))
    end
    if targetOffset ~= nil and not isCFrame(targetOffset) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "targetOffset must be a CFrame")
    end
    if rigOffset ~= nil and not isCFrame(rigOffset) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "rigOffset must be a CFrame")
    end
    if targetOffset then binding.targetAttachment.CFrame = targetOffset end
    if rigOffset then binding.rigAttachment.CFrame = rigOffset end
    return true, self:GetPartBinding(binding.part)
end

function Engine:SetAlignProperties(slot, properties)
    local normalized = SLOT_ALIASES[slot] or slot
    local binding = self._bindingsBySlot[normalized]
    if not binding then
        return fail(ERROR_CODES.NOT_ATTACHED, "No binding occupies FakeRig slot " .. tostring(slot))
    end
    if type(properties) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "properties must be a table")
    end

    local propertyTypes = {
        Enabled = "boolean", RigidityEnabled = "boolean", ReactionForceEnabled = "boolean",
        ReactionTorqueEnabled = "boolean", ApplyAtCenterOfMass = "boolean",
        MaxForce = "number", MaxVelocity = "number", MaxTorque = "number",
        MaxAngularVelocity = "number", Responsiveness = "number",
    }
    for property, value in pairs(properties) do
        local expectedType = propertyTypes[property]
        if not expectedType then
            return fail(ERROR_CODES.INVALID_ARGUMENT, "Unsupported alignment property: " .. tostring(property))
        end
        if expectedType == "boolean" and type(value) ~= "boolean" then
            return fail(ERROR_CODES.INVALID_ARGUMENT, property .. " must be a boolean")
        end
        if expectedType == "number" and not validNonNegativeNumber(value) then
            return fail(ERROR_CODES.INVALID_ARGUMENT, property .. " must be a non-negative number")
        end
    end

    local positionProperties = {
        Enabled = true, RigidityEnabled = true, ReactionForceEnabled = true,
        ApplyAtCenterOfMass = true, MaxForce = true, MaxVelocity = true,
        Responsiveness = true,
    }
    local orientationProperties = {
        Enabled = true, RigidityEnabled = true, ReactionTorqueEnabled = true,
        MaxTorque = true, MaxAngularVelocity = true, Responsiveness = true,
    }

    for property, value in pairs(properties) do
        local assigned = false
        if positionProperties[property] then
            binding.alignPosition[property] = value
            assigned = true
        end
        if orientationProperties[property] then
            binding.alignOrientation[property] = value
            assigned = true
        end
        assert(assigned, "Validated alignment property has no target")
    end

    binding.enabled = binding.alignPosition.Enabled and binding.alignOrientation.Enabled
    return true, self:GetPartBinding(binding.part)
end

function Engine:GetAttachedTargets()
    local targets = {}
    for slot, binding in pairs(self._bindingsBySlot) do
        if binding.part.Parent then
            targets[slot] = binding.part
        end
    end
    return targets
end

-- Tool picker --------------------------------------------------------------

local function rayPartDistance(origin, direction, part, maxDistance)
    local frame = part.CFrame
    local localOrigin = frame:PointToObjectSpace(origin)
    local localDirection = frame:VectorToObjectSpace(direction)
    local half = part.Size * 0.5
    local tMin, tMax = -math.huge, math.huge
    local axes = {
        { localOrigin.X, localDirection.X, half.X },
        { localOrigin.Y, localDirection.Y, half.Y },
        { localOrigin.Z, localDirection.Z, half.Z },
    }

    for _, axis in ipairs(axes) do
        local originAxis, directionAxis, halfAxis = axis[1], axis[2], axis[3]
        if math.abs(directionAxis) < 1e-8 then
            if originAxis < -halfAxis or originAxis > halfAxis then
                return nil
            end
        else
            local near = (-halfAxis - originAxis) / directionAxis
            local far = (halfAxis - originAxis) / directionAxis
            if near > far then
                near, far = far, near
            end
            tMin = math.max(tMin, near)
            tMax = math.min(tMax, far)
            if tMin > tMax then
                return nil
            end
        end
    end

    if tMax < 0 then
        return nil
    end
    local distance = tMin >= 0 and tMin or tMax
    return distance <= maxDistance and distance or nil
end

function Engine:PickPartFromMouse(maxDistance)
    local mouse = localPlayer:GetMouse()
    local function selectable(part)
        return isBasePart(part)
            and part.Parent ~= nil
            and part:IsDescendantOf(workspace)
            and not (self._character and part:IsDescendantOf(self._character))
            and not (self._rig and part:IsDescendantOf(self._rig))
            and part.Transparency < 1
    end

    local selected = mouse.Target
    if selectable(selected) then
        return selected
    end

    local unitRay = mouse.UnitRay
    if not unitRay or unitRay.Direction.Magnitude < 1e-6 then
        return nil
    end
    local direction = unitRay.Direction.Unit
    local distanceLimit = math.clamp(tonumber(maxDistance) or 512, 1, 2048)

    -- Use Roblox's raycast first. If it misses or hits a filtered part, retain
    -- the original engine's OBB fallback so CanQuery=false parts can still be
    -- selected by the no-GUI Tool picker. This scan runs only on activation.
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = { self._character, self._rig }
    params.IgnoreWater = true
    local hit = workspace:Raycast(unitRay.Origin, direction * distanceLimit, params)
    if hit and selectable(hit.Instance) then
        return hit.Instance
    end

    local nearest, nearestDistance = nil, distanceLimit
    for _, descendant in ipairs(workspace:GetDescendants()) do
        if selectable(descendant) then
            local distance = rayPartDistance(unitRay.Origin, direction, descendant, nearestDistance)
            if distance and distance < nearestDistance then
                nearest = descendant
                nearestDistance = distance
            end
        end
    end
    return nearest
end

function Engine:RemoveSelectionTools()
    for _, connection in ipairs(self._toolConnections) do
        self:_Disconnect(connection)
    end
    table.clear(self._toolConnections)

    for _, tool in ipairs(self._tools) do
        if tool.Parent then
            tool:Destroy()
        end
    end
    table.clear(self._tools)

    return true
end

function Engine:CreateSelectionTools()
    if not self.config.tools.enabled then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Selection tools are disabled in config")
    end
    if not self:IsReady() then
        return fail(ERROR_CODES.ENGINE_NOT_RUNNING, "Call :Start() before creating selection tools")
    end

    if type(self.config.tools.names) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "tools.names must be an array")
    end
    if type(self.config.tools.tooltipPrefix) ~= "string" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "tools.tooltipPrefix must be a string")
    end
    self:RemoveSelectionTools()
    local backpack = self.config.tools.parentToBackpack and localPlayer:FindFirstChildOfClass("Backpack") or nil
    local container = backpack or self._character

    for _, slotName in ipairs(self.config.tools.names) do
        local slot = self:_NormalizeSlot(slotName)
        if slot then
            local tool = Instance.new("Tool")
            tool.Name = slotName
            tool.ToolTip = self.config.tools.tooltipPrefix .. slotName
            tool.RequiresHandle = false
            tool.CanBeDropped = false
            tool:SetAttribute("RPESelectionTool", true)
            tool:SetAttribute("RPEPartSlot", slot)
            tool.Parent = container

            local connection = self:_Connect(tool.Activated, function()
                if not self:IsReady() then
                    return
                end
                local target = self:PickPartFromMouse()
                if not target then
                    self:_SetStatus("No valid BasePart under cursor for " .. slot)
                    return
                end
                local ok, result = self:Attach(slot, target)
                if not ok then
                    self:_SetStatus("Attach " .. slot .. " failed: " .. tostring(result.message))
                end
            end)
            table.insert(self._toolConnections, connection)
            table.insert(self._tools, tool)
        end
    end

    self:_SetStatus("Created " .. tostring(#self._tools) .. " selection tools")
    return true, #self._tools
end

-- Motor Controller / Blend Controller -------------------------------------

function Engine:_ResolveMotorName(nameOrMotor)
    if typeof(nameOrMotor) == "Instance" and nameOrMotor:IsA("Motor6D") then
        for name, motor in pairs(self._motors) do
            if motor == nameOrMotor then
                return name
            end
        end
        return nil
    end
    if type(nameOrMotor) ~= "string" then
        return nil
    end
    return MOTOR_ALIASES[nameOrMotor] or nameOrMotor
end

function Engine:GetMotor(nameOrMotor)
    local name = self:_ResolveMotorName(nameOrMotor)
    return name and self._motors[name] or nil
end

function Engine:GetMotors()
    return copyMap(self._motors)
end

function Engine:GetMotorNames()
    local result = {}
    for _, name in ipairs(MOTOR_ORDER) do
        if self._motors[name] then
            table.insert(result, name)
        end
    end
    return result
end

function Engine:GetMotorPose(nameOrMotor)
    local motor = self:GetMotor(nameOrMotor)
    if not motor then
        return nil, makeError(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found: " .. tostring(nameOrMotor))
    end
    return {
        Name = motor.Name,
        Transform = motor.Transform,
        C0 = motor.C0,
        C1 = motor.C1,
        Enabled = motor.Enabled,
    }
end

function Engine:GetMotorWorldCFrame(nameOrMotor)
    local motor = self:GetMotor(nameOrMotor)
    if not motor or not motor.Part0 or not motor.Part1 then
        return nil, makeError(ERROR_CODES.MISSING_MOTOR, "Motor6D or one of its connected parts is missing")
    end
    -- Motor6D equation: Part1 = Part0 * C0 * Transform * inverse(C1).
    return motor.Part0.CFrame * motor.C0 * motor.Transform * motor.C1:Inverse()
end

function Engine:SetMotorWorldCFrame(nameOrMotor, worldCFrame, options)
    local motor = self:GetMotor(nameOrMotor)
    if not motor or not motor.Part0 or not motor.Part1 then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D or one of its connected parts is missing")
    end
    if not isCFrame(worldCFrame) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "worldCFrame must be a CFrame")
    end
    local transform = motor.C0:Inverse()
        * motor.Part0.CFrame:ToObjectSpace(worldCFrame)
        * motor.C1
    return self:SetMotorTransform(nameOrMotor, transform, options)
end

function Engine:GetMotorAngles(nameOrMotor, degrees)
    local motor = self:GetMotor(nameOrMotor)
    if not motor then
        return nil, makeError(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found: " .. tostring(nameOrMotor))
    end
    local x, y, z = motor.Transform:ToOrientation()
    if degrees ~= false then
        return math.deg(x), math.deg(y), math.deg(z)
    end
    return x, y, z
end

local VALID_MOTOR_MODES = {
    override = true,
    add = true,
    pre = true,
    replace = true,
}

local function resolveEasingStyle(value, fallback)
    if typeof(value) == "EnumItem" and value.EnumType == Enum.EasingStyle then
        return value
    end
    if type(value) == "string" and Enum.EasingStyle[value] then
        return Enum.EasingStyle[value]
    end
    return fallback or Enum.EasingStyle.Quad
end

local function resolveEasingDirection(value, fallback)
    if typeof(value) == "EnumItem" and value.EnumType == Enum.EasingDirection then
        return value
    end
    if type(value) == "string" and Enum.EasingDirection[value] then
        return Enum.EasingDirection[value]
    end
    return fallback or Enum.EasingDirection.Out
end

local function easeAlpha(alpha, style, direction)
    return TweenService:GetValue(math.clamp(alpha, 0, 1), style, direction)
end

function Engine:_SortLayers()
    local ordered = {}
    for _, layer in pairs(self._layers) do
        if layer.enabled ~= false then
            table.insert(ordered, layer)
        end
    end
    table.sort(ordered, function(a, b)
        if a.priority == b.priority then
            return a.order < b.order
        end
        return a.priority < b.priority
    end)
    self._orderedLayers = ordered
end

function Engine:_GetOrCreateLayer(name, options)
    options = options or {}
    local layer = self._layers[name]
    if layer then
        if options.priority ~= nil then
            layer.priority = tonumber(options.priority) or layer.priority
            self:_SortLayers()
        end
        if options.mode ~= nil then
            layer.mode = options.mode
        end
        if options.weight ~= nil then
            layer.weight = math.clamp(tonumber(options.weight) or layer.weight, 0, 1)
            layer.targetWeight = layer.weight
            layer.weightTween = nil
        end
        return layer
    end

    self._layerOrder += 1
    layer = {
        name = name,
        priority = tonumber(options.priority) or 50,
        order = self._layerOrder,
        mode = options.mode or "override",
        weight = math.clamp(tonumber(options.weight) or 1, 0, 1),
        targetWeight = math.clamp(tonumber(options.weight) or 1, 0, 1),
        enabled = options.enabled ~= false,
        source = options.source or "manual",
        transforms = {},
        transitions = {},
        motorWeights = {},
        weightTween = nil,
    }
    self._layers[name] = layer
    self:_SortLayers()
    return layer
end

function Engine:CreateLayer(name, options)
    if type(name) ~= "string" or name == "" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Layer name must be a non-empty string")
    end
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Layer options must be a table")
    end
    if options.mode and not VALID_MOTOR_MODES[options.mode] then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Invalid layer mode: " .. tostring(options.mode))
    end
    if options.weight ~= nil and (not validNonNegativeNumber(options.weight) or options.weight > 1) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "weight must be between 0 and 1")
    end
    if options.priority ~= nil and not isFiniteNumber(options.priority) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "priority must be a finite number")
    end
    if self._layers[name] then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "A layer named " .. name .. " already exists")
    end
    local layer = self:_GetOrCreateLayer(name, options)
    return true, { name = layer.name, priority = layer.priority, weight = layer.weight, mode = layer.mode }
end

function Engine:GetLayer(name)
    local layer = self._layers[name]
    if not layer then
        return nil
    end
    return {
        name = layer.name,
        priority = layer.priority,
        weight = layer.weight,
        targetWeight = layer.targetWeight,
        mode = layer.mode,
        enabled = layer.enabled,
        source = layer.source,
        motorCount = countKeys(layer.transforms),
    }
end

function Engine:SetLayerWeight(name, weight, duration, easingStyle, easingDirection)
    local layer = self._layers[name]
    if not layer then
        return fail(ERROR_CODES.NOT_FOUND, "Layer was not found: " .. tostring(name))
    end
    if not validNonNegativeNumber(weight) or weight > 1 then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "weight must be between 0 and 1")
    end
    duration = duration == nil and 0 or duration
    if not validNonNegativeNumber(duration) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "duration must be a non-negative finite number")
    end
    layer.targetWeight = weight
    if duration == 0 then
        layer.weight = weight
        layer.weightTween = nil
    else
        layer.weightTween = {
            from = layer.weight,
            target = weight,
            elapsed = 0,
            duration = duration,
            easingStyle = resolveEasingStyle(easingStyle, self.config.motorControl.easingStyle),
            easingDirection = resolveEasingDirection(easingDirection, self.config.motorControl.easingDirection),
        }
    end
    return true
end

function Engine:SetLayerPriority(name, priority)
    local layer = self._layers[name]
    if not layer then
        return fail(ERROR_CODES.NOT_FOUND, "Layer was not found: " .. tostring(name))
    end
    if not isFiniteNumber(priority) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "priority must be a finite number")
    end
    layer.priority = priority
    self:_SortLayers()
    return true
end

function Engine:RemoveLayer(name)
    local layer = self._layers[name]
    if not layer then
        return false
    end
    self._layers[name] = nil
    self:_SortLayers()
    return true
end

function Engine:_SetLayerTransform(layer, motorName, target, options)
    options = options or {}
    local from = layer.transforms[motorName]
    if not from then
        if layer.mode == "add" or layer.mode == "pre" or layer.mode == "replace" then
            from = IDENTITY
        else
            local motor = self._motors[motorName]
            from = motor and motor.Transform or IDENTITY
        end
    end

    local duration = math.max(0, tonumber(options.duration or self.config.motorControl.defaultDuration) or 0)
    if duration == 0 then
        layer.transforms[motorName] = target
        layer.transitions[motorName] = nil
    else
        layer.transitions[motorName] = {
            from = from,
            target = target,
            elapsed = 0,
            duration = duration,
            easingStyle = resolveEasingStyle(options.easingStyle, self.config.motorControl.easingStyle),
            easingDirection = resolveEasingDirection(options.easingDirection, self.config.motorControl.easingDirection),
        }
    end
    if options.motorWeight ~= nil then
        layer.motorWeights[motorName] = math.clamp(tonumber(options.motorWeight) or 1, 0, 1)
    end
end

function Engine:SetMotorTransform(nameOrMotor, transform, options)
    local name = self:_ResolveMotorName(nameOrMotor)
    local motor = name and self._motors[name]
    if not motor then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found: " .. tostring(nameOrMotor))
    end
    if not isCFrame(transform) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Transform must be a CFrame")
    end
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    if self.config.motorControl.enabled == false then
        return fail(ERROR_CODES.ENGINE_NOT_RUNNING, "motorControl.enabled is false")
    end

    if options.weight ~= nil and (not validNonNegativeNumber(options.weight) or options.weight > 1) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "weight must be between 0 and 1")
    end
    if options.priority ~= nil and not isFiniteNumber(options.priority) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "priority must be a finite number")
    end
    if options.duration ~= nil and not validNonNegativeNumber(options.duration) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "duration must be a non-negative finite number")
    end
    local layerName = options.layer or "Manual"
    if type(layerName) ~= "string" or layerName == "" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options.layer must be a non-empty string")
    end
    local mode = options.mode or self.config.motorControl.defaultMode
    if not VALID_MOTOR_MODES[mode] then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Unknown motor blend mode: " .. tostring(mode))
    end
    local layerOptions = {
        priority = options.priority,
        mode = mode,
        weight = options.weight,
        source = "manual",
    }
    if not self._layers[layerName] and options.weight == nil then
        layerOptions.weight = self.config.motorControl.defaultWeight
    end
    local layer = self:_GetOrCreateLayer(layerName, layerOptions)
    layer.mode = mode
    if options.priority ~= nil then
        if not isFiniteNumber(options.priority) then
            return fail(ERROR_CODES.INVALID_ARGUMENT, "priority must be a finite number")
        end
        layer.priority = options.priority
        self:_SortLayers()
    end
    if options.weight ~= nil then
        if not validNonNegativeNumber(options.weight) or options.weight > 1 then
            return fail(ERROR_CODES.INVALID_ARGUMENT, "weight must be between 0 and 1")
        end
        layer.weight = options.weight
        layer.targetWeight = layer.weight
        layer.weightTween = nil
    end

    self:_SetLayerTransform(layer, name, transform, options)
    return true, motor
end

function Engine:OffsetMotor(nameOrMotor, offset, options)
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    local merged = copyMap(options)
    merged.mode = merged.mode or "add"
    return self:SetMotorTransform(nameOrMotor, offset, merged)
end

function Engine:SetMotorAngles(nameOrMotor, x, y, z, options)
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    if (x ~= nil and not isFiniteNumber(tonumber(x)))
        or (y ~= nil and not isFiniteNumber(tonumber(y)))
        or (z ~= nil and not isFiniteNumber(tonumber(z))) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "x, y and z must be finite numbers")
    end
    x, y, z = tonumber(x) or 0, tonumber(y) or 0, tonumber(z) or 0
    if options.degrees ~= false then
        x, y, z = math.rad(x), math.rad(y), math.rad(z)
    end
    return self:SetMotorTransform(nameOrMotor, CFrame.Angles(x, y, z), options)
end

function Engine:MoveMotor(nameOrMotor, x, y, z, options)
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    if (x ~= nil and not isFiniteNumber(tonumber(x)))
        or (y ~= nil and not isFiniteNumber(tonumber(y)))
        or (z ~= nil and not isFiniteNumber(tonumber(z))) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "x, y and z must be finite numbers")
    end
    local merged = copyMap(options)
    merged.mode = merged.mode or "add"
    return self:SetMotorTransform(nameOrMotor,
        CFrame.new(tonumber(x) or 0, tonumber(y) or 0, tonumber(z) or 0), merged)
end

function Engine:SetMotorsTransform(transformMap, options)
    if type(transformMap) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "transformMap must be a table")
    end
    local results, allOk = {}, true
    for name, transform in pairs(transformMap) do
        local ok, result = self:SetMotorTransform(name, transform, options)
        results[name] = { ok = ok, result = result }
        if not ok then
            allOk = false
        end
    end
    return allOk, results
end

function Engine:SetMotorsAngles(angleMap, options)
    if type(angleMap) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "angleMap must be a table")
    end
    local results, allOk = {}, true
    for name, angles in pairs(angleMap) do
        if type(angles) ~= "table" then
            results[name] = { ok = false, result = makeError(ERROR_CODES.INVALID_ARGUMENT, "angles must be a table") }
            allOk = false
        else
            local x = angles.x or angles[1] or 0
            local y = angles.y or angles[2] or 0
            local z = angles.z or angles[3] or 0
            local ok, result = self:SetMotorAngles(name, x, y, z, options)
            results[name] = { ok = ok, result = result }
            if not ok then
                allOk = false
            end
        end
    end
    return allOk, results
end

function Engine:ClearMotorOverride(nameOrMotor)
    local name = self:_ResolveMotorName(nameOrMotor)
    local layer = self._layers.Manual
    if not name or not layer then
        return false
    end
    layer.transforms[name] = nil
    layer.transitions[name] = nil
    layer.motorWeights[name] = nil
    if next(layer.transforms) == nil then
        self._layers.Manual = nil
        self:_SortLayers()
    end
    return true
end

function Engine:ClearMotorOverrides()
    if self._layers.Manual then
        self._layers.Manual = nil
        self:_SortLayers()
    end
    return true
end

function Engine:ResetMotor(nameOrMotor, options)
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    local name = self:_ResolveMotorName(nameOrMotor)
    local motor = name and self._motors[name]
    if not motor then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found: " .. tostring(nameOrMotor))
    end

    self:ClearMotorOverride(name)
    local poseLayer = self._layers.Pose
    if poseLayer then
        poseLayer.transforms[name] = nil
        poseLayer.transitions[name] = nil
    end
    if options.allLayers then
        for layerName, layer in pairs(self._layers) do
            if layer.source ~= "system" then
                layer.transforms[name] = nil
                layer.transitions[name] = nil
            end
            if next(layer.transforms) == nil and layer.source ~= "system" then
                self._layers[layerName] = nil
            end
        end
        self:_SortLayers()
    end

    motor.Transform = IDENTITY
    if options.restoreBind then
        local defaults = self._motorDefaults[name]
        if defaults then
            motor.C0 = defaults.C0
            motor.C1 = defaults.C1
            motor.Enabled = defaults.Enabled
        end
    end
    self._lastApplied[name] = nil
    return true, motor
end

function Engine:ResetMotors(names, options)
    if type(names) == "string" then
        names = { names }
    end
    if type(names) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "names must be a string or an array")
    end
    local results = {}
    local allOk = true
    for _, name in ipairs(names) do
        local ok, result = self:ResetMotor(name, options)
        results[name] = { ok = ok, result = result }
        if not ok then
            allOk = false
        end
    end
    return allOk, results
end

function Engine:ResetAllMotors(options)
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    for _, name in ipairs(MOTOR_ORDER) do
        if self._motors[name] then
            self:ResetMotor(name, options)
        end
    end
    return true
end

function Engine:ForEachMotor(callback)
    if type(callback) ~= "function" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "callback must be a function")
    end
    for _, name in ipairs(MOTOR_ORDER) do
        local motor = self._motors[name]
        if motor then
            callback(motor, name, copyMap(self._parts))
        end
    end
    return true
end

function Engine:SetMotorC0(nameOrMotor, cframe)
    local motor = self:GetMotor(nameOrMotor)
    if not motor then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found")
    end
    if not isCFrame(cframe) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "C0 must be a CFrame")
    end
    motor.C0 = cframe
    return true, motor
end

function Engine:SetMotorC1(nameOrMotor, cframe)
    local motor = self:GetMotor(nameOrMotor)
    if not motor then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found")
    end
    if not isCFrame(cframe) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "C1 must be a CFrame")
    end
    motor.C1 = cframe
    return true, motor
end

function Engine:OffsetMotorC0(nameOrMotor, offset)
    local motor = self:GetMotor(nameOrMotor)
    if not motor then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found")
    end
    if not isCFrame(offset) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "offset must be a CFrame")
    end
    motor.C0 = motor.C0 * offset
    return true, motor
end

function Engine:OffsetMotorC1(nameOrMotor, offset)
    local motor = self:GetMotor(nameOrMotor)
    if not motor then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found")
    end
    if not isCFrame(offset) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "offset must be a CFrame")
    end
    motor.C1 = motor.C1 * offset
    return true, motor
end

function Engine:SetMotorEnabled(nameOrMotor, enabled)
    local motor = self:GetMotor(nameOrMotor)
    if not motor then
        return fail(ERROR_CODES.MISSING_MOTOR, "Motor6D was not found")
    end
    if type(enabled) ~= "boolean" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "enabled must be a boolean")
    end
    motor.Enabled = enabled
    return true, motor
end

-- Pose Manager -------------------------------------------------------------

function Engine:CapturePose()
    local pose = {
        _meta = { version = self.version, rigType = "R6", capturedAt = os.clock() },
        motors = {},
    }
    for _, name in ipairs(MOTOR_ORDER) do
        local motor = self._motors[name]
        if motor and motor.Parent then
            pose.motors[name] = {
                Transform = motor.Transform,
                C0 = motor.C0,
                C1 = motor.C1,
                Enabled = motor.Enabled,
            }
        end
    end
    return pose
end

function Engine:ApplyPose(pose, options)
    if type(pose) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Pose must be a table")
    end
    if pose._meta and pose._meta.rigType and pose._meta.rigType ~= "R6" then
        return fail(ERROR_CODES.INVALID_RIG, "Only R6 pose snapshots can be applied")
    end
    options = options or {}
    if type(options) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Pose options must be a table")
    end
    if options.mode and not VALID_MOTOR_MODES[options.mode] then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Invalid pose blend mode: " .. tostring(options.mode))
    end
    if options.weight ~= nil and (not validNonNegativeNumber(options.weight) or options.weight > 1) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Pose weight must be between 0 and 1")
    end
    if options.duration ~= nil and not validNonNegativeNumber(options.duration) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Pose duration must be a non-negative finite number")
    end
    if options.priority ~= nil and not isFiniteNumber(options.priority) then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Pose priority must be a finite number")
    end

    local motorData = pose.motors or pose
    local layerName = options.layer or "Pose"
    local layerOptions = {
        priority = options.priority,
        mode = options.mode or "override",
        weight = options.weight,
        source = "pose",
    }
    if not self._layers[layerName] then
        layerOptions.priority = options.priority or 40
        layerOptions.weight = options.weight == nil and 1 or options.weight
    end
    local layer = self:_GetOrCreateLayer(layerName, layerOptions)
    layer.mode = options.mode or "override"
    if options.merge ~= true then
        table.clear(layer.transforms)
        table.clear(layer.transitions)
        table.clear(layer.motorWeights)
    end

    local applied = 0
    for name, data in pairs(motorData) do
        local motorName = self:_ResolveMotorName(name)
        local motor = motorName and self._motors[motorName]
        if type(data) == "table" and isCFrame(data.Transform) and motor then
            self:_SetLayerTransform(layer, motorName, data.Transform, options)
            applied += 1
            if options.includeBind then
                if isCFrame(data.C0) then motor.C0 = data.C0 end
                if isCFrame(data.C1) then motor.C1 = data.C1 end
            end
            if options.includeEnabled and type(data.Enabled) == "boolean" then
                motor.Enabled = data.Enabled
            end
        end
    end
    return true, applied
end

function Engine:BlendPose(poseA, poseB, alpha, options)
    if type(poseA) ~= "table" or type(poseB) ~= "table" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "BlendPose expects two pose snapshots")
    end
    local left = poseA.motors or poseA
    local right = poseB.motors or poseB
    if alpha == nil then
        alpha = 0.5
    else
        alpha = tonumber(alpha)
        if not isFiniteNumber(alpha) then
            return fail(ERROR_CODES.INVALID_ARGUMENT, "alpha must be a finite number")
        end
        alpha = math.clamp(alpha, 0, 1)
    end

    local blended = { _meta = { rigType = "R6", blended = true }, motors = {} }
    for _, name in ipairs(MOTOR_ORDER) do
        local a = left[name]
        local b = right[name]
        if a and b and isCFrame(a.Transform) and isCFrame(b.Transform) then
            blended.motors[name] = { Transform = a.Transform:Lerp(b.Transform, alpha) }
        elseif a and isCFrame(a.Transform) then
            blended.motors[name] = { Transform = a.Transform }
        elseif b and isCFrame(b.Transform) then
            blended.motors[name] = { Transform = b.Transform }
        end
    end
    return self:ApplyPose(blended, options)
end

function Engine:SavePose(name)
    if type(name) ~= "string" or name == "" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Pose name must be a non-empty string")
    end
    local pose = self:CapturePose()
    self._poseLibrary[name] = pose
    return true, pose
end

function Engine:LoadPose(name, options)
    local pose = self._poseLibrary[name]
    if not pose then
        return fail(ERROR_CODES.NOT_FOUND, "Saved pose was not found: " .. tostring(name))
    end
    return self:ApplyPose(pose, options)
end

function Engine:DeletePose(name)
    local existed = self._poseLibrary[name] ~= nil
    self._poseLibrary[name] = nil
    return existed
end

function Engine:GetSavedPoses()
    local names = {}
    for name in pairs(self._poseLibrary) do
        table.insert(names, name)
    end
    table.sort(names)
    return names
end

function Engine:GetJoint(name)
    local motorName = self:_ResolveMotorName(name)
    if not motorName then
        return nil
    end
    if not self._jointHandles then
        self._jointHandles = {}
    end
    if not self._jointHandles[motorName] then
        local handle = { Name = motorName }
        function handle:GetMotor() return self.engine:GetMotor(self.Name) end
        function handle:SetTransform(cf, options) return self.engine:SetMotorTransform(self.Name, cf, options) end
        function handle:Offset(cf, options) return self.engine:OffsetMotor(self.Name, cf, options) end
        function handle:SetAngles(x, y, z, options) return self.engine:SetMotorAngles(self.Name, x, y, z, options) end
        function handle:SetC0(cf) return self.engine:SetMotorC0(self.Name, cf) end
        function handle:SetC1(cf) return self.engine:SetMotorC1(self.Name, cf) end
        function handle:Reset(options) return self.engine:ResetMotor(self.Name, options) end
        handle.engine = self
        self._jointHandles[motorName] = handle
    end
    return self._jointHandles[motorName]
end

function Engine:StartMotorControlLoop()
    -- Motor blending is driven by the single engine PreSimulation scheduler.
    if not self:IsReady() then
        return fail(ERROR_CODES.ENGINE_NOT_RUNNING, "Motor control is updated by :Start()")
    end
    return true
end

function Engine:StopMotorControlLoop(clearOverrides)
    -- Kept for compatibility; it never creates or disconnects a second loop.
    if clearOverrides then
        self:ClearMotorOverrides()
    end
    return true
end

-- Animation Controller -----------------------------------------------------

function Engine:_StopNativeTracks(fadeTime)
    fadeTime = math.max(0, tonumber(fadeTime) or 0)
    for _, track in pairs(self._nativeTracks) do
        if track and track.IsPlaying then
            track:Stop(fadeTime)
        end
    end
    self._defaultTrackName = nil
end

function Engine:StopAnimations(fadeTime)
    fadeTime = math.max(0, tonumber(fadeTime) or 0.1)
    self:_StopNativeTracks(fadeTime)
    for track in pairs(self._externalTracks) do
        if track and track.IsPlaying then
            track:Stop(fadeTime)
        end
    end
    local ids = {}
    for id in pairs(self._proceduralAnimations) do
        table.insert(ids, id)
    end
    for _, id in ipairs(ids) do
        self:StopAnimation(id, fadeTime)
    end
    return true
end

function Engine:_DestroyDefaultTracks()
    self:_StopNativeTracks(0)
    for name, track in pairs(self._nativeTracks) do
        if track then
            track:Destroy()
        end
        self._nativeTracks[name] = nil
    end
    for name, animation in pairs(self._nativeAnimations) do
        if animation and animation.Parent then
            animation:Destroy()
        end
        self._nativeAnimations[name] = nil
    end
end

function Engine:LoadDefaultAnimations()
    if not self._animator or not self._animator.Parent then
        return fail(ERROR_CODES.INVALID_RIG, "FakeRig Animator has not been created")
    end
    if self._defaultAnimator == self._animator and next(self._nativeTracks) ~= nil then
        return true
    end

    self:_DestroyDefaultTracks()
    for name, settings in pairs(self.config.animations.tracks) do
        local animationId = normalizeAnimationId(settings.id)
        if animationId then
            local animation = Instance.new("Animation")
            animation.Name = "RPE_Default_" .. name
            animation.AnimationId = "rbxassetid://" .. animationId
            animation.Parent = self._animationController

            local ok, trackOrError = pcall(function()
                return self._animator:LoadAnimation(animation)
            end)
            if ok and trackOrError then
                local track = trackOrError
                track.Priority = settings.priority or Enum.AnimationPriority.Movement
                track.Looped = settings.looped == true
                self._nativeAnimations[name] = animation
                self._nativeTracks[name] = track
            else
                animation:Destroy()
                if self.config.debug.warnOnAnimationLoadFailure then
                    self:_Warn("Failed to load default animation " .. name .. ": " .. tostring(trackOrError))
                end
            end
        end
    end
    self._defaultAnimator = self._animator
    return next(self._nativeTracks) ~= nil
end

function Engine:PlayDefault(name, speed, fadeTime, weight)
    local track = self._nativeTracks[name]
    if not track then
        return fail(ERROR_CODES.NOT_FOUND, "Default animation track is not loaded: " .. tostring(name))
    end

    fadeTime = fadeTime == nil and self.config.animations.fadeTime or math.max(0, tonumber(fadeTime) or 0)
    speed = tonumber(speed) or 1
    weight = tonumber(weight) or 1

    if self._defaultTrackName == name and track.IsPlaying then
        track:AdjustSpeed(speed)
        return true, track
    end

    for otherName, otherTrack in pairs(self._nativeTracks) do
        if otherName ~= name and otherTrack.IsPlaying then
            otherTrack:Stop(fadeTime)
        end
    end

    local ok, playError = pcall(function()
        track:Play(fadeTime, weight, speed)
    end)
    if not ok then
        return fail(ERROR_CODES.RESOURCE_DESTROYED, "AnimationTrack:Play failed: " .. tostring(playError))
    end
    self._defaultTrackName = name
    return true, track
end

function Engine:SetDefaultAnimationsEnabled(enabled)
    if type(enabled) ~= "boolean" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "enabled must be a boolean")
    end
    self.config.animations.enabled = enabled
    if not enabled then
        self:_StopNativeTracks(0.1)
    else
        self._autoLocomotion = true
        self:LoadDefaultAnimations()
    end
    return true, enabled
end

function Engine:LoadAnimation(animationOrId)
    if not self._animator or not self._animator.Parent then
        return nil, makeError(ERROR_CODES.INVALID_RIG, "FakeRig Animator has not been created")
    end

    local animation = animationOrId
    local ownedAnimation = false
    if type(animationOrId) == "string" or type(animationOrId) == "number" then
        local id = normalizeAnimationId(animationOrId)
        if not id then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Invalid AnimationId")
        end
        animation = Instance.new("Animation")
        animation.AnimationId = "rbxassetid://" .. id
        animation.Parent = self._animationController
        ownedAnimation = true
    end
    if typeof(animation) ~= "Instance" or not animation:IsA("Animation") then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Pass an Animation Instance or numeric/string asset id")
    end

    local ok, trackOrError = pcall(function()
        return self._animator:LoadAnimation(animation)
    end)
    if not ok then
        if ownedAnimation then
            animation:Destroy()
        end
        return nil, makeError(ERROR_CODES.RESOURCE_DESTROYED, tostring(trackOrError))
    end

    local record = { track = trackOrError, animation = ownedAnimation and animation or nil }
    self._externalTracks[trackOrError] = record
    record.destroyConnection = self:_Connect(trackOrError.Destroying, function()
        self:_Disconnect(record.destroyConnection)
        self._externalTracks[trackOrError] = nil
        if record.animation and record.animation.Parent then
            record.animation:Destroy()
        end
    end)
    return trackOrError
end

function Engine:PlayAnimation(animationOrId, options)
    options = options or {}
    if type(options) ~= "table" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end
    if not self:IsReady() then
        return nil, makeError(ERROR_CODES.ENGINE_NOT_RUNNING, "Call :Start() before playing an animation")
    end
    local fadeTime = options.fadeTime == nil and 0.12 or options.fadeTime
    local weight = options.weight == nil and 1 or options.weight
    local speed = options.speed == nil and 1 or options.speed
    if not validNonNegativeNumber(fadeTime) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "fadeTime must be a non-negative finite number")
    end
    if not validNonNegativeNumber(weight) or weight > 1 then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "weight must be between 0 and 1")
    end
    if not isFiniteNumber(speed) or speed <= 0 then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "speed must be a positive finite number")
    end
    if options.looped ~= nil and type(options.looped) ~= "boolean" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "looped must be a boolean")
    end
    if options.priority ~= nil and (typeof(options.priority) ~= "EnumItem"
        or options.priority.EnumType ~= Enum.AnimationPriority) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "priority must be an Enum.AnimationPriority")
    end

    local track, loadError = self:LoadAnimation(animationOrId)
    if not track then
        return nil, loadError
    end

    if options.stopMirror ~= false and self._playerMirrorEnabled then
        self:StopPlayerMirror(true)
    end
    if options.stopDefault ~= false then
        self:_StopNativeTracks(fadeTime)
        self._autoLocomotion = false
    end

    if options.priority then
        track.Priority = options.priority
    end
    if options.looped ~= nil then
        track.Looped = options.looped == true
    end

    local ok, playError = pcall(function()
        track:Play(fadeTime, weight, speed)
    end)
    if not ok then
        local record = self._externalTracks[track]
        if record then
            self:_Disconnect(record.destroyConnection)
            self._externalTracks[track] = nil
            if record.animation and record.animation.Parent then
                record.animation:Destroy()
            end
        end
        track:Destroy()
        return nil, makeError(ERROR_CODES.RESOURCE_DESTROYED, tostring(playError))
    end
    return track
end

function Engine:ResumeDefaultAnimations()
    self._autoLocomotion = true
    self.config.animations.enabled = true
    local loaded, result = self:LoadDefaultAnimations()
    if not loaded then
        return false, result
    end
    return true
end

function Engine:_UpdateLocomotion(dt)
    if not self.config.animations.enabled or not self._autoLocomotion or self._playerMirrorEnabled then
        return
    end
    if next(self._nativeTracks) == nil then
        self:LoadDefaultAnimations()
    end

    local humanoid = self._humanoid
    if not humanoid or humanoid.Health <= 0 then
        return
    end

    local state = humanoid:GetState()
    if state == Enum.HumanoidStateType.Seated then
        if not self:PlayDefault("Sit", 1) then self:PlayDefault("Idle", 1) end
        return
    elseif state == Enum.HumanoidStateType.Swimming then
        local moving = humanoid.MoveDirection.Magnitude > 0.06
        if moving then
            self:PlayDefault("Swim", math.clamp(humanoid.MoveDirection.Magnitude * 1.15, 0.45, 1.25))
        elseif not self:PlayDefault("SwimIdle", 1) then
            self:PlayDefault("Idle", 1)
        end
        return
    elseif state == Enum.HumanoidStateType.Climbing then
        local root = self:GetRootPart()
        local verticalSpeed = root and math.abs(root.AssemblyLinearVelocity.Y) or 0
        local hasInput = humanoid.MoveDirection.Magnitude > 0.05
        if not hasInput or verticalSpeed < 0.2 then
            if not self:PlayDefault("Idle", 1) then self:_StopNativeTracks(0.1) end
        else
            self:PlayDefault("Climb", math.clamp(verticalSpeed / 7, 0.5, 1.5))
        end
        return
    elseif state == Enum.HumanoidStateType.Jumping then
        if not self:PlayDefault("Jump", 1) then self:PlayDefault("Fall", 1) end
        return
    elseif state == Enum.HumanoidStateType.Freefall then
        local jumpTrack = self._nativeTracks.Jump
        if jumpTrack and jumpTrack.IsPlaying then return end
        if not self:PlayDefault("Fall", 1) then self:PlayDefault("Idle", 1) end
        return
    end

    local root = self:GetRootPart()
    local horizontalSpeed = 0
    if root then
        local velocity = root.AssemblyLinearVelocity
        horizontalSpeed = Vector3.new(velocity.X, 0, velocity.Z).Magnitude
    end
    local moving = humanoid.MoveDirection.Magnitude > 0.04 or horizontalSpeed > 1
    if moving and humanoid.FloorMaterial ~= Enum.Material.Air then
        local reference = math.max(0.01, self.config.animations.walkReferenceSpeed)
        self:PlayDefault("Walk", math.clamp(horizontalSpeed / reference, 0.7, 1.6))
    else
        local idleName = self._defaultTrackName
        if idleName ~= "Idle" and idleName ~= "IdleAlt" then
            idleName = math.random() < self.config.animations.idleAltChance and "IdleAlt" or "Idle"
        end
        if not self:PlayDefault(idleName or "Idle", 1) then
            self:PlayDefault("Idle", 1)
        end
    end
end

-- Procedural animation is represented as a named pose layer. A single
-- PreSimulation connection samples every clip, so animations do not each own
-- a Heartbeat/RenderStepped connection.

function Engine:_NormalizeKeyframes(keyframes)
    if type(keyframes) ~= "table" or #keyframes == 0 then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "keyframes must be a non-empty array")
    end

    local normalized = {}
    for index, frame in ipairs(keyframes) do
        if type(frame) ~= "table" then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Keyframe " .. index .. " must be a table")
        end
        local time = tonumber(frame.time or frame.t)
        if not isFiniteNumber(time) or time < 0 then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Keyframe " .. index .. " requires a non-negative finite time/t")
        end
        local poseInput = frame.pose or frame.motors or {}
        if type(poseInput) ~= "table" then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Keyframe pose must be a motor map")
        end

        local pose = {}
        for motorKey, value in pairs(poseInput) do
            local motorName = self:_ResolveMotorName(motorKey)
            local transform = isCFrame(value) and value or (type(value) == "table" and value.Transform or nil)
            if not motorName or not isCFrame(transform) then
                return nil, makeError(ERROR_CODES.INVALID_ARGUMENT,
                    "Keyframe " .. index .. " has an invalid motor transform for " .. tostring(motorKey))
            end
            pose[motorName] = transform
        end
        table.insert(normalized, {
            time = time,
            pose = pose,
            easingStyle = resolveEasingStyle(frame.easingStyle, self.config.motorControl.easingStyle),
            easingDirection = resolveEasingDirection(frame.easingDirection, self.config.motorControl.easingDirection),
        })
    end

    table.sort(normalized, function(a, b)
        return a.time < b.time
    end)
    for index = 2, #normalized do
        if normalized[index].time <= normalized[index - 1].time then
            return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Keyframe times must be unique and strictly increasing")
        end
    end
    return normalized
end

function Engine:_SampleKeyframes(frames, timePosition)
    if #frames == 1 or timePosition <= frames[1].time then
        return copyMap(frames[1].pose)
    end

    local frameA = frames[#frames]
    local frameB = frames[#frames]
    for index = 1, #frames - 1 do
        if timePosition <= frames[index + 1].time then
            frameA = frames[index]
            frameB = frames[index + 1]
            break
        end
    end

    if frameA == frameB then
        return copyMap(frameA.pose)
    end

    local alpha = (timePosition - frameA.time) / (frameB.time - frameA.time)
    alpha = easeAlpha(alpha, frameA.easingStyle, frameA.easingDirection)
    local pose = {}
    for _, motorName in ipairs(MOTOR_ORDER) do
        local from = frameA.pose[motorName]
        local target = frameB.pose[motorName]
        if from and target then
            pose[motorName] = from:Lerp(target, alpha)
        elseif target then
            pose[motorName] = IDENTITY:Lerp(target, alpha)
        elseif from then
            pose[motorName] = from
        end
    end
    return pose
end

function Engine:_RemoveProceduralAnimation(record)
    self._proceduralAnimations[record.id] = nil
    self._layers[record.layerName] = nil
    self:_SortLayers()
end

function Engine:PlayProceduralAnimation(name, keyframes, options)
    if not self:IsReady() then
        return nil, makeError(ERROR_CODES.ENGINE_NOT_RUNNING, "Call :Start() before playing procedural animations")
    end
    if type(name) ~= "string" or name == "" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Animation name must be a non-empty string")
    end
    options = options or {}
    if type(options) ~= "table" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "options must be a table")
    end

    local frames, frameError = self:_NormalizeKeyframes(keyframes)
    if not frames then
        return nil, frameError
    end
    local lastTime = frames[#frames].time
    local duration = options.duration == nil and lastTime or tonumber(options.duration)
    if not isFiniteNumber(duration) or duration < lastTime then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "duration must be finite and at least the last keyframe time")
    end
    local speed = options.speed == nil and 1 or tonumber(options.speed)
    if not isFiniteNumber(speed) or speed <= 0 then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "speed must be a positive finite number")
    end
    if options.weight ~= nil and (not validNonNegativeNumber(options.weight) or options.weight > 1) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "weight must be between 0 and 1")
    end
    if options.looped ~= nil and type(options.looped) ~= "boolean" then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "looped must be a boolean")
    end
    local fadeIn = options.fadeIn == nil and 0.1 or tonumber(options.fadeIn)
    local fadeOut = options.fadeOut == nil and 0.1 or tonumber(options.fadeOut)
    if not validNonNegativeNumber(fadeIn) or not validNonNegativeNumber(fadeOut) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "fadeIn and fadeOut must be non-negative finite numbers")
    end
    local priority = options.priority == nil and 60 or options.priority
    if not isFiniteNumber(priority) then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "priority must be a finite number")
    end

    local mode = options.mode or "override"
    if not VALID_MOTOR_MODES[mode] then
        return nil, makeError(ERROR_CODES.INVALID_ARGUMENT, "Invalid animation blend mode: " .. tostring(mode))
    end
    self._animationCounter += 1
    local id = name .. "#" .. tostring(self._animationCounter)
    local layerName = "Animation:" .. id
    local record = {
        id = id,
        name = name,
        keyframes = frames,
        duration = duration,
        elapsed = 0,
        speed = speed,
        looped = options.looped == true,
        fadeIn = fadeIn,
        fadeOut = fadeOut,
        fadeOutElapsed = 0,
        fadeOutStarted = false,
        currentWeight = 0,
        targetWeight = math.clamp(tonumber(options.weight) or 1, 0, 1),
        priority = priority,
        mode = mode,
        layerName = layerName,
        enabled = true,
    }

    local layer = self:_GetOrCreateLayer(layerName, {
        priority = record.priority,
        mode = mode,
        weight = 1,
        source = "procedural",
    })
    layer.source = "procedural"
    layer.weight = 1
    layer.mode = mode
    record.layer = layer
    self._proceduralAnimations[id] = record

    local handle = {
        id = id,
        name = name,
    }
    function handle:Stop(fadeTime)
        return self.engine:StopAnimation(self.id, fadeTime)
    end
    handle.engine = self
    return handle
end

function Engine:StopAnimation(nameOrId, fadeTime)
    fadeTime = math.max(0, tonumber(fadeTime) or 0.1)
    local stopped = 0
    for id, record in pairs(self._proceduralAnimations) do
        if id == nameOrId or record.name == nameOrId then
            if fadeTime == 0 then
                self:_RemoveProceduralAnimation(record)
            else
                record.fadeOutStarted = true
                record.fadeOutElapsed = 0
                record.fadeOutFrom = record.currentWeight
                record.fadeOut = fadeTime
            end
            stopped += 1
        end
    end

    if typeof(nameOrId) == "Instance" and nameOrId:IsA("AnimationTrack") then
        if nameOrId.IsPlaying then
            nameOrId:Stop(fadeTime)
        end
        stopped += 1
    elseif type(nameOrId) == "string" then
        for track in pairs(self._externalTracks) do
            if track.Name == nameOrId and track.IsPlaying then
                track:Stop(fadeTime)
                stopped += 1
            end
        end
    end
    return stopped > 0, stopped
end

function Engine:GetActiveAnimations()
    local result = {}
    for id, animation in pairs(self._proceduralAnimations) do
        table.insert(result, {
            id = id,
            name = animation.name,
            kind = "procedural",
            weight = animation.currentWeight,
            priority = animation.priority,
            timePosition = animation.elapsed,
            duration = animation.duration,
            looped = animation.looped,
        })
    end
    for name, track in pairs(self._nativeTracks) do
        if track and track.IsPlaying then
            table.insert(result, {
                id = name,
                name = name,
                kind = "default",
                weight = track.WeightCurrent,
                priority = track.Priority,
                timePosition = track.TimePosition,
                looped = track.Looped,
            })
        end
    end
    for track in pairs(self._externalTracks) do
        if track and track.IsPlaying then
            table.insert(result, {
                id = track.Name,
                name = track.Name,
                kind = "asset",
                weight = track.WeightCurrent,
                priority = track.Priority,
                timePosition = track.TimePosition,
                looped = track.Looped,
            })
        end
    end
    table.sort(result, function(a, b)
        return tostring(a.id) < tostring(b.id)
    end)
    return result
end

function Engine:_UpdateLayerTransitions(dt)
    for _, layer in pairs(self._layers) do
        if layer.weightTween then
            local tween = layer.weightTween
            tween.elapsed = math.min(tween.duration, tween.elapsed + dt)
            local alpha = easeAlpha(tween.elapsed / tween.duration, tween.easingStyle, tween.easingDirection)
            layer.weight = tween.from + (tween.target - tween.from) * alpha
            if tween.elapsed >= tween.duration then
                layer.weight = tween.target
                layer.weightTween = nil
            end
        end

        for motorName, tween in pairs(layer.transitions) do
            tween.elapsed = math.min(tween.duration, tween.elapsed + dt)
            local alpha = easeAlpha(tween.elapsed / tween.duration, tween.easingStyle, tween.easingDirection)
            layer.transforms[motorName] = tween.from:Lerp(tween.target, alpha)
            if tween.elapsed >= tween.duration then
                layer.transforms[motorName] = tween.target
                layer.transitions[motorName] = nil
            end
        end
    end
end

function Engine:_UpdateProceduralAnimations(dt)
    local remove = {}
    for id, record in pairs(self._proceduralAnimations) do
        if not record.fadeOutStarted then
            record.elapsed += dt * record.speed
            if record.duration > 0 and not record.looped and record.elapsed >= record.duration then
                record.elapsed = record.duration
                record.fadeOutStarted = true
                record.fadeOutElapsed = 0
                local fadeInAlpha = record.fadeIn <= 0 and 1
                    or math.clamp(record.elapsed / record.fadeIn, 0, 1)
                record.fadeOutFrom = record.targetWeight * fadeInAlpha
            end
        end

        local sampleTime
        if record.looped and record.duration > 0 then
            sampleTime = record.elapsed % record.duration
        else
            sampleTime = math.min(record.elapsed, record.duration)
        end
        local pose = self:_SampleKeyframes(record.keyframes, sampleTime)
        local layer = record.layer
        layer.transforms = pose
        layer.transitions = {}

        local inAlpha = record.fadeIn <= 0 and 1 or math.clamp(record.elapsed / record.fadeIn, 0, 1)
        local weight = record.targetWeight * inAlpha
        if record.fadeOutStarted then
            record.fadeOutElapsed += dt
            local fadeAlpha = record.fadeOut <= 0 and 1 or math.clamp(record.fadeOutElapsed / record.fadeOut, 0, 1)
            weight = record.fadeOutFrom * (1 - fadeAlpha)
            if fadeAlpha >= 1 then
                table.insert(remove, record)
            end
        end
        record.currentWeight = weight
        layer.weight = weight
    end

    for _, record in ipairs(remove) do
        self:_RemoveProceduralAnimation(record)
    end
end

function Engine:_HasEquippedTool(character)
    if not character then
        return false
    end
    for _, child in ipairs(character:GetChildren()) do
        if child:IsA("Tool") then
            return true
        end
    end
    return false
end

function Engine:_GetToolHoldOffset(motor)
    local basis = motor.C0.Rotation
    local raised = CFrame.Angles(math.rad(78), 0, 0)
    return basis:Inverse() * raised * basis
end

function Engine:_UpdateToolHold(dt)
    local shouldCopy = not self._playerMirrorEnabled or self.config.mirror.copyToolPose
    local equipped = shouldCopy and self:_HasEquippedTool(self._character)
    if equipped then
        self._toolHoldAlpha = math.min(1, self._toolHoldAlpha + dt * 8)
    else
        self._toolHoldAlpha = math.max(0, self._toolHoldAlpha - dt * 12)
    end

    local layer = self._layers.ToolHold
    if self._toolHoldAlpha > 0 then
        if not layer then
            layer = self:_GetOrCreateLayer("ToolHold", {
                priority = 25,
                mode = "add",
                weight = 1,
                source = "system",
            })
        end
        local motor = self._motors["Right Shoulder"]
        if motor then
            layer.transforms["Right Shoulder"] = IDENTITY:Lerp(self:_GetToolHoldOffset(motor), self._toolHoldAlpha)
            layer.mode = "add"
        end
    elseif layer then
        self._layers.ToolHold = nil
        self:_SortLayers()
    end
end

-- Player mirror is a pose source, not a replication mechanism. It samples the
-- local character's current R6 Motor6D transforms and feeds them into the same
-- blend pipeline used by procedural layers.

function Engine:_BuildSourceMotorMap(sourceCharacter)
    local valid, reason = self:IsR6Character(sourceCharacter)
    if not valid then
        return nil, makeError(ERROR_CODES.INVALID_RIG, reason)
    end

    local sourceMap = {}
    for _, motorName in ipairs(MOTOR_ORDER) do
        local expectedParts = REQUIRED_MOTOR_PARTS[motorName]
        local part0 = sourceCharacter:FindFirstChild(expectedParts[1])
        local parent = part0
        local motor = parent and parent:FindFirstChild(motorName)
        if not motor or not motor:IsA("Motor6D") or motor.Part0 ~= part0
            or not motor.Part1 or motor.Part1.Name ~= expectedParts[2] then
            return nil, makeError(ERROR_CODES.MISSING_MOTOR, "Source R6 Motor6D is missing: " .. motorName)
        end
        sourceMap[motorName] = {
            motor = motor,
            baseC0 = motor.C0,
            baseC1 = motor.C1,
        }
    end
    return sourceMap
end

function Engine:StartPlayerMirror()
    if not self:IsReady() then
        return fail(ERROR_CODES.ENGINE_NOT_RUNNING, "Call :Start() before starting Player Mirror")
    end
    if self._playerMirrorEnabled then
        return true
    end

    local sourceMap, mapError = self:_BuildSourceMotorMap(self._character)
    if not sourceMap then
        return false, mapError
    end

    self._sourceMotors = sourceMap
    self._playerMirrorEnabled = true
    self._autoLocomotion = false
    self:_StopNativeTracks(0.08)

    local sourceCharacter = self._character
    table.insert(self._mirrorConnections, self:_Connect(sourceCharacter.DescendantAdded, function(descendant)
        if descendant:IsA("Motor6D") and self._playerMirrorEnabled then
            local refreshed, refreshError = self:_BuildSourceMotorMap(sourceCharacter)
            if refreshed then
                self._sourceMotors = refreshed
            else
                self:_Warn("Player Mirror source rig changed: " .. tostring(refreshError.message))
            end
        end
    end))
    self:_SetStatus("Player Mirror enabled (R6 to R6, local pose sampling)")
    return true
end

function Engine:StopPlayerMirror(resumeNative)
    if not self._playerMirrorEnabled then
        return true
    end
    self._playerMirrorEnabled = false
    self._sourceMotors = nil
    for _, connection in ipairs(self._mirrorConnections) do
        self:_Disconnect(connection)
    end
    table.clear(self._mirrorConnections)
    self._toolHoldAlpha = 0

    local holdLayer = self._layers.ToolHold
    if holdLayer then
        self._layers.ToolHold = nil
        self:_SortLayers()
    end
    for _, motor in pairs(self._motors) do
        if motor and motor.Parent then
            motor.Transform = IDENTITY
        end
    end
    table.clear(self._lastApplied)

    if resumeNative ~= false then
        self._autoLocomotion = true
        self._defaultTrackName = nil
    end
    self:_SetStatus("Player Mirror disabled")
    return true
end

function Engine:SetPlayerMirrorEnabled(enabled)
    if type(enabled) ~= "boolean" then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "enabled must be a boolean")
    end
    if enabled then
        return self:StartPlayerMirror()
    end
    return self:StopPlayerMirror(true)
end

function Engine:StartMirror()
    self._autoLocomotion = true
    self.config.animations.enabled = true
    return self:ResumeDefaultAnimations()
end

function Engine:StopMirror()
    self._autoLocomotion = false
    self:_StopNativeTracks(0.1)
    if self._playerMirrorEnabled then
        self:StopPlayerMirror(false)
    end
    return true
end

-- Unified update scheduler --------------------------------------------------

function Engine:_GetMirroredPose()
    if not self._playerMirrorEnabled or not self._sourceMotors then
        return nil
    end

    local mirrored = {}
    for _, motorName in ipairs(MOTOR_ORDER) do
        local sourceRecord = self._sourceMotors[motorName]
        local targetMotor = self._motors[motorName]
        local sourceMotor = sourceRecord and sourceRecord.motor
        if sourceMotor and sourceMotor.Parent and sourceMotor.Part0 and sourceMotor.Part1
            and targetMotor and targetMotor.Parent then
            local neutral = sourceRecord.baseC0 * sourceRecord.baseC1:Inverse()
            local current = sourceMotor.C0 * sourceMotor.Transform * sourceMotor.C1:Inverse()
            local sourceDelta = current * neutral:Inverse()
            local targetDelta = targetMotor.C0:Inverse() * sourceDelta * targetMotor.C0

            if motorName == "RootJoint" then
                local position = targetDelta.Position
                local limit = math.max(0, tonumber(self.config.mirror.rootTranslationLimit) or 0.65)
                if position.Magnitude > limit then
                    targetDelta = CFrame.new(position.Unit * limit) * targetDelta.Rotation
                end
            end
            mirrored[motorName] = targetDelta
        end
    end
    return mirrored
end

function Engine:_UpdateMotorTransforms()
    local mirroredPose = self:_GetMirroredPose()
    local orderedLayers = self._orderedLayers

    for _, motorName in ipairs(MOTOR_ORDER) do
        local motor = self._motors[motorName]
        if motor and motor.Parent then
            local current = motor.Transform
            local previous = self._lastApplied[motorName]
            local base = current

            -- Animator may not write every frame. When our previous output is
            -- still present, recover the original pre-overlay pose instead of
            -- feeding the old overlay back into itself.
            if previous and current == previous.applied then
                base = previous.base
            end
            if mirroredPose and mirroredPose[motorName] then
                base = mirroredPose[motorName]
            end

            local output = base
            local hasOverlay = false
            for _, layer in ipairs(orderedLayers) do
                local transform = layer.transforms[motorName]
                local weight = layer.weight * (layer.motorWeights[motorName] or 1)
                if layer.enabled ~= false and transform and weight > 0 then
                    hasOverlay = true
                    weight = math.clamp(weight, 0, 1)
                    if layer.mode == "add" then
                        output = output * IDENTITY:Lerp(transform, weight)
                    elseif layer.mode == "pre" then
                        output = IDENTITY:Lerp(transform, weight) * output
                    elseif layer.mode == "replace" then
                        output = IDENTITY:Lerp(transform, weight)
                    else
                        output = output:Lerp(transform, weight)
                    end
                end
            end

            if mirroredPose or hasOverlay then
                motor.Transform = output
                self._lastApplied[motorName] = { base = base, applied = output }
            else
                if previous and current == previous.applied then
                    motor.Transform = previous.base
                end
                self._lastApplied[motorName] = nil
            end
        else
            self._lastApplied[motorName] = nil
        end
    end
end

function Engine:_Update(dt)
    if not self:IsReady() then
        return
    end
    dt = math.clamp(tonumber(dt) or (1 / 60), 0, 0.1)

    self:_UpdateProceduralAnimations(dt)
    self:_UpdateLayerTransitions(dt)
    self:_UpdateToolHold(dt)

    self._locomotionAccumulator += dt
    local locomotionInterval = math.max(0.03, tonumber(self.config.animations.locomotionInterval) or 0.12)
    if self._locomotionAccumulator >= locomotionInterval then
        local elapsed = self._locomotionAccumulator
        self._locomotionAccumulator = 0
        self:_UpdateLocomotion(elapsed)
    end

    self:_UpdateMotorTransforms()
    self:_UpdateBindingGoals()
end

-- Lifecycle Manager --------------------------------------------------------

function Engine:_ConnectHumanoidDeath()
    self:_Disconnect(self._humanoidDiedConnection)
    if not self._humanoid then
        return
    end
    self._humanoidDiedConnection = self:_Connect(self._humanoid.Died, function()
        if not self._started then
            return
        end
        self._state = self.config.autoRespawn and "waiting_for_respawn" or "stopped"
        self:_CleanupCharacterResources()
        if self.config.autoRespawn then
            self:_SetStatus("Character died; waiting for CharacterAdded")
        else
            self:Stop()
        end
    end)
end

function Engine:_InitializeCharacter(model, timeout, generation)
    local readyCharacter, waitError = self:_WaitForCharacter(timeout or self.config.waitTimeout, model)
    if not readyCharacter then
        return false, waitError
    end
    if generation and generation ~= self._generation then
        return false, makeError(ERROR_CODES.INVALID_RIG, "Character initialization was superseded by a newer respawn")
    end

    self._character = readyCharacter
    self.character = readyCharacter
    self._humanoid = readyCharacter:FindFirstChildOfClass("Humanoid")

    local ok, rigError = self:_EnsureAllParts()
    if not ok then
        return false, rigError
    end

    self._state = self._started and "running" or "initialized"
    self:_SetStatus("R6 FakeRig initialized")
    return true
end

function Engine:Initialize(characterOrOptions, timeout)
    if self._shutdown then
        return fail(ERROR_CODES.RESOURCE_DESTROYED, "This engine instance has been shut down")
    end
    if self._started then
        return fail(ERROR_CODES.INVALID_ARGUMENT, "Stop the engine before manually reinitializing its character")
    end

    local model = nil
    if typeof(characterOrOptions) == "Instance" and characterOrOptions:IsA("Model") then
        model = characterOrOptions
    elseif type(characterOrOptions) == "table" then
        model = characterOrOptions.character
        timeout = characterOrOptions.timeout or timeout
    end

    if self._rig and self._character ~= (model or localPlayer.Character) then
        self:_CleanupCharacterResources()
    end
    if self._rig and self._rig.Parent and self._character == (model or localPlayer.Character) then
        self._state = "initialized"
        return true
    end

    local ok, result = self:_InitializeCharacter(model, timeout)
    if not ok then
        self:_CleanupCharacterResources()
        self._state = "stopped"
        return false, result
    end
    return true, self._rig
end

function Engine:_HandleCharacterAdded(newCharacter, generation)
    if not self._started or self._shutdown then
        return
    end
    -- With autoRespawn disabled, CharacterAdded is still observed once when
    -- Start() was called before the first character existed. Later respawns
    -- are intentionally ignored because Died stops the engine.
    if not self.config.autoRespawn and self._character then
        return
    end
    self:_EnsureScheduler()
    self._state = "initializing"
    self:_CleanupCharacterResources()

    local ok, result = self:_InitializeCharacter(newCharacter, self.config.waitTimeout, generation)
    if generation ~= self._generation or not self._started or self._shutdown then
        return
    end
    if not ok then
        self:_CleanupCharacterResources()
        self._state = "waiting_for_respawn"
        self:_Warn("Respawn initialization failed: " .. tostring(result.message))
        return
    end

    self._state = "running"
    self._started = true
    self._autoLocomotion = true
    self._locomotionAccumulator = 0
    self:LoadDefaultAnimations()
    self:_ConnectHumanoidDeath()
    if self.config.tools.enabled then
        self:CreateSelectionTools()
    end
    if self.config.mirror.enabled then
        local mirrorOk, mirrorError = self:StartPlayerMirror()
        if not mirrorOk then
            self:_Warn("Player Mirror could not start after respawn: " .. tostring(mirrorError.message))
        end
    end
    self:_SetStatus("Rephoria Engine resumed after respawn")
end

function Engine:_EnsureScheduler()
    if self._schedulerConnection then
        return
    end
    self._schedulerConnection = self:_Connect(RunService.PreSimulation, function(dt)
        self:_Update(dt)
    end)
end

function Engine:Start()
    if self._shutdown then
        return fail(ERROR_CODES.RESOURCE_DESTROYED, "This engine instance has been shut down")
    end
    if self._started then
        return true, self
    end

    self._started = true
    self._state = "initializing"
    self._generation += 1
    local generation = self._generation

    self:_EnsureScheduler()
    self:_Disconnect(self._characterConnection)
    self._characterConnection = self:_Connect(localPlayer.CharacterAdded, function(newCharacter)
        if not self._started or self._shutdown then
            return
        end
        if not self.config.autoRespawn and self._character then
            return
        end
        self._generation += 1
        local nextGeneration = self._generation
        task.spawn(function()
            self:_HandleCharacterAdded(newCharacter, nextGeneration)
        end)
    end)

    local model = localPlayer.Character or self._character
    if not model then
        -- CharacterAdded is already connected, so waiting here would race the
        -- event handler and initialize the same character twice. Start remains
        -- active; callers can use :WaitUntilReady() when they need the rig.
        self._state = "waiting_for_respawn"
        self:_SetStatus("Started; waiting for the first character")
        return true, self
    end

    local ok, result = self:_InitializeCharacter(model, self.config.waitTimeout, generation)
    if generation ~= self._generation or not self._started then
        -- A CharacterAdded event superseded this initialization. Its handler
        -- owns the new character setup; keep the single scheduler connected.
        return true, self
    end
    if not ok then
        self:_CleanupCharacterResources()
        self._started = false
        self._state = "stopped"
        self:_Disconnect(self._schedulerConnection)
        self:_Disconnect(self._characterConnection)
        return false, result
    end

    self._state = "running"
    self._autoLocomotion = true
    self:LoadDefaultAnimations()
    self:_ConnectHumanoidDeath()

    if self.config.tools.enabled then
        self:CreateSelectionTools()
    end
    if self.config.mirror.enabled then
        local mirrorOk, mirrorError = self:StartPlayerMirror()
        if not mirrorOk then
            self:_Warn("Player Mirror could not start: " .. tostring(mirrorError.message))
        end
    end

    self:_SetStatus("Engine started")
    return true, self
end

function Engine:_CleanupCharacterResources()
    if self._playerMirrorEnabled then
        self:StopPlayerMirror(false)
    end

    self:StopAnimations(0)
    self:_DestroyDefaultTracks()

    for track, record in pairs(self._externalTracks) do
        if track and track.IsPlaying then
            track:Stop(0)
        end
        self:_Disconnect(record.destroyConnection)
        if track then
            track:Destroy()
        end
        if record.animation and record.animation.Parent then
            record.animation:Destroy()
        end
        self._externalTracks[track] = nil
    end

    self:RemoveSelectionTools()
    self:DetachAllParts()
    self:_Disconnect(self._humanoidDiedConnection)

    table.clear(self._proceduralAnimations)
    table.clear(self._layers)
    table.clear(self._orderedLayers)
    table.clear(self._lastApplied)
    self._toolHoldAlpha = 0
    self._defaultAnimator = nil
    self._defaultTrackName = nil

    self:_DestroyRig()
    self._humanoid = nil
    self._character = nil
    self.character = nil
    self._state = self._started and "waiting_for_respawn" or "stopped"
end

function Engine:Stop()
    if self._shutdown then
        return true
    end
    if not self._started and not self._rig then
        self._state = "stopped"
        return true
    end

    self._started = false
    self._generation += 1
    self._rigRecoveryPending = false
    self:_Disconnect(self._schedulerConnection)
    self:_Disconnect(self._characterConnection)
    self:_Disconnect(self._humanoidDiedConnection)
    if self._playerMirrorEnabled then
        self:StopPlayerMirror(false)
    end
    self:_CleanupCharacterResources()
    self:_DisconnectAll()
    self._state = "stopped"
    self:_SetStatus("Engine stopped")
    return true
end

function Engine:Restart()
    if self._shutdown then
        return fail(ERROR_CODES.RESOURCE_DESTROYED, "This engine instance has been shut down")
    end
    self:Stop()
    return self:Start()
end

function Engine:Shutdown()
    if self._shutdown then
        return true
    end
    self:Stop()
    self._shutdown = true
    self._state = "shutdown"
    self:_DisconnectAll()
    self:_SetStatus("Shutdown complete")
    return true
end

function Engine:WaitUntilReady(timeout)
    local deadline = os.clock() + math.max(0, tonumber(timeout) or 10)
    while os.clock() < deadline do
        if self:IsReady() then
            return true
        end
        if self._shutdown then
            return fail(ERROR_CODES.RESOURCE_DESTROYED, "Engine has been shut down")
        end
        task.wait()
    end
    if self:IsReady() then
        return true
    end
    return fail(ERROR_CODES.ENGINE_NOT_RUNNING, "Timed out waiting for the R6 FakeRig")
end

-- Stop and restart only touch resources owned by this engine. There is no
-- sethiddenproperty/SimulationRadius path: it is not part of Roblox's standard
-- client API and cannot provide a supported network-ownership guarantee.
function Engine:StartSimulationRadius()
    return fail(ERROR_CODES.UNSUPPORTED_API, "SimulationRadius is not a supported Roblox LocalScript API")
end

function Engine:StopSimulationRadius()
    return true
end

-- Compatibility accessors and diagnostics ---------------------------------

function Engine:GetPart(name)
    local slot = SLOT_ALIASES[name] or name
    if slot == "Torso" then
        return self._fakeTorso
    elseif slot == "Head" then
        return self._fakeHead
    end
    return self._parts[slot]
end

function Engine:GetState(slot)
    local normalized = SLOT_ALIASES[slot] or slot
    local binding = self._bindingsBySlot[normalized]
    if not binding then
        return nil
    end
    return self:GetPartBinding(binding.part)
end

function Engine:GetTrack(name)
    return self._nativeTracks[name]
end

function Engine:GetStats()
    local activeConstraints = #self:GetActiveConstraints()
    local activeAnimations = #self:GetActiveAnimations()
    local attachedCount = 0
    local attachmentCount = 0
    local alignPositionCount = 0
    local alignOrientationCount = 0
    for part, binding in pairs(self._bindings) do
        if part.Parent and binding.alignPosition.Parent and binding.alignOrientation.Parent then
            attachedCount += 1
            attachmentCount += #binding.attachments
            if binding.alignPosition.Parent then alignPositionCount += 1 end
            if binding.alignOrientation.Parent then alignOrientationCount += 1 end
        end
    end
    local toolCount = 0
    for _, tool in ipairs(self._tools) do
        if tool.Parent then toolCount += 1 end
    end

    return {
        connections = countKeys(self._connections),
        attachedParts = attachedCount,
        bindings = attachedCount,
        attachments = attachmentCount,
        alignPosition = alignPositionCount,
        alignOrientation = alignOrientationCount,
        constraints = activeConstraints,
        animations = activeAnimations,
        motors = countKeys(self._motors),
        selectionTools = toolCount,
        layers = countKeys(self._layers),
        alignMode = self.config.align.mode,
    }
end

function Engine:GetDiagnostics()
    return {
        version = self.version,
        name = "Rephoria Engine",
        state = self._state,
        status = self._status,
        ready = self:IsReady(),
        rigType = self._character and self:IsR6Character(self._character) and "R6" or nil,
        playerMirrorEnabled = self._playerMirrorEnabled,
        defaultAnimationsEnabled = self.config.animations.enabled,
        currentDefaultTrack = self._defaultTrackName,
        attachedTargets = self:GetAttachedTargets(),
        activeAnimations = self:GetActiveAnimations(),
        activeConstraints = self:GetActiveConstraints(),
        alignMode = self.config.align.mode,
        bindings = (function()
            local records = {}
            for part in pairs(self._bindings) do
                local record = self:GetPartBinding(part)
                if record then table.insert(records, record) end
            end
            return records
        end)(),
        stats = self:GetStats(),
        warnings = table.clone(self._warnings),
    }
end

function Engine:GetPartNames()
    local names = {}
    for _, slot in ipairs(SLOT_ORDER) do
        if self:GetPart(slot) then
            table.insert(names, slot)
        end
    end
    return names
end

function Engine:GetConnectionCount()
    return countKeys(self._connections)
end

function Engine:New(options)
    return Engine.new(options)
end

-- Construct a single default engine instance. Use engine:New(config) when a
-- second independent controller is genuinely needed in the same LocalScript.
local defaultEngine = Engine.new()
return defaultEngine
