import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import QuartzCore

// 多语种密码框语义词表与误判黑名单移植自 KuroCat (MIT, Copyright (c) 2026 KuroCat Contributors)，详见 THIRD_PARTY_NOTICES.md
// 严禁读取或存储任何输入框正文，仅检验 IsSecureEventInputEnabled 与 AX 控件角色/标签元数据。
enum PasswordLabelMatcher {
    private static let denySubstrings: [String] = [
        "搜索", "查找", "地址", "网址", "验证码", "动态码", "短信", "图形码",
        "备注", "标题", "正文", "评论", "聊天", "消息",
        "search", "find", "address", "url", "captcha", "otp", "sms",
        "filter", "query", "chat", "message", "comment", "editor", "console", "terminal",
        "pesquisar", "buscar", "suche", "поиск", "検索", "검색",
    ]

    private static let directPasswordSubstrings: [String] = [
        "密码", "口令", "パスワード", "비밀번호", "암호",
        "пароль", "contraseña", "contrasena", "mot de passe",
    ]

    private static let asciiPasswordTokens: Set<String> = [
        "password", "passcode", "passwd", "passphrase", "pwd",
        "pin", "senha", "passwort", "kennwort", "clave",
    ]

    static func looksLikePasswordFieldLabel(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 64 { return false }
        let lower = trimmed.lowercased()

        for bad in denySubstrings {
            if lower.contains(bad) { return false }
        }
        for kw in directPasswordSubstrings {
            if lower.contains(kw) { return true }
        }

        // 按非字母数字边界及 camelCase 切分 ASCII 词元（兼容 loginPassword / trade_pwd / user-passcode）
        var tokens: [String] = []
        var cur = ""
        var prevLower = false
        for ch in trimmed {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                if ch.isUppercase && prevLower && !cur.isEmpty {
                    tokens.append(cur)
                    cur = ""
                }
                prevLower = ch.isLowercase
                cur.append(ch.lowercased())
            } else {
                if !cur.isEmpty {
                    tokens.append(cur)
                    cur = ""
                }
                prevLower = false
            }
        }
        if !cur.isEmpty { tokens.append(cur) }

        for tok in tokens {
            if asciiPasswordTokens.contains(tok) { return true }
        }
        return false
    }
}

// AX 焦点字段三态探针结果：显式区分“已确认普通框”、“已确认密码框”与“AX 失败/不可验证（fail-closed）”
enum AxProbeOutcome: Equatable {
    case normalField
    case passwordField
    case unverifiable
}

// 独立后台隐私守卫：零 IPC 内核安全输入检测 + 0.08s 超时受控 AX 检查 + 慢进程熔断器 + 2 拍退出防抖
final class PasswordPrivacyWatcher {
    private struct BreakerEntry {
        var pid: pid_t
        var strikes: UInt8
        var trips: UInt8
        var cooldownUntil: Double
    }

    var onPrivacyChanged: ((Bool) -> Void)?
    var onTrustChanged: ((Bool) -> Void)?
    var onAxDegradedChanged: ((Bool) -> Void)?
    var onPendingFocusChanged: ((Bool) -> Void)?

    // 可注入测试钩子（生产默认走真实内核与 AX API，零额外开销）
    var secureInputChecker: () -> Bool = { IsSecureEventInputEnabled() }
    var trustChecker: () -> Bool = { AXIsProcessTrusted() }
    var frontPidProvider: () -> pid_t = { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }
    var axOutcomeProvider: ((pid_t) -> AxProbeOutcome)? = nil
    var callbackDispatcher: (@escaping () -> Void) -> Void = { block in
        DispatchQueue.main.async(execute: block)
    }

    private let stateLock = NSLock()
    private let wakeSem = DispatchSemaphore(value: 0)
    private var enabled: Bool = true
    private var paused: Bool = false
    private var lastUserActivityTime: Double = 0
    private var stopFlag: Bool = false
    private var workerThread: Thread?

    // 受 stateLock 保护的单一真相源：快路径安全输入置位与后台轮询共享同一 lastPublishedPrivacy，杜绝永久卡死隐私态
    private var lastPublishedPrivacy: Bool = false
    private var clearStreak: UInt8 = 0
    private var pendingFocusVerification: Bool = false
    private var focusGeneration: UInt64 = 0
    private var lastProbedFocusGeneration: UInt64 = 0
    private var axDegradedForFrontApp: Bool = !AXIsProcessTrusted()
    private var lastReportedDegraded: Bool = !AXIsProcessTrusted()
    private var lastReportedPending: Bool = false
    private var lastTrusted: Bool = AXIsProcessTrusted()

