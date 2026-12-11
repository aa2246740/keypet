import SwiftUI
import AppKit

// 仅在用户主动打开工坊/标定面板时惰性创建的 SwiftUI 状态模型（关闭窗口后零 CPU 开销）
final class StudioViewModel: ObservableObject {
    @Published var packs: [CharacterPackEntry] = []
    @Published var activePackId: String = ""
    @Published var supportsSharedActing: Bool = false
    @Published var paletteIndex: Int = 0
    @Published var keyboardTheme: String = KeyboardCaseTheme.obsidianOrange.rawValue
    @Published var isCel: Bool = false
    @Published var fpsCap: Int = 120
    @Published var dramaLevel: String = DramaLevel.mild.rawValue
    @Published var mouseTracking: Bool = true
    @Published var showKeyBubbles: Bool = true
    @Published var scale: Double = 0.68

    @Published var propItems: [PropCatalogItem] = []
    @Published var equippedBySlot: [String: String] = [:]
    @Published var editingSlot: String = AccessorySlotId.headTop.rawValue

    // 实时接单标定参数（与当前角色 manifest 双向同步）
    @Published var calCharScale: Double = 1.0
    @Published var calSitHipY: Double = 0.22
    @Published var calLeanDeg: Double = 14.0
    @Published var calThighFlex: Double = 68.0
    @Published var calDeskUnit: Double = 0.049
    @Published var calDeskNearZ: Double = 0.42
    @Published var calDeskTopY: Double = 0.34
    @Published var calDeskTilt: Double = 15.0
    @Published var calMouseX: Double = -0.53
    @Published var calCamDist: Double = 2.55
    @Published var calCamY: Double = 1.15

    // 当前饰品槽挂点偏移
    @Published var sockX: Double = 0
    @Published var sockY: Double = 0.14
    @Published var sockZ: Double = 0
    @Published var sockRotY: Double = 0
    @Published var sockScale: Double = 1.0
    @Published var statusMessage: String = ""

    // 回调桥接至 KeyPetAppDelegate
    var onSelectPack: ((String) -> Void)?
    var onRefreshPacks: (() -> Void)?
    var onOpenExternalFolder: (() -> Void)?
    var onApplyAppearance: (() -> Void)?
    var onTriggerClip: ((String) -> Void)?
    var onTriggerRoutine: ((VTuberRoutineId) -> Void)?
    var onEquipProp: ((String, String?) -> Void)?
    var onLiveCalibrate: (() -> Void)?
    var onSaveManifest: (() -> String)?
    var onExportContactSheet: (() -> String)?

    var activePack: CharacterPackEntry? { packs.first(where: { $0.id == activePackId }) }

    func loadCalibration(from mf: CharacterManifest) {
        calCharScale = Double(mf.posture.scale)
        calSitHipY = Double(mf.posture.sitHipY)
        calLeanDeg = Double(mf.posture.neutralLeanDeg)
        calThighFlex = Double(mf.posture.sitThighFlexDeg)
        calDeskUnit = Double(mf.desk.unit)
        calDeskNearZ = Double(mf.desk.nearZ)
        calDeskTopY = Double(mf.desk.topNearY)
        calDeskTilt = Double(mf.desk.tiltDeg)
        calMouseX = Double(mf.desk.mouseHomeX)
        calCamY = Double(mf.posture.cameraSeatedPos.count > 1 ? mf.posture.cameraSeatedPos[1] : 1.15)
        calCamDist = Double(mf.posture.cameraSeatedPos.count > 2 ? mf.posture.cameraSeatedPos[2] : 2.50)
        loadSocketFields(from: mf)
    }

    func loadSocketFields(from mf: CharacterManifest) {
        if let sk = mf.sockets?[editingSlot] {
            sockX = Double(sk.posVec.x); sockY = Double(sk.posVec.y); sockZ = Double(sk.posVec.z)
            sockRotY = Double(sk.rotVecDeg.y); sockScale = Double(sk.scale)
        }
    }
}

