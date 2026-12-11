import Foundation
import AppKit
import Metal
import QuartzCore
import SwiftUI
import Darwin

// ---------------- 本地配置持久化 ----------------
struct KeyPetSettings: Codable {
    var activePackId: String = "glm-fennec"
    var paletteIndex: Int = 0
    var keyboardTheme: String = KeyboardCaseTheme.obsidianOrange.rawValue
    var isCel: Bool = false
    var fpsCap: Int = 120
    var dramaLevel: String = DramaLevel.mild.rawValue
    var mouseMoveTracking: Bool = true
    var showKeyBubbles: Bool = true
    var privacyGuard: Bool = true
    var alwaysOnTop: Bool = true
    var clickThroughLocked: Bool = false
    var scale: Double = 0.72
    var originX: Double? = nil
    var originY: Double? = nil
    var equippedProps: [String: String] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        activePackId = try c.decodeIfPresent(String.self, forKey: .activePackId) ?? "glm-fennec"
        paletteIndex = try c.decodeIfPresent(Int.self, forKey: .paletteIndex) ?? 0
        keyboardTheme = try c.decodeIfPresent(String.self, forKey: .keyboardTheme) ?? KeyboardCaseTheme.obsidianOrange.rawValue
        isCel = try c.decodeIfPresent(Bool.self, forKey: .isCel) ?? false
        fpsCap = try c.decodeIfPresent(Int.self, forKey: .fpsCap) ?? 120
        dramaLevel = try c.decodeIfPresent(String.self, forKey: .dramaLevel) ?? DramaLevel.mild.rawValue
        mouseMoveTracking = try c.decodeIfPresent(Bool.self, forKey: .mouseMoveTracking) ?? true
        showKeyBubbles = try c.decodeIfPresent(Bool.self, forKey: .showKeyBubbles) ?? true
        privacyGuard = try c.decodeIfPresent(Bool.self, forKey: .privacyGuard) ?? true
        alwaysOnTop = try c.decodeIfPresent(Bool.self, forKey: .alwaysOnTop) ?? true
        clickThroughLocked = try c.decodeIfPresent(Bool.self, forKey: .clickThroughLocked) ?? false
        scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 0.72
        originX = try c.decodeIfPresent(Double.self, forKey: .originX)
        originY = try c.decodeIfPresent(Double.self, forKey: .originY)
        equippedProps = try c.decodeIfPresent([String: String].self, forKey: .equippedProps) ?? [:]
    }

    static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("keypet", isDirectory: true)
    }
    static var externalCharactersDir: URL { appSupportDir.appendingPathComponent("characters", isDirectory: true) }
    static var externalPropsDir: URL { appSupportDir.appendingPathComponent("props", isDirectory: true) }
    static var fileURL: URL { appSupportDir.appendingPathComponent("settings.json") }

    static func load() -> KeyPetSettings {
        guard let d = try? Data(contentsOf: fileURL),
              var s = try? JSONDecoder().decode(KeyPetSettings.self, from: d) else {
            return KeyPetSettings()
        }
        if ![30, 60, 120].contains(s.fpsCap) { s.fpsCap = 120 }
        s.scale = max(0.45, min(1.40, s.scale))
        return s
    }

    func save() {
        let dir = Self.appSupportDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(self) { try? d.write(to: Self.fileURL, options: .atomic) }
    }
}

// ---------------- 透明置顶 Metal 视图 ----------------
final class KeyPetMetalView: NSView {
    let renderer: MetalRenderer
    var clickThroughLocked: Bool = false
    var onOpenContextMenu: ((NSEvent) -> Void)?
    var onDragBegan: (() -> Void)?
    var onDragMoved: ((SIMD2<Float>, NSPoint) -> Void)?
    var onDragEnded: ((SIMD2<Float>, NSPoint) -> Void)?
    var onDoubleClickPoke: (() -> Void)?

    private var dragStartScreen = NSPoint.zero
    private var dragStartOrigin = NSPoint.zero
    private var lastDragScreen = NSPoint.zero
    private var lastDragTime: Double = 0
    private var dragVel = SIMD2<Float>(0, 0)
    private var draggingNow = false

    init(frame: NSRect, renderer: MetalRenderer) {
        self.renderer = renderer
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
    }
    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = renderer.device
        l.pixelFormat = .bgra8Unorm
        l.framebufferOnly = true
        l.isOpaque = false
        l.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0)
        l.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        l.maximumDrawableCount = 3
        l.displaySyncEnabled = true
        renderer.metalLayer = l
        return l
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
        renderer.attach(to: self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // 跨屏拖动（如 1080p 1x 外接屏 -> MacBook Pro 2x Retina 内屏）立即同步 contentsScale、drawableSize 与刷新率
        updateDrawableSize()
        renderer.markNeedsRedraw()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    func updateDrawableSize() {
        guard let l = layer as? CAMetalLayer else { return }
        let sc = window?.backingScaleFactor ?? window?.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let targetW = max(4.0, (bounds.width * sc).rounded())
        let targetH = max(4.0, (bounds.height * sc).rounded())
        if l.contentsScale != sc { l.contentsScale = sc }
        if l.drawableSize.width != targetW || l.drawableSize.height != targetH {
            l.drawableSize = CGSize(width: targetW, height: targetH)
        }
    }

    func reevaluateClickThrough() {
        guard let win = window else { return }
        if clickThroughLocked { win.ignoresMouseEvents = true; return }
        if draggingNow { win.ignoresMouseEvents = false; return }
        let sp = NSEvent.mouseLocation
        guard win.frame.contains(sp) else { win.ignoresMouseEvents = true; return }
        let lp = NSPoint(x: sp.x - win.frame.origin.x, y: sp.y - win.frame.origin.y)
        let hit = renderer.stage.hitTest(viewPoint: lp, viewSize: bounds.size)
        win.ignoresMouseEvents = !hit
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClickPoke?()
            return
        }
        guard let win = window else { return }
        draggingNow = true
        dragStartScreen = NSEvent.mouseLocation
        lastDragScreen = dragStartScreen
        dragStartOrigin = win.frame.origin
        lastDragTime = CACurrentMediaTime()
        dragVel = .zero
        onDragBegan?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggingNow, let win = window else { return }
        let cur = NSEvent.mouseLocation
        let now = CACurrentMediaTime()
        let dt = max(0.004, Float(now - lastDragTime))
        let iv = SIMD2<Float>(Float(cur.x - lastDragScreen.x) / dt, Float(cur.y - lastDragScreen.y) / dt)
        dragVel = dragVel * 0.55 + iv * 0.45
        lastDragScreen = cur; lastDragTime = now
        let nextOrig = NSPoint(x: dragStartOrigin.x + (cur.x - dragStartScreen.x), y: dragStartOrigin.y + (cur.y - dragStartScreen.y))
        win.setFrameOrigin(nextOrig)
        onDragMoved?(dragVel, nextOrig)
    }

    override func mouseUp(with event: NSEvent) {
        guard draggingNow, let win = window else { return }
        draggingNow = false
        onDragEnded?(dragVel, win.frame.origin)
        reevaluateClickThrough()
    }

    override func rightMouseDown(with event: NSEvent) {
        onOpenContextMenu?(event)
    }
}