    private var breakerEntries: [BreakerEntry] = []
    private var lastAxCheckPid: pid_t = 0
    private var lastAxCheckTime: Double = 0
    private var lastAxOutcome: AxProbeOutcome = .normalField

    private let axTimeoutSec: Float = 0.15
    private let activePollIntervalSec: TimeInterval = 0.14
    private let idlePollIntervalSec: TimeInterval = 0.30
    private let idleAxSuppressAfterSec: Double = 2.5

    var isPrivacyActive: Bool {
        stateLock.lock()
        let v = enabled && !paused && lastPublishedPrivacy
        stateLock.unlock()
        return v
    }

    var isAxDegraded: Bool {
        stateLock.lock()
        let v = enabled && !paused && axDegradedForFrontApp
        stateLock.unlock()
        return v
    }

    var isPendingFocusVerification: Bool {
        stateLock.lock()
        let v = enabled && !paused && pendingFocusVerification
        stateLock.unlock()
        return v
    }

    private func dispatchEvents(
        privacy: Bool? = nil,
        trust: Bool? = nil,
        degraded: Bool? = nil,
        pending: Bool? = nil
    ) {
        if let t = trust {
            callbackDispatcher { [weak self] in self?.onTrustChanged?(t) }
        }
        if let p = privacy {
            callbackDispatcher { [weak self] in self?.onPrivacyChanged?(p) }
        }
        if let d = degraded {
            callbackDispatcher { [weak self] in self?.onAxDegradedChanged?(d) }
        }
        if let pf = pending {
            callbackDispatcher { [weak self] in self?.onPendingFocusChanged?(pf) }
        }
    }

    func setEnabled(_ value: Bool) {
        var notifyPrivacy: Bool? = nil
        var notifyDegraded: Bool? = nil
        var notifyPending: Bool? = nil
        stateLock.lock()
        enabled = value
        if !value {
            if lastPublishedPrivacy {
                lastPublishedPrivacy = false
                notifyPrivacy = false
            }
            clearStreak = 0
            pendingFocusVerification = false
            axDegradedForFrontApp = false
            if lastReportedDegraded {
                lastReportedDegraded = false
                notifyDegraded = false
            }
            if lastReportedPending {
                lastReportedPending = false
                notifyPending = false
            }
        } else {
            focusGeneration &+= 1
            pendingFocusVerification = true
            if !lastReportedPending {
                lastReportedPending = true
                notifyPending = true
            }
        }
        stateLock.unlock()
        dispatchEvents(privacy: notifyPrivacy, degraded: notifyDegraded, pending: notifyPending)
        wakeSem.signal()
    }

    func setPaused(_ value: Bool) {
        var notifyPending: Bool? = nil
        stateLock.lock()
        paused = value
        if value {
            pendingFocusVerification = false
            if lastReportedPending {
                lastReportedPending = false
                notifyPending = false
            }
        }
        stateLock.unlock()
        dispatchEvents(pending: notifyPending)
        wakeSem.signal()
    }

    // 焦点上下文切换（切换前台应用、鼠标点击、按 Tab/Enter）时立即置位待确认标志，封死首键竞态
    func markFocusPendingVerification() {
        var shouldMark = false
        var notifyPending: Bool? = nil
        stateLock.lock()
        shouldMark = enabled && !paused
        if shouldMark {
            focusGeneration &+= 1
            pendingFocusVerification = true
            lastUserActivityTime = CACurrentMediaTime()
            if !lastReportedPending {
                lastReportedPending = true
                notifyPending = true
            }
        }
        stateLock.unlock()
        if shouldMark {
            dispatchEvents(pending: notifyPending)
            wakeSem.signal()
        }
    }

    // 统一快路径安全输入置位：与后台轮询共享 stateLock 保护的 lastPublishedPrivacy，
    // 确保短暂 IsSecureEventInputEnabled() 结束后后台探测普通框必然回调 false 恢复。
    func noteSecureInputDetectedSync(now: Double = CACurrentMediaTime()) {
        var notifyPrivacy: Bool? = nil
        var notifyPending: Bool? = nil
        stateLock.lock()
        let activeAllowed = enabled && !paused
        if activeAllowed {
            lastUserActivityTime = now
            clearStreak = 0
            if !lastPublishedPrivacy {
                lastPublishedPrivacy = true
                notifyPrivacy = true
            }
            if pendingFocusVerification {
                pendingFocusVerification = false
                if lastReportedPending {
                    lastReportedPending = false
                    notifyPending = false
                }
            }
        }
        stateLock.unlock()
        if activeAllowed {
            dispatchEvents(privacy: notifyPrivacy, pending: notifyPending)
            wakeSem.signal()
        }
    }

