import Foundation
import Metal
import simd

// 与 MSL SkinVertex 逐字节对齐（44 字节）
struct SkinVertex {
    var px: Float; var py: Float; var pz: Float
    var nx: Float; var ny: Float; var nz: Float
    var cr: Float; var cg: Float; var cb: Float
    var ao: Float
    var outlineMask: Float
}

struct SimpleVertex {
    var px: Float; var py: Float; var pz: Float
    var nx: Float; var ny: Float; var nz: Float
    var u: Float; var v: Float
}

struct KeycapVertex {
    var px: Float; var py: Float; var pz: Float
    var nx: Float; var ny: Float; var nz: Float
    var u: Float; var v: Float
    var isTop: Float
}

struct KeycapInstance {
    var modelMatrix: simd_float4x4
    var uvRect: SIMD4<Float>
    var sideColor: SIMD4<Float>
    var emissive: SIMD4<Float>
}

struct FrameUniforms {
    var viewProj: simd_float4x4
    var cameraPos: SIMD4<Float>
    var keyDir: SIMD4<Float>
    var fillDir: SIMD4<Float>
    var rimDir: SIMD4<Float>
    var time: Float
    var _pad0: Float = 0
    var _pad1: Float = 0
    var _pad2: Float = 0
}

struct SkinUniforms {
    var modelMatrix: simd_float4x4
    var shadowTint: SIMD4<Float>
    var mouthLineCol: SIMD4<Float>
    var outlineColor: SIMD4<Float>
    var mouthOpen: Float
    var mouthSmile: Float
    var isCel: Float
    var awakenGlow: Float
    var headYaw: Float
    var headPitch: Float
    var bellyJiggle: Float
    var breathe: Float
    var applyBodyDeform: Float
    var drawMouth: Float
    var outlineThickness: Float
    var _pad: Float = 0
}

struct EyeUniforms {
    var modelMatrix: simd_float4x4
    var irisOuter: SIMD4<Float>
    var irisInner: SIMD4<Float>
    var skinLid: SIMD4<Float>
    var outlineCol: SIMD4<Float>
    var gaze: SIMD2<Float>
    var fierceSlant: Float
    var sparkle: Float
    var side: Float
    var _p0: Float = 0
    var _p1: Float = 0
    var _p2: Float = 0
}

struct SimpleUniforms {
    var modelMatrix: simd_float4x4
    var baseColor: SIMD4<Float>
    var emissive: SIMD4<Float>
    var roughness: Float
    var unlit: Float
    var opacity: Float
    var _pad: Float = 0
}

struct KeycapGroupUniforms {
    var kbModelMatrix: simd_float4x4
    var keyDir: SIMD4<Float>
    var fillDir: SIMD4<Float>
}

struct AuraUniforms {
    var modelMatrix: simd_float4x4
    var time: Float
    var intensity: Float
    var tier: Float
    var _pad: Float = 0
}

// 纯 GPU 2D HUD 顶点（48 字节，与 MSL HudGeoVertex 对齐）
struct HudGeoVertex {
    var posPx: SIMD2<Float>
    var uv: SIMD2<Float>
    var color: SIMD4<Float>
    var mode: Float
    var param: Float
    var _p0: Float = 0
    var _p1: Float = 0
}

// 纯 GPU 2D HUD 精灵实例（48 字节，与 MSL HudSpriteInstance 对齐）
struct HudSpriteInstance {
    var rectPx: SIMD4<Float>
    var uvRect: SIMD4<Float>
    var alpha: Float
    var _p0: Float = 0
    var _p1: Float = 0
    var _p2: Float = 0
}

final class GpuMesh {
    let vertexBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
    let vertexCount: Int

    init(vertexBuffer: MTLBuffer, indexBuffer: MTLBuffer, vertexCount: Int, indexCount: Int) {
        self.vertexBuffer = vertexBuffer
        self.indexBuffer = indexBuffer
        self.vertexCount = vertexCount
        self.indexCount = indexCount
    }
}

struct BakedNaiwaMeshes {
    let body: GpuMesh
    let rightHand: GpuMesh
    let leftHand: GpuMesh
    let rightFoot: GpuMesh
    let leftFoot: GpuMesh
}

