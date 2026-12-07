import Foundation
import CoreGraphics
import CoreText
import AppKit
import Metal
import simd

struct ComboFeverConfig {
    static let maxHits: Float = 72
    static let lv1Energy: Float = 0.25 // ~18 hits
    static let lv2Energy: Float = 0.62 // ~45 hits
    static let lv3Energy: Float = 0.95 // ~69 hits
    static let decayGraceSec: Float = 0.95
    static let decayRatePerSec: Float = 0.42
}

struct KeyPopupItem {
    var id: Int
    var keyId: String
    var label: String
    var worldPos: SIMD3<Float>
    var age: Float
    var dur: Float
    var held: Bool
    var effector: KeyEffector
}

struct MangaCalloutItem {
    var id: Int
    var text: String
    var normX: Float
    var tiltRad: Float
    var age: Float
    var dur: Float
    var tier: Int
}

struct ChassisSparkItem {
    var xNorm: Float
    var vx: Float
    var vy: Float
    var color: (CGFloat, CGFloat, CGFloat)
    var size: Float
    var age: Float
    var dur: Float
}

struct ImpactBurstItem {
    var normX: Float
    var normY: Float
    var age: Float
    var dur: Float
    var rays: Int
    var scale: Float
}

struct HeldKeyVisual {
    let keyId: String
    let label: String
    let worldPos: SIMD3<Float>
    let effector: KeyEffector
}

struct ComboRenderAnchors {
    let kbTopLeft: CGPoint
    let kbTopRight: CGPoint
    let angerAnchor: CGPoint
    let heroCenter: CGPoint
    let projectWorld: (SIMD3<Float>) -> CGPoint
}

private let MANGA_SFX_LV1 = ["ゴッ!", "パチッ!", "タタッ!"]
private let MANGA_SFX_LV2 = ["バチバチッ!!", "ゴゴゴッ!!"]
private let MANGA_SFX_LV3 = ["キィィィン!!", "ゴゴゴッ!!", "バチバチッ!!"]
private let SPARK_PALETTE: [(CGFloat, CGFloat, CGFloat)] = [
    (232/255, 121/255, 249/255),
    (192/255, 132/255, 252/255),
    (240/255, 171/255, 252/255),
    (253/255, 224/255,  71/255),
    (1, 1, 1),
]

private struct Mulberry32 {
    var state: UInt32
    mutating func next() -> Float {
        state = state &+ 0x6d2b79f5
        var t = (state ^ (state >> 15)) &* (1 | state)
        t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
        return Float(t ^ (t >> 14)) / 4294967296.0
    }
}

final class ComboFeverController {
    var combo: Int = 0
    var energy: Float = 0
    var displayEnergy: Float = 0
    var tier: Int = 0
    var timeSinceLastHit: Float = 99
    var simTime: Double = 0
    var animTime: Float { Float(simTime.truncatingRemainder(dividingBy: 3600.0)) }

    var popups: [KeyPopupItem] = []
    var callouts: [MangaCalloutItem] = []
    var sparks: [ChassisSparkItem] = []
    var bursts: [ImpactBurstItem] = []

    private var nextId: Int = 1
    private var rng = Mulberry32(state: 20261202)

    func reset() {
        combo = 0
        energy = 0
        displayEnergy = 0
        tier = 0
        timeSinceLastHit = 99
        simTime = 0
        popups.removeAll()
        callouts.removeAll()
        sparks.removeAll()
        bursts.removeAll()
    }

    private func resolveTier(_ e: Float) -> Int {
        if e >= ComboFeverConfig.lv3Energy { return 3 }
        if e >= ComboFeverConfig.lv2Energy { return 2 }
        if e >= ComboFeverConfig.lv1Energy { return 1 }
        return 0
    }

    private func readableLabel(_ raw: String, keyId: String) -> String {
        if keyId == "SPACE" || raw == "━━━━" { return "Space" }
        if keyId == "ENTER" || raw == "↵" { return "↵" }
        if keyId == "BACKSPACE" || raw == "⌫" { return "⌫" }
        if keyId == "LSHIFT" || keyId == "RSHIFT" || raw == "⇧" { return "Shift" }
        if keyId == "ESC" { return "Esc" }
        return raw
    }

    func recordKeyHit(keyId: String, label: String, worldPos: SIMD3<Float>, effector: KeyEffector) {
        combo += 1
        timeSinceLastHit = 0
        energy = clampf(Float(combo) / ComboFeverConfig.maxHits, 0, 1)
        let prevTier = tier
        tier = resolveTier(energy)

        let readable = readableLabel(label, keyId: keyId)
        if let idx = popups.firstIndex(where: { $0.keyId == keyId }) {
            popups[idx].age = 0
            popups[idx].held = true
            popups[idx].effector = effector
            popups[idx].worldPos = worldPos + SIMD3<Float>(0, 0.055, 0)
        } else {
            if popups.count >= 7 {
                if let dropIdx = popups.firstIndex(where: { !$0.held }) {
                    popups.remove(at: dropIdx)
                } else {
                    popups.removeFirst()
                }
            }
            popups.append(KeyPopupItem(
                id: nextId,
                keyId: keyId,
                label: readable,
                worldPos: worldPos + SIMD3<Float>(0, 0.055, 0),
                age: 0,
                dur: 0.62,
                held: true,
                effector: effector
            ))
            nextId += 1
        }

        let tierUp = tier > prevTier && tier >= 1
        if tierUp || (tier >= 1 && combo % 6 == 0) {
            let pool = tier == 3 ? MANGA_SFX_LV3 : (tier == 2 ? MANGA_SFX_LV2 : MANGA_SFX_LV1)
            let text = pool[min(pool.count - 1, Int(rng.next() * Float(pool.count)))]
            callouts.removeAll(keepingCapacity: true)
            callouts.append(MangaCalloutItem(
                id: nextId,
                text: text,
                normX: (rng.next() - 0.5) * 0.16,
                tiltRad: -0.09 + rng.next() * 0.06,
                age: 0,
                dur: 0.65,
                tier: tier
            ))
            nextId += 1
        }

        if tier >= 1 && (tierUp || combo % 5 == 0) {
            if !bursts.isEmpty { bursts.removeFirst() }
            bursts.append(ImpactBurstItem(
                normX: 0.68 + rng.next() * 0.05,
                normY: 0.44 + rng.next() * 0.08,
                age: 0,
                dur: 0.36,
                rays: 9,
                scale: tier == 3 ? 0.86 : 0.68
            ))
        }

        if tier >= 2 {
            let count = tier == 3 ? 6 : 3
            for _ in 0..<count {
                if sparks.count >= 36 { sparks.removeFirst() }
                let xNorm = (rng.next() - 0.5) * 0.86
                let col = SPARK_PALETTE[min(SPARK_PALETTE.count - 1, Int(rng.next() * Float(SPARK_PALETTE.count)))]
                sparks.append(ChassisSparkItem(
                    xNorm: xNorm,
                    vx: xNorm * 110 + (rng.next() - 0.5) * 65,
                    vy: -35 - rng.next() * 85,
                    color: col,
                    size: 3.0 + rng.next() * 3.5,
                    age: 0,
                    dur: 0.42 + rng.next() * 0.22
                ))
            }
        }
    }

