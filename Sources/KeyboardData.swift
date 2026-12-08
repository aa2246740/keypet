import Foundation
import CoreGraphics
import CoreText
import Metal
import AppKit

enum KeyAccent {
    case normal
    case mod
    case orange
}

struct AnsiKeyDef {
    let id: String
    let label: String
    let bubble: String
    let row: Int
    let uStart: Float
    let uWidth: Float
    let accent: KeyAccent

    init(_ id: String, _ label: String, _ bubble: String, _ row: Int, _ uStart: Float, _ uWidth: Float, _ accent: KeyAccent = .normal) {
        self.id = id
        self.label = label
        self.bubble = bubble
        self.row = row
        self.uStart = uStart
        self.uWidth = uWidth
        self.accent = accent
    }
}

enum KeyboardLayoutMode: String {
    case ansi65
    case ansi108
}

enum KeyboardCaseTheme: String, CaseIterable {
    case obsidianOrange = "obsidian-orange"
    case matchaCream = "matcha-cream"
    case iceCyber = "ice-cyber"

    var rgb: SIMD3<Float> {
        switch self {
        case .obsidianOrange: return NaiwaPalette.hex(0x1b1d24)
        case .matchaCream:    return NaiwaPalette.hex(0x4d7c0f)
        case .iceCyber:       return NaiwaPalette.hex(0x1e3a5f)
        }
    }

    // V7 悬浮桌垫主体色（遵循三套枚举）
    var padRGB: SIMD3<Float> {
        switch self {
        case .obsidianOrange: return SIMD3<Float>(0.17, 0.17, 0.19)
        case .matchaCream:    return SIMD3<Float>(0.93, 0.89, 0.78)
        case .iceCyber:       return SIMD3<Float>(0.72, 0.80, 0.84)
        }
    }

    // V7 悬浮桌垫镜头侧细前缘点缀色
    var padEdgeRGB: SIMD3<Float> {
        switch self {
        case .obsidianOrange: return SIMD3<Float>(0.93, 0.45, 0.10)
        case .matchaCream:    return SIMD3<Float>(0.302, 0.486, 0.059)
        case .iceCyber:       return SIMD3<Float>(0.118, 0.227, 0.373)
        }
    }

    // V7 键盘定位板底色
    var plateRGB: SIMD3<Float> {
        switch self {
        case .obsidianOrange: return NaiwaPalette.hex(0x111318)
        case .matchaCream:    return NaiwaPalette.hex(0x2f4d0a)
        case .iceCyber:       return NaiwaPalette.hex(0x11243d)
        }
    }

    // V7 小鼠标机身与滚轮配色
    var mouseBodyRGB: SIMD3<Float> {
        switch self {
        case .obsidianOrange: return NaiwaPalette.hex(0xf5f4ed)
        case .matchaCream:    return NaiwaPalette.hex(0xfbf8ec)
        case .iceCyber:       return NaiwaPalette.hex(0xeef6fb)
        }
    }

    var mouseWheelRGB: SIMD3<Float> {
        switch self {
        case .obsidianOrange: return NaiwaPalette.hex(0xf59e0b)
        case .matchaCream:    return NaiwaPalette.hex(0x65a30d)
        case .iceCyber:       return NaiwaPalette.hex(0x38bdf8)
        }
    }

    func keycapSideRGB(accent: KeyAccent) -> SIMD3<Float> {
        switch self {
        case .obsidianOrange:
            switch accent {
            case .orange: return NaiwaPalette.hex(0xd97706)
            case .mod:    return NaiwaPalette.hex(0xc7c3b7)
            case .normal: return NaiwaPalette.hex(0xe5e2d7)
            }
        case .matchaCream:
            switch accent {
            case .orange: return NaiwaPalette.hex(0x4d7c0f)
            case .mod:    return NaiwaPalette.hex(0xcfd8b8)
            case .normal: return NaiwaPalette.hex(0xebe4cc)
            }
        case .iceCyber:
            switch accent {
            case .orange: return NaiwaPalette.hex(0x0284c7)
            case .mod:    return NaiwaPalette.hex(0xa8c5d9)
            case .normal: return NaiwaPalette.hex(0xd4e6f2)
            }
        }
    }
}

