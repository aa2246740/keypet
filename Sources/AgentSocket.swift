import Foundation
import Darwin
import QuartzCore

// 显式绑定 libc flock(2)，规避 Darwin 模块内 struct flock 与函数 flock 的同名歧义
@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

// Agent 副驾枚举状态（严禁自由文本，只接受严格 ASCII 白名单）
enum AgentCopilotState: String, CaseIterable, Equatable {
    case working
    case thinking
    case waiting
    case done
    case error
    case idle

    // 多 Agent 聚合优先级：waiting > error > working/thinking > done > idle
    var priority: Int {
        switch self {
        case .waiting:  return 5
        case .error:    return 4
        case .working:  return 3
        case .thinking: return 3
        case .done:     return 2
        case .idle:     return 1
        }
    }
}

struct AgentDatagram: Equatable {
    let slot: String
    let state: AgentCopilotState
}

struct AgentUpdateResult: Equatable {
    let accepted: Bool
    let aggregatedState: AgentCopilotState
    let triggerEvent: AgentCopilotState?
    let upgradedCelebration: Bool
    let activeSlotCount: Int
}

// 纯函数协议解析 + 多槽位状态聚合器（无 UI/I/O 依赖，便于裁判确定性单测）
final class AgentStateAggregator {
    static let maxPayloadBytes = 32
    static let maxSlotNameLen = 16
    static let maxActiveSlots = 8
    static let staleExpirySeconds: Double = 1800.0     // 30 分钟自动过期
    static let longWorkThresholdSeconds: Double = 600.0 // working 持续 >= 10 分钟转 done 升级庆祝

    struct SlotRecord {
        var state: AgentCopilotState
        var updatedAt: Double
        var workingSince: Double?
    }

    private(set) var slots: [String: SlotRecord] = [:]

    var activeSlotCount: Int { slots.count }

    static func isValidSlotName(_ s: String) -> Bool {
        let utf8 = Array(s.utf8)
        guard !utf8.isEmpty && utf8.count <= maxSlotNameLen else { return false }
        for b in utf8 {
            let isLower = (b >= 0x61 && b <= 0x7A) // a-z
            let isDigit = (b >= 0x30 && b <= 0x39) // 0-9
            let isDash = (b == 0x2D)               // -
            if !isLower && !isDigit && !isDash { return false }
        }
        return true
    }

    // 严格 ASCII 白名单解析：<state> 或 <slot>:<state>，总长 <= 32 字节，严禁空白/控制字符/自由文本
    static func parsePayload(_ raw: Data) -> AgentDatagram? {
        guard !raw.isEmpty && raw.count <= maxPayloadBytes else { return nil }
        for b in raw {
            let ok = (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x3A
            if !ok { return nil }
        }
        guard let str = String(bytes: raw, encoding: .ascii) else { return nil }
        return parsePayloadString(str)
    }

    static func parsePayloadString(_ str: String) -> AgentDatagram? {
        let utf8 = str.utf8
        guard !utf8.isEmpty && utf8.count <= maxPayloadBytes else { return nil }
        for b in utf8 {
            let ok = (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x3A
            if !ok { return nil }
        }
        let parts = str.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 {
            guard let st = AgentCopilotState(rawValue: String(parts[0])) else { return nil }
            return AgentDatagram(slot: "default", state: st)
        } else if parts.count == 2 {
            let slotStr = String(parts[0])
            guard isValidSlotName(slotStr),
                  let st = AgentCopilotState(rawValue: String(parts[1])) else { return nil }
            return AgentDatagram(slot: slotStr, state: st)
        }
        return nil
    }

    func aggregatedState() -> AgentCopilotState {
        var best: AgentCopilotState = .idle
        for rec in slots.values {
            if rec.state.priority > best.priority {
                best = rec.state
            }
        }
        return best
    }

    @discardableResult
    func purgeExpired(now: Double) -> Bool {
        var removed = false
        for (k, rec) in slots {
            if (now - rec.updatedAt) >= Self.staleExpirySeconds {
                slots.removeValue(forKey: k)
                removed = true
            }
        }
        return removed
    }

    func nextExpiryTimestamp() -> Double? {
        var earliest: Double? = nil
        for rec in slots.values {
            let exp = rec.updatedAt + Self.staleExpirySeconds
            if earliest == nil || exp < earliest! {
                earliest = exp
            }
        }
        return earliest
    }

    func apply(_ dgram: AgentDatagram, now: Double) -> AgentUpdateResult {
        _ = purgeExpired(now: now)

        if dgram.state == .idle {
            slots.removeValue(forKey: dgram.slot)
            return AgentUpdateResult(
                accepted: true,
                aggregatedState: aggregatedState(),
                triggerEvent: nil,
                upgradedCelebration: false,
                activeSlotCount: slots.count
            )
        }

        let existing = slots[dgram.slot]
        if existing == nil && slots.count >= Self.maxActiveSlots {
            return AgentUpdateResult(
                accepted: false,
                aggregatedState: aggregatedState(),
                triggerEvent: nil,
                upgradedCelebration: false,
                activeSlotCount: slots.count
            )
        }

        var workingSince = existing?.workingSince
        var upgraded = false

        switch dgram.state {
        case .working:
            if existing?.state != .working || workingSince == nil {
                workingSince = now
            }
        case .done:
            // 仅同一槽位连续处于 working 达到或超过 10 分钟后直接切入 done 才升级庆祝
            if existing?.state == .working, let ws = workingSince, (now - ws) >= Self.longWorkThresholdSeconds {
                upgraded = true
            }
            workingSince = nil
        case .thinking, .waiting, .error, .idle:
            // 离开 working（含切到 thinking）必须重置连续 working 计时
            workingSince = nil
        }

        slots[dgram.slot] = SlotRecord(state: dgram.state, updatedAt: now, workingSince: workingSince)
        let agg = aggregatedState()
        // 仅当新事件优先级 >= 聚合状态优先级时才作为主导一次性演出事件，严禁低优先级事件打断 waiting
        let dominant = dgram.state.priority >= agg.priority
        return AgentUpdateResult(
            accepted: true,
            aggregatedState: agg,
            triggerEvent: dominant ? dgram.state : nil,
            upgradedCelebration: dominant && upgraded,
            activeSlotCount: slots.count
        )
    }
}

enum AgentSocket {
    // macOS sockaddr_un.sun_path 固定 104 字节，UTF-8 路径最多 103 字节（另留 1 字节给 NUL 终止符）
    static let maxSunPathBytes = 104
    static let maxSunPathUTF8Bytes = 103

    static var defaultSocketPath: String {
        KeyPetSettings.appSupportDir.appendingPathComponent("agent.sock").path
    }

    static func validateSunPath(_ path: String) -> Bool {
        let len = path.utf8.count
        return len > 0 && len < maxSunPathBytes
    }

    static func makeUnixAddr(_ path: String) -> sockaddr_un? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty && bytes.count < maxSunPathBytes else { return nil }
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<bytes.count {
                raw[i] = bytes[i]
            }
        }
        return addr
    }

