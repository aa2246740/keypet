import Foundation
import simd

// 通用 2.5D VTuber / Live2D 演艺动作库（运行时参数化驱动，零模型重烘，全 2.5D AI 娘自动复用）
// 几何不变量：
// 1. 躯干与头部严格限制在 XY 平面内做 rotZ 摇摆与 Y 微弹，杜绝纸片离面斜切穿模。
// 2. 所有抬手动作采用零轴向翻转（Rx -98°..-112°，腕部相对扭角上限 <= 72°），杜绝袖口糖果纸塌缩。
// 3. 抬手目标锚定在角色自身 sockets["face_eyes"] 坐标系（含眼轴 rotZ 补偿与安全 +Z 净空），自动适配 2 头身全身与 2.8 头身半身角色。

enum VTuberRoutineId: String, CaseIterable, Identifiable {
    case waveHello     = "wave_hello"
    case chinThink     = "chin_think"
    case doublePeace   = "double_peace"
    case shyPeek       = "shy_peek"
    case sleepyDoze    = "sleepy_doze"
    case hypeFistPump  = "hype_fist_pump"
    case bongoGroove   = "bongo_groove"
    case shockRecoil   = "shock_recoil"
    case boredDrum     = "bored_drum"
    case stretchBliss  = "stretch_bliss"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .waveHello:    return "挥手打招呼"
        case .chinThink:    return "托腮思考"
        case .doublePeace:  return "双剪刀手耶"
        case .shyPeek:      return "害羞遮颊"
        case .sleepyDoze:   return "小鸡啄米打盹"
        case .hypeFistPump: return "双拳打气"
        case .bongoGroove:  return "节拍敲桌"
        case .shockRecoil:  return "惊吓抱头"
        case .boredDrum:    return "撑脸敲桌等"
        case .stretchBliss: return "伸大懒腰"
        }
    }

    var shortLabel: String {
        switch self {
        case .waveHello:    return "WAVE HELLO"
        case .chinThink:    return "CHIN THINK"
        case .doublePeace:  return "DOUBLE PEACE"
        case .shyPeek:      return "SHY PEEK"
        case .sleepyDoze:   return "SLEEPY DOZE"
        case .hypeFistPump: return "FIST PUMP"
        case .bongoGroove:  return "BONGO GROOVE"
        case .shockRecoil:  return "SHOCK RECOIL"
        case .boredDrum:    return "BORED DRUM"
        case .stretchBliss: return "STRETCH BLISS"
        }
    }

    var duration: Float {
        switch self {
        case .waveHello:    return 2.2
        case .chinThink:    return 2.5
        case .doublePeace:  return 2.1
        case .shyPeek:      return 2.4
        case .sleepyDoze:   return 3.1
        case .hypeFistPump: return 2.2
        case .bongoGroove:  return 2.4
        case .shockRecoil:  return 1.8
        case .boredDrum:    return 2.6
        case .stretchBliss: return 2.6
        }
    }

    // 代表性高潮时刻（供静态审阅拼图与单帧截图展示最具辨识度的姿势）
    var showcaseTime: Float {
        switch self {
        case .waveHello:    return 0.72
        case .chinThink:    return 1.15
        case .doublePeace:  return 0.85
        case .shyPeek:      return 1.10
        case .sleepyDoze:   return 1.45
        case .hypeFistPump: return 0.78
        case .bongoGroove:  return 0.80
        case .shockRecoil:  return 0.42
        case .boredDrum:    return 1.15
        case .stretchBliss: return 1.25
        }
    }
}

enum VTuberHandPose {
    case rest
    case press
    case mouse
    case open
}

enum VTuberExpressionSlot {
    case blink        // EyeBlink（闭眼笑）
    case blush        // MouthLaughWide（害羞脸红微笑）
    case shock        // MouthShockO（惊讶 O 嘴）
    case fierce       // EyeFierce（认真/燃怒）
    case sideGlance   // EyeSideGlance（斜眼鼓腮）
    case starryLaugh  // EyeCrescentLaugh（星星眼开心大笑）
}

enum VTuberArmTargetSpace {
    case desk(offset: SIMD3<Float>)     // 相对键面归位点的局部偏移
    case face(offset: SIMD3<Float>)     // 相对 sockets["face_eyes"] 眼心的偏移（受 eyeScale 与 eyeRotZ 缩放对齐）
}