let MODIFIER_KEY_IDS: Set<String> = [
    "CTRL", "RCTRL", "WIN", "ALT", "RALT", "FN", "LSHIFT", "RSHIFT", "CAPS", "TAB", "DEL", "HOME", "PGUP", "PGDN",
]

let ANSI_65_KEYS: [AnsiKeyDef] = [
    AnsiKeyDef("ESC", "ESC", "Esc", 0, 0, 1, .orange),
    AnsiKeyDef("1", "1", "1", 0, 1, 1),
    AnsiKeyDef("2", "2", "2", 0, 2, 1),
    AnsiKeyDef("3", "3", "3", 0, 3, 1),
    AnsiKeyDef("4", "4", "4", 0, 4, 1),
    AnsiKeyDef("5", "5", "5", 0, 5, 1),
    AnsiKeyDef("6", "6", "6", 0, 6, 1),
    AnsiKeyDef("7", "7", "7", 0, 7, 1),
    AnsiKeyDef("8", "8", "8", 0, 8, 1),
    AnsiKeyDef("9", "9", "9", 0, 9, 1),
    AnsiKeyDef("0", "0", "0", 0, 10, 1),
    AnsiKeyDef("MINUS", "-", "-", 0, 11, 1),
    AnsiKeyDef("EQUAL", "=", "=", 0, 12, 1),
    AnsiKeyDef("BACKSPACE", "⌫", "⌫", 0, 13, 2, .mod),
    AnsiKeyDef("DEL", "Del", "Del", 0, 15, 1, .mod),

    AnsiKeyDef("TAB", "Tab", "Tab", 1, 0, 1.5, .mod),
    AnsiKeyDef("Q", "Q", "Q", 1, 1.5, 1),
    AnsiKeyDef("W", "W", "W", 1, 2.5, 1, .orange),
    AnsiKeyDef("E", "E", "E", 1, 3.5, 1),
    AnsiKeyDef("R", "R", "R", 1, 4.5, 1),
    AnsiKeyDef("T", "T", "T", 1, 5.5, 1),
    AnsiKeyDef("Y", "Y", "Y", 1, 6.5, 1),
    AnsiKeyDef("U", "U", "U", 1, 7.5, 1),
    AnsiKeyDef("I", "I", "I", 1, 8.5, 1),
    AnsiKeyDef("O", "O", "O", 1, 9.5, 1),
    AnsiKeyDef("P", "P", "P", 1, 10.5, 1),
    AnsiKeyDef("LBRACKET", "[", "[", 1, 11.5, 1),
    AnsiKeyDef("RBRACKET", "]", "]", 1, 12.5, 1),
    AnsiKeyDef("BACKSLASH", "\\", "\\", 1, 13.5, 1.5, .mod),
    AnsiKeyDef("HOME", "Home", "Home", 1, 15, 1, .mod),

    AnsiKeyDef("CAPS", "Caps", "Caps", 2, 0, 1.75, .mod),
    AnsiKeyDef("A", "A", "A", 2, 1.75, 1, .orange),
    AnsiKeyDef("S", "S", "S", 2, 2.75, 1, .orange),
    AnsiKeyDef("D", "D", "D", 2, 3.75, 1, .orange),
    AnsiKeyDef("F", "F", "F", 2, 4.75, 1),
    AnsiKeyDef("G", "G", "G", 2, 5.75, 1),
    AnsiKeyDef("H", "H", "H", 2, 6.75, 1),
    AnsiKeyDef("J", "J", "J", 2, 7.75, 1),
    AnsiKeyDef("K", "K", "K", 2, 8.75, 1),
    AnsiKeyDef("L", "L", "L", 2, 9.75, 1),
    AnsiKeyDef("SEMICOLON", ";", ";", 2, 10.75, 1),
    AnsiKeyDef("QUOTE", "'", "'", 2, 11.75, 1),
    AnsiKeyDef("ENTER", "Enter ↵", "↵", 2, 12.75, 2.25, .orange),
    AnsiKeyDef("PGUP", "PgUp", "PgUp", 2, 15, 1, .mod),

    AnsiKeyDef("LSHIFT", "Shift", "⇧", 3, 0, 2.25, .mod),
    AnsiKeyDef("Z", "Z", "Z", 3, 2.25, 1),
    AnsiKeyDef("X", "X", "X", 3, 3.25, 1),
    AnsiKeyDef("C", "C", "C", 3, 4.25, 1),
    AnsiKeyDef("V", "V", "V", 3, 5.25, 1),
    AnsiKeyDef("B", "B", "B", 3, 6.25, 1),
    AnsiKeyDef("N", "N", "N", 3, 7.25, 1),
    AnsiKeyDef("M", "M", "M", 3, 8.25, 1),
    AnsiKeyDef("COMMA", ",", ",", 3, 9.25, 1),
    AnsiKeyDef("DOT", ".", ".", 3, 10.25, 1),
    AnsiKeyDef("SLASH", "/", "/", 3, 11.25, 1),
    AnsiKeyDef("RSHIFT", "Shift", "⇧", 3, 12.25, 1.75, .mod),
    AnsiKeyDef("UP", "↑", "↑", 3, 14, 1, .mod),
    AnsiKeyDef("PGDN", "PgDn", "PgDn", 3, 15, 1, .mod),

    AnsiKeyDef("CTRL", "Ctrl", "Ctrl", 4, 0, 1.25, .mod),
    AnsiKeyDef("WIN", "Win", "Win", 4, 1.25, 1.25, .mod),
    AnsiKeyDef("ALT", "Alt", "Alt", 4, 2.5, 1.25, .mod),
    AnsiKeyDef("SPACE", "━━━━", "Space", 4, 3.75, 6.25),
    AnsiKeyDef("RALT", "Alt", "Alt", 4, 10, 1, .mod),
    AnsiKeyDef("FN", "Fn", "Fn", 4, 11, 1, .mod),
    AnsiKeyDef("RCTRL", "Ctrl", "Ctrl", 4, 12, 1, .mod),
    AnsiKeyDef("LEFT", "←", "←", 4, 13, 1, .mod),
    AnsiKeyDef("DOWN", "↓", "↓", 4, 14, 1, .mod),
    AnsiKeyDef("RIGHT", "→", "→", 4, 15, 1, .mod),
]

