# KeyPet

Native macOS Apple Silicon (Swift + Metal + SwiftUI) lightweight 3D / 2.5D keyboard & mouse desktop pet and AI coding agent companion. Zero Electron, zero WebView, ~25 MB RAM, ProMotion 120 Hz while typing, and automatic 0 FPS idle sleep.

纯原生 macOS（Swift + Metal + SwiftUI）超轻量 3D / 2.5D 键鼠同步桌宠与 AI Agent 编程伴侣。零 Electron / 零 WebView，内存约 25 MB，打字与移鼠自适应 ProMotion 120 Hz，静置自动休眠至 0 FPS（0.0% 闲置 CPU）。

## Features / 核心特性

- ProMotion 120 Hz + 0 FPS sleep: runs at native display refresh rate while animating, typing, or tracking cursor movement, and pauses `CADisplayLink` to `0 FPS` `0.35s` after settling.
- Ultra-low footprint: single-process native binary with 3-slot explicit `FrameSlotPool`, Apple Silicon `.memoryless` tile depth buffer, and `.mappedIfSafe` zero-copy `.nwskel v2` binary asset loading (`~25 MB phys_footprint`).
- 2.5D relief + 3D continuous smooth-skinned arms: supports both full 3D rigged mascots and 2.5D relief anime characters with 2-Bone arm IK (`elbowPoleY` natural downward elbows), clamped wrist-to-desk alignment (`alignHandToDesk`), 68-key typing sync, and palm-aligned 3D mouse tracking.
- Corner-framed combo aura (LV.1–LV.3): GPU-instanced keycap popups, speed lines, purple aura flames, and outer-corner comic badges that keep the character's face 100% unobstructed.
- Privacy first: processes only virtual keycodes and counts; never reads, stores, or uploads typed text, clipboard contents, or raw screen coordinates. Independent-thread 9-language password field guard automatically turns the character 180° away and closes its eyes.
- Local `agent.sock` AI copilot hook: `0700` Unix `SOCK_DGRAM` socket at `~/Library/Application Support/keypet/agent.sock` accepting strict 32-byte ASCII status enums (`working`, `thinking`, `waiting`, `done`, `error`, `idle`, or `slot:state` such as `claude:working` / `codex:thinking`).
- Hot-swappable `.keypet` packs & `.nwprop` accessories: drop custom `.keypet` packs into `~/Library/Application Support/keypet/characters/` and switch live without restarting; includes 4 starter rigid props (`retro-headphones`, `round-glasses`, `coral-bowtie`, `coffee-mug`).
- Offline rig validator & diagnostics: GPU-matching 510-pose `--validate-rig` sweep (`68` keys, extreme chords incl. `A+Win+Ctrl`, mouse reach, `±3/4` oblique limb width, LV.3 aura, halo scan), `--contact-sheet`, `--record-demo`, and `--bench`.

## Bundled Characters / 内置角色（`CC BY-NC-SA 4.0` 非商用）

| Pack ID | Name | Style | Joints / Tris | License |
|---|---|---|---|---|
| `glm-fennec` | GLM 阔耳狐娘 | 2.5D relief + 3D arms (`waist_up`, 6 morphs) | 15 / 16,396 | `CC BY-NC-SA 4.0` |
| `claude-chibi` | Claude 娘 · Q版 | 2.5D relief + 3D arms (`waist_up`, 6 morphs) | 15 / 16,434 | `CC BY-NC-SA 4.0` |
| `deepseek-whalechan` | DeepSeek 鲸鱼娘 | 2.5D relief + 3D arms (`full_body`, 6 morphs) | 15 / 13,908 | `CC BY-NC-SA 4.0` |
| `naiwa-v7-classic` | 奶蛙 V7 | Full 3D skinned frog | 23 / 48,698 | `CC BY-NC-SA 4.0` |

See [LICENSE-ASSETS.md](LICENSE-ASSETS.md) for full original artist credits (ZipZipPipe, lmy414, DeepSeek Whale-chan Community), non-affiliation disclaimer, and takedown notice.

## Requirements / 环境要求

- macOS 14.0+ (Apple Silicon recommended)
- Xcode Command Line Tools (`swiftc`)
- Node.js 18+ (only required for offline asset baking via `scripts/bake-character.mjs`)
- Python 3.9+ (only required for running `tests/run_judge.py`)

## Build & Run / 构建与运行

```bash
# Build KeyPet.app (ad-hoc signed by default)
bash build.sh

# Optional: sign with your Apple Development certificate to keep macOS TCC grants across rebuilds
KEYPET_SIGN_IDENTITY="Apple Development: Your Name" bash build.sh

# Launch
open build/KeyPet.app
```

On first launch, grant macOS **Input Monitoring** (for global key/mouse sync) and **Accessibility** (for automatic password-field 180° privacy turn) in System Settings.

## Verify & Tools / 校验与命令行工具

```bash
# Run all 15 offline deterministic judges (includes 510-pose collision sweep across all 4 packs)
python3 tests/run_judge.py

# Validate a single .keypet pack
./build/KeyPet.app/Contents/MacOS/KeyPet --validate-rig assets/characters/glm-fennec.keypet

# Export an 8-view contact sheet PNG
./build/KeyPet.app/Contents/MacOS/KeyPet --contact-sheet assets/characters/glm-fennec.keypet /tmp/sheet.png

# Record a 6-second light/dark dual-background MP4 demo (requires ffmpeg for MP4)
./build/KeyPet.app/Contents/MacOS/KeyPet --record-demo assets/characters/glm-fennec.keypet /tmp/demo.mp4 --fps 30 --frames 180

# Run 1800-frame 120 Hz Metal benchmark
./build/KeyPet.app/Contents/MacOS/KeyPet --bench
```

## Connect AI Coding Agents (`agent.sock`)

Send a short ASCII UDP-style datagram to `~/Library/Application Support/keypet/agent.sock` from any hook script:

```bash
python3 -c 'import os,socket; s=socket.socket(socket.AF_UNIX,socket.SOCK_DGRAM); s.sendto(b"agent:working", os.path.expanduser("~/Library/Application Support/keypet/agent.sock"))'
```

Supported states: `working`, `thinking`, `waiting`, `done`, `error`, `idle`.

## Custom Asset Specification

See [docs/PACK_SPEC.md](docs/PACK_SPEC.md) for `.nwskel v2` (`NWH8`) / `.keypet` / `.nwprop` performance budgets, `posture` IK fields (`elbowPoleY`, `elbowPoleNearLiftY`, `alignHandToDesk`), and baking tools (`scripts/inspect-model.mjs`, `scripts/bake-character.mjs`, `scripts/bake-prop.mjs`).

## License / 许可证（非商用声明）

- **Source code**: licensed under [PolyForm Noncommercial License 1.0.0](LICENSE) (source-available, free for personal and non-commercial use; commercial use is prohibited without separate permission from the author).
- **Bundled character packs (`assets/characters/*.keypet`)**: licensed under [CC BY-NC-SA 4.0](LICENSE-ASSETS.md) (attribution required, non-commercial, share-alike).
- **Third-party notice**: `Sources/PrivacyGuard.swift` contains a password-field keyword and blacklist table ported under the MIT License; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

This project is an unofficial non-commercial fan project and is not affiliated with Anthropic, DeepSeek, or Zhipu AI (智谱).
