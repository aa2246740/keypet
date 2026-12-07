import Foundation
import Metal
import simd

// 由角色包 manifest.json 驱动的动态悬浮工位几何尺寸（零硬编码单角色常量）
struct DynamicDeskMetrics {
    let unit: Float
    let cols: Float = 16.0
    let rows: Float = 5.0
    let u0: Float = 7.5
    let nearZ: Float
    let topNearY: Float
    let tiltRad: Float

    let keyH: Float
    let caseTh: Float
    let padTh: Float

    let kbTotalW: Float
    let kbTotalD: Float
    let kbFrameW: Float
    let kbFrameD: Float
    let kbCenterX: Float
    let kbCenterZ: Float

    let mouseHomeX: Float
    let mouseHomeDz: Float
    let mouseTravelX: Float
    let mouseTravelDz: Float
    let mouseScale: Float

    let padW: Float
    let padD: Float
    let padCenterX: Float
    let padCenterZ: Float
    let padAccentLipWidth: Float

    let keyBaseLocalY: Float
    let plateLocalY: Float
    let caseLocalY: Float
    let padTopLocalY: Float
    let padCenterLocalY: Float

    let planeBaseMatrix: simd_float4x4
    let planeNormal: SIMD3<Float>

    static let handSplitColByRow: [Float] = [6.5, 7.0, 7.25, 7.75, 6.875]

    init(profile: DeskProfile) {
        let u = clampf(profile.unit, 0.025, 0.090)
        self.unit = u
        let s = u / 0.056
        self.nearZ = profile.nearZ
        self.topNearY = profile.topNearY
        let tr = profile.tiltDeg * .pi / 180.0
        self.tiltRad = tr

        self.keyH = 0.028 * s
        self.caseTh = 0.022 * s
        self.padTh = 0.028 * s

        self.kbTotalW = 16.0 * u
        self.kbTotalD = 5.0 * u
        self.kbFrameW = self.kbTotalW + 0.054 * s
        self.kbFrameD = self.kbTotalD + 0.056 * s
        self.kbCenterX = (7.5 - 8.0) * u
        self.kbCenterZ = 0.156 * s

        self.mouseHomeX = profile.mouseHomeX
        self.mouseHomeDz = profile.mouseHomeDz
        self.mouseTravelX = 0.036 * s
        self.mouseTravelDz = 0.038 * s
        self.mouseScale = clampf(profile.mouseScale, 0.18, 0.70)

        let mX = max(0.015, profile.padMarginX)
        let mNear = max(0.008, profile.padMarginNear)
        let mFar = max(0.020, profile.padMarginFar)
        let xHi = self.kbCenterX + self.kbFrameW * 0.5 + mX
        let xLo = min(self.kbCenterX - self.kbFrameW * 0.5, self.mouseHomeX - 0.072 * s) - mX
        self.padW = xHi - xLo
        self.padCenterX = 0.5 * (xHi + xLo)
        let nearDz = self.kbCenterZ - self.kbFrameD * 0.5 - mNear
        let farDz = self.kbCenterZ + self.kbFrameD * 0.5 + mFar
        self.padD = farDz - nearDz
        self.padCenterZ = 0.5 * (nearDz + farDz)
        self.padAccentLipWidth = max(0.1, self.padW - 0.085 * s)

        self.keyBaseLocalY = -self.keyH * 0.5
        self.plateLocalY = -self.keyH - 0.001
        self.caseLocalY = -self.keyH - self.caseTh * 0.5
        self.padTopLocalY = -self.keyH - self.caseTh
        self.padCenterLocalY = self.padTopLocalY - self.padTh * 0.5

        self.planeBaseMatrix = mat4Translation(0, topNearY, nearZ) * mat4RotationX(tr)
        self.planeNormal = SIMD3<Float>(0, cos(tr), sin(tr))
    }

    @inline(__always)
    func planeWorldPoint(x: Float, dz: Float, h: Float = 0) -> SIMD3<Float> {
        let p = planeBaseMatrix * SIMD4<Float>(x, h, dz, 1)
        return SIMD3<Float>(p.x, p.y, p.z)
    }

