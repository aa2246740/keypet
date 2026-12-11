import AppKit
import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import simd

// ---------------- 1. 隐私安全运行态诊断（runtime.log + status.json） ----------------
// 严格禁令：绝不记录任何按键正文、虚拟键码、剪贴板、原始屏幕坐标或前台窗口标题。
struct RuntimeStatusSnapshot: Codable, Equatable {
    var schemaVersion: Int = 1
    var pid: Int32
    var version: String
    var startedAt: String
    var updatedAt: String
    var activePackId: String
    var activePackSha256: String
    var driver: String
    var joints: Int
    var tris: Int
    var equippedProps: [String: String]
    var eventTapActive: Bool
    var axTrusted: Bool
    var listenGranted: Bool
    var agentSocketActive: Bool
    var privacyMode: Bool
    var axDegraded: Bool
    var userHidden: Bool
    var settled: Bool
    var targetFps: Int
    var fpsCap: Int
    var lowPowerMode: Bool
    var physFootprintMB: Double
    var lastError: String?
}

enum RuntimeDiagnostics {
    static let maxLogBytes: Int = 128 * 1024
    static let forbiddenPrivacyKeys: [String] = [
        "keytext", "keycode", "keystrokes", "clipboard", "pasteboard",
        "cursorx", "cursory", "mousex", "mousey", "windowtitle", "typedtext", "password"
    ]

    private static let ioQueue = DispatchQueue(label: "com.keypet.diagnostics.io", qos: .utility)
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static var statusFileURL: URL { KeyPetSettings.appSupportDir.appendingPathComponent("status.json") }
    static var logFileURL: URL { KeyPetSettings.appSupportDir.appendingPathComponent("runtime.log") }

    static func isoNow() -> String { isoFormatter.string(from: Date()) }

    private static func ensureSecureDir(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = chmod(dir.path, 0o700)
    }

    static func log(_ level: String, _ message: String, to fileURL: URL = logFileURL, mirrorStderr: Bool = true, sync: Bool = false) {
        let line = "[\(isoNow())] [\(level)] \(message)\n"
        if mirrorStderr {
            fputs("[keypet] \(message)\n", stderr)
        }
        let work = {
            ensureSecureDir(fileURL.deletingLastPathComponent())
            let fm = FileManager.default
            if let attr = try? fm.attributesOfItem(atPath: fileURL.path),
               let sz = attr[.size] as? Int,
               sz >= maxLogBytes {
                let backup = fileURL.appendingPathExtension("1")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: fileURL, to: backup)
                _ = chmod(backup.path, 0o600)
            }
            guard let data = line.data(using: .utf8) else { return }
            if fm.fileExists(atPath: fileURL.path),
               let fh = try? FileHandle(forWritingTo: fileURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
            _ = chmod(fileURL.path, 0o600)
        }
        if sync { ioQueue.sync(execute: work) } else { ioQueue.async(execute: work) }
    }

    static func writeStatus(_ snap: RuntimeStatusSnapshot, to fileURL: URL = statusFileURL, sync: Bool = false) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(snap) else { return }
        let work = {
            ensureSecureDir(fileURL.deletingLastPathComponent())
            try? data.write(to: fileURL, options: .atomic)
            _ = chmod(fileURL.path, 0o600)
        }
        if sync { ioQueue.sync(execute: work) } else { ioQueue.async(execute: work) }
    }

    static func containsForbiddenPrivacyField(jsonData: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return "invalid_json" }
        for k in obj.keys {
            let lk = k.lowercased()
            if forbiddenPrivacyKeys.contains(lk) { return k }
        }
        return nil
    }
}

// ---------------- 2. 白/暗双背景连续动态录屏 (--record-demo) ----------------
struct DemoRecordReport {
    let packId: String
    let frames: Int
    let fps: Int
    let width: Int
    let height: Int
    let darkHaloPct: Float
    let usedFfmpeg: Bool
    let outPath: String
    let stripPath: String?
}

enum DemoRecorder {
    private static let reverseKeycode: [String: UInt16] = {
        var map: [String: UInt16] = [:]
        for (kc, id) in MAC_KEYCODE_TO_NAIWA where map[id] == nil { map[id] = kc }
        return map
    }()

