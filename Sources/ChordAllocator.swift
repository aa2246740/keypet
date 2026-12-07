import Foundation
import simd

enum LimbEffectorId: String, CaseIterable {
    case leftHand
    case rightHand
    case leftFoot
    case rightFoot
    case tongue
}

enum KeyEffector {
    case limb(LimbEffectorId)
    case shockwave
}

struct ChordKeyTarget {
    let id: String
    let label: String
    let x: Float
    let y: Float
    let z: Float
    let pressedAt: Double
    let isModifier: Bool
}

struct AssignedKeyBinding {
    let keyId: String
    let label: String
    let effector: KeyEffector
    let target: SIMD3<Float>
}

struct ChordAssignmentResult {
    var bindings: [AssignedKeyBinding] = []
    var byEffector: [LimbEffectorId: ChordKeyTarget] = [:]
    var activeHandCount: Int = 0
    var activeFootCount: Int = 0
    var tongueActive: Bool = false
    var shockwaveOverflowCount: Int = 0
}

private struct EffectorSpec {
    let id: LimbEffectorId
    let laneOrder: Int
    let homeX: Float
    let homeZ: Float
    let rootX: Float
    let rootZ: Float
    let rolePenalty: Float
    let depthBiasZ: Float
}

private let EFFECTOR_SPECS: [EffectorSpec] = [
    EffectorSpec(id: .rightHand, laneOrder: 0, homeX: -0.38, homeZ: 0.94, rootX: -0.30, rootZ: 0.14, rolePenalty: 0.00, depthBiasZ:  1.65),
    EffectorSpec(id: .rightFoot, laneOrder: 1, homeX: -0.20, homeZ: 0.64, rootX: -0.22, rootZ: 0.16, rolePenalty: 1.35, depthBiasZ: -2.20),
    EffectorSpec(id: .tongue,    laneOrder: 2, homeX:  0.00, homeZ: 0.92, rootX:  0.00, rootZ: 0.26, rolePenalty: 3.40, depthBiasZ:  1.10),
    EffectorSpec(id: .leftFoot,  laneOrder: 3, homeX:  0.20, homeZ: 0.64, rootX:  0.22, rootZ: 0.16, rolePenalty: 1.35, depthBiasZ: -2.20),
    EffectorSpec(id: .leftHand,  laneOrder: 4, homeX:  0.38, homeZ: 0.94, rootX:  0.30, rootZ: 0.14, rolePenalty: 0.00, depthBiasZ:  1.65),
]

@inline(__always)
private func ccw2D(_ ax: Float, _ az: Float, _ bx: Float, _ bz: Float, _ cx: Float, _ cz: Float) -> Float {
    (bx - ax) * (cz - az) - (bz - az) * (cx - ax)
}

private func segmentsProperlyIntersect2D(
    _ ax: Float, _ az: Float, _ bx: Float, _ bz: Float,
    _ cx: Float, _ cz: Float, _ dx: Float, _ dz: Float
) -> Bool {
    let d1 = ccw2D(ax, az, bx, bz, cx, cz)
    let d2 = ccw2D(ax, az, bx, bz, dx, dz)
    let d3 = ccw2D(cx, cz, dx, dz, ax, az)
    let d4 = ccw2D(cx, cz, dx, dz, bx, bz)
    return ((d1 > 1e-5 && d2 < -1e-5) || (d1 < -1e-5 && d2 > 1e-5)) &&
           ((d3 > 1e-5 && d4 < -1e-5) || (d3 < -1e-5 && d4 > 1e-5))
}

private func pairCrossingCost(
    _ specA: EffectorSpec, _ keyA: ChordKeyTarget,
    _ specB: EffectorSpec, _ keyB: ChordKeyTarget
) -> Float {
    var penalty: Float = 0
    let (lowSpec, lowKey, highSpec, highKey) =
        specA.laneOrder < specB.laneOrder ? (specA, keyA, specB, keyB) : (specB, keyB, specA, keyA)

    let sameSideHandFoot =
        (lowSpec.id == .rightHand && highSpec.id == .rightFoot) ||
        (lowSpec.id == .leftFoot && highSpec.id == .leftHand)

    let xTol: Float = sameSideHandFoot ? 0.065 : 0.010
    if lowKey.x > highKey.x + xTol {
        penalty += 65.0 + (lowKey.x - highKey.x) * 45.0
    }

    if sameSideHandFoot {
        let handKey = lowSpec.id == .rightHand ? lowKey : highKey
        let footKey = lowSpec.id == .rightHand ? highKey : lowKey
        if handKey.z < footKey.z - 0.02 && abs(handKey.x - footKey.x) < 0.24 {
            penalty += 32.0 + (footKey.z - handKey.z) * 28.0
        }
    }

    if specA.id != .tongue && specB.id != .tongue && !sameSideHandFoot {
        if segmentsProperlyIntersect2D(specA.rootX, specA.rootZ, keyA.x, keyA.z, specB.rootX, specB.rootZ, keyB.x, keyB.z) {
            penalty += 20.0
        }
    }
    return penalty
}