    // 按键入口零 IPC 同步 fail-closed 拦截：
    // 1. 立即检查 IsSecureEventInputEnabled()，命中通过统一真相源置位隐私并静默丢弃（不唤醒渲染）
    // 2. 已确认隐私态、焦点切换待确认态、或开启隐私保护但 AX 不可用/不可验证/熔断降级态一律静默丢弃
    func shouldBlockKeyInputSync() -> Bool {
        stateLock.lock()
        let isEnabled = enabled
        let isPaused = paused
        stateLock.unlock()
        if !isEnabled || isPaused { return false }

        if secureInputChecker() {
            noteSecureInputDetectedSync()
            return true
        }

        stateLock.lock()
        let blocked = lastPublishedPrivacy || pendingFocusVerification || axDegradedForFrontApp
        let needWake = pendingFocusVerification
        stateLock.unlock()
        if needWake {
            wakeSem.signal()
        }
        return blocked
    }

    // 松键渲染唤醒静默判定：处于安全输入、隐私态、焦点待确认态或 AX 降级态时一律禁止唤醒渲染器
    func shouldSilenceKeyUpWakeSync() -> Bool {
        stateLock.lock()
        let isEnabled = enabled
        let isPaused = paused
        stateLock.unlock()
        if !isEnabled || isPaused { return false }

        if secureInputChecker() {
            noteSecureInputDetectedSync()
            return true
        }

        stateLock.lock()
        let silenced = lastPublishedPrivacy || pendingFocusVerification || axDegradedForFrontApp
        stateLock.unlock()
        return silenced
    }

    func noteUserInput() {
        stateLock.lock()
        lastUserActivityTime = CACurrentMediaTime()
        stateLock.unlock()
        wakeSem.signal()
    }

    static func promptAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let opts = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    func start() {
        stateLock.lock()
        if workerThread != nil {
            stateLock.unlock()
            return
        }
        stopFlag = false
        stateLock.unlock()

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "naiwa-privacy-watcher"
        thread.qualityOfService = .utility
        thread.start()
        stateLock.lock()
        workerThread = thread
        stateLock.unlock()
    }

    func stop() {
        stateLock.lock()
        stopFlag = true
        workerThread = nil
        stateLock.unlock()
        wakeSem.signal()
    }

    private func runLoop() {
        let initTrusted = trustChecker()
        stateLock.lock()
        lastTrusted = initTrusted
        let initDegraded = enabled && !paused && !initTrusted
        axDegradedForFrontApp = initDegraded
        lastReportedDegraded = initDegraded
        stateLock.unlock()
        dispatchEvents(trust: initTrusted, degraded: initDegraded)

        while true {
            stateLock.lock()
            let lastInputPeek = lastUserActivityTime
            let pendingPeek = pendingFocusVerification
            let hasFreshPending = pendingPeek && (focusGeneration != lastProbedFocusGeneration)
            let activePeek = lastPublishedPrivacy
            let degradedPeek = axDegradedForFrontApp
            stateLock.unlock()
            if !hasFreshPending {
                let waitSec = (activePeek || pendingPeek || degradedPeek || (CACurrentMediaTime() - lastInputPeek) <= idleAxSuppressAfterSec)
                    ? activePollIntervalSec
                    : idlePollIntervalSec
                _ = wakeSem.wait(timeout: .now() + waitSec)
            }

            stateLock.lock()
            let shouldStop = stopFlag
            stateLock.unlock()
            if shouldStop { break }

            autoreleasepool {
                stepPollOnce(now: CACurrentMediaTime())
            }
        }
    }

