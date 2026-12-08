import Foundation
import Metal
import simd
import CryptoKit

// ---------------- 运行时共享枚举 ----------------
enum DramaLevel: String, Codable, CaseIterable {
    case quiet
    case mild
    case spicy

    var label: String {
        switch self {
        case .quiet: return "安静"
        case .mild:  return "适中"
        case .spicy: return "戏精"
        }
    }
}

enum PetDriverKind: String, Codable {
    case deskTyper = "desk_typer"
    case ambient   = "ambient"
}

enum PetEyeMode: String, Codable {
    case bone     = "bone"
    case uvLegacy = "uv_legacy"
    case none     = "none"
}

enum AccessorySlotId: String, Codable, CaseIterable {
    case headTop   = "head_top"
    case faceEyes  = "face_eyes"
    case neck      = "neck"
    case back      = "back"
    case deskLeft  = "desk_left"
    case deskRight = "desk_right"

    var label: String {
        switch self {
        case .headTop:   return "头顶 / 耳机"
        case .faceEyes:  return "眼部 / 眼镜"
        case .neck:      return "颈部 / 领结"
        case .back:      return "背部挂件"
        case .deskLeft:  return "桌面左侧"
        case .deskRight: return "桌面右侧"
        }
    }
}

// ---------------- .keypet manifest.json 声明式契约 ----------------
struct SocketSpec: Codable {
    var bone: String
    var pos: [Float]
    var rotDeg: [Float]
    var scale: Float

    var posVec: SIMD3<Float> {
        SIMD3<Float>(pos.count > 0 ? pos[0] : 0, pos.count > 1 ? pos[1] : 0, pos.count > 2 ? pos[2] : 0)
    }
    var rotVecDeg: SIMD3<Float> {
        SIMD3<Float>(rotDeg.count > 0 ? rotDeg[0] : 0, rotDeg.count > 1 ? rotDeg[1] : 0, rotDeg.count > 2 ? rotDeg[2] : 0)
    }
}

struct PaletteVariant: Codable, Identifiable {
    var id: String
    var label: String
    var tintMode: Int
    var shadowTint: [Float]
    var outlineColor: [Float]
    var skinLidColor: [Float]

    var shadowVec: SIMD3<Float> { SIMD3<Float>(shadowTint[safe: 0] ?? 0.85, shadowTint[safe: 1] ?? 0.78, shadowTint[safe: 2] ?? 0.68) }
    var outlineVec: SIMD3<Float> { SIMD3<Float>(outlineColor[safe: 0] ?? 0.25, outlineColor[safe: 1] ?? 0.22, outlineColor[safe: 2] ?? 0.20) }
    var lidVec: SIMD3<Float> { SIMD3<Float>(skinLidColor[safe: 0] ?? 0.95, skinLidColor[safe: 1] ?? 0.90, skinLidColor[safe: 2] ?? 0.82) }
}

struct RoleBonesConfig: Codable {
    var hips: String?
    var spine: String?
    var chest: String?
    var neck: String?
    var head: String?
    var upperArmL: String?
    var lowerArmL: String?
    var handL: String?
    var upperArmR: String?
    var lowerArmR: String?
    var handR: String?
    var thighL: String?
    var kneeL: String?
    var ankleL: String?
    var footL: String?
    var thighR: String?
    var kneeR: String?
    var ankleR: String?
    var footR: String?
    var eyeL: String?
    var eyeR: String?
    var earL: String?
    var earR: String?
    var bellyJiggle: String?
    var hipSquash: String?
    var headSquash: String?
    var tail: [String]?
}

struct EyeConfigSpec: Codable {
    var mode: PetEyeMode = .none
    var maxYawDeg: Float = 16.0
    var maxPitchDeg: Float = 12.0
    var blinkMorph: String?
    var laughEyeMorph: String?
    var sideGlanceMorph: String?
    var fierceEyeMorph: String?
    var mouthLaughMorph: String?
    var mouthShockMorph: String?
}

struct ActionSlotsConfig: Codable {
    var idle: String?
    var type_light: String?
    var type_heavy: String?
    var mouse: String?
    var click: String?
    var privacy_turn: String?
    var sleep: String?
    var wake: String?
    var peek: String?
    var walk: String?
    var run: String?
    var jump: String?
    var hit: String?
    var celebrate: String?
    var typing_pause: String?
    var agent_working: String?
    var agent_thinking: String?
    var agent_waiting: String?
    var poke: [String]?
    var idle_egg: [String]?
    var signature: [String]?
}

struct PostureProfile: Codable {
    var scale: Float = 1.0
    var standHipY: Float = 0.40
    var sitHipY: Float = 0.22
    var sitThighFlexDeg: Float = 68.0
    var sitThighSpreadDeg: Float = 22.0
    var sitKneeFlexDeg: Float = 12.0
    var sitAnkleDeg: Float = 14.0
    var privacyThighSpreadDeg: Float = 5.0
    var privacyKneeFlexDeg: Float = 45.0
    var privacyAnkleDeg: Float = 30.0
    var neutralLeanDeg: Float = 12.0
    var minLeanDeg: Float = 5.0
    var maxLeanDeg: Float = 22.0
    var hipLeanShare: Float = 0.50
    var headLeanComp: Float = 0.55
    var elbowPoleOutX: Float = 0.65
    var elbowPoleBackZ: Float = -0.25
    // 可选独立肘部上下极向量与近腹微抬幅度（nil 时沿用 roundBellyPole 旧逻辑，保持既有角色包兼容）
    var elbowPoleY: Float? = nil
    var elbowPoleNearLiftY: Float? = nil
    // 可选腕部对桌对齐（true 时握鼠/敲键自动将手掌朝向摆正到桌面前向 +Z，并对鼠标补掌心退腕偏置）
    var alignHandToDesk: Bool? = nil
    var handTipOffsetY: Float = 0.025
    var handTipOffsetZ: Float = 0.015
    var cameraFovDeg: Float = 28.0
    var cameraSeatedPos: [Float] = [-0.08, 1.15, 2.50]
    var cameraSeatedTarget: [Float] = [-0.06, 0.56, 0.18]
    var cameraFreePos: [Float] = [0.0, 0.90, 2.60]
    var cameraFreeTarget: [Float] = [0.0, 0.60, 0.0]
    var b1JumpYScale: Float = 0.30
    var foldCheerArms: Bool = false
    // 可选 2.5D 剪纸/定格动画模式（nil/false 时完全沿用连续 120 Hz 3D 渲染）
    var steppedFps: Float? = nil
    var flatPaperShading: Bool? = nil
    var cutoutPupilSlide: Bool? = nil
}