func solveChordLimbAssignment(
    heldKeys: [ChordKeyTarget],
    mousingActive: Bool,
    prevAssignment: [String: LimbEffectorId]
) -> ChordAssignmentResult {
    if heldKeys.isEmpty { return ChordAssignmentResult() }

    let limbSpecs = EFFECTOR_SPECS.filter { $0.id != .tongue && !(mousingActive && $0.id == .rightHand) }
    let availableSpecs = heldKeys.count > limbSpecs.count
        ? EFFECTOR_SPECS.filter { !(mousingActive && $0.id == .rightHand) }
        : limbSpecs
    let maxEffectors = availableSpecs.count

    let activePool: [ChordKeyTarget]
    var overflowCount = 0
    if heldKeys.count <= maxEffectors {
        activePool = heldKeys
    } else {
        let sorted = heldKeys.sorted { a, b in
            if a.isModifier != b.isModifier { return a.isModifier && !b.isModifier }
            return a.pressedAt > b.pressedAt
        }
        activePool = Array(sorted.prefix(maxEffectors))
        overflowCount = heldKeys.count - activePool.count
    }

    let k = activePool.count
    let m = availableSpecs.count
    var used = [Bool](repeating: false, count: m)
    var curPerm = [Int](repeating: 0, count: k)
    var bestPerm = [Int](repeating: 0, count: k)
    var bestCost = Float.infinity

    let meanZ = activePool.reduce(Float(0)) { $0 + $1.z } / Float(max(1, k))

    func singleKeyCost(_ spec: EffectorSpec, _ key: ChordKeyTarget) -> Float {
        let dist = hypot(key.x - spec.homeX, key.z - spec.homeZ)
        let zCentered = key.z - meanZ
        let depthTerm = -spec.depthBiasZ * zCentered
        var laneGuidance: Float = 0
        if spec.id == .tongue {
            laneGuidance = abs(key.x) * 8.0
        } else if (spec.id == .rightHand || spec.id == .rightFoot) && key.x > 0.14 {
            laneGuidance = (key.x - 0.14) * (spec.id == .rightFoot ? 6.5 : 3.0)
        } else if (spec.id == .leftHand || spec.id == .leftFoot) && key.x < -0.14 {
            laneGuidance = (-0.14 - key.x) * (spec.id == .leftFoot ? 6.5 : 3.0)
        }
        let hystBonus: Float = (prevAssignment[key.id] == spec.id) ? -0.24 : 0.0
        return dist * 1.15 + spec.rolePenalty + depthTerm + laneGuidance + hystBonus
    }

    func dfs(_ depth: Int, _ runningCost: Float) {
        if runningCost >= bestCost { return }
        if depth == k {
            bestCost = runningCost
            bestPerm = curPerm
            return
        }
        let key = activePool[depth]
        for i in 0..<m where !used[i] {
            let spec = availableSpecs[i]
            var stepCost = singleKeyCost(spec, key)
            for prevIdx in 0..<depth {
                stepCost += pairCrossingCost(availableSpecs[curPerm[prevIdx]], activePool[prevIdx], spec, key)
            }
            let nextCost = runningCost + stepCost
            if nextCost < bestCost {
                used[i] = true
                curPerm[depth] = i
                dfs(depth + 1, nextCost)
                used[i] = false
            }
        }
    }

    dfs(0, 0)

    var byEffector: [LimbEffectorId: ChordKeyTarget] = [:]
    var effByKey: [String: LimbEffectorId] = [:]
    var activeHandCount = 0
    var activeFootCount = 0
    var tongueActive = false

    for d in 0..<k {
        let spec = availableSpecs[bestPerm[d]]
        let key = activePool[d]
        byEffector[spec.id] = key
        effByKey[key.id] = spec.id
        switch spec.id {
        case .leftHand, .rightHand: activeHandCount += 1
        case .leftFoot, .rightFoot: activeFootCount += 1
        case .tongue: tongueActive = true
        }
    }

    let bindings = heldKeys.map { key -> AssignedKeyBinding in
        let eff: KeyEffector = effByKey[key.id].map { .limb($0) } ?? .shockwave
        return AssignedKeyBinding(keyId: key.id, label: key.label, effector: eff, target: SIMD3<Float>(key.x, key.y, key.z))
    }

    return ChordAssignmentResult(
        bindings: bindings,
        byEffector: byEffector,
        activeHandCount: activeHandCount,
        activeFootCount: activeFootCount,
        tongueActive: tongueActive,
        shockwaveOverflowCount: overflowCount
    )
}

func evalCrossLeggedFootBezier(v0: SIMD3<Float>, v3: SIMD3<Float>, sideSign: Float, u: Float) -> SIMD3<Float> {
    let t = clampf(u, 0, 1)
    let v1 = SIMD3<Float>(sideSign * 0.34, max(v0.y, v3.y) + 0.12, v0.z + 0.06)
    let v2 = SIMD3<Float>(v3.x + sideSign * 0.03, v3.y + 0.09, v3.z - 0.04)
    let m = 1.0 - t
    let m2 = m * m
    let t2 = t * t
    return m2 * m * v0 + 3 * m2 * t * v1 + 3 * m * t2 * v2 + t2 * t * v3
}