    // 单步轮询核心（生产线程与离线确定性单测共用同一状态机，确保无逻辑漂移）
    func stepPollOnce(now: Double) {
        stateLock.lock()
        let isEnabled = enabled
        let isPaused = paused
        let lastInput = lastUserActivityTime
        let genBefore = focusGeneration
        let forceFresh = pendingFocusVerification
        let prevTrusted = lastTrusted
        stateLock.unlock()

        let trusted = trustChecker()
        var notifyTrust: Bool? = nil
        if trusted != prevTrusted {
            stateLock.lock()
            lastTrusted = trusted
            stateLock.unlock()
            notifyTrust = trusted
        }

        if !isEnabled || isPaused {
            var notifyPrivacy: Bool? = nil
            var notifyDegraded: Bool? = nil
            var notifyPending: Bool? = nil
            stateLock.lock()
            if lastPublishedPrivacy {
                lastPublishedPrivacy = false
                notifyPrivacy = false
            }
            clearStreak = 0
            pendingFocusVerification = false
            axDegradedForFrontApp = false
            lastProbedFocusGeneration = genBefore
            if lastReportedDegraded {
                lastReportedDegraded = false
                notifyDegraded = false
            }
            if lastReportedPending {
                lastReportedPending = false
                notifyPending = false
            }
            stateLock.unlock()
            dispatchEvents(privacy: notifyPrivacy, trust: notifyTrust, degraded: notifyDegraded, pending: notifyPending)
            return
        }

        let (outcome, tripped) = probeFocusedPasswordField(
            trusted: trusted,
            lastInputTime: lastInput,
            forceFreshAx: forceFresh,
            now: now
        )

        var notifyPrivacy: Bool? = nil
        var notifyDegraded: Bool? = nil
        var notifyPending: Bool? = nil

        stateLock.lock()
        lastProbedFocusGeneration = genBefore
        let degradedNow: Bool

        switch outcome {
        case .passwordField:
            clearStreak = 0
            if !lastPublishedPrivacy {
                lastPublishedPrivacy = true
                notifyPrivacy = true
            }
            degradedNow = tripped
            if focusGeneration == genBefore {
                pendingFocusVerification = false
            }
        case .normalField:
            degradedNow = tripped
            if !tripped {
                if lastPublishedPrivacy {
                    // 2 拍（~280 ms）退出防抖，避免表单焦点短暂抖动导致睁眼漏气
                    clearStreak = clearStreak &+ 1
                    if clearStreak >= 2 {
                        lastPublishedPrivacy = false
                        clearStreak = 0
                        notifyPrivacy = false
                    }
                }
                if focusGeneration == genBefore {
                    pendingFocusVerification = false
                }
            } else {
                clearStreak = 0
            }
        case .unverifiable:
            // AX 无法核实焦点元素类型：强制保持 fail-closed 静默，不递增退出防抖、不清除待确认状态
            clearStreak = 0
            degradedNow = true
        }

        axDegradedForFrontApp = degradedNow
        if degradedNow != lastReportedDegraded {
            lastReportedDegraded = degradedNow
            notifyDegraded = degradedNow
        }
        let pendingNow = pendingFocusVerification
        if pendingNow != lastReportedPending {
            lastReportedPending = pendingNow
            notifyPending = pendingNow
        }
        stateLock.unlock()

        dispatchEvents(privacy: notifyPrivacy, trust: notifyTrust, degraded: notifyDegraded, pending: notifyPending)
    }

    private func isBreakerTripped(pid: pid_t, now: Double) -> Bool {
        for e in breakerEntries where e.pid == pid {
            if now < e.cooldownUntil { return true }
        }
        return false
    }

    private func recordAxLatency(pid: pid_t, outcome: AxProbeOutcome, elapsedMs: Double, now: Double) {
        // 只要本次 AX 查询成功得到明确结果（.normalField / .passwordField），即使 Electron 首次冷启动耗时 30~60ms 也不是卡死，直接清零连击计数
        if outcome != .unverifiable {
            if let idx = breakerEntries.firstIndex(where: { $0.pid == pid }) {
                breakerEntries[idx].strikes = 0
                breakerEntries[idx].trips = 0
                breakerEntries[idx].cooldownUntil = 0
            }
            return
        }
        // 仅当真正失败（.unverifiable）且接近 IPC 超时（>= 100ms）连续 3 次才短冷却熔断（10s/20s/30s），避免偶发 GC 或冷启动把前台应用永久拉黑 15 分钟
        guard elapsedMs >= 100.0 else {
            if let idx = breakerEntries.firstIndex(where: { $0.pid == pid }) {
                breakerEntries[idx].strikes = 0
            }
            return
        }
        if let idx = breakerEntries.firstIndex(where: { $0.pid == pid }) {
            breakerEntries[idx].strikes = breakerEntries[idx].strikes &+ 1
            if breakerEntries[idx].strikes >= 3 {
                let nextTrips = min(3, breakerEntries[idx].trips &+ 1)
                let cd: Double = nextTrips == 1 ? 10 : (nextTrips == 2 ? 20 : 30)
                breakerEntries[idx].strikes = 0
                breakerEntries[idx].trips = nextTrips
                breakerEntries[idx].cooldownUntil = now + cd
            }
        } else {
            if breakerEntries.count >= 64 { breakerEntries.removeFirst() }
            breakerEntries.append(BreakerEntry(
                pid: pid,
                strikes: 1,
                trips: 0,
                cooldownUntil: 0
            ))
        }
    }

