// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Engine management uses a neutral engine icon rather than a phone preview.
struct DevicePreview: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme
    let device: Device
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let runningFill: AnyShapeStyle = blur.isEnabled
            ? AnyShapeStyle(WbColor.accent.opacity(0.16))
            : AnyShapeStyle(WbColor.accentContainer)
        Image(systemName: "cpu")
            .font(.system(size: min(width, height) * 0.44, weight: .medium))
            .foregroundStyle(device.running ? WbColor.accentText : Color.secondary)
            .frame(width: width, height: height)
            .background(device.running ? runningFill : AnyShapeStyle(Color.primary.opacity(0.06)),
                        in: RoundedRectangle(cornerRadius: min(width, height) * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The library remains a device-management surface; choosing a device opens
/// the existing overview without starting it or opening its player.
struct AllDevicesView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var appWindows: AvoAppWindows
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme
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
    @State private var hoveredDeviceID: String?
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
        let term = engineQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.devices.filter {
            term.isEmpty || model.engineDisplayName($0).localizedCaseInsensitiveContains(term) || $0.id.localizedCaseInsensitiveContains(term)
        }
    }

    private var deviceSummary: String {
        let total = model.devices.count
        let visible = visibleDevices.count
        return t("匹配 \(visible) / 共 \(total) 台", "\(visible) of \(total) engines match")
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
                        newDeviceButton
                            .buttonStyle(WbPillButtonStyle(prominent: model.isEmptyDeviceLibrary))
                    }
                }
            }
            if !model.devices.isEmpty || budgetWarning != nil {
                overviewBar
                    .padding(.horizontal, 24)
                    .padding(.top, showsTitlebar ? 6 : 12)
                    .padding(.bottom, 6)
            }
            engineContent
            if selecting || !selectedDevices.isEmpty || batch.running {
                WbDivider()
                footer
            }
        }
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: model.engineMultiSelectionRequest) { _, _ in selecting = true }
        .sheet(isPresented: $showingResources) {
            VStack(alignment: .leading, spacing: 16) {
                Text(t("资源与后台画面", "Resources & Background Display")).font(.windowHeading)
                budgetSummary
                HStack {
                    Spacer()
                    Button(t("完成", "Done")) { showingResources = false }
                        .buttonStyle(WbPillButtonStyle(prominent: true))
                        .keyboardShortcut(.cancelAction)
                }
            }.padding(24).frame(width: 680).wbWindowSurface()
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

    private var overviewBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                if engineQuery.isEmpty {
                    let total = model.devices.count
                    let running = model.devices.filter(\.running).count
                    HStack(spacing: 6) {
                        Text("\(total)").font(.system(size: 20, weight: .semibold, design: .rounded))
                        Text(t("台引擎", total == 1 ? "engine" : "engines"))
                        Circle().fill(running > 0 ? WbColor.positive : WbColor.textTertiary)
                            .frame(width: 6, height: 6).padding(.leading, 6)
                        Text(t("\(running) 台运行中", "\(running) running"))
                    }
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .fixedSize().accessibilityElement(children: .combine)
                } else {
                    Text(deviceSummary).font(.callout.weight(.medium)).fixedSize()
                }
                if budget != nil || budgetLoading || budgetWarning != nil {
                    Divider().frame(height: 18).padding(.horizontal, 4)
                    budgetOverviewChip.accessibilityIdentifier("device-memory-budget")
                }
                Spacer(minLength: 0)
                viewModeSwitch
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selecting.toggle()
                        if !selecting {
                            selectedDevices.removeAll()
                            selectionAnchor = nil
                        }
                    }
                } label: {
                    Label(selecting ? t("完成选择", "Done") : t("多选", "Select"),
                          systemImage: selecting ? "checkmark.circle.fill" : "checklist")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(selecting ? WbColor.accentOnAccent : WbColor.textPrimary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            selecting ? AnyShapeStyle(WbColor.accent)
                                : WbControlChrome.fill(blur: blur.isEnabled, colorScheme: colorScheme),
                            in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
                                .strokeBorder(selecting ? Color.clear : WbControlChrome.border(blur: blur.isEnabled, colorScheme: colorScheme), lineWidth: 0.5)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: WbRadius.md))
                }
                .buttonStyle(.plain)
                .disabled(model.devices.isEmpty)
                Menu {
                    Section(t("资源", "Resources")) {
                        Button(t("内存预算与后台画面…", "Memory Budget & Background Display…")) { showingResources = true }
                    }
                    Section(t("工具", "Tools")) {
                        Button(t("小组件", "Widgets")) { showAndroidWidgets = true }
                        Button(t("排列窗口", "Arrange windows")) { model.arrangePlayerWindows() }
                            .disabled(!model.hasPlayers && !appWindows.hasWindows)
                        Button(t("系统状态…", "System Status…")) { model.openSystemStatus() }
                    }
                } label: {
                    Label(t("管理工具", "Management Tools"), systemImage: "wrench.and.screwdriver")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(WbColor.textPrimary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            WbControlChrome.fill(blur: blur.isEnabled, colorScheme: colorScheme),
                            in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
                                .strokeBorder(WbControlChrome.border(blur: blur.isEnabled, colorScheme: colorScheme), lineWidth: 0.5)
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .tint(WbColor.textPrimary)
                .fixedSize()
            }
            if let budgetWarning {
                HStack(spacing: 10) {
                    Label(budgetWarning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(WbColor.warning)
                    Spacer()
                    Button(t("调整预算", "Edit Budget")) { model.settingsCategory = 2; model.present(.settings) }
                        .buttonStyle(WbPillButtonStyle()).controlSize(.small)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(WbColor.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: WbRadius.md))
            }
        }
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var budgetOverviewChip: some View {
        Button { showingResources = true } label: {
            HStack(spacing: 7) {
                Image(systemName: "memorychip")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(WbColor.textSecondary)
                if let budget {
                    if budget.budget_percent == 0 {
                        Text(budget.used_mb > 0
                             ? t("内存未限制 · 已配置 ", "Unlimited · configured ") + DeviceBudget.gigabytes(budget.used_mb)
                             : t("内存预算：不限制", "Memory budget: Unlimited"))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(WbColor.textSecondary)
                    } else {
                        AvoSlimProgressBar(value: budget.fraction,
                                           fillColor: budget.used_mb > budget.budget_mb ? WbColor.warning : WbColor.accent)
                            .frame(minWidth: 36, idealWidth: 78, maxWidth: 78)
                        Text("\(DeviceBudget.gigabytes(budget.used_mb)) / \(DeviceBudget.gigabytes(budget.budget_mb))")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(budget.used_mb > budget.budget_mb ? WbColor.warning : WbColor.textSecondary)
                    }
                } else if budgetLoading {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(t("查看内存预算与后台画面设置", "View memory budget and background display settings"))
    }

    private var viewModeSwitch: some View {
        let shape = RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
        return HStack(spacing: 2) {
            viewModeButton(grid: false, symbol: "list.bullet", label: t("列表视图", "List view"))
            viewModeButton(grid: true, symbol: "square.grid.2x2", label: t("卡片视图", "Grid view"))
        }
        .padding(2)
        .frame(height: 26)
        .background(
            WbControlChrome.fill(blur: blur.isEnabled, colorScheme: colorScheme),
            in: shape
        )
        .overlay(
            shape.strokeBorder(WbControlChrome.border(blur: blur.isEnabled, colorScheme: colorScheme), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private func viewModeButton(grid: Bool, symbol: String, label: String) -> some View {
        let active = model.gridView == grid
        return Button {
            withAnimation(.easeInOut(duration: 0.16)) { model.gridView = grid }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(active ? WbColor.accentOnAccent : WbColor.textSecondary)
                .frame(width: 28, height: 22)
                .background(active ? AnyShapeStyle(WbColor.accent) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var engineContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if visibleDevices.isEmpty {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    if model.gridView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 320, maximum: 460), spacing: 14, alignment: .top)], spacing: 14) {
                            ForEach(visibleDevices) { device in deviceCard(device) }
                        }
                        .padding(.vertical, 4)
                    } else {
                        LazyVStack(spacing: 12) {
                            ForEach(visibleDevices) { device in deviceRow(device) }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 6).padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .wbWindowSurface(ignoreSafeArea: false)
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if model.isEmptyDeviceLibrary {
            VStack(spacing: 14) {
                Image(systemName: "cpu")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(WbColor.accentText)
                    .frame(width: 64, height: 64)
                    .background(
                        blur.isEnabled ? AnyShapeStyle(Color.primary.opacity(0.07)) : AnyShapeStyle(WbColor.accentContainer),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                VStack(spacing: 5) {
                    Text(t("还没有引擎", "No engines yet"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WbColor.textPrimary)
                    Text(t("创建一台 Android 引擎即可安装应用、配置按键或同步多开。",
                           "Create an Android engine to install apps, configure keymaps, or run multi-instance sync."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(WbColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                newDeviceButton
                    .buttonStyle(WbPillButtonStyle(prominent: true))
                    .padding(.top, 4)
            }
            .padding(28)
            .frame(maxWidth: 420)
            .modifier(WbCardMaterial(radius: 16))
        } else if model.devices.isEmpty {
            VStack(spacing: 10) {
                if !model.deviceListLoading, model.deviceListError != nil || model.connectionNeedsRetry {
                    Text(t("无法读取引擎列表", "Could Not Load Engines")).foregroundStyle(.secondary)
                    Button(t("重新读取引擎", "Retry Loading Engines"), action: model.retryDeviceList)
                        .buttonStyle(WbPillButtonStyle())
                } else {
                    ProgressView(t("正在读取引擎…", "Loading engines…")).controlSize(.small)
                }
            }
        } else {
            VStack(spacing: 10) {
                Text(t("没有匹配的引擎", "No matching engines")).foregroundStyle(.secondary)
                Button(t("清除搜索", "Clear Search")) { engineQuery = "" }
                    .buttonStyle(WbPillButtonStyle())
            }
        }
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
        HStack(spacing: 12) {
            batchControls
            Button(t("完成", "Done")) {
                selecting = false
                selectedDevices.removeAll()
                selectionAnchor = nil
            }
            .buttonStyle(WbPillButtonStyle())
            .disabled(batch.running)
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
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
                        AvoSlimProgressBar(value: budget.fraction,
                                           fillColor: budget.used_mb > budget.budget_mb ? WbColor.warning : WbColor.accent)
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
                Button { showBudgetInfo.toggle() } label: {
                    Image(systemName: "info.circle")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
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
        engineSurface(device, grid: false) {
            HStack(spacing: 16) {
                if selecting { selectionControl(device) }
                deviceLink(device, size: 44)
                VStack(alignment: .leading, spacing: 5) {
                    statusBadge(device)
                    telemetryLabel(device)
                }.frame(width: 164, alignment: .leading)
                deviceActionCluster(device, grid: false)
            }
        }
    }

    private func deviceCard(_ device: Device) -> some View {
        engineSurface(device, grid: true) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    if selecting { selectionControl(device) }
                    deviceLink(device, size: 48)
                    moreActions(device)
                }
                HStack(spacing: 8) {
                    statusBadge(device)
                    Spacer(minLength: 0)
                    telemetryLabel(device)
                }
                WbDivider()
                deviceActionCluster(device, grid: true)
            }
        }
    }

    @ViewBuilder private func telemetryLabel(_ device: Device) -> some View {
        if let usage = telemetryText(for: device) {
            Text(usage).font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(WbColor.textSecondary).lineLimit(1).help(usage)
        }
    }

    private func engineSurface<Content: View>(_ device: Device, grid: Bool, @ViewBuilder content: () -> Content) -> some View {
        let hovered = hoveredDeviceID == device.id
        let selected = selectedDevices.contains(device.id)
        let radius: CGFloat = grid ? 16 : 13
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            content()
            BatchResultLine(batch: model.batchOperations, id: device.id, language: model.language)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, grid ? 17 : 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(EngineCardMaterial(radius: radius, selected: selected, hovered: hovered))
        .contentShape(shape)
        .onHover { inside in
            if inside { hoveredDeviceID = device.id }
            else if hoveredDeviceID == device.id { hoveredDeviceID = nil }
        }
        .onTapGesture { if selecting { activate(device) } }
        .contextMenu { engineContextMenu(for: device) }
    }

    private func deviceLink(_ device: Device, size: CGFloat) -> some View {
        Button { activate(device) } label: {
            HStack(spacing: 12) {
                DevicePreview(model: model, device: device, width: size, height: size)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(model.engineDisplayName(device))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WbColor.textPrimary)
                            .lineLimit(1)
                        if device.root.mode != "none" {
                            Text(device.root.mode == "magisk" ? t("Root", "Root") : "Shell")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(WbColor.root)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(WbColor.root.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(specLine(for: device))
                        .font(.system(size: 12))
                        .foregroundStyle(WbColor.textSecondary)
                        .lineLimit(1)
                        .help(specLine(for: device))
                    let recordings = appWindows.recordingApps(device: device.id)
                    if !recordings.isEmpty || model.recording.contains(device.id) {
                        let source = recordings.isEmpty ? t("引擎画面", "Engine") : recordings.joined(separator: ", ")
                        Label(t("录屏中 · ", "Recording · ") + source, systemImage: "record.circle.fill")
                            .font(.caption).foregroundStyle(WbColor.negative).lineLimit(1).help(source)
                    }
                    if let app = model.appSearchMatches[device.id] {
                        Text(t("匹配应用：\(app)", "Matching app: \(app)"))
                            .font(.caption).foregroundStyle(WbColor.accentText).lineLimit(1)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(t("点击查看引擎详情：\(model.engineDisplayName(device))", "Inspect engine: \(model.engineDisplayName(device))"))
        .accessibilityLabel(t("查看引擎：\(model.engineDisplayName(device))", "View engine: \(model.engineDisplayName(device))"))
        .accessibilityValue(device.statusText(language: model.language) + " · " + device.androidVersionShort)
    }

    private func specLine(for device: Device) -> String {
        var parts = [device.androidVersionShort]
        for candidate in [device.imageLabel, device.profileLabel] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.caseInsensitiveCompare("cuttlefish") != .orderedSame,
                  !parts.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
                continue
            }
            parts.append(trimmed)
        }
        return parts.joined(separator: " · ")
    }

    private func telemetryText(for device: Device) -> String? {
        guard let usage = budget?.devices.first(where: { $0.id == device.id }) else { return nil }
        if device.running {
            let cpu = usage.cpu_percent.map { "CPU \($0)%" }
            let mem = usage.measured_mb.map { t("内存 ", "RAM ") + DeviceBudget.gigabytes($0) }
                ?? (t("配置 ", "Config ") + DeviceBudget.gigabytes(usage.expected_mb))
            return [cpu, mem].compactMap { $0 }.joined(separator: " · ")
        }
        return t("配置内存 ", "Configured ") + DeviceBudget.gigabytes(usage.expected_mb)
    }

    private func statusColor(for device: Device) -> Color {
        if device.status.state == "crashed" { return WbColor.negative }
        if device.paused == true { return WbColor.warning }
        if device.running { return WbColor.positive }
        if device.stopped { return WbColor.textTertiary }
        return WbColor.accent
    }

    private func statusBadge(_ device: Device) -> some View {
        let tone = statusColor(for: device)
        return HStack(spacing: 6) {
            if device.status.state == "crashed" {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
            } else if device.paused == true {
                Image(systemName: "pause.fill").font(.system(size: 10))
            } else {
                Circle().fill(tone).frame(width: 6, height: 6)
            }
            Text(device.statusText(language: model.language))
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(device.status.state == "stopped" ? WbColor.textSecondary : tone)
        .padding(.horizontal, 9).frame(height: 22)
        .background(tone.opacity(0.11), in: Capsule())
        .fixedSize()
    }

    private func moreActions(_ device: Device) -> some View {
        EngineActionsButton(model: model, device: device)
            .frame(width: 30, height: 30)
    }

    private func deviceActionCluster(_ device: Device, grid: Bool) -> some View {
        HStack(spacing: grid ? 8 : 12) {
            EnginePrimaryAction(model: model, device: device)
                .fixedSize()
                .frame(minWidth: grid ? nil : (model.language == 1 ? 110 : 138), alignment: .leading)
            if grid { Spacer(minLength: 0) }
            HStack(spacing: 2) {
                deviceToolbox(device)
                deviceSettings(device)
                if !grid { moreActions(device) }
            }
            .padding(2)
            .background(Color.primary.opacity(colorScheme == .dark ? 0.035 : 0.028),
                        in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous))
            if device.running { deviceQuickStop(device) }
            else if !grid { Color.clear.frame(width: 30, height: 30) }
        }
    }

    private func deviceQuickStop(_ device: Device) -> some View {
        Button { model.stop(device.id) } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WbColor.negative)
                .frame(width: 30, height: 30)
                .background(WbColor.negative.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: WbRadius.sm, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: WbRadius.sm))
        }
        .buttonStyle(.plain)
        .help(t("停止引擎", "Stop engine"))
        .accessibilityLabel(t("停止引擎：", "Stop engine: ") + model.engineDisplayName(device))
        .disabled(model.busy.contains(device.id))
    }

    private func deviceToolbox(_ device: Device) -> some View {
        Button {
            model.openAdvanced(device.id, name: model.engineDisplayName(device), relativeTo: model.engineManagementWindow?.window)
        } label: {
            Image(systemName: WbIcon.advancedTools)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WbColor.textSecondary)
                .frame(width: 30, height: 30)
                .contentShape(RoundedRectangle(cornerRadius: WbRadius.sm))
        }
        .buttonStyle(.plain)
        .help(t("工具箱", "Toolbox"))
        .accessibilityLabel(t("工具箱：", "Toolbox: ") + model.engineDisplayName(device))
    }

    private func deviceSettings(_ device: Device) -> some View {
        Button {
            model.presentDeviceSettings(device.id, relativeTo: model.engineManagementWindow?.window)
        } label: {
            Image(systemName: WbIcon.settings)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WbColor.textSecondary)
                .frame(width: 30, height: 30)
                .contentShape(RoundedRectangle(cornerRadius: WbRadius.sm))
        }
        .buttonStyle(.plain)
        .help(t("引擎配置", "Engine settings"))
        .accessibilityLabel(t("引擎配置：", "Engine settings: ") + model.engineDisplayName(device))
        .disabled(model.busy.contains(device.id) || model.directEditLoadingID != nil)
    }

    @ViewBuilder
    private func engineContextMenu(for device: Device) -> some View {
        if device.stopped {
            Button(t("启动并打开", "Start & Open")) { model.startAndOpenDevice(device.id) }
                .disabled(model.busy.contains(device.id))
            Button(t("后台启动", "Start in Background")) { model.start(device.id) }
                .disabled(model.busy.contains(device.id))
        } else if device.running {
            Button(t("打开窗口", "Open Window")) { model.focusOrOpenDeviceWindow(device.id) }
            Button(t("停止", "Stop")) { model.stop(device.id) }
                .disabled(model.busy.contains(device.id))
        }
        Divider()
        Button(t("查看引擎详情", "Inspect Engine")) { model.select(device.id) }
        Button(t("工具箱…", "Toolbox…")) {
            model.openAdvanced(device.id, name: model.engineDisplayName(device), relativeTo: model.engineManagementWindow?.window)
        }
        Button(t("引擎配置…", "Engine settings…")) {
            model.presentDeviceSettings(device.id, relativeTo: model.engineManagementWindow?.window)
        }.disabled(model.busy.contains(device.id) || model.directEditLoadingID != nil)
        if device.running {
            Button(t("自动化流程…", "Automation Workflows…")) { model.openFlowEditor(initialDevices: [device.id]) }
            Button(t("系统状态…", "System Status…")) { model.openSystemStatus(device: device.id) }
            Button(t("重启", "Restart")) { model.restart(device.id) }
                .disabled(model.busy.contains(device.id))
        }
        Divider()
        Button(t("克隆引擎", "Clone engine")) { model.beginBatch(.clone, ids: [device.id]) }
            .disabled(!device.stopped || model.busy.contains(device.id) || batch.running)
        Button(t("删除引擎…", "Delete engine…"), role: .destructive) {
            model.requestDeletion(device.id, relativeTo: model.engineManagementWindow?.window)
        }.disabled(!device.stopped || model.busy.contains(device.id))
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
                if stoppedIDs.isEmpty && !batch.running {
                    Button(t("自动化", "Workflows")) { model.openFlowEditor(initialDevices: runningIDs) }
                        .disabled(runningIDs.isEmpty)
                        .help(t("在流程编辑器中选中运行中的引擎", "Select running engines in the editor"))
                    Button(t("同步器", "Synchronizer")) {
                        model.openSyncPanel(preselect: available.filter(\.running).map(\.id))
                    }.disabled(runningIDs.count < 2)
                        .help(t("选择至少两台运行中的引擎，再确认主控", "Select at least two running engines and confirm the leader"))
                }
                Menu(t("批量操作", "Batch actions")) {
                    if !stoppedIDs.isEmpty {
                        Button(actionTitle(t("自动化…", "Workflows…"), eligible: runningIDs, empty: t("需要运行中的引擎", "Requires running engines"))) {
                            model.openFlowEditor(initialDevices: runningIDs)
                        }.disabled(runningIDs.isEmpty || batch.running)
                        Button(actionTitle(t("同步器…", "Synchronizer…"), eligible: runningIDs, empty: t("需要两台运行中的引擎", "Requires two running engines"))) {
                            model.openSyncPanel(preselect: available.filter(\.running).map(\.id))
                        }.disabled(runningIDs.count < 2 || batch.running)
                        Divider()
                    }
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
                    if let fraction {
                        AvoSlimProgressBar(value: min(1, max(0, fraction))).frame(width: 70)
                    } else { ProgressView().controlSize(.mini) }
                    Text(message.isEmpty ? t("进行中", "Running") : OperationMessages.progress(message, language: language)).lineLimit(2)
                case .succeeded:
                    Label(t("完成", "Completed"), systemImage: "checkmark.circle").foregroundStyle(.green)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).lineLimit(3)
                    if !batch.running { Button(t("重试", "Retry")) { batch.retry(id) }.buttonStyle(WbPillButtonStyle()).controlSize(.small) }
                case .cancelled:
                    Text(t("已取消", "Cancelled")).foregroundStyle(.secondary)
                    if !batch.running { Button(t("重试", "Retry")) { batch.retry(id) }.buttonStyle(WbPillButtonStyle()).controlSize(.small) }
                }
                Spacer(minLength: 0)
            }.font(.caption)
        }
    }
}