final class SpringScalar {
    var value: Float
    var velocity: Float = 0
    var target: Float
    let stiffness: Float
    let damping: Float

    init(_ initial: Float = 0, stiffness: Float = 180, damping: Float = 16) {
        self.value = initial
        self.target = initial
        self.stiffness = stiffness
        self.damping = damping
    }

    func impulse(_ dv: Float) {
        velocity += dv
    }

    @discardableResult
    func step(_ dt: Float) -> Float {
        let safeDt = clampf(dt, 0, 0.05)
        let sub = safeDt * 0.5
        for _ in 0..<2 {
            let force = (target - value) * stiffness - velocity * damping
            velocity += force * sub
            value += velocity * sub
        }
        return value
    }
}

final class Spring3 {
    var pos: SIMD3<Float>
    var vel: SIMD3<Float> = .zero
    var hz: Float
    var damping: Float

    init(_ initial: SIMD3<Float>, hz: Float = 8.5, damping: Float = 0.80) {
        self.pos = initial
        self.hz = hz
        self.damping = damping
    }

    @discardableResult
    func step(target: SIMD3<Float>, dt: Float) -> SIMD3<Float> {
        let w = 2.0 * Float.pi * hz
        let sub = max(1, Int(ceil(dt * 240.0)))
        let h = dt / Float(sub)
        let ww = w * w
        let dw2 = 2.0 * damping * w
        for _ in 0..<sub {
            vel += (ww * (target - pos) - dw2 * vel) * h
            pos += vel * h
        }
        return pos
    }
}

// ---------------- 奶蛙三套配色 ----------------
struct NaiwaPalette {
    let id: String
    let label: String
    let crownYellow: SIMD3<Float>
    let bodyYellow: SIMD3<Float>
    let hipWarmYellow: SIMD3<Float>
    let bellyCream: SIMD3<Float>
    let blushCoral: SIMD3<Float>
    let limbOliveMid: SIMD3<Float>
    let limbOliveDark: SIMD3<Float>
    let mouthLine: SIMD3<Float>
    let irisOuter: SIMD3<Float>
    let irisInner: SIMD3<Float>
    let outlineInk: SIMD3<Float>
    let shadowTint: SIMD3<Float>

    static func hex(_ v: UInt32) -> SIMD3<Float> {
        SIMD3<Float>(
            Float((v >> 16) & 0xFF) / 255.0,
            Float((v >> 8) & 0xFF) / 255.0,
            Float(v & 0xFF) / 255.0
        )
    }

    static let classic = NaiwaPalette(
        id: "naiwa-classic",
        label: "经典大奶蛙",
        crownYellow: hex(0xfbd85d),
        bodyYellow: hex(0xf4be3b),
        hipWarmYellow: hex(0xe69d28),
        bellyCream: hex(0xe8cf96),
        blushCoral: hex(0xe28e54),
        limbOliveMid: hex(0x755b29),
        limbOliveDark: hex(0x483717),
        mouthLine: hex(0x3d2e16),
        irisOuter: hex(0x6c9b66),
        irisInner: hex(0xb2d8a6),
        outlineInk: hex(0x573e1b),
        shadowTint: SIMD3(0.92, 0.74, 0.46)
    )

    static let milkFrog = NaiwaPalette(
        id: "milk-frog",
        label: "冰蓝牛奶蛙",
        crownYellow: hex(0xf2f9ff),
        bodyYellow: hex(0xdcedfc),
        hipWarmYellow: hex(0xbae0fa),
        bellyCream: hex(0xffffff),
        blushCoral: hex(0xf472b6),
        limbOliveMid: hex(0x38bdf8),
        limbOliveDark: hex(0x0284c7),
        mouthLine: hex(0x334155),
        irisOuter: hex(0xb45309),
        irisInner: hex(0xfde047),
        outlineInk: hex(0x1e3a5f),
        shadowTint: SIMD3(0.77, 0.85, 0.96)
    )

    static let sproutPond = NaiwaPalette(
        id: "sprout-pond",
        label: "抹茶嫩芽蛙",
        crownYellow: hex(0xecfccb),
        bodyYellow: hex(0xbef264),
        hipWarmYellow: hex(0xa3e635),
        bellyCream: hex(0xfefce8),
        blushCoral: hex(0xfb7185),
        limbOliveMid: hex(0x4d7c0f),
        limbOliveDark: hex(0x365314),
        mouthLine: hex(0x365314),
        irisOuter: hex(0x0f766e),
        irisInner: hex(0x5eead4),
        outlineInk: hex(0x2d4710),
        shadowTint: SIMD3(0.78, 0.89, 0.56)
    )

    static let all: [NaiwaPalette] = [.classic, .milkFrog, .sproutPond]

    static func byId(_ id: String) -> NaiwaPalette {
        all.first { $0.id == id } ?? .classic
    }
}