    private func probeFocusedPasswordField(
        trusted: Bool,
        lastInputTime: Double,
        forceFreshAx: Bool,
        now: Double
    ) -> (outcome: AxProbeOutcome, axDegraded: Bool) {
        // 1. 零 IPC 内核安全输入标志：标准系统/浏览器密码框不依赖辅助功能权限即可立即闭眼
        if secureInputChecker() {
            return (.passwordField, false)
        }
        guard trusted else {
            return (.unverifiable, true)
        }

        let fgPid = frontPidProvider()
        if fgPid <= 0 || fgPid == ProcessInfo.processInfo.processIdentifier {
            return (.normalField, false)
        }

        if isBreakerTripped(pid: fgPid, now: now) {
            return (.unverifiable, true)
        }

        // 仅当上次已明确核实为非密码框（.normalField）且无待确认焦点时，空载 > 2.5s 或 80ms 节流窗口才复用缓存；
        // 上次若为 .unverifiable 严禁复用当作普通框放行
        if !forceFreshAx && lastAxOutcome == .normalField && lastAxCheckPid == fgPid && (now - lastInputTime) > idleAxSuppressAfterSec {
            return (.normalField, false)
        }
        if !forceFreshAx && lastAxOutcome != .unverifiable && lastAxCheckPid == fgPid && (now - lastAxCheckTime) < 0.08 {
            return (lastAxOutcome, false)
        }

        let t0 = CACurrentMediaTime()
        let outcome = axOutcomeProvider?(fgPid) ?? queryFocusedElementOutcome(fgPid: fgPid)
        let elapsedMs = (CACurrentMediaTime() - t0) * 1000.0
        recordAxLatency(pid: fgPid, outcome: outcome, elapsedMs: elapsedMs, now: now)

        lastAxCheckPid = fgPid
        lastAxCheckTime = now
        lastAxOutcome = outcome
        let tripped = isBreakerTripped(pid: fgPid, now: now)
        return (outcome, tripped || outcome == .unverifiable)
    }

