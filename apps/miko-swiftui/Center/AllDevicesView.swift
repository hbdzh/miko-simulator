// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Engine management uses a neutral engine icon rather than a phone preview.
struct DevicePreview: View {
    @ObservedObject var model: CenterModel
    let device: Device
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Image(systemName: "cpu")
            .font(.system(size: min(width, height) * 0.44, weight: .medium))
            .foregroundStyle(device.running ? WbColor.accentText : Color.secondary)
            .frame(width: width, height: height)
            .background(device.running ? WbColor.accentContainer : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: min(width, height) * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The library remains a device-management surface; choosing a device opens
/// the existing overview without starting it or opening its player.
struct AllDevicesView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var appWindows: AvoAppWindows
    @State private var budget: DeviceBudget?
    @State private var budgetError = false
    @State private var budgetLoading = false
    @State private var budgetRefreshPending = false
    @State private var budgetGeneration = 0
    @AppStorage(BackgroundFrameMode.defaultsKey) private var backgroundFrameMode = BackgroundFrameMode.saveResources.rawValue
    @State private var selectedDevices = Set<String>()
    @AppStorage("miko.batchStartInterval") private var startInterval = 2
    @State private var engineQuery = ""
    @State private var showingResources = false
    @State private var selecting = false
    @State private var selectionAnchor: String?
    @ObservedObject private var batch: BatchDeviceOperations
    @State private var showBudgetInfo = false
    @State private var showDeviceUsage = false
    @State private var showAndroidWidgets = false
    let showsTitlebar: Bool

    init(model: CenterModel, showsTitlebar: Bool) {
        self.showsTitlebar = showsTitlebar
        self.model = model
        self.appWindows = model.avoAppWindows
        self.batch = model.batchOperations
    }
    private var visibleDevices: [Device] {
        model.devices.filter { engineQuery.isEmpty || model.engineDisplayName($0).localizedCaseInsensitiveContains(engineQuery) }
    }

    private var deviceSummary: String {
        let total = model.devices.count
        let running = model.devices.filter(\.running).count
        if !engineQuery.isEmpty {
            let visible = visibleDevices.count
            return t("匹配 \(visible) / 共 \(total) 台", "\(visible) of \(total) engines match")
        }
        return t("\(total) 台引擎 · \(running) 台运行中",
                 total == 1 ? "1 engine · \(running) running" : "\(total) engines · \(running) running")
    }
    private let budgetTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }

