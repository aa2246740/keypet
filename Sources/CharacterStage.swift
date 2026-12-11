import Foundation
import Metal
import QuartzCore
import simd
import CoreGraphics

enum PostureLayer: String {
    case seatedDesk
    case standingBehind
    case freeRoaming
}

enum PetAgentState: String {
    case idle, working, thinking, waiting, success, error
}

// 兼容 AgentSocket 的状态转换
private func mapSocketState(_ s: AgentCopilotState) -> PetAgentState {
    switch s {
    case .idle:     return .idle
    case .working:  return .working
    case .thinking: return .thinking
    case .waiting:  return .waiting
    case .done:     return .success
    case .error:    return .error
    }
}

@inline(__always)
private func deg2rad(_ d: Float) -> Float { d * .pi / 180.0 }

@inline(__always)
private func quatRotX(_ rad: Float) -> simd_quatf { simd_quatf(angle: rad, axis: SIMD3<Float>(1, 0, 0)) }
@inline(__always)
private func quatRotY(_ rad: Float) -> simd_quatf { simd_quatf(angle: rad, axis: SIMD3<Float>(0, 1, 0)) }
@inline(__always)
private func quatRotZ(_ rad: Float) -> simd_quatf { simd_quatf(angle: rad, axis: SIMD3<Float>(0, 0, 1)) }

@inline(__always)
private func mat4FromTRS(_ t: SIMD3<Float>, _ q: simd_quatf, _ s: SIMD3<Float>) -> simd_float4x4 {
    let r = simd_float4x4(q)
    return simd_float4x4(columns: (
        r.columns.0 * s.x,
        r.columns.1 * s.y,
        r.columns.2 * s.z,
        SIMD4<Float>(t.x, t.y, t.z, 1)
    ))
}

// KeyPet v2 通用任意骨架舞台：同时驱动 DeskTyper（2-Bone 弯肘 IK）与 Ambient（零 IK 律动）两类角色包
final class CharacterStage {
    static let ringSlots = 3

    let device: MTLDevice
    let asset: NwskelAsset
    var manifest: CharacterManifest
    let manifestURL: URL
    let roles: RoleBoneMap
    let combo: ComboFeverController
    let deskRig: DeskRig

    // 3 帧环形蒙皮矩阵缓冲
    let skinMatrixBuffer: MTLBuffer
    let skinSlotStrideBytes: Int
    private(set) var jointWorldMatrices: [simd_float4x4]
    private(set) var skinMatrices: [simd_float4x4]
    private(set) var evalLocalRots: [simd_quatf]
    private var evalLocalTrans: [SIMD3<Float>]
    private(set) var evalLocalScale: [SIMD3<Float>]
    private(set) var currentMorphWeights: [Float]

    // 臂长（仅 DeskTyper 且骨骼齐备时有效）
    private let hasArmIK: Bool
    private(set) var armL1: Float = 0.20
    private(set) var armL2: Float = 0.20
    private(set) var armR1: Float = 0.20
    private(set) var armR2: Float = 0.20

    // 可选 2.5D 多姿态原画手型子骨（挂在 Hand_L / Hand_R 下，按敲键/握鼠/站姿欢呼互斥显示）
    private struct HandPoseBoneSet {
        let rest: Int?
        let press: Int?
        let mouse: Int?
        let open: Int?
        var hasAny: Bool { rest != nil || press != nil || mouse != nil || open != nil }
        var allIndices: [Int] { [rest, press, mouse, open].compactMap { $0 } }
        func contains(_ idx: Int) -> Bool { idx == rest || idx == press || idx == mouse || idx == open }
    }
    private let handPosesL: HandPoseBoneSet
    private let handPosesR: HandPoseBoneSet
    private(set) var activeHandPoseJointL: Int? = nil
    private(set) var activeHandPoseJointR: Int? = nil
    func isCollapsedHandPoseJoint(_ jointIdx: Int) -> Bool {
        if handPosesL.contains(jointIdx) { return jointIdx != activeHandPoseJointL }
        if handPosesR.contains(jointIdx) { return jointIdx != activeHandPoseJointR }
        return false
    }
    private var leftWristPitch: Float = 0
    private var rightWristPitch: Float = 0

    // 外观与交互开关
    var isCelStyle: Bool = false
    var dramaLevel: DramaLevel = .mild
    var showKeyBubbles: Bool = true
    var paletteIndex: Int = 0
    var effectiveShowKeyBubbles: Bool { showKeyBubbles && !privacyMode && !shouldSilenceKeyInput }
    var shouldSilenceKeyInput: Bool = false
    private(set) var privacyMode: Bool = false
    private(set) var privacyTurnAngle: Float = 0
    private(set) var privacyCoverBlend: Float = 0
    private(set) var activeActingRoutine: VTuberRoutineId? = nil
    private(set) var actingRoutineTime: Float = 0
    private var actingRoutineAutonomous: Bool = false
    private var lastActingEggId: VTuberRoutineId? = nil
    private(set) var peekMode: Bool = false
    private(set) var peekSideRight: Bool = true
    private(set) var peekSlideBlend: Float = 0
    private(set) var agentState: PetAgentState = .idle
    private var waitingFlagActive: Bool = false
    private var waitingFlagBlend: Float = 0

    // 相机与视口
    private(set) var cameraPos = SIMD3<Float>(0, 1.1, 2.5)
    private(set) var cameraTarget = SIMD3<Float>(0, 0.56, 0.16)
    private(set) var viewProj: simd_float4x4 = mat4Identity()
    private var lastAspect: Float = 400.0 / 440.0
    private var lastViewportPx = SIMD2<Float>(800, 880)
    private var cameraDirty: Bool = true
    private(set) var subpixelOffsetPx = SIMD2<Float>(0, 0)

    // 三层连续姿态状态机（严格不变量：离座先展腿再收托板，回座先弹托板再坐下）
    private(set) var postureLayer: PostureLayer = .seatedDesk
    private(set) var sitBlend: Float = 1.0
    private(set) var trayBlend: Float = 1.0
    private(set) var cameraBlend: Float = 1.0
    private(set) var armIKWeight: Float = 1.0
    private(set) var overlayMaskWeight: Float = 0.0
    private var frozenTrayForDrag: Float? = nil
    private var frozenCamForDrag: Float? = nil

    // 动画播放状态
    private(set) var currentClipName: String = ""
    private var prevClipName: String? = nil
    private var clipTime: Float = 0
    private var prevClipTime: Float = 0
    private var crossfadeT: Float = 1.0
    private var crossfadeDur: Float = 0.18
    private var holdAtClipTime: Float? = 0.0
    private(set) var oneShotActive: Bool = false
    private var oneShotMaxDuration: Float? = nil
    private var oneShotStanding: Bool = false
    private var oneShotSeatedOverlay: Bool = false
    private var oneShotIsPauseGlance: Bool = false
    private var oneShotIsAutonomous: Bool = false

    // 键鼠实时状态
    private struct HeldKeyEntry { let keyId: String; let pressedAt: Double; let bubble: String }
    private var heldKeysByCode: [UInt16: HeldKeyEntry] = [:]
    private var leftAssignedKeyId: String? = nil
    private var rightAssignedKeyId: String? = nil
    private var leftHomePos = SIMD3<Float>(0.10, 0.30, 0.36)
    private var rightHomePos = SIMD3<Float>(-0.06, 0.30, 0.36)
    private var leftHandGoal = SIMD3<Float>(0.10, 0.30, 0.36)
    private var rightHandGoal = SIMD3<Float>(-0.06, 0.30, 0.36)
    private var leftHandSpring: Spring3
    private var rightHandSpring: Spring3
    private var leftStrikeTimer: Float = 0
    private var rightStrikeTimer: Float = 0
    private var mousingUntil: Double = -10.0
    private var isMousingActive: Bool { simTime <= mousingUntil && !privacyMode && trayBlend > 0.5 }
    private var lastStuckAuditWall: Double = 0
    var hardwareKeyDownChecker: (UInt16) -> Bool = { code in
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
    }
    var clockProvider: () -> Double = { CACurrentMediaTime() }

    // 弹簧与物理通道（通用软体 + 耳朵 + 尾巴 + 肚皮）
    let sBelly: SpringScalar
    let sHipSquash = SpringScalar(0, stiffness: 185, damping: 12.0)
    let sHeadSquash = SpringScalar(0, stiffness: 200, damping: 12.0)
    private let sEarL: SpringScalar
    private let sEarR: SpringScalar
    private let sTail: SpringScalar
    private let sTorsoLean = SpringScalar(0, stiffness: 120, damping: 14.0)
    private let sTorsoYaw  = SpringScalar(0, stiffness: 120, damping: 14.0)
    private let sTorsoRoll = SpringScalar(0, stiffness: 120, damping: 14.0)
    private let sHeadYaw   = SpringScalar(0, stiffness: 110, damping: 13.0)
    private let sHeadPitch = SpringScalar(0, stiffness: 110, damping: 13.0)
    private var ambientBounce = SpringScalar(0, stiffness: 260, damping: 13.0)
    private var dragSway = Spring3(.zero, hz: 4.5, damping: 0.45)

    // 眼神与自然活物小巧思
    private var targetGaze = SIMD2<Float>(0, 0)
    private(set) var gaze = SIMD2<Float>(0, 0)
    private var blinkOverlayTimer: Float = 0
    private var doubleBlinkPending: Bool = false
    private var doubleBlinkGapTimer: Float = 0
    private var ambientHeadTiltZ: Float = 0
    private var ambientHeadTiltTarget: Float = 0
    private var ambientHeadTiltTimer: Float = 0
    private var pokeWaveTimer: Float = 0
    private var pokeLaugh: Float = 0
    private var idleBreathTimer: Float = 0
    private(set) var awakenGlow: Float = 0
    private(set) var awakenTier: Int = 0
    private(set) var fierceSlant: Float = 0
    private var steppedAccum: Float = 0
    private var steppedNeedsFlush: Bool = true
    private var idleFidgetTimer: Float = 0
    private var idleFidgetSecondDone: Bool = true
    private var lastMicroIdleKind: Int = -1
    private var lastIdleEggName: String = ""
    private var idleRngState: UInt64 = 0x9E3779B97F4A7C15 ^ UInt64(truncatingIfNeeded: ProcessInfo.processInfo.processIdentifier)

    private var isPlanarCutout: Bool { manifest.posture.flatPaperShading == true }
    var usesHandCoverPrivacy: Bool { isPlanarCutout && hasArmIK }
    private var strikeTipYFactor: Float { isPlanarCutout ? 0.80 : 0.35 }

    private func nextIdleUnit() -> Float {
        idleRngState &+= 0x9E3779B97F4A7C15
        var z = idleRngState
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z = z ^ (z >> 31)
        return Float(z & 0xFFFFFF) / Float(0x1000000)
    }
    private var ambientCycleIndex: Int = 0
    private var pokeCycleIndex: Int = 0
    private var lastKeyActivityWall: Double? = nil
    private var lastPointerActivityWall: Double? = nil
    private var recentKeyCountForPause: Int = 0
    private var pauseThinkerArmed: Bool = false
    private var lastAmbientEggWall: Double = -1000
    private var lastHoverCuriosityWall: Double = -1000
    private var lastComboPeakTier: Int = 0

    // 窗口拖拽/抛投状态
    private(set) var isDragging: Bool = false
    private(set) var isThrowFlying: Bool = false
    var isWindowLocomoting: Bool = false
    var windowMoveYawHint: Float = 0
    var onStopWindowMotionForPrivacy: (() -> Void)?

    // 时间与代数
    private(set) var simTime: Double = 0
    private(set) var shaderTime: Float = 0
    private(set) var poseGeneration: UInt64 = 1

    // 已装备的 .nwprop 挂点饰品（按互斥槽位存储）
    private(set) var equippedProps: [AccessorySlotId: NwpropAsset] = [:]
    // 接地阴影、三层觉醒暗核紫焰与提示小旗网格
    let shadowQuadMesh: GpuMesh
    let auraPlumeMesh: GpuMesh
    let auraFrontMesh: GpuMesh
    let auraFloorMesh: GpuMesh
    private let flagPoleMesh: GpuMesh
    private let flagClothMesh: GpuMesh

    // 轻量骨骼包围球 + 按主骨骼分桶的全量精确三角索引（零抽样镂空，<0.15ms）
    private var boneLocalCenters: [SIMD3<Float>]
    private var boneLocalRadii: [Float]
    private var boneTriBuckets: [[UInt32]] = []

    init(device: MTLDevice, asset: NwskelAsset, manifest: CharacterManifest, manifestURL: URL, combo: ComboFeverController) {
        self.device = device
        self.asset = asset
        self.manifest = manifest
        self.manifestURL = manifestURL
        self.roles = asset.resolveRoles(manifest.roleBones)
        self.combo = combo
        self.deskRig = DeskRig(device: device, profile: manifest.desk)

        let sp = manifest.springs ?? SpringsProfile()
        self.sBelly = SpringScalar(0, stiffness: sp.bellyStiffness, damping: sp.bellyDamping)
        self.sEarL = SpringScalar(0, stiffness: sp.earStiffness, damping: sp.earDamping)
        self.sEarR = SpringScalar(0, stiffness: sp.earStiffness, damping: sp.earDamping)
        self.sTail = SpringScalar(0, stiffness: sp.tailStiffness, damping: sp.tailDamping)

        self.hasArmIK = (manifest.driver == .deskTyper) && roles.hasDeskArmIK
        self.handPosesL = HandPoseBoneSet(
            rest: asset.jointIndexByName["HandPose_Rest_L"],
            press: asset.jointIndexByName["HandPose_Press_L"],
            mouse: asset.jointIndexByName["HandPose_Mouse_L"],
            open: asset.jointIndexByName["HandPose_Open_L"]
        )
        self.handPosesR = HandPoseBoneSet(
            rest: asset.jointIndexByName["HandPose_Rest_R"],
            press: asset.jointIndexByName["HandPose_Press_R"],
            mouse: asset.jointIndexByName["HandPose_Mouse_R"],
            open: asset.jointIndexByName["HandPose_Open_R"]
        )
        if let ll = roles.lowerArmL, let hl = roles.handL, let lr = roles.lowerArmR, let hr = roles.handR {
            self.armL1 = max(0.05, simd_length(asset.joints[ll].restTranslation))
            self.armL2 = max(0.05, simd_length(asset.joints[hl].restTranslation))
            self.armR1 = max(0.05, simd_length(asset.joints[lr].restTranslation))
            self.armR2 = max(0.05, simd_length(asset.joints[hr].restTranslation))
        }

        let jCount = asset.joints.count
        let rawSkin = jCount * MemoryLayout<simd_float4x4>.stride
        self.skinSlotStrideBytes = (rawSkin + 255) & ~255
        self.skinMatrixBuffer = device.makeBuffer(length: self.skinSlotStrideBytes * Self.ringSlots, options: .storageModeShared)!
        self.jointWorldMatrices = [simd_float4x4](repeating: mat4Identity(), count: jCount)
        self.skinMatrices = [simd_float4x4](repeating: mat4Identity(), count: jCount)
        self.evalLocalRots = asset.joints.map { $0.restRotation }
        self.evalLocalTrans = asset.joints.map { $0.restTranslation }
        self.evalLocalScale = asset.joints.map { $0.restScale }
        self.currentMorphWeights = [Float](repeating: 0, count: asset.morphNames.count)

        self.leftHandSpring = Spring3(.zero, hz: 16.0, damping: 0.82)
        self.rightHandSpring = Spring3(.zero, hz: 16.0, damping: 0.82)

        self.shadowQuadMesh = MeshLoader.makePlane(device: device, width: 1.0, height: 1.0)
        self.auraPlumeMesh = MeshLoader.makePlane(device: device, width: 2.50, height: 1.48)
        self.auraFrontMesh = MeshLoader.makePlane(device: device, width: 2.05, height: 0.58)
        self.auraFloorMesh = MeshLoader.makePlane(device: device, width: 3.40, height: 2.35)
        self.flagPoleMesh = MeshLoader.makeCylinder(device: device, rTop: 0.008, rBot: 0.010, height: 0.36, radSegs: 10)
        self.flagClothMesh = MeshLoader.makeBox(device: device, w: 0.21, h: 0.15, d: 0.014)

        self.boneLocalCenters = [SIMD3<Float>](repeating: .zero, count: jCount)
        self.boneLocalRadii = [Float](repeating: 0.0, count: jCount)

        refreshHomePositions()
        self.leftHandSpring.pos = leftHomePos; self.leftHandGoal = leftHomePos
        self.rightHandSpring.pos = rightHomePos; self.rightHandGoal = rightHomePos
        self.trayBlend = manifest.desk.enabled ? 1.0 : 0.0
        self.sitBlend = (manifest.driver == .deskTyper && manifest.desk.enabled) ? 1.0 : 0.0
        self.cameraBlend = self.trayBlend
        self.armIKWeight = (self.hasArmIK && self.trayBlend > 0.5) ? 1.0 : 0.0
        self.sTorsoLean.value = manifest.posture.neutralLeanDeg
        self.sTorsoLean.target = manifest.posture.neutralLeanDeg
        self.currentClipName = resolveSlotClip(manifest.actionSlots.idle) ?? asset.clips.first?.name ?? ""

        buildHitAcceleration()
        updateCamera(aspect: 400.0 / 440.0, viewportPx: SIMD2<Float>(800, 880))
        step(1.0 / 60.0, frameSlot: 0)
    }