struct DeskProfile: Codable, Equatable {
    var enabled: Bool = true
    var unit: Float = 0.049
    var nearZ: Float = 0.40
    var topNearY: Float = 0.33
    var tiltDeg: Float = 15.0
    var mouseHomeX: Float = -0.52
    var mouseHomeDz: Float = 0.078
    var mouseScale: Float = 0.38
    var padMarginX: Float = 0.034
    var padMarginNear: Float = 0.014
    var padMarginFar: Float = 0.064
}

struct SpringsProfile: Codable {
    var earStiffness: Float = 150.0
    var earDamping: Float = 9.5
    var tailStiffness: Float = 90.0
    var tailDamping: Float = 7.5
    var bellyStiffness: Float = 215.0
    var bellyDamping: Float = 10.5
}

struct CharacterManifest: Codable {
    var id: String
    var displayName: String
    var version: String
    var author: String?
    var license: String?
    var driver: PetDriverKind
    var modelFile: String
    var modelSha256: String?
    var skeletonHash: String?
    var publicKeyEd25519: String?
    var signatureEd25519: String?
    var roleBones: RoleBonesConfig
    var eyeConfig: EyeConfigSpec
    var actionSlots: ActionSlotsConfig
    var posture: PostureProfile
    var desk: DeskProfile
    var springs: SpringsProfile?
    var palettes: [PaletteVariant]?
    var sockets: [String: SocketSpec]?
}

struct CharacterPackEntry: Identifiable {
    let id: String
    let displayName: String
    let driver: PetDriverKind
    let isExternal: Bool
    let directoryURL: URL
    let manifestURL: URL
    let modelURL: URL
    var manifest: CharacterManifest
}

struct PropCatalogItem: Codable, Identifiable {
    let id: String
    let displayName: String
    let slot: String
    let file: String
}

struct PropCatalogFile: Codable {
    let props: [PropCatalogItem]
}

private extension Array where Element == Float {
    subscript(safe idx: Int) -> Float? {
        (idx >= 0 && idx < count) ? self[idx] : nil
    }
}

// ---------------- GPU 结构体（与 Shaders.swift 逐字节对齐） ----------------
struct KeyPetVertex {
    var px: Float; var py: Float; var pz: Float
    var nx: Float; var ny: Float; var nz: Float
    var u: Float; var v: Float
    var cr: UInt8; var cg: UInt8; var cb: UInt8; var ca: UInt8
    var j0: UInt8; var j1: UInt8; var j2: UInt8; var j3: UInt8
    var w0: UInt8; var w1: UInt8; var w2: UInt8; var w3: UInt8
    var matIndex: UInt8; var p0: UInt8; var p1: UInt8; var p2: UInt8
} // 48 bytes

struct KeyPetMorphDelta {
    var dx: Int16; var dy: Int16; var dz: Int16
    var dnx: Int16; var dny: Int16; var dnz: Int16
} // 12 bytes

struct KeyPetMaterialGPU {
    var baseFactor: SIMD4<Float> // sRGB rgba
    var params: SIMD4<Float>     // (roughness, flagsBitsFloat, 0, 0)
} // 32 bytes

struct KeyPetUniforms {
    var modelMatrix: simd_float4x4
    var shadowTint: SIMD4<Float>
    var outlineColor: SIMD4<Float>
    var morphWeights0: SIMD4<Float>  // w0..w3
    var morphWeights1: SIMD4<Float>  // w4..w7
    var morphMeta: SIMD4<Float>      // (morphTargetCount, morphAffectedCount, isCel, awakenGlow)
    var morphPosScale0: SIMD4<Float> // ps0..ps3
    var morphPosScale1: SIMD4<Float> // ps4..ps7
    var morphNrmScale0: SIMD4<Float> // ns0..ns3
    var morphNrmScale1: SIMD4<Float> // ns4..ns7
    var outlineAndEye: SIMD4<Float>  // (outlineThickness, eyeProceduralMix, fierceSlant, sparkle)
    var eyeLeftParams: SIMD4<Float>  // (cu, cv, r, +1)
    var eyeRightParams: SIMD4<Float> // (cu, cv, r, -1)
    var irisInner: SIMD4<Float>      // (r, g, b, hasLegacyUvEye)
    var irisOuter: SIMD4<Float>      // (r, g, b, materialCount)
    var gazeAndPalette: SIMD4<Float> // (gazeX, gazeY, tintMode, 0)
    var skinLidColor: SIMD4<Float>   // (r, g, b, 1)
    var deskClipPlane: SIMD4<Float>  // 坐姿桌垫前下沿视线裁切面 (nx, ny, nz, d)，dot(posW, n)+d < 0 丢弃；关闭时为 (0,0,0,1)
    var mat0: KeyPetMaterialGPU
    var mat1: KeyPetMaterialGPU
    var mat2: KeyPetMaterialGPU
    var mat3: KeyPetMaterialGPU
    var mat4: KeyPetMaterialGPU
    var mat5: KeyPetMaterialGPU
    var mat6: KeyPetMaterialGPU
    var mat7: KeyPetMaterialGPU
}