    @inline(__always)
    func keyLocalXZ(row: Int, uCenter: Float) -> (lx: Float, lz: Float) {
        let lx = (u0 - uCenter) * unit
        let lz = (4.5 - (Float(row) + 0.5)) * unit + 0.5 * unit
        return (lx, lz)
    }
}

struct DeskKeyRuntime {
    let def: AnsiKeyDef
    let index: Int
    let lx: Float
    let lz: Float
    let kw: Float
    let kd: Float
    let kh: Float
    let uCenter: Float
    var press: Float
    let worldTopPos: SIMD3<Float>
}

// 3 帧环形缓冲动态 3D 悬浮桌垫 + 65% 实体机械键盘 + 3D 小鼠标（支持校准面板实时改参）
final class DeskRig {
    static let ringSlots = 3
    let device: MTLDevice
    private(set) var profile: DeskProfile
    private(set) var metrics: DynamicDeskMetrics

    let unitBoxMesh: GpuMesh
    let unitKeycapMesh: GpuMesh
    private(set) var padMesh: GpuMesh!
    let mouseLowerMesh: GpuMesh
    let mouseDomeMesh: GpuMesh
    let mouseWheelMesh: GpuMesh

    private(set) var padHitVerts: [SIMD3<Float>] = []
    private(set) var padHitIndices: [UInt32] = []

    private var atlasCache: [KeyboardCaseTheme: (MTLTexture, [SIMD4<Float>])] = [:]
    private(set) var caseTheme: KeyboardCaseTheme = .obsidianOrange
    private(set) var kbAtlasTexture: MTLTexture!
    private var uvRects: [SIMD4<Float>] = []
    private(set) var keyInstanceBuffer: MTLBuffer!
    private(set) var keyInstanceSlotBytes: Int = 0
    private var keyInstanceDirtyMask: UInt8 = 0b111
    private(set) var keyInstances: [KeycapInstance] = []
    private(set) var keyList: [DeskKeyRuntime] = []
    private(set) var keyIndexById: [String: Int] = [:]

    private(set) var heldKeyIds: Set<String> = []
    private(set) var activePressKeyIds: Set<String> = []

    private var mouseSpring: Spring3
    private(set) var mouseTargetLocal: SIMD3<Float>
    private(set) var mousePosLocal: SIMD3<Float>
    private(set) var mousePressL: Float = 0
    private(set) var mousePressR: Float = 0

    private static let fallbackKeyMap: [String: (String, String)] = [
        "BACKQUOTE": ("ESC", "`~"),
        "F1": ("1", "F1"), "F2": ("2", "F2"), "F3": ("3", "F3"), "F4": ("4", "F4"),
        "F5": ("5", "F5"), "F6": ("6", "F6"), "F7": ("7", "F7"), "F8": ("8", "F8"),
        "F9": ("9", "F9"), "F10": ("0", "F10"), "F11": ("MINUS", "F11"), "F12": ("EQUAL", "F12"),
        "INS": ("HOME", "Ins"), "END": ("PGDN", "End"), "MENU": ("FN", "Menu"),
        "NUMLOCK": ("FN", "Num"), "NUMDIV": ("SLASH", "Num/"), "NUMMUL": ("8", "Num*"),
        "NUMSUB": ("MINUS", "Num-"), "NUMADD": ("EQUAL", "Num+"), "NUMENTER": ("ENTER", "Num↵"),
        "NUMDOT": ("DOT", "Num."),
        "NUM0": ("0", "Num 0"), "NUM1": ("1", "Num 1"), "NUM2": ("2", "Num 2"), "NUM3": ("3", "Num 3"),
        "NUM4": ("4", "Num 4"), "NUM5": ("5", "Num 5"), "NUM6": ("6", "Num 6"), "NUM7": ("7", "Num 7"),
        "NUM8": ("8", "Num 8"), "NUM9": ("9", "Num 9"),
    ]