    func refreshHomePositions() {
        let m = deskRig.metrics
        let lPos = deskRig.keyRuntime(for: "F")?.worldTopPos ?? m.planeWorldPoint(x: 0.08, dz: 0.12)
        let rPos = deskRig.keyRuntime(for: "J")?.worldTopPos ?? m.planeWorldPoint(x: -0.05, dz: 0.12)
        leftHomePos = lPos + SIMD3<Float>(0, manifest.posture.handTipOffsetY, manifest.posture.handTipOffsetZ)
        rightHomePos = rPos + SIMD3<Float>(0, manifest.posture.handTipOffsetY, manifest.posture.handTipOffsetZ)
        if leftAssignedKeyId == nil { leftHandGoal = leftHomePos }
        if rightAssignedKeyId == nil && !isMousingActive { rightHandGoal = rightHomePos }
    }

    func applyUpdatedManifest(_ next: CharacterManifest) {
        let deskChanged = (next.desk != manifest.desk)
        manifest = next
        if deskChanged {
            deskRig.reconfigure(profile: next.desk)
            refreshHomePositions()
        }
        sTorsoLean.target = next.posture.neutralLeanDeg
        cameraDirty = true
        poseGeneration &+= 1
    }

    func equipProp(_ prop: NwpropAsset?, in slot: AccessorySlotId) {
        if let p = prop {
            equippedProps[slot] = p
        } else {
            equippedProps.removeValue(forKey: slot)
        }
        poseGeneration &+= 1
    }

    func skinMatrixByteOffset(for slot: Int) -> Int {
        (slot % Self.ringSlots) * skinSlotStrideBytes
    }

    func setSubpixelOffset(_ px: SIMD2<Float>) {
        if simd_distance_squared(subpixelOffsetPx, px) > 1e-8 {
            subpixelOffsetPx = px
            cameraDirty = true
        }
    }

    var currentPalette: PaletteVariant {
        let list = manifest.palettes ?? []
        if list.isEmpty {
            return PaletteVariant(id: "default", label: "默认", tintMode: 0, shadowTint: [0.85, 0.78, 0.70], outlineColor: [0.24, 0.22, 0.20], skinLidColor: [0.95, 0.90, 0.84])
        }
        return list[max(0, min(list.count - 1, paletteIndex))]
    }

    // ---------------- 语义动作槽解析与回退链 ----------------
    private func resolveSlotClip(_ name: String?) -> String? {
        if let n = name, !n.isEmpty, asset.clipByName[n] != nil { return n }
        return nil
    }

    private func idleClipName() -> String {
        resolveSlotClip(manifest.actionSlots.idle) ?? asset.clips.first?.name ?? ""
    }

    func triggerSignatureClip(named clipName: String) {
        guard !privacyMode, asset.clipByName[clipName] != nil else { return }
        let isStanding = (clipName.lowercased().contains("dance") || clipName.lowercased() == "jump")
        playOneShot(clip: clipName, maxDuration: 2.4, standing: isStanding && manifest.driver == .deskTyper, seatedOverlay: !isStanding && manifest.driver == .deskTyper, autonomous: false)
    }

    func triggerActingRoutine(_ routine: VTuberRoutineId, autonomous: Bool = false) {
        guard !privacyMode, usesHandCoverPrivacy else { return }
        cancelOneShot()
        activeActingRoutine = routine
        actingRoutineTime = 0
        actingRoutineAutonomous = autonomous
        steppedNeedsFlush = true
        poseGeneration &+= 1
    }

    func cancelActingRoutine() {
        guard activeActingRoutine != nil else { return }
        activeActingRoutine = nil
        actingRoutineTime = 0
        actingRoutineAutonomous = false
        steppedNeedsFlush = true
        poseGeneration &+= 1
    }

    func applyActingSnapshot(routine: VTuberRoutineId, atTime: Float, seated: Bool = true, frameSlot: Int = 0) {
        applyPoseSnapshot(seated: seated, privacy: false, frameSlot: frameSlot)
        guard usesHandCoverPrivacy else { return }
        activeActingRoutine = routine
        actingRoutineTime = max(0, min(routine.duration, atTime))
        actingRoutineAutonomous = false
        evaluateAndUploadPose(frameSlot: frameSlot)
        poseGeneration &+= 1
    }

    private func playOneShot(clip: String, maxDuration: Float? = nil, standing: Bool = false, seatedOverlay: Bool = false, pauseGlance: Bool = false, autonomous: Bool = false) {
        guard asset.clipByName[clip] != nil else { return }
        cancelActingRoutine()
        oneShotActive = true
        oneShotMaxDuration = maxDuration
        oneShotStanding = standing
        oneShotSeatedOverlay = seatedOverlay
        oneShotIsPauseGlance = pauseGlance
        oneShotIsAutonomous = autonomous
        transitionTo(clip: clip, holdAt: nil, crossfade: 0.14)
    }

    private func cancelOneShot() {
        if !oneShotActive { return }
        oneShotActive = false
        oneShotMaxDuration = nil
        oneShotStanding = false
        oneShotSeatedOverlay = false
        oneShotIsPauseGlance = false
        oneShotIsAutonomous = false
        transitionTo(clip: idleClipName(), holdAt: 0.0, crossfade: 0.12)
    }

    private func transitionTo(clip name: String, holdAt: Float?, crossfade: Float = 0.18) {
        guard asset.clipByName[name] != nil else { return }
        if currentClipName == name {
            holdAtClipTime = holdAt
            return
        }
        prevClipName = currentClipName
        prevClipTime = clipTime
        currentClipName = name
        clipTime = holdAt ?? 0.0
        holdAtClipTime = holdAt
        crossfadeDur = max(0.01, crossfade)
        crossfadeT = 0.0
    }

    // ---------------- 外部输入事件 ----------------
    func setPrivacyMode(_ active: Bool, snapPose: Bool = false) {
        if privacyMode == active && !snapPose { return }
        privacyMode = active
        steppedNeedsFlush = true
        if active {
            onStopWindowMotionForPrivacy?()
            isThrowFlying = false; isWindowLocomoting = false
            heldKeysByCode.removeAll()
            leftAssignedKeyId = nil; rightAssignedKeyId = nil
            deskRig.lockForPrivacy()
            combo.reset()
            cancelOneShot()
            cancelActingRoutine()
            doubleBlinkPending = false; doubleBlinkGapTimer = 0
            ambientHeadTiltTarget = 0; ambientHeadTiltTimer = 0
            idleFidgetTimer = 0; idleFidgetSecondDone = true
            pokeWaveTimer = 0; pokeLaugh = 0; blinkOverlayTimer = 0
            pauseThinkerArmed = false; recentKeyCountForPause = 0
            if snapPose {
                privacyTurnAngle = usesHandCoverPrivacy ? 0.0 : .pi
                privacyCoverBlend = usesHandCoverPrivacy ? 1.0 : 0.0
                ambientHeadTiltZ = 0
                gaze = .zero; targetGaze = .zero
                leftHandGoal = leftHomePos; leftHandSpring.pos = leftHomePos; leftHandSpring.vel = .zero
                rightHandGoal = rightHomePos; rightHandSpring.pos = rightHomePos; rightHandSpring.vel = .zero
                sBelly.value = 0; sBelly.velocity = 0
                sEarL.value = 0; sEarL.velocity = 0; sEarR.value = 0; sEarR.velocity = 0
                idleBreathTimer = 0; holdAtClipTime = 0; clipTime = 0; crossfadeT = 1.0
                poseGeneration &+= 1
            }
        } else if snapPose {
            privacyTurnAngle = 0
            privacyCoverBlend = 0
            poseGeneration &+= 1
        }
    }

    func togglePeekMode(sideRight: Bool? = nil) {
        if let sr = sideRight { peekSideRight = sr }
        peekMode.toggle()
        steppedNeedsFlush = true
        poseGeneration &+= 1
    }

    func applyAgentVisualState(_ st: AgentCopilotState) {
        let next = mapSocketState(st)
        if next == agentState { return }
        agentState = next
        waitingFlagActive = (next == .waiting)
        if !privacyMode {
            if usesHandCoverPrivacy {
                switch next {
                case .thinking:
                    triggerActingRoutine(.chinThink, autonomous: true)
                case .waiting:
                    triggerActingRoutine(.boredDrum, autonomous: true)
                case .success:
                    triggerActingRoutine((ambientCycleIndex % 2 == 0) ? .doublePeace : .hypeFistPump, autonomous: true)
                case .error:
                    triggerActingRoutine(.shockRecoil, autonomous: true)
                case .working, .idle:
                    if actingRoutineAutonomous && (activeActingRoutine == .chinThink || activeActingRoutine == .boredDrum) {
                        cancelActingRoutine()
                    }
                }
            } else if next == .success, let c = resolveSlotClip(manifest.actionSlots.celebrate) ?? resolveSlotClip(manifest.actionSlots.jump) {
                playOneShot(clip: c, maxDuration: 1.6, standing: manifest.driver == .deskTyper, autonomous: true)
            } else if next == .error, let c = resolveSlotClip(manifest.actionSlots.hit) {
                playOneShot(clip: c, maxDuration: 0.9, seatedOverlay: manifest.driver == .deskTyper, autonomous: true)
            }
        }
    }

    func onKeyDown(keyCode: UInt16, isRepeat: Bool, lowPowerMode: Bool = false) {
        if privacyMode || shouldSilenceKeyInput { return }
        steppedNeedsFlush = true
        let nowWall = clockProvider()
        lastKeyActivityWall = nowWall
        if !isRepeat {
            recentKeyCountForPause += 1
            if recentKeyCountForPause >= 8 { pauseThinkerArmed = true }
        }

        // 0.12s 快速打断自主演出与自然歪头微动作，立即回位敲键
        if oneShotActive && oneShotIsAutonomous { cancelOneShot() }
        if activeActingRoutine != nil && actingRoutineAutonomous { cancelActingRoutine() }
        doubleBlinkPending = false; doubleBlinkGapTimer = 0
        ambientHeadTiltTarget = 0; ambientHeadTiltTimer = 0
        idleFidgetTimer = 0; idleFidgetSecondDone = true

        let rawId = MAC_KEYCODE_TO_NAIWA[keyCode] ?? "SPACE"
        let resolved = deskRig.resolveKey(rawId) ?? ("SPACE", "Space")
        let physId = resolved.physicalId
        let bubble = resolved.bubble
        heldKeysByCode[keyCode] = HeldKeyEntry(keyId: physId, pressedAt: nowWall, bubble: bubble)
        deskRig.pressKey(id: physId)

        let keyRT = deskRig.keyRuntime(for: physId)
        let kPos = keyRT?.worldTopPos ?? leftHomePos
        let isLeft = deskRig.isLeftHandKey(physId)
        if isLeft {
            leftAssignedKeyId = physId
            leftHandGoal = kPos + SIMD3<Float>(0, manifest.posture.handTipOffsetY * strikeTipYFactor, manifest.posture.handTipOffsetZ)
            leftStrikeTimer = 0.11
        } else {
            rightAssignedKeyId = physId
            mousingUntil = -10.0 // 打字立即把右手从鼠标切回键盘
            rightHandGoal = kPos + SIMD3<Float>(0, manifest.posture.handTipOffsetY * strikeTipYFactor, manifest.posture.handTipOffsetZ)
            rightStrikeTimer = 0.11
        }

        idleBreathTimer = 1.45
        if !isRepeat {
            let amp: Float = (dramaLevel == .quiet) ? 0.55 : (dramaLevel == .spicy ? 1.25 : 1.0)
            sBelly.impulse(1.35 * amp)
            sHipSquash.impulse(-0.55 * amp)
            sHeadSquash.impulse(0.62 * amp)
            sEarL.impulse((isLeft ? -2.4 : 1.1) * amp)
            sEarR.impulse((isLeft ? -1.1 : 2.4) * amp)
            sTail.impulse((isLeft ? 2.8 : -2.8) * amp)
            if manifest.driver == .ambient {
                ambientBounce.impulse(1.9 * amp)
                sTorsoRoll.target = clampf((isLeft ? 6.0 : -6.0) * amp, -12, 12)
                sTorsoLean.target = manifest.posture.neutralLeanDeg + 5.5 * amp
            } else {
                sTorsoYaw.target = clampf(kPos.x * 16.0, -10, 10)
                sTorsoLean.target = clampf(manifest.posture.neutralLeanDeg + (kPos.z - deskRig.metrics.nearZ) * 14.0, manifest.posture.minLeanDeg, manifest.posture.maxLeanDeg)
            }
            sHeadYaw.target = clampf(kPos.x * 0.25, -0.22, 0.22)
            sHeadPitch.target = 0.08
            targetGaze = SIMD2<Float>(clampf(kPos.x * 0.65, -0.62, 0.62), -0.18)

            let eff: KeyEffector = isLeft ? .limb(.leftHand) : .limb(.rightHand)
            combo.recordKeyHit(
                keyId: physId, label: bubble,
                worldPos: kPos + SIMD3<Float>(0, 0.04, 0),
                effector: eff
            )
            if effectiveShowKeyBubbles {
                combo.syncHeldKeys(currentHeldVisuals())
            } else {
                combo.popups.removeAll()
            }
        }
    }

    @discardableResult
    func onKeyUp(keyCode: UInt16) -> Bool {
        guard let removed = heldKeysByCode.removeValue(forKey: keyCode) else { return false }
        steppedNeedsFlush = true
        let stillSame = heldKeysByCode.values.contains(where: { $0.keyId == removed.keyId })
        if !stillSame { deskRig.releaseKey(id: removed.keyId) }
        if leftAssignedKeyId == removed.keyId {
            leftAssignedKeyId = heldKeysByCode.values.filter { deskRig.isLeftHandKey($0.keyId) }.max(by: { $0.pressedAt < $1.pressedAt })?.keyId
            if let nid = leftAssignedKeyId, let rt = deskRig.keyRuntime(for: nid) {
                leftHandGoal = rt.worldTopPos + SIMD3<Float>(0, manifest.posture.handTipOffsetY * strikeTipYFactor, manifest.posture.handTipOffsetZ)
            } else {
                leftHandGoal = leftHomePos
            }
        }
        if rightAssignedKeyId == removed.keyId {
            rightAssignedKeyId = heldKeysByCode.values.filter { !deskRig.isLeftHandKey($0.keyId) }.max(by: { $0.pressedAt < $1.pressedAt })?.keyId
            if let nid = rightAssignedKeyId, let rt = deskRig.keyRuntime(for: nid) {
                rightHandGoal = rt.worldTopPos + SIMD3<Float>(0, manifest.posture.handTipOffsetY * strikeTipYFactor, manifest.posture.handTipOffsetZ)
            } else {
                rightHandGoal = rightHomePos
            }
        }
        if effectiveShowKeyBubbles {
            combo.syncHeldKeys(currentHeldVisuals())
        } else {
            combo.syncHeldKeys([])
        }
        return true
    }

    private func currentHeldVisuals() -> [HeldKeyVisual] {
        var seen = Set<String>()
        var res: [HeldKeyVisual] = []
        for e in heldKeysByCode.values where !seen.contains(e.keyId) {
            seen.insert(e.keyId)
            let wp = (deskRig.keyRuntime(for: e.keyId)?.worldTopPos ?? leftHomePos) + SIMD3<Float>(0, 0.04, 0)
            res.append(HeldKeyVisual(keyId: e.keyId, label: e.bubble, worldPos: wp, effector: deskRig.isLeftHandKey(e.keyId) ? .limb(.leftHand) : .limb(.rightHand)))
        }
        return res
    }

    func onMouseMove(nx: Float, ny: Float) {
        if privacyMode { return }
        lastPointerActivityWall = clockProvider()
        let gx = clampf((0.5 - nx) * 1.4, -0.75, 0.75)
        let gy = clampf((0.5 - ny) * 1.1, -0.55, 0.55)
        targetGaze = SIMD2<Float>(gx, gy)
        sHeadYaw.target = gx * 0.24
        sHeadPitch.target = -gy * 0.16
        if manifest.desk.enabled && trayBlend > 0.5 && !isDragging && !isThrowFlying && !peekMode && rightAssignedKeyId == nil {
            mousingUntil = simTime + 1.05
            deskRig.setMouseNormalized(nx: nx, ny: ny)
        }
    }

    func syncPassiveCursor(nx: Float, ny: Float) {
        if privacyMode { return }
        if simTime <= mousingUntil {
            deskRig.setMouseNormalized(nx: nx, ny: ny)
            let gx = clampf((0.5 - nx) * 1.4, -0.75, 0.75)
            let gy = clampf((0.5 - ny) * 1.1, -0.55, 0.55)
            targetGaze = SIMD2<Float>(gx, gy)
        }
    }

    func onMouseClick(right: Bool) {
        if privacyMode { return }
        lastPointerActivityWall = clockProvider()
        idleBreathTimer = 1.2
        sBelly.impulse(0.85)
        sEarL.impulse(right ? 1.4 : -1.4)
        sEarR.impulse(right ? -1.4 : 1.4)
        if manifest.driver == .ambient { ambientBounce.impulse(1.3) }
        if manifest.desk.enabled && trayBlend > 0.5 && !isDragging && !isThrowFlying && !peekMode {
            mousingUntil = simTime + 1.05
            deskRig.clickMouse(right: right)
        }
    }