struct PropVertex {
    var px: Float; var py: Float; var pz: Float
    var nx: Float; var ny: Float; var nz: Float
    var u: Float; var v: Float
    var cr: UInt8; var cg: UInt8; var cb: UInt8; var ca: UInt8
    var matIndex: UInt8; var p0: UInt8; var p1: UInt8; var p2: UInt8
} // 40 bytes

struct PropUniforms {
    var modelMatrix: simd_float4x4
    var shadowTint: SIMD4<Float>
    var params: SIMD4<Float> // (isCel, awakenGlow, opacity, 0)
    var mat0: KeyPetMaterialGPU
    var mat1: KeyPetMaterialGPU
    var mat2: KeyPetMaterialGPU
    var mat3: KeyPetMaterialGPU
}

// ---------------- 运行时资产模型 ----------------
struct KeyPetMaterial {
    let name: String
    let baseFactor: SIMD4<Float>
    let roughness: Float
    let flags: UInt32
}

struct KeyPetJoint {
    let name: String
    let parentIndex: Int
    let restTranslation: SIMD3<Float>
    let restRotation: simd_quatf
    let restScale: SIMD3<Float>
    let inverseBindMatrix: simd_float4x4
}

struct KeyPetClip {
    let name: String
    let duration: Float
    let frameRate: Float
    let frameCount: Int
    let looping: Bool
    let rotJoints: [Int]
    let transJoints: [Int]
    let scaleJoints: [Int]
    let morphTrackCount: Int
    let rotFrames: [[simd_quatf]]       // [frame][rotIdx]
    let transFrames: [[SIMD3<Float>]]   // [frame][transIdx]
    let scaleFrames: [[SIMD3<Float>]]   // [frame][scaleIdx]
    let morphFrames: [[Float]]          // [frame][morphIdx]
}

struct RoleBoneMap {
    let hips: Int?
    let spine: Int?
    let chest: Int?
    let neck: Int?
    let head: Int?
    let upperArmL: Int?
    let lowerArmL: Int?
    let handL: Int?
    let upperArmR: Int?
    let lowerArmR: Int?
    let handR: Int?
    let thighL: Int?
    let kneeL: Int?
    let ankleL: Int?
    let footL: Int?
    let thighR: Int?
    let kneeR: Int?
    let ankleR: Int?
    let footR: Int?
    let eyeL: Int?
    let eyeR: Int?
    let earL: Int?
    let earR: Int?
    let bellyJiggle: Int?
    let hipSquash: Int?
    let headSquash: Int?
    let tail: [Int]

    var hasDeskArmIK: Bool {
        upperArmL != nil && lowerArmL != nil && handL != nil &&
        upperArmR != nil && lowerArmR != nil && handR != nil
    }
}

struct LegacyUvEyeMetrics {
    let valid: Bool
    let leftU: Float; let leftV: Float; let leftR: Float
    let rightU: Float; let rightV: Float; let rightR: Float
    let irisInner: SIMD3<Float>
    let irisOuter: SIMD3<Float>
}

final class NwskelAsset {
    let vertexBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexType: MTLIndexType
    let morphBuffer: MTLBuffer
    let baseColorTexture: MTLTexture // 若无贴图则提供 1x1 白色占位纹理，简化管线绑定

    let vertexCount: Int
    let indexCount: Int
    let cpuPositions: [SIMD3<Float>]
    let cpuPrimaryJoint: [UInt8]
    let cpuIndices: [UInt32]
    let materials: [KeyPetMaterial]
    let joints: [KeyPetJoint]
    let jointIndexByName: [String: Int]
    let morphNames: [String]
    let morphIndexByName: [String: Int]
    let morphAffectedCount: Int
    let morphPosScales: [Float]
    let morphNrmScales: [Float]
    let clips: [KeyPetClip]
    let clipByName: [String: KeyPetClip]
    let boundsMin: SIMD3<Float>
    let boundsMax: SIMD3<Float>
    let legacyEyeMetrics: LegacyUvEyeMetrics
    let mouthAnchorHeadLocal: SIMD3<Float>
    let skeletonHash: UInt64
    let fileBytes: Int
    let sha256Hex: String
    let hasTransparentPixels: Bool

    init(
        vertexBuffer: MTLBuffer, indexBuffer: MTLBuffer, indexType: MTLIndexType,
        morphBuffer: MTLBuffer, baseColorTexture: MTLTexture,
        vertexCount: Int, indexCount: Int,
        cpuPositions: [SIMD3<Float>], cpuPrimaryJoint: [UInt8], cpuIndices: [UInt32],
        materials: [KeyPetMaterial], joints: [KeyPetJoint],
        morphNames: [String], morphAffectedCount: Int,
        morphPosScales: [Float], morphNrmScales: [Float],
        clips: [KeyPetClip], boundsMin: SIMD3<Float>, boundsMax: SIMD3<Float>,
        legacyEyeMetrics: LegacyUvEyeMetrics, mouthAnchorHeadLocal: SIMD3<Float>,
        skeletonHash: UInt64, fileBytes: Int, sha256Hex: String,
        hasTransparentPixels: Bool = false
    ) {
        self.vertexBuffer = vertexBuffer; self.indexBuffer = indexBuffer; self.indexType = indexType
        self.morphBuffer = morphBuffer; self.baseColorTexture = baseColorTexture
        self.vertexCount = vertexCount; self.indexCount = indexCount
        self.cpuPositions = cpuPositions; self.cpuPrimaryJoint = cpuPrimaryJoint; self.cpuIndices = cpuIndices
        self.materials = materials; self.joints = joints
        var jm: [String: Int] = [:]; for (i, j) in joints.enumerated() { jm[j.name] = i }
        self.jointIndexByName = jm
        self.morphNames = morphNames
        var mm: [String: Int] = [:]; for (i, n) in morphNames.enumerated() { mm[n] = i }
        self.morphIndexByName = mm
        self.morphAffectedCount = morphAffectedCount
        self.morphPosScales = morphPosScales; self.morphNrmScales = morphNrmScales
        self.clips = clips
        var cm: [String: KeyPetClip] = [:]; for c in clips { cm[c.name] = c }
        self.clipByName = cm
        self.boundsMin = boundsMin; self.boundsMax = boundsMax
        self.legacyEyeMetrics = legacyEyeMetrics; self.mouthAnchorHeadLocal = mouthAnchorHeadLocal
        self.skeletonHash = skeletonHash; self.fileBytes = fileBytes; self.sha256Hex = sha256Hex
        self.hasTransparentPixels = hasTransparentPixels
    }

