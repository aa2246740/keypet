import Foundation
import AppKit
import Metal
import QuartzCore
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd

// 3 帧显式环形槽位池（杜绝 CPU 覆写 GPU 在途缓冲，且支持热切角色包前完整排空）
final class FrameSlotPool {
    let slotCount: Int
    private var freeSlots: [Int]
    private let cond = NSCondition()

    init(slotCount: Int = 3) {
        self.slotCount = slotCount
        self.freeSlots = Array((0..<slotCount).reversed())
    }

    func acquire(timeout: DispatchTime) -> Int? {
        cond.lock()
        defer { cond.unlock() }
        let deadline = Date(timeIntervalSinceNow: Double(timeout.uptimeNanoseconds &- DispatchTime.now().uptimeNanoseconds) / 1e9)
        while freeSlots.isEmpty {
            if !cond.wait(until: deadline) { return nil }
        }
        return freeSlots.removeLast()
    }

    func release(_ slot: Int) {
        cond.lock()
        if !freeSlots.contains(slot) { freeSlots.append(slot) }
        cond.broadcast()
        cond.unlock()
    }

    @discardableResult
    func drain(alreadyHeld: Int = 0, timeoutMs: Int = 300) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        let needed = max(0, slotCount - alreadyHeld)
        let deadline = Date(timeIntervalSinceNow: Double(timeoutMs) / 1000.0)
        while freeSlots.count < needed {
            if !cond.wait(until: deadline) { return false }
        }
        return true
    }
}

final class MetalRenderer: NSObject {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let slotPool = FrameSlotPool(slotCount: 3)
    private var mainThreadHeldSlotCount: Int = 0

    private let simplePso: MTLRenderPipelineState
    private let shadowPso: MTLRenderPipelineState
    private let keycapPso: MTLRenderPipelineState
    private let auraPlumePso: MTLRenderPipelineState
    private let auraFrontPso: MTLRenderPipelineState
    private let auraFloorPso: MTLRenderPipelineState
    private let hudGeoPso: MTLRenderPipelineState
    private let hudSpritePso: MTLRenderPipelineState
    private let heroPso: MTLRenderPipelineState
    private let heroOutlinePso: MTLRenderPipelineState
    private let propPso: MTLRenderPipelineState

    private let depthWriteState: MTLDepthStencilState
    private let depthReadOnlyState: MTLDepthStencilState
    private let depthDisabledState: MTLDepthStencilState
    private let linearSampler: MTLSamplerState
    private let mipSampler: MTLSamplerState
    private let keycapSampler: MTLSamplerState

    let msaaSampleCount: Int
    private var msaaColorTexture: MTLTexture?
    private var depthTexture: MTLTexture?
    private let mainRpd: MTLRenderPassDescriptor

    weak var metalLayer: CAMetalLayer?
    private weak var hostView: NSView?
    private var displayLink: CADisplayLink?

    let combo = ComboFeverController()
    let hudOverlay: ComboHudOverlayRenderer
    private(set) var stage: CharacterStage

    // ProMotion 120 Hz + 0 FPS 休眠核心状态
    var maxActiveFps: Int = 120
    var effectiveMaxActiveFps: Int {
        let screenMax = hostView?.window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 120
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let hwCap = lowPower ? min(60, screenMax) : max(60, min(120, screenMax))
        return max(30, min(maxActiveFps, hwCap))
    }
    private(set) var currentTargetFps: Int = 0
    private var isSuspended: Bool = false
    private var lastFrameTime: Double = CACurrentMediaTime()
    private var lastActivityTime: Double = CACurrentMediaTime()
    private var lastHighRateTime: Double = CACurrentMediaTime()
    private(set) var submittedFrameCount: UInt64 = 0

    var onBeforeFrameStep: ((Float) -> Void)?
    var onAfterFrameRendered: ((UInt64) -> Void)?
    var onPauseStateChanged: ((Bool, Int) -> Void)?
    var reportedTargetFps: Int { currentTargetFps }