enum MeshLoader {
    static func loadBakedMeshes(device: MTLDevice, url: URL) throws -> BakedNaiwaMeshes {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 16 else {
            throw NSError(domain: "NaiwaMesh", code: 1, userInfo: [NSLocalizedDescriptionKey: "naiwa_meshes.bin truncated"])
        }
        return try data.withUnsafeBytes { raw -> BakedNaiwaMeshes in
            guard let base = raw.baseAddress else {
                throw NSError(domain: "NaiwaMesh", code: 2, userInfo: nil)
            }
            let magic = String(bytes: [
                raw[0], raw[1], raw[2], raw[3]
            ], encoding: .ascii)
            guard magic == "NWV5" else {
                throw NSError(domain: "NaiwaMesh", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid mesh magic"])
            }
            let version = base.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
            guard version == 1 else {
                throw NSError(domain: "NaiwaMesh", code: 31, userInfo: [NSLocalizedDescriptionKey: "Unsupported mesh version \(version)"])
            }
            var offset = 8
            let meshCount = Int(base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            offset += 8 // skip meshCount + reserved
            guard meshCount >= 5 else {
                throw NSError(domain: "NaiwaMesh", code: 4, userInfo: nil)
            }

            var meshes: [GpuMesh] = []
            meshes.reserveCapacity(5)
            for _ in 0..<5 {
                guard offset + 8 <= data.count else {
                    throw NSError(domain: "NaiwaMesh", code: 50, userInfo: [NSLocalizedDescriptionKey: "Mesh header truncated"])
                }
                let vCount = Int(base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                let iCount = Int(base.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
                offset += 8
                guard vCount > 0, iCount > 0, iCount % 3 == 0 else {
                    throw NSError(domain: "NaiwaMesh", code: 51, userInfo: [NSLocalizedDescriptionKey: "Invalid mesh counts"])
                }
                let vBytes = vCount * MemoryLayout<SkinVertex>.stride
                let iBytes = iCount * MemoryLayout<UInt32>.stride
                guard offset + vBytes + iBytes <= data.count else {
                    throw NSError(domain: "NaiwaMesh", code: 5, userInfo: nil)
                }
                let idxBase = base.advanced(by: offset + vBytes)
                for k in 0..<iCount {
                    let idxVal = Int(idxBase.loadUnaligned(fromByteOffset: k * 4, as: UInt32.self))
                    if idxVal >= vCount {
                        throw NSError(domain: "NaiwaMesh", code: 52, userInfo: [NSLocalizedDescriptionKey: "Index out of bounds"])
                    }
                }

                // Apple Silicon 统一内存直接复用 .storageModeShared 顶点缓冲，不保留重复 CPU 副本（省约 800 KB 脏页）
                guard let vBuf = device.makeBuffer(bytes: base.advanced(by: offset), length: vBytes, options: .storageModeShared),
                      let iBuf = device.makeBuffer(bytes: base.advanced(by: offset + vBytes), length: iBytes, options: .storageModeShared)
                else {
                    throw NSError(domain: "NaiwaMesh", code: 6, userInfo: nil)
                }
                offset += vBytes + iBytes
                meshes.append(GpuMesh(vertexBuffer: vBuf, indexBuffer: iBuf, vertexCount: vCount, indexCount: iCount))
            }

            return BakedNaiwaMeshes(
                body: meshes[0],
                rightHand: meshes[1],
                leftHand: meshes[2],
                rightFoot: meshes[3],
                leftFoot: meshes[4]
            )
        }
    }

    static func makePlane(device: MTLDevice, width: Float, height: Float) -> GpuMesh {
        let hw = width * 0.5
        let hh = height * 0.5
        let verts: [SimpleVertex] = [
            SimpleVertex(px: -hw, py: -hh, pz: 0, nx: 0, ny: 0, nz: 1, u: 0, v: 0),
            SimpleVertex(px:  hw, py: -hh, pz: 0, nx: 0, ny: 0, nz: 1, u: 1, v: 0),
            SimpleVertex(px:  hw, py:  hh, pz: 0, nx: 0, ny: 0, nz: 1, u: 1, v: 1),
            SimpleVertex(px: -hw, py:  hh, pz: 0, nx: 0, ny: 0, nz: 1, u: 0, v: 1),
        ]
        let idx: [UInt32] = [0, 1, 2, 0, 2, 3]
        return buildSimpleMesh(device: device, verts: verts, indices: idx)
    }

    static func makeBox(device: MTLDevice, w: Float, h: Float, d: Float) -> GpuMesh {
        let hx = w * 0.5, hy = h * 0.5, hz = d * 0.5
        var verts: [SimpleVertex] = []
        var idx: [UInt32] = []
        let faces: [(SIMD3<Float>, [SIMD3<Float>])] = [
            (SIMD3( 0,  0,  1), [SIMD3(-hx,-hy, hz), SIMD3( hx,-hy, hz), SIMD3( hx, hy, hz), SIMD3(-hx, hy, hz)]),
            (SIMD3( 0,  0, -1), [SIMD3( hx,-hy,-hz), SIMD3(-hx,-hy,-hz), SIMD3(-hx, hy,-hz), SIMD3( hx, hy,-hz)]),
            (SIMD3( 0,  1,  0), [SIMD3(-hx, hy, hz), SIMD3( hx, hy, hz), SIMD3( hx, hy,-hz), SIMD3(-hx, hy,-hz)]),
            (SIMD3( 0, -1,  0), [SIMD3(-hx,-hy,-hz), SIMD3( hx,-hy,-hz), SIMD3( hx,-hy, hz), SIMD3(-hx,-hy, hz)]),
            (SIMD3( 1,  0,  0), [SIMD3( hx,-hy, hz), SIMD3( hx,-hy,-hz), SIMD3( hx, hy,-hz), SIMD3( hx, hy, hz)]),
            (SIMD3(-1,  0,  0), [SIMD3(-hx,-hy,-hz), SIMD3(-hx,-hy, hz), SIMD3(-hx, hy, hz), SIMD3(-hx, hy,-hz)]),
        ]
        let uvs: [(Float, Float)] = [(0, 0), (1, 0), (1, 1), (0, 1)]
        for (n, pts) in faces {
            let base = UInt32(verts.count)
            for (k, p) in pts.enumerated() {
                verts.append(SimpleVertex(px: p.x, py: p.y, pz: p.z, nx: n.x, ny: n.y, nz: n.z, u: uvs[k].0, v: uvs[k].1))
            }
            idx.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
        }
        return buildSimpleMesh(device: device, verts: verts, indices: idx)
    }

    // 圆角微斜边极简悬浮桌垫网格（无桌腿，单块倒角平板，供 V7.5 融合工位渲染与精确三角命中复用）
    static func makeChamferedSlab(
        device: MTLDevice,
        width: Float,
        height: Float,
        depth: Float,
        cornerRadius: Float,
        bevelY: Float,
        bevelInset: Float,
        cornerSegs: Int = 4
    ) -> (mesh: GpuMesh, hitVerts: [SIMD3<Float>], hitIndices: [UInt32]) {
        let hx = width * 0.5
        let hy = height * 0.5
        let hz = depth * 0.5
        let cr = min(cornerRadius, min(hx, hz) * 0.45)
        let by = min(bevelY, hy * 0.45)
        let bi = min(bevelInset, cr * 0.45)

        func makeRing(rx: Float, rz: Float, rCorner: Float, y: Float) -> [SIMD3<Float>] {
            let ix = max(0, rx - rCorner)
            let iz = max(0, rz - rCorner)
            // 顺时针绕 +Y 俯视，使外法线符合 CCW 正面约定
            let corners: [(Float, Float, Float)] = [
                ( ix,  iz, 0.0),
                (-ix,  iz, .pi * 0.5),
                (-ix, -iz, .pi),
                ( ix, -iz, .pi * 1.5),
            ]
            var ring: [SIMD3<Float>] = []
            ring.reserveCapacity(4 * (cornerSegs + 1))
            for (cx, cz, a0) in corners {
                for s in 0...cornerSegs {
                    let a = a0 + (Float(s) / Float(cornerSegs)) * (.pi * 0.5)
                    let px = cx + cos(a) * rCorner
                    let pz = cz + sin(a) * rCorner
                    ring.append(SIMD3<Float>(px, y, pz))
                }
            }
            return ring
        }

        let rTopIn  = makeRing(rx: hx - bi, rz: hz - bi, rCorner: max(0.002, cr - bi), y:  hy)
        let rTopOut = makeRing(rx: hx,      rz: hz,      rCorner: cr,                 y:  hy - by)
        let rBotOut = makeRing(rx: hx,      rz: hz,      rCorner: cr,                 y: -hy + by)
        let rBotIn  = makeRing(rx: hx - bi, rz: hz - bi, rCorner: max(0.002, cr - bi), y: -hy)
        let ringN = rTopIn.count

        var verts: [SimpleVertex] = []
        var idx: [UInt32] = []
        var hitVerts: [SIMD3<Float>] = []
        var hitIdx: [UInt32] = []

        func pushTri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, nOverride: SIMD3<Float>? = nil) {
            let rawN = simd_cross(b - a, c - a)
            let n = nOverride ?? (simd_length_squared(rawN) > 1e-12 ? simd_normalize(rawN) : SIMD3<Float>(0, 1, 0))
            let base = UInt32(verts.count)
            for p in [a, b, c] {
                let u = (p.x / max(width, 1e-4)) + 0.5
                let v = (p.z / max(depth, 1e-4)) + 0.5
                verts.append(SimpleVertex(px: p.x, py: p.y, pz: p.z, nx: n.x, ny: n.y, nz: n.z, u: u, v: v))
                hitVerts.append(p)
            }
            idx.append(contentsOf: [base, base + 1, base + 2])
            hitIdx.append(contentsOf: [base, base + 1, base + 2])
        }

        // 顶面与底面扇形（顶面法线 +Y，底面法线 -Y）
        let topCenter = SIMD3<Float>(0, hy, 0)
        let botCenter = SIMD3<Float>(0, -hy, 0)
        for i in 0..<ringN {
            let j = (i + 1) % ringN
            pushTri(topCenter, rTopIn[j], rTopIn[i], nOverride: SIMD3<Float>(0, 1, 0))
            pushTri(botCenter, rBotIn[i], rBotIn[j], nOverride: SIMD3<Float>(0, -1, 0))
        }

        // 上斜边、垂直外侧壁、下斜边
        let bands: [([SIMD3<Float>], [SIMD3<Float>])] = [
            (rTopIn, rTopOut),
            (rTopOut, rBotOut),
            (rBotOut, rBotIn),
        ]
        for (upper, lower) in bands {
            for i in 0..<ringN {
                let j = (i + 1) % ringN
                let u0 = upper[i], u1 = upper[j]
                let l0 = lower[i], l1 = lower[j]
                // 保持从外部看为 CCW 正面
                pushTri(u0, u1, l0)
                pushTri(u1, l1, l0)
            }
        }

        let mesh = buildSimpleMesh(device: device, verts: verts, indices: idx)
        return (mesh, hitVerts, hitIdx)
    }

    // 梯形收口单位键帽（与 naiwaV3Stage.ts createUnitTaperedKeycapGeometry 几何完全一致）
    static func makeUnitTaperedKeycap(device: MTLDevice) -> GpuMesh {
        let hx: Float = 0.5, hy: Float = 0.5, hz: Float = 0.5
        let tx: Float = 0.40, tzBack: Float = -0.38 - 0.03, tzFront: Float = 0.38 - 0.03
        // 顶面 UV 面向观察者（y=+0.5 时 uv (0,0) 在左下前角或左上角，与 CanvasTexture 映射一致）
        let topPts = [
            SIMD3<Float>(-tx,  hy, tzFront),
            SIMD3<Float>( tx,  hy, tzFront),
            SIMD3<Float>( tx,  hy, tzBack),
            SIMD3<Float>(-tx,  hy, tzBack),
        ]
        let botPts = [
            SIMD3<Float>(-hx, -hy,  hz),
            SIMD3<Float>( hx, -hy,  hz),
            SIMD3<Float>( hx, -hy, -hz),
            SIMD3<Float>(-hx, -hy, -hz),
        ]
        var verts: [KeycapVertex] = []
        var idx: [UInt32] = []

        func addQuad(_ p0: SIMD3<Float>, _ p1: SIMD3<Float>, _ p2: SIMD3<Float>, _ p3: SIMD3<Float>, isTop: Float, flipV: Bool = false) {
            let n = simd_normalize(simd_cross(p1 - p0, p2 - p0))
            let base = UInt32(verts.count)
            let uvs: [(Float, Float)] = flipV
                ? [(0, 1), (1, 1), (1, 0), (0, 0)]
                : [(0, 0), (1, 0), (1, 1), (0, 1)]
            let pts = [p0, p1, p2, p3]
            for i in 0..<4 {
                verts.append(KeycapVertex(
                    px: pts[i].x, py: pts[i].y, pz: pts[i].z,
                    nx: n.x, ny: n.y, nz: n.z,
                    u: uvs[i].0, v: uvs[i].1,
                    isTop: isTop
                ))
            }
            idx.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
        }

        // 顶面（isTop = 1，UV 0..1 对应 CoreGraphics 自顶向下坐标系）
        addQuad(topPts[0], topPts[1], topPts[2], topPts[3], isTop: 1.0, flipV: true)
        // 底面
        addQuad(botPts[3], botPts[2], botPts[1], botPts[0], isTop: 0.0)
        // 前/右/后/左侧面
        addQuad(botPts[0], botPts[1], topPts[1], topPts[0], isTop: 0.0)
        addQuad(botPts[1], botPts[2], topPts[2], topPts[1], isTop: 0.0)
        addQuad(botPts[2], botPts[3], topPts[3], topPts[2], isTop: 0.0)
        addQuad(botPts[3], botPts[0], topPts[0], topPts[3], isTop: 0.0)

        let vBuf = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<KeycapVertex>.stride, options: .storageModeShared)!
        let iBuf = device.makeBuffer(bytes: idx, length: idx.count * MemoryLayout<UInt32>.stride, options: .storageModeShared)!
        return GpuMesh(vertexBuffer: vBuf, indexBuffer: iBuf, vertexCount: verts.count, indexCount: idx.count)
    }

    static func makeSphere(device: MTLDevice, radius: Float, widthSegs: Int = 24, heightSegs: Int = 18, thetaLength: Float = .pi) -> GpuMesh {
        var verts: [SimpleVertex] = []
        var idx: [UInt32] = []
        for iy in 0...heightSegs {
            let v = Float(iy) / Float(heightSegs)
            let theta = v * thetaLength
            let sinT = sin(theta)
            let cosT = cos(theta)
            for ix in 0...widthSegs {
                let u = Float(ix) / Float(widthSegs)
                let phi = u * Float.pi * 2.0
                let nx = -cos(phi) * sinT
                let ny = cosT
                let nz = sin(phi) * sinT
                verts.append(SimpleVertex(
                    px: nx * radius, py: ny * radius, pz: nz * radius,
                    nx: nx, ny: ny, nz: nz,
                    u: u, v: 1.0 - v
                ))
            }
        }
        let stride = widthSegs + 1
        for iy in 0..<heightSegs {
            for ix in 0..<widthSegs {
                let a = UInt32(iy * stride + ix)
                let b = a + 1
                let c = a + UInt32(stride)
                let d = c + 1
                idx.append(contentsOf: [a, c, b, b, c, d])
            }
        }
        return buildSimpleMesh(device: device, verts: verts, indices: idx)
    }

    static func makeCylinder(device: MTLDevice, rTop: Float, rBot: Float, height: Float, radSegs: Int = 20) -> GpuMesh {
        var verts: [SimpleVertex] = []
        var idx: [UInt32] = []
        let hh = height * 0.5
        let slope = (rBot - rTop) / max(height, 1e-4)
        for ix in 0...radSegs {
            let u = Float(ix) / Float(radSegs)
            let a = u * Float.pi * 2.0
            let sa = sin(a), ca = cos(a)
            let n = simd_normalize(SIMD3<Float>(sa, slope, ca))
            verts.append(SimpleVertex(px: sa * rTop, py:  hh, pz: ca * rTop, nx: n.x, ny: n.y, nz: n.z, u: u, v: 1))
            verts.append(SimpleVertex(px: sa * rBot, py: -hh, pz: ca * rBot, nx: n.x, ny: n.y, nz: n.z, u: u, v: 0))
        }
        for ix in 0..<radSegs {
            let a = UInt32(ix * 2)
            let b = a + 1
            let c = a + 2
            let d = a + 3
            idx.append(contentsOf: [a, b, c, b, d, c])
        }
        // 顶盖和底盖
        let topCenter = UInt32(verts.count)
        verts.append(SimpleVertex(px: 0, py: hh, pz: 0, nx: 0, ny: 1, nz: 0, u: 0.5, v: 0.5))
        for ix in 0...radSegs {
            let a = Float(ix) / Float(radSegs) * Float.pi * 2.0
            verts.append(SimpleVertex(px: sin(a) * rTop, py: hh, pz: cos(a) * rTop, nx: 0, ny: 1, nz: 0, u: 0.5, v: 0.5))
        }
        for ix in 0..<radSegs {
            idx.append(contentsOf: [topCenter, topCenter + 1 + UInt32(ix), topCenter + 2 + UInt32(ix)])
        }
        return buildSimpleMesh(device: device, verts: verts, indices: idx)
    }

    static func makeRingXZ(device: MTLDevice, innerR: Float, outerR: Float, segs: Int = 24) -> GpuMesh {
        var verts: [SimpleVertex] = []
        var idx: [UInt32] = []
        for i in 0...segs {
            let u = Float(i) / Float(segs)
            let a = u * Float.pi * 2.0
            let ca = cos(a), sa = sin(a)
            verts.append(SimpleVertex(px: ca * innerR, py: 0, pz: sa * innerR, nx: 0, ny: 1, nz: 0, u: u, v: 0))
            verts.append(SimpleVertex(px: ca * outerR, py: 0, pz: sa * outerR, nx: 0, ny: 1, nz: 0, u: u, v: 1))
        }
        for i in 0..<segs {
            let a = UInt32(i * 2)
            let b = a + 1
            let c = a + 2
            let d = a + 3
            idx.append(contentsOf: [a, c, b, b, c, d])
        }
        return buildSimpleMesh(device: device, verts: verts, indices: idx)
    }

    // 笑眼弯弧管（对应 happyArc TubeGeometry）
    static func makeHappyArcTube(device: MTLDevice) -> GpuMesh {
        let p0 = SIMD3<Float>(-0.046, -0.004, 0.054)
        let p1 = SIMD3<Float>(0.0, 0.028, 0.060)
        let p2 = SIMD3<Float>(0.046, -0.004, 0.054)
        let segs = 12
        let rad = 6
        let r: Float = 0.0068
        var pts: [SIMD3<Float>] = []
        for i in 0...segs {
            let t = Float(i) / Float(segs)
            let m = 1.0 - t
            pts.append(m * m * p0 + 2 * m * t * p1 + t * t * p2)
        }
        var verts: [SimpleVertex] = []
        var idx: [UInt32] = []
        for i in 0...segs {
            let T = simd_normalize(pts[min(segs, i + 1)] - pts[max(0, i - 1)])
            let up = SIMD3<Float>(0, 0, 1)
            let N = simd_normalize(simd_cross(T, up))
            let B = simd_normalize(simd_cross(T, N))
            for j in 0..<rad {
                let a = Float(j) / Float(rad) * Float.pi * 2.0
                let n = N * cos(a) + B * sin(a)
                let p = pts[i] + n * r
                verts.append(SimpleVertex(px: p.x, py: p.y, pz: p.z, nx: n.x, ny: n.y, nz: n.z, u: Float(i) / Float(segs), v: Float(j) / Float(rad)))
            }
        }
        for i in 0..<segs {
            for j in 0..<rad {
                let a = UInt32(i * rad + j)
                let b = UInt32(i * rad + ((j + 1) % rad))
                let c = a + UInt32(rad)
                let d = b + UInt32(rad)
                idx.append(contentsOf: [a, b, c, b, d, c])
            }
        }
        return buildSimpleMesh(device: device, verts: verts, indices: idx)
    }

    static func buildSimpleMesh(device: MTLDevice, verts: [SimpleVertex], indices: [UInt32]) -> GpuMesh {
        let vBuf = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<SimpleVertex>.stride, options: .storageModeShared)!
        let iBuf = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt32>.stride, options: .storageModeShared)!
        return GpuMesh(vertexBuffer: vBuf, indexBuffer: iBuf, vertexCount: verts.count, indexCount: indices.count)
    }
}