    func resolveRoles(_ cfg: RoleBonesConfig) -> RoleBoneMap {
        func find(_ name: String?) -> Int? {
            guard let n = name, !n.isEmpty else { return nil }
            return jointIndexByName[n]
        }
        return RoleBoneMap(
            hips: find(cfg.hips), spine: find(cfg.spine), chest: find(cfg.chest),
            neck: find(cfg.neck), head: find(cfg.head),
            upperArmL: find(cfg.upperArmL), lowerArmL: find(cfg.lowerArmL), handL: find(cfg.handL),
            upperArmR: find(cfg.upperArmR), lowerArmR: find(cfg.lowerArmR), handR: find(cfg.handR),
            thighL: find(cfg.thighL), kneeL: find(cfg.kneeL), ankleL: find(cfg.ankleL), footL: find(cfg.footL),
            thighR: find(cfg.thighR), kneeR: find(cfg.kneeR), ankleR: find(cfg.ankleR), footR: find(cfg.footR),
            eyeL: find(cfg.eyeL), eyeR: find(cfg.eyeR),
            earL: find(cfg.earL), earR: find(cfg.earR),
            bellyJiggle: find(cfg.bellyJiggle), hipSquash: find(cfg.hipSquash), headSquash: find(cfg.headSquash),
            tail: (cfg.tail ?? []).compactMap { find($0) }
        )
    }
}

final class NwpropAsset {
    let id: String
    let displayName: String
    let slot: AccessorySlotId
    let vertexBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let vertexCount: Int
    let indexCount: Int
    let materials: [KeyPetMaterial]
    let boundsMin: SIMD3<Float>
    let boundsMax: SIMD3<Float>

    init(id: String, displayName: String, slot: AccessorySlotId,
         vertexBuffer: MTLBuffer, indexBuffer: MTLBuffer, vertexCount: Int, indexCount: Int,
         materials: [KeyPetMaterial], boundsMin: SIMD3<Float>, boundsMax: SIMD3<Float>) {
        self.id = id; self.displayName = displayName; self.slot = slot
        self.vertexBuffer = vertexBuffer; self.indexBuffer = indexBuffer
        self.vertexCount = vertexCount; self.indexCount = indexCount
        self.materials = materials; self.boundsMin = boundsMin; self.boundsMax = boundsMax
    }
}

// ---------------- 严格边界校验加载器 ----------------
enum NwskelLoader {
    private static let magicV2: UInt32 = 0x3848574E // "NWH8"
    private static let magicProp: UInt32 = 0x3150574E // "NWP1"