    func onBellyPoke() {
        if privacyMode { return }
        lastPointerActivityWall = clockProvider()
        pokeWaveTimer = 0.85
        pokeLaugh = 1.0
        sBelly.impulse(2.4)
        sHipSquash.impulse(-1.1)
        sHeadSquash.impulse(1.0)
        sEarL.impulse(-3.2); sEarR.impulse(3.2); sTail.impulse(4.0)
        if manifest.driver == .ambient { ambientBounce.impulse(2.8) }
        idleBreathTimer = 1.6
        let pool = (manifest.actionSlots.poke ?? []).compactMap { resolveSlotClip($0) }
        if !peekMode && !isThrowFlying {
            if usesHandCoverPrivacy && (pokeCycleIndex % 2 == 1 || pool.isEmpty) {
                let vPool = VTuberActingLibrary.pokePool
                let r = vPool[(pokeCycleIndex / 2) % vPool.count]
                pokeCycleIndex &+= 1
                triggerActingRoutine(r, autonomous: false)
            } else if !pool.isEmpty {
                let clipIdx = usesHandCoverPrivacy ? (pokeCycleIndex / 2) : pokeCycleIndex
                let clip = pool[clipIdx % pool.count]
                pokeCycleIndex &+= 1
                playOneShot(clip: clip, maxDuration: 1.9, standing: false, seatedOverlay: manifest.driver == .deskTyper, autonomous: false)
            }
        }
    }

    func onDragBegan() {
        lastPointerActivityWall = clockProvider()
        isDragging = true; isThrowFlying = false; isWindowLocomoting = false
        frozenTrayForDrag = trayBlend; frozenCamForDrag = cameraBlend
        sitBlend = 0.0; armIKWeight = 0.0; overlayMaskWeight = 0.0
        cancelOneShot()
        cancelActingRoutine()
        heldKeysByCode.removeAll()
        leftAssignedKeyId = nil; rightAssignedKeyId = nil
        leftStrikeTimer = 0; rightStrikeTimer = 0
        leftHandGoal = leftHomePos; rightHandGoal = rightHomePos
        mousingUntil = -10.0
        combo.syncHeldKeys([])
        deskRig.lockForPrivacy()
        holdAtClipTime = nil; idleBreathTimer = 1.8
        poseGeneration &+= 1
    }

    func onDragMoved(velPtPerSec: SIMD2<Float>) {
        if !isDragging { return }
        let cx = clampf(velPtPerSec.x / 900.0, -1.6, 1.6)
        let cy = clampf(velPtPerSec.y / 900.0, -1.6, 1.6)
        dragSway.vel += SIMD3<Float>(-cx * 2.2, -cy * 1.6, 0)
        sBelly.impulse(-cy * 0.6)
        sEarL.impulse(cx * 2.0); sEarR.impulse(cx * 2.0)
        sTail.impulse(-cx * 2.8)
    }

    func onDragEnded(willThrow: Bool) {
        lastPointerActivityWall = clockProvider()
        isDragging = false
        frozenTrayForDrag = nil; frozenCamForDrag = nil
        if willThrow {
            isThrowFlying = true
            if let jc = resolveSlotClip(manifest.actionSlots.jump) {
                transitionTo(clip: jc, holdAt: nil, crossfade: 0.12)
            }
        } else {
            sHipSquash.impulse(-1.1); sBelly.impulse(1.0); idleBreathTimer = 1.4
            transitionTo(clip: idleClipName(), holdAt: 0.0, crossfade: 0.20)
        }
    }

    func onThrowLanded(impactSpeed: Float) {
        isThrowFlying = false
        let str = clampf(impactSpeed / 800.0, 0.5, 1.5)
        sHipSquash.impulse(-2.0 * str); sBelly.impulse(1.8 * str)
        if let hc = resolveSlotClip(manifest.actionSlots.hit) {
            playOneShot(clip: hc, maxDuration: 0.85, seatedOverlay: trayBlend > 0.5 && manifest.driver == .deskTyper)
        }
    }

    // ---------------- 自然活物小巧思（120Hz 短促唤醒，演完回落 0 FPS） ----------------
    @discardableResult
    func triggerOrganicAmbientMoment(now: Double, lowPowerMode: Bool = false) -> Bool {
        if privacyMode || shouldSilenceKeyInput || lowPowerMode { return false }
        if isDragging || isThrowFlying || isWindowLocomoting || peekMode || oneShotActive || activeActingRoutine != nil || !heldKeysByCode.isEmpty { return false }
        if agentState != .idle || combo.tier > 0 { return false }

        let keyIdle = lastKeyActivityWall.map { max(0, now - $0) } ?? 25.0
        let ptrIdle = lastPointerActivityWall.map { max(0, now - $0) } ?? 25.0
        let presenceIdle: Double
        switch (lastKeyActivityWall, lastPointerActivityWall) {
        case let (k?, p?): presenceIdle = max(0, now - max(k, p))
        case let (k?, nil): presenceIdle = max(0, now - k)
        case let (nil, p?): presenceIdle = max(0, now - p)
        case (nil, nil): presenceIdle = 25.0
        }
        // 真正离开电脑超过 120s 保持彻底静默（0% CPU）
        if presenceIdle > 120.0 {
            pauseThinkerArmed = false; recentKeyCountForPause = 0
            return false
        }

        // 1. 打字停顿 8s 托腮/歪头思考
        if pauseThinkerArmed && keyIdle >= 8.0 && dramaLevel != .quiet {
            pauseThinkerArmed = false; recentKeyCountForPause = 0
            if usesHandCoverPrivacy && nextIdleUnit() < 0.72 {
                let r: VTuberRoutineId = (nextIdleUnit() < 0.60) ? .chinThink : .boredDrum
                triggerActingRoutine(r, autonomous: true)
                return true
            }
            if let tc = resolveSlotClip(manifest.actionSlots.typing_pause) {
                blinkOverlayTimer = 0.24
                playOneShot(clip: tc, maxDuration: 1.9, seatedOverlay: manifest.driver == .deskTyper, pauseGlance: true, autonomous: true)
                return true
            }
        }

        // 2. 闲置防重复随机彩蛋（2.5D 角色优先混入通用 VTuber 演艺剧目库，兼顾旧烘焙动作）
        let eggMinIdle: Double = (dramaLevel == .spicy) ? 8.0 : 14.0
        let eggCooldown: Double = (dramaLevel == .spicy) ? 13.0 : 21.0
        let eggs = (manifest.actionSlots.idle_egg ?? []).compactMap { resolveSlotClip($0) }
        if dramaLevel != .quiet && (usesHandCoverPrivacy || !eggs.isEmpty) && keyIdle >= eggMinIdle && ptrIdle >= 3.5 && simTime > mousingUntil && (now - lastAmbientEggWall) >= eggCooldown {
            lastAmbientEggWall = now
            if usesHandCoverPrivacy && (eggs.isEmpty || nextIdleUnit() < 0.78) {
                let pick: VTuberRoutineId
                if keyIdle >= 28.0 && lastActingEggId != .sleepyDoze && nextIdleUnit() < 0.35 {
                    pick = .sleepyDoze
                } else {
                    let vPool = VTuberActingLibrary.idleEggPool.filter { $0 != lastActingEggId }
                    let idx = min(vPool.count - 1, Int(nextIdleUnit() * Float(vPool.count)))
                    pick = vPool[idx]
                }
                lastActingEggId = pick
                sBelly.impulse(0.9); sTail.impulse(2.0)
                triggerActingRoutine(pick, autonomous: true)
                return true
            }
            let pool = eggs.count > 1 ? eggs.filter { $0 != lastIdleEggName } : eggs
            let pickIdx = min(pool.count - 1, Int(nextIdleUnit() * Float(pool.count)))
            let clip = pool[pickIdx]
            lastIdleEggName = clip
            let standing = (manifest.driver == .deskTyper) && (clip.lowercased().contains("dance") || clip.lowercased() == "jump")
            sBelly.impulse(1.1); sTail.impulse(2.5)
            playOneShot(clip: clip, maxDuration: standing ? 1.55 : 1.85, standing: standing, seatedOverlay: !standing && manifest.driver == .deskTyper, autonomous: true)
            return true
        }

        // 活跃滑鼠期间不抢手眼跟随
        if simTime <= mousingUntil { return false }

        // 3. 7 种防连续重复的轻量活物微动作（演完 1~1.6s 内自动收敛回 0 FPS 休眠）
        var kind = Int(nextIdleUnit() * 7.0) % 7
        if kind == lastMicroIdleKind { kind = (kind + 1 + Int(nextIdleUnit() * 5.0)) % 7 }
        lastMicroIdleKind = kind
        ambientCycleIndex &+= 1
        let sign: Float = (nextIdleUnit() < 0.5) ? 1.0 : -1.0

        switch kind {
        case 0:
            // 深呼吸叹气：肚皮轻鼓回落 + 单眨眼 + 微微放松点头
            blinkOverlayTimer = 0.28
            sBelly.impulse(0.95)
            sHipSquash.impulse(-0.42)
            sHeadSquash.impulse(0.45)
            idleBreathTimer = 1.25
        case 1:
            // 好奇四处张望（不总是盯鼠标，随机扫向屏幕四周或桌面）
            let gx = sign * (0.28 + nextIdleUnit() * 0.36)
            let gy = (nextIdleUnit() - 0.45) * 0.65
            targetGaze = SIMD2<Float>(gx, gy)
            sHeadYaw.target = gx * 0.30
            sHeadPitch.target = -gy * 0.14
            ambientHeadTiltTarget = sign * (0.05 + nextIdleUnit() * 0.06)
            ambientHeadTiltTimer = 1.05
            if nextIdleUnit() < 0.45 { blinkOverlayTimer = 0.22 }
        case 2:
            // 快速双眨眼 + 温柔瞄向当前光标/用户
            let (nx, ny) = InputMonitor.normalizedCursorOnCurrentScreen()
            let gx = clampf((0.5 - nx) * 1.15, -0.58, 0.58)
            let gy = clampf((0.5 - ny) * 0.80, -0.38, 0.38)
            targetGaze = SIMD2<Float>(gx, gy)
            sHeadYaw.target = gx * 0.24
            sHeadPitch.target = -gy * 0.12
            blinkOverlayTimer = 0.22
            doubleBlinkPending = true; doubleBlinkGapTimer = 0.11
            sEarL.impulse(-1.4); sEarR.impulse(1.4); sTail.impulse(2.0)
        case 3:
            // 俏皮歪头 + 轻抖耳尾
            ambientHeadTiltTarget = sign * (0.09 + nextIdleUnit() * 0.07)
            ambientHeadTiltTimer = 1.10
            targetGaze = SIMD2<Float>(sign * 0.22, 0.12)
            sHeadSquash.impulse(0.36)
            sEarL.impulse(-2.1 * sign); sEarR.impulse(1.3 * sign); sTail.impulse(2.6 * sign)
        case 4:
            // 无聊轻敲手指 / 小幅度踮脚弹跳
            if manifest.driver == .deskTyper && manifest.desk.enabled {
                leftStrikeTimer = 0.11
                idleFidgetTimer = 0.34
                idleFidgetSecondDone = false
                targetGaze = SIMD2<Float>(sign * 0.14, -0.26)
                sHeadPitch.target = 0.10
            } else {
                ambientBounce.impulse(1.6)
                sTail.impulse(2.8)
            }
            if nextIdleUnit() < 0.5 { blinkOverlayTimer = 0.22 }
        case 5:
            // 久坐重心微晃 + 轻耸肩
            sTorsoRoll.impulse(sign * 32.0)
            sTorsoYaw.target = sign * 5.0
            sBelly.impulse(0.55)
            ambientHeadTiltTarget = -sign * 0.06
            ambientHeadTiltTimer = 0.88
            blinkOverlayTimer = 0.24
            idleBreathTimer = 0.95
        default:
            // 久置 >32s 偶发慢眨眼小打盹点头；否则短促微笑瞄一眼用户
            if keyIdle > 32.0 {
                blinkOverlayTimer = 0.38
                sHeadPitch.target = 0.18
                sHeadSquash.impulse(-0.35)
                sBelly.impulse(0.75)
                ambientHeadTiltTarget = sign * 0.08
                ambientHeadTiltTimer = 1.20
            } else {
                pokeLaugh = 0.46
                targetGaze = SIMD2<Float>(0, 0.10)
                sBelly.impulse(0.85); sTail.impulse(2.4)
                ambientHeadTiltTarget = sign * 0.07
                ambientHeadTiltTimer = 0.85
            }
        }
        return true
    }

    @discardableResult
    func triggerHoverCuriosity(now: Double, nx: Float, ny: Float) -> Bool {
        if privacyMode || shouldSilenceKeyInput || isDragging || isThrowFlying || peekMode || oneShotActive || activeActingRoutine != nil || !heldKeysByCode.isEmpty { return false }
        let cd: Double = (dramaLevel == .spicy) ? 14.0 : 22.0
        guard (now - lastHoverCuriosityWall) >= cd else { return false }
        lastHoverCuriosityWall = now
        let gx = clampf((0.5 - nx) * 1.3, -0.65, 0.65)
        let gy = clampf((0.5 - ny) * 0.9, -0.45, 0.45)
        targetGaze = SIMD2<Float>(gx, gy)
        sHeadYaw.target = gx * 0.30
        ambientHeadTiltTarget = (gx >= 0) ? 0.14 : -0.14
        ambientHeadTiltTimer = 1.05
        blinkOverlayTimer = 0.24; doubleBlinkPending = true; doubleBlinkGapTimer = 0.12
        if dramaLevel != .quiet {
            pokeLaugh = 0.85
            sBelly.impulse(1.2); sEarL.impulse(-2.2); sEarR.impulse(2.2); sTail.impulse(3.2)
            if manifest.driver == .ambient { ambientBounce.impulse(1.5) }
        }
        return true
    }

    // ---------------- 目标三层姿态 ----------------
    private func desiredTargets() -> (sit: Float, tray: Float, ik: Float, overlay: Float, layer: PostureLayer) {
        let deskOn: Float = manifest.desk.enabled ? 1.0 : 0.0
        if manifest.driver == .ambient {
            let showTray: Float = (peekMode || isThrowFlying || isWindowLocomoting) ? 0.0 : deskOn
            return (0.0, showTray, 0.0, 0.0, showTray > 0.5 ? .seatedDesk : .freeRoaming)
        }
        if privacyMode {
            let keepTray: Float = peekMode ? 0.0 : deskOn
            return (keepTray, keepTray, 0.0, 0.0, keepTray > 0.5 ? .seatedDesk : .freeRoaming)
        }
        if peekMode || isThrowFlying || isWindowLocomoting {
            return (0.0, 0.0, 0.0, 0.0, .freeRoaming)
        }
        if oneShotActive && oneShotStanding {
            return (0.0, deskOn, 0.0, 0.0, .standingBehind)
        }
        if oneShotActive && oneShotSeatedOverlay {
            return (deskOn, deskOn, 0.0, 1.0, .seatedDesk)
        }
        return (deskOn, deskOn, (hasArmIK && deskOn > 0.5) ? 1.0 : 0.0, 0.0, deskOn > 0.5 ? .seatedDesk : .freeRoaming)
    }

    func isSettled() -> Bool {
        if isDragging || isThrowFlying || isWindowLocomoting || oneShotActive || activeActingRoutine != nil || !heldKeysByCode.isEmpty { return false }
        if crossfadeT < 0.999 || holdAtClipTime == nil { return false }
        if idleBreathTimer > 0.01 || idleFidgetTimer > 0.01 || pokeWaveTimer > 0.01 || pokeLaugh > 0.01 || blinkOverlayTimer > 0.01 { return false }
        if doubleBlinkPending || doubleBlinkGapTimer > 0.005 || ambientHeadTiltTimer > 0.01 || abs(ambientHeadTiltZ - ambientHeadTiltTarget) > 0.005 { return false }
        if awakenGlow > 0.02 || combo.isBusy || simTime <= mousingUntil { return false }
        if leftStrikeTimer > 0.005 || rightStrikeTimer > 0.005 { return false }
        if abs(leftWristPitch) > 0.005 || abs(rightWristPitch) > 0.005 { return false }
        let tgt = desiredTargets()
        if abs(sitBlend - tgt.sit) > 0.005 || abs(trayBlend - tgt.tray) > 0.005 || abs(armIKWeight - tgt.ik) > 0.01 || abs(overlayMaskWeight - tgt.overlay) > 0.01 { return false }
        if manifest.desk.enabled && !deskRig.isSettled() { return false }
        let turnGoal: Float = (privacyMode && !usesHandCoverPrivacy) ? .pi : 0.0
        let coverGoal: Float = (privacyMode && usesHandCoverPrivacy) ? 1.0 : 0.0
        if abs(privacyTurnAngle - turnGoal) > 0.01 || abs(privacyCoverBlend - coverGoal) > 0.01 { return false }
        if abs(peekSlideBlend - (peekMode ? 1.0 : 0.0)) > 0.01 { return false }
        if abs(sBelly.value) > 0.015 || abs(sBelly.velocity) > 0.015 { return false }
        if abs(sHipSquash.value) > 0.015 || abs(sHipSquash.velocity) > 0.015 { return false }
        if abs(sHeadSquash.value) > 0.015 || abs(sHeadSquash.velocity) > 0.015 { return false }
        if abs(sEarL.value) > 0.02 || abs(sEarL.velocity) > 0.04 || abs(sEarR.value) > 0.02 || abs(sEarR.velocity) > 0.04 { return false }
        if abs(sTail.value) > 0.02 || abs(sTail.velocity) > 0.04 { return false }
        if abs(ambientBounce.value) > 0.012 || abs(ambientBounce.velocity) > 0.02 { return false }
        if hasArmIK {
            if simd_length_squared(leftHandSpring.vel) > 0.002 || simd_distance_squared(leftHandSpring.pos, leftHandGoal) > 1e-4 { return false }
            if simd_length_squared(rightHandSpring.vel) > 0.002 || simd_distance_squared(rightHandSpring.pos, rightHandGoal) > 1e-4 { return false }
        }
        if simd_length_squared(gaze - targetGaze) > 1e-4 { return false }
        return true
    }

