--[[
    ReanimateAlignEngine
    Refactored from the supplied FakeBodyEngine source.

    Included:
      * Hidden R6 FakeRig (HumanoidRootPart, Torso, Head, arms, legs)
      * Canonical R6 Motor6D joints
      * Standard R6 locomotion animations
      * Optional final-pose mirroring from a real R6 character (R6 -> R6 only)
      * AlignPosition + AlignOrientation attachment pipeline
      * Tool-based target selection (no GUI)
      * Public high-level and low-level API
      * Respawn handling and complete cleanup

    Excluded:
      * GUI, ragdoll, custom movement modes, keyframe dump/player,
        weapon/audio/scythe systems and their input handlers.

    Note: SimulationRadius uses the executor-only sethiddenproperty API.
    It is intentionally opt-in and is not a standard Roblox LocalScript API.

    AI-AGENT / SCRIPT AUTHOR GUIDE
    -----------------------------
    1. This module is CLIENT-ONLY and STRICTLY R6. Start() rejects R15.
    2. Prefer colon calls: engine:Attach(...), engine:SetMotorAngles(...).
    3. Motor keys: RootJoint, Neck, Right Shoulder, Left Shoulder,
       Right Hip, Left Hip. Friendly aliases are also accepted:
       Root, Torso, Head, RightShoulder, LeftShoulder, RightHip, LeftHip,
       RightArm, LeftArm, RightLeg, LeftLeg.
    4. To animate joints, use SetMotorTransform / SetMotorAngles / OffsetMotor.
       These create a managed PreSimulation override and survive Animator writes.
       Directly writing Motor6D.Transform can be overwritten by the Animator.
    5. Use mode="add" to layer a CFrame offset over the current animation,
       mode="override" to blend toward an exact Transform, or mode="replace"
       to replace the base pose. weight is 0..1; duration is seconds.
    6. C0/C1 are bind offsets. Use SetMotorC0/C1 or OffsetMotorC0/C1 only
       when you intentionally want to change joint geometry/pivot placement.
    7. CapturePose / SavePose and ApplyPose / LoadPose use per-motor Transform
       snapshots. Pose library lives in memory and survives character respawns.
    8. Player Mirror copies the source R6 character's final Motor6D pose to the
       FakeRig. StartPlayerMirror() and StopPlayerMirror() control it explicitly.
    9. Use GetMotor/GetPart/GetState for low-level access; .motors, .parts,
       .states and .rig are deliberately exposed for advanced integrations.
   10. Call Shutdown() when unloading. It disconnects loops, destroys owned
       rig objects/tools, removes Align constraints and restores target physics.
]]