    static func findFfmpeg() -> String? {
        for cand in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: cand) { return cand }
        }
        return nil
    }

    // 扫描透明背景渲染帧的外缘 1px 轮廓纯白残留占比（用于检测暗色壁纸上的抠图白晕）
    static func measureSilhouetteWhiteHaloPct(bgra: [UInt8], width w: Int, height h: Int) -> (pct: Float, haloPx: Int, edgePx: Int) {
        var edgePx = 0
        var haloPx = 0
        for y in 1..<(h - 1) {
            let rowOff = y * w
            for x in 1..<(w - 1) {
                let i = (rowOff + x) * 4
                let a = bgra[i + 3]
                if a < 140 { continue }
                let aL = bgra[i - 1]
                let aR = bgra[i + 7]
                let aU = bgra[((y - 1) * w + x) * 4 + 3]
                let aD = bgra[((y + 1) * w + x) * 4 + 3]
                if aL <= 20 || aR <= 20 || aU <= 20 || aD <= 20 {
                    edgePx += 1
                    // 反预乘恢复真实 RGB 颜色
                    let invA = 255.0 / Float(max(1, Int(a)))
                    let b = min(255, Int(round(Float(bgra[i]) * invA)))
                    let g = min(255, Int(round(Float(bgra[i + 1]) * invA)))
                    let r = min(255, Int(round(Float(bgra[i + 2]) * invA)))
                    let minC = min(r, min(g, b))
                    let maxC = max(r, max(g, b))
                    if minC >= 244 && (maxC - minC) <= 10 {
                        haloPx += 1
                    }
                }
            }
        }
        let pct: Float = edgePx > 0 ? (Float(haloPx) * 100.0 / Float(edgePx)) : 0
        return (pct, haloPx, edgePx)
    }

    private static func makeBackgroundPair(w: Int, h: Int) -> (light: [UInt8], dark: [UInt8]) {
        var light = [UInt8](repeating: 255, count: w * h * 4)
        var dark = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let isGridY = (y % 24 == 0)
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let isGrid = isGridY || (x % 24 == 0)
                let chk = (((x / 16) + (y / 16)) & 1) == 0
                // BGRA 浅色桌面底 (#F4F6F9)
                let lr: UInt8 = isGrid ? 230 : (chk ? 245 : 240)
                let lg: UInt8 = isGrid ? 234 : (chk ? 247 : 243)
                let lb: UInt8 = isGrid ? 240 : (chk ? 250 : 247)
                light[idx] = lb; light[idx + 1] = lg; light[idx + 2] = lr; light[idx + 3] = 255
                // BGRA 深色 IDE 壁纸底 (#1A1D24)
                let dr: UInt8 = isGrid ? 40 : (chk ? 27 : 23)
                let dg: UInt8 = isGrid ? 45 : (chk ? 31 : 27)
                let db: UInt8 = isGrid ? 54 : (chk ? 38 : 33)
                dark[idx] = db; dark[idx + 1] = dg; dark[idx + 2] = dr; dark[idx + 3] = 255
            }
        }
        return (light, dark)
    }

    private static func compositePremulBGRA(src: [UInt8], w: Int, h: Int, lightBg: [UInt8], darkBg: [UInt8], into split: inout [UInt8], headerH: Int) {
        let outW = w * 2
        for y in 0..<h {
            let sRow = y * w * 4
            let dRowL = (y + headerH) * outW * 4
            let dRowR = dRowL + w * 4
            for x in 0..<w {
                let si = sRow + x * 4
                let sb = Int(src[si]), sg = Int(src[si + 1]), sr = Int(src[si + 2]), sa = Int(src[si + 3])
                let inv = 255 - sa
                let li = dRowL + x * 4
                let ri = dRowR + x * 4
                split[li]     = UInt8(min(255, sb + (Int(lightBg[si])     * inv) / 255))
                split[li + 1] = UInt8(min(255, sg + (Int(lightBg[si + 1]) * inv) / 255))
                split[li + 2] = UInt8(min(255, sr + (Int(lightBg[si + 2]) * inv) / 255))
                split[li + 3] = 255
                split[ri]     = UInt8(min(255, sb + (Int(darkBg[si])      * inv) / 255))
                split[ri + 1] = UInt8(min(255, sg + (Int(darkBg[si + 1])  * inv) / 255))
                split[ri + 2] = UInt8(min(255, sr + (Int(darkBg[si + 2])  * inv) / 255))
                split[ri + 3] = 255
            }
        }
        // 中央 2px 分隔线
        for y in headerH..<(headerH + h) {
            let mid = (y * outW + w - 1) * 4
            for dx in 0..<2 {
                let o = mid + dx * 4
                split[o] = 110; split[o + 1] = 104; split[o + 2] = 98; split[o + 3] = 255
            }
        }
    }

    private static func stampHeaderBGRA(into split: inout [UInt8], outW: Int, headerH: Int, leftLabel: String, rightLabel: String, progress: Float) {
        for y in 0..<headerH {
            let row = y * outW * 4
            for x in 0..<outW {
                let o = row + x * 4
                if y >= headerH - 3 && Float(x) <= Float(outW) * progress {
                    split[o] = 68; split[o + 1] = 158; split[o + 2] = 248; split[o + 3] = 255
                } else {
                    split[o] = 32; split[o + 1] = 27; split[o + 2] = 24; split[o + 3] = 255
                }
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        split.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr, width: outW, height: headerH, bitsPerComponent: 8,
                    bytesPerRow: outW * 4, space: cs,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                  ) else { return }
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, 10, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1)
            ]
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: 0, width: outW / 2 - 6, height: headerH))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: leftLabel, attributes: attrs))
            ctx.textPosition = CGPoint(x: 10, y: 8)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
            let rightTag = CTLineCreateWithAttributedString(NSAttributedString(string: rightLabel, attributes: attrs))
            ctx.textPosition = CGPoint(x: CGFloat(outW / 2 + 10), y: 8)
            CTLineDraw(rightTag, ctx)
        }
    }

    private static func writeBGRAPng(_ bgra: [UInt8], width w: Int, height h: Int, to url: URL) throws {
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            rgba[i] = bgra[i + 2]; rgba[i + 1] = bgra[i + 1]; rgba[i + 2] = bgra[i]; rgba[i + 3] = bgra[i + 3]
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let prov = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: w * 4, space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "KeyPetDemo", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG \(url.path)"])
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "KeyPetDemo", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG \(url.path)"])
        }
    }

    private static func canonicalOutputPath(_ url: URL) throws -> String {
        var remaining = url.standardizedFileURL.path.split(separator: "/").map(String.init)
        var current = URL(fileURLWithPath: "/")
        var hops = 0
        while !remaining.isEmpty {
            let comp = remaining.removeFirst()
            if comp == "." || comp.isEmpty { continue }
            if comp == ".." {
                current.deleteLastPathComponent()
                continue
            }
            let next = current.appendingPathComponent(comp)
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: next.path) {
                hops += 1
                guard hops <= 40 else {
                    throw NSError(
                        domain: "KeyPetActing",
                        code: 8,
                        userInfo: [NSLocalizedDescriptionKey: "Too many levels of symbolic links while resolving '\(url.path)'."]
                    )
                }
                let destComps = dest.split(separator: "/").map(String.init)
                if dest.hasPrefix("/") {
                    current = URL(fileURLWithPath: "/")
                    remaining = destComps + remaining
                } else {
                    remaining = destComps + remaining
                }
            } else {
                current = next
            }
        }
        return current.standardizedFileURL.path
    }

    private static func createDirectoryRollingBackOnError(_ dir: URL) throws {
        var toCreate: [URL] = []
        var walk = dir.standardizedFileURL
        while walk.path != "/" && !FileManager.default.fileExists(atPath: walk.path) {
            toCreate.append(walk)
            walk.deleteLastPathComponent()
        }
        var created: [URL] = []
        do {
            for d in toCreate.reversed() {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: false)
                created.append(d)
            }
        } catch {
            for d in created.reversed() { _ = rmdir(d.path) }
            throw error
        }
    }

    private static func sameExistingInode(_ pathA: String, _ pathB: String) -> Bool {
        var stA = stat()
        var stB = stat()
        guard stat(pathA, &stA) == 0, stat(pathB, &stB) == 0 else { return false }
        return stA.st_dev == stB.st_dev && stA.st_ino == stB.st_ino
    }

    private static func filenamesEquivalentFallback(_ nameA: String, _ nameB: String, existingDir: String) -> Bool {
        let dirURL = URL(fileURLWithPath: existingDir)
        let caseSensitive = (try? dirURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? true
        let a = NSMutableString(string: nameA)
        let b = NSMutableString(string: nameB)
        if !caseSensitive {
            CFStringFold(a, .compareCaseInsensitive, nil)
            CFStringFold(b, .compareCaseInsensitive, nil)
        }
        CFStringNormalize(a, .D)
        CFStringNormalize(b, .D)
        return a == b
    }

    /// 在已有目录内建立 0700 私有临时目录探测挂载卷的内核文件名等价规则（如 APFS σ/ς、NFC/NFD），
    /// 全程不触碰最终用户输出路径、不预建用户目录；若目录 ACL 禁建子目录导致探测不可用，则按卷大小写属性回退至 CoreFoundation Unicode 折叠比较。
    private static func filenamesCollideOnMount(nameA: String, nameB: String, existingDir: String) -> Bool {
        if nameA == nameB { return true }
        let tmplPath = URL(fileURLWithPath: existingDir).appendingPathComponent(".kp-probe-XXXXXX").path
        var tmpl = Array(tmplPath.utf8CString)
        let created: String? = tmpl.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        guard let probeDir = created else {
            return filenamesEquivalentFallback(nameA, nameB, existingDir: existingDir)
        }
        defer { _ = rmdir(probeDir) }

        let pA = URL(fileURLWithPath: probeDir).appendingPathComponent(nameA).path
        let pB = URL(fileURLWithPath: probeDir).appendingPathComponent(nameB).path
        let fd = open(pA, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            return filenamesEquivalentFallback(nameA, nameB, existingDir: existingDir)
        }
        close(fd)
        defer { _ = unlink(pA) }
        return sameExistingInode(pA, pB)
    }

    /// 结合内核 inode 比对、完整符号链接展开与私有临时目录卷内探测，判断两输出路径是否指向同一文件。
    private static func pathsCollideOnFilesystem(_ a: URL, _ b: URL) throws -> Bool {
        if sameExistingInode(a.path, b.path) { return true }
        let ca = try canonicalOutputPath(a)
        let cb = try canonicalOutputPath(b)
        if ca == cb { return true }

        let compsA = ca.split(separator: "/").map(String.init)
        let compsB = cb.split(separator: "/").map(String.init)
        guard compsA.count == compsB.count, !compsA.isEmpty else { return false }

        var prefixPath = "/"
        var firstDiffIdx = compsA.count
        for i in 0..<compsA.count {
            let nextA = (prefixPath == "/") ? ("/" + compsA[i]) : (prefixPath + "/" + compsA[i])
            let nextB = (prefixPath == "/") ? ("/" + compsB[i]) : (prefixPath + "/" + compsB[i])
            if i < compsA.count - 1 && sameExistingInode(nextA, nextB) {
                prefixPath = nextA
                continue
            }
            firstDiffIdx = i
            break
        }
        guard firstDiffIdx < compsA.count else { return true }
        for i in firstDiffIdx..<compsA.count {
            if !filenamesCollideOnMount(nameA: compsA[i], nameB: compsB[i], existingDir: prefixPath) {
                return false
            }
        }
        return true
    }

    static func record(
        renderer: MetalRenderer,
        to outURL: URL,
        stripURL: URL? = nil,
        fps: Int = 30,
        totalFrames: Int = 180,
        panelWidth: Int = 360,
        panelHeight: Int = 396
    ) throws -> DemoRecordReport {
        let stage = renderer.stage
        let isDesk = (stage.manifest.driver == .deskTyper) && stage.manifest.desk.enabled
        // 保持 H.264 偶数尺寸
        let pw = (panelWidth / 2) * 2
        let ph = (panelHeight / 2) * 2
        let headerH = 26
        let outW = pw * 2
        let outH = ph + headerH

        let (lightBg, darkBg) = makeBackgroundPair(w: pw, h: ph)
        var splitBuf = [UInt8](repeating: 255, count: outW * outH * 4)

        let wantVideo = outURL.pathExtension.lowercased() == "mp4" || outURL.pathExtension.lowercased() == "mov"
        let ffmpegPath = wantVideo ? findFfmpeg() : nil
        var proc: Process? = nil
        var stdinPipe: Pipe? = nil

        if let ff = ffmpegPath {
            try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ff)
            p.arguments = [
                "-y", "-loglevel", "error",
                "-f", "rawvideo", "-pixel_format", "bgra",
                "-video_size", "\(outW)x\(outH)",
                "-framerate", "\(fps)",
                "-i", "pipe:0",
                "-c:v", "libx264", "-pix_fmt", "yuv420p",
                "-preset", "veryfast", "-crf", "20",
                "-movflags", "+faststart",
                outURL.path
            ]
            let pipe = Pipe()
            p.standardInput = pipe
            p.standardOutput = FileHandle.nullDevice
            try p.run()
            proc = p
            stdinPipe = pipe
        }

        // 先测一次纯站姿角色轮廓白晕（不含键盘外框），记录真实 darkHaloPct
        stage.clearPreviewComboState()
        stage.applyPoseSnapshot(seated: false, privacy: false)
        var haloPct: Float = 0
        if let standBgra = renderer.renderOffscreenBGRA(width: pw, height: ph, bg: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0), includeHud: false) {
            haloPct = measureSilhouetteWhiteHaloPct(bgra: standBgra, width: pw, height: ph).pct
        }

        var fakeNow = 3000.0
        stage.clockProvider = { fakeNow }
        stage.hardwareKeyDownChecker = { _ in true }
        stage.applyPoseSnapshot(seated: isDesk, privacy: false)

        let dt = 1.0 / Float(max(1, fps))
        let tapSeq = ["A", "S", "D", "F", "J", "K", "L", "SPACE", "W", "E", "R", "ENTER"]
        var heldCodes: [UInt16] = []
        var activeTapIdx = -1
        var triggeredAmbient = false
        var triggeredPoke = false
        var triggeredLv3 = false
        var triggeredPrivacy = false

        func releaseAll() {
            for kc in heldCodes { _ = stage.onKeyUp(keyCode: kc) }
            heldCodes.removeAll()
        }
        func press(_ keyId: String) {
            if let kc = reverseKeycode[keyId] {
                stage.onKeyDown(keyCode: kc, isRepeat: false)
                if !heldCodes.contains(kc) { heldCodes.append(kc) }
            }
        }

        // 选取 6 个代表性关键帧拼出 2x3 白/暗双背景静态审阅图
        let captureFracs: [Float] = [0.08, 0.28, 0.50, 0.67, 0.80, 0.94]
        let captureFrames = Set(captureFracs.map { max(0, min(totalFrames - 1, Int(round($0 * Float(max(1, totalFrames - 1)))))) })
        var keyShots: [(Int, [UInt8])] = []

        for fi in 0..<totalFrames {
            let p = Float(fi) / Float(max(1, totalFrames - 1))
            let phaseLabel: String
            if p < 0.18 {
                phaseLabel = "1/6 IDLE + AMBIENT"
                if !triggeredAmbient && p >= 0.05 {
                    triggeredAmbient = true
                    _ = stage.triggerOrganicAmbientMoment(now: fakeNow, lowPowerMode: false)
                }
            } else if p < 0.42 {
                phaseLabel = "2/6 RAPID TYPING"
                let stepIdx = Int(((p - 0.18) / 0.24) * Float(tapSeq.count))
                if stepIdx != activeTapIdx && stepIdx < tapSeq.count {
                    releaseAll()
                    activeTapIdx = stepIdx
                    press(tapSeq[stepIdx])
                }
            } else if p < 0.60 {
                phaseLabel = "3/6 A+WIN+CTRL + MOUSE"
                if activeTapIdx != 999 {
                    releaseAll(); activeTapIdx = 999
                    press("A"); press("WIN"); press("CTRL")
                }
                let mp = (p - 0.42) / 0.18
                stage.onMouseMove(nx: 0.45 - 0.35 * sin(mp * .pi), ny: 0.35 + 0.45 * mp)
            } else if p < 0.73 {
                phaseLabel = "4/6 POKE / SIGNATURE"
                if !triggeredPoke {
                    triggeredPoke = true
                    releaseAll()
                    stage.onBellyPoke()
                }
            } else if p < 0.86 {
                phaseLabel = "5/6 LV.3 MAX AURA"
                if !triggeredLv3 {
                    triggeredLv3 = true
                    stage.setLv3PreviewState(frameSlot: 0)
                }
            } else {
                phaseLabel = stage.usesHandCoverPrivacy ? "6/6 PRIVACY EYE COVER" : "6/6 PRIVACY 180 TURN"
                if !triggeredPrivacy {
                    triggeredPrivacy = true
                    stage.clearPreviewComboState()
                    stage.setPrivacyMode(true, snapPose: false)
                }
            }

            // 以 60Hz 子步推进以保证物理积分稳定性
            let sub = max(1, Int(ceil(dt / (1.0 / 60.0))))
            let subDt = dt / Float(sub)
            for _ in 0..<sub {
                fakeNow += Double(subDt)
                stage.step(subDt, frameSlot: 0, lowPowerMode: false)
            }

            guard let frameBgra = renderer.renderOffscreenBGRA(
                width: pw, height: ph,
                bg: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                includeHud: true
            ) else {
                throw NSError(domain: "KeyPetDemo", code: 2, userInfo: [NSLocalizedDescriptionKey: "Offscreen frame failed at \(fi)"])
            }
            compositePremulBGRA(src: frameBgra, w: pw, h: ph, lightBg: lightBg, darkBg: darkBg, into: &splitBuf, headerH: headerH)
            let leftHdr = "\(stage.manifest.id) | \(phaseLabel)"
            let rightHdr = String(format: "DARK BG | f=%d/%d | halo=%.1f%%", fi + 1, totalFrames, haloPct)
            stampHeaderBGRA(into: &splitBuf, outW: outW, headerH: headerH, leftLabel: leftHdr, rightLabel: rightHdr, progress: p)

            if let pipe = stdinPipe {
                try splitBuf.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        try pipe.fileHandleForWriting.write(contentsOf: UnsafeRawBufferPointer(start: base, count: raw.count))
                    }
                }
            }
            if captureFrames.contains(fi) {
                keyShots.append((fi, splitBuf))
            }
        }

        if let pipe = stdinPipe, let p = proc {
            try? pipe.fileHandleForWriting.close()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                throw NSError(domain: "KeyPetDemo", code: 3, userInfo: [NSLocalizedDescriptionKey: "ffmpeg exited with \(p.terminationStatus)"])
            }
        }

        // 构建 2x3 关键帧双背景汇总 PNG（若未找到 ffmpeg 或指定了 --strip 或输出后缀为 .png）
        func saveStrip(to url: URL) throws {
            let shots = keyShots.sorted { $0.0 < $1.0 }
            guard !shots.isEmpty else { return }
            let cols = 2
            let rows = max(1, (shots.count + cols - 1) / cols)
            let gridW = outW * cols
            let gridH = outH * rows
            var grid = [UInt8](repeating: 24, count: gridW * gridH * 4)
            for (k, (_, buf)) in shots.enumerated() {
                let gx = (k % cols) * outW
                let gy = (k / cols) * outH
                for y in 0..<outH {
                    let sOff = y * outW * 4
                    let dOff = ((gy + y) * gridW + gx) * 4
                    grid.replaceSubrange(dOff..<(dOff + outW * 4), with: buf[sOff..<(sOff + outW * 4)])
                }
            }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeBGRAPng(grid, width: gridW, height: gridH, to: url)
        }

        var actualStrip: String? = nil
        if let su = stripURL {
            try saveStrip(to: su)
            actualStrip = su.path
        } else if ffmpegPath == nil {
            let pngOut = wantVideo ? outURL.deletingPathExtension().appendingPathExtension("png") : outURL
            try saveStrip(to: pngOut)
            actualStrip = pngOut.path
        }

        stage.clearPreviewComboState()
        stage.setPrivacyMode(false, snapPose: true)
        stage.hardwareKeyDownChecker = { _ in false }
        stage.applyPoseSnapshot(seated: isDesk, privacy: false)

        return DemoRecordReport(
            packId: stage.manifest.id,
            frames: totalFrames,
            fps: fps,
            width: outW,
            height: outH,
            darkHaloPct: haloPct,
            usedFfmpeg: ffmpegPath != nil,
            outPath: ffmpegPath != nil ? outURL.path : (actualStrip ?? outURL.path),
            stripPath: actualStrip
        )
    }

    // 录制全套 10 组通用 VTuber 演艺剧目合集视频与 2x5 高清静帧总览（浅/暗双背景）
    static func recordActingShowcase(
        renderer: MetalRenderer,
        to outURL: URL,
        gridURL: URL? = nil,
        fps: Int = 30,
        panelWidth: Int = 440,
        panelHeight: Int = 484
    ) throws -> DemoRecordReport {
        let stage = renderer.stage
        guard stage.usesHandCoverPrivacy else {
            throw NSError(
                domain: "KeyPetActing",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Pack '\(stage.manifest.id)' does not support shared 2.5D VTuber acting routines (requires flatPaperShading + arm IK)."]
            )
        }

        let ext = outURL.pathExtension.lowercased()
        let wantVideo = (ext == "mp4" || ext == "mov")
        let wantPng = (ext == "png")
        guard wantVideo || wantPng else {
            throw NSError(
                domain: "KeyPetActing",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Unsupported output extension '.\(ext)' for --acting-showcase (expected .mp4, .mov, or .png)."]
            )
        }
        if let gu = gridURL {
            if wantVideo, try pathsCollideOnFilesystem(outURL, gu) {
                throw NSError(
                    domain: "KeyPetActing",
                    code: 6,
                    userInfo: [NSLocalizedDescriptionKey: "Video output and --grid cannot point to the same path: \(outURL.path)."]
                )
            }
            let gExt = gu.pathExtension.lowercased()
            guard gExt == "png" else {
                throw NSError(
                    domain: "KeyPetActing",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Unsupported --grid extension '.\(gExt)' (expected .png)."]
                )
            }
        }

        let ffmpegPath: String?
        if wantVideo {
            guard let ff = findFfmpeg() else {
                throw NSError(
                    domain: "KeyPetActing",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "ffmpeg not found in PATH; pass a .png output path or install ffmpeg to encode .\(ext)."]
                )
            }
            ffmpegPath = ff
        } else {
            ffmpegPath = nil
        }

        let pw = (panelWidth / 2) * 2
        let ph = (panelHeight / 2) * 2
        let headerH = 26
        let outW = pw * 2
        let outH = ph + headerH

        let (lightBg, darkBg) = makeBackgroundPair(w: pw, h: ph)
        var splitBuf = [UInt8](repeating: 255, count: outW * outH * 4)

        let routines = VTuberRoutineId.allCases
        let perClipSec: Float = 1.65
        let framesPerClip = max(12, Int(round(perClipSec * Float(fps))))
        let totalFrames = routines.count * framesPerClip
        let needGrid = wantPng || (gridURL != nil)

        var proc: Process? = nil
        var stdinPipe: Pipe? = nil

        if let ff = ffmpegPath {
            try createDirectoryRollingBackOnError(outURL.deletingLastPathComponent())
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ff)
            p.arguments = [
                "-y", "-loglevel", "error",
                "-f", "rawvideo", "-pixel_format", "bgra",
                "-video_size", "\(outW)x\(outH)",
                "-framerate", "\(fps)",
                "-i", "pipe:0",
                "-c:v", "libx264", "-pix_fmt", "yuv420p",
                "-preset", "veryfast", "-crf", "20",
                "-movflags", "+faststart",
                outURL.path
            ]
            let pipe = Pipe()
            p.standardInput = pipe
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            proc = p
            stdinPipe = pipe
        }

        stage.applyPoseSnapshot(seated: true, privacy: false)
        var haloPct: Float = 0.0
        if let standBgra = renderer.renderOffscreenBGRA(width: pw, height: ph, bg: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0), includeHud: false) {
            haloPct = measureSilhouetteWhiteHaloPct(bgra: standBgra, width: pw, height: ph).pct
        }

        var gridTiles: [[UInt8]] = []
        let singleOutH = ph + headerH
        do {
            for (ri, routine) in routines.enumerated() {
                if wantVideo {
                    let dur = routine.duration
                    for k in 0..<framesPerClip {
                        let frac = Float(k) / Float(max(1, framesPerClip - 1))
                        let t = frac * dur
                        stage.applyActingSnapshot(routine: routine, atTime: t, seated: true, frameSlot: 0)
                        guard let frameBgra = renderer.renderOffscreenBGRA(
                            width: pw, height: ph,
                            bg: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                            includeHud: false
                        ) else {
                            throw NSError(domain: "KeyPetActing", code: 2, userInfo: [NSLocalizedDescriptionKey: "Render failed at \(routine.rawValue)"])
                        }
                        compositePremulBGRA(src: frameBgra, w: pw, h: ph, lightBg: lightBg, darkBg: darkBg, into: &splitBuf, headerH: headerH)
                        let globalP = Float(ri * framesPerClip + k) / Float(max(1, totalFrames - 1))
                        let leftHdr = "\(stage.manifest.id) | \(ri + 1)/\(routines.count) \(routine.shortLabel)"
                        let rightHdr = String(format: "DARK BG | t=%.2fs | halo=%.1f%%", t, haloPct)
                        stampHeaderBGRA(into: &splitBuf, outW: outW, headerH: headerH, leftLabel: leftHdr, rightLabel: rightHdr, progress: globalP)
                        if let pipe = stdinPipe {
                            try splitBuf.withUnsafeBytes { raw in
                                if let base = raw.baseAddress {
                                    try pipe.fileHandleForWriting.write(contentsOf: UnsafeRawBufferPointer(start: base, count: raw.count))
                                }
                            }
                        }
                    }
                }

                // 单独抓取高潮帧用于 2x5 高清静态拼图
                if needGrid {
                    stage.applyActingSnapshot(routine: routine, atTime: routine.showcaseTime, seated: true, frameSlot: 0)
                    guard let peakBgra = renderer.renderOffscreenBGRA(
                        width: pw, height: ph,
                        bg: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                        includeHud: false
                    ) else {
                        throw NSError(domain: "KeyPetActing", code: 2, userInfo: [NSLocalizedDescriptionKey: "Grid peak render failed at \(routine.rawValue)"])
                    }
                    var tile = [UInt8](repeating: 255, count: pw * singleOutH * 4)
                    for y in 0..<ph {
                        for x in 0..<pw {
                            let sOff = (y * pw + x) * 4
                            let dOff = ((y + headerH) * pw + x) * 4
                            let a = Int(peakBgra[sOff + 3])
                            let inv = 255 - a
                            tile[dOff + 0] = UInt8(min(255, Int(peakBgra[sOff + 0]) + (Int(lightBg[sOff + 0]) * inv + 127) / 255))
                            tile[dOff + 1] = UInt8(min(255, Int(peakBgra[sOff + 1]) + (Int(lightBg[sOff + 1]) * inv + 127) / 255))
                            tile[dOff + 2] = UInt8(min(255, Int(peakBgra[sOff + 2]) + (Int(lightBg[sOff + 2]) * inv + 127) / 255))
                            tile[dOff + 3] = 255
                        }
                    }
                    stampHeaderBGRA(into: &tile, outW: pw, headerH: headerH, leftLabel: "\(ri + 1). \(routine.shortLabel)", rightLabel: "", progress: Float(ri + 1) / Float(routines.count))
                    gridTiles.append(tile)
                }
            }
        } catch {
            if let pipe = stdinPipe { try? pipe.fileHandleForWriting.close() }
            if let p = proc, p.isRunning { p.terminate(); p.waitUntilExit() }
            stage.applyPoseSnapshot(seated: true, privacy: false)
            throw error
        }

        if let pipe = stdinPipe, let p = proc {
            try? pipe.fileHandleForWriting.close()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                stage.applyPoseSnapshot(seated: true, privacy: false)
                throw NSError(domain: "KeyPetActing", code: 3, userInfo: [NSLocalizedDescriptionKey: "ffmpeg exited with \(p.terminationStatus)"])
            }
        }

        var actualGrid: String? = nil
        var reportW = outW
        var reportH = outH
        if needGrid {
            let cols = 5
            let rows = (gridTiles.count + cols - 1) / cols
            let gw = pw * cols
            let gh = singleOutH * rows
            var grid = [UInt8](repeating: 24, count: gw * gh * 4)
            for (k, tile) in gridTiles.enumerated() {
                let gx = (k % cols) * pw
                let gy = (k / cols) * singleOutH
                for y in 0..<singleOutH {
                    let sOff = y * pw * 4
                    let dOff = ((gy + y) * gw + gx) * 4
                    grid.replaceSubrange(dOff..<(dOff + pw * 4), with: tile[sOff..<(sOff + pw * 4)])
                }
            }
            var gridTargets: [URL] = []
            if wantPng { gridTargets.append(outURL) }
            if let gu = gridURL {
                if wantVideo && sameExistingInode(outURL.path, gu.path) {
                    stage.applyPoseSnapshot(seated: true, privacy: false)
                    throw NSError(
                        domain: "KeyPetActing",
                        code: 6,
                        userInfo: [NSLocalizedDescriptionKey: "Video output and --grid resolved to the same file: \(outURL.path)."]
                    )
                }
                gridTargets.append(gu)
            }
            var writtenPaths: [String] = []
            for target in gridTargets {
                if writtenPaths.contains(where: { sameExistingInode($0, target.path) }) { continue }
                try createDirectoryRollingBackOnError(target.deletingLastPathComponent())
                try writeBGRAPng(grid, width: gw, height: gh, to: target)
                writtenPaths.append(target.path)
            }
            actualGrid = gridURL?.path ?? (wantPng ? outURL.path : nil)
            if !wantVideo {
                reportW = gw
                reportH = gh
            }
        }

        stage.applyPoseSnapshot(seated: true, privacy: false)
        return DemoRecordReport(
            packId: stage.manifest.id,
            frames: wantVideo ? totalFrames : gridTiles.count,
            fps: fps,
            width: reportW,
            height: reportH,
            darkHaloPct: haloPct,
            usedFfmpeg: ffmpegPath != nil,
            outPath: outURL.path,
            stripPath: actualGrid
        )
    }
}