    // 客户端单次发送数据报（供 --agent-status 早路径调用；常驻进程未运行时静默返回 false，不拉起 App）
    @discardableResult
    static func sendDatagram(payload: String, socketPath: String = defaultSocketPath) -> Bool {
        guard AgentStateAggregator.parsePayloadString(payload) != nil,
              var addr = makeUnixAddr(socketPath) else {
            return false
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFL, O_NONBLOCK)

        let bytes = Array(payload.utf8)
        let sent = bytes.withUnsafeBytes { rawBuf -> ssize_t in
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }
        return sent == bytes.count
    }
}

// 本地 Unix Datagram Socket 监听服务：0700 目录 + flock 单实例锁 + umask(077) 绑定 + kqueue 零轮询唤醒 + 单次过期定时器
final class AgentSocketServer {
    let socketPath: String
    let lockPath: String
    let aggregator = AgentStateAggregator()

    var onStateChanged: ((_ aggregated: AgentCopilotState, _ latestEvent: AgentCopilotState?, _ upgradedCelebration: Bool) -> Void)?

    private var lockFD: Int32 = -1
    private var sockFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var expiryTimer: DispatchSourceTimer?
    private(set) var isListening: Bool = false

    init(socketPath: String = AgentSocket.defaultSocketPath) {
        self.socketPath = socketPath
        self.lockPath = socketPath + ".lock"
    }

    deinit {
        stop()
    }