    // ---------------- 确定性姿态快照（供 --contact-sheet 与离线裁判使用） ----------------
    func applyPoseSnapshot(clipName: String? = nil, atTime: Float = 0, seated: Bool = true, privacy: Bool = false, keys: [String] = [], mouseNorm: SIMD2<Float>? = nil, frameSlot: Int = 0) {
        privacyMode = privacy
        privacyTurnAngle = (privacy && !usesHandCoverPrivacy) ? .pi : 0.0
        privacyCoverBlend = (privacy && usesHandCoverPrivacy) ? 1.0 : 0.0
        peekMode = false; peekSlideBlend = 0
        isDragging = false; isThrowFlying = false; isWindowLocomoting = false
        oneShotActive = false; oneShotStanding = false; oneShotSeatedOverlay = false
        activeActingRoutine = nil; actingRoutineTime = 0; actingRoutineAutonomous = false
        heldKeysByCode.removeAll()
        deskRig.lockForPrivacy()
        leftAssignedKeyId = nil; rightAssignedKeyId = nil
        mousingUntil = -10.0

        let deskOn: Float = (seated && manifest.desk.enabled) ? 1.0 : 0.0
        trayBlend = deskOn
        sitBlend = (seated && manifest.driver == .deskTyper && manifest.desk.enabled) ? 1.0 : 0.0
        cameraBlend = deskOn
        armIKWeight = (hasArmIK && deskOn > 0.5 && !privacy && clipName == nil) ? 1.0 : 0.0
        overlayMaskWeight = 0.0
        if let cn = clipName, asset.clipByName[cn] != nil {
            currentClipName = cn; clipTime = atTime; holdAtClipTime = atTime; crossfadeT = 1.0
            if seated && manifest.driver == .deskTyper && cn != idleClipName() {
                let stand = cn.lowercased().contains("dance") || cn.lowercased() == "jump"
                if stand { sitBlend = 0.0; armIKWeight = 0.0 }
                else { overlayMaskWeight = 1.0; armIKWeight = 0.0 }
            }
        } else {
            currentClipName = idleClipName(); clipTime = atTime; holdAtClipTime = atTime; crossfadeT = 1.0
        }

        refreshHomePositions()
        leftHandGoal = leftHomePos; rightHandGoal = rightHomePos
        for k in keys {
            if let rt = deskRig.keyRuntime(for: k) {
                deskRig.pressKey(id: k)
                let p = rt.worldTopPos + SIMD3<Float>(0, manifest.posture.handTipOffsetY * 0.35, manifest.posture.handTipOffsetZ)
                if deskRig.isLeftHandKey(k) { leftAssignedKeyId = k; leftHandGoal = p }
                else { rightAssignedKeyId = k; rightHandGoal = p }
            }
        }
        if let mn = mouseNorm, !privacy {
            mousingUntil = simTime + 2.0
            deskRig.setMouseNormalized(nx: mn.x, ny: mn.y)
            for _ in 0..<25 { deskRig.step(1.0/60.0, frameSlot: frameSlot) }
            rightHandGoal = mouseWristGoalWorld(isSnapshot: true)
        }
        leftHandSpring.pos = leftHandGoal; leftHandSpring.vel = .zero
        rightHandSpring.pos = rightHandGoal; rightHandSpring.vel = .zero
        leftStrikeTimer = 0; rightStrikeTimer = 0
        leftWristPitch = (leftAssignedKeyId != nil && armIKWeight > 0.5) ? 0.11 : 0.0
        rightWristPitch = ((rightAssignedKeyId != nil || (mouseNorm != nil && !privacy)) && armIKWeight > 0.5) ? 0.11 : 0.0
        sTorsoLean.value = manifest.posture.neutralLeanDeg; sTorsoLean.target = manifest.posture.neutralLeanDeg; sTorsoLean.velocity = 0
        sTorsoYaw.value = 0; sTorsoYaw.target = 0; sTorsoYaw.velocity = 0
        sTorsoRoll.value = 0; sTorsoRoll.target = 0; sTorsoRoll.velocity = 0
        sHeadYaw.value = 0; sHeadPitch.value = 0; ambientHeadTiltZ = 0
        gaze = .zero; targetGaze = .zero
        evaluateAndUploadPose(frameSlot: frameSlot)
        cameraDirty = true
    }

    // ---------------- 主帧步进 ----------------
    func step(_ dt: Float, frameSlot: Int = 0, lowPowerMode: Bool = false) {
        let safeDt = clampf(dt, 0, 0.05)
        simTime += Double(safeDt)
        shaderTime = Float(simTime.truncatingRemainder(dividingBy: 3600.0))
        let nowWall = clockProvider()

        // 硬件键态自愈
        if !heldKeysByCode.isEmpty && (nowWall - lastStuckAuditWall) >= 0.40 {
            lastStuckAuditWall = nowWall
            let stale = heldKeysByCode.filter { (nowWall - $0.value.pressedAt) >= 0.35 && !hardwareKeyDownChecker($0.key) }.map { $0.key }
            for c in stale { _ = onKeyUp(keyCode: c) }
        }

        combo.step(safeDt)
        if combo.tier > lastComboPeakTier {
            lastComboPeakTier = combo.tier
        } else if combo.tier == 0 && lastComboPeakTier >= 2 && !privacyMode && !oneShotActive {
            lastComboPeakTier = 0
            blinkOverlayTimer = max(blinkOverlayTimer, 0.24)
            pokeLaugh = max(pokeLaugh, 0.65)
            sBelly.impulse(0.9); sTail.impulse(2.4)
        }
        let wantLv3 = !privacyMode && (combo.tier >= 3)
        awakenTier = wantLv3 ? 3 : combo.tier
        let targetAwaken: Float = wantLv3 ? max(0.92, combo.displayEnergy) : 0.0
        awakenGlow += (targetAwaken - awakenGlow) * min(1, safeDt * 9.0)
        if abs(awakenGlow - targetAwaken) < 0.004 { awakenGlow = targetAwaken }

        let fierceGoal: Float
        if privacyMode {
            fierceGoal = 0.0
        } else if combo.tier >= 3 {
            fierceGoal = 0.88
        } else if combo.tier == 2 {
            fierceGoal = 0.36
        } else if agentState == .working || agentState == .thinking {
            fierceGoal = 0.14
        } else {
            fierceGoal = 0.0
        }
        fierceSlant += (fierceGoal - fierceSlant) * min(1, safeDt * 10.0)
        if abs(fierceSlant - fierceGoal) < 0.004 { fierceSlant = fierceGoal }

        idleBreathTimer = max(0, idleBreathTimer - safeDt)
        if idleFidgetTimer > 0 {
            idleFidgetTimer = max(0, idleFidgetTimer - safeDt)
            if !idleFidgetSecondDone && idleFidgetTimer <= 0.17 {
                idleFidgetSecondDone = true
                rightStrikeTimer = 0.11
            }
        }
        leftStrikeTimer = max(0, leftStrikeTimer - safeDt)
        rightStrikeTimer = max(0, rightStrikeTimer - safeDt)

        // 2.5D/3D 击键与握鼠腕部微抬-下扣弹性俯仰（无突跳，自动回零休眠）
        let wristTargetPitch: (Float, Bool, Bool, Float) -> Float = { strikeT, keyHeld, mousing, clickPress in
            if self.armIKWeight < 0.35 || self.privacyMode { return 0.0 }
            if strikeT > 0.002 {
                let u = 1.0 - clampf(strikeT / 0.11, 0, 1)
                if u < 0.30 {
                    return -0.09 * sin((u / 0.30) * .pi * 0.5)
                } else if u < 0.72 {
                    let k = (u - 0.30) / 0.42
                    return mixf(-0.09, 0.21, smoothstepf(0, 1, k))
                } else {
                    let k = (u - 0.72) / 0.28
                    return mixf(0.21, keyHeld ? 0.11 : 0.0, smoothstepf(0, 1, k))
                }
            }
            if keyHeld { return 0.11 }
            if mousing { return 0.13 + clampf(clickPress, 0, 1) * 0.14 }
            return 0.0
        }
        let mClick = max(deskRig.mousePressL, deskRig.mousePressR)
        let tgtPitchL = wristTargetPitch(leftStrikeTimer, leftAssignedKeyId != nil, false, 0)
        let tgtPitchR = wristTargetPitch(rightStrikeTimer, rightAssignedKeyId != nil, isMousingActive && rightAssignedKeyId == nil, mClick)
        let pitchAlpha = min(1.0, safeDt * 24.0)
        leftWristPitch += (tgtPitchL - leftWristPitch) * pitchAlpha
        rightWristPitch += (tgtPitchR - rightWristPitch) * pitchAlpha
        if abs(leftWristPitch - tgtPitchL) < 0.003 { leftWristPitch = tgtPitchL }
        if abs(rightWristPitch - tgtPitchR) < 0.003 { rightWristPitch = tgtPitchR }
        if blinkOverlayTimer > 0 {
            blinkOverlayTimer = max(0, blinkOverlayTimer - safeDt)
        } else if doubleBlinkPending {
            doubleBlinkGapTimer = max(0, doubleBlinkGapTimer - safeDt)
            if doubleBlinkGapTimer <= 0.001 { doubleBlinkPending = false; blinkOverlayTimer = 0.22 }
        }
        if ambientHeadTiltTimer > 0 {
            ambientHeadTiltTimer = max(0, ambientHeadTiltTimer - safeDt)
            if ambientHeadTiltTimer <= 0.001 { ambientHeadTiltTarget = 0 }
        }
        ambientHeadTiltZ += (ambientHeadTiltTarget - ambientHeadTiltZ) * min(1, safeDt * 9.0)
        if abs(ambientHeadTiltZ - ambientHeadTiltTarget) < 0.002 { ambientHeadTiltZ = ambientHeadTiltTarget }

        if pokeWaveTimer > 0 {
            pokeWaveTimer = max(0, pokeWaveTimer - safeDt)
            sBelly.target = sin(pokeWaveTimer * 24.0) * 0.40 * (pokeWaveTimer / 0.85)
            pokeLaugh = min(1.0, pokeWaveTimer / 0.45)
        } else {
            sBelly.target = 0
            pokeLaugh = max(0, pokeLaugh - safeDt * 4.5)
        }

        let turnGoal: Float = (privacyMode && !usesHandCoverPrivacy) ? .pi : 0.0
        privacyTurnAngle += (turnGoal - privacyTurnAngle) * min(1, safeDt * 10.0)
        if abs(privacyTurnAngle - turnGoal) < 0.002 { privacyTurnAngle = turnGoal }
        let coverGoal: Float = (privacyMode && usesHandCoverPrivacy) ? 1.0 : 0.0
        privacyCoverBlend += (coverGoal - privacyCoverBlend) * min(1, safeDt * 10.0)
        if abs(privacyCoverBlend - coverGoal) < 0.002 { privacyCoverBlend = coverGoal }
        if let routine = activeActingRoutine {
            actingRoutineTime += safeDt
            if actingRoutineTime >= routine.duration {
                activeActingRoutine = nil
                actingRoutineTime = 0
                actingRoutineAutonomous = false
            }
        }
        let peekGoal: Float = peekMode ? 1.0 : 0.0
        peekSlideBlend += (peekGoal - peekSlideBlend) * min(1, safeDt * 9.0)
        if abs(peekSlideBlend - peekGoal) < 0.002 { peekSlideBlend = peekGoal }
        let flagGoal: Float = (waitingFlagActive && !privacyMode && !isMousingActive) ? 1.0 : 0.0
        waitingFlagBlend += (flagGoal - waitingFlagBlend) * min(1, safeDt * 8.0)

        // 三层严格序贯状态机（离座先展腿再收托板，回座先弹托板再坐下）
        let tgt = desiredTargets()
        postureLayer = tgt.layer
        let sitRate: Float = 5.5, trayRate: Float = 5.0
        if isDragging {
            sitBlend = 0.0
            trayBlend = frozenTrayForDrag ?? trayBlend
            cameraBlend = frozenCamForDrag ?? cameraBlend
        } else if tgt.tray < trayBlend - 0.002 {
            if sitBlend > 0.002 { sitBlend = max(0, sitBlend - safeDt * sitRate) }
            else { sitBlend = 0; trayBlend = max(tgt.tray, trayBlend - safeDt * trayRate) }
        } else if tgt.tray > trayBlend + 0.002 {
            trayBlend = min(tgt.tray, trayBlend + safeDt * trayRate)
        } else {
            trayBlend = tgt.tray
            if tgt.sit > sitBlend { sitBlend = min(tgt.sit, sitBlend + safeDt * sitRate) }
            else { sitBlend = max(tgt.sit, sitBlend - safeDt * sitRate) }
        }
        let camGoal = smoothstepf(0, 1, trayBlend)
        if abs(cameraBlend - camGoal) > 0.001 && !isDragging {
            cameraBlend += (camGoal - cameraBlend) * min(1, safeDt * 6.0)
            if abs(cameraBlend - camGoal) < 0.002 { cameraBlend = camGoal }
            cameraDirty = true
        }
        armIKWeight += (tgt.ik - armIKWeight) * min(1, safeDt * 11.0)
        if abs(armIKWeight - tgt.ik) < 0.004 { armIKWeight = tgt.ik }
        overlayMaskWeight += (tgt.overlay - overlayMaskWeight) * min(1, safeDt * 10.0)
        if abs(overlayMaskWeight - tgt.overlay) < 0.004 { overlayMaskWeight = tgt.overlay }

        // 剪辑推进
        if !oneShotActive && !isThrowFlying && !isWindowLocomoting {
            let idle = idleClipName()
            if currentClipName != idle && !idle.isEmpty {
                transitionTo(clip: idle, holdAt: 0.0, crossfade: 0.20)
            } else if idleBreathTimer <= 0.01 && combo.tier == 0 {
                holdAtClipTime = 0.0
            } else {
                holdAtClipTime = nil
            }
        }
        if crossfadeT < 1.0 {
            crossfadeT = min(1.0, crossfadeT + safeDt / max(0.01, crossfadeDur))
            if crossfadeT >= 1.0 { prevClipName = nil }
        }
        if let clip = asset.clipByName[currentClipName] {
            if let ht = holdAtClipTime {
                let targetT = clampf(ht, 0, clip.duration)
                clipTime += (targetT - clipTime) * min(1, safeDt * 10.0)
                if abs(clipTime - targetT) < 0.003 { clipTime = targetT }
            } else {
                clipTime += safeDt
                if oneShotActive {
                    let endT = oneShotMaxDuration.map { min(clip.duration, $0) } ?? clip.duration
                    if clipTime >= endT { cancelOneShot() }
                } else if clip.looping {
                    clipTime = clipTime.truncatingRemainder(dividingBy: max(0.01, clip.duration))
                } else {
                    clipTime = min(clipTime, clip.duration)
                }
            }
        }

        // 桌垫 & 鼠标 & 弹簧步进
        if manifest.desk.enabled {
            deskRig.step(safeDt, frameSlot: frameSlot, comboTier: combo.tier)
            if isMousingActive && rightAssignedKeyId == nil {
                rightHandGoal = mouseWristGoalWorld(isSnapshot: false)
            } else if rightAssignedKeyId == nil {
                rightHandGoal = rightHomePos
            }
        }
        _ = leftHandSpring.step(target: leftHandGoal, dt: safeDt)
        _ = rightHandSpring.step(target: rightHandGoal, dt: safeDt)
        _ = sBelly.step(safeDt); _ = sHipSquash.step(safeDt); _ = sHeadSquash.step(safeDt)
        _ = sEarL.step(safeDt); _ = sEarR.step(safeDt); _ = sTail.step(safeDt)
        _ = ambientBounce.step(safeDt)
        _ = sTorsoLean.step(safeDt); _ = sTorsoYaw.step(safeDt); _ = sTorsoRoll.step(safeDt)
        _ = sHeadYaw.step(safeDt); _ = sHeadPitch.step(safeDt)
        _ = dragSway.step(target: .zero, dt: safeDt)

        if heldKeysByCode.isEmpty {
            sTorsoLean.target += (manifest.posture.neutralLeanDeg - sTorsoLean.target) * min(1, safeDt * 6.0)
            sTorsoYaw.target *= exp(-5.0 * safeDt)
            sTorsoRoll.target *= exp(-6.0 * safeDt)
        }
        sHeadYaw.target *= exp(-3.5 * safeDt)
        sHeadPitch.target *= exp(-3.5 * safeDt)
        if !isDragging && idleBreathTimer <= 0.01 && !isMousingActive {
            targetGaze *= exp(-4.0 * safeDt)
            if simd_length_squared(targetGaze) < 1e-5 { targetGaze = .zero }
        }
        gaze += (targetGaze - gaze) * min(1, safeDt * 12.0)
        if simd_length_squared(gaze - targetGaze) < 1e-5 { gaze = targetGaze }

        if let sfps = manifest.posture.steppedFps, sfps > 0.5 {
            let interval = 1.0 / sfps
            steppedAccum += safeDt
            if steppedNeedsFlush || steppedAccum >= interval || isSettled() {
                steppedAccum = steppedAccum.truncatingRemainder(dividingBy: interval)
                steppedNeedsFlush = false
                evaluateAndUploadPose(frameSlot: frameSlot)
                poseGeneration &+= 1
            } else {
                // 保持 12 fps 等阶梯姿态定格，同时将缓存蒙皮矩阵写入当前环形槽防止旧槽闪回
                let dst = skinMatrixBuffer.contents().advanced(by: skinMatrixByteOffset(for: frameSlot))
                skinMatrices.withUnsafeBytes { raw in
                    if let src = raw.baseAddress { memcpy(dst, src, raw.count) }
                }
            }
        } else {
            evaluateAndUploadPose(frameSlot: frameSlot)
            poseGeneration &+= 1
        }
    }