    init(initialPack: CharacterPackEntry) throws {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else {
            throw NSError(domain: "KeyPetMetal", code: 1, userInfo: [NSLocalizedDescriptionKey: "Metal unavailable"])
        }
        self.device = dev
        self.commandQueue = q
        // Apple Silicon 片上瓦片内存 4x MSAA（.memoryless 物理内存增量 0 字节，平滑键盘/桌垫/3D 模型/外轮廓锯齿）
        let samples = (dev.supportsFamily(.apple1) && dev.supportsTextureSampleCount(4)) ? 4 : 1
        self.msaaSampleCount = samples

        let lib = try dev.makeLibrary(source: KEYPET_METAL_SHADER_SOURCE, options: nil)
        func makePso(v: String, f: String, blend: Bool, depth: Bool = true) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.rasterSampleCount = samples
            d.vertexFunction = lib.makeFunction(name: v)
            d.fragmentFunction = lib.makeFunction(name: f)
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            if blend {
                d.colorAttachments[0].isBlendingEnabled = true
                d.colorAttachments[0].rgbBlendOperation = .add
                d.colorAttachments[0].alphaBlendOperation = .add
                d.colorAttachments[0].sourceRGBBlendFactor = .one
                d.colorAttachments[0].sourceAlphaBlendFactor = .one
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            if depth { d.depthAttachmentPixelFormat = .depth32Float }
            return try dev.makeRenderPipelineState(descriptor: d)
        }

        simplePso      = try makePso(v: "kp_simple_vert", f: "kp_simple_frag", blend: true)
        shadowPso      = try makePso(v: "kp_shadow_vert", f: "kp_shadow_frag", blend: true)
        keycapPso      = try makePso(v: "kp_keycap_vert", f: "kp_keycap_frag", blend: false)
        auraPlumePso   = try makePso(v: "kp_aura_vert", f: "kp_aura_plume_frag", blend: true)
        auraFrontPso   = try makePso(v: "kp_aura_vert", f: "kp_aura_front_frag", blend: true)
        auraFloorPso   = try makePso(v: "kp_aura_vert", f: "kp_aura_floor_frag", blend: true)
        hudGeoPso      = try makePso(v: "kp_hud_geo_vert", f: "kp_hud_geo_frag", blend: true)
        hudSpritePso   = try makePso(v: "kp_hud_sprite_vert", f: "kp_hud_sprite_frag", blend: true)
        heroPso        = try makePso(v: "kp_hero_vert", f: "kp_hero_frag", blend: false)
        heroOutlinePso = try makePso(v: "kp_hero_outline_vert", f: "kp_hero_outline_frag", blend: true)
        propPso        = try makePso(v: "kp_prop_vert", f: "kp_prop_frag", blend: true)

        let dw = MTLDepthStencilDescriptor(); dw.depthCompareFunction = .lessEqual; dw.isDepthWriteEnabled = true
        depthWriteState = dev.makeDepthStencilState(descriptor: dw)!
        let dr = MTLDepthStencilDescriptor(); dr.depthCompareFunction = .lessEqual; dr.isDepthWriteEnabled = false
        depthReadOnlyState = dev.makeDepthStencilState(descriptor: dr)!
        let dd = MTLDepthStencilDescriptor(); dd.depthCompareFunction = .always; dd.isDepthWriteEnabled = false
        depthDisabledState = dev.makeDepthStencilState(descriptor: dd)!

        let ls = MTLSamplerDescriptor(); ls.minFilter = .linear; ls.magFilter = .linear
        linearSampler = dev.makeSamplerState(descriptor: ls)!
        let ms = MTLSamplerDescriptor()
        ms.minFilter = .linear; ms.magFilter = .linear; ms.mipFilter = .linear
        ms.maxAnisotropy = 8
        mipSampler = dev.makeSamplerState(descriptor: ms)!
        // 键帽图集按 4px 对齐外扩沟槽，保持各向同性三线性过滤（maxAnisotropy=1）并限制最高采样至 mip 2，
        // 避免极低掠射角（如侧视图）下各向异性主轴采样跨出 4px 沟槽
        let ks = MTLSamplerDescriptor()
        ks.minFilter = .linear; ks.magFilter = .linear; ks.mipFilter = .linear
        ks.lodMaxClamp = 2.0
        keycapSampler = dev.makeSamplerState(descriptor: ks)!

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.storeAction = .dontCare
        rpd.depthAttachment.clearDepth = 1.0
        self.mainRpd = rpd

        let asset = try NwskelLoader.loadCharacter(device: dev, url: initialPack.modelURL, manifest: initialPack.manifest)
        self.stage = CharacterStage(device: dev, asset: asset, manifest: initialPack.manifest, manifestURL: initialPack.manifestURL, combo: combo)
        self.hudOverlay = ComboHudOverlayRenderer(device: dev)
        super.init()
        self.hudOverlay.onAtlasWillReset = { [weak self] in self?.drainInFlightFrames() ?? false }
    }