    // 父目录安全核验（fail-closed）：必须为真实目录（非符号链接）、归属当前 euid、权限严格 0700
    static func ensureSecureSocketDirectory(_ dirPath: String) -> Bool {
        var st = stat()
        let euid = Darwin.geteuid()
        if Darwin.lstat(dirPath, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                fputs("[naiwa-agent-sock] parent path is not a real directory (symlink/file rejected): \(dirPath)\n", stderr)
                return false
            }
            guard st.st_uid == euid else {
                fputs("[naiwa-agent-sock] parent dir owner mismatch (uid=\(st.st_uid) != euid=\(euid))\n", stderr)
                return false
            }
            if (st.st_mode & 0o7777) != 0o700 {
                guard Darwin.chmod(dirPath, 0o700) == 0 else {
                    fputs("[naiwa-agent-sock] chmod 0700 failed on existing dir errno=\(errno)\n", stderr)
                    return false
                }
            }
        } else {
            guard errno == ENOENT else {
                fputs("[naiwa-agent-sock] lstat parent dir failed errno=\(errno)\n", stderr)
                return false
            }
            do {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: dirPath, isDirectory: true),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                fputs("[naiwa-agent-sock] mkdir 0700 failed: \(error)\n", stderr)
                return false
            }
            guard Darwin.chmod(dirPath, 0o700) == 0 else {
                fputs("[naiwa-agent-sock] chmod 0700 failed after mkdir errno=\(errno)\n", stderr)
                return false
            }
        }

        var verified = stat()
        guard Darwin.lstat(dirPath, &verified) == 0,
              (verified.st_mode & S_IFMT) == S_IFDIR,
              verified.st_uid == euid,
              (verified.st_mode & 0o7777) == 0o700 else {
            fputs("[naiwa-agent-sock] parent dir failed post-check (must be real dir, owned by euid, mode 0700)\n", stderr)
            return false
        }
        return true
    }

    @discardableResult
    func start() -> Bool {
        if isListening { return true }
        guard AgentSocket.validateSunPath(socketPath) else {
            fputs("[naiwa-agent-sock] sun_path exceeds 103 UTF-8 bytes (104 including NUL): \(socketPath)\n", stderr)
            return false
        }

        // 1. 严格 fail-closed 核验 0700 父目录（拒符号链接、拒异属主、拒无法收紧的宽权限）
        let dirPath = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
        guard Self.ensureSecureSocketDirectory(dirPath) else {
            return false
        }

        // 2. 获取独立单实例 flock 锁文件（O_NOFOLLOW 防符号链接替换），全程持锁直至所有清理完成
        let euid = Darwin.geteuid()
        let lfd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lfd >= 0 else {
            fputs("[naiwa-agent-sock] open lock failed errno=\(errno)\n", stderr)
            return false
        }
        var lst = stat()
        guard Darwin.fstat(lfd, &lst) == 0,
              (lst.st_mode & S_IFMT) == S_IFREG,
              lst.st_uid == euid else {
            Darwin.close(lfd)
            return false
        }
        if posixFlock(lfd, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(lfd)
            return false
        }
        lockFD = lfd

        // 持锁后核验并收紧已有锁文件权限严格为 0600，二次 fstat 复核失败则 fail-closed 退出
        var lockedStat = stat()
        guard Darwin.fstat(lfd, &lockedStat) == 0,
              (lockedStat.st_mode & S_IFMT) == S_IFREG,
              lockedStat.st_uid == euid else {
            cleanupLock()
            return false
        }
        if (lockedStat.st_mode & 0o7777) != 0o600 {
            guard Darwin.fchmod(lfd, 0o600) == 0 else {
                fputs("[naiwa-agent-sock] fchmod 0600 failed on lock file errno=\(errno)\n", stderr)
                cleanupLock()
                return false
            }
            var postLockStat = stat()
            guard Darwin.fstat(lfd, &postLockStat) == 0,
                  (postLockStat.st_mode & S_IFMT) == S_IFREG,
                  postLockStat.st_uid == euid,
                  (postLockStat.st_mode & 0o7777) == 0o600 else {
                fputs("[naiwa-agent-sock] lock file post-fstat 0600 verification failed\n", stderr)
                cleanupLock()
                return false
            }
        }

        // 3. 持锁期间先 lstat 核验旧路径：仅当不存在（ENOENT）或为当前用户所有的真实 S_IFSOCK 时才清理，绝不误删普通文件/符号链接/目录
        var existingSockStat = stat()
        if Darwin.lstat(socketPath, &existingSockStat) == 0 {
            guard (existingSockStat.st_mode & S_IFMT) == S_IFSOCK,
                  existingSockStat.st_uid == euid else {
                fputs("[naiwa-agent-sock] refusing to unlink non-socket or foreign path at \(socketPath)\n", stderr)
                cleanupLock()
                return false
            }
            guard Darwin.unlink(socketPath) == 0 else {
                fputs("[naiwa-agent-sock] unlink stale socket failed errno=\(errno)\n", stderr)
                cleanupLock()
                return false
            }
        } else if errno != ENOENT {
            fputs("[naiwa-agent-sock] lstat existing socketPath failed errno=\(errno)\n", stderr)
            cleanupLock()
            return false
        }

        let sfd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard sfd >= 0 else {
            cleanupLock()
            return false
        }
        _ = Darwin.fcntl(sfd, F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(sfd, F_SETFL, O_NONBLOCK)

        guard var addr = AgentSocket.makeUnixAddr(socketPath) else {
            Darwin.close(sfd)
            cleanupLock()
            return false
        }

        let prevMask = Darwin.umask(0o077)
        let bindRes = withUnsafePointer(to: &addr) { addrPtr -> Int32 in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(sfd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = Darwin.umask(prevMask)

        guard bindRes == 0 else {
            fputs("[naiwa-agent-sock] bind failed errno=\(errno)\n", stderr)
            Darwin.close(sfd)
            cleanupLock()
            return false
        }

        // 绑定成功后必须校验 chmod 0600 与 lstat（真实套接字、当前用户、严格 0600），失败先在持锁期清理再放锁
        var sst = stat()
        guard Darwin.chmod(socketPath, 0o600) == 0,
              Darwin.lstat(socketPath, &sst) == 0,
              (sst.st_mode & S_IFMT) == S_IFSOCK,
              sst.st_uid == Darwin.geteuid(),
              (sst.st_mode & 0o7777) == 0o600 else {
            fputs("[naiwa-agent-sock] socket chmod/lstat verification failed (errno=\(errno))\n", stderr)
            _ = Darwin.unlink(socketPath)
            Darwin.close(sfd)
            cleanupLock()
            return false
        }
        sockFD = sfd

        // 4. kqueue 零轮询事件驱动唤醒；取消回调显式捕获局部 fd 避免快速停启误关新 fd
        let capturedFD = sfd
        let src = DispatchSource.makeReadSource(fileDescriptor: capturedFD, queue: .main)
        src.setEventHandler { [weak self] in
            self?.drainIncomingDatagrams()
        }
        src.setCancelHandler { [weak self] in
            Darwin.close(capturedFD)
            if self?.sockFD == capturedFD {
                self?.sockFD = -1
            }
        }
        src.resume()
        readSource = src
        isListening = true
        return true
    }

    func stop() {
        expiryTimer?.cancel()
        expiryTimer = nil
        if let src = readSource {
            // 先置 sockFD = -1 与 readSource = nil，再由 cancelHandler 关闭其捕获的旧 fd
            sockFD = -1
            readSource = nil
            src.cancel()
        } else if sockFD >= 0 {
            Darwin.close(sockFD)
            sockFD = -1
        }
        if isListening {
            var curSockStat = stat()
            if Darwin.lstat(socketPath, &curSockStat) == 0,
               (curSockStat.st_mode & S_IFMT) == S_IFSOCK,
               curSockStat.st_uid == Darwin.geteuid() {
                _ = Darwin.unlink(socketPath)
            }
            isListening = false
        }
        cleanupLock()
    }

    private func cleanupLock() {
        if lockFD >= 0 {
            _ = posixFlock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
            lockFD = -1
        }
    }

    private func drainIncomingDatagrams() {
        guard sockFD >= 0 else { return }
        // 读取 33 字节以可靠截获并拒绝超长（> 32 字节）数据报
        var buf = [UInt8](repeating: 0, count: AgentStateAggregator.maxPayloadBytes + 1)
        let now = CACurrentMediaTime()
        var anyAccepted = false
        var latestEvent: AgentCopilotState? = nil
        var anyUpgraded = false

        while true {
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                Darwin.recv(sockFD, raw.baseAddress, raw.count, MSG_DONTWAIT)
            }
            if n <= 0 {
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    if errno == EINTR { continue }
                }
                break
            }
            if n > AgentStateAggregator.maxPayloadBytes {
                continue
            }
            let payload = Data(buf[0..<Int(n)])
            guard let dgram = AgentStateAggregator.parsePayload(payload) else {
                continue
            }
            let res = aggregator.apply(dgram, now: now)
            if res.accepted {
                anyAccepted = true
                if let ev = res.triggerEvent {
                    if latestEvent == nil || ev.priority >= latestEvent!.priority {
                        latestEvent = ev
                    }
                    if res.upgradedCelebration { anyUpgraded = true }
                }
            }
        }

        if anyAccepted {
            let finalAgg = aggregator.aggregatedState()
            if let ev = latestEvent, ev.priority < finalAgg.priority {
                latestEvent = nil
                anyUpgraded = false
            }
            rescheduleSingleShotExpiryTimer(now: now)
            onStateChanged?(finalAgg, latestEvent, anyUpgraded)
        }
    }

    // 单次 DispatchSourceTimer 实现 30 分钟陈旧状态自动过期（绝不使用周期轮询定时器）
    private func rescheduleSingleShotExpiryTimer(now: Double) {
        expiryTimer?.cancel()
        expiryTimer = nil
        guard let nextExp = aggregator.nextExpiryTimestamp() else { return }
        let delay = max(0.05, nextExp - now)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay, repeating: .never, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let tNow = CACurrentMediaTime()
            let changed = self.aggregator.purgeExpired(now: tNow)
            self.rescheduleSingleShotExpiryTimer(now: tNow)
            if changed {
                self.onStateChanged?(self.aggregator.aggregatedState(), nil, false)
            }
        }
        timer.resume()
        expiryTimer = timer
    }
}