    init(device: MTLDevice, profile: DeskProfile) {
        self.device = device
        self.profile = profile
        let m = DynamicDeskMetrics(profile: profile)
        self.metrics = m
        self.unitBoxMesh = MeshLoader.makeBox(device: device, w: 1, h: 1, d: 1)
        self.unitKeycapMesh = MeshLoader.makeUnitTaperedKeycap(device: device)
        self.mouseLowerMesh = MeshLoader.makeCylinder(device: device, rTop: 0.118, rBot: 0.124, height: 0.028, radSegs: 20)
        self.mouseDomeMesh = MeshLoader.makeSphere(device: device, radius: 0.122, widthSegs: 20, heightSegs: 12, thetaLength: .pi * 0.5)
        self.mouseWheelMesh = MeshLoader.makeCylinder(device: device, rTop: 0.020, rBot: 0.020, height: 0.014, radSegs: 14)

        let mh = SIMD3<Float>(m.mouseHomeX, 0, m.mouseHomeDz)
        self.mouseSpring = Spring3(mh, hz: 10.0, damping: 0.84)
        self.mouseTargetLocal = mh
        self.mousePosLocal = mh
        rebuildGeometry()
    }

    func reconfigure(profile next: DeskProfile) {
        self.profile = next
        self.metrics = DynamicDeskMetrics(profile: next)
        let mh = SIMD3<Float>(metrics.mouseHomeX, 0, metrics.mouseHomeDz)
        self.mouseTargetLocal = mh
        self.mousePosLocal = mh
        self.mouseSpring.pos = mh
        self.mouseSpring.vel = .zero
        rebuildGeometry()
    }

    private func rebuildGeometry() {
        let s = metrics.unit / 0.056
        let slab = MeshLoader.makeChamferedSlab(
            device: device, width: metrics.padW, height: metrics.padTh, depth: metrics.padD,
            cornerRadius: 0.042 * s, bevelY: 0.005 * s, bevelInset: 0.0055 * s, cornerSegs: 4
        )
        self.padMesh = slab.mesh
        self.padHitVerts = slab.hitVerts
        self.padHitIndices = slab.hitIndices
        buildANSI65Keys()
    }

    private func atlasForTheme(_ theme: KeyboardCaseTheme) -> (MTLTexture, [SIMD4<Float>]) {
        if let hit = atlasCache[theme] { return hit }
        let built = buildKeycapAtlasTexture(device: device, keyDefs: ANSI_65_KEYS, theme: theme)
        atlasCache[theme] = built
        return built
    }

    func setTheme(_ theme: KeyboardCaseTheme) {
        if caseTheme == theme { return }
        caseTheme = theme
        let (tex, rects) = atlasForTheme(theme)
        kbAtlasTexture = tex
        uvRects = rects
        for i in 0..<keyList.count {
            let def = keyList[i].def
            keyInstances[i].uvRect = uvRects[i]
            let sc = caseTheme.keycapSideRGB(accent: def.accent)
            keyInstances[i].sideColor = SIMD4<Float>(sc.x, sc.y, sc.z, 1)
        }
        keyInstanceDirtyMask = 0b111
    }