    func syncHeldKeys(_ heldList: [HeldKeyVisual]) {
        if heldList.isEmpty {
            for i in popups.indices where popups[i].held {
                popups[i].held = false
                popups[i].age = 0.26
            }
            return
        }
        var heldMap: [String: HeldKeyVisual] = [:]
        heldMap.reserveCapacity(heldList.count)
        for h in heldList { heldMap[h.keyId] = h }
        timeSinceLastHit = 0

        if heldList.count >= 2 {
            popups.removeAll { heldMap[$0.keyId] == nil }
        }
        for i in popups.indices {
            if let match = heldMap.removeValue(forKey: popups[i].keyId) {
                popups[i].held = true
                popups[i].label = readableLabel(match.label, keyId: match.keyId)
                popups[i].age = min(popups[i].age, 0.20)
                popups[i].effector = match.effector
                popups[i].worldPos = match.worldPos + SIMD3<Float>(0, 0.055, 0)
            } else if popups[i].held {
                popups[i].held = false
                popups[i].age = 0.26
            }
        }
        for h in heldMap.values {
            popups.append(KeyPopupItem(
                id: nextId,
                keyId: h.keyId,
                label: readableLabel(h.label, keyId: h.keyId),
                worldPos: h.worldPos + SIMD3<Float>(0, 0.055, 0),
                age: 0.08,
                dur: 0.62,
                held: true,
                effector: h.effector
            ))
            nextId += 1
        }
    }

    func step(_ dt: Float) {
        let safeDt = clampf(dt, 0, 0.1)
        simTime += Double(safeDt)
        timeSinceLastHit += safeDt

        if timeSinceLastHit > ComboFeverConfig.decayGraceSec {
            energy = max(0, energy - safeDt * ComboFeverConfig.decayRatePerSec)
            combo = energy <= 0.02 ? 0 : Int(round(energy * ComboFeverConfig.maxHits))
            tier = resolveTier(energy)
        }

        let rate = 1.0 - exp(-14.0 * safeDt)
        displayEnergy += (energy - displayEnergy) * rate

        for i in stride(from: popups.count - 1, through: 0, by: -1) {
            if popups[i].held {
                popups[i].age = min(0.20, popups[i].age + safeDt)
            } else {
                popups[i].age += safeDt
                if popups[i].age >= popups[i].dur { popups.remove(at: i) }
            }
        }
        for i in stride(from: callouts.count - 1, through: 0, by: -1) {
            callouts[i].age += safeDt
            if callouts[i].age >= callouts[i].dur { callouts.remove(at: i) }
        }
        for i in stride(from: sparks.count - 1, through: 0, by: -1) {
            sparks[i].age += safeDt
            if sparks[i].age >= sparks[i].dur { sparks.remove(at: i) }
        }
        for i in stride(from: bursts.count - 1, through: 0, by: -1) {
            bursts[i].age += safeDt
            if bursts[i].age >= bursts[i].dur { bursts.remove(at: i) }
        }
    }

    func hasActiveVisuals(showKeyBubbles: Bool) -> Bool {
        if tier >= 1 { return true }
        if !callouts.isEmpty || !sparks.isEmpty || !bursts.isEmpty { return true }
        return showKeyBubbles && !popups.isEmpty
    }

    var isBusy: Bool {
        displayEnergy > 0.02 || !popups.isEmpty || !callouts.isEmpty || !sparks.isEmpty || !bursts.isEmpty
    }
}

// ---------------- 纯 Metal GPU 2D 叠加层（3 帧环形动态缓冲 + 帧边界安全重置共享精灵图集） ----------------
final class ComboHudOverlayRenderer {
    static let ringSlots = 3

    private struct AtlasSlot {
        let uvRect: SIMD4<Float>
        let halfW: Float
        let halfH: Float
        let contentW: Float
    }

    private struct CardLayout {
        var slot: AtlasSlot
        var rawX: Float
        var x: Float
        var y: Float
        var w: Float
        var popScale: Float
        var alpha: Float
    }

    let geoBuffer: MTLBuffer
    let spriteBuffer: MTLBuffer
    private let maxGeoVerts = 2560
    private let maxSprites = 64
    private let geoSlotBytes: Int
    private let spriteSlotBytes: Int

    private(set) var geoVertexCount: Int = 0
    private(set) var spriteInstanceCount: Int = 0
    private(set) var activeSlot: Int = 0
    private(set) var atlasTexture: MTLTexture?
    private(set) var atlasResetCount: Int = 0
    private(set) var deferredResetDueToDrainTimeoutCount: Int = 0
    // 返回 true 表示飞行帧已真正排空可以重置图集；返回 false（排空超时）必须推迟重置且本帧禁止改写旧图集
    var onAtlasWillReset: (() -> Bool)?
    var hasContent: Bool { geoVertexCount > 0 || spriteInstanceCount > 0 }