    // ---------------- 稀疏剪辑采样 ----------------
    private func sampleClip(_ clip: KeyPetClip, at t: Float, rots: inout [simd_quatf], trans: inout [SIMD3<Float>], scales: inout [SIMD3<Float>], morphs: inout [Float]) {
        for j in 0..<asset.joints.count {
            rots[j] = asset.joints[j].restRotation
            trans[j] = asset.joints[j].restTranslation
            scales[j] = asset.joints[j].restScale
        }
        for i in 0..<morphs.count { morphs[i] = 0 }
        guard clip.frameCount >= 1 else { return }
        let isStepped = (manifest.posture.steppedFps ?? 0) > 0.5
        let effT: Float = isStepped
            ? (floor(t * manifest.posture.steppedFps!) / manifest.posture.steppedFps!)
            : t
        let u = clampf(effT / max(clip.duration, 1e-4), 0, 1) * Float(max(0, clip.frameCount - 1))
        let f0 = min(clip.frameCount - 1, Int(floor(u)))
        let f1 = min(clip.frameCount - 1, f0 + 1)
        let a: Float = isStepped ? 0.0 : (u - Float(f0))
        for (ri, ji) in clip.rotJoints.enumerated() {
            rots[ji] = (f0 == f1) ? clip.rotFrames[f0][ri] : simd_slerp(clip.rotFrames[f0][ri], clip.rotFrames[f1][ri], a)
        }
        for (ti, ji) in clip.transJoints.enumerated() {
            trans[ji] = simd_mix(clip.transFrames[f0][ti], clip.transFrames[f1][ti], SIMD3<Float>(repeating: a))
        }
        for (si, ji) in clip.scaleJoints.enumerated() {
            scales[ji] = simd_mix(clip.scaleFrames[f0][si], clip.scaleFrames[f1][si], SIMD3<Float>(repeating: a))
        }
        if clip.morphTrackCount > 0 {
            let cnt = min(morphs.count, clip.morphTrackCount)
            for mi in 0..<cnt {
                morphs[mi] = clip.morphFrames[f0][mi] * (1 - a) + clip.morphFrames[f1][mi] * a
            }
        }
    }

    // ---------------- 2-Bone 弯肘解析 IK ----------------
    private func solveTwoBoneArmIK(upperIdx: Int, lowerIdx: Int, handIdx: Int, l1: Float, l2: Float, targetWorld: SIMD3<Float>, sideSign: Float, weight: Float, rootModelInv: simd_float4x4, poleOverride: SIMD3<Float>? = nil) {
        if weight < 0.005 { return }
        recomputeWorldJoints()
        // 通用近腹防穿模净空：当 3D DeskTyper 敲击近排居中键（G/H/V/B/N/M/SPACE）时，
        // 限制手腕中心回退深度并平滑增强外上前向肘极向量，防止前臂切入躯干/肚皮
        var safeTargetW = targetWorld
        if !isPlanarCutout && manifest.desk.enabled && trayBlend > 0.5 {
            let m = deskRig.metrics
            let nearZEdge = m.nearZ + 0.19
            let tz = clampf((nearZEdge - safeTargetW.z) / 0.21, 0, 1)
            let tx = clampf((0.30 - abs(safeTargetW.x)) / 0.24, 0, 1)
            let bellyProx = (tz * tz * (3 - 2 * tz)) * (tx * tx * (3 - 2 * tx))
            let minWristZ = m.nearZ + 0.032
            if bellyProx > 0.01 && safeTargetW.z < minWristZ {
                safeTargetW.z = mixf(safeTargetW.z, minWristZ, bellyProx)
            }
            if bellyProx > 0.01 {
                safeTargetW.y += bellyProx * 0.042
            }
        }
        let tModel4 = rootModelInv * SIMD4<Float>(safeTargetW.x, safeTargetW.y, safeTargetW.z, 1)
        let target = SIMD3<Float>(tModel4.x, tModel4.y, tModel4.z)

        let pParent = asset.joints[upperIdx].parentIndex
        let parentW = pParent >= 0 ? jointWorldMatrices[pParent] : mat4Identity()
        let pSh = SIMD3<Float>(jointWorldMatrices[upperIdx].columns.3.x, jointWorldMatrices[upperIdx].columns.3.y, jointWorldMatrices[upperIdx].columns.3.z)
        let pEl = SIMD3<Float>(jointWorldMatrices[lowerIdx].columns.3.x, jointWorldMatrices[lowerIdx].columns.3.y, jointWorldMatrices[lowerIdx].columns.3.z)

        let toT = target - pSh
        let rawDist = simd_length(toT)
        let maxR = (l1 + l2) * 0.985
        let minR = abs(l1 - l2) + 0.02
        let dist = clampf(rawDist, minR, maxR)
        let dir = rawDist > 1e-5 ? (toT / rawDist) : SIMD3<Float>(0, -1, 0)

        // 当 manifest 显式提供 elbowPoleY 时，解耦“前向防插 2.5D 背板 (elbowPoleBackZ >= 0)”与“自然垂肘 (elbowPoleY < 0)”，
        // 避免扁平浮雕角色误走圆肚体型专用的 roundBellyPole (poleY >= +0.52) 导致耸肩抬肘。
        let roundBellyPole = manifest.posture.elbowPoleBackZ >= 0
        let mDesk = deskRig.metrics
        let tz = clampf((mDesk.nearZ + 0.19 - safeTargetW.z) / 0.21, 0, 1)
        let tx = clampf((0.32 - abs(safeTargetW.x)) / 0.24, 0, 1)
        let nearBelly = (tz * tz * (3 - 2 * tz)) * (tx * tx * (3 - 2 * tx))
        let hasExplicitY = manifest.posture.elbowPoleY != nil
        let poleY: Float
        if let explicitY = manifest.posture.elbowPoleY {
            let nearLift = manifest.posture.elbowPoleNearLiftY ?? 0.16
            poleY = explicitY + nearBelly * nearLift
        } else {
            poleY = roundBellyPole ? (0.52 + nearBelly * 0.48) : (-0.08 + nearBelly * 0.68)
        }
        let poleZ: Float = roundBellyPole
            ? (manifest.posture.elbowPoleBackZ + nearBelly * (hasExplicitY ? 0.18 : 0.45))
            : (manifest.posture.elbowPoleBackZ + nearBelly * 1.15)
        let poleXBase: Float = hasExplicitY ? max(manifest.posture.elbowPoleOutX, 0.35) : max(manifest.posture.elbowPoleOutX, 0.85)
        let poleXNear: Float = hasExplicitY ? 0.24 : 0.65
        let poleHint = poleOverride ?? SIMD3<Float>(
            sideSign * (poleXBase + nearBelly * poleXNear),
            poleY,
            poleZ
        )
        var bendDir = poleHint - dir * simd_dot(poleHint, dir)
        if simd_length_squared(bendDir) < 1e-6 { bendDir = SIMD3<Float>(sideSign, 0, -0.5) }
        bendDir = simd_normalize(bendDir)

        let cosA = clampf((l1*l1 + dist*dist - l2*l2) / max(2*l1*dist, 1e-5), -1, 1)
        let sinA = sqrt(max(0, 1 - cosA*cosA))
        let desiredEl = pSh + dir * (l1 * cosA) + bendDir * (l1 * sinA)
        let desiredHa = pSh + dir * dist

        let curU = simd_normalize(pEl - pSh)
        let newU = simd_normalize(desiredEl - pSh)
        let dqU = simd_quatf(from: curU, to: newU)
        let parentRotInv = simd_quatf(parentW).inverse
        let curUpperW = simd_quatf(jointWorldMatrices[upperIdx])
        let targetUpperLocal = parentRotInv * (dqU * curUpperW)
        evalLocalRots[upperIdx] = simd_slerp(evalLocalRots[upperIdx], targetUpperLocal, weight)

        recomputeWorldJoints()
        let pEl2 = SIMD3<Float>(jointWorldMatrices[lowerIdx].columns.3.x, jointWorldMatrices[lowerIdx].columns.3.y, jointWorldMatrices[lowerIdx].columns.3.z)
        let pHa2 = SIMD3<Float>(jointWorldMatrices[handIdx].columns.3.x, jointWorldMatrices[handIdx].columns.3.y, jointWorldMatrices[handIdx].columns.3.z)
        let curF = simd_normalize(pHa2 - pEl2)
        let newF = simd_normalize(desiredHa - pEl2)
        let dqF = simd_quatf(from: curF, to: newF)
        let upRotInv = simd_quatf(jointWorldMatrices[upperIdx]).inverse
        let curLowerW = simd_quatf(jointWorldMatrices[lowerIdx])
        let targetLowerLocal = upRotInv * (dqF * curLowerW)
        evalLocalRots[lowerIdx] = simd_slerp(evalLocalRots[lowerIdx], targetLowerLocal, weight)

        // 若目标超出自然臂长 > 2%，施加保守软胶弹性伸长（<= 1.22x）避免远端键够不到
        if rawDist > maxR && weight > 0.2 {
            let st = min(1.22, rawDist / maxR)
            let blendSt = 1.0 + (st - 1.0) * weight
            evalLocalTrans[lowerIdx] = asset.joints[lowerIdx].restTranslation * blendSt
            evalLocalTrans[handIdx] = asset.joints[handIdx].restTranslation * blendSt
        }
    }

    private func mouseWristGoalWorld(isSnapshot: Bool) -> SIMD3<Float> {
        let trayM = deskRig.trayWorldMatrix(trayBlend: trayBlend)
        if manifest.posture.alignHandToDesk == true {
            // 居中对齐鼠标穹顶与橙色滚轮：offsetX=+0.012 抵消手型左偏，使食/中指自然落在左右键上、掌心贴合穹顶且高于 mouseDomeY
            return deskRig.mousePalmWorldPos(
                trayMatrix: trayM,
                extraY: 0.006,
                offsetX: 0.012,
                offsetZ: manifest.posture.handTipOffsetZ * 0.84
            )
        }
        let extraY: Float = (!isSnapshot && isPlanarCutout) ? 0.032 : 0.008
        return deskRig.mousePalmWorldPos(trayMatrix: trayM, extraY: extraY)
    }

    private func alignHandWristToQuaternion(lowerIdx: Int, handIdx: Int, targetModelQ: simd_quatf, weight: Float, maxAngleDeg: Float = 62.0) {
        if weight < 0.005 { return }
        let lowerModelQ = simd_quatf(jointWorldMatrices[lowerIdx])
        var rel = lowerModelQ.inverse * targetModelQ
        if rel.real < 0 { rel = -rel }
        let halfAng = acos(clampf(rel.real, -1, 1))
        let maxHalf = deg2rad(maxAngleDeg) * 0.5
        if halfAng > maxHalf && halfAng > 1e-5 {
            let ax = rel.imag / sin(halfAng)
            rel = simd_quatf(ix: ax.x * sin(maxHalf), iy: ax.y * sin(maxHalf), iz: ax.z * sin(maxHalf), r: cos(maxHalf))
        }
        evalLocalRots[handIdx] = simd_slerp(evalLocalRots[handIdx], rel, clampf(weight, 0, 1))
    }

    private func alignHandWristToDesk(lowerIdx: Int, handIdx: Int, targetYawRad: Float, targetPitchRad: Float = 0.0, weight: Float, maxAngleDeg: Float = 62.0) {
        let targetModelQ = quatRotY(targetYawRad) * quatRotX(targetPitchRad)
        alignHandWristToQuaternion(lowerIdx: lowerIdx, handIdx: handIdx, targetModelQ: targetModelQ, weight: weight, maxAngleDeg: maxAngleDeg)
    }

    private func faceOffsetToWorld(_ offset: SIMD3<Float>, charModelM: simd_float4x4) -> SIMD3<Float> {
        let eyeSock = manifest.sockets?["face_eyes"]
        let eyeLocal = eyeSock?.posVec ?? SIMD3<Float>(0, 0.12, 0.088)
        let eyeScale = max(0.75, min(1.35, eyeSock?.scale ?? 1.0))
        let eyeRotZ = deg2rad(eyeSock?.rotVecDeg.z ?? 0)
        let c = cos(eyeRotZ), s = sin(eyeRotZ)
        let headW = roles.head.map { jointWorldMatrices[$0] } ?? mat4Identity()
        let ox = offset.x * eyeScale
        let oy = offset.y * eyeScale
        let rotOff = SIMD3<Float>(ox * c - oy * s, ox * s + oy * c, offset.z)
        let headWorldM = charModelM * headW
        let p4 = headWorldM * SIMD4<Float>(eyeLocal.x + rotOff.x, eyeLocal.y + rotOff.y, eyeLocal.z + rotOff.z, 1)
        return SIMD3<Float>(p4.x, p4.y, p4.z)
    }

    private func eyeCoverWristGoalsWorld(charModelM: simd_float4x4) -> (left: SIMD3<Float>, right: SIMD3<Float>) {
        recomputeWorldJoints()
        // 补偿俯视机位（~9°）在 dz=+0.076 处的视差下移，并沿眼轴 rotZ 对齐双腕
        let pL = faceOffsetToWorld(SIMD3<Float>( 0.068, -0.028, 0.076), charModelM: charModelM)
        let pR = faceOffsetToWorld(SIMD3<Float>(-0.068, -0.028, 0.076), charModelM: charModelM)
        return (pL, pR)
    }

    private func mapHandPoseBone(_ set: HandPoseBoneSet, pose: VTuberHandPose) -> Int? {
        switch pose {
        case .rest:  return set.rest ?? set.open
        case .press: return set.press ?? set.rest
        case .mouse: return set.mouse ?? set.rest
        case .open:  return set.open ?? set.rest
        }
    }

    private func resolveExpressionMorphIndex(_ slot: VTuberExpressionSlot) -> Int? {
        let ec = manifest.eyeConfig
        let name: String?
        switch slot {
        case .blink:       name = ec.blinkMorph
        case .blush:       name = ec.mouthLaughMorph
        case .shock:       name = ec.mouthShockMorph
        case .fierce:      name = ec.fierceEyeMorph
        case .sideGlance:  name = ec.sideGlanceMorph
        case .starryLaugh: name = ec.laughEyeMorph
        }
        return name.flatMap { asset.morphIndexByName[$0] }
    }

    @discardableResult
    private func applyHandPoseSelection(_ set: HandPoseBoneSet, activeIdx: Int?) -> Int? {
        let hidden = SIMD3<Float>(repeating: 1e-4)
        let shown = SIMD3<Float>(1, 1, 1)
        let chosen = activeIdx ?? set.rest ?? set.open ?? set.press ?? set.mouse
        for idx in set.allIndices {
            evalLocalScale[idx] = (idx == chosen) ? shown : hidden
        }
        return chosen
    }

    private func recomputeWorldJoints() {
        for j in 0..<asset.joints.count {
            let local = mat4FromTRS(evalLocalTrans[j], evalLocalRots[j], evalLocalScale[j])
            let p = asset.joints[j].parentIndex
            jointWorldMatrices[j] = (p >= 0) ? (jointWorldMatrices[p] * local) : local
        }
    }

    func characterModelMatrix() -> simd_float4x4 {
        let sc = max(0.25, manifest.posture.scale)
        let peekShiftX: Float = peekSlideBlend * (peekSideRight ? 0.56 : -0.56)
        let peekRoll: Float = peekSlideBlend * (peekSideRight ? 0.22 : -0.22)
        let yaw = privacyTurnAngle + (isWindowLocomoting ? windowMoveYawHint : 0)
        return mat4Translation(peekShiftX + dragSway.pos.x * 0.08, dragSway.pos.y * 0.06, 0)
            * mat4RotationY(yaw)
            * mat4RotationZ(peekRoll - dragSway.pos.x * 0.16)
            * mat4Scale(sc, sc, sc)
    }

