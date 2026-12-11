# KeyPet

Native macOS Apple Silicon (Swift + Metal + SwiftUI) lightweight 3D / 2.5D keyboard & mouse desktop pet and AI coding agent companion. Zero Electron, zero WebView, ~31–38 MB RAM (Apple Silicon, no props), Retina 4x MSAA, ProMotion 120 Hz while typing, and automatic 0 FPS idle sleep.

纯原生 macOS（Swift + Metal + SwiftUI）超轻量 3D / 2.5D 键鼠同步桌宠与 AI Agent 编程伴侣。零 Electron / 零 WebView，实测内存占用约 31–38 MB（Apple Silicon、无饰品），Retina 4× MSAA 渲染，打字与移鼠自适应 ProMotion 120 Hz，静置自动休眠至 0 FPS（0.0% 闲置 CPU）。

[Download Latest macOS ARM64 Release (DMG / ZIP)](https://github.com/aa2246740/keypet/releases/latest)

## Live Preview / 实机效果演示

Light desktop and dark IDE side-by-side capture rendered directly by KeyPet Metal (`--record-demo`), showing idle ambient reactions, 68-key typing with 4-pose illustrated hands, chord + mouse tracking, poke reaction, LV.3 combo aura, and automatic password-field privacy protection (two-hand eye cover on 2.5D characters, 180° turn on 3D characters).

以下动图均由 KeyPet 原生 Metal 渲染管线实机导出，依次展示浅色桌面与深色 IDE 双背景下的待机微动作、68 键打字与四姿态原画手型切换、多键和弦 + 鼠标联动、戳肚互动、LV.3 连击燃魂特效及密码框自动隐私保护（2.5D 角色正面闭眼双手遮眼，3D 角色 180° 背身转身）。

<p align="center">
  <img src="media/demo-hero.gif" width="640" alt="KeyPet light and dark dual-background 6-phase demo (deepseek-whalechan)" />
</p>

### Bundled Characters / 内置角色实机一览（`CC BY-NC-SA 4.0` 非商用）

<table>
  <tr>
    <td align="center" width="20%">
      <img src="media/char-deepseek-whalechan.gif" width="175" alt="DeepSeek 鲸鱼娘 live demo" /><br />
      <strong>DeepSeek 鲸鱼娘</strong><br />
      <code>deepseek-whalechan</code>
    </td>
    <td align="center" width="20%">
      <img src="media/char-glm-fennec.gif" width="175" alt="GLM 阔耳狐娘 live demo" /><br />
      <strong>GLM 阔耳狐娘</strong><br />
      <code>glm-fennec</code>
    </td>
    <td align="center" width="20%">
      <img src="media/char-claude-chibi.gif" width="175" alt="Claude 娘 Q版 live demo" /><br />
      <strong>Claude 娘 · Q版</strong><br />
      <code>claude-chibi</code>
    </td>
    <td align="center" width="20%">
      <img src="media/char-gemini-starcat.gif" width="175" alt="Gemini 娘 四角星猫耳 live demo" /><br />
      <strong>Gemini 娘 · 四角星猫耳</strong><br />
      <code>gemini-starcat</code>
    </td>
    <td align="center" width="20%">
      <img src="media/char-naiwa-v7-classic.gif" width="175" alt="奶蛙 V7 live demo" /><br />
      <strong>奶蛙 V7</strong><br />
      <code>naiwa-v7-classic</code>
    </td>
  </tr>
</table>

| Pack ID | Name | Style | Joints / Tris / Atlas | License |
|---|---|---|---|---|
| `deepseek-whalechan` | DeepSeek 鲸鱼娘 | 2.5D relief + 4-pose illustrated hands (`full_body`, 6 morphs) | 23 / 14,136 / `2048×2048` ASTC 4×4 | `CC BY-NC-SA 4.0` |
| `glm-fennec` | GLM 阔耳狐娘 | 2.5D relief + 4-pose illustrated hands (`waist_up`, 6 morphs) | 23 / 13,808 / `2048×2048` ASTC 4×4 | `CC BY-NC-SA 4.0` |
| `claude-chibi` | Claude 娘 · Q版 | 2.5D relief + 4-pose illustrated hands (`waist_up`, 6 morphs) | 23 / 16,110 / `2048×2048` ASTC 4×4 | `CC BY-NC-SA 4.0` |
| `gemini-starcat` | Gemini 娘（四角星猫耳） | 2.5D relief + 4-pose illustrated hands (`waist_up`, 6 morphs) | 23 / 14,088 / `2048×2048` ASTC 4×4 | `CC BY-NC-SA 4.0` |
| `naiwa-v7-classic` | 奶蛙 V7 | Full 3D skinned frog (5 morphs) | 23 / 48,698 / `512×512` RGBA8 | `CC BY-NC-SA 4.0` |

See [LICENSE-ASSETS.md](LICENSE-ASSETS.md) for full original artist credits (ZipZipPipe, lmy414, DeepSeek Whale-chan Community), non-affiliation disclaimer, and takedown notice.

## Features / 核心特性

- ProMotion 120 Hz + 0 FPS sleep: runs at native display refresh rate while animating, typing, or tracking cursor movement, and pauses `CADisplayLink` to `0 FPS` `0.35s` after settling.
- Ultra-low footprint: single-process native binary with Retina 4x MSAA, 3-slot explicit `FrameSlotPool`, Apple Silicon `.memoryless` tile depth buffer, and `.mappedIfSafe` zero-copy `.nwskel v2` (`NWH8`) ASTC 4x4 asset loading (`~31–34 MB` live `phys_footprint` on M1 Pro in the default 400×440 pt window with no props for `claude-chibi` / `deepseek-whalechan`; `34–38 MB` exit footprint and `0.12–0.19 ms` GPU frame time across all 4 bundled packs in 1,800-frame `630×660` offscreen `--bench` with no props).
- 2.5D relief + 4-pose illustrated hands & 3D smooth-skinned arms: supports both full 3D rigged mascots and 2.5D relief anime characters with mutually exclusive `Rest` / `Press` / `Mouse` / `Open` sculpted hand cards, 2-Bone arm IK (`elbowPoleY` natural downward elbows), clamped wrist-to-desk alignment (`alignHandToDesk`), 68-key typing sync, and centered 3D mouse dome grip.
- Corner-framed combo aura (LV.1–LV.3): GPU-instanced keycap popups, speed lines, purple aura flames, and outer-corner comic badges that keep the character's face 100% unobstructed.
- Shared 2.5D VTuber acting library (10 routines): zero-rebake runtime acting routines (`wave_hello`, `chin_think`, `double_peace`, `shy_peek`, `sleepy_doze`, `hype_fist_pump`, `bongo_groove`, `shock_recoil`, `bored_drum`, `stretch_bliss`) reusable across all 2.5D characters via idle eggs, poke, typing pause, `agent.sock` copilot states, and Studio one-click triggers.
- Privacy first: processes only virtual keycodes and counts; never reads, stores, or uploads typed text, clipboard contents, or raw screen coordinates. Independent-thread 9-language password field guard automatically closes eyes and covers them with both hands on 2.5D characters (avoiding edge-on paper-cutout rotation) or turns 180° away on full 3D characters.
- Local `agent.sock` AI copilot hook: `0700` Unix `SOCK_DGRAM` socket at `~/Library/Application Support/keypet/agent.sock` accepting strict 32-byte ASCII status enums (`working`, `thinking`, `waiting`, `done`, `error`, `idle`, or `slot:state` such as `claude:working` / `codex:thinking`).
- Hot-swappable `.keypet` packs & `.nwprop` accessories: drop custom `.keypet` packs into `~/Library/Application Support/keypet/characters/` and switch live without restarting; includes 4 starter rigid props (`retro-headphones`, `round-glasses`, `coral-bowtie`, `coffee-mug`).
- Offline rig validator & diagnostics: GPU-matching 510-pose `--validate-rig` sweep (`68` keys, extreme chords incl. `A+Win+Ctrl`, mouse reach, `±3/4` oblique limb width, LV.3 aura, halo scan), `--contact-sheet`, `--record-demo`, and `--bench`.

## Requirements / 环境要求

- macOS 14.0+ (Apple Silicon required for hardware ASTC 4x4 packs)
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

On first launch, grant macOS **Input Monitoring** (for global key/mouse sync) and **Accessibility** (for automatic password-field privacy protection) in System Settings.

## Verify & Tools / 校验与命令行工具

```bash
# Run all 16 offline deterministic judges (includes 510-pose collision sweep across all 5 packs)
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

## License & Commercial Licensing / 许可证与商业授权

```text
Required Notice: Copyright (c) 2026 aa2246740 / KeyPet Contributors (https://github.com/aa2246740/keypet)
```

- **Source code**: licensed under [PolyForm Noncommercial License 1.0.0](LICENSE) (source-available, free for personal, learning, hobby, research, and other non-commercial use, modification, and redistribution when preserving `LICENSE` and `Required Notice:`). Any commercial use — including paid, freemium, in-app-purchase, or ad-supported apps, commercial store distribution (e.g., paid or monetized Mac App Store / Steam listings), commercial enterprise deployment, commercial streaming kits, commercial hardware/software bundling, or commercial white-label forks — **requires a separate written commercial license** from the author. See [NOTICE](NOTICE).
- **Commercial licensing scope / 商业授权范围与联系**：
  - Commercial authorization covers **only the KeyPet Swift + Metal engine source code and original assets**.
  - The four bundled community fan-art character packs (`claude-chibi`, `deepseek-whalechan`, `gemini-starcat`, `glm-fennec`) are `CC BY-NC-SA 4.0` non-commercial derivatives and are **excluded** from commercial sublicensing; commercial licensees must supply their own original or separately licensed `.keypet` packs.
  - To request a commercial license, open an issue with the title prefix `[Commercial License]` in [GitHub Issues](https://github.com/aa2246740/keypet/issues).
- **Bundled character packs (`assets/characters/*.keypet`)**: licensed under [CC BY-NC-SA 4.0](LICENSE-ASSETS.md) (attribution required, non-commercial, share-alike).
- **Third-party notice**: `Sources/PrivacyGuard.swift` contains a password-field keyword and blacklist table ported under the MIT License; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

This project is an unofficial non-commercial fan project and is not affiliated with Anthropic, DeepSeek, Google, or Zhipu AI (智谱).