    func geoByteOffset(for slot: Int) -> Int { (slot % Self.ringSlots) * geoSlotBytes }
    func spriteByteOffset(for slot: Int) -> Int { (slot % Self.ringSlots) * spriteSlotBytes }

    private let device: MTLDevice
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var atlasW = 1024
    private var atlasH = 512
    private var shelfX = 1
    private var shelfY = 1
    private var shelfRowH = 0
    private var pendingAtlasReset = false
    private var atlasWriteFrozenForFrame = false

    private var fontCache: [Int: NSFont] = [:]
    private var scaleBucket: Int = -1
    private var keycapSlots: [String: AtlasSlot] = [:]
    private var badgeSlots: [String: AtlasSlot] = [:]
    private var angerSlot: AtlasSlot?

    private var cardScratch: [CardLayout] = []
    private var boltPts: [SIMD2<Float>] = []

    init(device: MTLDevice) {
        self.device = device
        self.geoSlotBytes = maxGeoVerts * MemoryLayout<HudGeoVertex>.stride
        self.spriteSlotBytes = maxSprites * MemoryLayout<HudSpriteInstance>.stride
        self.geoBuffer = device.makeBuffer(length: geoSlotBytes * Self.ringSlots, options: .storageModeShared)!
        self.spriteBuffer = device.makeBuffer(length: spriteSlotBytes * Self.ringSlots, options: .storageModeShared)!
        self.cardScratch.reserveCapacity(8)
        self.boltPts.reserveCapacity(8)
    }

    func clearIfNeeded() {
        geoVertexCount = 0
        spriteInstanceCount = 0
    }

    private func ensureAtlas(minHeight: Int) -> MTLTexture? {
        if let tex = atlasTexture, atlasH >= minHeight { return tex }
        atlasH = minHeight
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: atlasW,
            height: atlasH,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        atlasTexture = tex
        shelfX = 1; shelfY = 1; shelfRowH = 0
        return tex
    }

    // 仅在帧边界调用（先由渲染器确认排空全部飞行帧）；若排空超时返回 false，推迟重置并冻结本帧图集写入
    @discardableResult
    private func resetAtlasAtFrameBoundary(targetH: Int) -> Bool {
        if let drain = onAtlasWillReset, !drain() {
            pendingAtlasReset = true
            atlasWriteFrozenForFrame = true
            deferredResetDueToDrainTimeoutCount += 1
            return false
        }
        pendingAtlasReset = false
        shelfX = 1
        shelfY = 1
        shelfRowH = 0
        keycapSlots.removeAll(keepingCapacity: true)
        badgeSlots.removeAll(keepingCapacity: true)
        angerSlot = nil
        if atlasH != targetH {
            atlasTexture = nil
            atlasH = targetH
        }
        atlasResetCount += 1
        return true
    }

    private func syncScaleAndPendingReset(_ uiScale: CGFloat) {
        let bucket = Int(round(uiScale * 20.0))
        let desiredH = uiScale > 1.05 ? 1024 : 512
        if bucket != scaleBucket {
            if atlasTexture != nil {
                if resetAtlasAtFrameBoundary(targetH: desiredH) {
                    scaleBucket = bucket
                }
            } else {
                scaleBucket = bucket
                atlasH = desiredH
                shelfX = 1; shelfY = 1; shelfRowH = 0
                keycapSlots.removeAll(keepingCapacity: true)
                badgeSlots.removeAll(keepingCapacity: true)
                angerSlot = nil
            }
        } else if pendingAtlasReset {
            _ = resetAtlasAtFrameBoundary(targetH: desiredH)
        }
    }

    private func cachedFont(size: CGFloat) -> NSFont {
        let key = max(8, Int(round(size)))
        if let f = fontCache[key] { return f }
        let f = NSFont.systemFont(ofSize: CGFloat(key), weight: .heavy)
        fontCache[key] = f
        return f
    }

    private func makeLine(text: String, fontSize: CGFloat, color: NSColor, strokeWidth: CGFloat = 0) -> (CTLine, CGRect) {
        let font = cachedFont(size: fontSize)
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        if strokeWidth > 0 {
            attrs[.strokeColor] = color
            attrs[.strokeWidth] = strokeWidth
        }
        let str = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(str)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        return (line, bounds)
    }