    private func evaluateAndUploadPose(frameSlot: Int) {
        let jCount = asset.joints.count
        var morphs = [Float](repeating: 0, count: asset.morphNames.count)
        if let clip = asset.clipByName[currentClipName] {
            sampleClip(clip, at: clipTime, rots: &evalLocalRots, trans: &evalLocalTrans, scales: &evalLocalScale, morphs: &morphs)
            if crossfadeT < 0.999, let pn = prevClipName, let pClip = asset.clipByName[pn] {
                var pR = [simd_quatf](repeating: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), count: jCount)
                var pT = [SIMD3<Float>](repeating: .zero, count: jCount)
                var pS = [SIMD3<Float>](repeating: SIMD3(1,1,1), count: jCount)
                var pM = [Float](repeating: 0, count: morphs.count)
                sampleClip(pClip, at: prevClipTime, rots: &pR, trans: &pT, scales: &pS, morphs: &pM)
                let a = smoothstepf(0, 1, crossfadeT)
                for j in 0..<jCount {
                    evalLocalRots[j] = simd_slerp(pR[j], evalLocalRots[j], a)
                    evalLocalTrans[j] = simd_mix(pT[j], evalLocalTrans[j], SIMD3<Float>(repeating: a))
                    evalLocalScale[j] = simd_mix(pS[j], evalLocalScale[j], SIMD3<Float>(repeating: a))
                }
                for i in 0..<morphs.count { morphs[i] = pM[i]*(1-a) + morphs[i]*a }
            }
        } else {
            for j in 0..<jCount {
                evalLocalRots[j] = asset.joints[j].restRotation
                evalLocalTrans[j] = asset.joints[j].restTranslation
                evalLocalScale[j] = asset.joints[j].restScale
            }
        }

        let posP = manifest.posture
        // B1 原地起立欢呼跳高度压缩（确保头顶和手不裁出窗框）
        if oneShotStanding && currentClipName.lowercased() == "jump", let hi = roles.hips {
            let dy = evalLocalTrans[hi].y - posP.standHipY
            evalLocalTrans[hi].y = (posP.standHipY - 0.04) + dy * posP.b1JumpYScale
            if posP.foldCheerArms, let uL = roles.upperArmL, let uR = roles.upperArmR, let lL = roles.lowerArmL, let lR = roles.lowerArmR {
                evalLocalRots[uL] = simd_slerp(evalLocalRots[uL], quatRotY(deg2rad(-48)) * quatRotZ(deg2rad(28)), 0.78)
                evalLocalRots[uR] = simd_slerp(evalLocalRots[uR], quatRotY(deg2rad( 48)) * quatRotZ(deg2rad(-28)), 0.78)
                evalLocalRots[lL] = simd_slerp(evalLocalRots[lL], quatRotZ(deg2rad( 96)), 0.86)
                evalLocalRots[lR] = simd_slerp(evalLocalRots[lR], quatRotZ(deg2rad(-96)), 0.86)
            }
        }

        // DeskTyper 坐姿基底与上半身遮罩
        let sb = smoothstepf(0, 1, sitBlend)
        if manifest.driver == .deskTyper && sb > 0.001, let hi = roles.hips {
            let hopY: Float = (!isDragging && sb > 0.005 && sb < 0.995) ? sin(sb * .pi) * 0.075 : 0
            let pt = smoothstepf(0, 1, abs(privacyTurnAngle) / .pi)
            let flexR = deg2rad(posP.sitThighFlexDeg)
            let spreadR = deg2rad(posP.sitThighSpreadDeg * (1 - pt) + posP.privacyThighSpreadDeg * pt)
            let kneeR = deg2rad(posP.sitKneeFlexDeg * (1 - pt) + posP.privacyKneeFlexDeg * pt)
            let ankleR = deg2rad(posP.sitAnkleDeg * (1 - pt) + posP.privacyAnkleDeg * pt)

            let beat: Float = (!privacyMode && combo.tier >= 1 && !oneShotSeatedOverlay)
                ? sin(shaderTime * (combo.tier >= 3 ? 22 : (combo.tier == 2 ? 17 : 12))) : 0
            let th = deg2rad(clampf(sTorsoLean.value + (combo.tier >= 2 ? beat * 1.8 : 0), posP.minLeanDeg * 0.4, posP.maxLeanDeg + 3))
            let yaw = deg2rad(sTorsoYaw.value)
            let roll = deg2rad(sTorsoRoll.value)

            let qHipsBase: simd_quatf
            let qSpineBase: simd_quatf
            let qChestBase: simd_quatf
            let qNeckBase: simd_quatf
            let qHeadBase: simd_quatf
            if isPlanarCutout {
                // 2.5D 剪纸平面锁：严禁 Hips/Spine/Chest/Head 之间发生离面 rotX/rotY 相对倾斜，
                // 改用纯 2D 平面内 rotZ 摇摆，从数学上杜绝红大衣斜切穿脸与裤子穿大衣
                qHipsBase = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
                qSpineBase = quatRotZ(roll * 0.45 - yaw * 0.22)
                qChestBase = quatRotZ(roll * 0.35 - yaw * 0.14)
                qNeckBase = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
                qHeadBase = quatRotZ(yaw * 0.16 + beat * (combo.tier >= 3 ? 0.032 : 0.018))
            } else {
                qHipsBase = quatRotX(th * posP.hipLeanShare)
                qSpineBase = quatRotX(th * (1 - posP.hipLeanShare) * 0.55) * quatRotY(yaw * 0.5) * quatRotZ(roll * 0.5)
                qChestBase = quatRotX(th * (1 - posP.hipLeanShare) * 0.45) * quatRotY(yaw * 0.5) * quatRotZ(roll * 0.5)
                qNeckBase = quatRotX(-th * posP.headLeanComp * 0.5)
                let comboNodRad: Float = combo.tier >= 1 ? (beat * (combo.tier >= 3 ? 0.08 : 0.045)) : 0.0
                qHeadBase = quatRotX(-th * posP.headLeanComp * 0.5 + comboNodRad) * quatRotY(-yaw * 0.6)
            }

            let ovW = clampf(overlayMaskWeight, 0, 1) * (oneShotIsPauseGlance ? 0.35 : 1.0)
            let qHipsSit = ovW > 0.001 ? simd_slerp(qHipsBase, evalLocalRots[hi], ovW) : qHipsBase
            evalLocalRots[hi] = simd_slerp(evalLocalRots[hi], qHipsSit, sb)
            if let si = roles.spine { evalLocalRots[si] = simd_slerp(evalLocalRots[si], ovW > 0.001 ? simd_slerp(qSpineBase, evalLocalRots[si] * qSpineBase, ovW) : qSpineBase, sb) }
            if let ci = roles.chest { evalLocalRots[ci] = simd_slerp(evalLocalRots[ci], ovW > 0.001 ? simd_slerp(qChestBase, evalLocalRots[ci] * qChestBase, ovW) : qChestBase, sb) }
            if let ni = roles.neck  { evalLocalRots[ni] = simd_slerp(evalLocalRots[ni], ovW > 0.001 ? simd_slerp(qNeckBase, evalLocalRots[ni] * qNeckBase, ovW) : qNeckBase, sb) }
            if let hdi = roles.head { evalLocalRots[hdi] = simd_slerp(evalLocalRots[hdi], ovW > 0.001 ? simd_slerp(qHeadBase, evalLocalRots[hdi] * qHeadBase, ovW) : qHeadBase, sb) }

            let qThighL = qHipsSit.inverse * (quatRotY(spreadR) * quatRotX(-flexR))
            let qThighR = qHipsSit.inverse * (quatRotY(-spreadR) * quatRotX(-flexR))
            if let j = roles.thighL { evalLocalRots[j] = simd_slerp(evalLocalRots[j], qThighL, sb) }
            if let j = roles.thighR { evalLocalRots[j] = simd_slerp(evalLocalRots[j], qThighR, sb) }
            if let j = roles.kneeL  { evalLocalRots[j] = simd_slerp(evalLocalRots[j], quatRotX(kneeR), sb) }
            if let j = roles.kneeR  { evalLocalRots[j] = simd_slerp(evalLocalRots[j], quatRotX(kneeR), sb) }
            if let j = roles.ankleL { evalLocalRots[j] = simd_slerp(evalLocalRots[j], quatRotX(ankleR), sb) }
            if let j = roles.ankleR { evalLocalRots[j] = simd_slerp(evalLocalRots[j], quatRotX(ankleR), sb) }

            let sitPos = SIMD3<Float>(0, posP.sitHipY + hopY, evalLocalTrans[hi].z)
            evalLocalTrans[hi] = simd_mix(evalLocalTrans[hi] + SIMD3(0, hopY, 0), sitPos, SIMD3<Float>(repeating: sb))

            if privacyMode && !usesHandCoverPrivacy {
                if let uL = roles.upperArmL, let uR = roles.upperArmR {
                    evalLocalRots[uL] = simd_slerp(evalLocalRots[uL], quatRotZ(-0.22) * quatRotX(-0.18), sb)
                    evalLocalRots[uR] = simd_slerp(evalLocalRots[uR], quatRotZ( 0.22) * quatRotX(-0.18), sb)
                }
            }
        } else if manifest.driver == .ambient, let hi = roles.hips {
            // Ambient 驱动器：零 IK，使用高弹性压缩拉伸 + 节奏倾斜 + 跃动回应键鼠
            let b = clampf(ambientBounce.value * 0.055, -0.04, 0.14)
            evalLocalTrans[hi].y += max(0, b)
            let sq = clampf(ambientBounce.value * 0.14 + sBelly.value * 0.06, -0.18, 0.22)
            evalLocalScale[hi] *= SIMD3<Float>(1.0 - sq * 0.55, 1.0 + sq, 1.0 - sq * 0.55)
            evalLocalRots[hi] = quatRotX(deg2rad(sTorsoLean.value * 0.6)) * quatRotZ(deg2rad(sTorsoRoll.value * 0.7)) * evalLocalRots[hi]
        }

        // 通用软胶弹性骨（2.5D 剪纸模式锁定 Z 轴缩放为 1.0，防止纸层鼓胀穿透相邻层）
        let bv = clampf(sBelly.value * 0.08, -0.14, 0.18)
        let zScaleFactor: Float = isPlanarCutout ? 0.0 : 1.0
        if let bi = roles.bellyJiggle {
            evalLocalScale[bi] *= SIMD3<Float>(1 + bv * 0.5, 1 - bv * 0.35, 1 + bv * 0.9 * zScaleFactor)
        } else if let si = roles.spine ?? roles.hips {
            evalLocalScale[si] *= SIMD3<Float>(1 + bv * 0.22, 1 - bv * 0.16, 1 + bv * 0.3 * zScaleFactor)
        }
        if let hsi = roles.hipSquash {
            let hv = clampf(sHipSquash.value * 0.06, -0.14, 0.14)
            evalLocalScale[hsi] *= SIMD3<Float>(1 - hv * 0.5, 1 + hv, 1 - hv * 0.5 * zScaleFactor)
        }
        if let hds = roles.headSquash {
            let qv = clampf(sHeadSquash.value * 0.05, -0.12, 0.14)
            evalLocalScale[hds] *= SIMD3<Float>(1 - qv * 0.4, 1 + qv, 1 - qv * 0.4 * zScaleFactor)
        }

        // 耳朵与尾巴二级弹簧骨（例如 Kibi 双耳与三节狐尾、Pebble 头顶小芽）
        if let eL = roles.earL {
            evalLocalRots[eL] = quatRotZ(clampf(sEarL.value * 0.08, -0.42, 0.42)) * evalLocalRots[eL]
        }
        if let eR = roles.earR {
            evalLocalRots[eR] = quatRotZ(clampf(sEarR.value * 0.08, -0.42, 0.42)) * evalLocalRots[eR]
        }
        if !roles.tail.isEmpty {
            let idleWag: Float = (idleBreathTimer > 0.01 || combo.tier > 0) ? sin(shaderTime * (combo.tier >= 2 ? 12.0 : 4.5)) * (0.12 + Float(combo.tier) * 0.08) : 0
            for (ti, tj) in roles.tail.enumerated() {
                let gain = 1.0 + Float(ti) * 0.28
                let wAng = clampf(sTail.value * 0.07 * gain + idleWag * gain, -0.58, 0.58)
                evalLocalRots[tj] = quatRotY(wAng) * evalLocalRots[tj]
            }
        }

        // 头部注视与自然小巧思微歪头（2.5D 剪纸模式严格限制在 XY 平面内歪头与微点头，杜绝离面穿插）
        if let hdi = roles.head {
            if !privacyMode {
                if isPlanarCutout {
                    let tilt = clampf(-sHeadYaw.value * 0.24, -0.11, 0.11) + ambientHeadTiltZ + (oneShotIsPauseGlance ? 0.14 : 0)
                    evalLocalRots[hdi] = quatRotZ(tilt) * evalLocalRots[hdi]
                    evalLocalTrans[hdi].y -= clampf(sHeadPitch.value * 0.032, -0.012, 0.012)
                } else {
                    let qTrack = quatRotY(sHeadYaw.value) * quatRotX(sHeadPitch.value) * quatRotZ(ambientHeadTiltZ + (oneShotIsPauseGlance ? 0.14 : 0))
                    evalLocalRots[hdi] = qTrack * evalLocalRots[hdi]
                }
            } else if usesHandCoverPrivacy && privacyCoverBlend > 0.005 {
                let cbHead = smoothstepf(0, 1, privacyCoverBlend)
                evalLocalRots[hdi] = quatRotZ(0.032 * cbHead) * evalLocalRots[hdi]
            }
        }

        // 独立几何黑瞳骨骼（Eye_L / Eye_R）：3D 角色做球面旋转，2.5D 剪纸角色做平面 XY 滑动防穿纸
        if manifest.eyeConfig.mode == .bone && !privacyMode && !oneShotActive {
            if manifest.posture.cutoutPupilSlide == true {
                let dx = clampf(gaze.x, -1, 1) * manifest.eyeConfig.maxYawDeg * 0.0014
                let dy = clampf(gaze.y, -1, 1) * manifest.eyeConfig.maxPitchDeg * 0.0012
                if let el = roles.eyeL { evalLocalTrans[el] += SIMD3<Float>(dx, dy, 0) }
                if let er = roles.eyeR { evalLocalTrans[er] += SIMD3<Float>(dx, dy, 0) }
            } else {
                let eYaw = clampf(gaze.x, -1, 1) * deg2rad(manifest.eyeConfig.maxYawDeg)
                let ePitch = clampf(-gaze.y, -1, 1) * deg2rad(manifest.eyeConfig.maxPitchDeg)
                let qEye = quatRotY(eYaw) * quatRotX(ePitch)
                if let el = roles.eyeL { evalLocalRots[el] = qEye * evalLocalRots[el] }
                if let er = roles.eyeR { evalLocalRots[er] = qEye * evalLocalRots[er] }
            }
        }

        // 通用 2.5D VTuber 演艺动作库叠加（纯 XY 平面躯干/头/耳，杜绝纸片离面穿模）
        let actFrame: VTuberPoseFrame? = (!privacyMode && usesHandCoverPrivacy)
            ? activeActingRoutine.map { VTuberActingLibrary.evaluate(routine: $0, time: actingRoutineTime) }
            : nil
        if let af = actFrame, af.weight > 0.005 {
            let aw = af.weight
            if let hi = roles.hips  { evalLocalTrans[hi].y += af.hipsOffsetY * aw }
            if let si = roles.spine { evalLocalRots[si] = quatRotZ(af.spineRotZ * aw) * evalLocalRots[si] }
            if let ci = roles.chest { evalLocalRots[ci] = quatRotZ(af.chestRotZ * aw) * evalLocalRots[ci] }
            if let hdi = roles.head { evalLocalRots[hdi] = quatRotZ(af.headRotZ * aw) * evalLocalRots[hdi] }
            if let eL = roles.earL  { evalLocalRots[eL] = quatRotZ(af.earLRotZ * aw) * evalLocalRots[eL] }
            if let eR = roles.earR  { evalLocalRots[eR] = quatRotZ(af.earRRotZ * aw) * evalLocalRots[eR] }
        }