// ---------------- 3. 零依赖 Golden PNG 像素回归对比 (--golden-diff) ----------------
struct GoldenDiffResult {
    let width: Int
    let height: Int
    let meanAbsDiff: Double
    let maxChannelDiff: Int
    let changedPxPct: Double
    let passed: Bool
}

enum GoldenImageDiff {
    private static func loadRGBA(_ url: URL) throws -> (w: Int, h: Int, data: [UInt8]) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw NSError(domain: "GoldenDiff", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot read image: \(url.path)"])
        }
        let w = cg.width, h = cg.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "GoldenDiff", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot create CGContext"])
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, buf)
    }

    static func compare(
        actualURL: URL,
        baselineURL: URL,
        diffOutURL: URL? = nil,
        maxMeanAbsDiff: Double = 2.5,
        maxChangedPxPct: Double = 1.5,
        pixelThreshold: Int = 8
    ) throws -> GoldenDiffResult {
        let a = try loadRGBA(actualURL)
        let b = try loadRGBA(baselineURL)
        guard a.w == b.w && a.h == b.h else {
            throw NSError(domain: "GoldenDiff", code: 3, userInfo: [NSLocalizedDescriptionKey: "Dimension mismatch actual=\(a.w)x\(a.h) vs baseline=\(b.w)x\(b.h)"])
        }
        let pxCount = a.w * a.h
        var sumAbs: UInt64 = 0
        var maxDiff = 0
        var changed = 0
        var heat: [UInt8] = diffOutURL != nil ? [UInt8](repeating: 255, count: pxCount * 4) : []

        for p in 0..<pxCount {
            let i = p * 4
            let dr = abs(Int(a.data[i])     - Int(b.data[i]))
            let dg = abs(Int(a.data[i + 1]) - Int(b.data[i + 1]))
            let db = abs(Int(a.data[i + 2]) - Int(b.data[i + 2]))
            let da = abs(Int(a.data[i + 3]) - Int(b.data[i + 3]))
            sumAbs += UInt64(dr + dg + db + da)
            let md = max(max(dr, dg), max(db, da))
            if md > maxDiff { maxDiff = md }
            if md > pixelThreshold { changed += 1 }
            if diffOutURL != nil {
                let amp = UInt8(min(255, md * 6))
                heat[i] = amp
                heat[i + 1] = md > pixelThreshold ? UInt8(min(255, dg * 4)) : UInt8(a.data[i + 1] / 4)
                heat[i + 2] = md > pixelThreshold ? UInt8(min(255, db * 4)) : UInt8(a.data[i + 2] / 4)
                heat[i + 3] = 255
            }
        }
        let mean = Double(sumAbs) / Double(max(1, pxCount * 4))
        let pct = Double(changed) * 100.0 / Double(max(1, pxCount))

        if let outU = diffOutURL {
            let outW = a.w * 3, outH = a.h
            var tri = [UInt8](repeating: 255, count: outW * outH * 4)
            for y in 0..<outH {
                let sr = y * a.w * 4
                let dr0 = y * outW * 4
                tri.replaceSubrange(dr0..<(dr0 + a.w * 4), with: b.data[sr..<(sr + a.w * 4)])
                tri.replaceSubrange((dr0 + a.w * 4)..<(dr0 + a.w * 8), with: a.data[sr..<(sr + a.w * 4)])
                tri.replaceSubrange((dr0 + a.w * 8)..<(dr0 + a.w * 12), with: heat[sr..<(sr + a.w * 4)])
            }
            let cs = CGColorSpaceCreateDeviceRGB()
            if let prov = CGDataProvider(data: Data(tri) as CFData),
               let cg = CGImage(
                width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: outW * 4, space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent
               ),
               let dest = CGImageDestinationCreateWithURL(outU as CFURL, UTType.png.identifier as CFString, 1, nil) {
                try? FileManager.default.createDirectory(at: outU.deletingLastPathComponent(), withIntermediateDirectories: true)
                CGImageDestinationAddImage(dest, cg, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        let ok = mean <= maxMeanAbsDiff && pct <= maxChangedPxPct
        return GoldenDiffResult(width: a.w, height: a.h, meanAbsDiff: mean, maxChannelDiff: maxDiff, changedPxPct: pct, passed: ok)
    }
}