    private func drawLineCentered(_ ctx: CGContext, line: CTLine, bounds: CGRect, at pt: CGPoint) {
        ctx.saveGState()
        ctx.translateBy(x: pt.x, y: pt.y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = CGPoint(x: -bounds.width * 0.5 - bounds.origin.x, y: -bounds.height * 0.5 - bounds.origin.y)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // 一次性将单个小精灵烘焙并写入共享 GPU 图集槽位；若图集写满或排空超时冻结则推迟到下一帧边界，绝不在帧内覆盖既有槽位
    private func bakeAndUploadSlot(imgW: Int, imgH: Int, halfW: Float, halfH: Float, contentW: Float, draw: (CGContext) -> Void) -> AtlasSlot? {
        guard !atlasWriteFrozenForFrame else { return nil }
        guard let tex = ensureAtlas(minHeight: atlasH) else { return nil }
        let w = min(atlasW - 4, max(2, imgW))
        let h = min(atlasH - 4, max(2, imgH))
        let pad = 2

        var nextX = shelfX
        var nextY = shelfY
        var nextRowH = shelfRowH
        if nextX + w + pad > atlasW {
            nextX = 1
            nextY += nextRowH + pad
            nextRowH = 0
        }
        if nextY + h + pad > atlasH {
            pendingAtlasReset = true
            return nil
        }

        let slotX = nextX
        let slotY = nextY
        shelfX = nextX + w + pad
        shelfY = nextY
        shelfRowH = max(nextRowH, h)

        let bpr = w * 4
        var buf = [UInt8](repeating: 0, count: bpr * h)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let sctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            // 自顶向下坐标系直接对齐 Metal 纹理 row=0 顶边
            sctx.translateBy(x: 0, y: CGFloat(h))
            sctx.scaleBy(x: 1, y: -1)
            sctx.setShouldAntialias(true)
            sctx.setAllowsFontSmoothing(false)
            draw(sctx)
            return true
        }
        guard ok else { return nil }

        buf.withUnsafeBytes { ptr in
            tex.replace(region: MTLRegionMake2D(slotX, slotY, w, h), mipmapLevel: 0, withBytes: ptr.baseAddress!, bytesPerRow: bpr)
        }
        let invW = 1.0 / Float(atlasW)
        let invH = 1.0 / Float(atlasH)
        let uv = SIMD4<Float>(
            (Float(slotX) + 0.5) * invW,
            (Float(slotY) + 0.5) * invH,
            (Float(slotX + w) - 0.5) * invW,
            (Float(slotY + h) - 0.5) * invH
        )
        return AtlasSlot(uvRect: uv, halfW: halfW, halfH: halfH, contentW: contentW)
    }

    private func keycapSlot(label: String, boxH: CGFloat, skirtH: CGFloat, rx: CGFloat, fontPx: CGFloat, uiScale: CGFloat) -> AtlasSlot? {
        let key = "\(label)|\(Int(round(fontPx)))"
        if let hit = keycapSlots[key] { return hit }
        return autoreleasepool {
            let (line, bounds) = makeLine(text: label, fontSize: fontPx, color: Self.keycapInkColor)
            let cardW = max(round(38 * uiScale), ceil(bounds.width + 18 * uiScale))
            let halfW = ceil(cardW * 0.5 + 5 * uiScale)
            let halfH = ceil(boxH * 0.5 + skirtH + 5 * uiScale)
            let imgW = max(2, Int(halfW * 2))
            let imgH = max(2, Int(halfH * 2))
            guard let slot = bakeAndUploadSlot(imgW: imgW, imgH: imgH, halfW: Float(halfW), halfH: Float(halfH), contentW: Float(cardW), draw: { sctx in
                sctx.translateBy(x: halfW, y: halfH)
                let hw = cardW * 0.5, hh = boxH * 0.5
                let shadowRect = CGRect(x: -hw, y: -hh + skirtH + 2.5 * uiScale, width: cardW, height: boxH)
                sctx.setFillColor(red: 15/255, green: 23/255, blue: 42/255, alpha: 0.14)
                sctx.addPath(CGPath(roundedRect: shadowRect, cornerWidth: rx, cornerHeight: rx, transform: nil))
                sctx.fillPath()

                let skirtRect = CGRect(x: -hw, y: -hh + skirtH, width: cardW, height: boxH)
                sctx.setFillColor(red: 203/255, green: 213/255, blue: 225/255, alpha: 1)
                sctx.setStrokeColor(red: 30/255, green: 41/255, blue: 59/255, alpha: 1)
                sctx.setLineWidth(2.2 * uiScale)
                sctx.addPath(CGPath(roundedRect: skirtRect, cornerWidth: rx, cornerHeight: rx, transform: nil))
                sctx.drawPath(using: .fillStroke)

                let faceRect = CGRect(x: -hw, y: -hh, width: cardW, height: boxH)
                sctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                sctx.addPath(CGPath(roundedRect: faceRect, cornerWidth: rx, cornerHeight: rx, transform: nil))
                sctx.drawPath(using: .fillStroke)

                drawLineCentered(sctx, line: line, bounds: bounds, at: CGPoint(x: 0, y: 1 * uiScale))
            }) else { return nil }
            keycapSlots[key] = slot
            return slot
        }
    }

    private func badgeSlot(text: String, fontSize: CGFloat, tilt: CGFloat, colorKey: String, fill: NSColor) -> AtlasSlot? {
        let fKey = max(8, Int(round(fontSize)))
        let tKey = Int(round(tilt * 20.0))
        let qTilt = CGFloat(tKey) / 20.0
        let key = "\(text)|\(fKey)|\(tKey)|\(colorKey)"
        if let hit = badgeSlots[key] { return hit }
        return autoreleasepool {
            let fSz = CGFloat(fKey)
            let extrude = max(3.0, fSz * 0.12)
            let shadowSW = max(5.0, fSz * 0.24)
            let whiteSW = max(2.2, fSz * 0.09)
            let (shLine, shBounds) = makeLine(text: text, fontSize: fSz, color: Self.badgeShadowColor, strokeWidth: shadowSW)
            let (whLine, whBounds) = makeLine(text: text, fontSize: fSz, color: .white, strokeWidth: whiteSW)
            let (flLine, flBounds) = makeLine(text: text, fontSize: fSz, color: fill)

            let baseW = flBounds.width * 0.58 + fSz * 0.65 + extrude + 10
            let baseH = max(flBounds.height, fSz) * 0.62 + fSz * 0.42 + extrude + 10
            let sinT = abs(sin(qTilt)), cosT = abs(cos(qTilt))
            let halfW = ceil(baseW * cosT + baseH * sinT + 3)
            let halfH = ceil(baseW * sinT + baseH * cosT + 3)
            let imgW = max(2, Int(halfW * 2))
            let imgH = max(2, Int(halfH * 2))
            guard let slot = bakeAndUploadSlot(imgW: imgW, imgH: imgH, halfW: Float(halfW), halfH: Float(halfH), contentW: Float(flBounds.width), draw: { sctx in
                sctx.translateBy(x: halfW, y: halfH)
                sctx.rotate(by: qTilt)
                sctx.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.22, d: 1, tx: 0, ty: 0))
                drawLineCentered(sctx, line: shLine, bounds: shBounds, at: CGPoint(x: extrude * 0.7, y: extrude))
                drawLineCentered(sctx, line: whLine, bounds: whBounds, at: .zero)
                drawLineCentered(sctx, line: flLine, bounds: flBounds, at: .zero)
            }) else { return nil }
            badgeSlots[key] = slot
            return slot
        }
    }

    private func getAngerSlot(radius: CGFloat) -> AtlasSlot? {
        if let hit = angerSlot { return hit }
        return autoreleasepool {
            let half = ceil(radius * 1.45 + 4)
            let dim = max(4, Int(half * 2))
            guard let slot = bakeAndUploadSlot(imgW: dim, imgH: dim, halfW: Float(half), halfH: Float(half), contentW: Float(dim), draw: { sctx in
                sctx.translateBy(x: half, y: half)
                sctx.rotate(by: -0.12)
                sctx.setLineCap(.round)
                let g = radius * 0.24
                let signs: [(CGFloat, CGFloat)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
                let passes: [(CGFloat, (CGFloat, CGFloat, CGFloat))] = [
                    (radius * 0.46, (24/255, 18/255, 30/255)),
                    (radius * 0.25, (239/255, 68/255, 68/255)),
                ]
                for (lw, rgb) in passes {
                    sctx.setStrokeColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
                    sctx.setLineWidth(lw)
                    for (sx, sy) in signs {
                        sctx.beginPath()
                        sctx.move(to: CGPoint(x: sx * g, y: sy * radius))
                        sctx.addQuadCurve(to: CGPoint(x: sx * radius, y: sy * g), control: CGPoint(x: sx * g * 1.15, y: sy * g * 1.15))
                        sctx.strokePath()
                    }
                }
            }) else { return nil }
            angerSlot = slot
            return slot
        }
    }

    // ---------------- 每帧写入当前飞行帧槽位的 GPU 共享缓冲 ----------------
    func prepareFrame(width w: Int, height h: Int, ctrl: ComboFeverController, anchors: ComboRenderAnchors, showKeyBubbles: Bool, frameSlot: Int = 0) {
        let slotIdx = frameSlot % Self.ringSlots
        activeSlot = slotIdx
        geoVertexCount = 0
        spriteInstanceCount = 0
        atlasWriteFrozenForFrame = false
        guard ctrl.hasActiveVisuals(showKeyBubbles: showKeyBubbles) else { return }

        let geoPtr = geoBuffer.contents().advanced(by: geoByteOffset(for: slotIdx)).bindMemory(to: HudGeoVertex.self, capacity: maxGeoVerts)
        let sprPtr = spriteBuffer.contents().advanced(by: spriteByteOffset(for: slotIdx)).bindMemory(to: HudSpriteInstance.self, capacity: maxSprites)
        var gCount = 0
        var sCount = 0

        @inline(__always)
        func pushTri(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ col: SIMD4<Float>) {
            guard gCount + 3 <= maxGeoVerts else { return }
            geoPtr[gCount]     = HudGeoVertex(posPx: a, uv: .zero, color: col, mode: 0, param: 0)
            geoPtr[gCount + 1] = HudGeoVertex(posPx: b, uv: .zero, color: col, mode: 0, param: 0)
            geoPtr[gCount + 2] = HudGeoVertex(posPx: c, uv: .zero, color: col, mode: 0, param: 0)
            gCount += 3
        }

        @inline(__always)
        func pushQuad(_ cx: Float, _ cy: Float, _ rx: Float, _ ry: Float, _ col: SIMD4<Float>, mode: Float, param: Float = 0) {
            guard gCount + 6 <= maxGeoVerts else { return }
            let p0 = SIMD2<Float>(cx - rx, cy - ry)
            let p1 = SIMD2<Float>(cx + rx, cy - ry)
            let p2 = SIMD2<Float>(cx - rx, cy + ry)
            let p3 = SIMD2<Float>(cx + rx, cy + ry)
            geoPtr[gCount]     = HudGeoVertex(posPx: p0, uv: SIMD2(-1, -1), color: col, mode: mode, param: param)
            geoPtr[gCount + 1] = HudGeoVertex(posPx: p1, uv: SIMD2( 1, -1), color: col, mode: mode, param: param)
            geoPtr[gCount + 2] = HudGeoVertex(posPx: p2, uv: SIMD2(-1,  1), color: col, mode: mode, param: param)
            geoPtr[gCount + 3] = HudGeoVertex(posPx: p1, uv: SIMD2( 1, -1), color: col, mode: mode, param: param)
            geoPtr[gCount + 4] = HudGeoVertex(posPx: p3, uv: SIMD2( 1,  1), color: col, mode: mode, param: param)
            geoPtr[gCount + 5] = HudGeoVertex(posPx: p2, uv: SIMD2(-1,  1), color: col, mode: mode, param: param)
            gCount += 6
        }

        @inline(__always)
        func pushSegment(_ a: SIMD2<Float>, _ b: SIMD2<Float>, halfW: Float, _ col: SIMD4<Float>) {
            let d = b - a
            let lenSq = simd_length_squared(d)
            guard lenSq > 1e-4, gCount + 6 <= maxGeoVerts else { return }
            let invLen = 1.0 / sqrt(lenSq)
            let n = SIMD2<Float>(-d.y * invLen * halfW, d.x * invLen * halfW)
            let p0 = a - n, p1 = a + n, p2 = b - n, p3 = b + n
            geoPtr[gCount]     = HudGeoVertex(posPx: p0, uv: .zero, color: col, mode: 0, param: 0)
            geoPtr[gCount + 1] = HudGeoVertex(posPx: p1, uv: .zero, color: col, mode: 0, param: 0)
            geoPtr[gCount + 2] = HudGeoVertex(posPx: p2, uv: .zero, color: col, mode: 0, param: 0)
            geoPtr[gCount + 3] = HudGeoVertex(posPx: p1, uv: .zero, color: col, mode: 0, param: 0)
            geoPtr[gCount + 4] = HudGeoVertex(posPx: p3, uv: .zero, color: col, mode: 0, param: 0)
            geoPtr[gCount + 5] = HudGeoVertex(posPx: p2, uv: .zero, color: col, mode: 0, param: 0)
            gCount += 6
        }

        @inline(__always)
        func pushSprite(_ slot: AtlasSlot, cx: Float, cy: Float, scale: Float, alpha: Float) {
            guard sCount < maxSprites else { return }
            sprPtr[sCount] = HudSpriteInstance(
                rectPx: SIMD4<Float>(cx, cy, slot.halfW * scale, slot.halfH * scale),
                uvRect: slot.uvRect,
                alpha: alpha
            )
            sCount += 1
        }

        let fw = Float(w)
        let fh = Float(h)
        let uiScale = clampf(fh / 720.0, 0.68, 2.2)
        syncScaleAndPendingReset(CGFloat(uiScale))
        let t = ctrl.animTime
        let kbTopY = Float(min(anchors.kbTopLeft.y, anchors.kbTopRight.y))

        // 1. LV.3 漫画集中线与紫电（纯 GPU 三角形与圆角线段）
        if ctrl.tier == 3 {
            let cx = Float(anchors.heroCenter.x)
            let cy = Float(anchors.heroCenter.y)
            let maxR = hypot(fw, fh) * 0.75
            let innerR = min(fw, fh) * 0.44
            var lineRng = Mulberry32(state: UInt32(max(0, Int(floor(t * 10)))) &* 31 &+ 7)
            let colPurple = SIMD4<Float>(192/255, 38/255, 211/255, 0.18)
            let colDark   = SIMD4<Float>(30/255, 10/255, 60/255, 0.11)
            for i in 0..<40 {
                let clusterBase = (Float(i / 3) / 14.0) * Float.pi * 2.0
                let a = clusterBase + (lineRng.next() - 0.5) * 0.14
                if sin(a) > 0.78 && abs(cos(a)) < 0.45 { continue }
                let r0 = innerR * (0.86 + lineRng.next() * 0.34)
                let sp = 0.0022 + lineRng.next() * 0.0065
                let p0 = SIMD2<Float>(cx + cos(a) * r0, cy + sin(a) * r0)
                let p1 = SIMD2<Float>(cx + cos(a - sp) * maxR, cy + sin(a - sp) * maxR)
                let p2 = SIMD2<Float>(cx + cos(a + sp) * maxR, cy + sin(a + sp) * maxR)
                pushTri(p0, p1, p2, (i % 4 == 0) ? colPurple : colDark)
            }

            let boltSeed = UInt32(max(0, Int(floor(t * 14))))
            let cfgs: [(Float, Float, Float, Float, Float)] = [
                (-245, 30,  -1.15, -0.85, 1.05),
                ( 245, 15,   1.20, -0.80, 1.00),
                (-265, 155, -1.30,  0.15, 0.90),
                ( 260, 145,  1.25,  0.18, 0.90),
                (-185, 225,  1.45,  0.06, 0.72),
            ]
            let cBoltOuter = SIMD4<Float>(46/255, 8/255, 84/255, 1.0)
            let cBoltMid   = SIMD4<Float>(217/255, 70/255, 239/255, 1.0)
            let cBoltCore  = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
            for (b, cfg) in cfgs.enumerated() {
                var rng = Mulberry32(state: boltSeed &* 97 &+ UInt32(b) &* 61 &+ 23)
                boltPts.removeAll(keepingCapacity: true)
                boltPts.append(SIMD2<Float>(cx + cfg.0 * uiScale, cy + cfg.1 * uiScale))
                for s in 1...6 {
                    let zig: Float = (s % 2 == 0 ? 1.0 : -1.0) * (12.0 + rng.next() * 16.0)
                    let prev = boltPts[s - 1]
                    boltPts.append(SIMD2<Float>(
                        prev.x + (cfg.2 * 22 - cfg.3 * zig * 0.5) * cfg.4 * uiScale,
                        prev.y + (cfg.3 * 22 + cfg.2 * zig * 0.5) * cfg.4 * uiScale
                    ))
                }
                let bw = 4.5 * cfg.4 * uiScale
                let passes: [(Float, SIMD4<Float>, Bool)] = [
                    (bw * 1.10, cBoltOuter, true),
                    (bw * 0.70, cBoltMid, true),
                    (bw * 0.28, cBoltCore, false),
                ]
                for (hw, col, joints) in passes {
                    for s in 0..<(boltPts.count - 1) {
                        pushSegment(boltPts[s], boltPts[s + 1], halfW: hw, col)
                    }
                    if joints {
                        for pt in boltPts {
                            pushQuad(pt.x, pt.y, hw * 1.05, hw * 1.05, col, mode: 1)
                        }
                    }
                }
            }
        }

        // 2. 蛙舌击中椭圆冲击环（GPU 距离场抗锯齿环）
        for kp in ctrl.popups {
            if case .limb(.tongue) = kp.effector, kp.age < 0.22 {
                let p = clampf(kp.age / 0.22, 0, 1)
                let hit = anchors.projectWorld(kp.worldPos - SIMD3<Float>(0, 0.04, 0))
                let hx = Float(hit.x), hy = Float(hit.y)
                let alpha = 1.0 - p * 0.55
                let rx1 = (16 + 26 * p) * uiScale, ry1 = (8 + 13 * p) * uiScale
                let lw1 = 3.2 * (1 - p * 0.5) * uiScale
                pushQuad(hx, hy, rx1 + lw1 * 0.5, ry1 + lw1 * 0.5, SIMD4(251/255, 113/255, 133/255, alpha), mode: 2, param: max(0.45, 1.0 - lw1 / max(4, ry1)))
                let rx2 = (10 + 18 * p) * uiScale, ry2 = (5 + 9 * p) * uiScale
                let lw2 = 2.0 * uiScale
                pushQuad(hx, hy, rx2 + lw2 * 0.5, ry2 + lw2 * 0.5, SIMD4(1, 1, 1, alpha), mode: 2, param: max(0.45, 1.0 - lw2 / max(4, ry2)))
            }
        }

        // 3. 星火光点（双层柔和径向光晕）
        let kbL = SIMD2<Float>(Float(anchors.kbTopLeft.x), Float(anchors.kbTopLeft.y))
        let kbR = SIMD2<Float>(Float(anchors.kbTopRight.x), Float(anchors.kbTopRight.y))
        for sp in ctrl.sparks {
            let p = clampf(sp.age / sp.dur, 0, 1)
            let u = sp.xNorm + 0.5
            let ox = kbL.x + (kbR.x - kbL.x) * u
            let oy = kbL.y + (kbR.y - kbL.y) * u
            let sx = ox + sp.vx * sp.age * uiScale
            let sy = oy + sp.vy * sp.age * uiScale
            let rad = sp.size * uiScale * (1 - p * 0.4)
            let a = (1 - p) * 0.85
            pushQuad(sx, sy, rad * 2.1, rad * 2.1, SIMD4(Float(sp.color.0), Float(sp.color.1), Float(sp.color.2), a * 0.38), mode: 1)
            pushQuad(sx, sy, rad * 0.78, rad * 0.78, SIMD4(1, 1, 1, a), mode: 1)
        }

        // 4. 右侧漫感星爆（GPU 9 角星）
        for b in ctrl.bursts {
            let p = clampf(b.age / b.dur, 0, 1)
            let bx = b.normX * fw
            let by = b.normY * fh
            let rad = (16 + 10 * sin(p * Float.pi)) * b.scale * uiScale
            let alpha = (1 - p * 0.8) * 0.85
            let steps = b.rays * 2
            let center = SIMD2<Float>(bx, by)
            let colBorder = SIMD4<Float>(82/255, 82/255, 91/255, alpha)
            let colFill   = SIMD4<Float>(1, 1, 1, alpha)
            let borderPad = 2.2 * uiScale
            for pass in 0..<2 {
                let extra = pass == 0 ? borderPad : 0.0
                let col = pass == 0 ? colBorder : colFill
                for i in 0..<steps {
                    let a0 = (Float(i) / Float(steps)) * Float.pi * 2 + 0.2
                    let a1 = (Float(i + 1) / Float(steps)) * Float.pi * 2 + 0.2
                    let r0 = (i % 2 == 0 ? rad : rad * 0.44) + extra
                    let r1 = ((i + 1) % 2 == 0 ? rad : rad * 0.44) + extra
                    pushTri(center, SIMD2(bx + cos(a0) * r0, by + sin(a0) * r0), SIMD2(bx + cos(a1) * r1, by + sin(a1) * r1), col)
                }
            }
        }

        // 5. 悬浮立体白键帽气泡（图集实例化贴图 + 防重叠推开）
        if showKeyBubbles && !ctrl.popups.isEmpty {
            let boxH = CGFloat(round(38 * uiScale))
            let skirtH = CGFloat(round(5 * uiScale))
            let rx = CGFloat(round(8 * uiScale))
            let mainFontPx = CGFloat(round(21 * uiScale))
            let subFontPx = CGFloat(round(15 * uiScale))
            let minGap = round(7 * uiScale)

            cardScratch.removeAll(keepingCapacity: true)
            for kp in ctrl.popups {
                let p = clampf(kp.age / kp.dur, 0, 1)
                let popScale: Float
                if kp.held {
                    popScale = kp.age < 0.12
                        ? 0.72 + (kp.age / 0.12) * 0.34
                        : 1.0 + 0.015 * sin(t * 9 + Float(kp.id))
                } else if p < 0.14 {
                    popScale = 0.68 + (p / 0.14) * 0.40
                } else if p < 0.30 {
                    popScale = 1.08 - ((p - 0.14) / 0.16) * 0.08
                } else {
                    popScale = 1.0
                }
                let alpha: Float = kp.held ? 1.0 : (p > 0.70 ? max(0, 1 - (p - 0.70) / 0.30) : 1.0)
                let fontPx = kp.label.count >= 3 ? subFontPx : mainFontPx
                guard let slot = keycapSlot(label: kp.label, boxH: boxH, skirtH: skirtH, rx: rx, fontPx: fontPx, uiScale: CGFloat(uiScale)) else {
                    continue
                }
                let cardW = slot.contentW
                let rawScr = anchors.projectWorld(kp.worldPos)
                let rawX = Float(rawScr.x)
                let floatLift = (kp.held ? 24.0 : 20.0 + kp.age * 22.0) * uiScale
                let clampedX = clampf(rawX, cardW * 0.5 + 16 * uiScale, fw - cardW * 0.5 - 16 * uiScale)
                cardScratch.append(CardLayout(slot: slot, rawX: rawX, x: clampedX, y: Float(rawScr.y) - floatLift, w: cardW, popScale: popScale, alpha: alpha))
            }

            if cardScratch.count > 1 {
                cardScratch.sort { $0.x < $1.x }
                for _ in 0..<5 {
                    for i in 0..<(cardScratch.count - 1) {
                        let req = (cardScratch[i].w + cardScratch[i + 1].w) * 0.5 + minGap
                        let dx = cardScratch[i + 1].x - cardScratch[i].x
                        if dx < req {
                            let push = (req - dx) * 0.5
                            cardScratch[i].x -= push
                            cardScratch[i + 1].x += push
                        }
                    }
                    for i in cardScratch.indices {
                        cardScratch[i].x = clampf(cardScratch[i].x, cardScratch[i].rawX - 24 * uiScale, cardScratch[i].rawX + 24 * uiScale)
                        cardScratch[i].x = clampf(cardScratch[i].x, cardScratch[i].w * 0.5 + 16 * uiScale, fw - cardScratch[i].w * 0.5 - 16 * uiScale)
                    }
                }
            }

            for c in cardScratch {
                pushSprite(c.slot, cx: c.x, cy: c.y, scale: c.popScale, alpha: c.alpha)
            }
        }

        // 6. 漫感等级徽章与青筋（四角外排布局：主徽章停靠头顶上方左右天窗，拟声词停靠左右下外侧翼，任何宽高比均清晰可读且绝不挡脸）
        let edgeMargin = 14.0 * uiScale
        let heroX = Float(anchors.heroCenter.x)
        let topZoneW = max(92 * uiScale, fw * 0.36 - edgeMargin)
        let sideLeftW = max(72 * uiScale, min(fw * 0.25, heroX - fh * 0.22 - edgeMargin))
        let sideRightW = max(72 * uiScale, min(fw * 0.25, (fw - edgeMargin) - (heroX + fh * 0.22)))

        func pushCornerLeft(_ s: AtlasSlot, cy: Float, maxW: Float, baseScale: Float, alpha: Float) {
            let fit = min(1.0, maxW / max(1.0, s.halfW * 2.0 * baseScale))
            let sc = baseScale * fit
            let yClamped = clampf(cy, edgeMargin + s.halfH * sc, max(edgeMargin + s.halfH * sc, kbTopY - s.halfH * sc - 8 * uiScale))
            pushSprite(s, cx: edgeMargin + s.halfW * sc, cy: yClamped, scale: sc, alpha: alpha)
        }
        func pushCornerRight(_ s: AtlasSlot, cy: Float, maxW: Float, baseScale: Float, alpha: Float) {
            let fit = min(1.0, maxW / max(1.0, s.halfW * 2.0 * baseScale))
            let sc = baseScale * fit
            let yClamped = clampf(cy, edgeMargin + s.halfH * sc, max(edgeMargin + s.halfH * sc, kbTopY - s.halfH * sc - 8 * uiScale))
            pushSprite(s, cx: fw - edgeMargin - s.halfW * sc, cy: yClamped, scale: sc, alpha: alpha)
        }

        if ctrl.tier >= 1 {
            let tierBounce = 1.0 + 0.03 * sin(t * 12)
            let badgeText = ctrl.tier == 3 ? "LV.3 MAX!" : (ctrl.tier == 2 ? "LV.2" : "LV.1")
            let topBadgeY = max(edgeMargin + 22 * uiScale, fh * (ctrl.tier == 3 ? 0.105 : 0.14))
            if let s = badgeSlot(
                text: badgeText,
                fontSize: CGFloat((ctrl.tier == 3 ? 25 : 20) * uiScale),
                tilt: -0.07,
                colorKey: ctrl.tier == 3 ? "b3" : "b1",
                fill: ctrl.tier == 3 ? Self.badgeAmberColor : Self.badgeYellowColor
            ) {
                pushCornerLeft(s, cy: topBadgeY, maxW: topZoneW, baseScale: tierBounce, alpha: 0.98)
            }

            if ctrl.tier == 3 {
                if let s = badgeSlot(text: "極·限界突破!!", fontSize: CGFloat(24 * uiScale), tilt: 0.07, colorKey: "bm", fill: Self.badgeMagentaColor) {
                    pushCornerRight(s, cy: topBadgeY, maxW: topZoneW, baseScale: 1.0 + 0.03 * cos(t * 15), alpha: 0.98)
                }
                let sfx = Int(floor(t * 1.5)) % 2 == 0 ? "キィィィン!!" : "ゴゴゴッ!!"
                let lowerY = min(fh * 0.58, kbTopY - 38 * uiScale)
                if let s = badgeSlot(text: sfx, fontSize: CGFloat(18 * uiScale), tilt: -0.10, colorKey: "bo", fill: Self.badgeOrangeColor) {
                    pushCornerLeft(s, cy: lowerY, maxW: sideLeftW, baseScale: 1.0 + 0.04 * sin(t * 18), alpha: 0.92)
                }
                if let ang = getAngerSlot(radius: CGFloat(13 * uiScale)) {
                    let angX = min(Float(anchors.angerAnchor.x), heroX - fh * 0.18)
                    let angY = max(edgeMargin + 16 * uiScale, Float(anchors.angerAnchor.y))
                    pushSprite(ang, cx: angX, cy: angY, scale: 1.0 + 0.08 * sin(t * 14), alpha: 0.96)
                }
            }
        }

        // 7. 动态拟声词气泡（LV.3 放右下外侧翼、LV.1/2 放右上角，只保留最新 1 条防叠字遮挡）
        if let co = ctrl.callouts.last {
            let p = clampf(co.age / co.dur, 0, 1)
            let sc: Float = p < 0.16 ? 0.5 + (p / 0.16) * 0.62 : (p < 0.32 ? 1.12 - ((p - 0.16) / 0.16) * 0.12 : 1.0)
            let alpha: Float = (p > 0.74 ? max(0, 1 - (p - 0.74) / 0.26) : 1.0) * 0.90
            let isLv3 = (co.tier == 3)
            let baseY = isLv3
                ? min(fh * 0.58, kbTopY - 38 * uiScale)
                : max(edgeMargin + 22 * uiScale, fh * 0.15)
            if let s = badgeSlot(
                text: co.text,
                fontSize: CGFloat((isLv3 ? 17 : 16) * uiScale),
                tilt: CGFloat(clampf(co.tiltRad, -0.12, 0.12)),
                colorKey: "bl",
                fill: Self.badgeLilacColor
            ) {
                pushCornerRight(s, cy: baseY - p * 8 * uiScale, maxW: isLv3 ? sideRightW : topZoneW, baseScale: sc, alpha: alpha)
            }
        }

        geoVertexCount = gCount
        spriteInstanceCount = sCount
    }

    private static let keycapInkColor = NSColor(srgbRed: 15/255, green: 23/255, blue: 42/255, alpha: 1)
    private static let badgeShadowColor = NSColor(srgbRed: 18/255, green: 6/255, blue: 36/255, alpha: 1)
    private static let badgeAmberColor = NSColor(srgbRed: 245/255, green: 158/255, blue: 11/255, alpha: 1)
    private static let badgeYellowColor = NSColor(srgbRed: 253/255, green: 224/255, blue: 71/255, alpha: 1)
    private static let badgeMagentaColor = NSColor(srgbRed: 232/255, green: 121/255, blue: 249/255, alpha: 1)
    private static let badgeOrangeColor = NSColor(srgbRed: 249/255, green: 115/255, blue: 22/255, alpha: 1)
    private static let badgeLilacColor = NSColor(srgbRed: 216/255, green: 180/255, blue: 254/255, alpha: 1)
}