struct VTuberArmPose {
    var target: VTuberArmTargetSpace
    var handPose: VTuberHandPose
    var raisedWrist: Bool               // true: 零翻转上抬腕角；false: 桌面键面水平腕角
    var wristPitchDeg: Float            // raisedWrist=true 时为 Rx 上抬角（如 -106°）；false 时为俯仰微角（如 0..16°）
    var wristCantRad: Float             // raisedWrist=true 时为 Z 平面摆角；false 时为 Y 偏航角
    var poleHint: SIMD3<Float>?         // 可选自定义肘极向量（nil 时沿用角色默认桌面肘极）
}

struct VTuberPoseFrame {
    var weight: Float                   // 整体包络权重 0..1（进出平稳平滑过渡）
    var hipsOffsetY: Float
    var spineRotZ: Float
    var chestRotZ: Float
    var headRotZ: Float
    var earLRotZ: Float
    var earRRotZ: Float
    var leftArm: VTuberArmPose          // 角色左手（画面右侧 +X）
    var rightArm: VTuberArmPose         // 角色右手（画面左侧 -X）
    var expressions: [VTuberExpressionSlot: Float]
}

enum VTuberActingLibrary {
    static let idleEggPool: [VTuberRoutineId] = [
        .waveHello, .chinThink, .doublePeace, .shyPeek,
        .hypeFistPump, .bongoGroove, .boredDrum, .stretchBliss
    ]

    static let pokePool: [VTuberRoutineId] = [
        .shyPeek, .doublePeace, .waveHello, .shockRecoil
    ]