    private func axCopyStringWithError(_ elem: AXUIElement, _ attr: String) -> (AXError, String?) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &ref)
        if err == .success {
            return (.success, ref as? String)
        }
        return (err, nil)
    }

    private static func isUnverifiableAttrError(_ err: AXError) -> Bool {
        // 合法属性缺省仅允许 .noValue / .attributeUnsupported；
        // .invalidUIElement（控件中途失效）及 .cannotComplete / .apiDisabled / .failure / .notImplemented 等一律 fail-closed 判不可验证
        err != .success && err != .noValue && err != .attributeUnsupported
    }

    // 纯静态三态判别器：区分确认密码框、确认普通/无输入焦点、与不可验证（fail-closed）
    static func classifyAxFocusedQuery(
        focusedErr: AXError,
        appProbeErr: AXError? = nil,
        appFocusedErr: AXError? = nil,
        appRole: String? = nil,
        roleErr: AXError? = nil,
        role: String? = nil,
        subroleErr: AXError? = nil,
        subrole: String? = nil,
        roleDescErr: AXError? = nil,
        roleDesc: String? = nil,
        labels: [(AXError, String?)] = []
    ) -> AxProbeOutcome {
        if focusedErr != .success {
            // 系统明确表示当前无焦点 UI 元素（如桌面 Finder 无编辑框）：仅当前台应用 AX 通道健康才视作普通非密码态
            if focusedErr == .noValue {
                if let aErr = appProbeErr, aErr != .success && aErr != .noValue {
                    return .unverifiable
                }
                return .normalField
            }
            // Electron / Chromium / 自绘前端（如 T3 Code、VS Code）未开启 DOM AX 树时，
            // sysWide.kAXFocusedUIElement 返回 .cannotComplete，但前台应用本身 AX 通道健康（AXApplication）且 appFocused 为 .noValue；
            // 此时内核 IsSecureEventInputEnabled() 仍实时守卫密码框，不应误杀为 AX 故障永久吞键
            if focusedErr == .cannotComplete,
               appFocusedErr == .noValue,
               appProbeErr == .success,
               appRole == "AXApplication" {
                return .normalField
            }
            // 其余 .cannotComplete / .apiDisabled / .attributeUnsupported / .failure / .invalidUIElement 一律 fail-closed
            return .unverifiable
        }

        var sawUnverifiable = false
        if subrole == "AXSecureTextField" {
            return .passwordField
        }
        if let sErr = subroleErr, isUnverifiableAttrError(sErr) {
            sawUnverifiable = true
        }

        // 任何合法焦点控件均应返回有效非空 AXRole；无法读出角色即不可验证，严禁当普通框放行
        guard roleErr == .success, let r = role, !r.isEmpty else {
            return .unverifiable
        }

        if r == "AXTextField" || r == "AXComboBox" {
            if let rd = roleDesc {
                let lower = rd.lowercased()
                if lower.contains("secure") || rd.contains("安全") || rd.contains("密码") || rd.contains("密碼") {
                    return .passwordField
                }
            }
            if let rdErr = roleDescErr, isUnverifiableAttrError(rdErr) {
                sawUnverifiable = true
            }
            if r == "AXTextField" {
                for (lErr, lVal) in labels {
                    if let label = lVal, PasswordLabelMatcher.looksLikePasswordFieldLabel(label) {
                        return .passwordField
                    }
                    if isUnverifiableAttrError(lErr) {
                        sawUnverifiable = true
                    }
                }
            }
        }
        return sawUnverifiable ? .unverifiable : .normalField
    }

    private func queryFocusedElementOutcome(fgPid: pid_t) -> AxProbeOutcome {
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, axTimeoutSec)

        var focusedRef: CFTypeRef?
        let focusedErr = AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        if focusedErr != .success {
            if focusedErr == .noValue {
                let appElem = AXUIElementCreateApplication(fgPid)
                AXUIElementSetMessagingTimeout(appElem, axTimeoutSec)
                var appRoleRef: CFTypeRef?
                let appErr = AXUIElementCopyAttributeValue(appElem, kAXRoleAttribute as CFString, &appRoleRef)
                return Self.classifyAxFocusedQuery(focusedErr: .noValue, appProbeErr: appErr)
            }
            if focusedErr == .cannotComplete {
                let appElem = AXUIElementCreateApplication(fgPid)
                AXUIElementSetMessagingTimeout(appElem, axTimeoutSec)
                var appFocusedRef: CFTypeRef?
                let appFocusedErr = AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &appFocusedRef)
                if appFocusedErr == .success, let appFocused = appFocusedRef {
                    focusedRef = appFocused
                } else {
                    let (appRoleErr, appRole) = axCopyStringWithError(appElem, kAXRoleAttribute as String)
                    return Self.classifyAxFocusedQuery(
                        focusedErr: .cannotComplete,
                        appProbeErr: appRoleErr,
                        appFocusedErr: appFocusedErr,
                        appRole: appRole
                    )
                }
            } else {
                return Self.classifyAxFocusedQuery(focusedErr: focusedErr)
            }
        }
        guard let focused = focusedRef else {
            return .unverifiable
        }

        let elem = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(elem, axTimeoutSec)

        let (subErr, subrole) = axCopyStringWithError(elem, kAXSubroleAttribute as String)
        if subrole == "AXSecureTextField" {
            return .passwordField
        }

        let (roleErr, role) = axCopyStringWithError(elem, kAXRoleAttribute as String)
        guard roleErr == .success, let r = role, !r.isEmpty else {
            return .unverifiable
        }

        // Electron / Chromium / CEF / 自绘金融登录框回退：仅读取单行输入框的角色描述与标签元数据，绝不读取 AXValue
        var roleDescErr: AXError? = nil
        var roleDesc: String? = nil
        var labels: [(AXError, String?)] = []
        if r == "AXTextField" || r == "AXComboBox" {
            let (rdErr, rdVal) = axCopyStringWithError(elem, kAXRoleDescriptionAttribute as String)
            roleDescErr = rdErr
            roleDesc = rdVal
            if r == "AXTextField" {
                for attr in [kAXDescriptionAttribute as String, "AXPlaceholderValue", kAXTitleAttribute as String] {
                    labels.append(axCopyStringWithError(elem, attr))
                }
            }
        }
        return Self.classifyAxFocusedQuery(
            focusedErr: .success,
            roleErr: roleErr,
            role: r,
            subroleErr: subErr,
            subrole: subrole,
            roleDescErr: roleDescErr,
            roleDesc: roleDesc,
            labels: labels
        )
    }
}