    private func buildANSI65Keys() {
        let (tex, rects) = atlasForTheme(caseTheme)
        kbAtlasTexture = tex
        uvRects = rects
        let defs = ANSI_65_KEYS
        keyList.removeAll(keepingCapacity: true)
        keyIndexById.removeAll(keepingCapacity: true)
        keyInstances.removeAll(keepingCapacity: true)

        let unit = metrics.unit
        let gap = 0.0052 * (unit / 0.056)
        let kh = metrics.keyH
        let baseY = metrics.keyBaseLocalY
        let rot180 = mat4RotationY(.pi)

        for (idx, def) in defs.enumerated() {
            let uc = def.uStart + def.uWidth * 0.5
            let (lx, lz) = metrics.keyLocalXZ(row: def.row, uCenter: uc)
            let kw = def.uWidth * unit - gap
            let kd = unit - gap
            let wt = metrics.planeWorldPoint(x: lx, dz: lz, h: 0)
            keyList.append(DeskKeyRuntime(def: def, index: idx, lx: lx, lz: lz, kw: kw, kd: kd, kh: kh, uCenter: uc, press: 0, worldTopPos: wt))
            keyIndexById[def.id] = idx
            let sc = caseTheme.keycapSideRGB(accent: def.accent)
            let mm = mat4Translation(lx, baseY, lz) * rot180 * mat4Scale(kw, kh, kd)
            keyInstances.append(KeycapInstance(modelMatrix: mm, uvRect: rects[idx], sideColor: SIMD4<Float>(sc.x, sc.y, sc.z, 1), emissive: .zero))
        }
        let rawBytes = max(1, keyInstances.count) * MemoryLayout<KeycapInstance>.stride
        keyInstanceSlotBytes = (rawBytes + 255) & ~255
        if keyInstanceBuffer == nil || keyInstanceBuffer.length < keyInstanceSlotBytes * Self.ringSlots {
            keyInstanceBuffer = device.makeBuffer(length: keyInstanceSlotBytes * Self.ringSlots, options: .storageModeShared)!
        }
        keyInstanceDirtyMask = 0b111
    }

    func keyInstanceByteOffset(for slot: Int) -> Int {
        (slot % Self.ringSlots) * keyInstanceSlotBytes
    }

    func resolveKey(_ rawId: String) -> (physicalId: String, bubble: String)? {
        if let idx = keyIndexById[rawId] {
            return (rawId, keyList[idx].def.bubble)
        }
        if let fb = Self.fallbackKeyMap[rawId], keyIndexById[fb.0] != nil {
            return fb
        }
        return nil
    }

    func keyRuntime(for id: String) -> DeskKeyRuntime? {
        keyIndexById[id].map { keyList[$0] }
    }

    func isLeftHandKey(_ id: String) -> Bool {
        guard let k = keyRuntime(for: id) else { return true }
        let r = min(4, max(0, k.def.row))
        return k.uCenter <= DynamicDeskMetrics.handSplitColByRow[r]
    }

    func pressKey(id: String) {
        heldKeyIds.insert(id)
        activePressKeyIds.insert(id)
        keyInstanceDirtyMask = 0b111
    }

    func releaseKey(id: String) {
        heldKeyIds.remove(id)
        if keyIndexById[id] != nil {
            activePressKeyIds.insert(id)
            keyInstanceDirtyMask = 0b111
        }
    }

    func lockForPrivacy() {
        if !heldKeyIds.isEmpty {
            activePressKeyIds.formUnion(heldKeyIds)
            heldKeyIds.removeAll()
        }
        mouseTargetLocal = SIMD3<Float>(metrics.mouseHomeX, 0, metrics.mouseHomeDz)
        mousePressL = 0; mousePressR = 0
        keyInstanceDirtyMask = 0b111
    }

    func setMouseNormalized(nx: Float, ny: Float) {
        // 角色面向镜头：屏幕左 (nx=0) -> 角色右 (-X)，屏幕右 (nx=1) -> +X
        let ox = (0.5 - clampf(nx, 0, 1)) * 2.0 * metrics.mouseTravelX
        let oz = (clampf(ny, 0, 1) - 0.5) * 2.0 * metrics.mouseTravelDz
        mouseTargetLocal = SIMD3<Float>(metrics.mouseHomeX + ox, 0, metrics.mouseHomeDz + oz)
    }

    func clickMouse(right: Bool) {
        if right { mousePressR = 1.0 } else { mousePressL = 1.0 }
    }

    func mousePalmWorldPos(trayMatrix: simd_float4x4, extraY: Float = 0.008, offsetX: Float = 0, offsetZ: Float = 0) -> SIMD3<Float> {
        // 鼠标穹顶实际最高点位于 0.022 + 0.122 * 0.62 ≈ 0.098；offsetX/Z 用于将腕关节后退到掌心/指尖落于穹顶与左右键上方
        let localY = metrics.padTopLocalY + 0.098 * metrics.mouseScale + extraY
        let p = trayMatrix * SIMD4<Float>(mousePosLocal.x + offsetX, localY, mousePosLocal.z + offsetZ, 1)
        return SIMD3<Float>(p.x, p.y, p.z)
    }