    private static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - a) / max(1e-5, b - a)))
        return t * t * (3 - 2 * t)
    }

    private static func envelope(t: Float, dur: Float, fadeIn: Float = 0.24, fadeOut: Float = 0.28) -> Float {
        smooth(0, fadeIn, t) * smooth(0, fadeOut, dur - t)
    }

    static func evaluate(routine: VTuberRoutineId, time rawT: Float) -> VTuberPoseFrame {
        let dur = routine.duration
        let t = max(0, min(dur, rawT))
        let env = envelope(t: t, dur: dur)

        let deskRestL = VTuberArmPose(target: .desk(offset: .zero), handPose: .rest, raisedWrist: false, wristPitchDeg: 0, wristCantRad: 0.06, poleHint: nil)
        let deskRestR = VTuberArmPose(target: .desk(offset: .zero), handPose: .rest, raisedWrist: false, wristPitchDeg: 0, wristCantRad: -0.06, poleHint: nil)

        switch routine {
        case .waveHello:
            // 单手（画面右侧左手）高举颊侧轻快挥手，另一手自然扶键面
            let wave = sin(t * 11.5)
            let liftL = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(0.168 + 0.034 * wave, -0.008 + 0.012 * abs(wave), 0.078)),
                handPose: .open,
                raisedWrist: true,
                wristPitchDeg: -104,
                wristCantRad: -0.22 + 0.34 * wave,
                poleHint: SIMD3<Float>(0.92, -0.78, 0.30)
            )
            let expr: [VTuberExpressionSlot: Float] = (t < 0.55)
                ? [.blink: 1.0]
                : [.starryLaugh: 1.0]
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: 0.011 * abs(sin(t * 5.75)),
                spineRotZ: -0.030 + 0.018 * wave,
                chestRotZ: -0.024 + 0.014 * wave,
                headRotZ: -0.080 + 0.025 * wave,
                earLRotZ: 0.14 * wave,
                earRRotZ: -0.10 * wave,
                leftArm: liftL,
                rightArm: deskRestR,
                expressions: expr
            )

        case .chinThink:
            // 画面右侧左手托住下巴思考，画面左侧右手在键面上间歇轻点两下
            let tapWave = max(0, sin(t * 6.2))
            let tapClick = (t > 0.65 && t < 1.85 && tapWave > 0.55)
            let thinkL = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(0.058, -0.124, 0.074)),
                handPose: .mouse,
                raisedWrist: true,
                wristPitchDeg: -102,
                wristCantRad: 0.24,
                poleHint: SIMD3<Float>(0.84, -0.84, 0.34)
            )
            let tapR = VTuberArmPose(
                target: .desk(offset: SIMD3<Float>(0, tapClick ? 0.024 * tapWave : 0.0, 0)),
                handPose: tapClick ? .press : .rest,
                raisedWrist: false,
                wristPitchDeg: tapClick ? 12 : 0,
                wristCantRad: -0.06,
                poleHint: nil
            )
            let midBlink: Float = (t > 1.35 && t < 1.54) ? 1.0 : 0.0
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: 0.004 * sin(t * 2.6),
                spineRotZ: 0.036,
                chestRotZ: 0.024,
                headRotZ: 0.098 + 0.016 * sin(t * 2.4),
                earLRotZ: -0.09,
                earRRotZ: 0.06,
                leftArm: thinkL,
                rightArm: tapR,
                expressions: midBlink > 0.5 ? [.blink: 1.0] : [.sideGlance: 0.92]
            )

        case .doublePeace:
            // 双手采用 Press 手卡（食指中指直伸、其余指微收）于双颊外侧抬起比双 V 剪刀手 + 欢快小跳
            let hop = abs(sin(t * 6.8))
            let wig = sin(t * 10.2)
            let peaceL = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(0.156, -0.026 + 0.016 * hop, 0.078)),
                handPose: .press,
                raisedWrist: true,
                wristPitchDeg: -106,
                wristCantRad: -0.14 + 0.14 * wig,
                poleHint: SIMD3<Float>(0.90, -0.78, 0.32)
            )
            let peaceR = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(-0.156, -0.026 + 0.016 * hop, 0.078)),
                handPose: .press,
                raisedWrist: true,
                wristPitchDeg: -106,
                wristCantRad: 0.14 - 0.14 * wig,
                poleHint: SIMD3<Float>(-0.90, -0.78, 0.32)
            )
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: 0.022 * hop,
                spineRotZ: 0.038 * sin(t * 6.8),
                chestRotZ: 0.026 * sin(t * 6.8),
                headRotZ: -0.068 * sin(t * 6.8),
                earLRotZ: 0.16 * hop,
                earRRotZ: -0.16 * hop,
                leftArm: peaceL,
                rightArm: peaceR,
                expressions: [.starryLaugh: 1.0]
            )

        case .shyPeek:
            // 双手抬至双颊下半部（露出害羞脸红双眼偷看），伴随小幅扭肩害羞微晃
            let sway = sin(t * 6.6)
            let shyL = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(0.088 + 0.008 * sway, -0.088, 0.078)),
                handPose: .rest,
                raisedWrist: true,
                wristPitchDeg: -104,
                wristCantRad: 0.16,
                poleHint: SIMD3<Float>(0.84, -0.84, 0.34)
            )
            let shyR = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(-0.088 + 0.008 * sway, -0.088, 0.078)),
                handPose: .rest,
                raisedWrist: true,
                wristPitchDeg: -104,
                wristCantRad: -0.16,
                poleHint: SIMD3<Float>(-0.84, -0.84, 0.34)
            )
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: -0.006 + 0.006 * abs(sway),
                spineRotZ: 0.048 * sway,
                chestRotZ: 0.032 * sway,
                headRotZ: -0.075 * sway,
                earLRotZ: -0.14 + 0.05 * sway,
                earRRotZ: 0.14 + 0.05 * sway,
                leftArm: shyL,
                rightArm: shyR,
                expressions: [.blush: 1.0]
            )

        case .sleepyDoze:
            // 前 2.15s 慢速小鸡啄米两次打盹（闭眼下沉歪头），2.15s 后猛然惊醒 O 嘴抬手竖耳
            if t < 2.15 {
                let n1 = smooth(0.15, 0.85, t) * (1.0 - 0.55 * smooth(0.88, 1.15, t))
                let n2 = smooth(1.15, 1.95, t)
                let droop = min(1.0, n1 * 0.72 + n2 * 0.65)
                let slowBreathe = sin(t * 2.8) * 0.004
                return VTuberPoseFrame(
                    weight: env,
                    hipsOffsetY: -0.018 * droop + slowBreathe,
                    spineRotZ: 0.045 * droop,
                    chestRotZ: 0.035 * droop,
                    headRotZ: 0.145 * droop,
                    earLRotZ: -0.20 * droop,
                    earRRotZ: 0.18 * droop,
                    leftArm: deskRestL,
                    rightArm: deskRestR,
                    expressions: [.blink: 1.0]
                )
            } else {
                let wt = t - 2.15
                let jolt = smooth(0.0, 0.14, wt) * smooth(0.0, 0.45, dur - t)
                let shiver = sin(wt * 30.0) * exp(-wt * 3.5)
                let wakeL = VTuberArmPose(
                    target: .face(offset: SIMD3<Float>(0.172, -0.115 + 0.014 * jolt, 0.082)),
                    handPose: .open,
                    raisedWrist: true,
                    wristPitchDeg: -102,
                    wristCantRad: -0.18,
                    poleHint: SIMD3<Float>(0.90, -0.80, 0.34)
                )
                let wakeR = VTuberArmPose(
                    target: .face(offset: SIMD3<Float>(-0.172, -0.115 + 0.014 * jolt, 0.082)),
                    handPose: .open,
                    raisedWrist: true,
                    wristPitchDeg: -102,
                    wristCantRad: 0.18,
                    poleHint: SIMD3<Float>(-0.90, -0.80, 0.34)
                )
                return VTuberPoseFrame(
                    weight: env,
                    hipsOffsetY: 0.024 * jolt,
                    spineRotZ: 0.025 * shiver,
                    chestRotZ: 0.020 * shiver,
                    headRotZ: -0.055 * jolt + 0.035 * shiver,
                    earLRotZ: 0.24 * jolt,
                    earRRotZ: -0.24 * jolt,
                    leftArm: wakeL,
                    rightArm: wakeR,
                    expressions: [.shock: 1.0]
                )
            }

        case .hypeFistPump:
            // 双手切半握拳 Mouse 姿态，交替上下挥拳加油打气（前半燃怒认真、后半星星眼欢呼）
            let beat = sin(t * 12.2)
            let bounce = abs(sin(t * 6.1))
            let fistL = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(0.152, -0.072 + 0.036 * beat, 0.082)),
                handPose: .mouse,
                raisedWrist: true,
                wristPitchDeg: -104,
                wristCantRad: -0.08 + 0.10 * beat,
                poleHint: SIMD3<Float>(0.90, -0.82, 0.34)
            )
            let fistR = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(-0.152, -0.072 - 0.036 * beat, 0.082)),
                handPose: .mouse,
                raisedWrist: true,
                wristPitchDeg: -104,
                wristCantRad: 0.08 + 0.10 * beat,
                poleHint: SIMD3<Float>(-0.90, -0.82, 0.34)
            )
            let expr: [VTuberExpressionSlot: Float] = (t < dur * 0.45)
                ? [.fierce: 1.0]
                : [.starryLaugh: 1.0]
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: 0.018 * bounce,
                spineRotZ: 0.044 * beat,
                chestRotZ: 0.032 * beat,
                headRotZ: -0.052 * beat,
                earLRotZ: 0.18 * bounce,
                earRRotZ: -0.18 * bounce,
                leftArm: fistL,
                rightArm: fistR,
                expressions: expr
            )

        case .bongoGroove:
            // 经典 Bongo Cat 风格：双手交替高抬拍击键面，躯干与头部反向节拍摇摆
            let ph = sin(t * 14.0)
            let liftL = max(0, ph) * 0.056
            let liftR = max(0, -ph) * 0.056
            let sway = sin(t * 7.0)
            let armL = VTuberArmPose(
                target: .desk(offset: SIMD3<Float>(0, liftL, 0)),
                handPose: liftL > 0.020 ? .open : .press,
                raisedWrist: false,
                wristPitchDeg: liftL > 0.020 ? -8 : 14,
                wristCantRad: 0.08,
                poleHint: nil
            )
            let armR = VTuberArmPose(
                target: .desk(offset: SIMD3<Float>(0, liftR, 0)),
                handPose: liftR > 0.020 ? .open : .press,
                raisedWrist: false,
                wristPitchDeg: liftR > 0.020 ? -8 : 14,
                wristCantRad: -0.08,
                poleHint: nil
            )
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: 0.014 * abs(sway),
                spineRotZ: 0.068 * sway,
                chestRotZ: 0.045 * sway,
                headRotZ: -0.095 * sway,
                earLRotZ: 0.16 * sway,
                earRRotZ: 0.16 * sway,
                leftArm: armL,
                rightArm: armR,
                expressions: [.blink: 1.0]
            )

        case .shockRecoil:
            // 吓一跳瞬间弹起 + 双手举至耳畔微颤 + 惊讶 O 嘴，尾段切鼓腮委屈
            let envFast = envelope(t: t, dur: dur, fadeIn: 0.12, fadeOut: 0.30)
            let decay = exp(-t * 1.45)
            let jit = sin(t * 34.0) * decay
            let shockL = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(0.166 + 0.008 * jit, 0.006 + 0.008 * abs(jit), 0.080)),
                handPose: .open,
                raisedWrist: true,
                wristPitchDeg: -106,
                wristCantRad: -0.18 + 0.10 * jit,
                poleHint: SIMD3<Float>(0.92, -0.78, 0.30)
            )
            let shockR = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(-0.166 + 0.008 * jit, 0.006 + 0.008 * abs(jit), 0.080)),
                handPose: .open,
                raisedWrist: true,
                wristPitchDeg: -106,
                wristCantRad: 0.18 + 0.10 * jit,
                poleHint: SIMD3<Float>(-0.92, -0.78, 0.30)
            )
            let expr: [VTuberExpressionSlot: Float] = (t < 1.20)
                ? [.shock: 1.0]
                : [.sideGlance: 0.90]
            return VTuberPoseFrame(
                weight: envFast,
                hipsOffsetY: 0.028 * decay,
                spineRotZ: 0.025 * jit,
                chestRotZ: 0.022 * jit,
                headRotZ: 0.052 * jit,
                earLRotZ: 0.26 * decay,
                earRRotZ: -0.26 * decay,
                leftArm: shockL,
                rightArm: shockR,
                expressions: expr
            )

        case .boredDrum:
            // 画面左侧右手撑颊微歪头，画面右侧左手在键面有节奏敲桌等人 + 鼓腮斜眼
            let drum = max(0, sin(t * 9.5))
            let drumHit = drum > 0.45
            let propR = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(-0.098, -0.120, 0.076)),
                handPose: .rest,
                raisedWrist: true,
                wristPitchDeg: -104,
                wristCantRad: -0.22,
                poleHint: SIMD3<Float>(-0.84, -0.84, 0.34)
            )
            let drumL = VTuberArmPose(
                target: .desk(offset: SIMD3<Float>(0, drumHit ? 0.028 * drum : 0.0, 0)),
                handPose: drumHit ? .press : .rest,
                raisedWrist: false,
                wristPitchDeg: drumHit ? 14 : 0,
                wristCantRad: 0.08,
                poleHint: nil
            )
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: -0.005,
                spineRotZ: -0.045,
                chestRotZ: -0.030,
                headRotZ: -0.105 + 0.015 * sin(t * 3.0),
                earLRotZ: 0.08,
                earRRotZ: -0.14,
                leftArm: drumL,
                rightArm: propR,
                expressions: [.sideGlance: 1.0]
            )

        case .stretchBliss:
            // 双臂舒展高举外展伸大懒腰（距离严格控制在安全臂长内，stretch=1.0x），伴随惬意闭眼笑
            let apex = smooth(0.35, 0.95, t) * smooth(0.35, 0.95, dur - t)
            let wig = sin(t * 7.5) * apex
            let strL = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(0.205, 0.036 + 0.012 * wig, 0.068)),
                handPose: .open,
                raisedWrist: true,
                wristPitchDeg: -102,
                wristCantRad: -0.28 + 0.08 * wig,
                poleHint: SIMD3<Float>(0.96, -0.68, 0.24)
            )
            let strR = VTuberArmPose(
                target: .face(offset: SIMD3<Float>(-0.205, 0.036 - 0.012 * wig, 0.068)),
                handPose: .open,
                raisedWrist: true,
                wristPitchDeg: -102,
                wristCantRad: 0.28 + 0.08 * wig,
                poleHint: SIMD3<Float>(-0.96, -0.68, 0.24)
            )
            return VTuberPoseFrame(
                weight: env,
                hipsOffsetY: 0.022 * apex,
                spineRotZ: 0.030 * wig,
                chestRotZ: 0.024 * wig,
                headRotZ: -0.042 * wig,
                earLRotZ: 0.18 * apex,
                earRRotZ: -0.18 * apex,
                leftArm: strL,
                rightArm: strR,
                expressions: [.blink: 1.0]
            )
        }
    }
}