        // 双骨弯肘 IK 敲键/握鼠、2.5D 隐私双手遮眼 与 通用 VTuber 演艺动作
        let coverW: Float = usesHandCoverPrivacy ? smoothstepf(0, 1, privacyCoverBlend) : 0.0
        let actW: Float = (coverW <= 0.005) ? (actFrame?.weight ?? 0.0) : 0.0
        let effIK: Float = max(armIKWeight, max(coverW, actW))
        if hasArmIK && effIK > 0.005,
           let uL = roles.upperArmL, let lL = roles.lowerArmL, let hL = roles.handL,
           let uR = roles.upperArmR, let lR = roles.lowerArmR, let hR = roles.handR {
            let charModelM = characterModelMatrix()
            let rootInv = charModelM.inverse
            let lv3BeatL: Float = (combo.tier >= 3 && leftAssignedKeyId == nil && !privacyMode && actW <= 0.005) ? (max(0, sin(shaderTime * 22.0)) * 0.045) : 0.0
            let lv3BeatR: Float = (combo.tier >= 3 && rightAssignedKeyId == nil && !isMousingActive && !privacyMode && actW <= 0.005) ? (max(0, -sin(shaderTime * 22.0)) * 0.045) : 0.0
            let lLift = SIMD3<Float>(0, sin(clampf(leftStrikeTimer / 0.11, 0, 1) * .pi) * 0.046 + lv3BeatL, 0)
            let rLift = SIMD3<Float>(0, sin(clampf(rightStrikeTimer / 0.11, 0, 1) * .pi) * 0.046 + lv3BeatR, 0)
            var tgtL = leftHandSpring.pos + lLift
            var tgtR = rightHandSpring.pos + rLift
            var poleL: SIMD3<Float>? = nil
            var poleR: SIMD3<Float>? = nil
            let coverMix: Float = coverW > 0.005 ? clampf(coverW / max(effIK, 1e-4), 0, 1) : 0.0
            let actMix: Float = (coverMix <= 0.005 && actW > 0.005) ? clampf(actW / max(effIK, 1e-4), 0, 1) : 0.0
            let baseOutX = max(manifest.posture.elbowPoleOutX, 0.55)
            let baseY = manifest.posture.elbowPoleY ?? -0.65
            let baseZ = manifest.posture.elbowPoleBackZ
            if coverMix > 0.005 {
                let eyesW = eyeCoverWristGoalsWorld(charModelM: charModelM)
                let arcZ = SIMD3<Float>(0, 0, 0.045 * sin(coverMix * .pi))
                tgtL = simd_mix(tgtL, eyesW.left, SIMD3<Float>(repeating: coverMix)) + arcZ
                tgtR = simd_mix(tgtR, eyesW.right, SIMD3<Float>(repeating: coverMix)) + arcZ
                poleL = simd_mix(SIMD3<Float>(+baseOutX, baseY, baseZ), SIMD3<Float>(+0.82, -0.84, 0.34), SIMD3<Float>(repeating: coverMix))
                poleR = simd_mix(SIMD3<Float>(-baseOutX, baseY, baseZ), SIMD3<Float>(-0.82, -0.84, 0.34), SIMD3<Float>(repeating: coverMix))
            } else if actMix > 0.005, let af = actFrame {
                recomputeWorldJoints()
                let resolveArm: (VTuberArmPose, SIMD3<Float>, Float) -> (SIMD3<Float>, SIMD3<Float>?) = { arm, home, sgn in
                    let dest: SIMD3<Float>
                    let arc: SIMD3<Float>
                    switch arm.target {
                    case .desk(let off):
                        dest = home + off
                        arc = .zero
                    case .face(let off):
                        dest = self.faceOffsetToWorld(off, charModelM: charModelM)
                        arc = SIMD3<Float>(0, 0, 0.040 * sin(actMix * .pi))
                    }
                    let blended = simd_mix(home, dest, SIMD3<Float>(repeating: actMix)) + arc
                    let pHint: SIMD3<Float>? = arm.poleHint.map {
                        simd_mix(SIMD3<Float>(sgn * baseOutX, baseY, baseZ), $0, SIMD3<Float>(repeating: actMix))
                    }
                    return (blended, pHint)
                }
                let rL = resolveArm(af.leftArm, leftHomePos, +1)
                let rR = resolveArm(af.rightArm, rightHomePos, -1)
                tgtL = rL.0; poleL = rL.1
                tgtR = rR.0; poleR = rR.1
            }
            solveTwoBoneArmIK(upperIdx: uL, lowerIdx: lL, handIdx: hL, l1: armL1, l2: armL2, targetWorld: tgtL, sideSign: +1, weight: effIK, rootModelInv: rootInv, poleOverride: poleL)
            solveTwoBoneArmIK(upperIdx: uR, lowerIdx: lR, handIdx: hR, l1: armR1, l2: armR2, targetWorld: tgtR, sideSign: -1, weight: effIK, rootModelInv: rootInv, poleOverride: poleR)
            if manifest.posture.alignHandToDesk == true {
                recomputeWorldJoints()
                let mousingR = isMousingActive && rightAssignedKeyId == nil && !privacyMode && actMix <= 0.005
                let qDeskL = quatRotY(0.06) * quatRotX(leftWristPitch)
                let qDeskR = quatRotY(mousingR ? -0.18 : -0.06) * quatRotX(rightWristPitch)
                if coverMix > 0.005 {
                    // 2.5D 双手遮眼：零轴向翻转直接上抬（Rx -106°），把腕部相对扭角控制在 <45° 以彻底杜绝袖口糖果纸塌缩与穿入掌底；
                    // 指尖微向内倾并略朝 +Z 前倾，避免指尖倒插脸板/刘海
                    let eyeRotZ = deg2rad(manifest.sockets?["face_eyes"]?.rotVecDeg.z ?? 0)
                    var qCovL = quatRotZ( 0.16 + eyeRotZ) * quatRotX(deg2rad(-106))
                    var qCovR = quatRotZ(-0.16 + eyeRotZ) * quatRotX(deg2rad(-106))
                    if simd_dot(qDeskL.vector, qCovL.vector) < 0 { qCovL = -qCovL }
                    if simd_dot(qDeskR.vector, qCovR.vector) < 0 { qCovR = -qCovR }
                    let qL = simd_slerp(qDeskL, qCovL, coverMix)
                    let qR = simd_slerp(qDeskR, qCovR, coverMix)
                    alignHandWristToQuaternion(lowerIdx: lL, handIdx: hL, targetModelQ: qL, weight: effIK * mixf(0.58, 0.92, coverMix), maxAngleDeg: mixf(62.0, 72.0, coverMix))
                    alignHandWristToQuaternion(lowerIdx: lR, handIdx: hR, targetModelQ: qR, weight: effIK * mixf(mousingR ? 0.72 : 0.58, 0.92, coverMix), maxAngleDeg: mixf(mousingR ? 44.0 : 62.0, 72.0, coverMix))
                } else if actMix > 0.005, let af = actFrame {
                    let eyeRotZ = deg2rad(manifest.sockets?["face_eyes"]?.rotVecDeg.z ?? 0)
                    let applyActWrist: (Int, Int, VTuberArmPose, simd_quatf) -> Void = { lIdx, hIdx, arm, qDesk in
                        var qGoal = arm.raisedWrist
                            ? (quatRotZ(arm.wristCantRad + eyeRotZ) * quatRotX(deg2rad(arm.wristPitchDeg)))
                            : (quatRotY(arm.wristCantRad) * quatRotX(deg2rad(arm.wristPitchDeg)))
                        if simd_dot(qDesk.vector, qGoal.vector) < 0 { qGoal = -qGoal }
                        let qBlend = simd_slerp(qDesk, qGoal, actMix)
                        let wMax: Float = arm.raisedWrist ? mixf(62.0, 72.0, actMix) : 62.0
                        let wAmt: Float = arm.raisedWrist ? effIK * mixf(0.58, 0.92, actMix) : effIK * 0.64
                        self.alignHandWristToQuaternion(lowerIdx: lIdx, handIdx: hIdx, targetModelQ: qBlend, weight: wAmt, maxAngleDeg: wMax)
                    }
                    applyActWrist(lL, hL, af.leftArm, qDeskL)
                    applyActWrist(lR, hR, af.rightArm, qDeskR)
                } else {
                    // 静息态左右手顺键列微摆正；握鼠态沿外伸前臂保留约 10° 自然偏角并限制最大扭角（<=44°），避免腕口反拧脱节
                    alignHandWristToDesk(lowerIdx: lL, handIdx: hL, targetYawRad: 0.06, targetPitchRad: leftWristPitch, weight: armIKWeight * 0.58)
                    alignHandWristToDesk(
                        lowerIdx: lR,
                        handIdx: hR,
                        targetYawRad: mousingR ? -0.18 : -0.06,
                        targetPitchRad: rightWristPitch,
                        weight: armIKWeight * (mousingR ? 0.72 : 0.58),
                        maxAngleDeg: mousingR ? 44.0 : 62.0
                    )
                }
                recomputeWorldJoints()
            }
        }

        // 2.5D 多姿态原画手型互斥切换（静息 / 敲键下按 / 握鼠 / 站姿欢呼；隐私遮眼选 Rest；演艺剧目按剧本切换）
        if handPosesL.hasAny {
            let activeL: Int?
            if usesHandCoverPrivacy && privacyCoverBlend > 0.35 {
                activeL = handPosesL.rest ?? handPosesL.open
            } else if let af = actFrame, af.weight > 0.25 {
                activeL = mapHandPoseBone(handPosesL, pose: af.leftArm.handPose)
            } else if armIKWeight < 0.35 || privacyMode {
                activeL = handPosesL.open ?? handPosesL.rest
            } else if leftAssignedKeyId != nil || leftStrikeTimer > 0.015 {
                activeL = handPosesL.press ?? handPosesL.rest
            } else {
                activeL = handPosesL.rest ?? handPosesL.open
            }
            activeHandPoseJointL = applyHandPoseSelection(handPosesL, activeIdx: activeL)
        }
        if handPosesR.hasAny {
            let activeR: Int?
            if usesHandCoverPrivacy && privacyCoverBlend > 0.35 {
                activeR = handPosesR.rest ?? handPosesR.open
            } else if let af = actFrame, af.weight > 0.25 {
                activeR = mapHandPoseBone(handPosesR, pose: af.rightArm.handPose)
            } else if armIKWeight < 0.35 || privacyMode {
                activeR = handPosesR.open ?? handPosesR.rest
            } else if isMousingActive && rightAssignedKeyId == nil {
                activeR = handPosesR.mouse ?? handPosesR.press ?? handPosesR.rest
            } else if rightAssignedKeyId != nil || rightStrikeTimer > 0.015 {
                activeR = handPosesR.press ?? handPosesR.rest
            } else {
                activeR = handPosesR.rest ?? handPosesR.open
            }
            activeHandPoseJointR = applyHandPoseSelection(handPosesR, activeIdx: activeR)
        }

        // 表情 Morph 叠算（严格隐私闭眼静默；通用演艺剧目独占单表情避免多表情叠影）
        if privacyMode {
            for i in 0..<morphs.count { morphs[i] = 0 }
            if let bn = manifest.eyeConfig.blinkMorph, let bi = asset.morphIndexByName[bn] {
                morphs[bi] = 1.0
            }
        } else if let af = actFrame, af.weight > 0.20, !af.expressions.isEmpty {
            for i in 0..<morphs.count { morphs[i] = 0 }
            if let top = af.expressions.max(by: { $0.value < $1.value }), top.value >= 0.35,
               let mi = resolveExpressionMorphIndex(top.key) {
                morphs[mi] = 1.0
            }
        } else {
            if peekSlideBlend > 0.5, let sn = manifest.eyeConfig.sideGlanceMorph, let si = asset.morphIndexByName[sn] {
                morphs[si] = max(morphs[si], 0.92)
            }
            if oneShotIsPauseGlance, let sn = manifest.eyeConfig.sideGlanceMorph, let si = asset.morphIndexByName[sn] {
                morphs[si] = max(morphs[si], 0.35)
            }
            if currentClipName == "Hit" && oneShotSeatedOverlay, let mn = manifest.eyeConfig.mouthShockMorph, let mi = asset.morphIndexByName[mn] {
                morphs[mi] = max(morphs[mi], 0.86)
            }
            if fierceSlant > 0.35, let fn = manifest.eyeConfig.fierceEyeMorph, let fi = asset.morphIndexByName[fn] {
                morphs[fi] = max(morphs[fi], clampf((fierceSlant - 0.25) / 0.55, 0, 1))
            }
            if fierceSlant > 0.55 {
                if let ln = manifest.eyeConfig.laughEyeMorph, let li = asset.morphIndexByName[ln] { morphs[li] = 0 }
                if let bn = manifest.eyeConfig.blinkMorph, let bi = asset.morphIndexByName[bn] { morphs[bi] = 0 }
                if let mn = manifest.eyeConfig.mouthShockMorph, let mi = asset.morphIndexByName[mn] {
                    morphs[mi] = max(morphs[mi], 0.65)
                }
            }
            if blinkOverlayTimer > 0 && fierceSlant <= 0.55, let bn = manifest.eyeConfig.blinkMorph, let bi = asset.morphIndexByName[bn] {
                let p = 1.0 - clampf(blinkOverlayTimer / 0.24, 0, 1)
                morphs[bi] = max(morphs[bi], sin(p * .pi))
            }
            if pokeLaugh > 0.01 {
                if let ln = manifest.eyeConfig.laughEyeMorph, let li = asset.morphIndexByName[ln] {
                    morphs[li] = max(morphs[li], pokeLaugh)
                }
                if let mn = manifest.eyeConfig.mouthLaughMorph, let mi = asset.morphIndexByName[mn] {
                    morphs[mi] = max(morphs[mi], pokeLaugh * 0.85)
                }
            }
        }
        // 2.5D 平面剪纸/立绘模式或阶梯抽帧模式将表情 Morph 量化为 0/1 互斥硬切（支持 120 Hz 丝滑物理 + 干脆换脸零半透穿插）
        if isPlanarCutout || (manifest.posture.steppedFps ?? 0) > 0.5 {
            for i in 0..<morphs.count { morphs[i] = morphs[i] >= 0.35 ? 1.0 : 0.0 }
            if let sn = manifest.eyeConfig.mouthShockMorph, let si = asset.morphIndexByName[sn],
               let ln = manifest.eyeConfig.mouthLaughMorph, let li = asset.morphIndexByName[ln],
               morphs[si] > 0.5 {
                morphs[li] = 0.0
            }
            if let bn = manifest.eyeConfig.blinkMorph, let bi = asset.morphIndexByName[bn], morphs[bi] > 0.5 {
                if let ln = manifest.eyeConfig.laughEyeMorph, let li = asset.morphIndexByName[ln] { morphs[li] = 0 }
                if let sn = manifest.eyeConfig.sideGlanceMorph, let si = asset.morphIndexByName[sn] { morphs[si] = 0 }
                if let fn = manifest.eyeConfig.fierceEyeMorph, let fi = asset.morphIndexByName[fn] { morphs[fi] = 0 }
            } else if let fn = manifest.eyeConfig.fierceEyeMorph, let fi = asset.morphIndexByName[fn], morphs[fi] > 0.5 {
                if let ln = manifest.eyeConfig.laughEyeMorph, let li = asset.morphIndexByName[ln] { morphs[li] = 0 }
                if let sn = manifest.eyeConfig.sideGlanceMorph, let si = asset.morphIndexByName[sn] { morphs[si] = 0 }
            }
        }
        currentMorphWeights = morphs