    private static func fail(_ code: Int, _ msg: String) -> NSError {
        NSError(domain: "KeyPetLoader", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    private static func readCString(_ base: UnsafeRawPointer, offset: Int, maxLen: Int) -> String {
        var bytes: [UInt8] = []; bytes.reserveCapacity(maxLen)
        for i in 0..<maxLen {
            let b = base.load(fromByteOffset: offset + i, as: UInt8.self)
            if b == 0 { break }
            bytes.append(b)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func makeWhitePlaceholderTexture(device: MTLDevice) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        d.usage = [.shaderRead]
        let t = device.makeTexture(descriptor: d)!
        var px: [UInt8] = [255, 255, 255, 255]
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        return t
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func verifyManifestIntegrity(manifest: CharacterManifest, modelSha256: String) throws {
        if let expected = manifest.modelSha256, !expected.isEmpty {
            guard expected.lowercased() == modelSha256.lowercased() else {
                throw fail(90, "SHA-256 mismatch for \(manifest.id)")
            }
        }
        if let sigB64 = manifest.signatureEd25519, !sigB64.isEmpty,
           let pubB64 = manifest.publicKeyEd25519, !pubB64.isEmpty {
            guard let sig = Data(base64Encoded: sigB64),
                  let pubRaw = Data(base64Encoded: pubB64),
                  let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubRaw) else {
                throw fail(91, "Invalid Ed25519 signature encoding")
            }
            let payload = Data("\(manifest.id):\(manifest.version):\(modelSha256)".utf8)
            guard pubKey.isValidSignature(sig, for: payload) else {
                throw fail(92, "Ed25519 signature verification failed for \(manifest.id)")
            }
        }
    }

    static func loadCharacter(device: MTLDevice, url: URL, manifest: CharacterManifest? = nil) throws -> NwskelAsset {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 256, data.count <= 64 * 1024 * 1024 else {
            throw fail(1, "Invalid .nwskel size: \(data.count)")
        }
        let digest = sha256Hex(of: data)
        if let mf = manifest {
            try verifyManifestIntegrity(manifest: mf, modelSha256: digest)
        }

        return try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw fail(2, "Empty mmap") }
            func u32(_ o: Int) -> Int { Int(base.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
            func u16(_ o: Int) -> Int { Int(base.loadUnaligned(fromByteOffset: o, as: UInt16.self)) }
            func i16(_ o: Int) -> Int { Int(base.loadUnaligned(fromByteOffset: o, as: Int16.self)) }
            func f32(_ o: Int) throws -> Float {
                let v = base.loadUnaligned(fromByteOffset: o, as: Float.self)
                guard v.isFinite else { throw fail(19, "Non-finite float at \(o)") }
                return v
            }

            guard base.loadUnaligned(fromByteOffset: 0, as: UInt32.self) == magicV2,
                  base.loadUnaligned(fromByteOffset: 252, as: UInt32.self) == magicV2 else {
                throw fail(3, "Invalid NWH8 magic/endGuard")
            }
            guard u32(4) == 2 else { throw fail(5, "Unsupported NWH8 version \(u32(4))") }

            let flags = base.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            let useIndex32 = (flags & 4) != 0
            let hasLegacyUv = (flags & 8) != 0
            let isAstc4x4 = (flags & 32) != 0
            let hasTransparentFlag = (flags & 64) != 0
            let vertexCount = u32(12)
            let indexCount = u32(16)
            let materialCount = u32(20)
            let jointCount = u32(24)
            let morphTargetCount = u32(28)
            let morphAffectedCount = u32(32)
            let clipCount = u32(36)
            let texWidth = u32(40)
            let texHeight = u32(44)
            let texMipLevels = u32(48)
            let texTotalBytes = u32(52)

            guard vertexCount > 0 && vertexCount <= 131072 else { throw fail(10, "vertexCount out of bounds: \(vertexCount)") }
            guard indexCount > 0 && indexCount % 3 == 0 && indexCount <= 450000 else { throw fail(11, "indexCount invalid: \(indexCount)") }
            guard materialCount >= 1 && materialCount <= 8 else { throw fail(12, "materialCount invalid: \(materialCount)") }
            guard jointCount >= 1 && jointCount <= 64 else { throw fail(13, "jointCount invalid: \(jointCount)") }
            guard morphTargetCount >= 0 && morphTargetCount <= 8 else { throw fail(14, "morphTargetCount invalid: \(morphTargetCount)") }
            guard morphAffectedCount >= 0 && morphAffectedCount <= vertexCount else { throw fail(15, "morphAffectedCount invalid") }
            guard clipCount >= 0 && clipCount <= 64 else { throw fail(16, "clipCount invalid: \(clipCount)") }

            let bMin = SIMD3<Float>(try f32(56), try f32(60), try f32(64))
            let bMax = SIMD3<Float>(try f32(68), try f32(72), try f32(76))
            guard bMin.x <= bMax.x && bMin.y <= bMax.y && bMin.z <= bMax.z else { throw fail(17, "Invalid bounds") }

            let legEyes = LegacyUvEyeMetrics(
                valid: hasLegacyUv,
                leftU: try f32(104), leftV: try f32(108), leftR: try f32(112),
                rightU: try f32(116), rightV: try f32(120), rightR: try f32(124),
                irisInner: SIMD3<Float>(try f32(128), try f32(132), try f32(136)),
                irisOuter: SIMD3<Float>(try f32(140), try f32(144), try f32(148))
            )
            let mouthAnchor = SIMD3<Float>(try f32(152), try f32(156), try f32(160))

            let matOff = u32(164)
            let vertOff = u32(168)
            let idxOff = u32(172)
            let mMetaOff = u32(176)
            let mDeltaOff = u32(180)
            let jointOff = u32(184)
            let clipOff = u32(188)
            let texOff = u32(192)
            let totalSize = u32(196)
            let skelHash = base.loadUnaligned(fromByteOffset: 200, as: UInt64.self)
            guard totalSize == data.count else { throw fail(22, "File size mismatch \(totalSize) vs \(data.count)") }

            func checkSpan(_ off: Int, _ len: Int, _ label: String) throws {
                guard off >= 256 && len >= 0 && off <= data.count && len <= data.count - off else {
                    throw fail(23, "Section \(label) out of bounds")
                }
            }
            let matBytes = materialCount * 48
            let vertBytes = vertexCount * 48
            let idxStride = useIndex32 ? 4 : 2
            let idxBytes = indexCount * idxStride
            let mMetaBytes = morphTargetCount * 40
            let mDeltaBytes = morphAffectedCount * morphTargetCount * 12
            let jointBytes = jointCount * 144
            let clipDirBytes = clipCount * 80
            try checkSpan(matOff, matBytes, "materials")
            try checkSpan(vertOff, vertBytes, "vertices")
            try checkSpan(idxOff, idxBytes, "indices")
            try checkSpan(mMetaOff, mMetaBytes, "morphMeta")
            try checkSpan(mDeltaOff, mDeltaBytes, "morphDeltas")
            try checkSpan(jointOff, jointBytes, "joints")
            try checkSpan(clipOff, clipDirBytes, "clips")
            try checkSpan(texOff, texTotalBytes, "texture")

            // 1. 材质
            var materials: [KeyPetMaterial] = []
            for i in 0..<materialCount {
                let o = matOff + i * 48
                let nm = readCString(base, offset: o, maxLen: 24)
                let bf = SIMD4<Float>(try f32(o+24), try f32(o+28), try f32(o+32), try f32(o+36))
                let rg = clampf(try f32(o+40), 0.04, 1.0)
                let fl = base.loadUnaligned(fromByteOffset: o+44, as: UInt32.self)
                materials.append(KeyPetMaterial(name: nm, baseFactor: bf, roughness: rg, flags: fl))
            }

            // 2. 顶点校验与 CPU 轻量命中缓存
            var cpuPos: [SIMD3<Float>] = []; cpuPos.reserveCapacity(vertexCount)
            var cpuPJ: [UInt8] = []; cpuPJ.reserveCapacity(vertexCount)
            for i in 0..<vertexCount {
                let o = vertOff + i * 48
                let px = try f32(o), py = try f32(o+4), pz = try f32(o+8)
                _ = try f32(o+12); _ = try f32(o+16); _ = try f32(o+20)
                _ = try f32(o+24); _ = try f32(o+28)
                let j0 = base.load(fromByteOffset: o+36, as: UInt8.self)
                let j1 = base.load(fromByteOffset: o+37, as: UInt8.self)
                let j2 = base.load(fromByteOffset: o+38, as: UInt8.self)
                let j3 = base.load(fromByteOffset: o+39, as: UInt8.self)
                guard Int(j0) < jointCount && Int(j1) < jointCount && Int(j2) < jointCount && Int(j3) < jointCount else {
                    throw fail(24, "Vertex \(i) joint out of bounds")
                }
                let w0 = base.load(fromByteOffset: o+40, as: UInt8.self)
                let w1 = base.load(fromByteOffset: o+41, as: UInt8.self)
                let w2 = base.load(fromByteOffset: o+42, as: UInt8.self)
                let w3 = base.load(fromByteOffset: o+43, as: UInt8.self)
                guard Int(w0)+Int(w1)+Int(w2)+Int(w3) == 255 else {
                    throw fail(25, "Vertex \(i) weight sum != 255")
                }
                let mi = base.load(fromByteOffset: o+44, as: UInt8.self)
                guard Int(mi) < materialCount else { throw fail(26, "Vertex \(i) material index out of bounds") }
                cpuPos.append(SIMD3<Float>(px, py, pz))
                cpuPJ.append(j0)
            }

            // 3. 索引校验
            var cpuIdx: [UInt32] = []; cpuIdx.reserveCapacity(indexCount)
            for i in 0..<indexCount {
                let idx: UInt32 = useIndex32
                    ? base.loadUnaligned(fromByteOffset: idxOff + i*4, as: UInt32.self)
                    : UInt32(base.loadUnaligned(fromByteOffset: idxOff + i*2, as: UInt16.self))
                guard Int(idx) < vertexCount else { throw fail(27, "Index \(i) out of bounds: \(idx)") }
                cpuIdx.append(idx)
            }

            // 4. Morph 元数据
            var morphNames: [String] = []
            var posScales: [Float] = []
            var nrmScales: [Float] = []
            for t in 0..<morphTargetCount {
                let o = mMetaOff + t * 40
                morphNames.append(readCString(base, offset: o, maxLen: 32))
                posScales.append(max(1e-6, try f32(o+32)))
                nrmScales.append(max(1e-6, try f32(o+36)))
            }

            // 5. 骨骼表（强制拓扑有序）
            var joints: [KeyPetJoint] = []; joints.reserveCapacity(jointCount)
            for j in 0..<jointCount {
                let o = jointOff + j * 144
                let nm = readCString(base, offset: o, maxLen: 32)
                let parent = i16(o+32)
                if parent != -1 && (parent < 0 || parent >= j) {
                    throw fail(28, "Joint \(j) parent \(parent) not topologically sorted")
                }
                let tr = SIMD3<Float>(try f32(o+36), try f32(o+40), try f32(o+44))
                let qv = SIMD4<Float>(try f32(o+48), try f32(o+52), try f32(o+56), try f32(o+60))
                let ql = simd_length(qv); guard ql > 1e-6 else { throw fail(29, "Degenerate rest quat") }
                let sc = SIMD3<Float>(try f32(o+64), try f32(o+68), try f32(o+72))
                var cols: [SIMD4<Float>] = []
                for c in 0..<4 {
                    let co = o + 76 + c*16
                    cols.append(SIMD4<Float>(try f32(co), try f32(co+4), try f32(co+8), try f32(co+12)))
                }
                joints.append(KeyPetJoint(
                    name: nm, parentIndex: parent, restTranslation: tr,
                    restRotation: simd_quatf(vector: qv / ql), restScale: sc,
                    inverseBindMatrix: simd_float4x4(columns: (cols[0], cols[1], cols[2], cols[3]))
                ))
            }

            // 6. 稀疏动画片段
            var clips: [KeyPetClip] = []; clips.reserveCapacity(clipCount)
            for ci in 0..<clipCount {
                let o = clipOff + ci * 80
                let nm = readCString(base, offset: o, maxLen: 40)
                let dur = max(0.01, try f32(o+40))
                let fps = max(1.0, try f32(o+44))
                let fCount = u32(o+48)
                let cFlags = u32(o+52)
                let rCnt = u16(o+56), tCnt = u16(o+58), sCnt = u16(o+60), mCnt = u16(o+62)
                let thOff = u32(o+64), frOff = u32(o+68), frStride = u32(o+72)
                guard fCount >= 1 && fCount <= 3600 else { throw fail(30, "Invalid frameCount \(fCount)") }
                guard mCnt == 0 || mCnt == morphTargetCount else { throw fail(31, "morphTrackCount mismatch") }
                let minStride = rCnt*8 + tCnt*12 + sCnt*12 + mCnt*2
                guard frStride >= minStride else { throw fail(32, "frameStride too small") }
                try checkSpan(thOff, rCnt + tCnt + sCnt, "clipTrackHeader")
                try checkSpan(frOff, fCount * frStride, "clipFrames")

                var rJoints: [Int] = [], tJoints: [Int] = [], sJoints: [Int] = []
                var cur = thOff
                for _ in 0..<rCnt { let ji = Int(base.load(fromByteOffset: cur, as: UInt8.self)); guard ji < jointCount else { throw fail(33, "rJoint oob") }; rJoints.append(ji); cur += 1 }
                for _ in 0..<tCnt { let ji = Int(base.load(fromByteOffset: cur, as: UInt8.self)); guard ji < jointCount else { throw fail(33, "tJoint oob") }; tJoints.append(ji); cur += 1 }
                for _ in 0..<sCnt { let ji = Int(base.load(fromByteOffset: cur, as: UInt8.self)); guard ji < jointCount else { throw fail(33, "sJoint oob") }; sJoints.append(ji); cur += 1 }

                var rFrames: [[simd_quatf]] = []; rFrames.reserveCapacity(fCount)
                var tFrames: [[SIMD3<Float>]] = []; tFrames.reserveCapacity(fCount)
                var sFrames: [[SIMD3<Float>]] = []; sFrames.reserveCapacity(fCount)
                var mFrames: [[Float]] = []; mFrames.reserveCapacity(fCount)
                let invQ: Float = 1.0 / 32767.0
                let invM: Float = 1.0 / 65535.0
                for fi in 0..<fCount {
                    var fo = frOff + fi * frStride
                    var rf: [simd_quatf] = []; rf.reserveCapacity(rCnt)
                    for _ in 0..<rCnt {
                        let qv = SIMD4<Float>(Float(i16(fo))*invQ, Float(i16(fo+2))*invQ, Float(i16(fo+4))*invQ, Float(i16(fo+6))*invQ)
                        let ql = simd_length(qv)
                        rf.append(ql > 1e-5 ? simd_quatf(vector: qv / ql) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))
                        fo += 8
                    }
                    var tf: [SIMD3<Float>] = []; tf.reserveCapacity(tCnt)
                    for _ in 0..<tCnt {
                        tf.append(SIMD3<Float>(try f32(fo), try f32(fo+4), try f32(fo+8)))
                        fo += 12
                    }
                    var sf: [SIMD3<Float>] = []; sf.reserveCapacity(sCnt)
                    for _ in 0..<sCnt {
                        sf.append(SIMD3<Float>(try f32(fo), try f32(fo+4), try f32(fo+8)))
                        fo += 12
                    }
                    var mf: [Float] = []; mf.reserveCapacity(mCnt)
                    for _ in 0..<mCnt {
                        mf.append(Float(u16(fo)) * invM)
                        fo += 2
                    }
                    rFrames.append(rf); tFrames.append(tf); sFrames.append(sf); mFrames.append(mf)
                }
                clips.append(KeyPetClip(
                    name: nm, duration: dur, frameRate: fps, frameCount: fCount,
                    looping: (cFlags & 1) != 0,
                    rotJoints: rJoints, transJoints: tJoints, scaleJoints: sJoints, morphTrackCount: mCnt,
                    rotFrames: rFrames, transFrames: tFrames, scaleFrames: sFrames, morphFrames: mFrames
                ))
            }

            // 7. 上传 GPU 缓冲与可选 mipmap 纹理
            guard let vBuf = device.makeBuffer(bytes: base.advanced(by: vertOff), length: vertBytes, options: .storageModeShared),
                  let iBuf = device.makeBuffer(bytes: base.advanced(by: idxOff), length: idxBytes, options: .storageModeShared) else {
                throw fail(40, "Failed to allocate Metal buffers")
            }
            let mBuf: MTLBuffer
            if mDeltaBytes > 0 {
                guard let mb = device.makeBuffer(bytes: base.advanced(by: mDeltaOff), length: mDeltaBytes, options: .storageModeShared) else {
                    throw fail(41, "Failed to allocate morph buffer")
                }
                mBuf = mb
            } else {
                var dummy = KeyPetMorphDelta(dx: 0, dy: 0, dz: 0, dnx: 0, dny: 0, dnz: 0)
                mBuf = device.makeBuffer(bytes: &dummy, length: MemoryLayout<KeyPetMorphDelta>.stride, options: .storageModeShared)!
            }

            let baseTex: MTLTexture
            var hasTransparentPixels = false
            if texTotalBytes > 0 && texWidth > 0 && texHeight > 0 {
                guard (texWidth & (texWidth - 1)) == 0 && (texHeight & (texHeight - 1)) == 0 && texWidth <= 2048 && texHeight <= 2048 else {
                    throw fail(42, "Invalid texture dimensions")
                }
                var expMips = 0, expBytes = 0, mw = texWidth, mh = texHeight
                if isAstc4x4 {
                    guard device.supportsFamily(.apple2) else {
                        throw fail(45, "ASTC 4x4 texture requires Apple Silicon GPU")
                    }
                    while true {
                        expMips += 1
                        let bx = (mw + 3) >> 2
                        let by = (mh + 3) >> 2
                        expBytes += bx * by * 16
                        if mw == 1 && mh == 1 { break }
                        mw = max(1, mw >> 1); mh = max(1, mh >> 1)
                    }
                    guard expMips == texMipLevels && expBytes == texTotalBytes else { throw fail(43, "ASTC mipmap chain mismatch") }
                    hasTransparentPixels = hasTransparentFlag
                    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .astc_4x4_ldr, width: texWidth, height: texHeight, mipmapped: true)
                    td.mipmapLevelCount = texMipLevels
                    td.usage = [.shaderRead]
                    guard let t = device.makeTexture(descriptor: td) else { throw fail(44, "Failed to create ASTC texture") }
                    var to = texOff; mw = texWidth; mh = texHeight
                    for lvl in 0..<texMipLevels {
                        let bx = (mw + 3) >> 2
                        let by = (mh + 3) >> 2
                        let bpr = bx * 16
                        t.replace(region: MTLRegionMake2D(0, 0, mw, mh), mipmapLevel: lvl, withBytes: base.advanced(by: to), bytesPerRow: bpr)
                        to += bpr * by
                        mw = max(1, mw >> 1); mh = max(1, mh >> 1)
                    }
                    baseTex = t
                } else {
                    while true {
                        expMips += 1; expBytes += mw * mh * 4
                        if mw == 1 && mh == 1 { break }
                        mw = max(1, mw >> 1); mh = max(1, mh >> 1)
                    }
                    guard expMips == texMipLevels && expBytes == texTotalBytes else { throw fail(43, "Mipmap chain mismatch") }
                    // 采样检查 mip0 是否含 RGBA 透明裁切像素（供暗底白边校验区分立绘与纯不透明 3D）
                    let pxPtr = base.advanced(by: texOff).assumingMemoryBound(to: UInt8.self)
                    let totalPx = texWidth * texHeight
                    let step = max(1, totalPx / 8192)
                    var pi = 0
                    while pi < totalPx {
                        if pxPtr[pi * 4 + 3] < 200 { hasTransparentPixels = true; break }
                        pi += step
                    }
                    let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: texWidth, height: texHeight, mipmapped: true)
                    td.mipmapLevelCount = texMipLevels
                    td.usage = [.shaderRead]
                    guard let t = device.makeTexture(descriptor: td) else { throw fail(44, "Failed to create texture") }
                    var to = texOff; mw = texWidth; mh = texHeight
                    for lvl in 0..<texMipLevels {
                        t.replace(region: MTLRegionMake2D(0, 0, mw, mh), mipmapLevel: lvl, withBytes: base.advanced(by: to), bytesPerRow: mw * 4)
                        to += mw * mh * 4
                        mw = max(1, mw >> 1); mh = max(1, mh >> 1)
                    }
                    baseTex = t
                }
            } else {
                baseTex = makeWhitePlaceholderTexture(device: device)
            }

            return NwskelAsset(
                vertexBuffer: vBuf, indexBuffer: iBuf, indexType: useIndex32 ? .uint32 : .uint16,
                morphBuffer: mBuf, baseColorTexture: baseTex,
                vertexCount: vertexCount, indexCount: indexCount,
                cpuPositions: cpuPos, cpuPrimaryJoint: cpuPJ, cpuIndices: cpuIdx,
                materials: materials, joints: joints,
                morphNames: morphNames, morphAffectedCount: morphAffectedCount,
                morphPosScales: posScales, morphNrmScales: nrmScales,
                clips: clips, boundsMin: bMin, boundsMax: bMax,
                legacyEyeMetrics: legEyes, mouthAnchorHeadLocal: mouthAnchor,
                skeletonHash: skelHash, fileBytes: data.count, sha256Hex: digest,
                hasTransparentPixels: hasTransparentPixels
            )
        }
    }