let ANSI_108_KEYS: [AnsiKeyDef] = [
    AnsiKeyDef("ESC", "ESC", "Esc", 0, 0, 1, .orange),
    AnsiKeyDef("F1", "F1", "F1", 0, 2, 1),
    AnsiKeyDef("F2", "F2", "F2", 0, 3, 1),
    AnsiKeyDef("F3", "F3", "F3", 0, 4, 1),
    AnsiKeyDef("F4", "F4", "F4", 0, 5, 1),
    AnsiKeyDef("F5", "F5", "F5", 0, 6.5, 1, .mod),
    AnsiKeyDef("F6", "F6", "F6", 0, 7.5, 1, .mod),
    AnsiKeyDef("F7", "F7", "F7", 0, 8.5, 1, .mod),
    AnsiKeyDef("F8", "F8", "F8", 0, 9.5, 1, .mod),
    AnsiKeyDef("F9", "F9", "F9", 0, 11, 1),
    AnsiKeyDef("F10", "F10", "F10", 0, 12, 1),
    AnsiKeyDef("F11", "F11", "F11", 0, 13, 1),
    AnsiKeyDef("F12", "F12", "F12", 0, 14, 1),
    AnsiKeyDef("PRTSC", "Prt", "PrtSc", 0, 15.25, 1, .mod),
    AnsiKeyDef("SCRLK", "Scr", "ScrLk", 0, 16.25, 1, .mod),
    AnsiKeyDef("PAUSE", "Pau", "Pause", 0, 17.25, 1, .mod),
    AnsiKeyDef("CALC", "Calc", "Calc", 0, 18.5, 1, .mod),
    AnsiKeyDef("MUTE", "Mute", "Mute", 0, 19.5, 1, .mod),
    AnsiKeyDef("VOLDN", "Vol-", "Vol-", 0, 20.5, 1, .mod),
    AnsiKeyDef("VOLUP", "Vol+", "Vol+", 0, 21.5, 1, .mod),

    AnsiKeyDef("BACKQUOTE", "`~", "`", 1, 0, 1, .mod),
    AnsiKeyDef("1", "1", "1", 1, 1, 1),
    AnsiKeyDef("2", "2", "2", 1, 2, 1),
    AnsiKeyDef("3", "3", "3", 1, 3, 1),
    AnsiKeyDef("4", "4", "4", 1, 4, 1),
    AnsiKeyDef("5", "5", "5", 1, 5, 1),
    AnsiKeyDef("6", "6", "6", 1, 6, 1),
    AnsiKeyDef("7", "7", "7", 1, 7, 1),
    AnsiKeyDef("8", "8", "8", 1, 8, 1),
    AnsiKeyDef("9", "9", "9", 1, 9, 1),
    AnsiKeyDef("0", "0", "0", 1, 10, 1),
    AnsiKeyDef("MINUS", "-", "-", 1, 11, 1),
    AnsiKeyDef("EQUAL", "=", "=", 1, 12, 1),
    AnsiKeyDef("BACKSPACE", "⌫", "⌫", 1, 13, 2, .mod),
    AnsiKeyDef("INS", "Ins", "Ins", 1, 15.25, 1, .mod),
    AnsiKeyDef("HOME", "Home", "Home", 1, 16.25, 1, .mod),
    AnsiKeyDef("PGUP", "PgUp", "PgUp", 1, 17.25, 1, .mod),
    AnsiKeyDef("NUMLOCK", "Num", "Num", 1, 18.5, 1, .mod),
    AnsiKeyDef("NUMDIV", "/", "Num/", 1, 19.5, 1, .mod),
    AnsiKeyDef("NUMMUL", "*", "Num*", 1, 20.5, 1, .mod),
    AnsiKeyDef("NUMSUB", "-", "Num-", 1, 21.5, 1, .mod),

    AnsiKeyDef("TAB", "Tab", "Tab", 2, 0, 1.5, .mod),
    AnsiKeyDef("Q", "Q", "Q", 2, 1.5, 1),
    AnsiKeyDef("W", "W", "W", 2, 2.5, 1, .orange),
    AnsiKeyDef("E", "E", "E", 2, 3.5, 1),
    AnsiKeyDef("R", "R", "R", 2, 4.5, 1),
    AnsiKeyDef("T", "T", "T", 2, 5.5, 1),
    AnsiKeyDef("Y", "Y", "Y", 2, 6.5, 1),
    AnsiKeyDef("U", "U", "U", 2, 7.5, 1),
    AnsiKeyDef("I", "I", "I", 2, 8.5, 1),
    AnsiKeyDef("O", "O", "O", 2, 9.5, 1),
    AnsiKeyDef("P", "P", "P", 2, 10.5, 1),
    AnsiKeyDef("LBRACKET", "[", "[", 2, 11.5, 1),
    AnsiKeyDef("RBRACKET", "]", "]", 2, 12.5, 1),
    AnsiKeyDef("BACKSLASH", "\\", "\\", 2, 13.5, 1.5, .mod),
    AnsiKeyDef("DEL", "Del", "Del", 2, 15.25, 1, .mod),
    AnsiKeyDef("END", "End", "End", 2, 16.25, 1, .mod),
    AnsiKeyDef("PGDN", "PgDn", "PgDn", 2, 17.25, 1, .mod),
    AnsiKeyDef("NUM7", "7", "Num 7", 2, 18.5, 1),
    AnsiKeyDef("NUM8", "8", "Num 8", 2, 19.5, 1),
    AnsiKeyDef("NUM9", "9", "Num 9", 2, 20.5, 1),
    AnsiKeyDef("NUMADD", "+", "Num+", 2, 21.5, 1, .mod),

    AnsiKeyDef("CAPS", "Caps", "Caps", 3, 0, 1.75, .mod),
    AnsiKeyDef("A", "A", "A", 3, 1.75, 1, .orange),
    AnsiKeyDef("S", "S", "S", 3, 2.75, 1, .orange),
    AnsiKeyDef("D", "D", "D", 3, 3.75, 1, .orange),
    AnsiKeyDef("F", "F", "F", 3, 4.75, 1),
    AnsiKeyDef("G", "G", "G", 3, 5.75, 1),
    AnsiKeyDef("H", "H", "H", 3, 6.75, 1),
    AnsiKeyDef("J", "J", "J", 3, 7.75, 1),
    AnsiKeyDef("K", "K", "K", 3, 8.75, 1),
    AnsiKeyDef("L", "L", "L", 3, 9.75, 1),
    AnsiKeyDef("SEMICOLON", ";", ";", 3, 10.75, 1),
    AnsiKeyDef("QUOTE", "'", "'", 3, 11.75, 1),
    AnsiKeyDef("ENTER", "Enter ↵", "↵", 3, 12.75, 2.25, .orange),
    AnsiKeyDef("NUM4", "4", "Num 4", 3, 18.5, 1),
    AnsiKeyDef("NUM5", "5", "Num 5", 3, 19.5, 1),
    AnsiKeyDef("NUM6", "6", "Num 6", 3, 20.5, 1),

    AnsiKeyDef("LSHIFT", "Shift", "⇧", 4, 0, 2.25, .mod),
    AnsiKeyDef("Z", "Z", "Z", 4, 2.25, 1),
    AnsiKeyDef("X", "X", "X", 4, 3.25, 1),
    AnsiKeyDef("C", "C", "C", 4, 4.25, 1),
    AnsiKeyDef("V", "V", "V", 4, 5.25, 1),
    AnsiKeyDef("B", "B", "B", 4, 6.25, 1),
    AnsiKeyDef("N", "N", "N", 4, 7.25, 1),
    AnsiKeyDef("M", "M", "M", 4, 8.25, 1),
    AnsiKeyDef("COMMA", ",", ",", 4, 9.25, 1),
    AnsiKeyDef("DOT", ".", ".", 4, 10.25, 1),
    AnsiKeyDef("SLASH", "/", "/", 4, 11.25, 1),
    AnsiKeyDef("RSHIFT", "Shift", "⇧", 4, 12.25, 2.75, .mod),
    AnsiKeyDef("UP", "↑", "↑", 4, 16.25, 1, .mod),
    AnsiKeyDef("NUM1", "1", "Num 1", 4, 18.5, 1),
    AnsiKeyDef("NUM2", "2", "Num 2", 4, 19.5, 1),
    AnsiKeyDef("NUM3", "3", "Num 3", 4, 20.5, 1),
    AnsiKeyDef("NUMENTER", "↵", "Num↵", 4, 21.5, 1, .orange),

    AnsiKeyDef("CTRL", "Ctrl", "Ctrl", 5, 0, 1.25, .mod),
    AnsiKeyDef("WIN", "Win", "Win", 5, 1.25, 1.25, .mod),
    AnsiKeyDef("ALT", "Alt", "Alt", 5, 2.5, 1.25, .mod),
    AnsiKeyDef("SPACE", "━━━━", "Space", 5, 3.75, 6.25),
    AnsiKeyDef("RALT", "Alt", "Alt", 5, 10, 1.25, .mod),
    AnsiKeyDef("FN", "Fn", "Fn", 5, 11.25, 1.25, .mod),
    AnsiKeyDef("MENU", "Menu", "Menu", 5, 12.5, 1.25, .mod),
    AnsiKeyDef("RCTRL", "Ctrl", "Ctrl", 5, 13.75, 1.25, .mod),
    AnsiKeyDef("LEFT", "←", "←", 5, 15.25, 1, .mod),
    AnsiKeyDef("DOWN", "↓", "↓", 5, 16.25, 1, .mod),
    AnsiKeyDef("RIGHT", "→", "→", 5, 17.25, 1, .mod),
    AnsiKeyDef("NUM0", "0", "Num 0", 5, 18.5, 2),
    AnsiKeyDef("NUMDOT", ".", "Num.", 5, 20.5, 1),
]