struct StudioPanelView: View {
    @ObservedObject var vm: StudioViewModel
    @State private var tab: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("角色与外观").tag(0)
                Text("饰品挂点").tag(1)
                Text("工位标定").tag(2)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if tab == 0 { appearanceTab }
                    else if tab == 1 { propsTab }
                    else { calibrationTab }
                }
                .padding(14)
            }

            if !vm.statusMessage.isEmpty {
                Divider()
                Text(vm.statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
        }
        .frame(width: 390, height: 520)
    }

    private var appearanceTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("角色包热切换（无需重启、不掉权限）").font(.headline)
                Spacer()
                Button("刷新") { vm.onRefreshPacks?() }.controlSize(.small)
                Button("打开目录") { vm.onOpenExternalFolder?() }.controlSize(.small)
            }
            ForEach(vm.packs) { pack in
                Button {
                    vm.activePackId = pack.id
                    vm.onSelectPack?(pack.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pack.displayName).font(.system(size: 13, weight: .semibold))
                            Text("\(pack.driver.rawValue) · \(pack.isExternal ? "外部包" : "内置原创") · v\(pack.manifest.version)")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        Spacer()
                        if pack.id == vm.activePackId {
                            Text("当前").font(.caption2).padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.18)).cornerRadius(5)
                        }
                    }
                    .padding(8)
                    .background(pack.id == vm.activePackId ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(8)
                }
                .buttonStyle(.plain)
            }

            Divider()

            if let pals = vm.activePack?.manifest.palettes, !pals.isEmpty {
                Picker("角色配色", selection: $vm.paletteIndex) {
                    ForEach(Array(pals.enumerated()), id: \.offset) { idx, p in
                        Text(p.label).tag(idx)
                    }
                }
                .onChange(of: vm.paletteIndex) { _, _ in vm.onApplyAppearance?() }
            }

            Picker("桌垫与键盘", selection: $vm.keyboardTheme) {
                Text("黑曜石暖橙").tag(KeyboardCaseTheme.obsidianOrange.rawValue)
                Text("抹茶奶油").tag(KeyboardCaseTheme.matchaCream.rawValue)
                Text("冰川赛博").tag(KeyboardCaseTheme.iceCyber.rawValue)
            }
            .onChange(of: vm.keyboardTheme) { _, _ in vm.onApplyAppearance?() }

            Picker("帧率上限", selection: $vm.fpsCap) {
                Text("120 FPS ProMotion").tag(120)
                Text("60 FPS 标准").tag(60)
                Text("30 FPS 极省电").tag(30)
            }
            .onChange(of: vm.fpsCap) { _, _ in vm.onApplyAppearance?() }

            Picker("自然彩蛋频率", selection: $vm.dramaLevel) {
                ForEach(DramaLevel.allCases, id: \.rawValue) { d in
                    Text(d.label).tag(d.rawValue)
                }
            }
            .onChange(of: vm.dramaLevel) { _, _ in vm.onApplyAppearance?() }

            sliderRow("窗口缩放", value: $vm.scale, range: 0.45...1.30, fmt: "%.2fx") { vm.onApplyAppearance?() }

            Toggle("三渲二描边 (Cel)", isOn: $vm.isCel).onChange(of: vm.isCel) { _, _ in vm.onApplyAppearance?() }
            Toggle("鼠标移动跟随 (120 Hz)", isOn: $vm.mouseTracking).onChange(of: vm.mouseTracking) { _, _ in vm.onApplyAppearance?() }
            Toggle("显示按键气泡", isOn: $vm.showKeyBubbles).onChange(of: vm.showKeyBubbles) { _, _ in vm.onApplyAppearance?() }

            if let sigs = vm.activePack?.manifest.actionSlots.signature, !sigs.isEmpty {
                Divider()
                Text("试播专属动作").font(.subheadline.weight(.medium))
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(sigs, id: \.self) { clip in
                        Button(clip) { vm.onTriggerClip?(clip) }.controlSize(.small)
                    }
                }
            }
            if vm.supportsSharedActing {
                Divider()
                Text("通用 VTuber 演艺剧目").font(.subheadline.weight(.medium))
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(VTuberRoutineId.allCases) { routine in
                        Button(routine.displayName) { vm.onTriggerRoutine?(routine) }.controlSize(.small)
                    }
                }
            }
        }
    }

    private var propsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("互斥槽位饰品装卸").font(.headline)
            ForEach(AccessorySlotId.allCases, id: \.rawValue) { slot in
                let candidates = vm.propItems.filter { $0.slot == slot.rawValue || (slot == .deskRight && $0.slot == "desk_left") }
                if !candidates.isEmpty {
                    HStack {
                        Text(slot.label).frame(width: 92, alignment: .leading).font(.caption)
                        Picker("", selection: Binding<String>(
                            get: { vm.equippedBySlot[slot.rawValue] ?? "" },
                            set: { next in
                                if next.isEmpty { vm.equippedBySlot.removeValue(forKey: slot.rawValue) }
                                else { vm.equippedBySlot[slot.rawValue] = next }
                                vm.onEquipProp?(slot.rawValue, next.isEmpty ? nil : next)
                            }
                        )) {
                            Text("无").tag("")
                            ForEach(candidates) { it in Text(it.displayName).tag(it.id) }
                        }
                        .labelsHidden()
                    }
                }
            }
            Divider()
            Text("挂点微调（实时预览并可写回 manifest）").font(.headline)
            Picker("目标槽位", selection: $vm.editingSlot) {
                ForEach(AccessorySlotId.allCases, id: \.rawValue) { s in
                    Text(s.label).tag(s.rawValue)
                }
            }
            .onChange(of: vm.editingSlot) { _, _ in
                if let mf = vm.activePack?.manifest { vm.loadSocketFields(from: mf) }
            }
            sliderRow("偏移 X", value: $vm.sockX, range: -0.8...0.8, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("偏移 Y", value: $vm.sockY, range: -0.3...0.5, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("偏移 Z", value: $vm.sockZ, range: -0.4...0.5, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("旋转 Yaw", value: $vm.sockRotY, range: -180...180, fmt: "%.0f°") { vm.onLiveCalibrate?() }
            sliderRow("饰品缩放", value: $vm.sockScale, range: 0.3...2.2, fmt: "%.2f") { vm.onLiveCalibrate?() }

            Button("保存挂点到 manifest.json") {
                vm.statusMessage = vm.onSaveManifest?() ?? ""
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var calibrationTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("定制角色工位实时标定").font(.headline)
            sliderRow("角色缩放", value: $vm.calCharScale, range: 0.5...1.8, fmt: "%.2f") { vm.onLiveCalibrate?() }
            sliderRow("坐姿髋高 sitHipY", value: $vm.calSitHipY, range: 0.05...0.55, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("前倾角 lean", value: $vm.calLeanDeg, range: -10...30, fmt: "%.1f°") { vm.onLiveCalibrate?() }
            sliderRow("折腿角 thighFlex", value: $vm.calThighFlex, range: 0...95, fmt: "%.0f°") { vm.onLiveCalibrate?() }
            Divider()
            sliderRow("键距 unit", value: $vm.calDeskUnit, range: 0.032...0.070, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("桌面远近 nearZ", value: $vm.calDeskNearZ, range: 0.15...0.65, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("桌面高度 topNearY", value: $vm.calDeskTopY, range: 0.08...0.55, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("桌面倾角 tilt", value: $vm.calDeskTilt, range: 0...30, fmt: "%.1f°") { vm.onLiveCalibrate?() }
            sliderRow("鼠标 X 位", value: $vm.calMouseX, range: -0.78 ... -0.32, fmt: "%.3f") { vm.onLiveCalibrate?() }
            sliderRow("镜头高度 camY", value: $vm.calCamY, range: 0.4...1.8, fmt: "%.2f") { vm.onLiveCalibrate?() }
            sliderRow("镜头距离 camZ", value: $vm.calCamDist, range: 1.4...3.8, fmt: "%.2f") { vm.onLiveCalibrate?() }

            HStack {
                Button("写入 manifest.json") {
                    vm.statusMessage = vm.onSaveManifest?() ?? ""
                }
                .buttonStyle(.borderedProminent)
                Button("导出 8 格验收图") {
                    vm.statusMessage = vm.onExportContactSheet?() ?? ""
                }
            }
            .padding(.top, 4)
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, fmt: String, onChanged: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: fmt, value.wrappedValue)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            Slider(value: value, in: range).onChange(of: value.wrappedValue) { _, _ in onChanged() }
        }
    }
}