    func attach(to view: NSView) {
        self.hostView = view
        let link = view.displayLink(target: self, selector: #selector(onDisplayLinkTick(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    @discardableResult
    func drainInFlightFrames(timeoutMs: Int = 300) -> Bool {
        slotPool.drain(alreadyHeld: mainThreadHeldSlotCount, timeoutMs: timeoutMs)
    }

    // 零竞态热切换角色包：排空全部 3 个 GPU 在途槽后释放旧缓冲并加载新包，不重启 App、不丢 TCC 权限
    func swapCharacterPack(to pack: CharacterPackEntry, preserveEquipped: [AccessorySlotId: NwpropAsset]) throws {
        let wasCel = stage.isCelStyle
        let wasDrama = stage.dramaLevel
        let wasBubbles = stage.showKeyBubbles
        let wasTheme = stage.deskRig.caseTheme
        let wasPrivacy = stage.privacyMode
        let wasSilenced = stage.shouldSilenceKeyInput
        let wasStopCb = stage.onStopWindowMotionForPrivacy

        _ = drainInFlightFrames(timeoutMs: 400)
        let newAsset = try NwskelLoader.loadCharacter(device: device, url: pack.modelURL, manifest: pack.manifest)
        let nextStage = CharacterStage(device: device, asset: newAsset, manifest: pack.manifest, manifestURL: pack.manifestURL, combo: combo)
        nextStage.isCelStyle = wasCel
        nextStage.dramaLevel = wasDrama
        nextStage.showKeyBubbles = wasBubbles
        nextStage.deskRig.setTheme(wasTheme)
        nextStage.shouldSilenceKeyInput = wasSilenced
        nextStage.onStopWindowMotionForPrivacy = wasStopCb
        for (slot, prop) in preserveEquipped { nextStage.equipProp(prop, in: slot) }
        if wasPrivacy { nextStage.setPrivacyMode(true, snapPose: true) }
        self.stage = nextStage
        markNeedsRedraw()
    }

    func setSuspended(_ suspended: Bool) {
        if isSuspended == suspended { return }
        isSuspended = suspended
        if suspended { pauseDisplayLink() }
        else { lastFrameTime = CACurrentMediaTime(); markNeedsRedraw() }
    }

    var isDisplayLinkPaused: Bool { displayLink?.isPaused ?? (currentTargetFps == 0) }

    func wake(immediateRender: Bool = false) {
        if isSuspended { return }
        let now = CACurrentMediaTime()
        lastActivityTime = now; lastHighRateTime = now
        let wasSleeping = (currentTargetFps == 0)
        setTargetFps(effectiveMaxActiveFps)
        if immediateRender && wasSleeping { renderTick() }
    }

    func wakeForMouseMove() {
        if isSuspended { return }
        let now = CACurrentMediaTime()
        lastActivityTime = now; lastHighRateTime = now
        let cap = effectiveMaxActiveFps
        if currentTargetFps < cap { setTargetFps(cap) }
    }

    func markNeedsRedraw() {
        if isSuspended { return }
        let now = CACurrentMediaTime()
        lastActivityTime = now; lastHighRateTime = now
        renderTick()
        setTargetFps(effectiveMaxActiveFps)
    }

    func renderSingleFramePreservingPause() {
        if isSuspended { return }
        renderTick(preservePausedState: true)
    }

    func stop() {
        pauseDisplayLink()
        displayLink?.invalidate()
        displayLink = nil
    }

    private func pauseDisplayLink() {
        let wasPaused = (displayLink?.isPaused ?? true) && currentTargetFps == 0
        displayLink?.isPaused = true
        currentTargetFps = 0
        if !wasPaused { onPauseStateChanged?(true, 0) }
    }

    private func setTargetFps(_ fps: Int) {
        if isSuspended || fps <= 0 { pauseDisplayLink(); return }
        if currentTargetFps == fps && displayLink?.isPaused == false { return }
        let wasPaused = (displayLink?.isPaused ?? true) || currentTargetFps == 0
        currentTargetFps = fps
        guard let link = displayLink else { return }
        let f = Float(fps)
        let minF: Float = (fps >= 100) ? 80.0 : ((fps >= 50) ? 48.0 : max(20.0, f * 0.8))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: minF, maximum: f, preferred: f)
        if link.isPaused {
            lastFrameTime = CACurrentMediaTime()
            link.isPaused = false
        }
        if wasPaused { onPauseStateChanged?(false, fps) }
    }

    @objc private func onDisplayLinkTick(_ sender: CADisplayLink) { renderTick() }

    private func ensureRenderTargets(width: Int, height: Int) {
        let needDepth = (depthTexture?.width != width || depthTexture?.height != height)
        let needMsaa = (msaaSampleCount > 1) && (msaaColorTexture?.width != width || msaaColorTexture?.height != height)
        if needDepth {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
            d.textureType = (msaaSampleCount > 1) ? .type2DMultisample : .type2D
            d.sampleCount = msaaSampleCount
            d.usage = [.renderTarget]
            // Apple Silicon 片上瓦片内存深度缓冲（物理内存 0 字节）
            d.storageMode = device.supportsFamily(.apple1) ? .memoryless : .private
            depthTexture = device.makeTexture(descriptor: d)
        }
        if needMsaa {
            let m = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            m.textureType = .type2DMultisample
            m.sampleCount = msaaSampleCount
            m.usage = [.renderTarget]
            // Apple Silicon 片上瓦片内存 4x MSAA 颜色缓冲（物理内存 0 字节）
            m.storageMode = .memoryless
            msaaColorTexture = device.makeTexture(descriptor: m)
        }
    }

    func renderTick(preservePausedState: Bool = false) {
        autoreleasepool {
            guard !isSuspended, let layer = metalLayer else { return }
            let wasPaused = isDisplayLinkPaused
            if let win = hostView?.window, !win.isVisible || !win.occlusionState.contains(.visible) {
                pauseDisplayLink(); return
            }
            let now = CACurrentMediaTime()
            let dt = clampf(Float(now - lastFrameTime), 0.001, 0.05)
            lastFrameTime = now

            let ds = layer.drawableSize
            let dw = Int(ds.width), dh = Int(ds.height)
            guard dw >= 4 && dh >= 4 else { return }
            ensureRenderTargets(width: dw, height: dh)
            guard let depthTex = depthTexture else { return }

            onBeforeFrameStep?(dt)
            let idleSec = now - lastActivityTime
            if idleSec < 0.8 {
                let (nx, ny) = InputMonitor.normalizedCursorOnCurrentScreen()
                stage.syncPassiveCursor(nx: nx, ny: ny)
            }

            guard let slot = slotPool.acquire(timeout: .now() + .milliseconds(8)) else { return }
            mainThreadHeldSlotCount = 1

            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            stage.updateCamera(aspect: Float(dw) / Float(dh), viewportPx: SIMD2<Float>(Float(dw), Float(dh)))
            stage.step(dt, frameSlot: slot, lowPowerMode: lowPower)
            let showB = stage.effectiveShowKeyBubbles
            if combo.hasActiveVisuals(showKeyBubbles: showB) {
                let anchors = stage.projectedAnchors(canvasW: CGFloat(dw), canvasH: CGFloat(dh))
                hudOverlay.prepareFrame(width: dw, height: dh, ctrl: combo, anchors: anchors, showKeyBubbles: showB, frameSlot: slot)
            } else {
                hudOverlay.clearIfNeeded()
            }

            guard let drawable = layer.nextDrawable(), let cmd = commandQueue.makeCommandBuffer() else {
                mainThreadHeldSlotCount = 0; slotPool.release(slot); return
            }
            if msaaSampleCount > 1 {
                guard let msaaTex = msaaColorTexture else {
                    mainThreadHeldSlotCount = 0; slotPool.release(slot); return
                }
                mainRpd.colorAttachments[0].texture = msaaTex
                mainRpd.colorAttachments[0].resolveTexture = drawable.texture
                mainRpd.colorAttachments[0].storeAction = .multisampleResolve
            } else {
                mainRpd.colorAttachments[0].texture = drawable.texture
                mainRpd.colorAttachments[0].resolveTexture = nil
                mainRpd.colorAttachments[0].storeAction = .store
            }
            mainRpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            mainRpd.depthAttachment.texture = depthTex
            guard let enc = cmd.makeRenderCommandEncoder(descriptor: mainRpd) else {
                mainThreadHeldSlotCount = 0; slotPool.release(slot); return
            }
            encodeScene(into: enc, viewportW: dw, viewportH: dh, frameSlot: slot, viewProjOverride: nil, camPosOverride: nil)
            enc.endEncoding()
            let pool = slotPool
            cmd.addCompletedHandler { _ in pool.release(slot) }
            mainThreadHeldSlotCount = 0
            cmd.present(drawable)
            cmd.commit()
            submittedFrameCount &+= 1
            onAfterFrameRendered?(stage.poseGeneration)

            let busy = !stage.isSettled()
            let desiredFps = (busy || (now - lastHighRateTime) < 0.35 || idleSec < 0.35 || stage.isDragging || stage.isWindowLocomoting)
                ? effectiveMaxActiveFps : 0
            if preservePausedState && wasPaused { pauseDisplayLink() }
            else { setTargetFps(desiredFps) }
        }
    }

    func encodeScene(into enc: MTLRenderCommandEncoder, viewportW dw: Int, viewportH dh: Int, frameSlot slot: Int, viewProjOverride: simd_float4x4?, camPosOverride: SIMD3<Float>?) {
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(dw), height: Double(dh), znear: 0, zfar: 1))
        // glTF 2.0 与程序化网格统一为右手系 CCW 正面绕序，必须显式声明防止 Metal 默认 CW 导致正面被剔除
        enc.setFrontFacing(.counterClockwise)
        let keyDir = simd_normalize(SIMD3<Float>(0.42, 0.72, 0.72))
        let fillDir = simd_normalize(SIMD3<Float>(-0.66, 0.36, 0.58))
        let rimDir = simd_normalize(SIMD3<Float>(-0.28, 0.62, -0.74))
        let cp = camPosOverride ?? stage.cameraPos
        var fu = FrameUniforms(
            viewProj: viewProjOverride ?? stage.viewProj,
            cameraPos: SIMD4<Float>(cp.x, cp.y, cp.z, 1),
            keyDir: SIMD4<Float>(keyDir.x, keyDir.y, keyDir.z, 0),
            fillDir: SIMD4<Float>(fillDir.x, fillDir.y, fillDir.z, 0),
            rimDir: SIMD4<Float>(rimDir.x, rimDir.y, rimDir.z, 0),
            time: stage.shaderTime
        )

