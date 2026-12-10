import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import simd

// KeyPet 自动化 Edge-Case 几何与绑骨穿模校验器（--validate-rig / --edge-sheet）
// 覆盖：全 68 物理键位遍历、极端同侧多键和弦（如 A+Win+Ctrl）、鼠标+按键并发、四角极限光标注视、
// LV.3 觉醒脉动、全动画片段逐帧扫描、2.5D 剪纸层序严格不变量、手部-键盘底板防穿通、视口裁边检查。

struct RigValidationIssue: CustomStringConvertible {
    let scenario: String
    let code: String
    let detail: String
    var description: String { "[\(code)] \(scenario): \(detail)" }
}

struct RigValidationReport {
    let packId: String
    let checkedPoses: Int
    let propsChecked: Int
    let maxArmStretch: Float
    let maxLimbPenetrationMm: Float?
    let minHeadCoatGapMm: Float?
    let minCoatPantsGapMm: Float?
    let minHandAbovePlateMm: Float?
    let maxRelativeHeadTiltDeg: Float?
    let maxJointStepDeg: Float?
    let minCutoutLimbRatio: Float?
    let minObliqueLimbRatio: Float?
    let darkHaloPct: Float?
    let maxViewportBorderPx: Int
    let issues: [RigValidationIssue]
    var passed: Bool { issues.isEmpty }
}

enum RigValidator {
    private static let reverseKeycode: [String: UInt16] = {
        var map: [String: UInt16] = [:]
        for (kc, id) in MAC_KEYCODE_TO_NAIWA {
            if map[id] == nil { map[id] = kc }
        }
        return map
    }()

    // 量化 10mm x 10mm 2D 网格键（用于快速检测 2.5D 剪纸层在同 XY 投影列的严格 Z 层序）
    private static func cellKey(_ x: Float, _ y: Float, step: Float = 0.010) -> Int64 {
        let ix = Int64(floor(x / step)) + 50000
        let iy = Int64(floor(y / step)) + 50000
        return (ix << 20) | (iy & 0xFFFFF)
    }

    // 点到三角形最短距离（用于精确度量 3D 非相邻骨骼穿透深度）
    @inline(__always)
    private static func pointTriDistSq(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Float {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = simd_dot(ab, ap), d2 = simd_dot(ac, ap)
        if d1 <= 0 && d2 <= 0 { return simd_length_squared(ap) }
        let bp = p - b
        let d3 = simd_dot(ab, bp), d4 = simd_dot(ac, bp)
        if d3 >= 0 && d4 <= d3 { return simd_length_squared(bp) }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0 && d1 >= 0 && d3 <= 0 {
            let v = d1 / max(1e-8, d1 - d3)
            return simd_length_squared(p - (a + v * ab))
        }
        let cp = p - c
        let d5 = simd_dot(ab, cp), d6 = simd_dot(ac, cp)
        if d6 >= 0 && d5 <= d6 { return simd_length_squared(cp) }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0 && d2 >= 0 && d6 <= 0 {
            let w = d2 / max(1e-8, d2 - d6)
            return simd_length_squared(p - (a + w * ac))
        }
        let va = d3 * d6 - d5 * d4
        if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
            let w = (d4 - d3) / max(1e-8, (d4 - d3) + (d5 - d6))
            return simd_length_squared(p - (b + w * (c - b)))
        }
        let denom = 1.0 / max(1e-8, va + vb + vc)
        let v = vb * denom, w = vc * denom
        return simd_length_squared(p - (a + ab * v + ac * w))
    }