// macOS 硬件 CGKeyCode (Carbon kVK_*) -> 奶蛙键盘键位 ID（仅虚拟键码，零字符正文读取）
let MAC_KEYCODE_TO_NAIWA: [UInt16: String] = [
    0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G",
    0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V", 0x0B: "B", 0x0C: "Q",
    0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T", 0x12: "1",
    0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "EQUAL",
    0x19: "9", 0x1A: "7", 0x1B: "MINUS", 0x1C: "8", 0x1D: "0", 0x1E: "RBRACKET",
    0x1F: "O", 0x20: "U", 0x21: "LBRACKET", 0x22: "I", 0x23: "P", 0x24: "ENTER",
    0x25: "L", 0x26: "J", 0x27: "QUOTE", 0x28: "K", 0x29: "SEMICOLON", 0x2A: "BACKSLASH",
    0x2B: "COMMA", 0x2C: "SLASH", 0x2D: "N", 0x2E: "M", 0x2F: "DOT", 0x30: "TAB",
    0x31: "SPACE", 0x32: "BACKQUOTE", 0x33: "BACKSPACE", 0x35: "ESC",
    0x36: "WIN", 0x37: "WIN", 0x38: "LSHIFT", 0x39: "CAPS", 0x3A: "ALT",
    0x3B: "CTRL", 0x3C: "RSHIFT", 0x3D: "RALT", 0x3E: "RCTRL", 0x3F: "FN",
    0x41: "NUMDOT", 0x43: "NUMMUL", 0x45: "NUMADD", 0x47: "NUMLOCK",
    0x4B: "NUMDIV", 0x4C: "NUMENTER", 0x4E: "NUMSUB",
    0x52: "NUM0", 0x53: "NUM1", 0x54: "NUM2", 0x55: "NUM3", 0x56: "NUM4",
    0x57: "NUM5", 0x58: "NUM6", 0x59: "NUM7", 0x5B: "NUM8", 0x5C: "NUM9",
    0x60: "F5", 0x61: "F6", 0x62: "F7", 0x63: "F3", 0x64: "F8", 0x65: "F9",
    0x67: "F11", 0x6D: "F10", 0x6F: "F12", 0x72: "INS", 0x73: "HOME",
    0x74: "PGUP", 0x75: "DEL", 0x76: "F4", 0x77: "END", 0x78: "F2",
    0x79: "PGDN", 0x7A: "F1", 0x7B: "LEFT", 0x7C: "RIGHT", 0x7D: "DOWN", 0x7E: "UP",
]