        // 1. 柔化阴影
        enc.setRenderPipelineState(shadowPso)
        enc.setDepthStencilState(depthReadOnlyState)
        enc.setCullMode(.none)
        let shW: Float = stage.trayBlend > 0.5 ? stage.deskRig.metrics.padW * 1.12 : 0.72
        let shD: Float = stage.trayBlend > 0.5 ? 0.55 : 0.50
        let shY: Float = stage.trayBlend > 0.5 ? (stage.deskRig.metrics.topNearY - 0.24) : 0.002
        let shZ: Float = stage.trayBlend > 0.5 ? (stage.deskRig.metrics.nearZ + 0.14) : 0.0
        var su = SimpleUniforms(modelMatrix: mat4Translation(stage.trayBlend > 0.5 ? stage.deskRig.metrics.padCenterX : 0, shY, shZ) * mat4RotationX(-.pi * 0.5) * mat4Scale(shW, shD, 1), baseColor: SIMD4(0.05, 0.06, 0.09, 1), emissive: .zero, roughness: 1, unlit: 1, opacity: 0.18)
        enc.setVertexBuffer(stage.shadowQuadMesh.vertexBuffer, offset: 0, index: 0)
        enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        enc.setVertexBytes(&su, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
        enc.setFragmentBytes(&su, length: MemoryLayout<SimpleUniforms>.stride, index: 2)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: stage.shadowQuadMesh.indexCount, indexType: .uint32, indexBuffer: stage.shadowQuadMesh.indexBuffer, indexBufferOffset: 0)

