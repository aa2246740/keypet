import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import QuartzCore

// 原生 macOS 全局键鼠监听（仅读取虚拟键码 CGKeyCode 与即时归一化屏幕坐标，绝不读取正文、剪贴板，不持久缓存原始屏幕坐标）
final class InputMonitor {
    var onKeyDown: ((UInt16, Bool) -> Void)?
    var onKeyUp: ((UInt16) -> Void)?
    var onMouseMove: ((Float, Float) -> Void)?
    var onCursorHoverCheck: (() -> Void)?
    var onMouseDown: ((Bool) -> Void)?
    var onPrivacyChanged: ((Bool) -> Void)?
    var onAccessibilityTrustChanged: ((Bool) -> Void)?
    var onAxDegradedChanged: ((Bool) -> Void)?
    var onPendingFocusChanged: ((Bool) -> Void)?
    var onOptionChanged: ((Bool) -> Void)?
    var onGlobalHotkey: ((String) -> Void)?

    private let configLock = NSLock()
    private var _privacyGuardEnabled: Bool = true
    private var _mouseMoveTrackingEnabled: Bool = true
    private var _paused: Bool = false
    private var _isEventTapActive: Bool = false
    private var _isAccessibilityTrusted: Bool = AXIsProcessTrusted()

    var privacyGuardEnabled: Bool {
        get { configLock.withLock { _privacyGuardEnabled } }
        set {
            configLock.withLock { _privacyGuardEnabled = newValue }
            privacyWatcher.setEnabled(newValue)
        }
    }

    var mouseMoveTrackingEnabled: Bool {
        get { configLock.withLock { _mouseMoveTrackingEnabled } }
        set {
            configLock.withLock { _mouseMoveTrackingEnabled = newValue }
            updateCursorPollerState()
        }
    }

    var isEventTapActive: Bool {
        configLock.withLock { _isEventTapActive }
    }

    var isAccessibilityTrusted: Bool {
        configLock.withLock { _isAccessibilityTrusted }
    }

    var isAxDegradedForPrivacy: Bool {
        privacyWatcher.isAxDegraded
    }

    var isPendingFocusVerification: Bool {
        privacyWatcher.isPendingFocusVerification
    }

    func noteFocusContextChanged() {
        privacyWatcher.markFocusPendingVerification()
    }

    func shouldBlockKeyInputSync() -> Bool {
        privacyWatcher.shouldBlockKeyInputSync()
    }

    func shouldSilenceKeyUpWakeSync() -> Bool {
        privacyWatcher.shouldSilenceKeyUpWakeSync()
    }

    private let privacyWatcher = PasswordPrivacyWatcher()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var globalKeyDownMonitor: Any?
    private var globalKeyUpMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var globalMouseDragMonitor: Any?
    private var globalMouseDownMonitor: Any?
    private var cursorPollTimer: DispatchSourceTimer?
    private var screenChangeObserver: NSObjectProtocol?
    private static var cachedScreenFrames: [CGRect] = []

    // 仅保存归一化后坐标与单调时间戳
    private var lastMouseEmitTime: Double = 0
    private var lastNormMouseX: Float = -1
    private var lastNormMouseY: Float = -1
    private var lastPollNormX: Float = -1
    private var lastPollNormY: Float = -1
    private var lastHoverPollNormX: Float = -1
    private var lastHoverPollNormY: Float = -1
    private var lastOptionHeld: Bool = false

    // 设备相关左右修饰键位掩码（IOKit IOLLEvent.h 稳定常量）
    private static let kDevLShiftMask: UInt64 = 0x0000_0002
    private static let kDevRShiftMask: UInt64 = 0x0000_0004
    private static let kDevLControlMask: UInt64 = 0x0000_0001
    private static let kDevRControlMask: UInt64 = 0x0000_2000
    private static let kDevLAlternateMask: UInt64 = 0x0000_0020
    private static let kDevRAlternateMask: UInt64 = 0x0000_0040
    private static let kDevLCommandMask: UInt64 = 0x0000_0008
    private static let kDevRCommandMask: UInt64 = 0x0000_0010

    func setPaused(_ paused: Bool) {
        configLock.withLock { _paused = paused }
        privacyWatcher.setPaused(paused)
        updateCursorPollerState()
    }