    func step(_ dt: Float, frameSlot: Int, comboTier: Int = 0) {
        let safeDt = clampf(dt, 0, 0.05)
        mousePosLocal = mouseSpring.step(target: mouseTargetLocal, dt: safeDt)
        mousePressL = max(0, mousePressL - safeDt * 7.5)
        mousePressR = max(0, mousePressR - safeDt * 7.5)

        if !activePressKeyIds.isEmpty {
            let rot180 = mat4RotationY(.pi)
            var done: [String] = []
            for id in activePressKeyIds {
                guard let idx = keyIndexById[id] else { done.append(id); continue }
                let target: Float = heldKeyIds.contains(id) ? 1.0 : 0.0
                let rate: Float = target > keyList[idx].press ? 34.0 : 18.0
                var p = keyList[idx].press + (target - keyList[idx].press) * min(1, safeDt * rate)
                if abs(p - target) < 0.004 {
                    p = target
                    if target == 0 { done.append(id) }
                }
                keyList[idx].press = p
                let k = keyList[idx]
                let drop = p * k.kh * 0.48
                keyInstances[idx].modelMatrix = mat4Translation(k.lx, metrics.keyBaseLocalY - drop, k.lz) * rot180 * mat4Scale(k.kw, k.kh, k.kd)
                if p > 0.01 {
                    if comboTier >= 3 {
                        keyInstances[idx].emissive = SIMD4<Float>(0.85, 0.30, 0.98, p * 0.56)
                    } else {
                        switch caseTheme {
                        case .obsidianOrange: keyInstances[idx].emissive = SIMD4<Float>(0.98, 0.64, 0.08, p * 0.46)
                        case .matchaCream:    keyInstances[idx].emissive = SIMD4<Float>(0.55, 0.85, 0.14, p * 0.44)
                        case .iceCyber:       keyInstances[idx].emissive = SIMD4<Float>(0.22, 0.78, 0.98, p * 0.48)
                        }
                    }
                } else {
                    keyInstances[idx].emissive = .zero
                }
            }
            for id in done { activePressKeyIds.remove(id) }
            keyInstanceDirtyMask = 0b111
        }

        let bit = UInt8(1 << (frameSlot % Self.ringSlots))
        if (keyInstanceDirtyMask & bit) != 0 {
            let dst = keyInstanceBuffer.contents().advanced(by: keyInstanceByteOffset(for: frameSlot))
            keyInstances.withUnsafeBytes { raw in
                if let src = raw.baseAddress { memcpy(dst, src, raw.count) }
            }
            keyInstanceDirtyMask &= ~bit
        }
    }

    func isSettled() -> Bool {
        if !heldKeyIds.isEmpty || !activePressKeyIds.isEmpty { return false }
        if mousePressL > 0.005 || mousePressR > 0.005 { return false }
        if simd_distance_squared(mousePosLocal, mouseTargetLocal) > 1e-6 { return false }
        if simd_length_squared(mouseSpring.vel) > 1e-4 { return false }
        return true
    }

    func trayWorldMatrix(trayBlend: Float) -> simd_float4x4 {
        let t = smoothstepf(0, 1, clampf(trayBlend, 0, 1))
        let dropY = (1.0 - t) * -0.45
        let sc = max(0.001, 0.25 + 0.75 * t)
        return mat4Translation(0, dropY, 0) * metrics.planeBaseMatrix * mat4Scale(sc, sc, sc)
    }

    func padColor() -> SIMD3<Float> {
        switch caseTheme {
        case .obsidianOrange: return SIMD3<Float>(0.15, 0.16, 0.19)
        case .matchaCream:    return SIMD3<Float>(0.24, 0.32, 0.20)
        case .iceCyber:       return SIMD3<Float>(0.13, 0.20, 0.29)
        }
    }