// ---------------- 右手系 3D 矩阵工具（Metal 深度 0..1） ----------------
func mat4Identity() -> simd_float4x4 { matrix_identity_float4x4 }

func mat4Translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
    var m = matrix_identity_float4x4
    m.columns.3 = SIMD4<Float>(x, y, z, 1)
    return m
}

func mat4Translation(_ v: SIMD3<Float>) -> simd_float4x4 {
    mat4Translation(v.x, v.y, v.z)
}

func mat4Scale(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
    simd_float4x4(diagonal: SIMD4<Float>(x, y, z, 1))
}

func mat4RotationX(_ rad: Float) -> simd_float4x4 {
    let c = cos(rad), s = sin(rad)
    return simd_float4x4(columns: (
        SIMD4(1, 0, 0, 0),
        SIMD4(0, c, s, 0),
        SIMD4(0, -s, c, 0),
        SIMD4(0, 0, 0, 1)
    ))
}

func mat4RotationY(_ rad: Float) -> simd_float4x4 {
    let c = cos(rad), s = sin(rad)
    return simd_float4x4(columns: (
        SIMD4(c, 0, -s, 0),
        SIMD4(0, 1, 0, 0),
        SIMD4(s, 0, c, 0),
        SIMD4(0, 0, 0, 1)
    ))
}