    static func loadProp(device: MTLDevice, url: URL, id: String, displayName: String, slot: AccessorySlotId) throws -> NwpropAsset {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 128 && data.count <= 4 * 1024 * 1024 else { throw fail(50, "Invalid .nwprop size") }
        return try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw fail(51, "Empty prop mmap") }
            guard base.loadUnaligned(fromByteOffset: 0, as: UInt32.self) == magicProp,
                  base.loadUnaligned(fromByteOffset: 124, as: UInt32.self) == magicProp else {
                throw fail(52, "Invalid NWP1 magic")
            }
            let vc = Int(base.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            let ic = Int(base.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
            let mc = Int(base.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
            guard vc > 0 && vc <= 65535 && ic > 0 && ic % 3 == 0 && mc >= 1 && mc <= 4 else {
                throw fail(53, "Invalid prop counts")
            }
            let f = { (o: Int) -> Float in base.loadUnaligned(fromByteOffset: o, as: Float.self) }
            let bMin = SIMD3<Float>(f(24), f(28), f(32))
            let bMax = SIMD3<Float>(f(36), f(40), f(44))
            let matOff = Int(base.loadUnaligned(fromByteOffset: 48, as: UInt32.self))
            let vertOff = Int(base.loadUnaligned(fromByteOffset: 52, as: UInt32.self))
            let idxOff = Int(base.loadUnaligned(fromByteOffset: 56, as: UInt32.self))
            let total = Int(base.loadUnaligned(fromByteOffset: 60, as: UInt32.self))
            guard total == data.count,
                  matOff + mc*48 <= data.count,
                  vertOff + vc*40 <= data.count,
                  idxOff + ic*2 <= data.count else { throw fail(54, "Prop bounds error") }
            var mats: [KeyPetMaterial] = []
            for i in 0..<mc {
                let o = matOff + i * 48
                mats.append(KeyPetMaterial(
                    name: readCString(base, offset: o, maxLen: 24),
                    baseFactor: SIMD4<Float>(f(o+24), f(o+28), f(o+32), f(o+36)),
                    roughness: clampf(f(o+40), 0.04, 1.0),
                    flags: base.loadUnaligned(fromByteOffset: o+44, as: UInt32.self)
                ))
            }
            for i in 0..<ic {
                let idx = Int(base.loadUnaligned(fromByteOffset: idxOff + i*2, as: UInt16.self))
                guard idx < vc else { throw fail(55, "Prop index oob") }
            }
            guard let vb = device.makeBuffer(bytes: base.advanced(by: vertOff), length: vc * 40, options: .storageModeShared),
                  let ib = device.makeBuffer(bytes: base.advanced(by: idxOff), length: ic * 2, options: .storageModeShared) else {
                throw fail(56, "Prop Metal alloc failed")
            }
            return NwpropAsset(id: id, displayName: displayName, slot: slot,
                               vertexBuffer: vb, indexBuffer: ib, vertexCount: vc, indexCount: ic,
                               materials: mats, boundsMin: bMin, boundsMax: bMax)
        }
    }

    // 扫描内置 Resources/characters/ 与外部 ~/Library/Application Support/keypet/characters/
    static func discoverCharacterPacks(bundledDir: URL?, externalDir: URL) -> [CharacterPackEntry] {
        var out: [CharacterPackEntry] = []
        var seen = Set<String>()
        func scan(_ dir: URL, isExternal: Bool) {
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for u in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where u.pathExtension == "keypet" {
                let mfUrl = u.appendingPathComponent("manifest.json")
                guard let mData = try? Data(contentsOf: mfUrl),
                      let mf = try? JSONDecoder().decode(CharacterManifest.self, from: mData) else { continue }
                let modelUrl = u.appendingPathComponent(mf.modelFile)
                guard FileManager.default.fileExists(atPath: modelUrl.path), !seen.contains(mf.id) else { continue }
                seen.insert(mf.id)
                out.append(CharacterPackEntry(id: mf.id, displayName: mf.displayName, driver: mf.driver,
                                              isExternal: isExternal, directoryURL: u, manifestURL: mfUrl,
                                              modelURL: modelUrl, manifest: mf))
            }
        }
        // 外部包优先（允许用户覆盖或放私有定制包）
        scan(externalDir, isExternal: true)
        if let b = bundledDir { scan(b, isExternal: false) }
        return out
    }
}