local reanimatealignengine = (function()
    -- Stop the previous copy, if this script is executed again.
    local previous = rawget(_G, "ReanimateAlignEngine")
    if previous and type(previous.Shutdown) == "function" then
        pcall(function() previous:Shutdown() end)
    end

    local Players = game:GetService("Players")
    local RunService = game:GetService("RunService")

    local player = Players.LocalPlayer
    assert(player, "ReanimateAlignEngine must run on the client")

    local character = player.Character or player.CharacterAdded:Wait()
    local mouse = player:GetMouse()

    ------------------------------------------------------------------------
    -- CONFIGURATION
    ------------------------------------------------------------------------
    local DEFAULT_CONFIG = {
        autoStart = true,
        autoRespawn = true,

        rig = {
            name = "ReanimateAlignFakeRig",
            parentToCharacter = true,
            rootSize = Vector3.new(2, 2, 1),
            torsoSize = Vector3.new(2, 2, 1),
            headSize = Vector3.new(2, 1, 1),
            limbSize = Vector3.new(1, 2, 1),
            hiddenTransparency = 0.99,
            invisibleTransparency = 1,
            rootToTorsoOffset = nil, -- nil = derive from the live character's neutral joints
            limbColorFromBodyColors = true,
            fallbackColor = Color3.fromRGB(204, 163, 132),
        },

        animations = {
            enabled = true,
            fadeTime = 0.12,
            idleAltChance = 0.10,
            walkReferenceSpeed = 14.5,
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

        align = {
            rigidityEnabled = true,
            reactionForceEnabled = false,
            reactionTorqueEnabled = false,
            applyAtCenterOfMass = true,
            maxForce = 1000000000,
            maxTorque = 1000000000,
            responsiveness = 200,
            allowAnchoredTargets = true,
            allowOtherCharacters = true,
            rejectFullyTransparent = true,
        },

        tools = {
            enabled = true,
            parentToBackpack = true,
            tooltipPrefix = "Select a part for FakeRig ",
            names = { "LeftArm", "RightArm", "LeftLeg", "RightLeg", "Torso", "Head" },
        },

        mirror = {
            enabled = false,
            copyToolPose = true,
            rootTranslationLimit = 0.65,
            sourceRigType = "R6", -- fixed contract; R15 is rejected
        },

        motorControl = {
            enabled = true,
            defaultMode = "override",
            defaultWeight = 1,
            defaultDuration = 0,
            smoothTweens = true,
        },

        simulationRadius = {
            enabled = false, -- keep false unless you intentionally use an executor environment
            interval = 0.75,
        },

        debug = {
            printStatus = true,
            warnOnAnimationLoadFailure = true,
        },
    }

    local function deepCopy(value)
        if type(value) ~= "table" then return value end
        local result = {}
        for key, child in pairs(value) do
            result[key] = deepCopy(child)
        end
        return result
    end

    local config = deepCopy(DEFAULT_CONFIG)

    local JOINT = {
        LeftArm = "Left Shoulder",
        RightArm = "Right Shoulder",
        LeftLeg = "Left Hip",
        RightLeg = "Right Hip",
        Torso = "RootJoint",
        Head = "Neck",
    }

    local R6_PART_NAME = {
        LeftArm = "Left Arm",
        RightArm = "Right Arm",
        LeftLeg = "Left Leg",
        RightLeg = "Right Leg",
    }

    local LIMB_NAMES = { "LeftArm", "RightArm", "LeftLeg", "RightLeg" }
    local ALL_PART_NAMES = { "LeftArm", "RightArm", "LeftLeg", "RightLeg", "Torso", "Head" }

    ------------------------------------------------------------------------
    -- ENGINE STATE (public tables are intentionally exposed)
    ------------------------------------------------------------------------
    local Engine = {
        version = "1.1.2",
        config = config,
        defaults = DEFAULT_CONFIG,
        constants = {
            JOINT = JOINT,
            R6_PART_NAME = R6_PART_NAME,
            LIMB_NAMES = LIMB_NAMES,
            ALL_PART_NAMES = ALL_PART_NAMES,
        },

        player = player,
        character = character,
        rig = nil,
        fakeRootPart = nil,
        fakeTorso = nil,
        fakeHead = nil,
        torsoWeld = nil,
        animationController = nil,
        animator = nil,

        parts = {},
        motors = {},
        states = {},
        nativeTracks = {},
        nativeAnimations = {},
        nativeTrackName = nil,
        nativeAnimator = nil,
        tools = {},
        Joints = {},
        joints = {},
        poseLibrary = {},
        motorDefaults = {},
        _motorOverrides = {},
        _lastMotorApplied = {},
        _motorControlConnection = nil,

        autoMirror = true,
        playerMirrorEnabled = false,
        playerMirrorDebug = { animatorCount = 0, trackCount = 0 },

        _started = false,
        _destroying = false,
        _heartbeatConnection = nil,
        _characterConnection = nil,
        _mirrorConnection = nil,
        _characterDescendantConnection = nil,
        _toolPoseConnection = nil,
        _toolPoseBaseTransform = nil,
        _toolConnections = {},
        _sourceAnimatorConnections = {},
        _mirroredSourceTracks = {},
        _sourceMotorMap = nil,
        _toolPoseAlpha = 0,
        _simulationRadiusGeneration = 0,
        _simulationRadiusEnabled = false,
        _lastStatus = nil,
    }

    ------------------------------------------------------------------------
    -- SMALL HELPERS
    ------------------------------------------------------------------------
    local function status(message)
        Engine._lastStatus = tostring(message)
        if config.debug.printStatus then
            print("[ReanimateAlignEngine] " .. Engine._lastStatus)
        end
    end

    local function safeDisconnect(connection)
        if connection then
            pcall(function() connection:Disconnect() end)
        end
    end

    local function safeDestroy(object)
        if object then
            pcall(function() object:Destroy() end)
        end
    end

    local function getHumanoid()
        return character and character:FindFirstChildOfClass("Humanoid") or nil
    end

    -- Deliberately strict: this engine's fake skeleton, joint basis and native
    -- animation set are classic six-part R6. It does not silently retarget R15.
    local REQUIRED_R6_MOTORS = {
        "RootJoint", "Neck", "Right Shoulder", "Left Shoulder", "Right Hip", "Left Hip",
    }

    local function validateR6Character(model)
        model = model or character
        if not model or not model:IsA("Model") then
            return false, "Character model is missing"
        end
        local humanoid = model:FindFirstChildOfClass("Humanoid")
        if not humanoid then
            return false, "Character has no Humanoid"
        end
        if humanoid.RigType ~= Enum.HumanoidRigType.R6 then
            return false, "R6 only: current Humanoid.RigType is " .. tostring(humanoid.RigType)
        end
        for _, name in ipairs({ "HumanoidRootPart", "Torso", "Head" }) do
            local part = model:FindFirstChild(name)
            if not part or not part:IsA("BasePart") then
                return false, "R6 body part is missing: " .. name
            end
        end
        local expectedJoints = {
            RootJoint = { "HumanoidRootPart", "Torso" },
            Neck = { "Torso", "Head" },
            ["Right Shoulder"] = { "Torso", "Right Arm" },
            ["Left Shoulder"] = { "Torso", "Left Arm" },
            ["Right Hip"] = { "Torso", "Right Leg" },
            ["Left Hip"] = { "Torso", "Left Leg" },
        }
        local found = {}
        for _, descendant in ipairs(model:GetDescendants()) do
            if descendant:IsA("Motor6D") and expectedJoints[descendant.Name]
                and (not Engine.rig or not descendant:IsDescendantOf(Engine.rig)) then
                found[descendant.Name] = descendant
            end
        end
        for name, expected in pairs(expectedJoints) do
            local motor = found[name]
            if not motor then return false, "R6 Motor6D is missing: " .. name end
            if not motor.Part0 or not motor.Part1
                or motor.Part0.Name ~= expected[1] or motor.Part1.Name ~= expected[2] then
                return false, "Invalid R6 joint endpoints for Motor6D: " .. name
            end
        end
        return true
    end

    local function waitForR6Character(model, timeout)
        if not model then return false, "Character model is missing" end
        timeout = tonumber(timeout) or 10
        local deadline = os.clock() + timeout
        local function waitChild(parent, name)
            if not parent then return nil end
            local existing = parent:FindFirstChild(name)
            if existing then return existing end
            return parent:WaitForChild(name, math.max(0, deadline - os.clock()))
        end

        local humanoid = waitChild(model, "Humanoid")
        if not humanoid then return false, "Humanoid did not load" end
        if humanoid.RigType ~= Enum.HumanoidRigType.R6 then
            return false, "R6 only: current Humanoid.RigType is " .. tostring(humanoid.RigType)
        end
        local root = waitChild(model, "HumanoidRootPart")
        local torso = waitChild(model, "Torso")
        local head = waitChild(model, "Head")
        if not root or not torso or not head then
            return false, "R6 body parts did not finish loading before timeout"
        end
        for _, name in ipairs(REQUIRED_R6_MOTORS) do
            local parent = name == "RootJoint" and root or torso
            if not waitChild(parent, name) then
                return false, "R6 Motor6D did not load: " .. name
            end
        end
        return validateR6Character(model)
    end

    local function getRootPart()
        local root = character and character:FindFirstChild("HumanoidRootPart")
        return root and root:IsA("BasePart") and root or nil
    end

    local function getBackpack(waitForIt)
        return player:FindFirstChildOfClass("Backpack")
            or (waitForIt and player:WaitForChild("Backpack"))
    end

    local function isBasePart(instance)
        return instance ~= nil and instance:IsA("BasePart")
    end

    local function hasHumanoidAncestor(part)
        local model = part and part:FindFirstAncestorOfClass("Model")
        return model ~= nil and model:FindFirstChildOfClass("Humanoid") ~= nil
    end

    local function normalizeAnimationId(id)
        local value = tostring(id or ""):gsub("%s+", "")
        value = value:gsub("^rbxassetid://", "")
        if value == "" or not value:match("^%d+$") then
            return nil
        end
        return value
    end

    local function getMotorByName(model, motorName)
        if not model then return nil end
        for _, descendant in ipairs(model:GetDescendants()) do
            if descendant:IsA("Motor6D") and descendant.Name == motorName then
                return descendant
            end
        end
        return nil
    end

    ------------------------------------------------------------------------
    -- ATTACHMENT STATE / CLEANUP
    ------------------------------------------------------------------------
    local function ensureAttachState(partName)
        if not Engine.states[partName] then
            Engine.states[partName] = {
                targetPart = nil,
                alignPos = nil,
                alignOri = nil,
                attachments = {},
                originalProperties = nil,
                limbAttachment = nil,
            }
        end
        return Engine.states[partName]
    end

    function Engine:Detach(partName)
        local state = self.states[partName]
        if not state then return false end

        safeDestroy(state.alignPos)
        safeDestroy(state.alignOri)
        for _, attachment in ipairs(state.attachments or {}) do
            safeDestroy(attachment)
        end

        local target = state.targetPart
        local original = state.originalProperties
        if target and target.Parent and original then
            pcall(function()
                target.Anchored = original.Anchored
                target.Massless = original.Massless
                target.CanCollide = original.CanCollide
            end)
        end

        state.targetPart = nil
        state.alignPos = nil
        state.alignOri = nil
        state.attachments = {}
        state.originalProperties = nil
        state.limbAttachment = nil
        return true
    end

    function Engine:DetachAll()
        for _, partName in ipairs(ALL_PART_NAMES) do
            self:Detach(partName)
        end
        return true
    end

    ------------------------------------------------------------------------
    -- FAKE RIG CREATION
    ------------------------------------------------------------------------
    local function getNeutralRootToTorsoOffset(rootPart)
        if config.rig.rootToTorsoOffset then
            return config.rig.rootToTorsoOffset
        end

        local rootJoint = getMotorByName(character, "RootJoint")
        if rootJoint and rootJoint.Part0 == rootPart then
            -- Use the neutral bind frames, never a currently animated pose.
            return rootJoint.C0 * rootJoint.C1:Inverse()
        end

        local torso = character and character:FindFirstChild("Torso")
        if torso and torso:IsA("BasePart") then
            return rootPart.CFrame:ToObjectSpace(torso.CFrame)
        end
        return CFrame.new(0, 1, 0)
    end

    local function makeRigPart(name, size, frame, parent, transparency)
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

    function Engine:EnsureRig()
        local valid, validationError = validateR6Character(character)
        if not valid then return nil, validationError end

        if self.rig and self.rig.Parent and self.fakeRootPart and self.fakeRootPart.Parent
            and self.fakeTorso and self.fakeTorso.Parent then
            self.parts.Torso = self.fakeTorso
            ensureAttachState("Torso")
            return self.rig
        end

        local playerRoot = getRootPart()
        if not playerRoot then
            return nil, "HumanoidRootPart не найден"
        end

        safeDestroy(self.rig)
        safeDestroy(self.torsoWeld)

        local rootToTorso = getNeutralRootToTorsoOffset(playerRoot)
        local parent = config.rig.parentToCharacter and character or workspace

        local rig = Instance.new("Model")
        rig.Name = config.rig.name
        rig.Parent = parent

        local fakeRoot = makeRigPart(
            "HumanoidRootPart", config.rig.rootSize,
            playerRoot.CFrame, rig, config.rig.invisibleTransparency
        )
        local fakeTorso = makeRigPart(
            "Torso", config.rig.torsoSize,
            playerRoot.CFrame * rootToTorso, rig, config.rig.invisibleTransparency
        )

        local rootWeld = Instance.new("Weld")
        rootWeld.Name = "FakeRootWeld"
        rootWeld.Part0 = playerRoot
        rootWeld.Part1 = fakeRoot
        rootWeld.C0 = CFrame.identity
        rootWeld.C1 = CFrame.identity
        rootWeld.Parent = playerRoot

        local rootMotor = Instance.new("Motor6D")
        rootMotor.Name = "RootJoint"
        rootMotor.Part0 = fakeRoot
        rootMotor.Part1 = fakeTorso
        rootMotor.C0 = rootToTorso
        rootMotor.C1 = CFrame.identity
        rootMotor.Parent = fakeRoot

        local controller = Instance.new("AnimationController")
        controller.Name = "AnimationController"
        controller.Parent = rig

        local animator = Instance.new("Animator")
        animator.Name = "Animator"
        animator.Parent = controller

        self.rig = rig
        self.fakeRootPart = fakeRoot
        self.fakeTorso = fakeTorso
        self.torsoWeld = rootWeld
        self.animationController = controller
        self.animator = animator
        self.motors.RootJoint = rootMotor
        self.parts.Torso = fakeTorso
        ensureAttachState("Torso")

        return rig
    end

    local function getFakeLimbColor(side)
        if config.rig.limbColorFromBodyColors then
            local bodyColors = character and character:FindFirstChildOfClass("BodyColors")
            if bodyColors then
                local ok, color = pcall(function()
                    return side == "Left" and bodyColors.LeftArmColor3 or bodyColors.RightArmColor3
                end)
                if ok and typeof(color) == "Color3" then return color end
            end
        end

        local head = character and character:FindFirstChild("Head")
        if head and head:IsA("BasePart") then return head.Color end
        return config.rig.fallbackColor
    end

    function Engine:EnsureLimb(limbName)
        if not table.find(LIMB_NAMES, limbName) then
            return nil, "Неизвестная конечность: " .. tostring(limbName)
        end

        local rig, rigError = self:EnsureRig()
        if not rig then return nil, rigError end

        local jointName = JOINT[limbName]
        if self.parts[limbName] and self.parts[limbName].Parent
            and self.motors[jointName] and self.motors[jointName].Parent then
            return self.parts[limbName], self.motors[jointName]
        end

        local partName = R6_PART_NAME[limbName]
        local side = limbName:sub(1, 4) == "Left" and "Left" or "Right"
        local fakePart = makeRigPart(
            partName, config.rig.limbSize,
            self.fakeTorso.CFrame, rig, config.rig.hiddenTransparency
        )
        fakePart.Color = getFakeLimbColor(side)

        local c0, c1
        if limbName == "LeftArm" then
            c0 = CFrame.new(-1, 0.5, 0) * CFrame.Angles(0, math.rad(-90), 0)
            c1 = CFrame.new(0.5, 0.5, 0) * CFrame.Angles(0, math.rad(-90), 0)
        elseif limbName == "RightArm" then
            c0 = CFrame.new(1, 0.5, 0) * CFrame.Angles(0, math.rad(90), 0)
            c1 = CFrame.new(-0.5, 0.5, 0) * CFrame.Angles(0, math.rad(90), 0)
        elseif limbName == "LeftLeg" then
            c0 = CFrame.new(-1, -1, 0) * CFrame.Angles(0, math.rad(-90), 0)
            c1 = CFrame.new(-0.5, 1, 0) * CFrame.Angles(0, math.rad(-90), 0)
        elseif limbName == "RightLeg" then
            c0 = CFrame.new(1, -1, 0) * CFrame.Angles(0, math.rad(90), 0)
            c1 = CFrame.new(0.5, 1, 0) * CFrame.Angles(0, math.rad(90), 0)
        end

        local motor = Instance.new("Motor6D")
        motor.Name = jointName
        motor.Part0 = self.fakeTorso
        motor.Part1 = fakePart
        motor.C0 = c0
        motor.C1 = c1
        motor.Transform = CFrame.identity
        motor.Parent = self.fakeTorso

        self.parts[limbName] = fakePart
        self.motors[jointName] = motor
        ensureAttachState(limbName)
        return fakePart, motor
    end

    function Engine:EnsureHead()
        local rig, rigError = self:EnsureRig()
        if not rig then return nil, rigError end

        if self.fakeHead and self.fakeHead.Parent and self.motors.Neck and self.motors.Neck.Parent then
            self.parts.Head = self.fakeHead
            ensureAttachState("Head")
            return self.fakeHead, self.motors.Neck
        end

        local head = makeRigPart(
            "Head", config.rig.headSize,
            self.fakeTorso.CFrame * CFrame.new(0, 1.5, 0), rig,
            config.rig.invisibleTransparency
        )
        local sourceHead = character and character:FindFirstChild("Head")
        if sourceHead and sourceHead:IsA("BasePart") then
            head.Color = sourceHead.Color
        end

        local neck = Instance.new("Motor6D")
        neck.Name = "Neck"
        neck.Part0 = self.fakeTorso
        neck.Part1 = head
        neck.C0 = CFrame.new(0, 1, 0)
        neck.C1 = CFrame.new(0, -0.5, 0)
        neck.Parent = self.fakeTorso

        self.fakeHead = head
        self.parts.Head = head
        self.motors.Neck = neck
        ensureAttachState("Head")
        return head, neck
    end

    function Engine:EnsureAllParts()
        local rig, err = self:EnsureRig()
        if not rig then return false, err end
        for _, name in ipairs(LIMB_NAMES) do
            local part, limbError = self:EnsureLimb(name)
            if not part then return false, limbError end
        end
        local head, headError = self:EnsureHead()
        if not head then return false, headError end
        if self.RefreshJointHandles then self:RefreshJointHandles() end
        return true
    end

    ------------------------------------------------------------------------
    -- ALIGN PIPELINE
    ------------------------------------------------------------------------
    function Engine:Attach(partName, target, targetAttachmentCFrame, limbAttachmentCFrame, overrides)
        if not table.find(ALL_PART_NAMES, partName) then
            return false, "Неизвестная часть FakeRig: " .. tostring(partName)
        end
        if not isBasePart(target) or not target.Parent then
            return false, "Цель должна быть существующим BasePart"
        end
        if target:IsDescendantOf(character) then
            return false, "Нельзя прикрепить часть собственного персонажа/FakeRig к самому себе"
        end
        if config.align.rejectFullyTransparent and target.Transparency == 1 then
            return false, "Выбранная деталь полностью прозрачна"
        end
        if target.Anchored and not config.align.allowAnchoredTargets then
            return false, "Anchored-детали запрещены настройкой allowAnchoredTargets"
        end

        local fakePart
        if partName == "Torso" then
            fakePart = self:EnsureRig() and self.fakeTorso
        elseif partName == "Head" then
            fakePart = self:EnsureHead()
        else
            fakePart = self:EnsureLimb(partName)
        end
        if not fakePart then return false, "Не удалось создать FakeRig-часть" end

        self:Detach(partName)
        local state = ensureAttachState(partName)
        state.targetPart = target
        state.originalProperties = {
            Anchored = target.Anchored,
            Massless = target.Massless,
            CanCollide = target.CanCollide,
        }

        local ok, propertyError = pcall(function()
            target.Anchored = false
            target.Massless = true
            target.CanCollide = false
        end)
        if not ok then
            self:Detach(partName)
            return false, "Не удалось изменить свойства выбранной детали: " .. tostring(propertyError)
        end

        local targetAttachment = Instance.new("Attachment")
        targetAttachment.Name = "RAE_TargetAttachment_" .. partName
        targetAttachment.CFrame = targetAttachmentCFrame or CFrame.identity
        targetAttachment.Parent = target

        local limbAttachment = Instance.new("Attachment")
        limbAttachment.Name = "RAE_FakeAttachment_" .. partName
        limbAttachment.CFrame = limbAttachmentCFrame or CFrame.identity
        limbAttachment.Parent = fakePart

        local settings = {}
        for key, value in pairs(config.align) do settings[key] = value end
        for key, value in pairs(overrides or {}) do settings[key] = value end

        local alignPos = Instance.new("AlignPosition")
        alignPos.Name = "RAE_AlignPosition_" .. partName
        alignPos.Mode = Enum.PositionAlignmentMode.TwoAttachment
        alignPos.Attachment0 = targetAttachment
        alignPos.Attachment1 = limbAttachment
        alignPos.RigidityEnabled = settings.rigidityEnabled
        alignPos.ReactionForceEnabled = settings.reactionForceEnabled
        alignPos.ApplyAtCenterOfMass = settings.applyAtCenterOfMass
        alignPos.MaxForce = settings.maxForce
        alignPos.Responsiveness = settings.responsiveness
        alignPos.Parent = fakePart

        local alignOri = Instance.new("AlignOrientation")
        alignOri.Name = "RAE_AlignOrientation_" .. partName
        alignOri.Mode = Enum.OrientationAlignmentMode.TwoAttachment
        alignOri.Attachment0 = targetAttachment
        alignOri.Attachment1 = limbAttachment
        alignOri.RigidityEnabled = settings.rigidityEnabled
        alignOri.ReactionTorqueEnabled = settings.reactionTorqueEnabled
        alignOri.MaxTorque = settings.maxTorque
        alignOri.Responsiveness = settings.responsiveness
        alignOri.Parent = fakePart

        state.alignPos = alignPos
        state.alignOri = alignOri
        state.attachments = { targetAttachment, limbAttachment }
        state.limbAttachment = limbAttachment

        status(target.Name .. " → FakeRig." .. partName)
        return true, state
    end

    function Engine:AttachByName(partName, targetName, recursive)
        local target = workspace:FindFirstChild(targetName, recursive == true)
        if not isBasePart(target) then
            return false, "В Workspace не найдена деталь " .. tostring(targetName)
        end
        return self:Attach(partName, target)
    end

    -- Exact original selection contract: accept ANY world BasePart except
    -- Transparency == 1 and this LocalPlayer's own character/FakeRig.
    -- Mouse.Target remains the preferred path. Some executors/games report nil
    -- for CanQuery=false parts, so a geometric OBB ray fallback is used only
    -- when Mouse.Target is unavailable/rejected. This fallback does not filter
    -- CanCollide, CanQuery, CanTouch, Anchored, Name, or partial transparency.
    local function rayPartDistance(origin, direction, part, maxDistance)
        local ok, distance = pcall(function()
            local cf = part.CFrame
            local localOrigin = cf:PointToObjectSpace(origin)
            local localDirection = cf:VectorToObjectSpace(direction)
            local half = part.Size * 0.5
            local tMin, tMax = -math.huge, math.huge
            local axes = {
                {localOrigin.X, localDirection.X, half.X},
                {localOrigin.Y, localDirection.Y, half.Y},
                {localOrigin.Z, localDirection.Z, half.Z},
            }
            for _, axis in ipairs(axes) do
                local o, d, h = axis[1], axis[2], axis[3]
                if math.abs(d) < 1e-8 then
                    if o < -h or o > h then return nil end
                else
                    local a = (-h - o) / d
                    local b = ( h - o) / d
                    if a > b then a, b = b, a end
                    if a > tMin then tMin = a end
                    if b < tMax then tMax = b end
                    if tMin > tMax then return nil end
                end
            end
            if tMax < 0 then return nil end
            local hitDistance = tMin >= 0 and tMin or tMax
            if hitDistance > maxDistance then return nil end
            return hitDistance
        end)
        return ok and distance or nil
    end

    function Engine:PickPartFromMouse(maxDistance)
        local function selectable(part)
            return isBasePart(part)
                and part.Parent ~= nil
                and part:IsDescendantOf(workspace)
                and part.Transparency ~= 1
                and not (character and part:IsDescendantOf(character))
        end

        local selected
        pcall(function() selected = mouse.Target end)
        if selectable(selected) then
            return selected
        end

        local unitRay
        pcall(function() unitRay = mouse.UnitRay end)
        if not unitRay then return nil end

        local origin = unitRay.Origin
        local direction = unitRay.Direction
        if direction.Magnitude < 1e-6 then return nil end
        direction = direction.Unit
        local limit = math.clamp(tonumber(maxDistance) or 2048, 1, 8192)
        local nearest, nearestDistance = nil, limit

        -- This is called only on Tool.Activated, not every frame. It deliberately
        -- checks all BaseParts so CanQuery=false or non-collidable targets remain
        -- selectable; the sole transparency rule is exactly Transparency == 1.
        for _, descendant in ipairs(workspace:GetDescendants()) do
            if selectable(descendant) then
                local distance = rayPartDistance(origin, direction, descendant, nearestDistance)
                if distance and distance < nearestDistance then
                    nearest, nearestDistance = descendant, distance
                end
            end
        end
        return nearest
    end

    function Engine:AttachToMouseTarget(partName, options)
        options = options or {}
        local target = options.target or self:PickPartFromMouse(options.maxDistance)
        if not isBasePart(target) then return false, "Не найден видимый BasePart под курсором" end
        return self:Attach(
            partName,
            target,
            options.targetAttachmentCFrame,
            options.limbAttachmentCFrame,
            options.align
        )
    end

    function Engine:AttachMany(mapping, options)
        if type(mapping) ~= "table" then return false, "mapping must be a table" end
        local results = {}
        local allOk = true
        for partName, target in pairs(mapping) do
            local ok, result = self:Attach(partName, target,
                options and options.targetAttachmentCFrame,
                options and options.limbAttachmentCFrame,
                options and options.align)
            results[partName] = { ok = ok, result = result }
            if not ok then allOk = false end
        end
        return allOk, results
    end

    function Engine:SetAlignOffsets(partName, targetOffset, fakeOffset)
        local state = self.states[partName]
        if not state or not state.targetPart then return false, "Part is not attached" end
        local targetAttachment = state.attachments and state.attachments[1]
        local fakeAttachment = state.limbAttachment
        if targetAttachment and targetOffset then targetAttachment.CFrame = targetOffset end
        if fakeAttachment and fakeOffset then fakeAttachment.CFrame = fakeOffset end
        return true, state
    end

    function Engine:SetAlignProperties(partName, properties)
        local state = self.states[partName]
        if not state or not state.alignPos or not state.alignOri then
            return false, "Part is not attached"
        end
        if type(properties) ~= "table" then return false, "properties must be a table" end
        local propertyMap = {
            RigidityEnabled = { state.alignPos, state.alignOri },
            Responsiveness = { state.alignPos, state.alignOri },
            MaxForce = { state.alignPos },
            MaxTorque = { state.alignOri },
            ApplyAtCenterOfMass = { state.alignPos },
            ReactionForceEnabled = { state.alignPos },
            ReactionTorqueEnabled = { state.alignOri },
        }
        for property, value in pairs(properties) do
            local objects = propertyMap[property]
            if objects then
                for _, object in ipairs(objects) do
                    pcall(function() object[property] = value end)
                end
            end
        end
        return true, state
    end

    function Engine:GetAttachedTargets()
        local result = {}
        for partName, state in pairs(self.states) do
            if state.targetPart and state.targetPart.Parent then
                result[partName] = state.targetPart
            end
        end
        return result
    end

    ------------------------------------------------------------------------
    -- TOOL-BASED PART PICKER (no GUI)
    ------------------------------------------------------------------------
    function Engine:RemoveSelectionTools()
        for _, connection in ipairs(self._toolConnections) do
            safeDisconnect(connection)
        end
        table.clear(self._toolConnections)

        for _, tool in ipairs(self.tools) do
            safeDestroy(tool)
        end
        table.clear(self.tools)

        -- Also remove tagged tools left by an earlier execution.
        local backpack = getBackpack(false)
        local containers = {}
        if backpack then table.insert(containers, backpack) end
        if character then table.insert(containers, character) end
        for _, container in ipairs(containers) do
            for _, child in ipairs(container:GetChildren()) do
                if child:IsA("Tool") and child:GetAttribute("RAESelectionTool") == true then
                    safeDestroy(child)
                end
            end
        end
    end

    function Engine:CreateSelectionTools()
        if not config.tools.enabled then return false, "Tools disabled in config" end
        self:RemoveSelectionTools()

        local container = config.tools.parentToBackpack and getBackpack(true) or character
        for _, partName in ipairs(config.tools.names) do
            if table.find(ALL_PART_NAMES, partName) then
                local tool = Instance.new("Tool")
                tool.Name = partName
                tool.ToolTip = config.tools.tooltipPrefix .. partName
                tool.RequiresHandle = false
                tool.CanBeDropped = false
                tool:SetAttribute("RAESelectionTool", true)
                tool:SetAttribute("RAEPartName", partName)
                tool.Parent = container

                local connection = tool.Activated:Connect(function()
                    local selected = self:PickPartFromMouse()
                    if not selected then
                        status("Attach " .. partName .. " failed: no selectable BasePart under cursor (Transparency must not equal 1)")
                        return
                    end
                    local ok, message = self:Attach(partName, selected)
                    if not ok then
                        status("Attach " .. partName .. " failed: " .. tostring(message))
                    else
                        status(selected.Name .. " → FakeRig." .. partName)
                    end
                end)

                table.insert(self._toolConnections, connection)
                table.insert(self.tools, tool)
            end
        end

        status("Создано инструментов выбора: " .. tostring(#self.tools))
        return true, self.tools
    end

    ------------------------------------------------------------------------
    -- STANDARD R6 ANIMATION CONTROLLER
    ------------------------------------------------------------------------
    local function stopNativeTracks(fadeTime)
        fadeTime = fadeTime or 0
        for _, track in pairs(Engine.nativeTracks) do
            if track and track.IsPlaying then
                pcall(function() track:Stop(fadeTime) end)
            end
        end
        Engine.nativeTrackName = nil
    end

    function Engine:StopAnimations(fadeTime)
        stopNativeTracks(fadeTime or 0.1)
        if self.animator then
            pcall(function()
                for _, track in ipairs(self.animator:GetPlayingAnimationTracks()) do
                    track:Stop(fadeTime or 0.1)
                end
            end)
        end
    end

    local function destroyNativeTracks()
        stopNativeTracks(0)
        for name, track in pairs(Engine.nativeTracks) do
            safeDestroy(track)
            Engine.nativeTracks[name] = nil
        end
        for name, animation in pairs(Engine.nativeAnimations) do
            safeDestroy(animation)
            Engine.nativeAnimations[name] = nil
        end
        Engine.nativeAnimator = nil
    end

    function Engine:LoadDefaultAnimations()
        if not self.animator then return false, "Animator FakeRig ещё не создан" end
        if self.nativeAnimator == self.animator and next(self.nativeTracks) ~= nil then
            return true
        end

        destroyNativeTracks()
        for name, settings in pairs(config.animations.tracks) do
            local animationId = normalizeAnimationId(settings.id)
            if animationId then
                local animation = Instance.new("Animation")
                animation.Name = "RAE_Default_" .. name
                animation.AnimationId = "rbxassetid://" .. animationId
                animation.Parent = self.animationController or self.rig

                local ok, trackOrError = pcall(function()
                    return self.animator:LoadAnimation(animation)
                end)
                if ok and trackOrError then
                    local track = trackOrError
                    track.Priority = settings.priority or Enum.AnimationPriority.Movement
                    track.Looped = settings.looped == true
                    self.nativeAnimations[name] = animation
                    self.nativeTracks[name] = track
                else
                    safeDestroy(animation)
                    if config.debug.warnOnAnimationLoadFailure then
                        warn("[ReanimateAlignEngine] Failed to load " .. name .. ": " .. tostring(trackOrError))
                    end
                end
            end
        end

        self.nativeAnimator = self.animator
        return next(self.nativeTracks) ~= nil
    end

    function Engine:PlayDefault(name, speed, fadeTime, weight)
        local track = self.nativeTracks[name]
        if not track then return false, "Не загружен default track: " .. tostring(name) end

        fadeTime = fadeTime == nil and config.animations.fadeTime or fadeTime
        if self.nativeTrackName == name and track.IsPlaying then
            if speed then track:AdjustSpeed(speed) end
            return true, track
        end

        for otherName, otherTrack in pairs(self.nativeTracks) do
            if otherName ~= name and otherTrack.IsPlaying then
                otherTrack:Stop(fadeTime)
            end
        end

        track:Play(fadeTime, weight or 1, speed or 1)
        self.nativeTrackName = name
        return true, track
    end

    local function updateNativeLocomotion()
        if not Engine._started or not config.animations.enabled or not Engine.autoMirror
            or Engine.playerMirrorEnabled then
            return
        end

        if not Engine.motors["Right Shoulder"] or not Engine.motors["Left Shoulder"]
            or not Engine.motors["Right Hip"] or not Engine.motors["Left Hip"] then
            return
        end
        if not Engine:LoadDefaultAnimations() then return end

        local humanoid = getHumanoid()
        if not humanoid then return end

        local state = humanoid:GetState()
        if state == Enum.HumanoidStateType.Seated then
            if not Engine:PlayDefault("Sit", 1) then Engine:PlayDefault("Idle", 1) end
            return
        elseif state == Enum.HumanoidStateType.Swimming then
            local moving = humanoid.MoveDirection.Magnitude > 0.06
            if moving then
                Engine:PlayDefault("Swim", math.clamp(humanoid.MoveDirection.Magnitude * 1.15, 0.45, 1.25))
            else
                if not Engine:PlayDefault("SwimIdle", 1) then Engine:PlayDefault("Idle", 1) end
            end
            return
        elseif state == Enum.HumanoidStateType.Climbing then
            local root = getRootPart()
            local verticalSpeed = root and math.abs(root.AssemblyLinearVelocity.Y) or 0
            local hasInput = humanoid.MoveDirection.Magnitude > 0.05
            if not hasInput or verticalSpeed < 0.2 then
                if not Engine:PlayDefault("Idle", 1) then stopNativeTracks(0.1) end
            else
                Engine:PlayDefault("Climb", math.clamp(verticalSpeed / 7, 0.5, 1.5))
            end
            return
        elseif state == Enum.HumanoidStateType.Jumping then
            if not Engine:PlayDefault("Jump", 1) then Engine:PlayDefault("Fall", 1) end
            return
        elseif state == Enum.HumanoidStateType.Freefall then
            local jumpTrack = Engine.nativeTracks.Jump
            if jumpTrack and jumpTrack.IsPlaying then return end
            if not Engine:PlayDefault("Fall", 1) then Engine:PlayDefault("Idle", 1) end
            return
        end

        local root = getRootPart()
        local horizontalSpeed = 0
        if root then
            local velocity = root.AssemblyLinearVelocity
            horizontalSpeed = Vector3.new(velocity.X, 0, velocity.Z).Magnitude
        end

        local moving = humanoid.MoveDirection.Magnitude > 0.04 or horizontalSpeed > 1
        if moving and humanoid.FloorMaterial ~= Enum.Material.Air then
            local reference = math.max(0.01, config.animations.walkReferenceSpeed)
            local speed = math.clamp(horizontalSpeed / reference, 0.7, 1.6)
            Engine:PlayDefault("Walk", speed)
        else
            local idleName = Engine.nativeTrackName
            if idleName ~= "Idle" and idleName ~= "IdleAlt" then
                idleName = (math.random() < config.animations.idleAltChance) and "IdleAlt" or "Idle"
            end
            if not Engine:PlayDefault(idleName, 1) then Engine:PlayDefault("Idle", 1) end
        end
    end

    function Engine:SetDefaultAnimationsEnabled(enabled)
        config.animations.enabled = enabled == true
        if not config.animations.enabled then
            stopNativeTracks(0.1)
        else
            self.autoMirror = true
            self:LoadDefaultAnimations()
        end
        return config.animations.enabled
    end

    function Engine:LoadAnimation(animationOrId)
        if not self.animator then return nil, "Animator FakeRig ещё не создан" end
        local animation = animationOrId
        local owned = false
        if type(animationOrId) == "string" or type(animationOrId) == "number" then
            local id = normalizeAnimationId(animationOrId)
            if not id then return nil, "Некорректный AnimationId" end
            animation = Instance.new("Animation")
            animation.AnimationId = "rbxassetid://" .. id
            animation.Parent = self.animationController or self.rig
            owned = true
        end
        if not animation or not animation:IsA("Animation") then
            return nil, "Передай Animation instance или numeric/string AnimationId"
        end
        local ok, trackOrError = pcall(function()
            return self.animator:LoadAnimation(animation)
        end)
        if not ok then
            if owned then safeDestroy(animation) end
            return nil, trackOrError
        end
        if owned then
            self._ownedAnimations = self._ownedAnimations or {}
            table.insert(self._ownedAnimations, animation)
        end
        return trackOrError
    end

    function Engine:PlayAnimation(animationOrId, options)
        options = options or {}
        if options.stopMirror ~= false and self.playerMirrorEnabled then
            self:StopPlayerMirror(true)
        end
        if options.stopDefault ~= false then
            stopNativeTracks(options.fadeTime or 0.1)
            self.autoMirror = false
        end

        local track, err = self:LoadAnimation(animationOrId)
        if not track then return nil, err end
        if options.priority then track.Priority = options.priority end
        if options.looped ~= nil then track.Looped = options.looped == true end
        local ok, playError = pcall(function()
            track:Play(options.fadeTime or 0.12, options.weight or 1, options.speed or 1)
        end)
        if not ok then
            safeDestroy(track)
            return nil, playError
        end
        return track
    end

    function Engine:ResumeDefaultAnimations()
        self.autoMirror = true
        config.animations.enabled = true
        self:LoadDefaultAnimations()
        return true
    end

    ------------------------------------------------------------------------
    -- OPTIONAL PLAYER ANIMATION MIRROR (STRICT R6 -> FAKE R6)
    ------------------------------------------------------------------------
    local function buildSourceMotorMap(sourceCharacter)
        local valid, validationError = validateR6Character(sourceCharacter)
        if not valid then return nil, validationError end

        local result = {}
        for _, motorName in ipairs(REQUIRED_R6_MOTORS) do
            local sourceMotor = nil
            for _, descendant in ipairs(sourceCharacter:GetDescendants()) do
                if descendant:IsA("Motor6D") and descendant.Name == motorName
                    and descendant.Part0 and descendant.Part1
                    and not descendant:FindFirstAncestorOfClass("Accessory")
                    and not descendant:FindFirstAncestorOfClass("Tool")
                    and (not Engine.rig or not descendant:IsDescendantOf(Engine.rig)) then
                    sourceMotor = descendant
                    break
                end
            end
            if not sourceMotor then
                return nil, "Source R6 Motor6D is missing: " .. motorName
            end
            if sourceMotor and sourceMotor.Part0 and sourceMotor.Part1 then
                result[motorName] = {
                    main = sourceMotor,
                    mainBaseC0 = sourceMotor.C0,
                    mainBaseC1 = sourceMotor.C1,
                    extras = {},
                    extraBases = {},
                }
            end
        end
        return result
    end

    local function motorRelativePose(sourceMotor, baseC0, baseC1)
        if not sourceMotor or not sourceMotor.Parent then
            return CFrame.identity, CFrame.identity
        end
        baseC0 = baseC0 or sourceMotor.C0
        baseC1 = baseC1 or sourceMotor.C1
        local neutral = baseC0 * baseC1:Inverse()
        local current = sourceMotor.C0 * sourceMotor.Transform * sourceMotor.C1:Inverse()
        return current, neutral
    end

    local function getToolHoldOffset(motor)
        if not motor then return CFrame.identity end
        local basis = motor.C0.Rotation
        local worldForwardRaise = CFrame.Angles(math.rad(78), 0, 0)
        return basis:Inverse() * worldForwardRaise * basis
    end

    local function characterHasEquippedTool(sourceCharacter)
        if not sourceCharacter then return false end
        for _, child in ipairs(sourceCharacter:GetChildren()) do
            if child:IsA("Tool") and child.Name ~= "DeleteScript" then
                return true
            end
        end
        return false
    end

    local function readMirroredMotorPose(record, targetMotor, isRoot)
        if not record or not record.main or not record.main.Parent or not targetMotor then
            return CFrame.identity
        end
        local current, neutral = motorRelativePose(record.main, record.mainBaseC0, record.mainBaseC1)
        for index, extraMotor in ipairs(record.extras or {}) do
            if extraMotor and extraMotor.Parent then
                local base = record.extraBases and record.extraBases[index]
                local currentExtra, neutralExtra = motorRelativePose(
                    extraMotor,
                    base and base.c0 or nil,
                    base and base.c1 or nil
                )
                current = current * currentExtra
                neutral = neutral * neutralExtra
            end
        end

        local sourceDelta = current * neutral:Inverse()
        local targetC0 = targetMotor.C0
        local targetDelta = targetC0:Inverse() * sourceDelta * targetC0
        if isRoot then
            local position = targetDelta.Position
            local limit = config.mirror.rootTranslationLimit
            if position.Magnitude > limit then
                targetDelta = CFrame.new(position.Unit * limit) * targetDelta.Rotation
            end
        end
        return targetDelta
    end

    local function registerSourceTrack(sourceTrack)
        if not Engine.playerMirrorEnabled or not sourceTrack or Engine._mirroredSourceTracks[sourceTrack] then
            return
        end
        local ok, playing = pcall(function() return sourceTrack.IsPlaying end)
        if not ok or not playing then return end

        local record = { sourceTrack = sourceTrack }
        Engine._mirroredSourceTracks[sourceTrack] = record
        record.stoppedConnection = sourceTrack.Stopped:Connect(function()
            local current = Engine._mirroredSourceTracks[sourceTrack]
            if current == record then
                safeDisconnect(record.stoppedConnection)
                Engine._mirroredSourceTracks[sourceTrack] = nil
            end
        end)
    end

    local function isOwnAnimator(animator)
        return animator == Engine.animator
            or (Engine.rig and animator and animator:IsDescendantOf(Engine.rig))
    end

    local function getSourceAnimators(sourceCharacter)
        local result, seen = {}, {}
        local humanoid = sourceCharacter:FindFirstChildOfClass("Humanoid")
        local mainAnimator = humanoid and humanoid:FindFirstChildOfClass("Animator")
        if mainAnimator then
            table.insert(result, mainAnimator)
            seen[mainAnimator] = true
        end
        for _, descendant in ipairs(sourceCharacter:GetDescendants()) do
            if descendant:IsA("Animator") and not seen[descendant] and not isOwnAnimator(descendant) then
                table.insert(result, descendant)
                seen[descendant] = true
            end
        end
        return result
    end

    local function hookSourceAnimator(sourceAnimator, sourceCharacter)
        if not sourceAnimator or not sourceAnimator:IsA("Animator") or isOwnAnimator(sourceAnimator) then
            return false
        end
        if Engine._sourceAnimatorConnections[sourceAnimator] then return true end

        local ok, connection = pcall(function()
            return sourceAnimator.AnimationPlayed:Connect(function(sourceTrack)
                if not Engine.playerMirrorEnabled or character ~= sourceCharacter then return end
                task.defer(function()
                    if Engine.playerMirrorEnabled and character == sourceCharacter then
                        registerSourceTrack(sourceTrack)
                    end
                end)
            end)
        end)
        if not ok or not connection then return false end

        Engine._sourceAnimatorConnections[sourceAnimator] = connection
        Engine.playerMirrorDebug.animatorCount += 1
        local tracksOk, tracks = pcall(function() return sourceAnimator:GetPlayingAnimationTracks() end)
        if tracksOk and tracks then
            for _, track in ipairs(tracks) do registerSourceTrack(track) end
        end
        return true
    end

    function Engine:StopPlayerMirror(resumeNative)
        local wasEnabled = self.playerMirrorEnabled
        self.playerMirrorEnabled = false

        safeDisconnect(self._mirrorConnection)
        self._mirrorConnection = nil
        safeDisconnect(self._characterDescendantConnection)
        self._characterDescendantConnection = nil
        for animator, connection in pairs(self._sourceAnimatorConnections) do
            safeDisconnect(connection)
            self._sourceAnimatorConnections[animator] = nil
        end
        for track, record in pairs(self._mirroredSourceTracks) do
            safeDisconnect(record.stoppedConnection)
            self._mirroredSourceTracks[track] = nil
        end

        self._sourceMotorMap = nil
        self.playerMirrorDebug = { animatorCount = 0, trackCount = 0 }
        if wasEnabled then
            for _, motor in pairs(self.motors) do
                if motor and motor.Parent then motor.Transform = CFrame.identity end
            end
        end

        if resumeNative ~= false and wasEnabled then
            self.autoMirror = true
            self.nativeTrackName = nil
        end
        return true
    end

    function Engine:StartPlayerMirror()
        if self.playerMirrorEnabled then return true end
        local valid, validationError = validateR6Character(character)
        if not valid then return false, validationError end
        local ready, readyError = self:EnsureAllParts()
        if not ready then return false, readyError end

        local sourceCharacter = character
        local humanoid = getHumanoid()
        if not humanoid then return false, "У персонажа не найден Humanoid" end
        local animators = getSourceAnimators(sourceCharacter)
        if #animators == 0 then
            return false, "На персонаже не найден Animator"
        end

        stopNativeTracks(0.08)
        self.autoMirror = false
        self.playerMirrorEnabled = true
        self.playerMirrorDebug = { animatorCount = 0, trackCount = 0 }
        self._mirroredSourceTracks = {}
        self._sourceAnimatorConnections = {}
        self._toolPoseAlpha = 0
        local sourceMap, sourceMapError = buildSourceMotorMap(sourceCharacter)
        if not sourceMap then
            self.playerMirrorEnabled = false
            self.autoMirror = true
            return false, sourceMapError
        end
        self._sourceMotorMap = sourceMap

        for _, animator in ipairs(animators) do
            hookSourceAnimator(animator, sourceCharacter)
        end

        self._characterDescendantConnection = sourceCharacter.DescendantAdded:Connect(function(descendant)
            if descendant:IsA("Animator") and self.playerMirrorEnabled then
                hookSourceAnimator(descendant, sourceCharacter)
            elseif descendant:IsA("Motor6D") and self.playerMirrorEnabled then
                -- New accessory motors are not copied, but a rebuilt character rig is.
                self._sourceMotorMap = buildSourceMotorMap(sourceCharacter)
            end
        end)

        self._mirrorConnection = RunService.PreSimulation:Connect(function()
            if not self.playerMirrorEnabled or character ~= sourceCharacter then return end

            local activeTracks = 0
            for animator in pairs(self._sourceAnimatorConnections) do
                if animator and animator.Parent then
                    local ok, tracks = pcall(function() return animator:GetPlayingAnimationTracks() end)
                    if ok and tracks then
                        for _, track in ipairs(tracks) do
                            if track.IsPlaying then
                                activeTracks += 1
                                registerSourceTrack(track)
                            end
                        end
                    end
                end
            end

            local sourceMap = self._sourceMotorMap
            for targetName, targetMotor in pairs(self.motors) do
                if targetMotor and targetMotor.Parent then
                    local sourceRecord = sourceMap and sourceMap[targetName]
                    if sourceRecord then
                        targetMotor.Transform = readMirroredMotorPose(
                            sourceRecord, targetMotor, targetName == "RootJoint"
                        )
                    else
                        targetMotor.Transform = CFrame.identity
                    end
                end
            end

            if config.mirror.copyToolPose then
                if characterHasEquippedTool(sourceCharacter) then
                    self._toolPoseAlpha = math.min(1, self._toolPoseAlpha + 0.04)
                else
                    self._toolPoseAlpha = math.max(0, self._toolPoseAlpha - 0.06)
                end
                local rightShoulder = self.motors["Right Shoulder"]
                if rightShoulder and rightShoulder.Parent and self._toolPoseAlpha > 0 then
                    local pose = rightShoulder.Transform
                    local _, angle = pose.Rotation:ToAxisAngle()
                    if math.abs(angle) < math.rad(50) then
                        rightShoulder.Transform = pose:Lerp(
                            pose * getToolHoldOffset(rightShoulder), self._toolPoseAlpha
                        )
                    end
                end
            end
            self.playerMirrorDebug.trackCount = activeTracks
        end)

        self._lastMirrorCharacter = sourceCharacter
        if self._motorControlConnection then
            safeDisconnect(self._motorControlConnection)
            self._motorControlConnection = nil
        end
        if next(self._motorOverrides) ~= nil then self:StartMotorControlLoop() end
        status("Player mirror ON: R6 → FakeRig R6")
        return true
    end

    function Engine:SetPlayerMirrorEnabled(enabled)
        if enabled then return self:StartPlayerMirror() end
        return self:StopPlayerMirror(true)
    end

    -- Keep the original FakeRig tool-hold pose behavior when player mirroring
    -- is disabled. The base pose is snapshotted once so the offset never compounds.
    function Engine:StartToolPoseLoop()
        safeDisconnect(self._toolPoseConnection)
        self._toolPoseConnection = RunService.PreSimulation:Connect(function(dt)
            if not self._started or self.playerMirrorEnabled then
                self._toolPoseBaseTransform = nil
                self._toolPoseAlpha = 0
                return
            end

            local rightShoulder = self.motors["Right Shoulder"]
            if not rightShoulder or not rightShoulder.Parent then return end

            local equipped = characterHasEquippedTool(character)
            if equipped and not self._toolPoseBaseTransform then
                self._toolPoseBaseTransform = rightShoulder.Transform
            end

            local deltaTime = math.clamp(dt or (1 / 60), 0, 0.1)
            if equipped then
                self._toolPoseAlpha = math.min(1, (self._toolPoseAlpha or 0) + deltaTime * 8)
            else
                self._toolPoseAlpha = math.max(0, (self._toolPoseAlpha or 0) - deltaTime * 12)
            end

            local basePose = self._toolPoseBaseTransform
            if basePose then
                local holdOffset = getToolHoldOffset(rightShoulder)
                rightShoulder.Transform = basePose:Lerp(basePose * holdOffset, self._toolPoseAlpha)
                if not equipped and self._toolPoseAlpha <= 0 then
                    self._toolPoseBaseTransform = nil
                end
            end
        end)
        return true
    end

    function Engine:StopToolPoseLoop()
        safeDisconnect(self._toolPoseConnection)
        self._toolPoseConnection = nil
        self._toolPoseBaseTransform = nil
        self._toolPoseAlpha = 0
        return true
    end

    ------------------------------------------------------------------------
    -- SIMULATION RADIUS (OPTIONAL EXECUTOR COMPATIBILITY)
    ------------------------------------------------------------------------
    function Engine:StartSimulationRadius()
        -- This symbol exists only in some executor environments, not Roblox's normal API.
        local shp = sethiddenproperty
        if type(shp) ~= "function" then
            return false, "sethiddenproperty недоступен в этом окружении"
        end
        if self._simulationRadiusEnabled then return true end

        self._simulationRadiusEnabled = true
        self._simulationRadiusGeneration += 1
        local generation = self._simulationRadiusGeneration
        local interval = math.max(0.1, tonumber(config.simulationRadius.interval) or 0.75)

        task.spawn(function()
            while self._simulationRadiusEnabled and generation == self._simulationRadiusGeneration do
                pcall(function()
                    shp(player, "SimulationRadius", math.huge)
                    shp(player, "MaxSimulationRadius", math.huge)
                end)
                task.wait(interval)
            end
        end)
        return true
    end

    function Engine:StopSimulationRadius()
        self._simulationRadiusEnabled = false
        self._simulationRadiusGeneration += 1
        return true
    end

    ------------------------------------------------------------------------
    -- HIGH-LEVEL HELPERS + LOW-LEVEL ACCESSORS
    ------------------------------------------------------------------------
    function Engine:GetPart(partName)
        if partName == "Torso" then return self.fakeTorso end
        if partName == "Head" then return self.fakeHead end
        return self.parts[partName]
    end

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

    local MOTOR_ORDER = {
        "RootJoint", "Neck", "Right Shoulder", "Left Shoulder", "Right Hip", "Left Hip",
    }

    local function resolveMotorName(nameOrMotor)
        if typeof(nameOrMotor) == "Instance" and nameOrMotor:IsA("Motor6D") then
            for name, motor in pairs(Engine.motors) do
                if motor == nameOrMotor then return name end
            end
            return nameOrMotor.Name
        end
        if type(nameOrMotor) ~= "string" then return nil end
        return MOTOR_ALIASES[nameOrMotor] or JOINT[nameOrMotor] or nameOrMotor
    end

    function Engine:GetMotor(nameOrPartName)
        local key = resolveMotorName(nameOrPartName)
        return key and self.motors[key] or nil
    end

    function Engine:GetMotors()
        return self.motors -- live map; direct low-level edits are intentionally possible
    end

    function Engine:GetMotorNames()
        local result = {}
        for _, name in ipairs(MOTOR_ORDER) do
            if self.motors[name] then table.insert(result, name) end
        end
        return result
    end

    function Engine:GetMotorPose(nameOrMotor)
        local motor = self:GetMotor(nameOrMotor)
        if not motor then return nil, "Motor6D not found: " .. tostring(nameOrMotor) end
        return {
            Name = motor.Name,
            Transform = motor.Transform,
            C0 = motor.C0,
            C1 = motor.C1,
            Enabled = motor.Enabled,
        }
    end

    -- World-space Part1 frame implied by the Motor6D equation:
    -- Part1 = Part0 * C0 * Transform * inverse(C1).
    function Engine:GetMotorWorldCFrame(nameOrMotor)
        local motor = self:GetMotor(nameOrMotor)
        if not motor or not motor.Part0 or not motor.Part1 then
            return nil, "Motor6D or one of its connected parts is missing"
        end
        return motor.Part0.CFrame * motor.C0 * motor.Transform * motor.C1:Inverse()
    end

    -- Solve Transform for a desired Part1 world frame without changing C0/C1.
    function Engine:SetMotorWorldCFrame(nameOrMotor, worldCFrame, options)
        local motor = self:GetMotor(nameOrMotor)
        if not motor or not motor.Part0 or not motor.Part1 then
            return false, "Motor6D or one of its connected parts is missing"
        end
        if typeof(worldCFrame) ~= "CFrame" then return false, "worldCFrame must be a CFrame" end
        local transform = motor.C0:Inverse()
            * motor.Part0.CFrame:ToObjectSpace(worldCFrame)
            * motor.C1
        return self:SetMotorTransform(nameOrMotor, transform, options)
    end

    function Engine:GetMotorAngles(nameOrMotor, degrees)
        local motor = self:GetMotor(nameOrMotor)
        if not motor then return nil, "Motor6D not found" end
        local x, y, z = motor.Transform:ToOrientation()
        if degrees ~= false then return math.deg(x), math.deg(y), math.deg(z) end
        return x, y, z
    end

    local function smoothAlpha(alpha, enabled)
        alpha = math.clamp(alpha, 0, 1)
        if not enabled then return alpha end
        return alpha * alpha * (3 - 2 * alpha)
    end

    function Engine:StartMotorControlLoop()
        if self._motorControlConnection then return true end
        if config.motorControl.enabled == false then
            return false, "motorControl.enabled is false"
        end
        self._motorControlConnection = RunService.PreSimulation:Connect(function(dt)
            if not self._started or self._destroying then return end
            local delta = math.clamp(tonumber(dt) or (1 / 60), 0, 0.1)
            for motorName, record in pairs(self._motorOverrides) do
                local motor = self.motors[motorName]
                if not motor or not motor.Parent then
                    self._motorOverrides[motorName] = nil
                    self._lastMotorApplied[motorName] = nil
                else
                    if record.duration > 0 and record.elapsed < record.duration then
                        record.elapsed = math.min(record.duration, record.elapsed + delta)
                        local alpha = record.elapsed / record.duration
                        alpha = smoothAlpha(alpha, config.motorControl.smoothTweens)
                        record.value = record.from:Lerp(record.target, alpha)
                    else
                        record.value = record.target
                    end

                    local current = motor.Transform
                    local previous = self._lastMotorApplied[motorName]
                    local base = current
                    -- If Animator/Mirror did not write a new pose this frame,
                    -- recover the pre-overlay base to avoid compounding offsets.
                    if previous and current == previous.applied then
                        base = previous.base
                    end

                    local weight = math.clamp(tonumber(record.weight) or 1, 0, 1)
                    local weighted = CFrame.identity:Lerp(record.value, weight)
                    local output
                    if record.mode == "add" then
                        output = base * weighted
                    elseif record.mode == "pre" then
                        output = weighted * base
                    elseif record.mode == "replace" then
                        output = weighted
                    else -- override: blend base pose toward an exact target Transform
                        output = base:Lerp(record.value, weight)
                    end
                    motor.Transform = output
                    self._lastMotorApplied[motorName] = { base = base, applied = output }
                end
            end
        end)
        return true
    end

    function Engine:StopMotorControlLoop(clearOverrides)
        safeDisconnect(self._motorControlConnection)
        self._motorControlConnection = nil
        if clearOverrides then self:ClearMotorOverrides() end
        return true
    end

    -- Set an exact Transform or a layered offset. options:
    --   mode="override" | "add" | "pre" | "replace"
    --   weight=0..1, duration=seconds, smooth=true/false
    function Engine:SetMotorTransform(nameOrMotor, transform, options)
        local name = resolveMotorName(nameOrMotor)
        local motor = name and self.motors[name]
        if not motor then return false, "Motor6D not found: " .. tostring(nameOrMotor) end
        if typeof(transform) ~= "CFrame" then return false, "Transform must be a CFrame" end
        options = options or {}
        local mode = options.mode or config.motorControl.defaultMode or "override"
        if mode ~= "override" and mode ~= "add" and mode ~= "pre" and mode ~= "replace" then
            return false, "Unknown motor mode: " .. tostring(mode)
        end
        local previous = self._motorOverrides[name]
        local fromValue
        if previous then
            fromValue = previous.value
        elseif mode == "add" or mode == "pre" or mode == "replace" then
            fromValue = CFrame.identity
        else
            fromValue = motor.Transform
        end
        local duration = math.max(0, tonumber(options.duration or config.motorControl.defaultDuration) or 0)
        self._motorOverrides[name] = {
            mode = mode,
            from = fromValue,
            value = fromValue,
            target = transform,
            elapsed = 0,
            duration = duration,
            weight = math.clamp(tonumber(options.weight or config.motorControl.defaultWeight) or 1, 0, 1),
        }
        self:StartMotorControlLoop()
        return true, motor
    end

    function Engine:OffsetMotor(nameOrMotor, offset, options)
        options = options or {}
        local mode = options.mode or "add"
        local merged = {}
        for key, value in pairs(options) do merged[key] = value end
        merged.mode = mode
        return self:SetMotorTransform(nameOrMotor, offset, merged)
    end

    function Engine:SetMotorAngles(nameOrMotor, x, y, z, options)
        options = options or {}
        local degrees = options.degrees ~= false
        if degrees then x, y, z = math.rad(x or 0), math.rad(y or 0), math.rad(z or 0) end
        local transform = CFrame.Angles(x or 0, y or 0, z or 0)
        return self:SetMotorTransform(nameOrMotor, transform, options)
    end

    function Engine:SetMotorsTransform(transformMap, options)
        if type(transformMap) ~= "table" then return false, "transformMap must be a table" end
        local results, allOk = {}, true
        for name, transform in pairs(transformMap) do
            local ok, result = self:SetMotorTransform(name, transform, options)
            results[name] = { ok = ok, result = result }
            if not ok then allOk = false end
        end
        return allOk, results
    end

    -- Values may be {x,y,z} or {x=...,y=...,z=...}; degrees default to true.
    function Engine:SetMotorsAngles(angleMap, options)
        if type(angleMap) ~= "table" then return false, "angleMap must be a table" end
        options = options or {}
        local results, allOk = {}, true
        for name, angles in pairs(angleMap) do
            local x, y, z
            if type(angles) == "table" then
                x = angles.x or angles[1] or 0
                y = angles.y or angles[2] or 0
                z = angles.z or angles[3] or 0
            else
                allOk = false
                results[name] = { ok = false, result = "angles must be a table" }
            end
            if x ~= nil then
                local ok, result = self:SetMotorAngles(name, x, y, z, options)
                results[name] = { ok = ok, result = result }
                if not ok then allOk = false end
            end
        end
        return allOk, results
    end

    function Engine:ResetMotors(names, options)
        if type(names) == "string" then names = { names } end
        if type(names) ~= "table" then return false, "names must be a string or array" end
        local results = {}
        for _, name in ipairs(names) do results[name] = self:ResetMotor(name, options) end
        return true, results
    end

    function Engine:ForEachMotor(callback)
        assert(type(callback) == "function", "callback must be a function")
        for _, name in ipairs(MOTOR_ORDER) do
            local motor = self.motors[name]
            if motor then callback(motor, name, self.parts) end
        end
        return true
    end

    function Engine:MoveMotor(nameOrMotor, x, y, z, options)
        options = options or {}
        local merged = {}
        for key, value in pairs(options) do merged[key] = value end
        if merged.mode == nil then merged.mode = "add" end
        return self:SetMotorTransform(nameOrMotor, CFrame.new(x or 0, y or 0, z or 0), merged)
    end

    function Engine:SetMotorC0(nameOrMotor, cframe)
        local motor = self:GetMotor(nameOrMotor)
        if not motor then return false, "Motor6D not found" end
        if typeof(cframe) ~= "CFrame" then return false, "C0 must be a CFrame" end
        motor.C0 = cframe
        return true, motor
    end

    function Engine:SetMotorC1(nameOrMotor, cframe)
        local motor = self:GetMotor(nameOrMotor)
        if not motor then return false, "Motor6D not found" end
        if typeof(cframe) ~= "CFrame" then return false, "C1 must be a CFrame" end
        motor.C1 = cframe
        return true, motor
    end

    function Engine:OffsetMotorC0(nameOrMotor, offset)
        local motor = self:GetMotor(nameOrMotor)
        if not motor then return false, "Motor6D not found" end
        if typeof(offset) ~= "CFrame" then return false, "Offset must be a CFrame" end
        motor.C0 = motor.C0 * offset
        return true, motor
    end

    function Engine:OffsetMotorC1(nameOrMotor, offset)
        local motor = self:GetMotor(nameOrMotor)
        if not motor then return false, "Motor6D not found" end
        if typeof(offset) ~= "CFrame" then return false, "Offset must be a CFrame" end
        motor.C1 = motor.C1 * offset
        return true, motor
    end

    function Engine:SetMotorEnabled(nameOrMotor, enabled)
        local motor = self:GetMotor(nameOrMotor)
        if not motor then return false, "Motor6D not found" end
        motor.Enabled = enabled == true
        return true, motor
    end

    function Engine:ClearMotorOverride(nameOrMotor)
        local name = resolveMotorName(nameOrMotor)
        if not name then return false end
        self._motorOverrides[name] = nil
        self._lastMotorApplied[name] = nil
        if next(self._motorOverrides) == nil then
            safeDisconnect(self._motorControlConnection)
            self._motorControlConnection = nil
        end
        return true
    end

    function Engine:ClearMotorOverrides()
        table.clear(self._motorOverrides)
        table.clear(self._lastMotorApplied)
        safeDisconnect(self._motorControlConnection)
        self._motorControlConnection = nil
        return true
    end

    function Engine:ResetMotor(nameOrMotor, options)
        options = options or {}
        local name = resolveMotorName(nameOrMotor)
        local motor = name and self.motors[name]
        if not motor then return false, "Motor6D not found" end
        self:ClearMotorOverride(name)
        motor.Transform = CFrame.identity
        if options.restoreBind then
            local defaults = self.motorDefaults[name]
            if defaults then
                motor.C0 = defaults.C0
                motor.C1 = defaults.C1
                motor.Enabled = defaults.Enabled
            end
        end
        return true, motor
    end

    function Engine:ResetAllMotors(options)
        for _, name in ipairs(MOTOR_ORDER) do self:ResetMotor(name, options) end
        return true
    end

    function Engine:CapturePose()
        local pose = {
            _meta = { version = self.version, rigType = "R6", capturedAt = os.clock() },
            motors = {},
        }
        for _, name in ipairs(MOTOR_ORDER) do
            local motor = self.motors[name]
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
        if type(pose) ~= "table" then return false, "Pose must be a table" end
        if pose._meta and pose._meta.rigType and pose._meta.rigType ~= "R6" then
            return false, "Only R6 pose snapshots can be applied"
        end
        options = options or {}
        local motorData = pose.motors or pose
        local applied = 0
        for name, data in pairs(motorData) do
            if type(data) == "table" and data.Transform and self:GetMotor(name) then
                local poseOptions = {}
                for key, value in pairs(options) do poseOptions[key] = value end
                poseOptions.mode = poseOptions.mode or "override"
                local ok = self:SetMotorTransform(name, data.Transform, poseOptions)
                if ok then
                    applied += 1
                    if options.includeBind then
                        if data.C0 then self:SetMotorC0(name, data.C0) end
                        if data.C1 then self:SetMotorC1(name, data.C1) end
                    end
                    if options.includeEnabled and data.Enabled ~= nil then
                        self:SetMotorEnabled(name, data.Enabled)
                    end
                end
            end
        end
        return true, applied
    end

    function Engine:BlendPose(poseA, poseB, alpha, options)
        if type(poseA) ~= "table" or type(poseB) ~= "table" then
            return false, "BlendPose expects two pose snapshots"
        end
        local a = poseA.motors or poseA
        local b = poseB.motors or poseB
        alpha = math.clamp(tonumber(alpha) or 0.5, 0, 1)
        local blended = { _meta = { rigType = "R6", blended = true }, motors = {} }
        for _, name in ipairs(MOTOR_ORDER) do
            local left, right = a[name], b[name]
            if left and right and left.Transform and right.Transform then
                blended.motors[name] = { Transform = left.Transform:Lerp(right.Transform, alpha) }
            end
        end
        return self:ApplyPose(blended, options)
    end

    function Engine:SavePose(name)
        assert(type(name) == "string" and name ~= "", "Pose name must be a non-empty string")
        self.poseLibrary[name] = self:CapturePose()
        return self.poseLibrary[name]
    end

    function Engine:LoadPose(name, options)
        local pose = self.poseLibrary[name]
        if not pose then return false, "Saved pose not found: " .. tostring(name) end
        return self:ApplyPose(pose, options)
    end

    function Engine:DeletePose(name)
        local existed = self.poseLibrary[name] ~= nil
        self.poseLibrary[name] = nil
        return existed
    end

    function Engine:RefreshJointHandles()
        local aliases = {
            RootJoint = "RootJoint", Root = "RootJoint",
            Neck = "Neck", Head = "Neck",
            RightShoulder = "Right Shoulder", RightArm = "Right Shoulder",
            ["Right Shoulder"] = "Right Shoulder",
            LeftShoulder = "Left Shoulder", LeftArm = "Left Shoulder",
            ["Left Shoulder"] = "Left Shoulder",
            RightHip = "Right Hip", RightLeg = "Right Hip", ["Right Hip"] = "Right Hip",
            LeftHip = "Left Hip", LeftLeg = "Left Hip", ["Left Hip"] = "Left Hip",
        }
        local handles = {}
        for alias, canonical in pairs(aliases) do
            local name = canonical
            local handle = { Name = name }
            function handle:GetMotor() return Engine:GetMotor(name) end
            function handle:SetTransform(cf, options) return Engine:SetMotorTransform(name, cf, options) end
            function handle:Offset(cf, options) return Engine:OffsetMotor(name, cf, options) end
            function handle:SetAngles(x, y, z, options) return Engine:SetMotorAngles(name, x, y, z, options) end
            function handle:SetC0(cf) return Engine:SetMotorC0(name, cf) end
            function handle:SetC1(cf) return Engine:SetMotorC1(name, cf) end
            function handle:Reset(options) return Engine:ResetMotor(name, options) end
            setmetatable(handle, {
                __index = function(_, key)
                    if key == "motor" or key == "Motor" then return Engine:GetMotor(name) end
                end,
            })
            handles[alias] = handle
        end
        self.Joints = handles
        self.joints = handles
        return handles
    end

    function Engine:GetJoint(name)
        if not next(self.Joints) then self:RefreshJointHandles() end
        return self.Joints[name]
    end

    function Engine:IsReady()
        return self._started == true and self.rig ~= nil and self.rig.Parent ~= nil
            and self.animator ~= nil and self.fakeTorso ~= nil
    end

    function Engine:GetCharacter()
        return character
    end

    function Engine:GetRootPart()
        return getRootPart()
    end

    function Engine:GetRig()
        return self.rig
    end

    function Engine:GetStatus()
        return self._lastStatus
    end

    function Engine:GetDiagnostics()
        local attached = self:GetAttachedTargets()
        local motorCount = 0
        for _ in pairs(self.motors) do motorCount += 1 end
        local toolCount = 0
        for _, tool in ipairs(self.tools) do
            if tool and tool.Parent then toolCount += 1 end
        end
        return {
            version = self.version,
            ready = self:IsReady(),
            rigType = "R6",
            playerMirrorEnabled = self.playerMirrorEnabled,
            defaultAnimationsEnabled = config.animations.enabled,
            currentDefaultTrack = self.nativeTrackName,
            motorCount = motorCount,
            attachedParts = attached,
            selectionToolCount = toolCount,
            activeMotorOverrides = (function()
                local count = 0
                for _ in pairs(self._motorOverrides) do count += 1 end
                return count
            end)(),
            simulationRadiusEnabled = self._simulationRadiusEnabled,
            lastStatus = self._lastStatus,
        }
    end

    function Engine:WaitUntilReady(timeout)
        local deadline = os.clock() + (tonumber(timeout) or 10)
        while os.clock() < deadline do
            if self:IsReady() then return true end
            if self._destroying then return false, "Engine is shutting down" end
            task.wait()
        end
        if self:IsReady() then return true end
        return false, "Timed out waiting for FakeRig"
    end

    function Engine:GetAnimator()
        return self.animator
    end

    function Engine:GetHumanoid()
        return getHumanoid()
    end

    function Engine:GetState(partName)
        return self.states[partName]
    end

    function Engine:GetTrack(name)
        return self.nativeTracks[name]
    end

    function Engine:StartMirror()
        if self.playerMirrorEnabled then return true end
        self.autoMirror = true
        config.animations.enabled = true
        self:LoadDefaultAnimations()
        return true
    end

    function Engine:StopMirror()
        self.autoMirror = false
        stopNativeTracks(0.1)
        if self.playerMirrorEnabled then self:StopPlayerMirror(false) end
        return true
    end

    -- Lowercase compatibility wrappers accept both dot and colon calls.
    local function methodArg(first, second)
        return first == Engine and second or first
    end

    -- Public constant/alias maps are exposed for introspection and AI tooling.
    Engine.MotorNames = MOTOR_ORDER
    Engine.MotorAliases = MOTOR_ALIASES
    Engine.IsR6Character = function(first, second)
        local model = first == Engine and (second or character) or (first or character)
        return validateR6Character(model)
    end
    Engine.isR6Character = Engine.IsR6Character
    Engine.getMotors = function() return Engine:GetMotors() end
    Engine.getMotorNames = function() return Engine:GetMotorNames() end
    Engine.getMotorPose = function(first, second) return Engine:GetMotorPose(methodArg(first, second)) end
    Engine.getMotorWorldCFrame = function(first, second) return Engine:GetMotorWorldCFrame(methodArg(first, second)) end
    Engine.getMotorAngles = function(first, second, third)
        if first == Engine then return Engine:GetMotorAngles(second, third) end
        return Engine:GetMotorAngles(first, second)
    end
    Engine.setMotorWorldCFrame = function(first, second, third, fourth)
        if first == Engine then return Engine:SetMotorWorldCFrame(second, third, fourth) end
        return Engine:SetMotorWorldCFrame(first, second, third)
    end
    Engine.setMotorsTransform = function(first, second, third)
        if first == Engine then return Engine:SetMotorsTransform(second, third) end
        return Engine:SetMotorsTransform(first, second)
    end
    Engine.setMotorsAngles = function(first, second, third)
        if first == Engine then return Engine:SetMotorsAngles(second, third) end
        return Engine:SetMotorsAngles(first, second)
    end
    Engine.resetMotors = function(first, second, third)
        if first == Engine then return Engine:ResetMotors(second, third) end
        return Engine:ResetMotors(first, second)
    end
    Engine.setMotorTransform = function(first, second, third, fourth)
        if first == Engine then return Engine:SetMotorTransform(second, third, fourth) end
        return Engine:SetMotorTransform(first, second, third)
    end
    Engine.offsetMotor = function(first, second, third, fourth)
        if first == Engine then return Engine:OffsetMotor(second, third, fourth) end
        return Engine:OffsetMotor(first, second, third)
    end
    Engine.setMotorAngles = function(first, second, third, fourth, fifth, sixth)
        if first == Engine then return Engine:SetMotorAngles(second, third, fourth, fifth, sixth) end
        return Engine:SetMotorAngles(first, second, third, fourth, fifth)
    end
    Engine.setMotorC0 = function(first, second, third)
        if first == Engine then return Engine:SetMotorC0(second, third) end
        return Engine:SetMotorC0(first, second)
    end
    Engine.setMotorC1 = function(first, second, third)
        if first == Engine then return Engine:SetMotorC1(second, third) end
        return Engine:SetMotorC1(first, second)
    end
    Engine.resetMotor = function(first, second, third)
        if first == Engine then return Engine:ResetMotor(second, third) end
        return Engine:ResetMotor(first, second)
    end
    Engine.capturePose = function() return Engine:CapturePose() end
    Engine.applyPose = function(first, second, third)
        if first == Engine then return Engine:ApplyPose(second, third) end
        return Engine:ApplyPose(first, second)
    end
    Engine.savePose = function(first, second)
        return Engine:SavePose(first == Engine and second or first)
    end
    Engine.loadPose = function(first, second, third)
        if first == Engine then return Engine:LoadPose(second, third) end
        return Engine:LoadPose(first, second)
    end
    Engine.attachToMouseTarget = function(first, second, third)
        if first == Engine then return Engine:AttachToMouseTarget(second, third) end
        return Engine:AttachToMouseTarget(first, second)
    end

    Engine.getPart = function(first, second) return Engine:GetPart(methodArg(first, second)) end
    Engine.getMotor = function(first, second) return Engine:GetMotor(methodArg(first, second)) end
    Engine.getAnimator = function() return Engine:GetAnimator() end
    Engine.getHumanoid = function() return Engine:GetHumanoid() end
    Engine.ensureRig = function() return Engine:EnsureRig() end
    Engine.ensureLimb = function(first, second) return Engine:EnsureLimb(methodArg(first, second)) end
    Engine.ensureHead = function() return Engine:EnsureHead() end
    Engine.attachExistingPart = function(first, second, third, fourth, fifth, sixth)
        if first == Engine then
            return Engine:Attach(second, third, fourth, fifth, sixth)
        end
        return Engine:Attach(first, second, third, fourth, fifth)
    end
    Engine.detachPart = function(first, second) return Engine:Detach(methodArg(first, second)) end
    Engine.startMirror = function() return Engine:StartMirror() end
    Engine.stopMirror = function() return Engine:StopMirror() end
    Engine.startPlayerMirror = function() return Engine:StartPlayerMirror() end
    Engine.stopPlayerMirror = function(first, second)
        return Engine:StopPlayerMirror(first == Engine and second or first)
    end
    Engine.clearMotorOverride = function(first, second) return Engine:ClearMotorOverride(methodArg(first, second)) end
    Engine.clearMotorOverrides = function() return Engine:ClearMotorOverrides() end
    Engine.resetAllMotors = function(first, second) return Engine:ResetAllMotors(methodArg(first, second)) end
    Engine.getJoint = function(first, second) return Engine:GetJoint(methodArg(first, second)) end
    Engine.getAttachedTargets = function() return Engine:GetAttachedTargets() end
    Engine.isReady = function() return Engine:IsReady() end
    Engine.getDiagnostics = function() return Engine:GetDiagnostics() end
    Engine.getStatus = function() return Engine:GetStatus() end
    Engine.startMotorControlLoop = function() return Engine:StartMotorControlLoop() end
    Engine.stopMotorControlLoop = function(first, second)
        return Engine:StopMotorControlLoop(first == Engine and second or first)
    end
    Engine.setMotorEnabled = function(first, second, third)
        if first == Engine then return Engine:SetMotorEnabled(second, third) end
        return Engine:SetMotorEnabled(first, second)
    end
    Engine.deletePose = function(first, second) return Engine:DeletePose(first == Engine and second or first) end
    Engine.setAlignOffsets = function(first, second, third, fourth)
        if first == Engine then return Engine:SetAlignOffsets(second, third, fourth) end
        return Engine:SetAlignOffsets(first, second, third)
    end
    Engine.setAlignProperties = function(first, second, third)
        if first == Engine then return Engine:SetAlignProperties(second, third) end
        return Engine:SetAlignProperties(first, second)
    end
    Engine.startPlayerAnimationMirror = function() return Engine:StartPlayerMirror() end
    Engine.stopPlayerAnimationMirror = function(first, second)
        return Engine:StopPlayerMirror(first == Engine and second or first)
    end
    Engine.playAnimation = function(first, second, third)
        local animation, speed
        if first == Engine then animation, speed = second, third else animation, speed = first, second end
        return Engine:PlayAnimation(animation, { speed = speed })
    end

    ------------------------------------------------------------------------
    -- INITIALIZATION / RESPAWN / SHUTDOWN
    ------------------------------------------------------------------------
    function Engine:_CleanupCharacter()
        self:StopPlayerMirror(false)
        self:StopToolPoseLoop()
        self:StopMotorControlLoop(true)
        self.motorDefaults = {}
        self:StopAnimations(0)
        destroyNativeTracks()
        self:DetachAll()
        self:RemoveSelectionTools()

        safeDestroy(self.rig)
        safeDestroy(self.torsoWeld)
        self.rig = nil
        self.fakeRootPart = nil
        self.fakeTorso = nil
        self.fakeHead = nil
        self.torsoWeld = nil
        self.animationController = nil
        self.animator = nil
        self.parts = {}
        self.motors = {}
        self.states = {}
        self._ownedAnimations = {}
    end

    function Engine:_InitializeCharacter(newCharacter)
        character = newCharacter or character
        self.character = character

        local valid, validationError = waitForR6Character(character, 10)
        if not valid then return false, validationError end
        local ok, err = self:EnsureAllParts()
        if not ok then return false, err end
        self.motorDefaults = {}
        for _, motorName in ipairs(MOTOR_ORDER) do
            local motor = self.motors[motorName]
            if motor then
                self.motorDefaults[motorName] = { C0 = motor.C0, C1 = motor.C1, Enabled = motor.Enabled }
            end
        end
        self:RefreshJointHandles()
        local tracksOk, tracksError = self:LoadDefaultAnimations()
        if not tracksOk then
            warn("[ReanimateAlignEngine] Default tracks were not loaded: " .. tostring(tracksError))
        end
        if config.tools.enabled then self:CreateSelectionTools() end
        self:StartToolPoseLoop()

        self.autoMirror = true
        status("FakeRig initialized")
        return true
    end

    function Engine:Start()
        if self._started then return true end
        self._started = true
        self._destroying = false

        local ok, err = self:_InitializeCharacter(character)
        if not ok then
            self._started = false
            return false, err
        end

        safeDisconnect(self._heartbeatConnection)
        self._heartbeatConnection = RunService.Heartbeat:Connect(updateNativeLocomotion)

        if config.autoRespawn then
            safeDisconnect(self._characterConnection)
            self._characterConnection = player.CharacterAdded:Connect(function(newCharacter)
                if not self._started or self._destroying then return end
                self:_CleanupCharacter()
                character = newCharacter
                self.character = newCharacter
                task.spawn(function()
                    local success, message = self:_InitializeCharacter(newCharacter)
                    if not success then warn("[ReanimateAlignEngine] Respawn init failed: " .. tostring(message)) end
                    if config.mirror.enabled and success then
                        self:StartPlayerMirror()
                    end
                end)
            end)
        end

        if config.simulationRadius.enabled then
            self:StartSimulationRadius()
        end
        if config.mirror.enabled then
            self:StartPlayerMirror()
        end
        return true
    end

    function Engine:Shutdown()
        if self._destroying then return true end
        self._destroying = true
        self._started = false

        safeDisconnect(self._characterConnection)
        self._characterConnection = nil
        safeDisconnect(self._heartbeatConnection)
        self._heartbeatConnection = nil
        safeDisconnect(self._characterDescendantConnection)
        self._characterDescendantConnection = nil

        self:StopSimulationRadius()
        self:_CleanupCharacter()

        if rawget(_G, "ReanimateAlignEngine") == self then
            rawset(_G, "ReanimateAlignEngine", nil)
        end
        self._destroying = false
        status("Shutdown complete")
        return true
    end

    ------------------------------------------------------------------------
    -- RAW ACCESS / CONFIGURATION SHORTCUTS
    ------------------------------------------------------------------------
    Engine.raw = {
        getCharacter = function() return character end,
        getPlayer = function() return player end,
        JOINT = JOINT,
        R6_PART_NAME = R6_PART_NAME,
        LIMB_NAMES = LIMB_NAMES,
        ALL_PART_NAMES = ALL_PART_NAMES,
        RunService = RunService,
        Players = Players,
    }

    function Engine:Configure(path, value)
        assert(type(path) == "string", "Configure path must be a string")
        local cursor = config
        local keys = {}
        for key in path:gmatch("[^%.]+") do table.insert(keys, key) end
        assert(#keys > 0, "Configure path is empty")
        for index = 1, #keys - 1 do
            cursor = cursor[keys[index]]
            assert(type(cursor) == "table", "Invalid config path: " .. path)
        end
        cursor[keys[#keys]] = value
        return true
    end

    Engine._ownedAnimations = {}

    -- Keep a discoverable singleton for clean re-execution, while the returned
    -- local variable remains the primary API handle.
    rawset(_G, "ReanimateAlignEngine", Engine)

    if config.autoStart then
        local ok, err = Engine:Start()
        if not ok then
            warn("[ReanimateAlignEngine] Start failed: " .. tostring(err))
        end
    end

    return Engine
end)()

-- QUICK START / AI AGENT EXAMPLES
--
-- local reanimatealignengine = (function() ... end)()
--
-- Attach selected world parts (or use the six Backpack selection Tools):
--   reanimatealignengine:Attach("RightArm", workspace.Part)
--   reanimatealignengine:AttachToMouseTarget("LeftArm")
--   reanimatealignengine:Detach("RightArm")
--
-- Convenient per-joint controls (angles are degrees by default):
--   reanimatealignengine:SetMotorAngles("RightShoulder", -35, 0, 20)
--   reanimatealignengine:OffsetMotor("LeftHip", CFrame.Angles(math.rad(20),0,0))
--   reanimatealignengine.Joints.RightShoulder:SetAngles(-35, 0, 20)
--   local motor = reanimatealignengine:GetMotor("Right Shoulder")
--   motor.Transform = CFrame.identity -- raw access; Animator may overwrite this
--
-- Managed transform modes:
--   engine:SetMotorTransform("Neck", CFrame.Angles(0, math.rad(25), 0),
--       { mode="override", weight=1, duration=0.25 })
--   engine:OffsetMotor("RightArm", CFrame.Angles(math.rad(-30),0,0),
--       { mode="add", duration=0.15 })
--   engine:ResetMotor("RightArm")
--   engine:ResetAllMotors({ restoreBind = true })
--   engine:SetMotorC0("RightShoulder", CFrame.new(1, 0.5, 0))
--   engine:OffsetMotorC1("Neck", CFrame.new(0, 0.05, 0))
--
-- Pose snapshots:
--   local pose = engine:CapturePose()
--   engine:SavePose("wave")
--   engine:LoadPose("wave", { duration=0.2, mode="override" })
--   local rest = engine:CapturePose()
--   engine:BlendPose(rest, pose, 0.5, { duration=0.2 })
--
-- Player Mirror is explicitly R6 -> R6 only:
--   engine:StartPlayerMirror()
--   engine:StopPlayerMirror(true) -- resume standard FakeRig locomotion
--
-- Diagnostics / lifecycle:
--   print(engine:IsR6Character())
--   print(engine:GetMotorNames())
--   print(engine:GetAttachedTargets())
--   print(engine:GetDiagnostics())
--   engine:Shutdown()
--
-- AI AGENT CONTRACT:
--   * Validate R6 with engine:IsR6Character() before generating a pose.
--   * Use canonical motor names or documented aliases; do not guess joint names.
--   * Prefer managed SetMotor*/OffsetMotor* calls over raw Transform writes.
--   * Use mode="add" for additive gestures so locomotion remains underneath.
--   * Use mode="override" for authored full-pose keyframes.
--   * Do not change C0/C1 for ordinary animation; those are bind/pivot offsets.
--   * For batch edits use SetMotorsAngles / SetMotorsTransform / ResetMotors.
--   * For world-space targeting use GetMotorWorldCFrame / SetMotorWorldCFrame.
--   * Save a baseline with CapturePose() before applying multi-joint sequences.
--   * Clear/Reset overlays when done; call Shutdown() when unloading.
--
-- The returned local handle exposes the entire engine at high and low levels.

-- Return the engine so this file can be loaded with loadstring(... )().
return reanimatealignengine