// 用 CoreGraphics 将整副键盘字根一次性绘制为单张紧凑共享 Metal 纹理（65% 仅占 1 MB，108% 占 2 MB）
func buildKeycapAtlasTexture(device: MTLDevice, keyDefs: [AnsiKeyDef], theme: KeyboardCaseTheme = .obsidianOrange) -> (MTLTexture, [SIMD4<Float>]) {
    return autoreleasepool {
    let isCompact = keyDefs.count <= 72
    let atlasW = isCompact ? 512 : 1024
    let cellH = isCompact ? 44 : 56
    let extrude = 4
    let pad = extrude * 2
    var rects: [(x: Int, y: Int, w: Int, h: Int, extR: Int)] = []
    rects.reserveCapacity(keyDefs.count)

    var curX = extrude
    var curY = extrude
    for def in keyDefs {
        let cw = max(cellH, Int(round(Double(cellH) * Double(def.uWidth))))
        let cwAligned = (cw + 3) & ~3
        if curX + cwAligned + extrude > atlasW {
            curX = extrude
            curY += cellH + pad
        }
        rects.append((curX, curY, cw, cellH, extrude + (cwAligned - cw)))
        curX += cwAligned + pad
    }
    let rawH = curY + cellH + extrude
    var atlasH = 256
    while atlasH < rawH && atlasH < 2048 { atlasH *= 2 }

    let bytesPerRow = atlasW * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * atlasH)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    let fontScale = CGFloat(cellH) / 64.0

    pixels.withUnsafeMutableBytes { ptr in
        guard let ctx = CGContext(
            data: ptr.baseAddress,
            width: atlasW,
            height: atlasH,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return }

        // 翻转至自顶向下坐标系，与 UV 映射一致
        ctx.translateBy(x: 0, y: CGFloat(atlasH))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(false)

        for (i, def) in keyDefs.enumerated() {
            let r = rects[i]
            let rx = CGFloat(r.x), ry = CGFloat(r.y), rw = CGFloat(r.w), rh = CGFloat(r.h)

            let bg: (CGFloat, CGFloat, CGFloat)
            let fg: NSColor
            switch theme {
            case .obsidianOrange:
                switch def.accent {
                case .orange:
                    bg = (245/255, 158/255, 11/255)
                    fg = NSColor(srgbRed: 36/255, green: 20/255, blue: 2/255, alpha: 1)
                case .mod:
                    bg = (222/255, 219/255, 209/255)
                    fg = NSColor(srgbRed: 27/255, green: 30/255, blue: 38/255, alpha: 1)
                case .normal:
                    bg = (247/255, 245/255, 236/255)
                    fg = NSColor(srgbRed: 27/255, green: 30/255, blue: 38/255, alpha: 1)
                }
            case .matchaCream:
                switch def.accent {
                case .orange:
                    bg = (101/255, 163/255, 13/255)
                    fg = NSColor(srgbRed: 254/255, green: 252/255, blue: 232/255, alpha: 1)
                case .mod:
                    bg = (225/255, 233/255, 206/255)
                    fg = NSColor(srgbRed: 45/255, green: 71/255, blue: 16/255, alpha: 1)
                case .normal:
                    bg = (250/255, 246/255, 230/255)
                    fg = NSColor(srgbRed: 45/255, green: 71/255, blue: 16/255, alpha: 1)
                }
            case .iceCyber:
                switch def.accent {
                case .orange:
                    bg = (56/255, 189/255, 248/255)
                    fg = NSColor(srgbRed: 15/255, green: 23/255, blue: 42/255, alpha: 1)
                case .mod:
                    bg = (198/255, 220/255, 235/255)
                    fg = NSColor(srgbRed: 15/255, green: 35/255, blue: 58/255, alpha: 1)
                case .normal:
                    bg = (232/255, 244/255, 252/255)
                    fg = NSColor(srgbRed: 15/255, green: 35/255, blue: 58/255, alpha: 1)
                }
            }

            // 向 4px 对齐沟槽外扩键帽底色，避免 mip 0..2 降采样与各向异性过滤混入透明黑边
            let extL = CGFloat(extrude)
            let extR = CGFloat(r.extR)
            ctx.setFillColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 1)
            ctx.fill(CGRect(x: rx - extL, y: ry - extL, width: rw + extL + extR, height: rh + extL * 2))

            ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.46)
            ctx.setLineWidth(2.0 * fontScale)
            ctx.stroke(CGRect(x: rx + 2, y: ry + 2, width: rw - 4, height: rh - 4))

            if def.label == "━━━━" {
                ctx.setFillColor(red: 28/255, green: 18/255, blue: 4/255, alpha: 0.30)
                let bar = CGPath(roundedRect: CGRect(x: rx + rw * 0.30, y: ry + rh * 0.44, width: rw * 0.40, height: max(4, 7 * fontScale)), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
                ctx.addPath(bar)
                ctx.fillPath()
            } else {
                let isLong = def.label.count >= 4
                let fSize: CGFloat = (isLong ? 16 : (def.label.count >= 2 ? 19 : 28)) * fontScale
                let font = NSFont.systemFont(ofSize: fSize, weight: .heavy)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: fg,
                ]
                let str = NSAttributedString(string: def.label, attributes: attrs)
                let line = CTLineCreateWithAttributedString(str)
                let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
                ctx.saveGState()
                ctx.translateBy(x: rx + rw * 0.5, y: ry + rh * 0.52)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = CGPoint(x: -bounds.width * 0.5 - bounds.origin.x, y: -bounds.height * 0.5 - bounds.origin.y)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }
        }
    }

    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm,
        width: atlasW,
        height: atlasH,
        mipmapped: true
    )
    desc.usage = [.shaderRead]
    desc.storageMode = .shared
    let tex = device.makeTexture(descriptor: desc)!
    tex.replace(region: MTLRegionMake2D(0, 0, atlasW, atlasH), mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytesPerRow)
    // 启动期由 GPU 一次性生成 mipmap 链，消除键帽缩小时的字根采样闪烁
    if let queue = device.makeCommandQueue(),
       let cmd = queue.makeCommandBuffer(),
       let blit = cmd.makeBlitCommandEncoder() {
        blit.generateMipmaps(for: tex)
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
    }

    var uvRects: [SIMD4<Float>] = []
    uvRects.reserveCapacity(keyDefs.count)
    for r in rects {
        uvRects.append(SIMD4<Float>(
            (Float(r.x) + 0.5) / Float(atlasW),
            (Float(r.y) + 0.5) / Float(atlasH),
            (Float(r.w) - 1.0) / Float(atlasW),
            (Float(r.h) - 1.0) / Float(atlasH)
        ))
    }
    return (tex, uvRects)
    }
}