        // 计算最终世界骨骼与 GPU 蒙皮矩阵并写入当前环形槽
        recomputeWorldJoints()
        for j in 0..<jCount {
            skinMatrices[j] = jointWorldMatrices[j] * asset.joints[j].inverseBindMatrix
        }
        let dst = skinMatrixBuffer.contents().advanced(by: skinMatrixByteOffset(for: frameSlot))
        skinMatrices.withUnsafeBytes { raw in
            if let src = raw.baseAddress { memcpy(dst, src, raw.count) }
        }
    }

    var hipsWorldX: Float {
        if let hi = roles.hips, hi < jointWorldMatrices.count {
            return (characterModelMatrix() * jointWorldMatrices[hi]).columns.3.x
        }
        return characterModelMatrix().columns.3.x
    }

    func clearPreviewComboState() {
        combo.reset()
        awakenGlow = 0
        awakenTier = 0
        fierceSlant = 0
        heldKeysByCode.removeAll()
        leftAssignedKeyId = nil
        rightAssignedKeyId = nil
        mousingUntil = -10.0
    }

    func setLv3PreviewState(frameSlot: Int = 0) {
        privacyMode = false
        peekMode = false
        cancelOneShot()
        let demoKeys = ["A", "W", "S", "D", "F", "J", "SPACE"]
        for i in 0..<78 {
            let kid = demoKeys[i % demoKeys.count]
            let wp = deskRig.keyRuntime(for: kid)?.worldTopPos ?? SIMD3<Float>(0, 0.34, 0.56)
            combo.recordKeyHit(keyId: kid, label: kid, worldPos: wp, effector: .limb(.leftHand))
        }
        combo.displayEnergy = 1.0
        combo.step(0.016)
        awakenGlow = 1.0
        awakenTier = 3
        fierceSlant = 0.88
        deskRig.pressKey(id: "A"); deskRig.pressKey(id: "W"); deskRig.pressKey(id: "D")
        for _ in 0..<8 { deskRig.step(0.016, frameSlot: frameSlot, comboTier: 3) }
        if let pa = deskRig.keyRuntime(for: "A")?.worldTopPos {
            leftHandSpring.pos = pa + SIMD3<Float>(0, manifest.posture.handTipOffsetY * strikeTipYFactor, manifest.posture.handTipOffsetZ)
        }
        if let pj = deskRig.keyRuntime(for: "J")?.worldTopPos {
            rightHandSpring.pos = pj + SIMD3<Float>(0, manifest.posture.handTipOffsetY * strikeTipYFactor, manifest.posture.handTipOffsetZ)
        }
        shaderTime = 1.35
        evaluateAndUploadPose(frameSlot: frameSlot)
    }

    // ---------------- 相机矩阵 ----------------
    func updateCamera(aspect: Float, viewportPx: SIMD2<Float>? = nil) {
        if let vp = viewportPx { lastViewportPx = vp }
        if !cameraDirty && abs(aspect - lastAspect) < 1e-4 { return }
        lastAspect = aspect
        cameraDirty = false
        let p = manifest.posture
        let sp = SIMD3<Float>(p.cameraSeatedPos[0], p.cameraSeatedPos[1], p.cameraSeatedPos[2])
        let st = SIMD3<Float>(p.cameraSeatedTarget[0], p.cameraSeatedTarget[1], p.cameraSeatedTarget[2])
        let fp = SIMD3<Float>(p.cameraFreePos[0], p.cameraFreePos[1], p.cameraFreePos[2])
        let ft = SIMD3<Float>(p.cameraFreeTarget[0], p.cameraFreeTarget[1], p.cameraFreeTarget[2])
        let b = smoothstepf(0, 1, cameraBlend)
        cameraPos = simd_mix(fp, sp, SIMD3<Float>(repeating: b))
        cameraTarget = simd_mix(ft, st, SIMD3<Float>(repeating: b))
        let proj = mat4PerspectiveRH(fovyRad: deg2rad(p.cameraFovDeg), aspect: aspect, near: 0.08, far: 30.0)
        var vpMat = proj * mat4LookAtRH(eye: cameraPos, target: cameraTarget, up: SIMD3<Float>(0, 1, 0))
        if simd_length_squared(subpixelOffsetPx) > 1e-6 && lastViewportPx.x > 1 && lastViewportPx.y > 1 {
            vpMat.columns.3.x += (subpixelOffsetPx.x / lastViewportPx.x) * 2.0
            vpMat.columns.3.y -= (subpixelOffsetPx.y / lastViewportPx.y) * 2.0
        }
        viewProj = vpMat
    }

    func buildHeroUniforms(cameraPos: SIMD3<Float>? = nil) -> KeyPetUniforms {
        let pal = currentPalette
        func mw(_ i: Int) -> Float { i < currentMorphWeights.count ? currentMorphWeights[i] : 0 }
        func ps(_ i: Int) -> Float { i < asset.morphPosScales.count ? asset.morphPosScales[i] : 1 }
        func ns(_ i: Int) -> Float { i < asset.morphNrmScales.count ? asset.morphNrmScales[i] : 1 }
        func matGPU(_ i: Int) -> KeyPetMaterialGPU {
            if i < asset.materials.count {
                let m = asset.materials[i]
                return KeyPetMaterialGPU(baseFactor: m.baseFactor, params: SIMD4<Float>(m.roughness, Float(m.flags), 0, 0))
            }
            return KeyPetMaterialGPU(baseFactor: SIMD4(1,1,1,1), params: SIMD4(0.8, 0, 0, 0))
        }
        let le = asset.legacyEyeMetrics
        let useLegacy = (manifest.eyeConfig.mode == .uvLegacy && le.valid && !privacyMode && !oneShotActive)
        // 坐姿桌垫前下沿视线裁切面：过相机光心与桌垫前缘水平中线（藏在实体桌垫厚度背后，避免裙摆/发尾/鞋尖漏出底边）
        var clipPlane = SIMD4<Float>(0, 0, 0, 1)
        if manifest.driver == .deskTyper && manifest.desk.enabled && trayBlend > 0.85 {
            let cp = cameraPos ?? self.cameraPos
            let tm = deskRig.trayWorldMatrix(trayBlend: trayBlend)
            let dm = deskRig.metrics
            let lipLocal = SIMD4<Float>(dm.padCenterX, dm.padCenterLocalY, dm.padCenterZ + dm.padD * 0.5, 1)
            let lipW = (tm * lipLocal)
            let dz = lipW.z - cp.z
            // 仅在前向视角（含 ±45° 3/4 与 180° 隐私转身）启用；纯侧面/绕背诊断视角保持完整模型可见
            if dz < -0.15 && abs(cp.x - lipW.x) < (-dz) * 1.15 {
                let dy = lipW.y - cp.y
                let invLen = 1.0 / max(1e-5, hypot(dy, dz))
                let ny = -dz * invLen
                let nz = dy * invLen
                let d = -(ny * lipW.y + nz * lipW.z)
                clipPlane = SIMD4<Float>(0, ny, nz, d)
            }
        }
        return KeyPetUniforms(
            modelMatrix: characterModelMatrix(),
            shadowTint: SIMD4<Float>(pal.shadowVec.x, pal.shadowVec.y, pal.shadowVec.z, 1),
            outlineColor: SIMD4<Float>(pal.outlineVec.x, pal.outlineVec.y, pal.outlineVec.z, 1),
            morphWeights0: SIMD4<Float>(mw(0), mw(1), mw(2), mw(3)),
            morphWeights1: SIMD4<Float>(mw(4), mw(5), mw(6), mw(7)),
            morphMeta: SIMD4<Float>(Float(asset.morphNames.count), Float(asset.morphAffectedCount), isCelStyle ? 1 : 0, awakenGlow),
            morphPosScale0: SIMD4<Float>(ps(0), ps(1), ps(2), ps(3)),
            morphPosScale1: SIMD4<Float>(ps(4), ps(5), ps(6), ps(7)),
            morphNrmScale0: SIMD4<Float>(ns(0), ns(1), ns(2), ns(3)),
            morphNrmScale1: SIMD4<Float>(ns(4), ns(5), ns(6), ns(7)),
            outlineAndEye: SIMD4<Float>(0.0085, useLegacy ? 1 : 0, fierceSlant, combo.tier >= 1 ? 1.0 : 0.45),
            eyeLeftParams: SIMD4<Float>(le.leftU, le.leftV, le.leftR, +1),
            eyeRightParams: SIMD4<Float>(le.rightU, le.rightV, le.rightR, -1),
            irisInner: SIMD4<Float>(le.irisInner.x, le.irisInner.y, le.irisInner.z, useLegacy ? 1 : 0),
            irisOuter: SIMD4<Float>(le.irisOuter.x, le.irisOuter.y, le.irisOuter.z, Float(asset.materials.count)),
            gazeAndPalette: SIMD4<Float>(gaze.x, gaze.y, Float(pal.tintMode), (manifest.posture.flatPaperShading == true) ? 1.0 : 0.0),
            skinLidColor: SIMD4<Float>(pal.lidVec.x, pal.lidVec.y, pal.lidVec.z, 1),
            deskClipPlane: clipPlane,
            mat0: matGPU(0), mat1: matGPU(1), mat2: matGPU(2), mat3: matGPU(3),
            mat4: matGPU(4), mat5: matGPU(5), mat6: matGPU(6), mat7: matGPU(7)
        )
    }

    func activePropDraws() -> [(prop: NwpropAsset, worldMatrix: simd_float4x4)] {
        guard let sockets = manifest.sockets, !equippedProps.isEmpty else { return [] }
        let charM = characterModelMatrix()
        let trayM = deskRig.trayWorldMatrix(trayBlend: trayBlend)
        var out: [(NwpropAsset, simd_float4x4)] = []
        for (slot, prop) in equippedProps {
            guard let sk = sockets[slot.rawValue] else { continue }
            let rv = sk.rotVecDeg
            let localM = mat4Translation(sk.posVec.x, sk.posVec.y, sk.posVec.z)
                * mat4RotationY(deg2rad(rv.y)) * mat4RotationX(deg2rad(rv.x)) * mat4RotationZ(deg2rad(rv.z))
                * mat4Scale(sk.scale, sk.scale, sk.scale)
            if sk.bone == "$desk" {
                if !manifest.desk.enabled || trayBlend < 0.05 { continue }
                let padTop = mat4Translation(0, deskRig.metrics.padTopLocalY, 0)
                out.append((prop, trayM * padTop * localM))
            } else if let ji = asset.jointIndexByName[sk.bone] {
                out.append((prop, charM * jointWorldMatrices[ji] * localM))
            }
        }
        return out
    }

    func drawWaitingFlagIfNeeded(into enc: MTLRenderCommandEncoder) {
        guard waitingFlagBlend > 0.05, !privacyMode, let hIdx = roles.handR ?? roles.head else { return }
        let charM = characterModelMatrix()
        let base = charM * jointWorldMatrices[hIdx] * mat4Translation(-0.08, 0.14, 0.04) * mat4Scale(waitingFlagBlend, waitingFlagBlend, waitingFlagBlend)
        var uPole = SimpleUniforms(modelMatrix: base * mat4Translation(0, 0.16, 0), baseColor: SIMD4(0.82, 0.84, 0.88, 1), emissive: .zero, roughness: 0.35, unlit: 0, opacity: 1)
        enc.setVertexBuffer(flagPoleMesh.vertexBuffer, offset: 0, index: 0)
        enc.setVertexBytes(&uPole, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
        enc.setFragmentBytes(&uPole, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: flagPoleMesh.indexCount, indexType: .uint32, indexBuffer: flagPoleMesh.indexBuffer, indexBufferOffset: 0)

        var uCloth = SimpleUniforms(modelMatrix: base * mat4Translation(-0.10, 0.28, 0), baseColor: SIMD4(0.95, 0.56, 0.12, 1), emissive: SIMD4(0.12, 0.06, 0, 0), roughness: 0.55, unlit: 0, opacity: 1)
        enc.setVertexBuffer(flagClothMesh.vertexBuffer, offset: 0, index: 0)
        enc.setVertexBytes(&uCloth, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
        enc.setFragmentBytes(&uCloth, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: flagClothMesh.indexCount, indexType: .uint32, indexBuffer: flagClothMesh.indexBuffer, indexBufferOffset: 0)
    }

    func projectedAnchors(canvasW: CGFloat, canvasH: CGFloat) -> ComboRenderAnchors {
        let vpMat = self.viewProj
        let project: (SIMD3<Float>) -> CGPoint = { wp in
            let c = vpMat * SIMD4<Float>(wp.x, wp.y, wp.z, 1)
            let iw = 1.0 / max(abs(c.w), 1e-4)
            return CGPoint(x: CGFloat((c.x * iw * 0.5 + 0.5)) * canvasW, y: CGFloat((0.5 - c.y * iw * 0.5)) * canvasH)
        }
        let hIdx = roles.head ?? roles.hips ?? 0
        let charM = characterModelMatrix()
        let headM: simd_float4x4 = charM * jointWorldMatrices[hIdx]
        let headW4 = simd_mul(headM, SIMD4<Float>(0, 0.22, 0, 1))
        // 青筋挂在角色左额发冠外侧（经典漫感位置），避开眼睛、眉毛与脸颊表情区
        let angerW4 = simd_mul(headM, SIMD4<Float>(-0.21, 0.29, 0.06, 1))
        let m = deskRig.metrics
        let kbL = project(m.planeWorldPoint(x: m.kbCenterX + m.kbFrameW * 0.48, dz: m.kbCenterZ - m.kbFrameD * 0.45, h: 0.03))
        let kbR = project(m.planeWorldPoint(x: m.kbCenterX - m.kbFrameW * 0.48, dz: m.kbCenterZ - m.kbFrameD * 0.45, h: 0.03))
        return ComboRenderAnchors(
            kbTopLeft: CGPoint(x: min(kbL.x, kbR.x), y: min(kbL.y, kbR.y)),
            kbTopRight: CGPoint(x: max(kbL.x, kbR.x), y: min(kbL.y, kbR.y)),
            angerAnchor: project(SIMD3(angerW4.x, angerW4.y, angerW4.z)),
            heroCenter: project(SIMD3(headW4.x, headW4.y - 0.18, headW4.z)),
            projectWorld: project
        )
    }

    // ---------------- 点击穿透精确命中（角色 + 桌垫 + 已装备饰品并集） ----------------
    private func buildHitAcceleration() {
        let jc = asset.joints.count
        var sums = [SIMD3<Float>](repeating: .zero, count: jc)
        var cnts = [Int](repeating: 0, count: jc)
        for i in 0..<asset.vertexCount {
            let j = Int(asset.cpuPrimaryJoint[i])
            sums[j] += asset.cpuPositions[i]; cnts[j] += 1
        }
        for j in 0..<jc where cnts[j] > 0 { boneLocalCenters[j] = sums[j] / Float(cnts[j]) }
        for i in 0..<asset.vertexCount {
            let j = Int(asset.cpuPrimaryJoint[i])
            let d = simd_distance(asset.cpuPositions[i], boneLocalCenters[j])
            if d > boneLocalRadii[j] { boneLocalRadii[j] = d }
        }
        boneTriBuckets = [[UInt32]](repeating: [], count: jc)
        let totalTris = asset.indexCount / 3
        for t in 0..<totalTris {
            let i0 = asset.cpuIndices[t*3], i1 = asset.cpuIndices[t*3+1], i2 = asset.cpuIndices[t*3+2]
            let j = Int(asset.cpuPrimaryJoint[Int(i0)])
            boneTriBuckets[j].append(i0); boneTriBuckets[j].append(i1); boneTriBuckets[j].append(i2)
        }
    }

    func hitTest(viewPoint pt: CGPoint, viewSize sz: CGSize) -> Bool {
        guard sz.width > 2 && sz.height > 2 else { return false }
        let px = Float(pt.x), py = Float(sz.height - pt.y) // 转自顶向下
        let w = Float(sz.width), h = Float(sz.height)

        @inline(__always)
        func projPt(_ mvp: simd_float4x4, _ p: SIMD3<Float>) -> SIMD2<Float>? {
            let c = mvp * SIMD4<Float>(p.x, p.y, p.z, 1)
            if c.w <= 0.05 { return nil }
            let iw = 1.0 / c.w
            return SIMD2<Float>((c.x * iw * 0.5 + 0.5) * w, (0.5 - c.y * iw * 0.5) * h)
        }
        @inline(__always)
        func pointInTri(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Bool {
            let d1 = (p.x - b.x)*(a.y - b.y) - (a.x - b.x)*(p.y - b.y)
            let d2 = (p.x - c.x)*(b.y - c.y) - (b.x - c.x)*(p.y - c.y)
            let d3 = (p.x - a.x)*(c.y - a.y) - (c.x - a.x)*(p.y - a.y)
            return !((d1 < 0 || d2 < 0 || d3 < 0) && (d1 > 0 || d2 > 0 || d3 > 0))
        }
        let qp = SIMD2<Float>(px, py)

        // 1. 分骨包围球粗筛 -> 仅遍历命中的骨骼桶内全量三角形（零镂空）
        let charM = characterModelMatrix()
        let vpChar = viewProj * charM
        let focal = h / (2.0 * tan(deg2rad(manifest.posture.cameraFovDeg) * 0.5))
        let mvpByJoint: [simd_float4x4] = skinMatrices.map { vpChar * $0 }
        for j in 0..<asset.joints.count where boneLocalRadii[j] > 0.001 && !boneTriBuckets[j].isEmpty {
            let m = mvpByJoint[j]
            let c4 = m * SIMD4<Float>(boneLocalCenters[j].x, boneLocalCenters[j].y, boneLocalCenters[j].z, 1)
            if c4.w <= 0.05 { continue }
            let sx = (c4.x / c4.w * 0.5 + 0.5) * w
            let sy = (0.5 - c4.y / c4.w * 0.5) * h
            let sr = (boneLocalRadii[j] * manifest.posture.scale / c4.w) * focal * 1.25 + 10.0
            if hypot(px - sx, py - sy) > sr { continue }
            let bucket = boneTriBuckets[j]
            var i = 0
            while i + 2 < bucket.count {
                let i0 = Int(bucket[i]), i1 = Int(bucket[i+1]), i2 = Int(bucket[i+2])
                i += 3
                if let a = projPt(mvpByJoint[Int(asset.cpuPrimaryJoint[i0])], asset.cpuPositions[i0]),
                   let b = projPt(mvpByJoint[Int(asset.cpuPrimaryJoint[i1])], asset.cpuPositions[i1]),
                   let c = projPt(mvpByJoint[Int(asset.cpuPrimaryJoint[i2])], asset.cpuPositions[i2]) {
                    let minX = min(a.x, min(b.x, c.x)) - 1.5, maxX = max(a.x, max(b.x, c.x)) + 1.5
                    let minY = min(a.y, min(b.y, c.y)) - 1.5, maxY = max(a.y, max(b.y, c.y)) + 1.5
                    if px >= minX && px <= maxX && py >= minY && py <= maxY && pointInTri(qp, a, b, c) {
                        return true
                    }
                }
            }
        }

        // 2. 桌垫并集命中
        if manifest.desk.enabled && trayBlend > 0.05 {
            let mvpPad = viewProj * deskRig.trayWorldMatrix(trayBlend: trayBlend) * mat4Translation(deskRig.metrics.padCenterX, deskRig.metrics.padCenterLocalY, deskRig.metrics.padCenterZ)
            let pv = deskRig.padHitVerts, pi = deskRig.padHitIndices
            var i = 0
            while i + 2 < pi.count {
                if let a = projPt(mvpPad, pv[Int(pi[i])]),
                   let b = projPt(mvpPad, pv[Int(pi[i+1])]),
                   let c = projPt(mvpPad, pv[Int(pi[i+2])]),
                   pointInTri(qp, a, b, c) { return true }
                i += 3
            }
        }

        // 3. 已装备 .nwprop 饰品包围盒并集命中
        for (prop, wm) in activePropDraws() {
            let mvp = viewProj * wm
            let lo = prop.boundsMin, hi = prop.boundsMax
            var minX: Float = .greatestFiniteMagnitude, maxX: Float = -.greatestFiniteMagnitude
            var minY: Float = .greatestFiniteMagnitude, maxY: Float = -.greatestFiniteMagnitude
            for cx in [lo.x, hi.x] {
                for cy in [lo.y, hi.y] {
                    for cz in [lo.z, hi.z] {
                        if let sp = projPt(mvp, SIMD3(cx, cy, cz)) {
                            minX = min(minX, sp.x); maxX = max(maxX, sp.x)
                            minY = min(minY, sp.y); maxY = max(maxY, sp.y)
                        }
                    }
                }
            }
            if px >= minX - 3 && px <= maxX + 3 && py >= minY - 3 && py <= maxY + 3 { return true }
        }
        return false
    }
}
