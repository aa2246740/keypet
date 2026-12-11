# KeyPet Asset Pack Spec (`.nwskel v2` / `.keypet` / `.nwprop`) & Custom SOP

## 1. 单角色硬性能预算门禁（G4，`scripts/bake-character.mjs` 默认强校验）

| 指标 | 硬上限 | 说明 |
|---|---|---|
| 角色三角面 | ≤ 40,000 | 推荐 12k~25k，避免常用窗口下亚像素闪烁 |
| 角色顶点数 | ≤ 30,000 | 默认 16 位索引；超 65,535 自动切 32 位逃生口 |
| 骨骼数量 | 1..=64 | 每顶点 4 权重且归一化之和严格等于 255；2.5D 四姿态原画手型标准骨架为 23 骨 |
| 表情 Morph | 0..=8 | 受影响顶点默认 ≤ 4,000 |
| 材质 / Draw Call | ≤ 8 材质 | 离线合并单 VB/IB，角色本体恒为 1 次 draw call（Cel 描边 +1） |
| 贴图 | 0 或 1 张 | 仅 2 的幂次 PNG；`rgba8` 默认 512²（上限 1024²），`astc4x4`（8 bpp，Apple Silicon 硬件直解）支持 2048² 完整 12 级 mipmap（仅占 5.33 MB，与 1024² RGBA8 持平） |
| 动画数据 | ≤ 2 MB | 30 Hz 稀疏轨道采样，仅存储有动画的骨骼 |
| 单包体大小 | ≤ 8 MB | 外部 `.keypet` 目录按需加载，切换前排空全部 3 帧 GPU 槽 |
| 单件饰品 | ≤ 4,000 面 | 最多 4 材质，单次 draw call；同时装备饰品合计建议 ≤ 8,000 面 |

可选高精档位（显式传入 `bake-character.mjs --profile hifi`，默认仍严格执行上表 `standard` 门禁）：上限放宽至 `120,000` 面、`80,000` 顶点、`24,000` Morph 受影响顶点、`2048²` 贴图、`8 MB` 动画与 `48 MB` 单包（加载器安全上限 `64 MB`）。使用 `--tex-format astc4x4` 时需通过 `KEYPET_ASTCENC` 或 `PATH` 提供 `astcenc`（禁止向 `astcenc` 传 `-a 1`，以防透明边出现 1 px 暗点）。收到外部 `.glb` / `.vrm` 模型前先运行 `node scripts/inspect-model.mjs <file> [--json]` 获取拓扑、贴图、VRM 扩展、人形骨自动映射建议与预算结论。

## 2. 驱动器、2.5D 四姿态手骨与语义动作槽

- `desk_typer`：需在 `manifest.json -> roleBones` 中绑定双侧 `upperArm` / `lowerArm` / `hand`（以及可选 `hips`/`spine`/`chest`/`neck`/`head`/双腿），引擎自动提供 68 键 2-Bone 弯肘 IK、3D 小鼠标跟随、A/B1/B2 坐姿与离座状态机及隐私遮挡保护（3D 角色执行 180° 背身转体；带 `flatPaperShading` 与双臂 IK 的 2.5D 平面剪纸角色执行双手上举捂眼并启用通用 10 组 VTuber 演艺剧目）。
- 可选 2.5D 四姿态原画手型子骨（向后兼容，无这 8 根骨时自动按常规手骨渲染）：在 `Hand_L` / `Hand_R` 下分别挂载 `HandPose_Rest_{L,R}`、`HandPose_Press_{L,R}`、`HandPose_Mouse_{L,R}`、`HandPose_Open_{L,R}`（共 8 根子骨，使标准 15 骨 2.5D 骨架扩展至 23 骨）。运行时引擎按当前状态（坐姿静息与 2.5D 双手捂眼隐私 `Rest`、敲键下按 `Press`、活跃握鼠 `Mouse`、站立/欢呼/常规隐私 `Open`，以及通用演艺剧目按剧本指定姿态）互斥切换对应子骨局部缩放（`1.0` vs `1e-4`），配合袖口内肤色腕桥实现零额外显存（复用 2048² 图集右下空闲区）的 2.5D 浮雕原画手。
- `ambient`：无需肢体 IK，适配无臂、悬浮、球形或非人形定制角色，按键驱动软体弹跳/倾斜及语义动画片段。
- 眼部模式：`bone`（推荐，独立 `Eye_L`/`Eye_R` 驱动高光黑瞳子网格，侧视视差真实）、`uv_legacy`（兼容单贴图圆形眼 UV 岛）、`none`。
- 可选 `posture` IK 调优字段（均向后兼容，缺省 `nil` 时沿用旧逻辑）：
  - `elbowPoleY`（`Float?`）：独立控制 2-Bone IK 肘部上下极向量，允许 2.5D 浮雕角色同时保持 `elbowPoleBackZ >= 0`（防插背板）与 `elbowPoleY < 0`（自然垂肘、不耸肩，如 `-0.72` / `-0.82`）。
  - `elbowPoleNearLiftY`（`Float?`）：敲击近腹居中键时的温和抬肘增量（默认 `0.16`）。
  - `alignHandToDesk`（`Bool?`）：设为 `true` 时在 IK 后从当帧采样腕角平滑插值摆正手腕（敲键权重 `0.58`、最大扭角 `62°`；握鼠权重 `0.72`、保留 `-0.18 rad` 自然偏角且最大扭角 `44°` 防腕口反拧脱节），并统一实机与快照的居中鼠标穹顶偏置（`extraY=0.006`、`offsetX=+0.012`、`offsetZ=handTipOffsetZ*0.84`）。