func mat4RotationZ(_ rad: Float) -> simd_float4x4 {
    let c = cos(rad), s = sin(rad)
    return simd_float4x4(columns: (
        SIMD4(c, s, 0, 0),
        SIMD4(-s, c, 0, 0),
        SIMD4(0, 0, 1, 0),
        SIMD4(0, 0, 0, 1)
    ))
}

// 右手透视投影（-Z 向前，映射到 Metal NDC Z ∈ [0, 1]）
func mat4PerspectiveRH(fovyRad: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
    let yScale = 1.0 / tan(fovyRad * 0.5)
    let xScale = yScale / max(aspect, 0.01)
    let zRange = far - near
    let zScale = -far / zRange
    let wzScale = -(far * near) / zRange
    return simd_float4x4(columns: (
        SIMD4(xScale, 0, 0, 0),
        SIMD4(0, yScale, 0, 0),
        SIMD4(0, 0, zScale, -1),
        SIMD4(0, 0, wzScale, 0)
    ))
}

func mat4LookAtRH(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
    let zAxis = simd_normalize(eye - target)
    let xAxis = simd_normalize(simd_cross(up, zAxis))
    let yAxis = simd_cross(zAxis, xAxis)
    return simd_float4x4(columns: (
        SIMD4(xAxis.x, yAxis.x, zAxis.x, 0),
        SIMD4(xAxis.y, yAxis.y, zAxis.y, 0),
        SIMD4(xAxis.z, yAxis.z, zAxis.z, 0),
        SIMD4(-simd_dot(xAxis, eye), -simd_dot(yAxis, eye), -simd_dot(zAxis, eye), 1)
    ))
}