    // +Z 方向射线-三角形相交奇偶计数（Möller-Trumbore 特化版，闭合网格内点判定）
    @inline(__always)
    private static func rayPlusZHitsTri(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Bool {
        let minX = min(a.x, min(b.x, c.x)), maxX = max(a.x, max(b.x, c.x))
        if p.x < minX || p.x > maxX { return false }
        let minY = min(a.y, min(b.y, c.y)), maxY = max(a.y, max(b.y, c.y))
        if p.y < minY || p.y > maxY { return false }
        let maxZ = max(a.z, max(b.z, c.z))
        if maxZ <= p.z + 1e-4 { return false }
        // 轻微偏置避免射线恰好穿过共享边/顶点
        let px = p.x + 1.37e-5, py = p.y + 2.11e-5
        let e1x = b.x - a.x, e1y = b.y - a.y, e1z = b.z - a.z
        let e2x = c.x - a.x, e2y = c.y - a.y, e2z = c.z - a.z
        let det = e1x * e2y - e1y * e2x
        if abs(det) < 1e-9 { return false }
        let invD = 1.0 / det
        let tx = px - a.x, ty = py - a.y
        let u = (tx * e2y - ty * e2x) * invD
        if u < 0 || u > 1 { return false }
        let v = (e1x * ty - e1y * tx) * invD
        if v < 0 || (u + v) > 1 { return false }
        let zHit = a.z + u * e1z + v * e2z
        return zHit > p.z + 1e-4
    }

    static func validate(renderer: MetalRenderer, starterProps: [AccessorySlotId: NwpropAsset] = [:]) -> RigValidationReport {
        let stage = renderer.stage
        let asset = stage.asset
        let manifest = stage.manifest
        let roles = stage.roles
        let isFlatCutout = (manifest.posture.flatPaperShading == true)
        let isDesk = (manifest.driver == .deskTyper) && manifest.desk.enabled

        var issues: [RigValidationIssue] = []
        var checkedPoses = 0
        var propsChecked = 0
        var maxArmStretch: Float = 1.0
        var maxLimbPen: Float? = nil
        var minHeadCoatGap: Float? = nil
        var minCoatPantsGap: Float? = nil
        var minHandAbovePlate: Float? = nil
        var maxRelHeadTiltDeg: Float? = nil
        var maxJointStepDeg: Float? = nil
        var minCutoutLimbRatio: Float? = nil
        var minObliqueLimbRatio: Float? = nil
        var darkHaloPct: Float? = nil
        var maxBorderPx = 0

        // 直接零拷贝读取 .storageModeShared 顶点与 Morph 缓冲，精确复现 GPU 4 骨加权软蒙皮 + 稀疏 Morph 位移
        let vPtr = asset.vertexBuffer.contents().assumingMemoryBound(to: KeyPetVertex.self)
        let mPtr = asset.morphBuffer.contents().assumingMemoryBound(to: KeyPetMorphDelta.self)
        let mTargetCnt = asset.morphNames.count
        let mAffCnt = asset.morphAffectedCount
        let mPosScales = asset.morphPosScales
        let invI16: Float = 1.0 / 32767.0
        let invU8: Float = 1.0 / 255.0

        // 预先按静态局部位置分类 2.5D 剪纸正面顶点（排除背面 -Z、侧壁与藏在头内的未激活 Morph 卡片）
        var coatFrontVerts: [Int] = []
        var headFrontVerts: [Int] = []
        var pantsFrontVerts: [Int] = []
        var headRestMinZ: Float = .greatestFiniteMagnitude
        var coatJointSet = Set<Int>()
        if let si = roles.spine { coatJointSet.insert(si) }
        if let ci = roles.chest { coatJointSet.insert(ci) }
        let headIdx = roles.head
        let hipsIdx = roles.hips
        var eyeJointSet = Set<Int>()
        if let el = roles.eyeL { eyeJointSet.insert(el) }
        if let er = roles.eyeR { eyeJointSet.insert(er) }

        if isFlatCutout {
            // 先求各层静态最大 +Z，仅取该层正面主表皮（>= maxZ - 0.004）
            var maxCoatZ: Float = -1e9
            var maxPantsZ: Float = -1e9
            var maxHeadZ: Float = -1e9
            for i in 0..<asset.vertexCount {
                let pj = Int(asset.cpuPrimaryJoint[i])
                let z = asset.cpuPositions[i].z
                if coatJointSet.contains(pj) { maxCoatZ = max(maxCoatZ, z) }
                if pj == hipsIdx { maxPantsZ = max(maxPantsZ, z) }
                if pj == headIdx { maxHeadZ = max(maxHeadZ, z) }
            }
            for i in 0..<asset.vertexCount {
                let pj = Int(asset.cpuPrimaryJoint[i])
                let p = asset.cpuPositions[i]
                if coatJointSet.contains(pj) && p.z >= maxCoatZ - 0.0025 {
                    coatFrontVerts.append(i)
                } else if pj == hipsIdx && p.z >= maxPantsZ - 0.0025 {
                    pantsFrontVerts.append(i)
                } else if pj == headIdx && p.z >= 0.012 && p.z <= maxHeadZ {
                    // 仅主脸/帽正面（排除藏在 z<=0 的未弹出 Morph 卡与背面 -Z）
                    headFrontVerts.append(i)
                    headRestMinZ = min(headRestMinZ, p.z)
                }
            }
        }

        // 预收集 3D 非相邻骨骼穿透扫描集合（躯干+头闭合三角 vs 前臂/手采样点；尾巴/耳朵 vs 键盘/桌垫）
        var torsoHeadTris: [(Int, Int, Int)] = []
        var limbSampleVerts: [Int] = []
        var secondaryVerts: [Int] = []
        var headAllVerts: [Int] = []
        if let hi = headIdx {
            for i in 0..<asset.vertexCount where Int(asset.cpuPrimaryJoint[i]) == hi {
                headAllVerts.append(i)
            }
        }
        var torsoHeadJoints = Set<Int>()
        if let si = roles.spine { torsoHeadJoints.insert(si) }
        if let ci = roles.chest { torsoHeadJoints.insert(ci) }
        if let bi = roles.bellyJiggle { torsoHeadJoints.insert(bi) }
        if let ni = roles.neck { torsoHeadJoints.insert(ni) }
        if let hi = headIdx { torsoHeadJoints.insert(hi) }
        var handJointSetL = Set<Int>()
        var handJointSetR = Set<Int>()
        if let hl = roles.handL {
            handJointSetL.insert(hl)
            for (ji, j) in asset.joints.enumerated() where j.parentIndex == hl { handJointSetL.insert(ji) }
        }
        if let hr = roles.handR {
            handJointSetR.insert(hr)
            for (ji, j) in asset.joints.enumerated() where j.parentIndex == hr { handJointSetR.insert(ji) }
        }
        var distalArmJoints = Set<Int>()
        if let ll = roles.lowerArmL { distalArmJoints.insert(ll) }
        distalArmJoints.formUnion(handJointSetL)
        if let lr = roles.lowerArmR { distalArmJoints.insert(lr) }
        distalArmJoints.formUnion(handJointSetR)
        var secJoints = Set<Int>(roles.tail)
        if let el = roles.earL { secJoints.insert(el) }
        if let er = roles.earR { secJoints.insert(er) }

        if !isFlatCutout && !torsoHeadJoints.isEmpty && !distalArmJoints.isEmpty {
            let triCount = asset.cpuIndices.count / 3
            torsoHeadTris.reserveCapacity(triCount / 2)
            for ti in 0..<triCount {
                let i0 = Int(asset.cpuIndices[ti * 3])
                let i1 = Int(asset.cpuIndices[ti * 3 + 1])
                let i2 = Int(asset.cpuIndices[ti * 3 + 2])
                if torsoHeadJoints.contains(Int(asset.cpuPrimaryJoint[i0])) &&
                   torsoHeadJoints.contains(Int(asset.cpuPrimaryJoint[i1])) &&
                   torsoHeadJoints.contains(Int(asset.cpuPrimaryJoint[i2])) {
                    torsoHeadTris.append((i0, i1, i2))
                }
            }
            var rawLimb: [Int] = []
            for i in 0..<asset.vertexCount where distalArmJoints.contains(Int(asset.cpuPrimaryJoint[i])) {
                rawLimb.append(i)
            }
            let strideStep = max(1, rawLimb.count / 160)
            for k in stride(from: 0, to: rawLimb.count, by: strideStep) { limbSampleVerts.append(rawLimb[k]) }
        }
        if !secJoints.isEmpty {
            var rawSec: [Int] = []
            for i in 0..<asset.vertexCount where secJoints.contains(Int(asset.cpuPrimaryJoint[i])) { rawSec.append(i) }
            let st = max(1, rawSec.count / 96)
            for k in stride(from: 0, to: rawSec.count, by: st) { secondaryVerts.append(rawSec[k]) }
        }

        // 记录每种错误码最多输出前 2 条最严重样本，避免日志刷屏但确保必报
        var seenCodeCounts: [String: Int] = [:]
        func report(_ scenario: String, _ code: String, _ detail: String) {
            let n = seenCodeCounts[code, default: 0]
            if n < 3 {
                issues.append(RigValidationIssue(scenario: scenario, code: code, detail: detail))
            }
            seenCodeCounts[code] = n + 1
        }

        @inline(__always)
        func xform(_ m: simd_float4x4, _ p: SIMD3<Float>) -> SIMD3<Float> {
            let v = m * SIMD4<Float>(p.x, p.y, p.z, 1)
            return SIMD3<Float>(v.x, v.y, v.z)
        }

        // 仅求值稀疏 Morph 后的局部位置（用于识别 2.5D 离散弹出式 Morph 主动退缩隐藏至 z<=0 的卡片）
        @inline(__always)
        func evalMorphedLocal(_ vi: Int, _ morphs: [Float]) -> SIMD3<Float> {
            let v = vPtr[vi]
            var bp = SIMD3<Float>(v.px, v.py, v.pz)
            if vi < mAffCnt && mTargetCnt > 0 {
                let baseM = vi * mTargetCnt
                let cnt = min(mTargetCnt, morphs.count)
                for t in 0..<cnt {
                    let mw = morphs[t]
                    if abs(mw) > 1e-4 {
                        let d = mPtr[baseM + t]
                        let sc = mPosScales[t] * mw * invI16
                        bp.x += Float(d.dx) * sc
                        bp.y += Float(d.dy) * sc
                        bp.z += Float(d.dz) * sc
                    }
                }
            }
            return bp
        }

        // GPU 同源 4 骨加权软蒙皮 + 稀疏 Morph 顶点位移求值（0 额外内存拷贝）
        @inline(__always)
        func evalSkinned(_ vi: Int, _ skins: [simd_float4x4], _ morphs: [Float]) -> SIMD3<Float> {
            let v = vPtr[vi]
            let bp = evalMorphedLocal(vi, morphs)
            if v.w0 == 255 {
                return xform(skins[Int(v.j0)], bp)
            }
            var acc = SIMD3<Float>.zero
            if v.w0 > 0 { acc += xform(skins[Int(v.j0)], bp) * (Float(v.w0) * invU8) }
            if v.w1 > 0 { acc += xform(skins[Int(v.j1)], bp) * (Float(v.w1) * invU8) }
            if v.w2 > 0 { acc += xform(skins[Int(v.j2)], bp) * (Float(v.w2) * invU8) }
            if v.w3 > 0 { acc += xform(skins[Int(v.j3)], bp) * (Float(v.w3) * invU8) }
            return acc
        }

        // 预收集 2.5D 剪纸前臂顶点与手部顶点（用于投影宽度骤缩与键盘底缘探出检查）
        var foreVertsL: [Int] = [], foreVertsR: [Int] = []
        var handVertsL: [Int] = [], handVertsR: [Int] = []
        if isDesk {
            for i in 0..<asset.vertexCount {
                let pj = Int(asset.cpuPrimaryJoint[i])
                if pj == roles.lowerArmL { foreVertsL.append(i) }
                else if pj == roles.lowerArmR { foreVertsR.append(i) }
                else if handJointSetL.contains(pj) { handVertsL.append(i) }
                else if handJointSetR.contains(pj) { handVertsR.append(i) }
            }
        }
        // 为 3D 躯干+头闭合网格建立去重顶点缓存，加速 4 骨软蒙皮扫描
        var torsoUniqueVerts: [Int] = []
        var torsoVertPos = [SIMD3<Float>](repeating: .zero, count: torsoHeadTris.isEmpty ? 0 : asset.vertexCount)
        if !torsoHeadTris.isEmpty {
            var seen = [Bool](repeating: false, count: asset.vertexCount)
            for (i0, i1, i2) in torsoHeadTris {
                if !seen[i0] { seen[i0] = true; torsoUniqueVerts.append(i0) }
                if !seen[i1] { seen[i1] = true; torsoUniqueVerts.append(i1) }
                if !seen[i2] { seen[i2] = true; torsoUniqueVerts.append(i2) }
            }
        }

        func measureLimbScreenWidthPx(verts: [Int], p0World: SIMD3<Float>, p1World: SIMD3<Float>, charM: simd_float4x4, skins: [simd_float4x4], morphs: [Float], vp: simd_float4x4) -> (widthPx: Float, lenPx: Float)? {
            guard !verts.isEmpty else { return nil }
            let sw: Float = 400.0, sh: Float = 440.0
            func proj2D(_ w: SIMD3<Float>) -> SIMD2<Float>? {
                let c = vp * SIMD4<Float>(w.x, w.y, w.z, 1)
                guard c.w > 1e-4 else { return nil }
                return SIMD2<Float>((c.x / c.w * 0.5 + 0.5) * sw, (0.5 - c.y / c.w * 0.5) * sh)
            }
            guard let a2 = proj2D(p0World), let b2 = proj2D(p1World) else { return nil }
            let dv = b2 - a2
            let ln = simd_length(dv)
            guard ln > 1.0 else { return (0, ln) }
            let perp = SIMD2<Float>(-dv.y / ln, dv.x / ln)
            var minP: Float = 1e9, maxP: Float = -1e9
            let strideStep = max(1, verts.count / 96)
            for k in stride(from: 0, to: verts.count, by: strideStep) {
                let pm = evalSkinned(verts[k], skins, morphs)
                if let q = proj2D(xform(charM, pm)) {
                    let t = simd_dot(q - a2, perp)
                    if t < minP { minP = t }
                    if t > maxP { maxP = t }
                }
            }
            return minP < maxP ? (maxP - minP, ln) : nil
        }

        // 基准静息姿态下的 2.5D 前臂屏幕横向宽度（含正视与 ±3/4 斜角英雄相机，防卡片在斜角侧翻成细线漏报）
        var restForeWidthL: Float? = nil
        var restForeWidthR: Float? = nil
        var obliqueVPs: [(String, simd_float4x4)] = []
        if isFlatCutout && isDesk {
            let pst = manifest.posture
            let sp = SIMD3<Float>(pst.cameraSeatedPos[0], pst.cameraSeatedPos[1], pst.cameraSeatedPos[2])
            let st = SIMD3<Float>(pst.cameraSeatedTarget[0], pst.cameraSeatedTarget[1], pst.cameraSeatedTarget[2])
            let dist = simd_length(sp - st)
            let proj = mat4PerspectiveRH(fovyRad: pst.cameraFovDeg * .pi / 180.0, aspect: 400.0 / 440.0, near: 0.05, far: 30.0)
            for (tag, sgn) in [("3/4R", Float(1.0)), ("3/4L", Float(-1.0))] {
                let eye = st + SIMD3<Float>(sgn * dist * 0.56, sp.y - st.y + 0.05, dist * 0.80)
                obliqueVPs.append((tag, proj * mat4LookAtRH(eye: eye, target: st, up: SIMD3<Float>(0, 1, 0))))
            }
            stage.updateCamera(aspect: 400.0 / 440.0, viewportPx: SIMD2(400, 440))
            stage.applyPoseSnapshot(seated: true, privacy: false)
            let cm = stage.characterModelMatrix()
            let ws = stage.jointWorldMatrices
            let sk = stage.skinMatrices
            let mw = stage.currentMorphWeights
            if let lL = roles.lowerArmL, let hL = roles.handL {
                let p0 = xform(cm, SIMD3(ws[lL].columns.3.x, ws[lL].columns.3.y, ws[lL].columns.3.z))
                let p1 = xform(cm, SIMD3(ws[hL].columns.3.x, ws[hL].columns.3.y, ws[hL].columns.3.z))
                if let m = measureLimbScreenWidthPx(verts: foreVertsL, p0World: p0, p1World: p1, charM: cm, skins: sk, morphs: mw, vp: stage.viewProj), m.widthPx > 6.0 {
                    restForeWidthL = m.widthPx
                }
            }
            if let lR = roles.lowerArmR, let hR = roles.handR {
                let p0 = xform(cm, SIMD3(ws[lR].columns.3.x, ws[lR].columns.3.y, ws[lR].columns.3.z))
                let p1 = xform(cm, SIMD3(ws[hR].columns.3.x, ws[hR].columns.3.y, ws[hR].columns.3.z))
                if let m = measureLimbScreenWidthPx(verts: foreVertsR, p0World: p0, p1World: p1, charM: cm, skins: sk, morphs: mw, vp: stage.viewProj), m.widthPx > 6.0 {
                    restForeWidthR = m.widthPx
                }
            }
        }

        func inspectCurrentPose(_ label: String, checkDeskClearance: Bool, checkPantsLateral: Bool = false, checkSeatedHandUnderDesk: Bool = false) {
            checkedPoses += 1
            let skins = stage.skinMatrices
            let worlds = stage.jointWorldMatrices
            let morphs = stage.currentMorphWeights

            // 1. 有限性检查（零 NaN / Inf）
            for (ji, m) in skins.enumerated() {
                for c in 0..<4 {
                    let col = m[c]
                    if !col.x.isFinite || !col.y.isFinite || !col.z.isFinite || !col.w.isFinite {
                        report(label, "NON_FINITE_SKIN", "joint[\(ji)] has NaN/Inf")
                        return
                    }
                }
            }
            for (mi, w) in stage.currentMorphWeights.enumerated() {
                if !w.isFinite || w < -0.01 || w > 1.01 {
                    report(label, "INVALID_MORPH_WEIGHT", "morph[\(mi)]=\(w)")
                }
            }

            // 2. 手臂 IK 伸长上限检查（<= 1.26x，防止过度拉断）
            if isDesk,
               let uL = roles.upperArmL, let hL = roles.handL,
               let uR = roles.upperArmR, let hR = roles.handR {
                let pShL = SIMD3<Float>(worlds[uL].columns.3.x, worlds[uL].columns.3.y, worlds[uL].columns.3.z)
                let pHaL = SIMD3<Float>(worlds[hL].columns.3.x, worlds[hL].columns.3.y, worlds[hL].columns.3.z)
                let rL = simd_length(pHaL - pShL) / max(0.05, stage.armL1 + stage.armL2)
                let pShR = SIMD3<Float>(worlds[uR].columns.3.x, worlds[uR].columns.3.y, worlds[uR].columns.3.z)
                let pHaR = SIMD3<Float>(worlds[hR].columns.3.x, worlds[hR].columns.3.y, worlds[hR].columns.3.z)
                let rR = simd_length(pHaR - pShR) / max(0.05, stage.armR1 + stage.armR2)
                let rMax = max(rL, rR)
                maxArmStretch = max(maxArmStretch, rMax)
                if rMax > 1.26 {
                    report(label, "ARM_OVER_STRETCH", String(format: "stretch=%.2fx (>1.26x)", rMax))
                }

                // 3. 手腕/手套相对键盘定位板防穿通检查
                if checkDeskClearance && stage.trayBlend > 0.9 && !stage.privacyMode {
                    let charM = stage.characterModelMatrix()
                    let trayInv = stage.deskRig.trayWorldMatrix(trayBlend: stage.trayBlend).inverse
                    let plateY = stage.deskRig.metrics.plateLocalY
                    for (sideName, hIdx) in [("L", hL), ("R", hR)] {
                        let hw = xform(charM, SIMD3<Float>(worlds[hIdx].columns.3.x, worlds[hIdx].columns.3.y, worlds[hIdx].columns.3.z))
                        let hl = xform(trayInv, hw)
                        // 仅当手在键盘/桌垫水平投影范围内时检查底板净空
                        let m = stage.deskRig.metrics
                        let overKb = abs(hl.x - m.kbCenterX) <= m.kbFrameW * 0.52 && abs(hl.z - m.kbCenterZ) <= m.kbFrameD * 0.54
                        let overPad = abs(hl.x - m.padCenterX) <= m.padW * 0.55 && abs(hl.z - m.padCenterZ) <= m.padD * 0.55
                        if overKb {
                            let gap = hl.y - plateY
                            minHandAbovePlate = min(minHandAbovePlate ?? gap, gap)
                            if gap < 0.008 {
                                report(label, "HAND_THROUGH_KEYBOARD", String(format: "hand_%@ only %.1fmm above plate", sideName, gap * 1000))
                            }
                            if isFlatCutout && hl.y < 0.012 {
                                report(label, "MITTEN_SLICES_KEYCAP", String(format: "hand_%@ localY=%.1fmm (<12mm)", sideName, hl.y * 1000))
                            }
                        } else if overPad {
                            // 鼠标区检查：手掌须停在桌垫与鼠标穹顶上方，防止插穿鼠标外壳
                            let mouseDomeY = m.padTopLocalY + 0.090 * m.mouseScale
                            let gap = hl.y - m.padTopLocalY
                            minHandAbovePlate = min(minHandAbovePlate ?? (hl.y - mouseDomeY), hl.y - mouseDomeY)
                            if gap < 0.018 {
                                report(label, "HAND_THROUGH_DESKPAD", String(format: "hand_%@ only %.1fmm above desk pad", sideName, gap * 1000))
                            }
                            if isFlatCutout && hl.y < mouseDomeY {
                                report(label, "MITTEN_SLICES_MOUSE", String(format: "hand_%@ %.1fmm below mouse dome", sideName, (mouseDomeY - hl.y) * 1000))
                            }
                        }
                    }
                }
            }

            // 4. 2.5D 剪纸层序严格不变量（在角色局部空间下，杜绝大衣斜切穿脸 / 裤子穿大衣 / 瞳孔沉底）
            if isFlatCutout {
                if let hi = headIdx, let si = roles.spine ?? roles.chest {
                    let hz = simd_normalize(SIMD3<Float>(worlds[hi].columns.2.x, worlds[hi].columns.2.y, worlds[hi].columns.2.z))
                    let sz = simd_normalize(SIMD3<Float>(worlds[si].columns.2.x, worlds[si].columns.2.y, worlds[si].columns.2.z))
                    let tiltRad = acos(clampf(simd_dot(hz, sz), -1, 1))
                    let tiltDeg = tiltRad * 180.0 / .pi
                    maxRelHeadTiltDeg = max(maxRelHeadTiltDeg ?? 0, tiltDeg)
                    if tiltDeg > 0.6 {
                        report(label, "CUTOUT_HEAD_OUT_OF_PLANE", String(format: "head-vs-coat tilt=%.2f deg (>0.6 deg)", tiltDeg))
                    }
                }

                // 空间网格精确检测：同 XY 投影列上 Head 正面 Z 必须严格 > Coat 正面 Z
                var coatGrid: [Int64: Float] = [:]
                coatGrid.reserveCapacity(coatFrontVerts.count)
                let hipsInv = hipsIdx.map { worlds[$0].inverse } ?? mat4Identity()
                var coatLocalMinX: Float = 1e9, coatLocalMaxX: Float = -1e9
                for vi in coatFrontVerts {
                    let p = evalSkinned(vi, skins, morphs)
                    let k = cellKey(p.x, p.y, step: 0.014)
                    if let prev = coatGrid[k] { if p.z > prev { coatGrid[k] = p.z } } else { coatGrid[k] = p.z }
                    if checkPantsLateral {
                        let pl = xform(hipsInv, p)
                        if pl.y < 0.04 {
                            coatLocalMinX = min(coatLocalMinX, pl.x)
                            coatLocalMaxX = max(coatLocalMaxX, pl.x)
                        }
                    }
                }
                var worstHC: Float = .greatestFiniteMagnitude
                var worstHCPos = SIMD2<Float>.zero
                for vi in headFrontVerts {
                    // 跳过被 2.5D 离散弹出式 Morph 主动退缩藏到头后夹层 (local z <= 4mm) 的旧表情卡
                    if vi < mAffCnt && evalMorphedLocal(vi, morphs).z < 0.004 { continue }
                    let p = evalSkinned(vi, skins, morphs)
                    let k = cellKey(p.x, p.y, step: 0.014)
                    if let cz = coatGrid[k] {
                        let gap = p.z - cz
                        if gap < worstHC { worstHC = gap; worstHCPos = SIMD2(p.x, p.y) }
                    }
                }
                if worstHC < 1e6 {
                    minHeadCoatGap = min(minHeadCoatGap ?? worstHC, worstHC)
                    if worstHC < 0.0008 {
                        report(label, "HEAD_COAT_PLANE_CROSSING", String(format: "gap=%.2fmm at xy=(%.3f,%.3f)", worstHC * 1000, worstHCPos.x, worstHCPos.y))
                    }
                }

                // 同 XY 投影列上 Coat 正面 Z 必须严格 > Pants 正面 Z
                var worstCP: Float = .greatestFiniteMagnitude
                for vi in pantsFrontVerts {
                    let p = evalSkinned(vi, skins, morphs)
                    let k = cellKey(p.x, p.y, step: 0.014)
                    if let cz = coatGrid[k] {
                        let gap = cz - p.z
                        if gap < worstCP { worstCP = gap }
                    }
                    if checkPantsLateral && coatLocalMinX < coatLocalMaxX {
                        let pl = xform(hipsInv, p)
                        if pl.y > -0.06 && (pl.x < coatLocalMinX - 0.010 || pl.x > coatLocalMaxX + 0.010) {
                            report(label, "PANTS_POKE_OUT_OF_COAT", String(format: "pants localX=%.3f outside coat [%.3f, %.3f]", pl.x, coatLocalMinX, coatLocalMaxX))
                        }
                    }
                }
                if worstCP < 1e6 {
                    minCoatPantsGap = min(minCoatPantsGap ?? worstCP, worstCP)
                    if worstCP < 0.0005 {
                        report(label, "COAT_PANTS_PLANE_CROSSING", String(format: "gap=%.2fmm", worstCP * 1000))
                    }
                }

                // 滑动黑瞳必须在头正面主表皮之前
                if !eyeJointSet.isEmpty, let hi = headIdx {
                    let headFrontZ = xform(skins[hi], SIMD3<Float>(0, 0.64, headRestMinZ)).z
                    for ei in eyeJointSet {
                        let ez = worlds[ei].columns.3.z
                        if ez < headFrontZ {
                            report(label, "PUPIL_BEHIND_FACE", String(format: "eyeZ=%.4f < faceZ=%.4f", ez, headFrontZ))
                        }
                    }
                }

                // 前臂袖口禁止突出到手套/手掌前方压盖指尖 + 2.5D 前臂卡片屏幕投影宽度防扭转骤缩
                if checkDeskClearance, let lL = roles.lowerArmL, let hL = roles.handL, let lR = roles.lowerArmR, let hR = roles.handR {
                    let charM = stage.characterModelMatrix()
                    for (sideName, lIdx, hIdx, fVerts, hVerts, restW) in [
                        ("L", lL, hL, foreVertsL, handVertsL, restForeWidthL),
                        ("R", lR, hR, foreVertsR, handVertsR, restForeWidthR)
                    ] {
                        let hPos = SIMD3<Float>(worlds[hIdx].columns.3.x, worlds[hIdx].columns.3.y, worlds[hIdx].columns.3.z)
                        let ePos = SIMD3<Float>(worlds[lIdx].columns.3.x, worlds[lIdx].columns.3.y, worlds[lIdx].columns.3.z)
                        let fDir = simd_normalize(hPos - ePos)
                        var maxForeProj: Float = -1e9
                        var maxHandProj: Float = -1e9
                        for vi in fVerts {
                            let p = evalSkinned(vi, skins, morphs)
                            maxForeProj = max(maxForeProj, simd_dot(p - hPos, fDir))
                        }
                        for vi in hVerts {
                            let p = evalSkinned(vi, skins, morphs)
                            maxHandProj = max(maxHandProj, simd_dot(p - hPos, fDir))
                        }
                        if maxForeProj > -1e6 && maxHandProj > -1e6 && maxForeProj > maxHandProj - 0.012 {
                            report(label, "SLEEVE_OVERLAPS_MITTEN_TIP", String(format: "side=%@ sleeveProj=%.1fmm handTip=%.1fmm", sideName, maxForeProj * 1000, maxHandProj * 1000))
                        }
                        if let rw = restW, rw > 6.0 {
                            let epW = xform(charM, ePos)
                            let hpW = xform(charM, hPos)
                            if let meas = measureLimbScreenWidthPx(verts: fVerts, p0World: epW, p1World: hpW, charM: charM, skins: skins, morphs: morphs, vp: stage.viewProj),
                               meas.lenPx > 14.0 {
                                let ratio = meas.widthPx / rw
                                minCutoutLimbRatio = min(minCutoutLimbRatio ?? ratio, ratio)
                                if ratio < 0.25 {
                                    report(label, "CUTOUT_LIMB_FORESHORTEN", String(format: "side=%@ projWidth=%.1fpx vs rest=%.1fpx (%.0f%% < 25%%)", sideName, meas.widthPx, rw, ratio * 100))
                                }
                            }
                            for (camTag, ovp) in obliqueVPs {
                                if let om = measureLimbScreenWidthPx(verts: fVerts, p0World: epW, p1World: hpW, charM: charM, skins: skins, morphs: morphs, vp: ovp),
                                   om.lenPx > 14.0 {
                                    let oratio = om.widthPx / rw
                                    minObliqueLimbRatio = min(minObliqueLimbRatio ?? oratio, oratio)
                                    if oratio < 0.25 {
                                        report(label, "CUTOUT_LIMB_FORESHORTEN_34", String(format: "side=%@ cam=%@ projWidth=%.1fpx vs rest=%.1fpx (%.0f%% < 25%%)", sideName, camTag, om.widthPx, rw, oratio * 100))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 4b. 坐姿非 IK 叠播动画手部防从键盘前唇底部露出（如 typing_pause / poke 垂手露指尖）
            if checkSeatedHandUnderDesk && isDesk && stage.trayBlend > 0.9 && !stage.privacyMode {
                let charM = stage.characterModelMatrix()
                let trayM = stage.deskRig.trayWorldMatrix(trayBlend: stage.trayBlend)
                let trayInv = trayM.inverse
                let m = stage.deskRig.metrics
                let padBotY = m.padTopLocalY - m.padTh
                let farEdgeZ = m.padCenterZ + m.padD * 0.5
                let kbNearEdgeZ = m.kbCenterZ - m.kbFrameD * 0.5
                let vp = stage.viewProj
                func projY(_ wp: SIMD3<Float>) -> Float? {
                    let c = vp * SIMD4<Float>(wp.x, wp.y, wp.z, 1)
                    guard c.w > 1e-4 else { return nil }
                    return (0.5 - c.y / c.w * 0.5) * 440.0
                }
                let lipW = xform(trayM, SIMD3<Float>(m.padCenterX, padBotY, farEdgeZ))
                let lipScreenY = projY(lipW) ?? 440.0
                @inline(__always)
                func isVisibleHandVert(_ vi: Int) -> Bool {
                    let v = vPtr[vi]
                    if v.w0 > 0 && !stage.isCollapsedHandPoseJoint(Int(v.j0)) { return true }
                    if v.w1 > 0 && !stage.isCollapsedHandPoseJoint(Int(v.j1)) { return true }
                    if v.w2 > 0 && !stage.isCollapsedHandPoseJoint(Int(v.j2)) { return true }
                    if v.w3 > 0 && !stage.isCollapsedHandPoseJoint(Int(v.j3)) { return true }
                    return false
                }
                for (sideName, hVerts) in [("L", handVertsL), ("R", handVertsR)] where !hVerts.isEmpty {
                    let activeVerts = hVerts.filter { isVisibleHandVert($0) }
                    guard !activeVerts.isEmpty else { continue }
                    let st = max(1, activeVerts.count / 48)
                    var underHits = 0
                    var maxBelowPx: Float = 0
                    for k in stride(from: 0, to: activeVerts.count, by: st) {
                        let wp = xform(charM, evalSkinned(activeVerts[k], skins, morphs))
                        let pl = xform(trayInv, wp)
                        let inPadX = abs(pl.x - m.padCenterX) <= m.padW * 0.52
                        if inPadX && pl.z >= kbNearEdgeZ - 0.015 && pl.y < padBotY - 0.010,
                           let sy = projY(wp), sy > lipScreenY + 2.0 {
                            underHits += 1
                            maxBelowPx = max(maxBelowPx, sy - lipScreenY)
                        }
                    }
                    if underHits >= 3 {
                        report(label, "HAND_BELOW_DESK_FRONT", String(format: "hand_%@ %d verts peek %.1fpx below desk front lip", sideName, underHits, maxBelowPx))
                    }
                }
            }

            // 5. 通用 3D 非相邻骨骼穿透扫描（4 骨加权软蒙皮 + Morph 位移，前臂/手采样点 vs 闭合躯干/头部三角网格）
            if !isFlatCutout && checkDeskClearance && !torsoHeadTris.isEmpty && !limbSampleVerts.isEmpty && !stage.privacyMode {
                var thMin = SIMD3<Float>(repeating: 1e9), thMax = SIMD3<Float>(repeating: -1e9)
                for vi in torsoUniqueVerts {
                    let p = evalSkinned(vi, skins, morphs)
                    torsoVertPos[vi] = p
                    thMin = simd_min(thMin, p)
                    thMax = simd_max(thMax, p)
                }
                var triBuf: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = []
                triBuf.reserveCapacity(torsoHeadTris.count)
                for (i0, i1, i2) in torsoHeadTris {
                    triBuf.append((torsoVertPos[i0], torsoVertPos[i1], torsoVertPos[i2]))
                }
                var deepCount = 0
                var deepest: Float = 0
                for vi in limbSampleVerts {
                    let p = evalSkinned(vi, skins, morphs)
                    if p.x < thMin.x || p.x > thMax.x || p.y < thMin.y || p.y > thMax.y || p.z < thMin.z || p.z > thMax.z {
                        continue
                    }
                    var hits = 0
                    var minDSq: Float = 1e9
                    for (a, b, c) in triBuf {
                        if rayPlusZHitsTri(p, a, b, c) { hits &+= 1 }
                        let dsq = pointTriDistSq(p, a, b, c)
                        if dsq < minDSq { minDSq = dsq }
                    }
                    if (hits & 1) == 1 {
                        let depth = sqrt(minDSq)
                        if depth > 0.018 {
                            deepCount += 1
                            if depth > deepest { deepest = depth }
                        }
                    }
                }
                if deepest > 0 { maxLimbPen = max(maxLimbPen ?? 0, deepest) }
                if deepCount >= 3 {
                    report(label, "LIMB_TORSO_PENETRATION_3D", String(format: "%d distal arm verts inside torso/head (max depth=%.1fmm)", deepCount, deepest * 1000))
                }
            }

            // 6. 次级骨骼（尾巴/长耳）与键盘/桌垫防穿插扫描
            if checkDeskClearance && isDesk && stage.trayBlend > 0.9 && !secondaryVerts.isEmpty && !stage.privacyMode {
                let charM = stage.characterModelMatrix()
                let trayInv = stage.deskRig.trayWorldMatrix(trayBlend: stage.trayBlend).inverse
                let m = stage.deskRig.metrics
                let padBot = m.padTopLocalY - m.padTh
                var secHits = 0
                for vi in secondaryVerts {
                    let pm = evalSkinned(vi, skins, morphs)
                    let pl = xform(trayInv, xform(charM, pm))
                    let inKbX = abs(pl.x - m.kbCenterX) <= m.kbFrameW * 0.48
                    let inKbZ = abs(pl.z - m.kbCenterZ) <= m.kbFrameD * 0.48
                    if inKbX && inKbZ && pl.y >= padBot + 0.004 && pl.y <= -0.004 {
                        secHits += 1
                    }
                }
                if secHits >= 3 {
                    report(label, "SECONDARY_BONE_DESK_CLIP", "\(secHits) ear/tail verts penetrate keyboard/desk slab")
                }
            }
        }

        // 重置并固定离线时钟
        var fakeNow = 1000.0
        stage.clockProvider = { fakeNow }
        stage.hardwareKeyDownChecker = { _ in true }

        func stepFrames(_ n: Int, dt: Float = 1.0 / 60.0) {
            for f in 0..<n {
                fakeNow += Double(dt)
                stage.step(dt, frameSlot: f % 3, lowPowerMode: false)
            }
        }

        func releaseAllKeys(_ codes: [UInt16]) {
            for kc in codes { _ = stage.onKeyUp(keyCode: kc) }
        }

        // A. 全 68 物理 ANSI 键位逐键测试
        if isDesk {
            for def in ANSI_65_KEYS {
                guard let kc = reverseKeycode[def.id] else { continue }
                stage.onKeyDown(keyCode: kc, isRepeat: false)
                stepFrames(18)
                inspectCurrentPose("key_\(def.id)", checkDeskClearance: true)
                _ = stage.onKeyUp(keyCode: kc)
                stepFrames(6)
            }
        }

        // B. 极端多键和弦 + 四角极限光标 + 鼠标并发 + LV.3 压力矩阵
        let chordCases: [(String, [String], (Float, Float)?, (Float, Float)?, Bool)] = [
            ("chord_A_WIN_CTRL",          ["A", "WIN", "CTRL"],            nil,          nil,          false),
            ("chord_A_WIN_CTRL_gaze_TL",  ["A", "WIN", "CTRL"],            (0.0, 0.0),   nil,          false),
            ("chord_A_WIN_CTRL_gaze_BR",  ["A", "WIN", "CTRL"],            (1.0, 1.0),   nil,          false),
            ("chord_A_WIN_CTRL_gaze_TR",  ["A", "WIN", "CTRL"],            (1.0, 0.0),   nil,          false),
            ("chord_A_WIN_CTRL_gaze_BL",  ["A", "WIN", "CTRL"],            (0.0, 1.0),   nil,          false),
            ("chord_A_WIN_CTRL_mouse",    ["A", "WIN", "CTRL"],            (0.15, 0.85), (0.12, 0.80), false),
            ("chord_LV3_A_WIN_CTRL",      ["A", "WIN", "CTRL"],            (0.95, 0.92), nil,          true),
            ("chord_ESC_LSHIFT_SPACE",    ["ESC", "LSHIFT", "SPACE"],      (0.9, 0.1),   nil,          false),
            ("chord_BKSP_ENTER_RSHIFT",   ["BACKSPACE", "ENTER", "RSHIFT"],(0.05, 0.9),  nil,          false),
            ("chord_Q_W_E_R",             ["Q", "W", "E", "R"],            (0.85, 0.85), nil,          false),
            ("chord_Z_X_C_V",             ["Z", "X", "C", "V"],            (0.2, 0.95),  nil,          false),
            ("gaze_extreme_left",         [],                              (0.0, 0.5),   nil,          false),
            ("gaze_extreme_right",        [],                              (1.0, 0.5),   nil,          false),
            ("mouse_far_corners",         [],                              (0.0, 0.0),   (0.98, 0.98), false),
        ]
        for (name, keys, gazePt, mousePt, forceLv3) in chordCases {
            var pressed: [UInt16] = []
            if forceLv3 {
                stage.setLv3PreviewState(frameSlot: 0)
            }
            for kid in keys {
                if let kc = reverseKeycode[kid] {
                    stage.onKeyDown(keyCode: kc, isRepeat: false)
                    pressed.append(kc)
                }
            }
            if let g = gazePt { stage.syncPassiveCursor(nx: g.0, ny: g.1) }
            if let m = mousePt { stage.onMouseMove(nx: m.0, ny: m.1) }
            stepFrames(28)
            inspectCurrentPose(name, checkDeskClearance: isDesk)
            releaseAllKeys(pressed)
            stepFrames(10)
        }

        // C. 隐私 180° 转身（含 90° 中间帧）与屏边偷看
        stage.setPrivacyMode(true, snapPose: false)
        stepFrames(10)
        inspectCurrentPose("privacy_mid_turn", checkDeskClearance: false)
        stage.setPrivacyMode(true, snapPose: true)
        stepFrames(4)
        inspectCurrentPose("privacy_180_done", checkDeskClearance: false)
        stage.setPrivacyMode(false, snapPose: true)
        stepFrames(4)

        stage.togglePeekMode(sideRight: true)
        stepFrames(18)
        inspectCurrentPose("peek_right", checkDeskClearance: false)
        stage.togglePeekMode(sideRight: false)
        stepFrames(18)
        inspectCurrentPose("peek_left", checkDeskClearance: false)
        stage.togglePeekMode()
        stepFrames(12)

        // D. 全动画片段高密度逐帧扫描（站姿 + 坐姿叠播；仅对真实会坐姿无 IK 叠播的语义槽执行前唇露指检查）
        var seatedOverlayClipNames = Set<String>()
        let sl = manifest.actionSlots
        for opt in [sl.typing_pause, sl.hit, sl.celebrate] { if let n = opt { seatedOverlayClipNames.insert(n) } }
        for arr in [sl.poke, sl.signature, sl.idle_egg] { if let xs = arr { for n in xs { seatedOverlayClipNames.insert(n) } } }
        stage.updateCamera(aspect: 400.0 / 440.0, viewportPx: SIMD2(400, 440))
        for clip in asset.clips {
            let low = clip.name.lowercased()
            let isRealSeatedOverlay = seatedOverlayClipNames.contains(clip.name)
                && low != "idle" && low != "walk" && low != "run" && low != "jump" && !low.contains("dance")
            let samples = max(9, min(25, clip.frameCount))
            for si in 0..<samples {
                let t = clip.duration * Float(si) / Float(max(1, samples - 1))
                stage.applyPoseSnapshot(clipName: clip.name, atTime: t, seated: false, privacy: false, frameSlot: si % 3)
                inspectCurrentPose("clip_\(clip.name)_stand_\(si)", checkDeskClearance: false, checkPantsLateral: true)
                if isDesk {
                    stage.applyPoseSnapshot(clipName: clip.name, atTime: t, seated: true, privacy: false, frameSlot: si % 3)
                    inspectCurrentPose("clip_\(clip.name)_sit_\(si)", checkDeskClearance: false, checkPantsLateral: true, checkSeatedHandUnderDesk: isRealSeatedOverlay)
                }
            }
        }

        // D2. 时序连续性扫描（60 Hz 连续打字 + 和弦 + 鼠标扫动，检测非阶梯模式下的单帧四元数翻转/IK 突跳）
        let isSteppedMode = (manifest.posture.steppedFps ?? 0) > 0.5
        if !isSteppedMode && asset.joints.count > 0 {
            stage.clearPreviewComboState()
            stage.applyPoseSnapshot(seated: isDesk, privacy: false)
            var prevRots = stage.evalLocalRots
            let seqKeys = ["A", "F", "J", "SPACE", "ESC", "ENTER"]
            var heldSeq: [UInt16] = []
            for fi in 0..<120 {
                if isDesk {
                    if fi < 60 && fi % 10 == 0 {
                        for kc in heldSeq { _ = stage.onKeyUp(keyCode: kc) }
                        heldSeq.removeAll()
                        let kid = seqKeys[(fi / 10) % seqKeys.count]
                        if let kc = reverseKeycode[kid] { stage.onKeyDown(keyCode: kc, isRepeat: false); heldSeq.append(kc) }
                    } else if fi == 60 {
                        for kc in heldSeq { _ = stage.onKeyUp(keyCode: kc) }
                        heldSeq.removeAll()
                        for kid in ["A", "WIN", "CTRL"] {
                            if let kc = reverseKeycode[kid] { stage.onKeyDown(keyCode: kc, isRepeat: false); heldSeq.append(kc) }
                        }
                    } else if fi >= 65 && fi < 100 {
                        let mp = Float(fi - 65) / 35.0
                        stage.onMouseMove(nx: 0.5 - 0.4 * sin(mp * .pi), ny: 0.35 + 0.45 * mp)
                    } else if fi == 100 {
                        for kc in heldSeq { _ = stage.onKeyUp(keyCode: kc) }
                        heldSeq.removeAll()
                    }
                }
                fakeNow += 1.0 / 60.0
                stage.step(1.0 / 60.0, frameSlot: fi % 3, lowPowerMode: false)
                let curRots = stage.evalLocalRots
                var worstDeg: Float = 0
                var worstJ = 0
                for j in 0..<min(prevRots.count, curRots.count) {
                    let dp = clampf(abs(simd_dot(prevRots[j].vector, curRots[j].vector)), 0, 1)
                    let deg = 2.0 * acos(dp) * 180.0 / .pi
                    if deg > worstDeg { worstDeg = deg; worstJ = j }
                }
                maxJointStepDeg = max(maxJointStepDeg ?? 0, worstDeg)
                if worstDeg > 72.0 {
                    report("temporal_f\(fi)", "JOINT_ROTATION_SNAP", String(format: "joint=%@ jumped %.1f deg in 1/60s (>72 deg)", asset.joints[worstJ].name, worstDeg))
                }
                prevRots = curRots
            }
            for kc in heldSeq { _ = stage.onKeyUp(keyCode: kc) }
        }

        // E. 默认窗口比例（400x440）四边硬裁切扫描 + 暗色壁纸透明轮廓白晕扫描
        let w = 200, h = 220
        let frameShots: [(String, () -> Void)] = [
            ("frame_idle_seated", { stage.applyPoseSnapshot(seated: isDesk, privacy: false) }),
            ("frame_standing",    { stage.applyPoseSnapshot(seated: false, privacy: false) }),
            ("frame_privacy_180", { stage.applyPoseSnapshot(seated: isDesk, privacy: true) }),
        ]
        for (fname, setup) in frameShots {
            setup()
            if let bgra = renderer.renderOffscreenBGRA(width: w, height: h, bg: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)) {
                var edgeHits = 0
                for x in 0..<w {
                    if bgra[(0 * w + x) * 4 + 3] > 20 { edgeHits += 1 }
                    if bgra[((h - 1) * w + x) * 4 + 3] > 20 { edgeHits += 1 }
                }
                for y in 0..<h {
                    if bgra[(y * w + 0) * 4 + 3] > 20 { edgeHits += 1 }
                    if bgra[(y * w + (w - 1)) * 4 + 3] > 20 { edgeHits += 1 }
                }
                maxBorderPx = max(maxBorderPx, edgeHits)
                if edgeHits > 24 {
                    report(fname, "VIEWPORT_EDGE_CLIP", "\(edgeHits) opaque pixels touch window border")
                }
                if fname == "frame_standing" && asset.hasTransparentPixels {
                    let hm = DemoRecorder.measureSilhouetteWhiteHaloPct(bgra: bgra, width: w, height: h)
                    darkHaloPct = hm.pct
                    if hm.edgePx >= 40 && hm.pct > 12.0 {
                        report(fname, "DARK_BG_WHITE_HALO", String(format: "%.1f%% (%d/%d) silhouette px are unmatted near-white (>12%%)", hm.pct, hm.haloPx, hm.edgePx))
                    }
                }
            }
        }

        // F. 全饰品挂载碰撞与悬空/埋没扫描（同时装备 catalog 中全部可用 .nwprop）
        if !starterProps.isEmpty, let sockets = manifest.sockets {
            let savedProps = stage.equippedProps
            for (sl, pr) in starterProps { stage.equipProp(pr, in: sl) }
            stage.applyPoseSnapshot(seated: isDesk, privacy: false)
            let charM = stage.characterModelMatrix()
            let skins = stage.skinMatrices
            let morphs = stage.currentMorphWeights
            var headWMin = SIMD3<Float>(repeating: 1e9), headWMax = SIMD3<Float>(repeating: -1e9)
            for vi in headAllVerts {
                let pw = xform(charM, evalSkinned(vi, skins, morphs))
                headWMin = simd_min(headWMin, pw); headWMax = simd_max(headWMax, pw)
            }
            let trayInv = stage.deskRig.trayWorldMatrix(trayBlend: stage.trayBlend).inverse
            let dm = stage.deskRig.metrics
            for (pr, wm) in stage.activePropDraws() {
                propsChecked += 1
                let b0 = pr.boundsMin, b1 = pr.boundsMax
                var pMin = SIMD3<Float>(repeating: 1e9), pMax = SIMD3<Float>(repeating: -1e9)
                var lMin = SIMD3<Float>(repeating: 1e9), lMax = SIMD3<Float>(repeating: -1e9)
                for sx in [b0.x, b1.x] {
                    for sy in [b0.y, b1.y] {
                        for sz in [b0.z, b1.z] {
                            let wp = xform(wm, SIMD3<Float>(sx, sy, sz))
                            pMin = simd_min(pMin, wp); pMax = simd_max(pMax, wp)
                            if isDesk {
                                let lp = xform(trayInv, wp)
                                lMin = simd_min(lMin, lp); lMax = simd_max(lMax, lp)
                            }
                        }
                    }
                }
                switch pr.slot {
                case .headTop:
                    if headWMax.y > -1e6 {
                        if pMax.y < headWMax.y - 0.11 {
                            report("prop_\(pr.id)", "PROP_BURIED_IN_HEAD", String(format: "top=%.3f buried below headMaxY=%.3f", pMax.y, headWMax.y))
                        } else if pMin.y > headWMax.y + 0.08 {
                            report("prop_\(pr.id)", "PROP_FLOATING", String(format: "bottom=%.3f floating above headMaxY=%.3f", pMin.y, headWMax.y))
                        }
                    }
                case .faceEyes:
                    if headWMax.z > -1e6 {
                        if pMax.z < headWMax.z - 0.035 {
                            report("prop_\(pr.id)", "PROP_GLASSES_BURIED", String(format: "frontZ=%.3f buried behind headFrontZ=%.3f", pMax.z, headWMax.z))
                        } else if pMax.z > headWMax.z + 0.16 {
                            report("prop_\(pr.id)", "PROP_FLOATING", String(format: "frontZ=%.3f too far from headFrontZ=%.3f", pMax.z, headWMax.z))
                        }
                    }
                case .neck:
                    if headWMax.z > -1e6 && pMax.z < headWMin.z {
                        report("prop_\(pr.id)", "PROP_NECK_BURIED", String(format: "frontZ=%.3f behind body", pMax.z))
                    }
                case .deskLeft, .deskRight:
                    if isDesk && sockets[pr.slot.rawValue]?.bone == "$desk" {
                        let yErr = abs(lMin.y - dm.padTopLocalY)
                        if yErr > 0.012 {
                            report("prop_\(pr.id)", "PROP_DESK_FLOAT_OR_SINK", String(format: "baseY err=%.1fmm vs padTop", yErr * 1000))
                        }
                        let cx = 0.5 * (lMin.x + lMax.x), cz = 0.5 * (lMin.z + lMax.z)
                        if abs(cx - dm.padCenterX) > dm.padW * 0.5 + 0.025 || abs(cz - dm.padCenterZ) > dm.padD * 0.5 + 0.025 {
                            report("prop_\(pr.id)", "PROP_DESK_OVERHANG", String(format: "center=(%.3f,%.3f) outside desk pad", cx, cz))
                        }
                        let hitKbX = lMax.x > (dm.kbCenterX - dm.kbFrameW * 0.5 + 0.012) && lMin.x < (dm.kbCenterX + dm.kbFrameW * 0.5 - 0.012)
                        let hitKbZ = lMax.z > (dm.kbCenterZ - dm.kbFrameD * 0.5 + 0.012) && lMin.z < (dm.kbCenterZ + dm.kbFrameD * 0.5 - 0.012)
                        if hitKbX && hitKbZ {
                            report("prop_\(pr.id)", "PROP_HITS_KEYBOARD", "desk prop overlaps 65% keyboard casing")
                        }
                    }
                case .back:
                    break
                }
            }
            for sl in AccessorySlotId.allCases { stage.equipProp(savedProps[sl], in: sl) }
        }

        // 恢复干净坐姿待机
        stage.hardwareKeyDownChecker = { _ in false }
        stage.applyPoseSnapshot(seated: isDesk, privacy: false)

        return RigValidationReport(
            packId: manifest.id,
            checkedPoses: checkedPoses,
            propsChecked: propsChecked,
            maxArmStretch: maxArmStretch,
            maxLimbPenetrationMm: maxLimbPen.map { $0 * 1000 },
            minHeadCoatGapMm: minHeadCoatGap.map { $0 * 1000 },
            minCoatPantsGapMm: minCoatPantsGap.map { $0 * 1000 },
            minHandAbovePlateMm: minHandAbovePlate.map { $0 * 1000 },
            maxRelativeHeadTiltDeg: maxRelHeadTiltDeg,
            maxJointStepDeg: maxJointStepDeg,
            minCutoutLimbRatio: minCutoutLimbRatio,
            minObliqueLimbRatio: minObliqueLimbRatio,
            darkHaloPct: darkHaloPct,
            maxViewportBorderPx: maxBorderPx,
            issues: issues
        )
    }

    // 导出 3x3 极端 Edge-Case 验收图（专测 A+Win+Ctrl、LV.3+和弦、鼠标并发、极限注视、步态峰值）
    static func exportEdgeCaseSheetPNG(renderer: MetalRenderer, to url: URL) throws {
        let stage = renderer.stage
        let isDesk = (stage.manifest.driver == .deskTyper) && stage.manifest.desk.enabled
        var fakeNow = 2000.0
        stage.clockProvider = { fakeNow }
        stage.hardwareKeyDownChecker = { _ in true }

        func runChord(_ keys: [String], gaze: (Float, Float)? = nil, mouse: (Float, Float)? = nil, lv3: Bool = false) {
            stage.clearPreviewComboState()
            stage.applyPoseSnapshot(seated: isDesk, privacy: false)
            if lv3 { stage.setLv3PreviewState(frameSlot: 0) }
            var pressed: [UInt16] = []
            for k in keys {
                if let kc = reverseKeycode[k] { stage.onKeyDown(keyCode: kc, isRepeat: false); pressed.append(kc) }
            }
            if let g = gaze { stage.syncPassiveCursor(nx: g.0, ny: g.1) }
            if let m = mouse { stage.onMouseMove(nx: m.0, ny: m.1) }
            for f in 0..<26 { fakeNow += 1.0/60.0; stage.step(1.0/60.0, frameSlot: f % 3, lowPowerMode: false) }
            // 保留当前姿态用于截图，下格会自动 reset
            _ = pressed
        }

        let pauseClip = stage.manifest.actionSlots.typing_pause
        let walkClip = stage.manifest.actionSlots.walk
        let jumpClip = stage.manifest.actionSlots.jump

        let shots: [(String, Bool, () -> Void)] = [
            ("1. A + Win + Ctrl",            true,  { runChord(["A", "WIN", "CTRL"], gaze: (0.95, 0.90)) }),
            ("2. LV.3 + A + Win + Ctrl",     true,  { runChord(["A", "WIN", "CTRL"], gaze: (0.95, 0.92), lv3: true) }),
            ("3. A+Win+Ctrl + Mouse",        true,  { runChord(["A", "WIN", "CTRL"], gaze: (0.10, 0.85), mouse: (0.12, 0.78)) }),
            ("4. ESC + LShift + Space",      true,  { runChord(["ESC", "LSHIFT", "SPACE"], gaze: (0.92, 0.12)) }),
            ("5. Bksp + Enter + RShift",     true,  { runChord(["BACKSPACE", "ENTER", "RSHIFT"], gaze: (0.06, 0.88)) }),
            ("6. Q+W+E+R + Gaze BR",         true,  { runChord(["Q", "W", "E", "R"], gaze: (1.0, 1.0)) }),
            ("7. Z+X+C+V + Gaze TL",         true,  { runChord(["Z", "X", "C", "V"], gaze: (0.0, 0.0)) }),
            ("8. Typing Pause / SideEye",    false, {
                stage.clearPreviewComboState()
                let d = pauseClip.flatMap { stage.asset.clipByName[$0]?.duration } ?? 0
                stage.applyPoseSnapshot(clipName: pauseClip, atTime: d * 0.45, seated: isDesk)
            }),
            ("9. Walk / Jump Peak",          false, {
                stage.clearPreviewComboState()
                let cn = walkClip ?? jumpClip
                let d = cn.flatMap { stage.asset.clipByName[$0]?.duration } ?? 0
                stage.applyPoseSnapshot(clipName: cn, atTime: d * 0.38, seated: false)
            }),
        ]

        let tileW = 420, tileH = 440
        let cols = 3, rows = 3
        let sheetW = tileW * cols, sheetH = tileH * rows + 54
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: sheetW, height: sheetH, bitsPerComponent: 8, bytesPerRow: sheetW * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw NSError(domain: "KeyPetEdgeSheet", code: 1)
        }
        ctx.setFillColor(red: 0.95, green: 0.96, blue: 0.97, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        func drawText(_ s: String, x: CGFloat, y: CGFloat, size: CGFloat, color: NSColor) {
            let attr = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: color])
            ctx.saveGState(); ctx.textPosition = CGPoint(x: x, y: y); CTLineDraw(CTLineCreateWithAttributedString(attr), ctx); ctx.restoreGState()
        }
        drawText("KeyPet Edge-Case Stress Sheet (3x3)  |  \(stage.manifest.displayName) (\(stage.manifest.id))", x: 16, y: CGFloat(sheetH - 35), size: 16, color: NSColor(white: 0.14, alpha: 1))

        for (i, (label, withHud, setup)) in shots.enumerated() {
            setup()
            guard let bgra = renderer.renderOffscreenBGRA(width: tileW, height: tileH, bg: MTLClearColor(red: 0.985, green: 0.988, blue: 0.992, alpha: 1), includeHud: withHud) else { continue }
            var rgba = [UInt8](repeating: 255, count: tileW * tileH * 4)
            for k in stride(from: 0, to: tileW * tileH * 4, by: 4) {
                rgba[k] = bgra[k + 2]; rgba[k + 1] = bgra[k + 1]; rgba[k + 2] = bgra[k]; rgba[k + 3] = 255
            }
            if let prov = CGDataProvider(data: Data(rgba) as CFData),
               let cg = CGImage(width: tileW, height: tileH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: tileW * 4, space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
                let c = i % cols, r = i / cols
                let ox = CGFloat(c * tileW), oy = CGFloat((rows - 1 - r) * tileH)
                ctx.draw(cg, in: CGRect(x: ox, y: oy, width: CGFloat(tileW), height: CGFloat(tileH)))
                ctx.setStrokeColor(red: 0.80, green: 0.83, blue: 0.87, alpha: 1)
                ctx.stroke(CGRect(x: ox, y: oy, width: CGFloat(tileW), height: CGFloat(tileH)))
                drawText(label, x: ox + 10, y: oy + CGFloat(tileH) - 24, size: 13, color: NSColor(white: 0.18, alpha: 1))
            }
        }

        guard let finalCg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "KeyPetEdgeSheet", code: 2)
        }
        CGImageDestinationAddImage(dest, finalCg, nil)
        CGImageDestinationFinalize(dest)
        stage.hardwareKeyDownChecker = { _ in false }
        stage.applyPoseSnapshot(seated: isDesk, privacy: false)
    }
}