        // 2. NWH8 v2 角色本体（多材质合并单次 draw call）
        var hu = stage.buildHeroUniforms(cameraPos: cp)
        let skinOff = stage.skinMatrixByteOffset(for: slot)
        enc.setRenderPipelineState(heroPso)
        enc.setDepthStencilState(depthWriteState)
        enc.setCullMode(.back)
        enc.setVertexBuffer(stage.asset.vertexBuffer, offset: 0, index: 0)
        enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        enc.setVertexBytes(&hu, length: MemoryLayout<KeyPetUniforms>.stride, index: 2)
        enc.setVertexBuffer(stage.asset.morphBuffer, offset: 0, index: 3)
        enc.setVertexBuffer(stage.skinMatrixBuffer, offset: skinOff, index: 4)
        enc.setFragmentBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        enc.setFragmentBytes(&hu, length: MemoryLayout<KeyPetUniforms>.stride, index: 2)
        enc.setFragmentTexture(stage.asset.baseColorTexture, index: 0)
        enc.setFragmentSamplerState(mipSampler, index: 0)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: stage.asset.indexCount, indexType: stage.asset.indexType, indexBuffer: stage.asset.indexBuffer, indexBufferOffset: 0)

        // 3. 可选 Cel 反法线外描边（单次 draw call，瞳孔与嘴缝自动跳过）
        if stage.isCelStyle {
            enc.setRenderPipelineState(heroOutlinePso)
            enc.setCullMode(.front)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: stage.asset.indexCount, indexType: stage.asset.indexType, indexBuffer: stage.asset.indexBuffer, indexBufferOffset: 0)
            enc.setCullMode(.back)
        }

        // 4. 悬浮桌垫 + 65% 机械键盘 + 3D 小鼠标
        if stage.manifest.desk.enabled && stage.trayBlend > 0.02 {
            let tm = stage.deskRig.trayWorldMatrix(trayBlend: stage.trayBlend)
            enc.setRenderPipelineState(simplePso)
            enc.setDepthStencilState(depthWriteState)
            enc.setCullMode(.back)
            enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.setFragmentBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            stage.deskRig.drawSimpleParts(into: enc, trayMatrix: tm, opacity: stage.trayBlend)

            enc.setRenderPipelineState(keycapPso)
            var ku = KeycapGroupUniforms(
                kbModelMatrix: tm,
                keyDir: SIMD4<Float>(simd_normalize(SIMD3<Float>(2.1, 4.3, 3.8)), 0),
                fillDir: SIMD4<Float>(simd_normalize(SIMD3<Float>(-2.4, 2.1, 2.6)), 0)
            )
            enc.setVertexBuffer(stage.deskRig.unitKeycapMesh.vertexBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.setVertexBytes(&ku, length: MemoryLayout<KeycapGroupUniforms>.stride, index: 2)
            enc.setVertexBuffer(stage.deskRig.keyInstanceBuffer, offset: stage.deskRig.keyInstanceByteOffset(for: slot), index: 3)
            enc.setFragmentBytes(&ku, length: MemoryLayout<KeycapGroupUniforms>.stride, index: 2)
            enc.setFragmentTexture(stage.deskRig.kbAtlasTexture, index: 0)
            // 使用各向同性且 lodMaxClamp=2 的 keycapSampler，匹配 4px 对齐外扩沟槽
            enc.setFragmentSamplerState(keycapSampler, index: 0)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: stage.deskRig.unitKeycapMesh.indexCount, indexType: .uint32, indexBuffer: stage.deskRig.unitKeycapMesh.indexBuffer, indexBufferOffset: 0, instanceCount: stage.deskRig.keyInstances.count)
        }

        // 5. 等待提示小旗
        enc.setRenderPipelineState(simplePso)
        enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        enc.setFragmentBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        stage.drawWaitingFlagIfNeeded(into: enc)

        // 6. 已装备 .nwprop 挂点饰品（每件 1 draw call，最多 <= 5 件）
        let props = stage.activePropDraws()
        if !props.isEmpty {
            enc.setRenderPipelineState(propPso)
            enc.setDepthStencilState(depthWriteState)
            enc.setCullMode(.back)
            enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            enc.setFragmentBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            let pal = stage.currentPalette
            for (prop, wm) in props {
                func pm(_ i: Int) -> KeyPetMaterialGPU {
                    if i < prop.materials.count {
                        let m = prop.materials[i]
                        return KeyPetMaterialGPU(baseFactor: m.baseFactor, params: SIMD4<Float>(m.roughness, Float(m.flags), 0, 0))
                    }
                    return KeyPetMaterialGPU(baseFactor: SIMD4(1,1,1,1), params: SIMD4(0.5, 0, 0, 0))
                }
                var pu = PropUniforms(modelMatrix: wm, shadowTint: SIMD4(pal.shadowVec.x, pal.shadowVec.y, pal.shadowVec.z, 1), params: SIMD4(stage.isCelStyle ? 1 : 0, 0, 1, 0), mat0: pm(0), mat1: pm(1), mat2: pm(2), mat3: pm(3))
                enc.setVertexBuffer(prop.vertexBuffer, offset: 0, index: 0)
                enc.setVertexBytes(&pu, length: MemoryLayout<PropUniforms>.stride, index: 2)
                enc.setFragmentBytes(&pu, length: MemoryLayout<PropUniforms>.stride, index: 2)
                enc.drawIndexedPrimitives(type: .triangle, indexCount: prop.indexCount, indexType: .uint16, indexBuffer: prop.indexBuffer, indexBufferOffset: 0)
            }
        }

        // 7. LV.3 三层暗核紫焰觉醒特效（背焰 + 脚下魔法阵冲击波 + 前景火舌）
        if stage.awakenGlow > 0.03 && !stage.privacyMode {
            enc.setDepthStencilState(depthReadOnlyState)
            enc.setCullMode(.none)
            enc.setVertexBytes(&fu, length: MemoryLayout<FrameUniforms>.stride, index: 1)
            let hx = stage.hipsWorldX
            let seated = stage.sitBlend
            let animT = stage.shaderTime
            let plumeY = mixf(0.80, 0.66, seated)
            let scY: Float = stage.awakenTier >= 3 ? mixf(1.12, 0.96, seated) : 0.78
            let scX: Float = stage.awakenTier >= 3 ? mixf(1.06, 0.94, seated) : 0.80
            var plumeU = AuraUniforms(modelMatrix: mat4Translation(hx, plumeY, -0.24) * mat4Scale(scX, scY, 1), time: animT, intensity: stage.awakenGlow, tier: Float(stage.awakenTier))
            enc.setRenderPipelineState(auraPlumePso)
            enc.setVertexBuffer(stage.auraPlumeMesh.vertexBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&plumeU, length: MemoryLayout<AuraUniforms>.stride, index: 2)
            enc.setFragmentBytes(&plumeU, length: MemoryLayout<AuraUniforms>.stride, index: 2)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: stage.auraPlumeMesh.indexCount, indexType: .uint32, indexBuffer: stage.auraPlumeMesh.indexBuffer, indexBufferOffset: 0)

            if stage.awakenTier >= 3 {
                let rotFloor = mat4RotationX(-.pi * 0.5)
                let floorZ = mixf(0.04, stage.deskRig.metrics.nearZ - 0.04, stage.trayBlend)
                var floorU = AuraUniforms(modelMatrix: mat4Translation(hx, 0.005, floorZ) * rotFloor * mat4Scale(0.68, 0.68, 1), time: animT, intensity: stage.awakenGlow, tier: Float(stage.awakenTier))
                enc.setRenderPipelineState(auraFloorPso)
                enc.setVertexBuffer(stage.auraFloorMesh.vertexBuffer, offset: 0, index: 0)
                enc.setVertexBytes(&floorU, length: MemoryLayout<AuraUniforms>.stride, index: 2)
                enc.setFragmentBytes(&floorU, length: MemoryLayout<AuraUniforms>.stride, index: 2)
                enc.drawIndexedPrimitives(type: .triangle, indexCount: stage.auraFloorMesh.indexCount, indexType: .uint32, indexBuffer: stage.auraFloorMesh.indexBuffer, indexBufferOffset: 0)

                let frontY = mixf(0.30, stage.deskRig.metrics.topNearY - 0.09, seated)
                let frontZ = mixf(0.34, stage.deskRig.metrics.nearZ + 0.10, stage.trayBlend)
                var frontU = AuraUniforms(modelMatrix: mat4Translation(hx - 0.05 * stage.trayBlend, frontY, frontZ) * mat4Scale(0.68, 0.72, 1), time: animT, intensity: stage.awakenGlow, tier: Float(stage.awakenTier))
                enc.setRenderPipelineState(auraFrontPso)
                enc.setVertexBuffer(stage.auraFrontMesh.vertexBuffer, offset: 0, index: 0)
                enc.setVertexBytes(&frontU, length: MemoryLayout<AuraUniforms>.stride, index: 2)
                enc.setFragmentBytes(&frontU, length: MemoryLayout<AuraUniforms>.stride, index: 2)
                enc.drawIndexedPrimitives(type: .triangle, indexCount: stage.auraFrontMesh.indexCount, indexType: .uint32, indexBuffer: stage.auraFrontMesh.indexBuffer, indexBufferOffset: 0)
            }
        }

        // 8. 纯 GPU 2D HUD（按键气泡与连击计数）
        var vpPx = SIMD2<Float>(Float(dw), Float(dh))
        enc.setDepthStencilState(depthDisabledState)
        enc.setCullMode(.none)
        if hudOverlay.geoVertexCount > 0 {
            enc.setRenderPipelineState(hudGeoPso)
            enc.setVertexBuffer(hudOverlay.geoBuffer, offset: hudOverlay.geoByteOffset(for: slot), index: 0)
            enc.setVertexBytes(&vpPx, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: hudOverlay.geoVertexCount)
        }
        if hudOverlay.spriteInstanceCount > 0, let at = hudOverlay.atlasTexture {
            enc.setRenderPipelineState(hudSpritePso)
            enc.setVertexBytes(&vpPx, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            enc.setVertexBuffer(hudOverlay.spriteBuffer, offset: hudOverlay.spriteByteOffset(for: slot), index: 2)
            enc.setFragmentTexture(at, index: 0)
            enc.setFragmentSamplerState(linearSampler, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: hudOverlay.spriteInstanceCount)
        }
    }

    // ---------------- 离屏 BGRA 渲染与 8 格客户验收接触表 (--contact-sheet) ----------------
    func renderOffscreenBGRA(width dw: Int, height dh: Int, bg: MTLClearColor = MTLClearColor(red: 0.96, green: 0.965, blue: 0.975, alpha: 1), customCam: (SIMD3<Float>, SIMD3<Float>)? = nil, includeHud: Bool = false) -> [UInt8]? {
        _ = drainInFlightFrames()
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: dw, height: dh, mipmapped: false)
        cd.usage = [.renderTarget, .shaderRead]; cd.storageMode = .shared
        guard let cTex = device.makeTexture(descriptor: cd) else { return nil }
        ensureRenderTargets(width: dw, height: dh)
        guard let dTex = depthTexture, let cmd = commandQueue.makeCommandBuffer() else { return nil }
        let aspect = Float(dw) / Float(dh)
        stage.updateCamera(aspect: aspect, viewportPx: SIMD2(Float(dw), Float(dh)))
        var vpOvr: simd_float4x4? = nil
        var cpOvr: SIMD3<Float>? = nil
        if let cam = customCam {
            let proj = mat4PerspectiveRH(fovyRad: stage.manifest.posture.cameraFovDeg * .pi / 180.0, aspect: aspect, near: 0.08, far: 30.0)
            vpOvr = proj * mat4LookAtRH(eye: cam.0, target: cam.1, up: SIMD3(0, 1, 0))
            cpOvr = cam.0
        }
        let rpd = MTLRenderPassDescriptor()
        if msaaSampleCount > 1 {
            guard let msaaTex = msaaColorTexture else { return nil }
            rpd.colorAttachments[0].texture = msaaTex
            rpd.colorAttachments[0].resolveTexture = cTex
            rpd.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            rpd.colorAttachments[0].texture = cTex
            rpd.colorAttachments[0].resolveTexture = nil
            rpd.colorAttachments[0].storeAction = .store
        }
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = bg
        rpd.depthAttachment.texture = dTex
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.storeAction = .dontCare
        rpd.depthAttachment.clearDepth = 1.0
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        if includeHud && combo.hasActiveVisuals(showKeyBubbles: true) {
            let anchors = stage.projectedAnchors(canvasW: CGFloat(dw), canvasH: CGFloat(dh))
            hudOverlay.prepareFrame(width: dw, height: dh, ctrl: combo, anchors: anchors, showKeyBubbles: true, frameSlot: 0)
        } else {
            hudOverlay.clearIfNeeded()
        }
        encodeScene(into: enc, viewportW: dw, viewportH: dh, frameSlot: 0, viewProjOverride: vpOvr, camPosOverride: cpOvr)
        enc.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        var out = [UInt8](repeating: 0, count: dw * dh * 4)
        cTex.getBytes(&out, bytesPerRow: dw * 4, from: MTLRegionMake2D(0, 0, dw, dh), mipmapLevel: 0)
        return out
    }

    func exportLv3PreviewPNG(to url: URL, width w: Int = 720, height h: Int = 800) throws {
        stage.updateCamera(aspect: Float(w) / Float(h), viewportPx: SIMD2(Float(w), Float(h)))
        stage.setLv3PreviewState(frameSlot: 0)
        guard let bgra = renderOffscreenBGRA(width: w, height: h, bg: MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1), includeHud: true) else {
            throw NSError(domain: "KeyPetLv3", code: 1)
        }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            rgba[i] = bgra[i + 2]; rgba[i + 1] = bgra[i + 1]; rgba[i + 2] = bgra[i]; rgba[i + 3] = 255
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let prov = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "KeyPetLv3", code: 2)
        }
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }

    func exportContactSheetPNG(to url: URL, starterProps: [AccessorySlotId: NwpropAsset]) throws {
        let savedProps = stage.equippedProps
        let tileW = 420, tileH = 420
        let cols = 4, rows = 2
        let sheetW = tileW * cols, sheetH = tileH * rows + 56
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: sheetW, height: sheetH, bitsPerComponent: 8, bytesPerRow: sheetW * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw NSError(domain: "KeyPetSheet", code: 1)
        }
        ctx.setFillColor(red: 0.94, green: 0.95, blue: 0.965, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        let p = stage.manifest.posture
        let sp = SIMD3<Float>(p.cameraSeatedPos[0], p.cameraSeatedPos[1], p.cameraSeatedPos[2])
        let st = SIMD3<Float>(p.cameraSeatedTarget[0], p.cameraSeatedTarget[1], p.cameraSeatedTarget[2])
        let dist = simd_length(sp - st)
        let sig0 = stage.manifest.actionSlots.poke?.first ?? stage.manifest.actionSlots.signature?.first
        let sig1 = stage.manifest.actionSlots.celebrate ?? stage.manifest.actionSlots.jump

        let shots: [(String, () -> (SIMD3<Float>, SIMD3<Float>)?)] = [
            ("1. Front Seated", {
                self.stage.applyPoseSnapshot(seated: true, privacy: false)
                return nil
            }),
            ("2. 3/4 Hero + Props", {
                for (sl, pr) in starterProps { self.stage.equipProp(pr, in: sl) }
                self.stage.applyPoseSnapshot(seated: true, privacy: false)
                return (st + SIMD3<Float>(dist * 0.56, sp.y - st.y + 0.05, dist * 0.80), st)
            }),
            ("3. Side Profile (IK)", {
                for sl in AccessorySlotId.allCases { self.stage.equipProp(nil, in: sl) }
                self.stage.applyPoseSnapshot(seated: true, keys: ["F", "J"])
                return (st + SIMD3<Float>(dist * 0.96, 0.16, 0.08), st)
            }),
            ("4. Extreme Reach + Mouse", {
                self.stage.applyPoseSnapshot(seated: true, keys: ["ESC"], mouseNorm: SIMD2<Float>(0.20, 0.35))
                return nil
            }),
            (self.stage.usesHandCoverPrivacy ? "5. Privacy Cover" : "5. Privacy 180°", {
                self.stage.applyPoseSnapshot(seated: true, privacy: true)
                return nil
            }),
            ("6. Standing Free-Roam", {
                self.stage.applyPoseSnapshot(seated: false, privacy: false)
                return nil
            }),
            ("7. Seated Poke/Egg", {
                let d = sig0.flatMap { self.stage.asset.clipByName[$0]?.duration } ?? 0
                self.stage.applyPoseSnapshot(clipName: sig0, atTime: d * 0.45, seated: true)
                return nil
            }),
            ("8. Celebrate / Jump", {
                let d = sig1.flatMap { self.stage.asset.clipByName[$0]?.duration } ?? 0
                self.stage.applyPoseSnapshot(clipName: sig1, atTime: d * 0.48, seated: true)
                return nil
            }),
        ]

        let headerText = "KeyPet v2 Contact Sheet  |  \(stage.manifest.displayName) (\(stage.manifest.id))  |  driver=\(stage.manifest.driver.rawValue)  |  verts=\(stage.asset.vertexCount) tris=\(stage.asset.indexCount/3) joints=\(stage.asset.joints.count) mats=\(stage.asset.materials.count) clips=\(stage.asset.clips.count)"
        drawLabel(ctx: ctx, text: headerText, x: 18, y: CGFloat(sheetH - 36), size: 17, color: NSColor(white: 0.14, alpha: 1))

        for (idx, (label, setup)) in shots.enumerated() {
            let cam = setup()
            if let bgra = renderOffscreenBGRA(width: tileW, height: tileH, customCam: cam) {
                var rgba = [UInt8](repeating: 255, count: bgra.count)
                for i in stride(from: 0, to: bgra.count, by: 4) {
                    rgba[i] = bgra[i+2]; rgba[i+1] = bgra[i+1]; rgba[i+2] = bgra[i]; rgba[i+3] = bgra[i+3]
                }
                if let prov = CGDataProvider(data: Data(rgba) as CFData),
                   let img = CGImage(width: tileW, height: tileH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: tileW * 4, space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
                    let col = idx % cols, row = idx / cols
                    let rx = CGFloat(col * tileW)
                    let ry = CGFloat((rows - 1 - row) * tileH)
                    ctx.draw(img, in: CGRect(x: rx, y: ry, width: CGFloat(tileW), height: CGFloat(tileH)))
                    ctx.setStrokeColor(red: 0.80, green: 0.82, blue: 0.86, alpha: 1)
                    ctx.stroke(CGRect(x: rx + 0.5, y: ry + 0.5, width: CGFloat(tileW - 1), height: CGFloat(tileH - 1)))
                    drawLabel(ctx: ctx, text: label, x: rx + 12, y: ry + CGFloat(tileH) - 26, size: 14, color: NSColor(white: 0.16, alpha: 0.92))
                }
            }
        }

        // 恢复原状态
        for sl in AccessorySlotId.allCases { stage.equipProp(savedProps[sl], in: sl) }
        stage.applyPoseSnapshot(seated: true, privacy: false)

        guard let finalImg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "KeyPetSheet", code: 2)
        }
        CGImageDestinationAddImage(dest, finalImg, nil)
        guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "KeyPetSheet", code: 3) }
    }

    private func drawLabel(ctx: CGContext, text: String, x: CGFloat, y: CGFloat, size: CGFloat, color: NSColor) {
        let attr = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: color,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.saveGState()
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