    var body: some View {
        VStack(spacing: 0) {
            if showsTitlebar {
                WorkspaceTitlebar {
                    WbWindowHeader(title: t("引擎管理", "Engines")) {
                        NativeSearchField(text: $engineQuery, placeholder: t("搜索引擎", "Search engines"),
                                          identifier: "engine-library-search", focusRequest: model.engineSearchFocusRequest)
                            .frame(width: 180, height: 30)
                        newDeviceButton.buttonStyle(.borderedProminent)
                    }
                }.frame(height: 0)
            }
            engineContent
            Divider()
            footer
        }
        .background(WbColor.surface)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: model.engineMultiSelectionRequest) { _, _ in selecting = true }
        .sheet(isPresented: $showingResources) {
            VStack(alignment: .leading, spacing: 16) {
                Text(t("资源", "Resources")).font(.windowHeading)
                budgetSummary
                HStack {
                    Spacer()
                    Button(t("完成", "Done")) { showingResources = false }.keyboardShortcut(.cancelAction)
                }
            }.padding(24).frame(width: 680)
        }
        .tint(WbColor.accent)
        .accessibilityIdentifier("all-devices-view")
        .sheet(isPresented: $showAndroidWidgets) { AndroidWidgetLibrary(model: model) }
        .onChange(of: model.devices.map(\.id)) { ids in selectedDevices.formIntersection(ids) }
        .onAppear { refreshBudget() }
        .onDisappear { budgetGeneration += 1; budgetLoading = false; budgetRefreshPending = false }
        .onReceive(budgetTimer) { _ in refreshBudget() }
        .onChange(of: model.devices.map { "\($0.id):\($0.status.state)" }) { _ in refreshBudget() }
        .onChange(of: backgroundFrameMode) { value in
            let mode = BackgroundFrameMode(rawValue: value) ?? .saveResources
            for player in model.players.values { player.transport.setBackgroundFrameMode(mode) }
        }
    }

    private var engineContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if visibleDevices.isEmpty {
                VStack(spacing: 8) {
                    if model.isEmptyDeviceLibrary {
                        Text(t("还没有引擎", "No engines yet")).foregroundStyle(.secondary)
                    } else if model.devices.isEmpty {
                        if !model.deviceListLoading, model.deviceListError != nil || model.connectionNeedsRetry {
                            Text(t("无法读取引擎列表", "Could Not Load Engines")).foregroundStyle(.secondary)
                            Button(t("重新读取引擎", "Retry Loading Engines"), action: model.retryDeviceList)
                                .buttonStyle(WbPillButtonStyle())
                        } else {
                            ProgressView(t("正在读取引擎…", "Loading engines…")).controlSize(.small)
                        }
                    } else {
                        Text(t("没有匹配的引擎", "No matching engines")).foregroundStyle(.secondary)
                        Button(t("清除搜索", "Clear Search")) { engineQuery = "" }
                            .buttonStyle(WbPillButtonStyle())
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !model.gridView {
                    HStack(spacing: 12) {
                        Text(t("名称", "Name")).frame(maxWidth: .infinity, alignment: .leading)
                        Text(t("状态", "Status")).frame(width: 116, alignment: .leading)
                        Text(t("操作", "Actions")).frame(width: 210, alignment: .leading)
                    }.font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 12)
                }
                ScrollView {
                    if model.gridView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 315, maximum: 460), spacing: 14, alignment: .top)], spacing: 14) {
                            ForEach(visibleDevices) { device in deviceCard(device) }
                        }
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(visibleDevices) { device in deviceRow(device) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WbColor.surface)
    }

    private var budgetWarning: String? {
        if let rejected = model.refusedStartBudget,
           model.devices.contains(where: { $0.id == rejected.deviceID && !$0.running }) {
            let limit = budget?.budget_mb ?? rejected.refusal.budget_mb
            let used = budget?.used_mb ?? rejected.refusal.used_mb
            let free = limit > used ? limit - used : 0
            if budget?.budget_percent != 0 && free < rejected.refusal.needed_mb {
                let needed = DeviceBudget.gigabytes(rejected.refusal.needed_mb)
                let available = DeviceBudget.gigabytes(free)
                return t("启动需要 \(needed)，预算剩余 \(available)", "Start needs \(needed), \(available) available")
            }
        }
        if let budget, budget.budget_percent > 0, budget.used_mb >= budget.budget_mb {
            return t("内存预算已用尽", "Memory budget exhausted")
        }
        return nil
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if selecting || !selectedDevices.isEmpty || batch.running {
                HStack {
                    batchControls
                    Button(t("完成", "Done")) {
                        selecting = false
                        selectedDevices.removeAll()
                        selectionAnchor = nil
                    }.disabled(batch.running)
                }
            }
            HStack {
                Text(deviceSummary).foregroundStyle(.secondary)
                if let budgetWarning {
                    Label(budgetWarning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WbColor.warning)
                    Button(t("调整预算", "Edit Budget")) { model.settingsCategory = 2; model.present(.settings) }
                }
                Spacer()
                Menu(t("资源与工具", "Resources & Tools")) {
                    Section(t("资源", "Resources")) {
                        Button(t("内存预算与后台画面…", "Memory Budget & Background Display…")) { showingResources = true }
                    }
                    Section(t("工具", "Tools")) {
                        Button(t("自动化流程…", "Automation Workflows…")) { model.openFlowEditor(initialDevices: selectedDevices) }
                        Button(t("小组件", "Widgets")) { showAndroidWidgets = true }
                        Button(t("排列窗口", "Arrange windows")) { model.arrangePlayerWindows() }
                            .disabled(!model.hasPlayers && !appWindows.hasWindows)
                        Button(t("系统状态…", "System Status…")) { model.openSystemStatus() }
                    }
                }.fixedSize()
            }.font(.callout)
        }.padding(.horizontal, 24).padding(.vertical, 8)
    }

    private func refreshBudget() {
        if budgetLoading { budgetRefreshPending = true; return }
        budgetLoading = true
        budgetGeneration += 1
        let generation = budgetGeneration
        model.call("host.budget") { result in
            guard generation == budgetGeneration else { return }
            budgetLoading = false
            if case .success(let value) = result, let next = try? model.decode(value, as: DeviceBudget.self) {
                budget = next; budgetError = false
            } else {
                budget = nil; budgetError = true
            }
            if budgetRefreshPending { budgetRefreshPending = false; refreshBudget() }
        }
    }

    private var budgetSummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(t("引擎内存预算", "Engine memory budget"), systemImage: "memorychip")
                    .font(.subheadline.weight(.semibold)).fixedSize()
                if let budget {
                    if budget.budget_percent == 0 {
                        Spacer()
                        Text(t("未限制 · 已配置 ", "Unlimited · configured ") + DeviceBudget.gigabytes(budget.used_mb))
                            .font(.caption.monospacedDigit()).fixedSize()
                    } else {
                        ProgressView(value: budget.fraction)
                            .tint(budget.used_mb > budget.budget_mb ? .orange : .accentColor)
                            .frame(minWidth: 50, maxWidth: .infinity)
                        Text("\(DeviceBudget.gigabytes(budget.used_mb)) / \(DeviceBudget.gigabytes(budget.budget_mb))")
                            .font(.caption.monospacedDigit()).fixedSize()
                    }
                } else if budgetLoading {
                    Spacer(); ProgressView().controlSize(.small)
                } else {
                    Spacer()
                    Button(t("重试", "Retry")) { refreshBudget() }
                        .buttonStyle(WbPillButtonStyle()).disabled(!budgetError)
                }
                Button(t("调整预算", "Edit Budget")) { model.settingsCategory = 2; model.present(.settings) }
                Button { showBudgetInfo.toggle() } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("预算说明", "Budget information"))
                    .sheet(isPresented: $showBudgetInfo) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(t("引擎内存预算", "Engine memory budget")).font(.headline)
                            if let budget {
                                Text(budget.budget_percent == 0 ? t("当前未限制设备内存。", "Device memory is currently unlimited.") : t("预算为 Mac 内存的 \(budget.budget_percent)%。", "The budget is \(budget.budget_percent)% of Mac memory."))
                                Text(t("预算按运行中设备的配置内存计算。CPU 和常驻内存为各设备 VMM 进程的采样值，约每 30 秒更新；CPU 100% 相当于一个逻辑核心。", "The budget uses configured memory for running devices. CPU and resident memory are sampled from each device's VMM process about every 30 seconds; 100% CPU is one logical core."))
                            }
                            Text(t("节省资源时，后台可见窗口最高显示 5 帧/秒，隐藏窗口暂停显示；仅减少播放器画面开销。", "In resource-saving mode, visible background windows display up to 5 fps and hidden windows pause display; only player display overhead is reduced."))
                            Text(t("多开时可在新建引擎的高级配置中调整 CPU 和内存。", "For multiple devices, adjust CPU and memory in the new device's advanced settings."))
                            Button(t("完成", "Done")) { showBudgetInfo = false }
                                .keyboardShortcut(.cancelAction).frame(maxWidth: .infinity, alignment: .trailing)
                        }.font(.caption).frame(width: 320, alignment: .leading).padding(16)
                    }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { backgroundPicker; Spacer(minLength: 4); usageButton }
                VStack(alignment: .leading, spacing: 8) { backgroundPicker; usageButton }
            }
            if showDeviceUsage, let budget {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(model.devices) { device in
                            HStack {
                                Text(model.engineDisplayName(device)).lineLimit(1)
                                Text(device.statusText(language: model.language)).foregroundStyle(.secondary)
                                Spacer()
                                if let usage = budget.devices.first(where: { $0.id == device.id }) {
                                    Text(usage.cpu_percent.map { "CPU \($0)%" } ?? t("CPU 等待采样", "CPU awaiting sample"))
                                    Text(usage.measured_mb.map { t("实测 ", "Measured ") + DeviceBudget.gigabytes($0) } ?? t("等待采样", "Awaiting sample"))
                                    Text(t("配置 ", "Configured ") + DeviceBudget.gigabytes(usage.expected_mb)).foregroundStyle(.secondary)
                                }
                                if device.running {
                                    Button(t("停止", "Stop")) { model.stop(device.id) }
                                        .disabled(model.busy.contains(device.id) || model.busyHolder(for: device.id) != nil)
                                }
                            }.font(.caption)
                        }
                    }
                }.frame(maxHeight: 130)
            }
        }
        .padding(.vertical, 8)
        .wbDivider()
        .accessibilityIdentifier("device-memory-budget")
    }

    private var backgroundPicker: some View {
        HStack(spacing: 8) {
            Text(t("后台画面", "Background display")).fixedSize(horizontal: true, vertical: false)
            WbSegmentedControl(
                label: t("后台画面", "Background display"),
                selectedLabel: t("已选择", "Selected"),
                selection: $backgroundFrameMode,
                options: [
                    .init(value: BackgroundFrameMode.realTime.rawValue, title: t("保持实时画面", "Keep live")),
                    .init(value: BackgroundFrameMode.saveResources.rawValue, title: t("后台节省资源", "Save resources"))
                ],
                segmentHeight: 22, fontSize: 11, inset: 2
            ).frame(width: 200)
        }.font(.caption).fixedSize(horizontal: true, vertical: false)
    }

    private var usageButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { showDeviceUsage.toggle() }
        } label: {
            Label(t("查看各引擎占用", "Engine usage"), systemImage: showDeviceUsage ? "chevron.down" : "chevron.right")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.link).font(.system(size: 13))
        .disabled(budget == nil || model.devices.isEmpty)
    }

    private var newDeviceButton: some View {
        Button(t("新建引擎", "New engine"), systemImage: "plus") {
            if model.isEmptyDeviceLibrary { model.openFirstEngineSetup() }
            else { model.present(.newDevice, relativeTo: model.engineManagementWindow?.window) }
        }.disabled(model.devices.isEmpty && !model.isEmptyDeviceLibrary)
    }

    private var batchControls: some View {
        BatchControls(model: model, batch: model.batchOperations, selected: $selectedDevices,
                      startInterval: $startInterval, visibleDevices: visibleDevices)
    }

    private func activate(_ device: Device) {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        if flags.contains(.shift) {
            selecting = true
            let ids = visibleDevices.map(\.id)
            if let end = ids.firstIndex(of: device.id) {
                let start = selectionAnchor.flatMap { ids.firstIndex(of: $0) } ?? end
                if !flags.contains(.command) { selectedDevices.subtract(ids) }
                selectedDevices.formUnion(ids[min(start, end)...max(start, end)])
                selectionAnchor = ids[start]
            }
        } else if selecting || flags.contains(.command) {
            selecting = true
            if !selectedDevices.insert(device.id).inserted { selectedDevices.remove(device.id) }
            selectionAnchor = device.id
        } else {
            selectionAnchor = device.id
            model.select(device.id)
        }
    }

    private func selectionControl(_ device: Device) -> some View {
        Toggle(model.engineDisplayName(device), isOn: Binding(
            get: { selectedDevices.contains(device.id) },
            set: { if $0 { selectedDevices.insert(device.id) } else { selectedDevices.remove(device.id) }; selectionAnchor = device.id }
        ))
        .toggleStyle(.checkbox).labelsHidden()
    }

    private func deviceRow(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                if selecting { selectionControl(device) }
                deviceLink(device, thumbnailWidth: 32, thumbnailHeight: 36)
                status(device).frame(width: 116, alignment: .leading)
                deviceAction(device).fixedSize(horizontal: true, vertical: false).frame(width: 130, alignment: .leading)
                deviceSettings(device).frame(width: 26)
                EngineActionsButton(model: model, device: device).frame(width: 30, height: 28)
            }
            BatchResultLine(batch: model.batchOperations, id: device.id, language: model.language)
        }
        .padding(.horizontal, 12).padding(.vertical, 14)
        .background(selectedDevices.contains(device.id) ? WbColor.accent.opacity(0.10) : Color.clear)
        .wbDivider()
    }

    private func deviceCard(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                if selecting { selectionControl(device) }
                deviceLink(device, thumbnailWidth: 52, thumbnailHeight: 52)
            }
            HStack {
                status(device)
                Spacer(minLength: 0)
                deviceAction(device).fixedSize()
                deviceSettings(device)
                EngineActionsButton(model: model, device: device).frame(width: 30, height: 28)
            }
            BatchResultLine(batch: model.batchOperations, id: device.id, language: model.language)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WbCardMaterial(radius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selectedDevices.contains(device.id) ? WbColor.accent : Color.clear).allowsHitTesting(false))
    }

    private func deviceLink(_ device: Device, thumbnailWidth: CGFloat, thumbnailHeight: CGFloat) -> some View {
        Button { activate(device) } label: {
            HStack(spacing: 12) {
                DevicePreview(model: model, device: device, width: thumbnailWidth, height: thumbnailHeight)
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.engineDisplayName(device)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(device.androidVersionShort).font(.caption).foregroundStyle(.secondary)
                    if let app = model.appSearchMatches[device.id] {
                        Text(t("匹配应用：\(app)", "Matching app: \(app)"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.engineDisplayName(device))
        .accessibilityLabel(t("查看引擎：\(model.engineDisplayName(device))", "View engine: \(model.engineDisplayName(device))"))
        .accessibilityValue(device.statusText(language: model.language) + " · " + device.androidVersionShort)
    }

    private func status(_ device: Device) -> some View {
        HStack(spacing: 5) {
            Circle().fill(device.status.state == "crashed" ? WbColor.negative :
                          device.paused == true ? WbColor.warning :
                          device.running ? WbColor.positive :
                          device.stopped ? WbColor.textTertiary : WbColor.accent)
                .frame(width: 6, height: 6).accessibilityHidden(true)
            Text(device.statusText(language: model.language))
                .lineLimit(1)
        }
        .font(.system(size: 13)).foregroundStyle(.secondary)
    }

    private func deviceSettings(_ device: Device) -> some View {
        Button {
            model.presentDeviceSettings(device.id, relativeTo: model.engineManagementWindow?.window)
        } label: {
            Image(systemName: "gearshape")
        }
        .buttonStyle(.borderless)
        .help(t("引擎配置", "Engine settings"))
        .accessibilityLabel(t("引擎配置：", "Engine settings: ") + model.engineDisplayName(device))
        .disabled(model.busy.contains(device.id) || model.directEditLoadingID != nil)
    }

    @ViewBuilder private func deviceAction(_ device: Device) -> some View {
        switch model.isStartingDevice(device.id) ? .cancelStart : DeviceOverviewPrimaryAction(state: device.status.state) {
        case .start:
            Button(t("启动", "Start"), systemImage: "play") { model.start(device.id) }
                .buttonStyle(.borderedProminent).disabled(model.busy.contains(device.id))
        case .stop:
            Button(t("打开窗口", "Open Window"), systemImage: "macwindow") { model.focusOrOpenDeviceWindow(device.id) }
                .buttonStyle(WbPillButtonStyle())
        case .cancelStart:
            Button(t("取消启动", "Cancel start")) { model.stop(device.id) }
                .buttonStyle(WbPillButtonStyle()).disabled(!model.canCancelStart(device.id))
        case .progress:
            ProgressView().controlSize(.small)
        }
    }
}

private struct BatchControls: View {
    @ObservedObject var model: CenterModel
    @ObservedObject var batch: BatchDeviceOperations
    @Binding var selected: Set<String>
    @Binding var startInterval: Int
    let visibleDevices: [Device]
    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }
    private var visibleIDs: Set<String> { Set(visibleDevices.map(\.id)) }
    private var selectedIDs: Set<String> { selected }
    private var selectedCount: Int { selectedIDs.count }
    private var available: [Device] {
        model.devices.filter { selectedIDs.contains($0.id) && !model.busy.contains($0.id) }
    }
    private var stopped: [Device] { available.filter(\.stopped) }
    private var runningIDs: Set<String> { Set(available.filter(\.running).map(\.id)) }
    private var stoppedIDs: Set<String> { Set(stopped.map(\.id)) }
    private var stoppableIDs: Set<String> { Set(available.filter { !$0.stopped }.map(\.id)) }
    private var allVisibleSelected: Bool { !visibleIDs.isEmpty && visibleIDs.isSubset(of: selected) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                selectionSummary
                Spacer(minLength: 8)
                selectionActions
            }
            VStack(alignment: .leading, spacing: 8) {
                selectionSummary
                selectionActions
            }
        }
        .font(.system(size: 12))
        .frame(minHeight: 36)
        .animation(.easeInOut(duration: 0.18), value: selectedCount > 0)
    }

    private var selectionSummary: some View {
        HStack(spacing: 8) {
            Toggle(t("全选", "Select all"), isOn: Binding(
                get: { allVisibleSelected },
                set: { if $0 { selected.formUnion(visibleIDs) } else { selected.subtract(visibleIDs) } }
            )).toggleStyle(.checkbox).disabled(visibleIDs.isEmpty)
                .help(t("选择当前列表的 \(visibleIDs.count) 台引擎", "Select the \(visibleIDs.count) engines in the current list"))
            if selectedCount > 0 {
                Menu {
                    ForEach(model.devices.filter { selected.contains($0.id) }) { device in Text(model.engineDisplayName(device)) }
                } label: {
                    let hidden = selected.subtracting(visibleIDs).count
                    Text(t("已选 \(selectedCount) 台", "\(selectedCount) selected") + (hidden == 0 ? "" : t(" · 筛选外 \(hidden)", " · \(hidden) hidden")))
                }.fixedSize()
            }
        }
    }

    private var selectionActions: some View {
        HStack(spacing: 10) {
            if selectedCount > 0 {
                if !stoppedIDs.isEmpty {
                    Stepper(value: $startInterval, in: 0...30) {
                        Text(t("启动间隔 \(startInterval) 秒", "Start interval \(startInterval) s")).monospacedDigit()
                    }.fixedSize().disabled(batch.running)
                    Button(t("批量启动", "Start selected")) {
                        model.beginBatch(.start(interval: TimeInterval(startInterval)), ids: stoppedIDs)
                    }
                    .disabled(batch.running)
                    .help(actionTitle(t("批量启动", "Start selected"), eligible: stoppedIDs, empty: ""))
                }
                Menu(t("批量操作", "Batch actions")) {
                    Button(actionTitle(t("批量停止", "Stop selected"), eligible: stoppableIDs,
                                       empty: t("没有可停止的引擎", "No engines can be stopped"))) {
                        model.beginBatch(.stop, ids: stoppableIDs)
                    }.disabled(batch.running || stoppableIDs.isEmpty)
                    Button(actionTitle(t("安装 APK…", "Install APK…"), eligible: runningIDs,
                                       empty: t("需要运行且空闲", "Requires running, idle engines"))) {
                        chooseAPK(for: runningIDs)
                    }.disabled(batch.running || runningIDs.isEmpty)
                    Button(actionTitle(t("批量克隆", "Clone selected"), eligible: stoppedIDs,
                                       empty: t("需要停止且空闲", "Requires stopped, idle engines"))) {
                        model.beginBatch(.clone, ids: stoppedIDs)
                    }.disabled(batch.running || stoppedIDs.isEmpty)
                    Divider()
                    Button(t("批量删除…", "Delete selected…") + (stopped.count == selectedCount ? "" :
                           t(" · 所选引擎须全部停止且空闲", " · All selected engines must be stopped and idle")), role: .destructive) {
                        guard let owner = model.engineManagementWindow?.window else { return }
                        let engines = stopped
                        let names = engines.map(model.engineDisplayName).joined(separator: "\n")
                        model.confirmEngineAction(on: owner, title: t("删除 \(engines.count) 台引擎？", "Delete \(engines.count) engines?"),
                                                  message: t("以下引擎及其中的应用和数据将被永久删除。", "These engines, their apps and their data will be permanently deleted.") + "\n\n" + names,
                                                  action: t("删除", "Delete")) {
                            model.beginBatch(.delete, ids: Set(engines.map(\.id)))
                        }
                    }.disabled(batch.running || stopped.count != selectedCount)
                    Divider()
                    Button(t("清除全部选择", "Clear selection")) { selected.removeAll() }
                }.fixedSize()
            }
            if batch.running {
                Button(batch.cancelling ? t("正在取消…", "Cancelling…") : t("取消任务", "Cancel task")) { batch.cancel() }
                    .disabled(batch.cancelling)
            }
        }
    }

    private func actionTitle(_ title: String, eligible: Set<String>, empty: String) -> String {
        if eligible.isEmpty { return title + " · " + empty }
        let skipped = selectedCount - eligible.count
        if skipped == 0 { return title }
        return title + t(" · 处理 \(eligible.count) 台，跳过 \(skipped) 台",
                         " · \(eligible.count) eligible, \(skipped) skipped")
    }

    private func chooseAPK(for targets: Set<String>) {
        let panel = NSOpenPanel()
        let skipped = selectedCount - targets.count
        panel.message = t("将安装到 \(targets.count) 台引擎，跳过 \(skipped) 台。",
                          "Install on \(targets.count) selected engines and skip \(skipped).")
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = PlayerDrop.packageTypes
        guard panel.runOwnedModal(for: model.engineManagementWindow?.window) == .OK, let url = panel.url else { return }
        model.beginBatch(.install(path: url.path), ids: targets)
    }
}

private struct BatchResultLine: View {
    @ObservedObject var batch: BatchDeviceOperations
    let id: String
    let language: Int
    private func t(_ zh: String, _ en: String) -> String { language == 0 ? en : zh }
    var body: some View {
        if let result = batch.results.first(where: { $0.id == id }) {
            HStack(spacing: 6) {
                switch result.status {
                case .queued:
                    Text(t("等待中", "Queued"))
                case .running(let message, let fraction):
                    if let fraction { ProgressView(value: min(1, max(0, fraction))).frame(width: 70) }
                    else { ProgressView().controlSize(.mini) }
                    Text(message.isEmpty ? t("进行中", "Running") : OperationMessages.progress(message, language: language)).lineLimit(2)
                case .succeeded:
                    Label(t("完成", "Completed"), systemImage: "checkmark.circle").foregroundStyle(.green)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).lineLimit(3)
                    if !batch.running { Button(t("重试", "Retry")) { batch.retry(id) } }
                case .cancelled:
                    Text(t("已取消", "Cancelled")).foregroundStyle(.secondary)
                    if !batch.running { Button(t("重试", "Retry")) { batch.retry(id) } }
                }
                Spacer(minLength: 0)
            }.font(.caption)
        }
    }
}