// ---------------- 主应用委托 ----------------
final class KeyPetAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var settings = KeyPetSettings.load()
    private var panel: NSPanel!
    private var metalView: KeyPetMetalView!
    private var renderer: MetalRenderer!
    private let inputMonitor = InputMonitor()
    private let agentSocket = AgentSocketServer()
    private var statusItem: NSStatusItem?

    private var discoveredPacks: [CharacterPackEntry] = []
    private var propCatalog: [PropCatalogItem] = []
    private var loadedProps: [String: NwpropAsset] = [:]

    private var studioWindow: NSPanel?
    private var studioVM: StudioViewModel?

    private var userHidden = false
    private let startedAtIso = RuntimeDiagnostics.isoNow()
    private var agentSocketActive = false
    private var axDegraded = false
    private var lastRuntimeError: String? = nil
    private var ambientLifeTimer: DispatchSourceTimer?
    private var hoverInsideSince: Double? = nil
    private var hoverCuriosityWorkItem: DispatchWorkItem? = nil

    // 抛投物理
    private var throwActive = false
    private var throwPos = SIMD2<Double>(0, 0)
    private var throwVel = SIMD2<Double>(0, 0)
    private var throwBounds = NSRect.zero

    private var bundledCharsDir: URL? { Bundle.main.resourceURL?.appendingPathComponent("characters", isDirectory: true) }
    private var bundledPropsDir: URL? { Bundle.main.resourceURL?.appendingPathComponent("props", isDirectory: true) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(at: KeyPetSettings.externalCharactersDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: KeyPetSettings.externalPropsDir, withIntermediateDirectories: true)

        reloadPackAndPropCatalog()
        guard let initial = discoveredPacks.first(where: { $0.id == settings.activePackId }) ?? discoveredPacks.first else {
            RuntimeDiagnostics.log("ERROR", "FATAL: no .keypet character pack found", sync: true)
            NSApp.terminate(nil); return
        }
        settings.activePackId = initial.id

        do {
            renderer = try MetalRenderer(initialPack: initial)
        } catch {
            RuntimeDiagnostics.log("ERROR", "FATAL init renderer: \(error)", sync: true)
            NSApp.terminate(nil); return
        }

        loadPropAssets()
        applySettingsToStage()

        let baseW: CGFloat = 400 * CGFloat(settings.scale)
        let baseH: CGFloat = 440 * CGFloat(settings.scale)
        let scr = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let ox = settings.originX.map { CGFloat($0) } ?? (scr.maxX - baseW - 32)
        let oy = settings.originY.map { CGFloat($0) } ?? (scr.minY + 42)
        let rect = NSRect(x: max(scr.minX, min(scr.maxX - baseW, ox)), y: max(scr.minY, min(scr.maxY - baseH, oy)), width: baseW, height: baseH)

        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = settings.alwaysOnTop ? .floating : .normal
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        panel = p

        metalView = KeyPetMetalView(frame: NSRect(origin: .zero, size: rect.size), renderer: renderer)
        metalView.clickThroughLocked = settings.clickThroughLocked
        metalView.onOpenContextMenu = { [weak self] ev in self?.showContextMenu(event: ev) }
        metalView.onDoubleClickPoke = { [weak self] in
            self?.cancelHoverCuriosityTimer()
            self?.renderer.stage.onBellyPoke()
            self?.renderer.wake(immediateRender: true)
        }
        metalView.onDragBegan = { [weak self] in
            guard let self = self else { return }
            self.cancelHoverCuriosityTimer()
            self.throwActive = false
            self.renderer.stage.onDragBegan()
            self.renderer.wake(immediateRender: true)
        }
        metalView.onDragMoved = { [weak self] vel, _ in
            self?.renderer.stage.onDragMoved(velPtPerSec: vel)
            self?.renderer.wake()
        }
        metalView.onDragEnded = { [weak self] vel, orig in
            guard let self = self else { return }
            let speed = hypot(vel.x, vel.y)
            if speed > 420 && !self.renderer.stage.privacyMode {
                self.throwActive = true
                self.throwPos = SIMD2<Double>(Double(orig.x), Double(orig.y))
                self.throwVel = SIMD2<Double>(Double(clampf(vel.x, -1600, 1600)), Double(clampf(vel.y, -1200, 1400)))
                self.throwBounds = self.panel.screen?.visibleFrame ?? scr
                self.renderer.stage.onDragEnded(willThrow: true)
            } else {
                self.settings.originX = Double(orig.x); self.settings.originY = Double(orig.y); self.settings.save()
                self.renderer.stage.onDragEnded(willThrow: false)
            }
            self.renderer.wake()
        }
        p.contentView = metalView

        renderer.onBeforeFrameStep = { [weak self] dt in self?.stepThrowPhysics(dt) }
        renderer.onAfterFrameRendered = { [weak self] _ in self?.metalView.reevaluateClickThrough() }
        renderer.onPauseStateChanged = { [weak self] _, _ in self?.persistRuntimeStatus() }
        renderer.stage.onStopWindowMotionForPrivacy = { [weak self] in self?.throwActive = false }

        setupStatusItem()
        setupInputMonitor()
        agentSocket.onStateChanged = { [weak self] st, _, _ in
            DispatchQueue.main.async {
                self?.renderer.stage.applyAgentVisualState(st)
                self?.renderer.wake(immediateRender: false)
            }
        }
        let sockOk = agentSocket.start()
        agentSocketActive = sockOk
        scheduleNextAmbientLifeTick()

        panel.orderFrontRegardless()
        renderer.markNeedsRedraw()
        metalView.reevaluateClickThrough()

        let listenOk = CGPreflightListenEventAccess()
        RuntimeDiagnostics.log("INFO", "ready pack=\(initial.id) driver=\(initial.driver.rawValue) joints=\(renderer.stage.asset.joints.count) tris=\(renderer.stage.asset.indexCount/3) eventTap=\(inputMonitor.isEventTapActive) ax=\(inputMonitor.isAccessibilityTrusted) listen=\(listenOk) sock=\(sockOk) fpsCap=\(settings.fpsCap)", sync: true)
        persistRuntimeStatus(sync: true)
    }

    private func persistRuntimeStatus(sync: Bool = false) {
        guard let r = renderer else { return }
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let snap = RuntimeStatusSnapshot(
            pid: getpid(),
            version: ver,
            startedAt: startedAtIso,
            updatedAt: RuntimeDiagnostics.isoNow(),
            activePackId: r.stage.manifest.id,
            activePackSha256: r.stage.asset.sha256Hex,
            driver: r.stage.manifest.driver.rawValue,
            joints: r.stage.asset.joints.count,
            tris: r.stage.asset.indexCount / 3,
            equippedProps: settings.equippedProps,
            eventTapActive: inputMonitor.isEventTapActive,
            axTrusted: inputMonitor.isAccessibilityTrusted,
            listenGranted: CGPreflightListenEventAccess(),
            agentSocketActive: agentSocketActive,
            privacyMode: r.stage.privacyMode,
            axDegraded: axDegraded,
            userHidden: userHidden,
            settled: r.isDisplayLinkPaused && r.stage.isSettled(),
            targetFps: r.reportedTargetFps,
            fpsCap: settings.fpsCap,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            physFootprintMB: (currentPhysFootprintMB() * 100.0).rounded() / 100.0,
            lastError: lastRuntimeError
        )
        RuntimeDiagnostics.writeStatus(snap, sync: sync)
    }

    func applicationWillTerminate(_ notification: Notification) {
        ambientLifeTimer?.cancel(); ambientLifeTimer = nil
        cancelHoverCuriosityTimer()
        agentSocket.stop()
        agentSocketActive = false
        inputMonitor.stop()
        renderer?.stop()
        persistRuntimeStatus(sync: true)
        RuntimeDiagnostics.log("INFO", "shutdown pack=\(settings.activePackId)", sync: true)
    }

    private func reloadPackAndPropCatalog() {
        discoveredPacks = NwskelLoader.discoverCharacterPacks(bundledDir: bundledCharsDir, externalDir: KeyPetSettings.externalCharactersDir)
        var items: [PropCatalogItem] = []
        var seen = Set<String>()
        for dir in [KeyPetSettings.externalPropsDir, bundledPropsDir].compactMap({ $0 }) {
            let cu = dir.appendingPathComponent("catalog.json")
            if let d = try? Data(contentsOf: cu), let cf = try? JSONDecoder().decode(PropCatalogFile.self, from: d) {
                for it in cf.props where !seen.contains(it.id) { seen.insert(it.id); items.append(it) }
            }
        }
        propCatalog = items
    }

    private func loadPropAssets() {
        loadedProps.removeAll()
        for it in propCatalog {
            guard let sl = AccessorySlotId(rawValue: it.slot) else { continue }
            for dir in [KeyPetSettings.externalPropsDir, bundledPropsDir].compactMap({ $0 }) {
                let u = dir.appendingPathComponent(it.file)
                if FileManager.default.fileExists(atPath: u.path),
                   let p = try? NwskelLoader.loadProp(device: renderer.device, url: u, id: it.id, displayName: it.displayName, slot: sl) {
                    loadedProps[it.id] = p; break
                }
            }
        }
    }

    private func currentEquippedDict() -> [AccessorySlotId: NwpropAsset] {
        var out: [AccessorySlotId: NwpropAsset] = [:]
        for (sk, pid) in settings.equippedProps {
            if let sl = AccessorySlotId(rawValue: sk), let p = loadedProps[pid] { out[sl] = p }
        }
        return out
    }

    private func applySettingsToStage() {
        renderer.maxActiveFps = settings.fpsCap
        renderer.stage.paletteIndex = settings.paletteIndex
        renderer.stage.isCelStyle = settings.isCel
        renderer.stage.dramaLevel = DramaLevel(rawValue: settings.dramaLevel) ?? .mild
        renderer.stage.showKeyBubbles = settings.showKeyBubbles
        if let th = KeyboardCaseTheme(rawValue: settings.keyboardTheme) {
            renderer.stage.deskRig.setTheme(th)
        }
        inputMonitor.mouseMoveTrackingEnabled = settings.mouseMoveTracking
        inputMonitor.privacyGuardEnabled = settings.privacyGuard
        for sl in AccessorySlotId.allCases { renderer.stage.equipProp(nil, in: sl) }
        for (sl, pr) in currentEquippedDict() { renderer.stage.equipProp(pr, in: sl) }
    }

    private func switchPack(id: String) {
        guard let target = discoveredPacks.first(where: { $0.id == id }) else { return }
        do {
            try renderer.swapCharacterPack(to: target, preserveEquipped: currentEquippedDict())
            settings.activePackId = id
            settings.paletteIndex = 0
            settings.save()
            renderer.stage.onStopWindowMotionForPrivacy = { [weak self] in self?.throwActive = false }
            studioVM?.activePackId = target.id
            studioVM?.supportsSharedActing = renderer.stage.usesHandCoverPrivacy
            studioVM?.paletteIndex = 0
            studioVM?.loadCalibration(from: renderer.stage.manifest)
            studioVM?.statusMessage = "已热切换至 \(target.displayName)（\(renderer.stage.asset.joints.count) 骨 / \(renderer.stage.asset.indexCount/3) 面）"
            rebuildStatusMenu()
            lastRuntimeError = nil
            RuntimeDiagnostics.log("INFO", "swapped pack=\(target.id) joints=\(renderer.stage.asset.joints.count) tris=\(renderer.stage.asset.indexCount/3)")
            persistRuntimeStatus()
        } catch {
            studioVM?.statusMessage = "切换失败: \(error.localizedDescription)"
            lastRuntimeError = "swap(\(target.id)): \(error.localizedDescription)"
            RuntimeDiagnostics.log("ERROR", "swap error pack=\(target.id): \(error)")
            persistRuntimeStatus()
        }
    }

    // ---------------- 输入监听与隐私守卫 ----------------
    private func setupInputMonitor() {
        inputMonitor.mouseMoveTrackingEnabled = settings.mouseMoveTracking
        inputMonitor.privacyGuardEnabled = settings.privacyGuard
        inputMonitor.onKeyDown = { [weak self] code, rep in
            guard let self = self, !self.userHidden else { return }
            self.renderer.stage.onKeyDown(keyCode: code, isRepeat: rep, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
            self.renderer.wake(immediateRender: !rep)
        }
        inputMonitor.onKeyUp = { [weak self] code in
            guard let self = self else { return }
            let rem = self.renderer.stage.onKeyUp(keyCode: code)
            if rem && !self.userHidden && !self.inputMonitor.shouldSilenceKeyUpWakeSync() && !self.renderer.stage.privacyMode {
                self.renderer.wake(immediateRender: false)
            }
        }
        inputMonitor.onMouseMove = { [weak self] nx, ny in
            guard let self = self, !self.userHidden else { return }
            self.metalView.reevaluateClickThrough()
            self.renderer.stage.onMouseMove(nx: nx, ny: ny)
            self.renderer.wakeForMouseMove()
        }
        inputMonitor.onMouseDown = { [weak self] isRight in
            guard let self = self, !self.userHidden else { return }
            self.cancelHoverCuriosityTimer()
            self.renderer.stage.onMouseClick(right: isRight)
            self.renderer.wake(immediateRender: false)
        }
        inputMonitor.onCursorHoverCheck = { [weak self] in
            guard let self = self, !self.userHidden else { return }
            self.metalView.reevaluateClickThrough()
            let hovering = !(self.panel?.ignoresMouseEvents ?? true)
            if hovering && !self.inputMonitor.shouldSilenceKeyUpWakeSync() {
                if self.hoverInsideSince == nil {
                    self.hoverInsideSince = CACurrentMediaTime()
                    self.scheduleHoverCuriosityIfNeeded()
                }
            } else {
                self.cancelHoverCuriosityTimer()
            }
        }
        inputMonitor.onPrivacyChanged = { [weak self] sec in
            guard let self = self else { return }
            let wasPaused = self.renderer.isDisplayLinkPaused
            self.renderer.stage.setPrivacyMode(sec, snapPose: wasPaused)
            if wasPaused { self.renderer.renderSingleFramePreservingPause() }
            else { self.renderer.wake(immediateRender: true) }
            RuntimeDiagnostics.log("INFO", "privacy mode=\(sec)")
            self.persistRuntimeStatus()
        }
        inputMonitor.onAxDegradedChanged = { [weak self] deg in
            guard let self = self else { return }
            self.axDegraded = deg
            RuntimeDiagnostics.log(deg ? "WARN" : "INFO", "privacy-ax degraded=\(deg) trusted=\(self.inputMonitor.isAccessibilityTrusted)")
            self.renderer.stage.shouldSilenceKeyInput = deg
            self.persistRuntimeStatus()
        }
        inputMonitor.onGlobalHotkey = { [weak self] act in
            guard let self = self else { return }
            if act == "toggle-hide" {
                self.userHidden.toggle()
                if self.userHidden { self.panel.orderOut(nil); self.renderer.setSuspended(true) }
                else { self.panel.orderFrontRegardless(); self.renderer.setSuspended(false) }
                self.persistRuntimeStatus()
            } else if act == "toggle-peek" {
                self.renderer.stage.togglePeekMode()
                self.renderer.wake(immediateRender: true)
            }
        }
        inputMonitor.start()
    }

    // 单发静止悬停互动（零周期轮询）
    private func cancelHoverCuriosityTimer() {
        hoverCuriosityWorkItem?.cancel(); hoverCuriosityWorkItem = nil; hoverInsideSince = nil
    }
    private func scheduleHoverCuriosityIfNeeded() {
        if hoverCuriosityWorkItem != nil { return }
        let it = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.hoverCuriosityWorkItem = nil
            guard !self.userHidden, !self.inputMonitor.shouldSilenceKeyUpWakeSync(), self.hoverInsideSince != nil else { return }
            self.metalView.reevaluateClickThrough()
            guard !(self.panel?.ignoresMouseEvents ?? true) else { self.hoverInsideSince = nil; return }
            let (nx, ny) = InputMonitor.normalizedCursorOnCurrentScreen()
            if self.renderer.stage.triggerHoverCuriosity(now: CACurrentMediaTime(), nx: nx, ny: ny) {
                self.renderer.wake(immediateRender: false)
            }
        }
        hoverCuriosityWorkItem = it
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.30, execute: it)
    }

    // 稀疏单发自然活物调度器
    private func scheduleNextAmbientLifeTick() {
        ambientLifeTimer?.cancel(); ambientLifeTimer = nil
        let d = DramaLevel(rawValue: settings.dramaLevel) ?? .mild
        let delay: Double = (d == .spicy) ? .random(in: 2.6...5.6) : ((d == .quiet) ? .random(in: 10.0...16.0) : .random(in: 4.0...8.5))
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + delay, repeating: .never, leeway: .milliseconds(800))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.ambientLifeTimer = nil
            defer { self.scheduleNextAmbientLifeTick() }
            guard !self.userHidden, !self.inputMonitor.shouldSilenceKeyUpWakeSync(), !self.renderer.stage.privacyMode else { return }
            if self.renderer.stage.triggerOrganicAmbientMoment(now: CACurrentMediaTime(), lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled) {
                self.renderer.wake(immediateRender: false)
            }
        }
        t.resume(); ambientLifeTimer = t
    }

    private func stepThrowPhysics(_ dt: Float) {
        guard throwActive, !renderer.stage.privacyMode else { return }
        let d = Double(dt)
        throwVel.y += -1900.0 * d
        throwPos += throwVel * d
        let sz = panel.frame.size
        let minX = Double(throwBounds.minX), maxX = max(minX, Double(throwBounds.maxX - sz.width))
        let minY = Double(throwBounds.minY), maxY = max(minY, Double(throwBounds.maxY - sz.height))
        if throwPos.x < minX { throwPos.x = minX; throwVel.x = abs(throwVel.x) * 0.55 }
        else if throwPos.x > maxX { throwPos.x = maxX; throwVel.x = -abs(throwVel.x) * 0.55 }
        if throwPos.y > maxY { throwPos.y = maxY; throwVel.y = -abs(throwVel.y) * 0.40 }
        if throwPos.y <= minY {
            throwPos.y = minY
            let imp = Float(abs(throwVel.y))
            throwActive = false; throwVel = .zero
            renderer.stage.onThrowLanded(impactSpeed: imp)
            settings.originX = throwPos.x; settings.originY = throwPos.y; settings.save()
        }
        panel.setFrameOrigin(NSPoint(x: throwPos.x, y: throwPos.y))
    }

    // ---------------- 菜单栏与右键菜单 ----------------
    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.button?.title = "KP"
        statusItem?.button?.toolTip = "KeyPet (Metal 120Hz)"
        rebuildStatusMenu()
    }

    private func buildMenu() -> NSMenu {
        let m = NSMenu(title: "KeyPet")
        let listen = CGPreflightListenEventAccess()
        let ax = inputMonitor.isAccessibilityTrusted
        let status = (listen && ax) ? "120Hz Metal 已就绪" : "待授权 (输入监听:\(listen ? "已开" : "未开") 辅助:\(ax ? "已开" : "未开"))"
        let hdr = NSMenuItem(title: "KeyPet · \(status)", action: nil, keyEquivalent: "")
        hdr.isEnabled = false; m.addItem(hdr)
        if !listen || !ax {
            let req = NSMenuItem(title: "请求输入监听 / 辅助功能授权", action: #selector(onRequestPermissions), keyEquivalent: "")
            req.target = self; m.addItem(req)
        }
        m.addItem(.separator())

        let stItem = NSMenuItem(title: "打开工坊与标定面板…", action: #selector(onOpenStudioPanel), keyEquivalent: ",")
        stItem.target = self; m.addItem(stItem)

        let packSub = NSMenu()
        for pk in discoveredPacks {
            let it = NSMenuItem(title: "\(pk.displayName) [\(pk.isExternal ? "外部" : "原创")]", action: #selector(onPickPack(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = pk.id
            it.state = (pk.id == settings.activePackId) ? .on : .off
            packSub.addItem(it)
        }
        let packRoot = NSMenuItem(title: "切换角色包", action: nil, keyEquivalent: "")
        packRoot.submenu = packSub; m.addItem(packRoot)

        let peekIt = NSMenuItem(title: "屏边偷看 (⌃⌥P)", action: #selector(onTogglePeek), keyEquivalent: "")
        peekIt.target = self; peekIt.state = renderer.stage.peekMode ? .on : .off; m.addItem(peekIt)
        let hideIt = NSMenuItem(title: userHidden ? "显示角色 (⌃⌥H)" : "隐藏角色 (⌃⌥H)", action: #selector(onToggleHide), keyEquivalent: "")
        hideIt.target = self; m.addItem(hideIt)
        m.addItem(.separator())
        let qIt = NSMenuItem(title: "退出 KeyPet", action: #selector(onQuit), keyEquivalent: "q")
        qIt.target = self; m.addItem(qIt)
        return m
    }

    private func rebuildStatusMenu() { statusItem?.menu = buildMenu() }
    private func showContextMenu(event: NSEvent) {
        NSMenu.popUpContextMenu(buildMenu(), with: event, for: metalView)
    }

    @objc private func onRequestPermissions() {
        _ = CGRequestListenEventAccess()
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }
    @objc private func onPickPack(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { switchPack(id: id) }
    }
    @objc private func onTogglePeek() { renderer.stage.togglePeekMode(); renderer.wake(immediateRender: true); rebuildStatusMenu() }
    @objc private func onToggleHide() {
        userHidden.toggle()
        if userHidden { panel.orderOut(nil); renderer.setSuspended(true) }
        else { panel.orderFrontRegardless(); renderer.setSuspended(false) }
        rebuildStatusMenu()
    }
    @objc private func onQuit() { NSApp.terminate(nil) }

    // 惰性打开原生 SwiftUI 工坊与实时标定面板
    @objc private func onOpenStudioPanel() {
        if let w = studioWindow {
            studioVM?.activePackId = settings.activePackId
            studioVM?.supportsSharedActing = renderer.stage.usesHandCoverPrivacy
            w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let vm = StudioViewModel()
        vm.packs = discoveredPacks
        vm.activePackId = settings.activePackId
        vm.supportsSharedActing = renderer.stage.usesHandCoverPrivacy
        vm.paletteIndex = settings.paletteIndex
        vm.keyboardTheme = settings.keyboardTheme
        vm.isCel = settings.isCel
        vm.fpsCap = settings.fpsCap
        vm.dramaLevel = settings.dramaLevel
        vm.mouseTracking = settings.mouseMoveTracking
        vm.showKeyBubbles = settings.showKeyBubbles
        vm.scale = settings.scale
        vm.propItems = propCatalog
        vm.equippedBySlot = settings.equippedProps
        vm.loadCalibration(from: renderer.stage.manifest)

        vm.onSelectPack = { [weak self] id in self?.switchPack(id: id) }
        vm.onRefreshPacks = { [weak self] in
            guard let self = self else { return }
            self.reloadPackAndPropCatalog(); self.loadPropAssets()
            self.studioVM?.packs = self.discoveredPacks
            self.studioVM?.propItems = self.propCatalog
            self.rebuildStatusMenu()
            self.studioVM?.statusMessage = "已扫描到 \(self.discoveredPacks.count) 个角色包、\(self.propCatalog.count) 件饰品"
        }
        vm.onOpenExternalFolder = {
            NSWorkspace.shared.open(KeyPetSettings.externalCharactersDir)
        }
        vm.onApplyAppearance = { [weak self, weak vm] in
            guard let self = self, let vm = vm else { return }
            self.settings.paletteIndex = vm.paletteIndex
            self.settings.keyboardTheme = vm.keyboardTheme
            self.settings.isCel = vm.isCel
            self.settings.fpsCap = vm.fpsCap
            self.settings.dramaLevel = vm.dramaLevel
            self.settings.mouseMoveTracking = vm.mouseTracking
            self.settings.showKeyBubbles = vm.showKeyBubbles
            let scaleChanged = abs(self.settings.scale - vm.scale) > 0.005
            self.settings.scale = vm.scale
            self.settings.save()
            self.applySettingsToStage()
            if scaleChanged {
                let f = self.panel.frame
                let nw = CGFloat(400 * vm.scale), nh = CGFloat(440 * vm.scale)
                self.panel.setFrame(NSRect(x: f.origin.x, y: f.origin.y, width: nw, height: nh), display: true)
            }
            self.renderer.markNeedsRedraw()
        }
        vm.onTriggerClip = { [weak self] clip in
            self?.renderer.stage.triggerSignatureClip(named: clip)
            self?.renderer.wake(immediateRender: true)
        }
        vm.onTriggerRoutine = { [weak self] routine in
            self?.renderer.stage.triggerActingRoutine(routine, autonomous: false)
            self?.renderer.wake(immediateRender: true)
        }
        vm.onEquipProp = { [weak self] slotStr, propId in
            guard let self = self, let sl = AccessorySlotId(rawValue: slotStr) else { return }
            if let pid = propId, let asset = self.loadedProps[pid] {
                self.settings.equippedProps[slotStr] = pid
                self.renderer.stage.equipProp(asset, in: sl)
            } else {
                self.settings.equippedProps.removeValue(forKey: slotStr)
                self.renderer.stage.equipProp(nil, in: sl)
            }
            self.settings.save()
            self.renderer.markNeedsRedraw()
        }
        vm.onLiveCalibrate = { [weak self, weak vm] in
            guard let self = self, let vm = vm else { return }
            var mf = self.renderer.stage.manifest
            mf.posture.scale = Float(vm.calCharScale)
            mf.posture.sitHipY = Float(vm.calSitHipY)
            mf.posture.neutralLeanDeg = Float(vm.calLeanDeg)
            mf.posture.sitThighFlexDeg = Float(vm.calThighFlex)
            mf.desk.unit = Float(vm.calDeskUnit)
            mf.desk.nearZ = Float(vm.calDeskNearZ)
            mf.desk.topNearY = Float(vm.calDeskTopY)
            mf.desk.tiltDeg = Float(vm.calDeskTilt)
            mf.desk.mouseHomeX = Float(vm.calMouseX)
            if mf.posture.cameraSeatedPos.count >= 3 {
                mf.posture.cameraSeatedPos[1] = Float(vm.calCamY)
                mf.posture.cameraSeatedPos[2] = Float(vm.calCamDist)
            }
            var socks = mf.sockets ?? [:]
            let prev = socks[vm.editingSlot] ?? SocketSpec(bone: vm.editingSlot.hasPrefix("desk_") ? "$desk" : "Head", pos: [0,0,0], rotDeg: [0,0,0], scale: 1)
            socks[vm.editingSlot] = SocketSpec(bone: prev.bone, pos: [Float(vm.sockX), Float(vm.sockY), Float(vm.sockZ)], rotDeg: [prev.rotVecDeg.x, Float(vm.sockRotY), prev.rotVecDeg.z], scale: Float(vm.sockScale))
            mf.sockets = socks
            self.renderer.stage.applyUpdatedManifest(mf)
            self.renderer.markNeedsRedraw()
        }
        vm.onSaveManifest = { [weak self] in
            guard let self = self else { return "" }
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? enc.encode(self.renderer.stage.manifest) else { return "编码失败" }
            let dst = self.renderer.stage.manifestURL
            do {
                try data.write(to: dst, options: .atomic)
                if let i = self.discoveredPacks.firstIndex(where: { $0.id == self.renderer.stage.manifest.id }) {
                    self.discoveredPacks[i].manifest = self.renderer.stage.manifest
                    self.studioVM?.packs = self.discoveredPacks
                }
                return "已保存至 \(dst.lastPathComponent)"
            } catch {
                return "写入失败（内置包请复制到外部目录后保存）: \(error.localizedDescription)"
            }
        }
        vm.onExportContactSheet = { [weak self] in
            guard let self = self else { return "" }
            let out = KeyPetSettings.appSupportDir.appendingPathComponent("sheet_\(self.renderer.stage.manifest.id).png")
            var stProps: [AccessorySlotId: NwpropAsset] = [:]
            for it in self.propCatalog {
                if let sl = AccessorySlotId(rawValue: it.slot), let p = self.loadedProps[it.id], stProps[sl] == nil {
                    stProps[sl] = p
                }
            }
            do {
                try self.renderer.exportContactSheetPNG(to: out, starterProps: stProps)
                NSWorkspace.shared.activateFileViewerSelecting([out])
                return "已导出 \(out.lastPathComponent)"
            } catch {
                return "导出失败: \(error.localizedDescription)"
            }
        }

        studioVM = vm
        let host = NSHostingController(rootView: StudioPanelView(vm: vm))
        let w = NSPanel(contentViewController: host)
        w.title = "KeyPet 工坊与标定面板"
        w.styleMask = [.titled, .closable, .utilityWindow]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        studioWindow = w
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSPanel) === studioWindow {
            studioWindow = nil; studioVM = nil
        }
    }
}

// ---------------- 内存量测工具 ----------------
private func currentPhysFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / (1024.0 * 1024.0) : 0.0
}

// ---------------- 程序入口与离线 CLI (--verify / --bench / --contact-sheet) ----------------
@main
struct KeyPetMain {
    static func main() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--validate-rig"), idx + 1 < args.count {
            do {
                let pk = try loadPackEntry(at: args[idx+1])
                let r = try MetalRenderer(initialPack: pk)
                let props = loadBundledProps(device: r.device)
                let rep = RigValidator.validate(renderer: r, starterProps: props)
                let hc = rep.minHeadCoatGapMm.map { String(format: "%.2fmm", $0) } ?? "n/a"
                let cp = rep.minCoatPantsGapMm.map { String(format: "%.2fmm", $0) } ?? "n/a"
                let hp = rep.minHandAbovePlateMm.map { String(format: "%.1fmm", $0) } ?? "n/a"
                let ht = rep.maxRelativeHeadTiltDeg.map { String(format: "%.2fdeg", $0) } ?? "n/a"
                let lp = rep.maxLimbPenetrationMm.map { String(format: "%.1fmm", $0) } ?? "n/a"
                let js = rep.maxJointStepDeg.map { String(format: "%.1fdeg", $0) } ?? "n/a"
                let lr = rep.minCutoutLimbRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "n/a"
                let lr34 = rep.minObliqueLimbRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "n/a"
                let dh = rep.darkHaloPct.map { String(format: "%.1f%%", $0) } ?? "n/a"
                print("RIG_VALIDATE pack=\(rep.packId) poses=\(rep.checkedPoses) props=\(rep.propsChecked) stretch=\(String(format: "%.2f", rep.maxArmStretch))x limbPenMax=\(lp) headCoatMin=\(hc) coatPantsMin=\(cp) handPlateMin=\(hp) relHeadTilt=\(ht) maxStep=\(js) limbMinW=\(lr) limb34MinW=\(lr34) darkHalo=\(dh) borderPx=\(rep.maxViewportBorderPx) issues=\(rep.issues.count)")
                for iss in rep.issues { print("  FAIL \(iss)") }
                exit(rep.passed ? 0 : 1)
            } catch {
                fputs("RIG_VALIDATE_ERROR: \(error)\n", stderr)
                exit(2)
            }
        }
        if let idx = args.firstIndex(of: "--edge-sheet"), idx + 2 < args.count {
            do {
                let pk = try loadPackEntry(at: args[idx+1])
                let r = try MetalRenderer(initialPack: pk)
                try RigValidator.exportEdgeCaseSheetPNG(renderer: r, to: URL(fileURLWithPath: args[idx+2]))
                print("EDGE_SHEET_OK pack=\(pk.id) out=\(args[idx+2])")
                exit(0)
            } catch {
                fputs("EDGE_SHEET_FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
        if let idx = args.firstIndex(of: "--lv3-shot"), idx + 2 < args.count {
            do {
                let pk = try loadPackEntry(at: args[idx+1])
                let r = try MetalRenderer(initialPack: pk)
                try r.exportLv3PreviewPNG(to: URL(fileURLWithPath: args[idx+2]))
                print("LV3_SHOT_OK pack=\(pk.id) out=\(args[idx+2])")
                exit(0)
            } catch {
                fputs("LV3_SHOT_FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
        if let idx = args.firstIndex(of: "--record-demo"), idx + 2 < args.count {
            do {
                let pk = try loadPackEntry(at: args[idx+1])
                let r = try MetalRenderer(initialPack: pk)
                let fps = args.firstIndex(of: "--fps").flatMap { $0 + 1 < args.count ? Int(args[$0+1]) : nil } ?? 30
                let frames = args.firstIndex(of: "--frames").flatMap { $0 + 1 < args.count ? Int(args[$0+1]) : nil } ?? 180
                let pw = args.firstIndex(of: "--width").flatMap { $0 + 1 < args.count ? Int(args[$0+1]) : nil } ?? 360
                let ph = args.firstIndex(of: "--height").flatMap { $0 + 1 < args.count ? Int(args[$0+1]) : nil } ?? 396
                let stripPath = args.firstIndex(of: "--strip").flatMap { $0 + 1 < args.count ? args[$0+1] : nil }
                let rep = try DemoRecorder.record(
                    renderer: r,
                    to: URL(fileURLWithPath: args[idx+2]),
                    stripURL: stripPath.map { URL(fileURLWithPath: $0) },
                    fps: max(5, min(60, fps)),
                    totalFrames: max(6, min(600, frames)),
                    panelWidth: max(120, min(720, pw)),
                    panelHeight: max(120, min(800, ph))
                )
                print(String(format: "RECORD_DEMO_OK pack=%@ frames=%d fps=%d size=%dx%d ffmpeg=%@ darkHalo=%.1f%% out=%@ strip=%@", rep.packId, rep.frames, rep.fps, rep.width, rep.height, rep.usedFfmpeg ? "true" : "false", rep.darkHaloPct, rep.outPath, rep.stripPath ?? "none"))
                exit(0)
            } catch {
                fputs("RECORD_DEMO_FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
        if let idx = args.firstIndex(of: "--acting-showcase"), idx + 2 < args.count {
            do {
                let pk = try loadPackEntry(at: args[idx+1])
                let r = try MetalRenderer(initialPack: pk)
                let fps = args.firstIndex(of: "--fps").flatMap { $0 + 1 < args.count ? Int(args[$0+1]) : nil } ?? 30
                let pw = args.firstIndex(of: "--width").flatMap { $0 + 1 < args.count ? Int(args[$0+1]) : nil } ?? 440
                let ph = args.firstIndex(of: "--height").flatMap { $0 + 1 < args.count ? Int(args[$0+1]) : nil } ?? 484
                let gridPath = args.firstIndex(of: "--grid").flatMap { $0 + 1 < args.count ? args[$0+1] : nil }
                let rep = try DemoRecorder.recordActingShowcase(
                    renderer: r,
                    to: URL(fileURLWithPath: args[idx+2]),
                    gridURL: gridPath.map { URL(fileURLWithPath: $0) },
                    fps: max(5, min(60, fps)),
                    panelWidth: max(120, min(720, pw)),
                    panelHeight: max(120, min(800, ph))
                )
                print(String(format: "ACTING_SHOWCASE_OK pack=%@ frames=%d fps=%d size=%dx%d ffmpeg=%@ darkHalo=%.1f%% out=%@ grid=%@", rep.packId, rep.frames, rep.fps, rep.width, rep.height, rep.usedFfmpeg ? "true" : "false", rep.darkHaloPct, rep.outPath, rep.stripPath ?? "none"))
                exit(0)
            } catch {
                fputs("ACTING_SHOWCASE_FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
        if let idx = args.firstIndex(of: "--golden-diff"), idx + 2 < args.count {
            do {
                let diffOut = args.firstIndex(of: "--out").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0+1]) : nil }
                let maxMean = args.firstIndex(of: "--max-mean").flatMap { $0 + 1 < args.count ? Double(args[$0+1]) : nil } ?? 2.5
                let maxPct = args.firstIndex(of: "--max-changed-pct").flatMap { $0 + 1 < args.count ? Double(args[$0+1]) : nil } ?? 1.5
                let res = try GoldenImageDiff.compare(
                    actualURL: URL(fileURLWithPath: args[idx+1]),
                    baselineURL: URL(fileURLWithPath: args[idx+2]),
                    diffOutURL: diffOut,
                    maxMeanAbsDiff: maxMean,
                    maxChangedPxPct: maxPct
                )
                print(String(format: "GOLDEN_DIFF size=%dx%d mean=%.4f max=%d changed=%.3f%% status=%@", res.width, res.height, res.meanAbsDiff, res.maxChannelDiff, res.changedPxPct, res.passed ? "PASS" : "FAIL"))
                exit(res.passed ? 0 : 1)
            } catch {
                fputs("GOLDEN_DIFF_ERROR: \(error)\n", stderr)
                exit(2)
            }
        }
        if let idx = args.firstIndex(of: "--contact-sheet"), idx + 2 < args.count {
            let exitCode = runContactSheetCLI(packDir: args[idx+1], outPng: args[idx+2])
            exit(exitCode)
        }
        if args.contains("--bench") {
            let pArg = args.firstIndex(of: "--pack").flatMap { ($0 + 1 < args.count) ? args[$0 + 1] : nil }
            exit(runBenchCLI(packDir: pArg))
        }
        if args.contains("--verify") {
            let caseFilter = args.firstIndex(of: "--case").flatMap { ($0 + 1 < args.count) ? args[$0 + 1] : nil }
            exit(runOfflineVerifyCLI(caseFilter: caseFilter))
        }
        let app = NSApplication.shared
        let del = KeyPetAppDelegate()
        app.delegate = del
        app.run()
    }

    private static func loadPackEntry(at dirPath: String) throws -> CharacterPackEntry {
        let u = URL(fileURLWithPath: dirPath, isDirectory: true)
        let mfUrl = u.appendingPathComponent("manifest.json")
        let mf = try JSONDecoder().decode(CharacterManifest.self, from: Data(contentsOf: mfUrl))
        return CharacterPackEntry(id: mf.id, displayName: mf.displayName, driver: mf.driver, isExternal: true, directoryURL: u, manifestURL: mfUrl, modelURL: u.appendingPathComponent(mf.modelFile), manifest: mf)
    }

    private static func loadBundledProps(device: MTLDevice) -> [AccessorySlotId: NwpropAsset] {
        var out: [AccessorySlotId: NwpropAsset] = [:]
        guard let pDir = Bundle.main.resourceURL?.appendingPathComponent("props", isDirectory: true),
              let d = try? Data(contentsOf: pDir.appendingPathComponent("catalog.json")),
              let cf = try? JSONDecoder().decode(PropCatalogFile.self, from: d) else { return out }
        for it in cf.props {
            if let sl = AccessorySlotId(rawValue: it.slot), out[sl] == nil,
               let p = try? NwskelLoader.loadProp(device: device, url: pDir.appendingPathComponent(it.file), id: it.id, displayName: it.displayName, slot: sl) {
                out[sl] = p
            }
        }
        return out
    }

    private static func runContactSheetCLI(packDir: String, outPng: String) -> Int32 {
        do {
            let pk = try loadPackEntry(at: packDir)
            let r = try MetalRenderer(initialPack: pk)
            let props = loadBundledProps(device: r.device)
            try r.exportContactSheetPNG(to: URL(fileURLWithPath: outPng), starterProps: props)
            print("CONTACT_SHEET_OK pack=\(pk.id) out=\(outPng)")
            return 0
        } catch {
            fputs("CONTACT_SHEET_FAIL: \(error)\n", stderr)
            return 1
        }
    }

    private static func runBenchCLI(packDir: String?) -> Int32 {
        do {
            let pk: CharacterPackEntry
            if let pd = packDir { pk = try loadPackEntry(at: pd) }
            else if let bd = Bundle.main.resourceURL?.appendingPathComponent("characters/glm-fennec.keypet") { pk = try loadPackEntry(at: bd.path) }
            else { throw NSError(domain: "Bench", code: 1) }

            let fpStart = currentPhysFootprintMB()
            let r = try MetalRenderer(initialPack: pk)
            let props = loadBundledProps(device: r.device)
            for (sl, p) in props { r.stage.equipProp(p, in: sl) }
            let frames = 1800
            let dw = 630, dh = 660
            let sc = r.msaaSampleCount
            let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: dw, height: dh, mipmapped: false)
            cd.usage = [.renderTarget]; cd.storageMode = .private
            let cTex = r.device.makeTexture(descriptor: cd)!
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: dw, height: dh, mipmapped: false)
            dd.textureType = (sc > 1) ? .type2DMultisample : .type2D
            dd.sampleCount = sc
            dd.usage = [.renderTarget]; dd.storageMode = r.device.supportsFamily(.apple1) ? .memoryless : .private
            let dTex = r.device.makeTexture(descriptor: dd)!
            let rpd = MTLRenderPassDescriptor()
            if sc > 1 {
                let md = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: dw, height: dh, mipmapped: false)
                md.textureType = .type2DMultisample
                md.sampleCount = sc
                md.usage = [.renderTarget]
                md.storageMode = .memoryless
                let mTex = r.device.makeTexture(descriptor: md)!
                rpd.colorAttachments[0].texture = mTex
                rpd.colorAttachments[0].resolveTexture = cTex
                rpd.colorAttachments[0].loadAction = .clear
                rpd.colorAttachments[0].storeAction = .multisampleResolve
            } else {
                rpd.colorAttachments[0].texture = cTex
                rpd.colorAttachments[0].loadAction = .clear
                rpd.colorAttachments[0].storeAction = .dontCare
            }
            rpd.depthAttachment.texture = dTex; rpd.depthAttachment.loadAction = .clear; rpd.depthAttachment.storeAction = .dontCare; rpd.depthAttachment.clearDepth = 1

            let benchPool = FrameSlotPool(slotCount: 3)
            let statsLock = NSLock()
            var completedFrames = 0
            var failedFrames = 0
            var totalGpuSec: Double = 0
            var timedGpuFrames = 0
            let t0 = CACurrentMediaTime()
            var stageCpu: Double = 0
            let codes: [UInt16] = [0x00, 0x01, 0x02, 0x03, 0x05, 0x26, 0x28, 0x31]
            for f in 0..<frames {
                autoreleasepool {
                    guard let slot = benchPool.acquire(timeout: .now() + .seconds(2)) else {
                        statsLock.lock(); failedFrames += 1; statsLock.unlock()
                        return
                    }
                    if f % 4 == 0 {
                        let c = codes[(f / 4) % codes.count]
                        r.stage.onKeyDown(keyCode: c, isRepeat: false)
                    } else if f % 4 == 2 {
                        let c = codes[(f / 4) % codes.count]
                        _ = r.stage.onKeyUp(keyCode: c)
                    }
                    let ts = CACurrentMediaTime()
                    r.stage.updateCamera(aspect: Float(dw)/Float(dh), viewportPx: SIMD2(Float(dw), Float(dh)))
                    r.stage.step(1.0 / 120.0, frameSlot: slot)
                    stageCpu += CACurrentMediaTime() - ts
                    if let cmd = r.commandQueue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) {
                        r.encodeScene(into: enc, viewportW: dw, viewportH: dh, frameSlot: slot, viewProjOverride: nil, camPosOverride: nil)
                        enc.endEncoding()
                        cmd.addCompletedHandler { cb in
                            statsLock.lock()
                            if cb.status == .completed {
                                completedFrames += 1
                                if cb.gpuEndTime > cb.gpuStartTime {
                                    totalGpuSec += (cb.gpuEndTime - cb.gpuStartTime)
                                    timedGpuFrames += 1
                                }
                            } else {
                                failedFrames += 1
                            }
                            statsLock.unlock()
                            benchPool.release(slot)
                        }
                        cmd.commit()
                    } else {
                        statsLock.lock(); failedFrames += 1; statsLock.unlock()
                        benchPool.release(slot)
                    }
                }
            }
            let drained = benchPool.drain(timeoutMs: 3000)
            statsLock.lock()
            let doneCount = completedFrames
            let errCount = failedFrames
            let gpuMsPerFrame = timedGpuFrames > 0 ? (totalGpuSec / Double(timedGpuFrames)) * 1000.0 : -1.0
            statsLock.unlock()
            if !drained || errCount > 0 || doneCount != frames {
                throw NSError(domain: "Bench", code: 2, userInfo: [NSLocalizedDescriptionKey: "incomplete GPU bench: completed=\(doneCount)/\(frames) failed=\(errCount) drained=\(drained)"])
            }
            let wall = CACurrentMediaTime() - t0
            let fpEnd = currentPhysFootprintMB()
            let stageMsPerFrame = (stageCpu / Double(frames)) * 1000.0
            let cpuEq120 = (stageCpu / (Double(frames) / 120.0)) * 100.0
            print(String(format: "BENCH_OK pack=%@ joints=%d tris=%d props=%d frames=%d wall=%.3fs stage_ms=%.3f gpu_ms=%.3f cpu_stage_120hz=%.2f%% fp_start=%.2fMB fp_end=%.2fMB", pk.id, r.stage.asset.joints.count, r.stage.asset.indexCount/3, props.count, doneCount, wall, stageMsPerFrame, gpuMsPerFrame, cpuEq120, fpStart, fpEnd))
            return 0
        } catch {
            fputs("BENCH_FAIL: \(error)\n", stderr)
            return 1
        }
    }

    private static func runOfflineVerifyCLI(caseFilter: String?) -> Int32 {
        func check(_ cond: Bool, _ msg: String) throws {
            if !cond { throw NSError(domain: "Verify", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]) }
        }
        let resChars = Bundle.main.resourceURL!.appendingPathComponent("characters", isDirectory: true)
        let glmUrl = resChars.appendingPathComponent("glm-fennec.keypet")
        let claudeUrl = resChars.appendingPathComponent("claude-chibi.keypet")
        let dsUrl = resChars.appendingPathComponent("deepseek-whalechan.keypet")
        let geminiUrl = resChars.appendingPathComponent("gemini-starcat.keypet")
        let naiwaUrl = resChars.appendingPathComponent("naiwa-v7-classic.keypet")

        let tests: [(String, () throws -> Void)] = [
            ("v2_loader_and_sha256_integrity", {
                let dev = MTLCreateSystemDefaultDevice()!
                let glm = try loadPackEntry(at: glmUrl.path)
                let a = try NwskelLoader.loadCharacter(device: dev, url: glm.modelURL, manifest: glm.manifest)
                try check(a.joints.count == 23, "expected 23 joints on glm-fennec, got \(a.joints.count)")
                try check(a.materials.count == 1, "expected 1 material on glm-fennec")
                func checkHandPoseBones(_ loaded: NwskelAsset, _ packId: String) throws {
                    guard let hL = loaded.jointIndexByName["Hand_L"], let hR = loaded.jointIndexByName["Hand_R"] else {
                        try check(false, "\(packId) missing Hand_L/Hand_R"); return
                    }
                    for pose in ["Rest", "Press", "Mouse", "Open"] {
                        let nL = "HandPose_\(pose)_L", nR = "HandPose_\(pose)_R"
                        guard let iL = loaded.jointIndexByName[nL], loaded.joints[iL].parentIndex == hL else {
                            try check(false, "\(packId) missing or misparented \(nL)"); return
                        }
                        guard let iR = loaded.jointIndexByName[nR], loaded.joints[iR].parentIndex == hR else {
                            try check(false, "\(packId) missing or misparented \(nR)"); return
                        }
                    }
                }
                try checkHandPoseBones(a, glm.id)
                // 校验其余 4 个内置包均可完整加载且 SHA-256 合法
                for (u, expJoints, checkPoses) in [(claudeUrl, 23, true), (dsUrl, 23, true), (geminiUrl, 23, true), (naiwaUrl, 23, false)] {
                    let pk = try loadPackEntry(at: u.path)
                    let loaded = try NwskelLoader.loadCharacter(device: dev, url: pk.modelURL, manifest: pk.manifest)
                    try check(loaded.joints.count == expJoints, "expected \(expJoints) joints on \(pk.id), got \(loaded.joints.count)")
                    if checkPoses { try checkHandPoseBones(loaded, pk.id) }
                }
                // 篡改 SHA-256 必须被拒
                var bad = glm.manifest; bad.modelSha256 = String(repeating: "0", count: 64)
                var rejected = false
                do { _ = try NwskelLoader.loadCharacter(device: dev, url: glm.modelURL, manifest: bad) } catch { rejected = true }
                try check(rejected, "tampered sha256 must fail")
                // 截断文件必须被拒
                let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("trunc.nwskel")
                try Data(repeating: 0x4E, count: 120).write(to: tmp)
                defer { try? FileManager.default.removeItem(at: tmp) }
                var tRej = false
                do { _ = try NwskelLoader.loadCharacter(device: dev, url: tmp) } catch { tRej = true }
                try check(tRej, "truncated .nwskel must fail")
            }),
            ("arbitrary_skeleton_hotswap_and_props", {
                let glm = try loadPackEntry(at: glmUrl.path)
                let naiwa = try loadPackEntry(at: naiwaUrl.path)
                let claude = try loadPackEntry(at: claudeUrl.path)
                let ds = try loadPackEntry(at: dsUrl.path)
                let gemini = try loadPackEntry(at: geminiUrl.path)
                let r = try MetalRenderer(initialPack: glm)
                let props = loadBundledProps(device: r.device)
                try check(props.count == 4, "expected 4 starter props, got \(props.count)")
                for (sl, pr) in props { r.stage.equipProp(pr, in: sl) }
                try check(r.stage.activePropDraws().count == 4, "expected 4 active prop draws")
                // 热切 23 骨 2.5D 多姿态手型骨架 <-> 23 骨纯 3D 骨架 <-> 其余内置包，保留已装备饰品且无崩溃
                try r.swapCharacterPack(to: naiwa, preserveEquipped: props)
                try check(r.stage.asset.joints.count == 23 && r.stage.manifest.driver == .deskTyper, "naiwa v7 swap failed")
                try r.swapCharacterPack(to: claude, preserveEquipped: props)
                try check(r.stage.asset.joints.count == 23, "claude-chibi swap failed")
                try r.swapCharacterPack(to: ds, preserveEquipped: props)
                try check(r.stage.asset.joints.count == 23, "deepseek-whalechan swap failed")
                try r.swapCharacterPack(to: gemini, preserveEquipped: props)
                try check(r.stage.asset.joints.count == 23, "gemini-starcat swap failed")
                try r.swapCharacterPack(to: glm, preserveEquipped: props)
                try check(r.stage.asset.joints.count == 23, "glm-fennec swap back failed")
            }),
            ("desk_typer_120hz_settle_and_ambient_interrupt", {
                let glm = try loadPackEntry(at: glmUrl.path)
                let r = try MetalRenderer(initialPack: glm)
                var fakeNow = 100.0
                r.stage.clockProvider = { fakeNow }
                r.stage.hardwareKeyDownChecker = { _ in false }
                try check(r.stage.triggerOrganicAmbientMoment(now: fakeNow, lowPowerMode: false), "ambient moment should trigger")
                try check(r.stage.oneShotActive || r.stage.activeActingRoutine != nil, "ambient idle egg should activate oneShot or shared acting routine")
                try check(!r.stage.triggerOrganicAmbientMoment(now: fakeNow, lowPowerMode: true), "low power must block ambient")
                // 0.12s 内按键立即打断并收敛回 0 FPS
                r.stage.onKeyDown(keyCode: 0x03, isRepeat: false)
                try check(!r.stage.oneShotActive && r.stage.activeActingRoutine == nil, "key down must immediately interrupt autonomous ambient moment")
                _ = r.stage.onKeyUp(keyCode: 0x03)
                for f in 0..<720 { fakeNow += 1.0/120.0; r.stage.step(1.0/120.0, frameSlot: f % 3) }
                try check(r.stage.isSettled(), "DeskTyper must settle to 0 FPS after typing")
                // 按住按键期间开始拖拽窗口并在拖拽中松键，结束后必须释放手部占用并收敛回 Rest + 0 FPS
                guard let rL = r.stage.asset.jointIndexByName["HandPose_Rest_L"],
                      let pL = r.stage.asset.jointIndexByName["HandPose_Press_L"],
                      let oL = r.stage.asset.jointIndexByName["HandPose_Open_L"],
                      let mR = r.stage.asset.jointIndexByName["HandPose_Mouse_R"] else {
                    try check(false, "glm-fennec missing required HandPose_* joints"); return
                }
                r.stage.onKeyDown(keyCode: 0x00, isRepeat: false) // A
                r.stage.onDragBegan()
                _ = r.stage.onKeyUp(keyCode: 0x00)
                r.stage.onDragEnded(willThrow: false)
                for f in 0..<720 { fakeNow += 1.0/120.0; r.stage.step(1.0/120.0, frameSlot: f % 3) }
                try check(r.stage.isSettled(), "DeskTyper must settle to 0 FPS after drag-while-holding-key")
                try check(r.stage.evalLocalScale[rL].x > 0.5 && r.stage.evalLocalScale[pL].x < 0.01, "hand must return to Rest after drag")
                // 校验 2.5D 四姿态原画手型互斥切换（静息 Rest / 敲键 Press / 握鼠 Mouse / 站姿 Open）
                r.stage.applyPoseSnapshot(seated: true)
                try check(r.stage.evalLocalScale[rL].x > 0.5 && r.stage.evalLocalScale[pL].x < 0.01, "idle hand pose must be Rest")
                r.stage.applyPoseSnapshot(seated: true, keys: ["A"], mouseNorm: SIMD2<Float>(0.2, 0.5))
                try check(r.stage.evalLocalScale[pL].x > 0.5 && r.stage.evalLocalScale[rL].x < 0.01, "key-down left hand pose must be Press")
                try check(r.stage.evalLocalScale[mR].x > 0.5, "mousing right hand pose must be Mouse")
                r.stage.applyPoseSnapshot(seated: false)
                try check(r.stage.evalLocalScale[oL].x > 0.5 && r.stage.evalLocalScale[rL].x < 0.01, "standing hand pose must be Open")
                r.stage.applyPoseSnapshot(seated: true)
            }),
            ("ambient_driver_zero_ik_and_settle", {
                let base = try loadPackEntry(at: glmUrl.path)
                var ambMf = base.manifest
                ambMf.driver = .ambient
                ambMf.desk.enabled = false
                let ambPack = CharacterPackEntry(
                    id: base.id, displayName: base.displayName, driver: .ambient,
                    isExternal: base.isExternal, directoryURL: base.directoryURL,
                    manifestURL: base.manifestURL, modelURL: base.modelURL, manifest: ambMf
                )
                let r = try MetalRenderer(initialPack: ambPack)
                var fakeNow = 10.0; r.stage.clockProvider = { fakeNow }
                r.stage.onKeyDown(keyCode: 0x31, isRepeat: false)
                _ = r.stage.onKeyUp(keyCode: 0x31)
                for f in 0..<720 { fakeNow += 1.0/120.0; r.stage.step(1.0/120.0, frameSlot: f % 3) }
                try check(r.stage.isSettled(), "Ambient driver must settle to 0 FPS")
            }),
            ("privacy_multilingual_and_180_turn", {
                try check(PasswordLabelMatcher.looksLikePasswordFieldLabel("请输入登录密码"), "zh password")
                try check(PasswordLabelMatcher.looksLikePasswordFieldLabel("Enter your password"), "en password")
                try check(PasswordLabelMatcher.looksLikePasswordFieldLabel("パスワード"), "ja password")
                try check(!PasswordLabelMatcher.looksLikePasswordFieldLabel("search bar"), "search blacklist")
                // 2.5D 剪纸角色隐私态：原地闭眼 + 双手遮眼（不 180° 翻转暴露纸片侧面）
                let glm = try loadPackEntry(at: glmUrl.path)
                let r = try MetalRenderer(initialPack: glm)
                r.stage.setPrivacyMode(true, snapPose: true)
                r.stage.step(1.0 / 60.0, frameSlot: 0)
                try check(r.stage.usesHandCoverPrivacy, "2.5D cutout must use hand-cover privacy")
                try check(abs(r.stage.privacyCoverBlend - 1.0) < 0.01 && abs(r.stage.privacyTurnAngle) < 0.01, "2.5D privacy must cover eyes without 180 turn")
                if let uL = r.stage.roles.upperArmL, let hL = r.stage.roles.handL,
                   let uR = r.stage.roles.upperArmR, let hR = r.stage.roles.handR {
                    let shLY = r.stage.jointWorldMatrices[uL].columns.3.y
                    let haLY = r.stage.jointWorldMatrices[hL].columns.3.y
                    let shRY = r.stage.jointWorldMatrices[uR].columns.3.y
                    let haRY = r.stage.jointWorldMatrices[hR].columns.3.y
                    try check(haLY > shLY + 0.04 && haRY > shRY + 0.04, "2.5D privacy hands must raise above shoulders to cover eyes")
                }
                try check(!r.stage.triggerOrganicAmbientMoment(now: 200.0), "privacy blocks ambient")
                try check(!r.stage.triggerHoverCuriosity(now: 200.0, nx: 0.5, ny: 0.5), "privacy blocks hover")
                // 3D 立体角色（奶蛙）仍保留 180° 转身隐私态
                let naiwa = try loadPackEntry(at: naiwaUrl.path)
                let r3d = try MetalRenderer(initialPack: naiwa)
                r3d.stage.setPrivacyMode(true, snapPose: true)
                try check(!r3d.stage.usesHandCoverPrivacy && abs(r3d.stage.privacyTurnAngle - .pi) < 0.01, "3D frog keeps 180 turn privacy")
            }),
            ("vtuber_acting_library_10_routines_and_settle", {
                let glm = try loadPackEntry(at: glmUrl.path)
                let r = try MetalRenderer(initialPack: glm)
                var fakeNow = 500.0
                r.stage.clockProvider = { fakeNow }
                r.stage.hardwareKeyDownChecker = { _ in false }
                try check(VTuberRoutineId.allCases.count == 10, "expected 10 shared VTuber routines")
                // 校验全部 10 组通用剧目均可触发、有限姿态渲染、完播后自动收敛回 0 FPS
                for routine in VTuberRoutineId.allCases {
                    r.stage.applyActingSnapshot(routine: routine, atTime: routine.showcaseTime, seated: true)
                    for m in r.stage.jointWorldMatrices {
                        try check(m.columns.3.x.isFinite && m.columns.3.y.isFinite && m.columns.3.z.isFinite, "non-finite joint in \(routine.rawValue)")
                    }
                }
                // 校验自主演艺可在按键瞬间被打断并回归 0 FPS
                r.stage.triggerActingRoutine(.waveHello, autonomous: true)
                try check(r.stage.activeActingRoutine == .waveHello, "waveHello must activate")
                r.stage.onKeyDown(keyCode: 0x03, isRepeat: false)
                try check(r.stage.activeActingRoutine == nil, "autonomous acting routine must interrupt on key down")
                _ = r.stage.onKeyUp(keyCode: 0x03)
                for f in 0..<720 { fakeNow += 1.0/120.0; r.stage.step(1.0/120.0, frameSlot: f % 3) }
                try check(r.stage.isSettled(), "must settle to 0 FPS after acting interrupt")
                // 校验手播剧目自动完播并归零休眠
                r.stage.triggerActingRoutine(.shockRecoil, autonomous: false)
                for f in 0..<480 { fakeNow += 1.0/120.0; r.stage.step(1.0/120.0, frameSlot: f % 3) }
                try check(r.stage.activeActingRoutine == nil && r.stage.isSettled(), "manual acting routine must finish and settle to 0 FPS")
                // 校验戳肚皮交替轮播全部烘焙槽与共享剧目（避免偶数索引漏播第 2 个烘焙动作）
                var seenPokeClips = Set<String>()
                var seenPokeRoutines = Set<VTuberRoutineId>()
                for _ in 0..<4 {
                    r.stage.onBellyPoke()
                    if let rt = r.stage.activeActingRoutine { seenPokeRoutines.insert(rt) }
                    else if r.stage.oneShotActive { seenPokeClips.insert(r.stage.currentClipName) }
                }
                try check(seenPokeClips.count >= 2 && seenPokeRoutines.count >= 2, "poke must cycle both baked clips and shared routines")
                r.stage.cancelActingRoutine()
                // 校验 agent.sock 庆祝/报错剧目不被紧随其后的 idle 截断，持续思考态在切回 working 时立即解除
                r.stage.applyAgentVisualState(.done)
                let doneRoutine = r.stage.activeActingRoutine
                try check(doneRoutine == .doublePeace || doneRoutine == .hypeFistPump, "agent done must trigger celebration routine")
                r.stage.applyAgentVisualState(.idle)
                try check(r.stage.activeActingRoutine == doneRoutine, "agent idle must not cut off done celebration")
                r.stage.applyAgentVisualState(.thinking)
                try check(r.stage.activeActingRoutine == .chinThink, "agent thinking must trigger chinThink")
                r.stage.applyAgentVisualState(.working)
                try check(r.stage.activeActingRoutine == nil, "agent working must clear chinThink")
                r.stage.applyAgentVisualState(.idle)
                // 校验 --acting-showcase 在悬空符号链接与 Unicode 碰撞（如 NFC/NFD、大小写不敏感卷下 σ.png vs ς.png）时提前拒写
                let symTmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kp_act_sym_\(getpid())", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: symTmp) }
                try FileManager.default.createDirectory(at: symTmp, withIntermediateDirectories: true)
                let caseSensitiveVol = (try? symTmp.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
                var collisionCases: [(String, String, String)] = [
                    ("out.mp4", "grid.png", "grid.png"),
                    ("norm.mp4", "e\u{0301}.png", "\u{00E9}.png")
                ]
                if !caseSensitiveVol {
                    collisionCases.append(("unicode.mp4", "\u{03C3}.png", "\u{03C2}.png"))
                }
                for (linkName, linkDest, gridName) in collisionCases {
                    let danglingMp4 = symTmp.appendingPathComponent(linkName)
                    let targetGrid = symTmp.appendingPathComponent(gridName)
                    try FileManager.default.createSymbolicLink(atPath: danglingMp4.path, withDestinationPath: linkDest)
                    var symRejected = false
                    do {
                        _ = try DemoRecorder.recordActingShowcase(renderer: r, to: danglingMp4, gridURL: targetGrid, fps: 10, panelWidth: 120, panelHeight: 132)
                    } catch let err as NSError where err.domain == "KeyPetActing" && err.code == 6 {
                        symRejected = true
                    }
                    try check(symRejected && !FileManager.default.fileExists(atPath: targetGrid.path), "dangling symlink \(linkName) -> \(linkDest) vs \(gridName) must be rejected before writing")
                }
            }),
            ("pixel_hit_union_and_bgra_render", {
                let glm = try loadPackEntry(at: glmUrl.path)
                let r = try MetalRenderer(initialPack: glm)
                r.stage.applyPoseSnapshot(seated: true)
                let centerHit = r.stage.hitTest(viewPoint: CGPoint(x: 200, y: 210), viewSize: CGSize(width: 400, height: 440))
                let cornerHit = r.stage.hitTest(viewPoint: CGPoint(x: 6, y: 434), viewSize: CGSize(width: 400, height: 440))
                try check(centerHit, "center must hit character/desk")
                try check(!cornerHit, "top-left corner must click-through")
                let bgra = r.renderOffscreenBGRA(width: 200, height: 220, bg: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0))
                try check(bgra != nil && bgra!.count == 200 * 220 * 4, "offscreen render failed")
                var opaqueCount = 0
                for i in stride(from: 3, to: bgra!.count, by: 4) where bgra![i] > 200 { opaqueCount += 1 }
                try check(opaqueCount > 2500, "rendered frame looks empty (\(opaqueCount) opaque px)")
            }),
            ("agent_socket_protocol_whitelist", {
                let st = AgentStateAggregator.parsePayload(Data("working".utf8))
                try check(st?.state == .working, "parse working")
                let bad = AgentStateAggregator.parsePayload(Data("eval(alert(1))".utf8))
                try check(bad == nil, "reject free text")
                let tooLong = AgentStateAggregator.parsePayload(Data(repeating: 0x61, count: 40))
                try check(tooLong == nil, "reject >32B datagram")
            }),
            ("hud_atlas_overflow_reset_and_ring_pool", {
                let pool = FrameSlotPool(slotCount: 3)
                let s0 = pool.acquire(timeout: .now() + .milliseconds(10))
                let s1 = pool.acquire(timeout: .now() + .milliseconds(10))
                let s2 = pool.acquire(timeout: .now() + .milliseconds(10))
                try check(s0 != nil && s1 != nil && s2 != nil, "acquire 3 slots")
                try check(pool.acquire(timeout: .now() + .milliseconds(5)) == nil, "4th must block")
                pool.release(s0!); pool.release(s1!); pool.release(s2!)
                try check(pool.drain(timeoutMs: 50), "drain all 3")
            }),
            ("settings_defaults_and_compat", {
                let s = try JSONDecoder().decode(KeyPetSettings.self, from: Data("{}".utf8))
                try check(s.fpsCap == 120, "default fpsCap 120")
            }),
            ("runtime_diagnostics_privacy_schema", {
                let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kp_diag_test_\(getpid())", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmpDir) }
                let stUrl = tmpDir.appendingPathComponent("status.json")
                let logUrl = tmpDir.appendingPathComponent("runtime.log")
                let snap = RuntimeStatusSnapshot(
                    pid: getpid(), version: "1.0.0", startedAt: "2026-01-01T00:00:00Z", updatedAt: "2026-01-01T00:00:01Z",
                    activePackId: "glm-fennec", activePackSha256: String(repeating: "a", count: 64),
                    driver: "desk_typer", joints: 15, tris: 16396, equippedProps: ["head_top": "retro-headphones"],
                    eventTapActive: true, axTrusted: true, listenGranted: true, agentSocketActive: true,
                    privacyMode: false, axDegraded: false, userHidden: false, settled: true, targetFps: 0,
                    fpsCap: 120, lowPowerMode: false, physFootprintMB: 25.2, lastError: nil
                )
                RuntimeDiagnostics.writeStatus(snap, to: stUrl, sync: true)
                let raw = try Data(contentsOf: stUrl)
                try check(RuntimeDiagnostics.containsForbiddenPrivacyField(jsonData: raw) == nil, "status.json leaked forbidden privacy key")
                let dec = try JSONDecoder().decode(RuntimeStatusSnapshot.self, from: raw)
                try check(dec == snap, "status.json roundtrip mismatch")
                let perm = (try FileManager.default.attributesOfItem(atPath: stUrl.path)[.posixPermissions] as? Int) ?? 0
                try check((perm & 0o077) == 0, "status.json permissions too broad: \(String(perm, radix: 8))")
                // 验证日志轮转上限
                let big = String(repeating: "x", count: RuntimeDiagnostics.maxLogBytes + 64)
                RuntimeDiagnostics.log("INFO", big, to: logUrl, mirrorStderr: false, sync: true)
                RuntimeDiagnostics.log("INFO", "after_rotate", to: logUrl, mirrorStderr: false, sync: true)
                try check(FileManager.default.fileExists(atPath: logUrl.appendingPathExtension("1").path), "log rotation backup missing")
                let curSz = (try FileManager.default.attributesOfItem(atPath: logUrl.path)[.size] as? Int) ?? 0
                try check(curSz < 1024, "rotated log should be small, got \(curSz)")
            }),
            ("record_demo_and_golden_diff_pipeline", {
                let glm = try loadPackEntry(at: glmUrl.path)
                let r = try MetalRenderer(initialPack: glm)
                let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kp_demo_test_\(getpid())", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmpDir) }
                let stripA = tmpDir.appendingPathComponent("strip_a.png")
                let stripB = tmpDir.appendingPathComponent("strip_b.png")
                let diffPng = tmpDir.appendingPathComponent("diff.png")
                let rep = try DemoRecorder.record(renderer: r, to: stripA, fps: 15, totalFrames: 6, panelWidth: 160, panelHeight: 176)
                try check(rep.frames == 6 && rep.width == 320, "unexpected demo dims")
                try check(FileManager.default.fileExists(atPath: stripA.path), "demo strip missing")
                let same = try GoldenImageDiff.compare(actualURL: stripA, baselineURL: stripA)
                try check(same.passed && same.meanAbsDiff == 0 && same.maxChannelDiff == 0, "self-diff must be zero")
                // 切换到 23 骨纯 3D 奶蛙 V7 生成 stripB，确认 GoldenDiff 能稳定报回归并输出热力图
                let naiwa = try loadPackEntry(at: naiwaUrl.path)
                try r.swapCharacterPack(to: naiwa, preserveEquipped: [:])
                _ = try DemoRecorder.record(renderer: r, to: stripB, fps: 15, totalFrames: 6, panelWidth: 160, panelHeight: 176)
                let diff = try GoldenImageDiff.compare(actualURL: stripB, baselineURL: stripA, diffOutURL: diffPng, maxMeanAbsDiff: 0.5, maxChangedPxPct: 0.5)
                try check(!diff.passed && diff.changedPxPct > 1.0, "expected golden diff failure on different pack")
                try check(FileManager.default.fileExists(atPath: diffPng.path), "diff heatmap PNG missing")
            }),
            ("bundled_naiwa_v7_3d_settle", {
                let pk = try loadPackEntry(at: naiwaUrl.path)
                let r = try MetalRenderer(initialPack: pk)
                try check(r.stage.asset.joints.count == 23, "expected 23 joints on naiwa-v7-classic")
                var fakeNow = 50.0; r.stage.clockProvider = { fakeNow }
                r.stage.onKeyDown(keyCode: 0x00, isRepeat: false)
                _ = r.stage.onKeyUp(keyCode: 0x00)
                for f in 0..<720 { fakeNow += 1.0/120.0; r.stage.step(1.0/120.0, frameSlot: f % 3) }
                try check(r.stage.isSettled(), "naiwa-v7-classic must settle to 0 FPS")
            }),
        ]

        var failed = 0
        for (name, fn) in tests {
            if let cf = caseFilter, cf != name { continue }
            do {
                try fn()
                print("PASS keypet::\(name)")
            } catch {
                fputs("FAIL keypet::\(name): \(error.localizedDescription)\n", stderr)
                failed += 1
            }
        }
        return failed == 0 ? 0 : 1
    }
}