// 与 Three.js Matrix4.lookAt(eye, target, up) 一致：+Z 轴指向 (eye - target)
func mat4ThreeLookAt(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
    var z = eye - target
    if simd_length_squared(z) < 1e-8 { z = SIMD3<Float>(0, 0, 1) } else { z = simd_normalize(z) }
    var x = simd_cross(up, z)
    if simd_length_squared(x) < 1e-8 {
        if abs(up.z) > 0.99 { z.x += 0.0001 } else { z.z += 0.0001 }
        z = simd_normalize(z)
        x = simd_cross(up, z)
    }
    x = simd_normalize(x)
    let y = simd_cross(z, x)
    return simd_float4x4(columns: (
        SIMD4(x.x, x.y, x.z, 0),
        SIMD4(y.x, y.y, y.z, 0),
        SIMD4(z.x, z.y, z.z, 0),
        SIMD4(0, 0, 0, 1)
    ))
}

@inline(__always)
func clampf(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
    v < lo ? lo : (v > hi ? hi : v)
}

@inline(__always)
func smoothstepf(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
    let t = clampf((x - e0) / (e1 - e0), 0, 1)
    return t * t * (3 - 2 * t)
}

@inline(__always)
func mixf(_ a: Float, _ b: Float, _ t: Float) -> Float {
    a + (b - a) * t
}