- 语义动作槽：`idle`、`type_light`、`type_heavy`、`mouse`、`click`、`privacy_turn`、`sleep`、`wake`、`peek`、`walk`、`run`、`jump`、`hit`、`celebrate`、`typing_pause`、`agent_working`、`agent_thinking`、`agent_waiting`、`poke[]`、`idle_egg[]`、`signature[]`；缺槽自动回退到 `idle` 或程序化弹簧。

## 3. 付费定制 5 道防返工硬闸门

1. **G1 外形签字闸**：先出正交三视图，客户书面确认后再进入 3D 建模/重拓扑。
2. **G2 可变形网格闸**：必须采用展开 A-Pose / T-Pose，手腕与躯干保持 ≥ 40 mm 净空、严禁手腹融合，满足水密流形与面数预算。
3. **G3 绑定极限与穿模闸**：运行 `--validate-rig <pack>`（必须 **0 issues**，采用 GPU 同源 4 骨加权软蒙皮与 Morph 位移，覆盖全 68 键、14 组极端多键和弦含 `A+Win+Ctrl`、鼠标并发、LV.3 脉动、全动画高密度帧与坐姿垂手探底检查、60 Hz 时序四元数跳变检查、2.5D 卡片投影宽度骤缩检查、暗底透明轮廓白晕扫描、3D 非相邻骨骼穿透扫描、次级骨-桌面防穿与全 4 件 `.nwprop` 饰品挂载碰撞），并同时导出 `--contact-sheet`、`--edge-sheet` 与 `--record-demo <pack> <out.mp4> --strip <out.png>`（白/暗双背景 6 秒连续动态回放）人工核图。
4. **G4 性能预算闸**：通过 `bake-character.mjs` 硬门禁与 `--bench`（1800 帧 120 Hz，核查 `phys_footprint` 与单帧 GPU/CPU 姿态求值耗时）；视觉回归对比使用 `--golden-diff <actual.png> <baseline.png> --out <diff.png>`。
5. **G5 交付验收闸**：三件套缺一不交付——已签名 `manifest.json`（SHA-256 + 可选 Ed25519）、`--validate-rig` 0 issues 报告、8 格接触表 + 3×3 `--edge-sheet` 极端键位验收图（修改范围限定 2 轮）。

## 4. 本地 `agent.sock` 协议与隐私安全诊断

套接字路径：`~/Library/Application Support/keypet/agent.sock`（Unix `SOCK_DGRAM`，目录权限 `0700`）。单包上限 32 字节纯 ASCII，仅接受 `working`、`thinking`、`waiting`、`done`、`error`、`idle`（支持 `slot:state` 多槽位聚合，如 `codex:working`）。

运行态诊断落盘至同目录下权限 `0600` 的 `status.json`（原子覆盖，记录当前包 ID/SHA-256、TCC 权限状态、是否降级、是否已休眠至 `0 FPS`、内存占用与最近错误，休眠期零后台唤醒）及 `runtime.log`（超过 `128 KB` 自动轮转为 `runtime.log.1`），严禁写入任何按键正文、虚拟键码、剪贴板、原始屏幕坐标或窗口标题。