    // 20 Hz 轻量光标位移轮询（读取共享光标状态零 Mach IPC，不保存原始坐标）：
    // 将“窗口点击穿透判定”与“眼球/鼠标移动跟随”彻底解耦；关闭鼠标跟随后穿透判定仍持续有效且绝不唤醒渲染器
    private func updateCursorPollerState() {
        let shouldRun = configLock.withLock { !_paused }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !shouldRun {
                self.cursorPollTimer?.cancel()
                self.cursorPollTimer = nil
                return
            }
            if self.cursorPollTimer != nil { return }
            let (initX, initY) = Self.normalizedCursorOnCurrentScreen()
            self.lastPollNormX = initX
            self.lastPollNormY = initY
            self.lastHoverPollNormX = initX
            self.lastHoverPollNormY = initY
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(6))
            t.setEventHandler { [weak self] in
                guard let self = self else { return }
                let (nx, ny) = Self.normalizedCursorOnCurrentScreen()
                if hypot(nx - self.lastHoverPollNormX, ny - self.lastHoverPollNormY) >= 0.0020 {
                    self.lastHoverPollNormX = nx
                    self.lastHoverPollNormY = ny
                    self.onCursorHoverCheck?()
                }
                if self.mouseMoveTrackingEnabled && hypot(nx - self.lastPollNormX, ny - self.lastPollNormY) >= 0.005 {
                    self.lastPollNormX = nx
                    self.lastPollNormY = ny
                    self.onMouseMove?(nx, ny)
                }
            }
            t.resume()
            self.cursorPollTimer = t
        }
    }

    func start() {
        Self.refreshCachedScreenFrames()
        if screenChangeObserver == nil {
            screenChangeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { _ in
                Self.refreshCachedScreenFrames()
            }
        }
        privacyWatcher.setEnabled(privacyGuardEnabled)
        privacyWatcher.onPrivacyChanged = { [weak self] isSecure in
            self?.onPrivacyChanged?(isSecure)
        }
        privacyWatcher.onTrustChanged = { [weak self] trusted in
            guard let self = self else { return }
            self.configLock.withLock { self._isAccessibilityTrusted = trusted }
            self.onAccessibilityTrustChanged?(trusted)
        }
        privacyWatcher.onAxDegradedChanged = { [weak self] degraded in
            self?.onAxDegradedChanged?(degraded)
        }
        privacyWatcher.onPendingFocusChanged = { [weak self] pending in
            self?.onPendingFocusChanged?(pending)
        }
        privacyWatcher.start()
        updateCursorPollerState()

        // 默认不监听空闲 mouseMoved 事件，避免浏览网页移动光标持续唤醒 60 FPS 渲染；仅在点击/拖拽/按键时响应，清醒期由主视图低频采样光标位置
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            autoreleasepool {
                let monitor = Unmanaged<InputMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handleCGEvent(type: type, event: event)
            }
            return Unmanaged.passUnretained(event)
        }

        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) {
            self.eventTap = tap
            configLock.withLock { _isEventTapActive = true }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            self.runLoopSource = source
            let thread = Thread { [weak self] in
                guard let self = self, let source = self.runLoopSource, let tap = self.eventTap else { return }
                let rl = CFRunLoopGetCurrent()
                self.tapRunLoop = rl
                CFRunLoopAddSource(rl, source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                CFRunLoopRun()
            }
            thread.name = "naiwa-event-tap"
            thread.qualityOfService = .userInitiated
            thread.start()
            self.tapThread = thread
            return
        }

        configLock.withLock { _isEventTapActive = false }
        installFallbackGlobalMonitors()
    }

    func stop() {
        privacyWatcher.stop()
        cursorPollTimer?.cancel()
        cursorPollTimer = nil
        if let obs = screenChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            screenChangeObserver = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl = tapRunLoop {
            CFRunLoopStop(rl)
        }
        tapRunLoop = nil
        eventTap = nil
        runLoopSource = nil
        tapThread = nil
        configLock.withLock { _isEventTapActive = false }

        for m in [globalKeyDownMonitor, globalKeyUpMonitor, globalFlagsMonitor, globalMouseDragMonitor, globalMouseDownMonitor] {
            if let m = m { NSEvent.removeMonitor(m) }
        }
        globalKeyDownMonitor = nil
        globalKeyUpMonitor = nil
        globalFlagsMonitor = nil
        globalMouseDragMonitor = nil
        globalMouseDownMonitor = nil
    }

    static func refreshCachedScreenFrames() {
        let frames = NSScreen.screens.map { $0.frame }
        if !frames.isEmpty {
            cachedScreenFrames = frames
        }
    }

    // 供清醒渲染期低频同步鼠标爪位：即时把光标归一化到缓存屏幕边界 [0,1]，避免 20 Hz 反复枚举 NSScreen.screens，不保存原始坐标
    static func normalizedCursorOnCurrentScreen() -> (Float, Float) {
        if cachedScreenFrames.isEmpty {
            refreshCachedScreenFrames()
        }
        let pt = NSEvent.mouseLocation
        let f = cachedScreenFrames.first(where: { $0.contains(pt) })
            ?? cachedScreenFrames.first
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let nx = clampf(Float((pt.x - f.origin.x) / max(1, f.size.width)), 0, 1)
        // AppKit 原点左下，统一转为自顶向下 [0,1] 与 CGEvent 坐标系一致
        let ny = clampf(1.0 - Float((pt.y - f.origin.y) / max(1, f.size.height)), 0, 1)
        return (nx, ny)
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                let activeNow = CGEvent.tapIsEnabled(tap: tap)
                configLock.withLock { _isEventTapActive = activeNow }
            }
            return
        }

        switch type {
        case .keyDown:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let flags = event.flags
            // 全局热键：Ctrl+Option+H 一键隐藏/显示，Ctrl+Option+P 切换屏边偷看模式（不与系统 Cmd+Option+H 冲突）
            if !isRepeat && flags.contains(.maskControl) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) {
                if code == 0x04 {
                    DispatchQueue.main.async { [weak self] in self?.onGlobalHotkey?("toggle-hide") }
                    return
                }
                if code == 0x23 {
                    DispatchQueue.main.async { [weak self] in self?.onGlobalHotkey?("toggle-peek") }
                    return
                }
            }
            if privacyWatcher.shouldBlockKeyInputSync() {
                return
            }
            // Tab / Return / Enter 常在登录表单中切入密码框，记录待复核避免下一键竞态
            if code == 0x30 || code == 0x24 || code == 0x4C {
                privacyWatcher.markFocusPendingVerification()
            } else {
                privacyWatcher.noteUserInput()
            }
            DispatchQueue.main.async { [weak self] in
                self?.onKeyDown?(code, isRepeat)
            }
        case .keyUp:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            DispatchQueue.main.async { [weak self] in
                self?.onKeyUp?(code)
            }
        case .flagsChanged:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let optNow = flags.contains(.maskAlternate)
            if optNow != lastOptionHeld {
                lastOptionHeld = optNow
                DispatchQueue.main.async { [weak self] in
                    self?.onOptionChanged?(optNow)
                }
            }
            if code == 0x39 {
                if privacyWatcher.shouldBlockKeyInputSync() { return }
                privacyWatcher.noteUserInput()
                emitCapsLockTap(code: code)
                return
            }
            let down = isModifierPressed(code: code, flags: flags)
            if down {
                if privacyWatcher.shouldBlockKeyInputSync() { return }
                privacyWatcher.noteUserInput()
            }
            DispatchQueue.main.async { [weak self] in
                if down {
                    self?.onKeyDown?(code, false)
                } else {
                    self?.onKeyUp?(code)
                }
            }
        case .leftMouseDragged:
            emitNormalizedCGMouse(event.location)
        case .leftMouseDown:
            // 点击可能将焦点切入密码框，强制置位焦点待确认
            privacyWatcher.markFocusPendingVerification()
            DispatchQueue.main.async { [weak self] in self?.onMouseDown?(false) }
        case .rightMouseDown:
            privacyWatcher.markFocusPendingVerification()
            DispatchQueue.main.async { [weak self] in self?.onMouseDown?(true) }
        default:
            break
        }
    }

    private func emitCapsLockTap(code: UInt16) {
        DispatchQueue.main.async { [weak self] in
            self?.onKeyDown?(code, false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.onKeyUp?(code)
        }
    }

    private func installFallbackGlobalMonitors() {
        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return }
            let flags = ev.modifierFlags
            if !ev.isARepeat && flags.contains(.control) && flags.contains(.option) && !flags.contains(.command) {
                if ev.keyCode == 0x04 { self.onGlobalHotkey?("toggle-hide"); return }
                if ev.keyCode == 0x23 { self.onGlobalHotkey?("toggle-peek"); return }
            }
            if self.privacyWatcher.shouldBlockKeyInputSync() { return }
            if ev.keyCode == 0x30 || ev.keyCode == 0x24 || ev.keyCode == 0x4C {
                self.privacyWatcher.markFocusPendingVerification()
            } else {
                self.privacyWatcher.noteUserInput()
            }
            self.onKeyDown?(ev.keyCode, ev.isARepeat)
        }
        globalKeyUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyUp) { [weak self] ev in
            self?.onKeyUp?(ev.keyCode)
        }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] ev in
            guard let self = self else { return }
            let opt = ev.modifierFlags.contains(.option)
            if opt != self.lastOptionHeld {
                self.lastOptionHeld = opt
                self.onOptionChanged?(opt)
            }
            if ev.keyCode == 0x39 {
                if self.privacyWatcher.shouldBlockKeyInputSync() { return }
                self.privacyWatcher.noteUserInput()
                self.emitCapsLockTap(code: ev.keyCode)
                return
            }
            let rawFlags = CGEventFlags(rawValue: UInt64(ev.modifierFlags.rawValue))
            let down = self.isModifierPressed(code: ev.keyCode, flags: rawFlags)
            if down {
                if self.privacyWatcher.shouldBlockKeyInputSync() { return }
                self.privacyWatcher.noteUserInput()
                self.onKeyDown?(ev.keyCode, false)
            } else {
                self.onKeyUp?(ev.keyCode)
            }
        }
        globalMouseDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            let (nx, ny) = Self.normalizedCursorOnCurrentScreen()
            self?.emitThrottledNormalizedMouse(nx: nx, ny: ny)
        }
        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] ev in
            self?.privacyWatcher.markFocusPendingVerification()
            self?.onMouseDown?(ev.type == .rightMouseDown)
        }
    }

    // 多屏自适应归一化：按光标所在显示器计算 [0,1]，不保存任何原始像素坐标
    private func emitNormalizedCGMouse(_ pt: CGPoint) {
        var displayId = CGMainDisplayID()
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(pt, 1, &displayId, &count) != .success || count == 0 {
            displayId = CGMainDisplayID()
        }
        let bounds = CGDisplayBounds(displayId)
        let nx = clampf(Float((pt.x - bounds.origin.x) / max(1, bounds.size.width)), 0, 1)
        let ny = clampf(Float((pt.y - bounds.origin.y) / max(1, bounds.size.height)), 0, 1)
        emitThrottledNormalizedMouse(nx: nx, ny: ny)
    }

    private func emitThrottledNormalizedMouse(nx: Float, ny: Float) {
        let now = CACurrentMediaTime()
        if now - lastMouseEmitTime < 0.045 { return }
        if hypot(nx - lastNormMouseX, ny - lastNormMouseY) < 0.006 { return }
        lastMouseEmitTime = now
        lastNormMouseX = nx
        lastNormMouseY = ny
        DispatchQueue.main.async { [weak self] in
            self?.onMouseMove?(nx, ny)
        }
    }

    // 区分左右独立修饰键位掩码；若事件未携带设备位则温和回退通用掩码
    private func isModifierPressed(code: UInt16, flags: CGEventFlags) -> Bool {
        let raw = flags.rawValue
        switch code {
        case 0x38:
            let hasDev = (raw & (Self.kDevLShiftMask | Self.kDevRShiftMask)) != 0
            return hasDev ? (raw & Self.kDevLShiftMask) != 0 : flags.contains(.maskShift)
        case 0x3C:
            let hasDev = (raw & (Self.kDevLShiftMask | Self.kDevRShiftMask)) != 0
            return hasDev ? (raw & Self.kDevRShiftMask) != 0 : flags.contains(.maskShift)
        case 0x3B:
            let hasDev = (raw & (Self.kDevLControlMask | Self.kDevRControlMask)) != 0
            return hasDev ? (raw & Self.kDevLControlMask) != 0 : flags.contains(.maskControl)
        case 0x3E:
            let hasDev = (raw & (Self.kDevLControlMask | Self.kDevRControlMask)) != 0
            return hasDev ? (raw & Self.kDevRControlMask) != 0 : flags.contains(.maskControl)
        case 0x3A:
            let hasDev = (raw & (Self.kDevLAlternateMask | Self.kDevRAlternateMask)) != 0
            return hasDev ? (raw & Self.kDevLAlternateMask) != 0 : flags.contains(.maskAlternate)
        case 0x3D:
            let hasDev = (raw & (Self.kDevLAlternateMask | Self.kDevRAlternateMask)) != 0
            return hasDev ? (raw & Self.kDevRAlternateMask) != 0 : flags.contains(.maskAlternate)
        case 0x37:
            let hasDev = (raw & (Self.kDevLCommandMask | Self.kDevRCommandMask)) != 0
            return hasDev ? (raw & Self.kDevLCommandMask) != 0 : flags.contains(.maskCommand)
        case 0x36:
            let hasDev = (raw & (Self.kDevLCommandMask | Self.kDevRCommandMask)) != 0
            return hasDev ? (raw & Self.kDevRCommandMask) != 0 : flags.contains(.maskCommand)
        case 0x3F:
            return flags.contains(.maskSecondaryFn)
        default:
            return false
        }
    }
}