    func lipAccentColor() -> SIMD3<Float> {
        switch caseTheme {
        case .obsidianOrange: return SIMD3<Float>(0.88, 0.44, 0.08)
        case .matchaCream:    return SIMD3<Float>(0.56, 0.78, 0.24)
        case .iceCyber:       return SIMD3<Float>(0.22, 0.72, 0.96)
        }
    }

    func drawSimpleParts(into enc: MTLRenderCommandEncoder, trayMatrix: simd_float4x4, opacity: Float) {
        if opacity < 0.02 { return }
        func draw(_ mesh: GpuMesh, _ localM: simd_float4x4, _ col: SIMD3<Float>, rough: Float = 0.65, unlit: Float = 0) {
            var u = SimpleUniforms(modelMatrix: trayMatrix * localM, baseColor: SIMD4<Float>(col.x, col.y, col.z, 1), emissive: .zero, roughness: rough, unlit: unlit, opacity: opacity)
            enc.setVertexBuffer(mesh.vertexBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
            enc.setFragmentBytes(&u, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount, indexType: .uint32, indexBuffer: mesh.indexBuffer, indexBufferOffset: 0)
        }
        // 悬浮桌垫 + 前缘点缀饰条
        draw(padMesh, mat4Translation(metrics.padCenterX, metrics.padCenterLocalY, metrics.padCenterZ), padColor(), rough: 0.76)
        let lipZ = metrics.padCenterZ + metrics.padD * 0.5 + 0.001
        draw(unitBoxMesh, mat4Translation(metrics.padCenterX, metrics.padCenterLocalY, lipZ) * mat4Scale(metrics.padAccentLipWidth, metrics.padTh * 0.55, 0.008), lipAccentColor(), rough: 0.38)
        // 键盘外壳 + 定位板
        draw(unitBoxMesh, mat4Translation(metrics.kbCenterX, metrics.caseLocalY, metrics.kbCenterZ) * mat4Scale(metrics.kbFrameW, metrics.caseTh, metrics.kbFrameD), caseTheme.rgb, rough: 0.58)
        draw(unitBoxMesh, mat4Translation(metrics.kbCenterX, metrics.plateLocalY, metrics.kbCenterZ) * mat4Scale(metrics.kbTotalW + 0.01, 0.004, metrics.kbTotalD + 0.01), caseTheme.plateRGB, rough: 0.50)
        // 3D 紧凑小鼠标（底座 + 穹顶 + 独立下压左右键 + 深色中缝 + 滚轮）
        let ms = metrics.mouseScale
        let mBase = mat4Translation(mousePosLocal.x, metrics.padTopLocalY, mousePosLocal.z) * mat4Scale(ms, ms, ms)
        let mSeam = SIMD3<Float>(0x22 / 255.0, 0x25 / 255.0, 0x2e / 255.0)
        draw(mouseLowerMesh, mBase * mat4Translation(0, 0.014, 0) * mat4Scale(0.84, 1.0, 1.18), mSeam, rough: 0.42, unlit: 1)
        draw(mouseDomeMesh, mBase * mat4Translation(0, 0.022, 0) * mat4Scale(0.84, 0.62, 1.18), caseTheme.mouseBodyRGB, rough: 0.26)
        draw(unitBoxMesh, mBase * mat4Translation( 0.046, 0.068 - mousePressL * 0.008, 0.048) * mat4RotationX(0.24) * mat4Scale(0.082, 0.014, 0.095), caseTheme.mouseBodyRGB, rough: 0.26)
        draw(unitBoxMesh, mBase * mat4Translation(-0.046, 0.068 - mousePressR * 0.008, 0.048) * mat4RotationX(0.24) * mat4Scale(0.082, 0.014, 0.095), caseTheme.mouseBodyRGB, rough: 0.26)
        draw(unitBoxMesh, mBase * mat4Translation(0, 0.068, 0.046) * mat4RotationX(0.22) * mat4Scale(0.008, 0.024, 0.125), mSeam, rough: 0.40, unlit: 1)
        draw(mouseWheelMesh, mBase * mat4Translation(0, 0.080, 0.050) * mat4RotationZ(.pi * 0.5), caseTheme.mouseWheelRGB, rough: 0.30)
    }
}
