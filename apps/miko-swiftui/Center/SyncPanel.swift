// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI

/// Owns the non-modal Synchronizer window for the app.
final class SyncPanelCoordinator: ObservableObject {
    private var controller: SyncPanelWindowController?

    var isVisible: Bool { controller?.window?.isVisible == true }
    var window: NSWindow? { controller?.window }

    func present(model: CenterModel, preselect: [String] = [], app: AndroidApp? = nil) {
        if let controller {
            controller.applyPreselection(preselect, app: app)
            controller.show()
            return
        }
        let controller = SyncPanelWindowController(model: model, preselect: preselect, app: app)
        self.controller = controller
        controller.show()
    }

    func close() {
        controller?.close()
        controller = nil
    }
}

final class SyncPanelState: ObservableObject {
    enum AppAvailability: Equatable { case checking, installed, missing, failed(String) }
    @Published var selectedIDs: Set<String> = []
    @Published var leaderID: String?
    @Published var options: SyncOptionsModel = SyncOptionsModel()
    @Published var contextApp: AndroidApp?
    @Published var appAvailability: [String: AppAvailability] = [:]

    func seed(from devices: [Device], session: SyncSessionModel?, preselect: [String]) {
        if let session {
            let nextIDs = Set([session.leader] + session.followers.map(\.device))
            if leaderID != session.leader { leaderID = session.leader }
            if selectedIDs != nextIDs { selectedIDs = nextIDs }
            if options != session.options { options = session.options }
            return
        }
        let runningIDs = Set(devices.filter(\.running).map(\.id))
        if !preselect.isEmpty {
            let valid = preselect.filter { runningIDs.contains($0) }
            if !valid.isEmpty {
                selectedIDs = Set(valid)
                leaderID = valid.first
                return
            }
        }
        selectedIDs = selectedIDs.intersection(runningIDs)
        if let current = leaderID, !selectedIDs.contains(current) {
            leaderID = nil
        }
        if leaderID == nil {
            leaderID = devices.first(where: { $0.running && selectedIDs.contains($0.id) })?.id
        }
    }

    func setContext(_ app: AndroidApp?, model: CenterModel) {
        contextApp = app
        appAvailability.removeAll()
        refreshApps(model: model)
    }

    func refreshApps(model: CenterModel) {
        guard let app = contextApp else { return }
        for device in model.devices where device.running && appAvailability[device.id] == nil {
            let id = device.id
            appAvailability[id] = .checking
            func loadApps() {
                model.call("app.list", ["device": id]) { [weak self, weak model] result in
                guard let self, let model, self.contextApp?.package == app.package else { return }
                do {
                    let list = try model.decode(result.get(), as: AppList.self)
                    model.rememberApps(list.apps, device: id)
                    self.appAvailability[id] = list.apps.contains(where: { $0.package == app.package }) ? .installed : .missing
                } catch { self.appAvailability[id] = .failed(model.readable(error)) }
                }
            }
            if device.paused == true {
                model.call("avo.status", ["device": id, "hold_active": true]) { [weak self, weak model] result in
                    guard let self, let model, self.contextApp?.package == app.package else { return }
                    switch result {
                    case .success: loadApps()
                    case .failure(let error): self.appAvailability[id] = .failed(model.readable(error))
                    }
                }
            } else { loadApps() }
        }
    }

    func retryAppCheck(_ id: String, model: CenterModel) {
        appAvailability.removeValue(forKey: id)
        refreshApps(model: model)
    }
}

/// Uses the same frosted-glass window chrome as `PlayerScriptsWindowController`.
final class SyncPanelWindowController: NSWindowController, NSWindowDelegate {
    private let model: CenterModel
    private let panelState = SyncPanelState()
    private var languageCancellable: AnyCancellable?
    private var appearanceCancellable: AnyCancellable?

    init(model: CenterModel, preselect: [String] = [], app: AndroidApp? = nil) {
        self.model = model
        panelState.seed(from: model.devices, session: model.syncHub.session, preselect: preselect)
        panelState.setContext(app, model: model)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = t("同步器", "Synchronizer", model.language)
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 460, height: 400)
        window.isReleasedWhenClosed = false
        window.appearance = model.windowAppearance
        window.tabbingMode = .disallowed
        window.configureWorkspaceHeader(identifier: "miko.synchronizer")
        super.init(window: window)
        window.delegate = self

        let hosting = NSHostingView(
            rootView: SyncPanelView(model: model, hub: model.syncHub, state: panelState, appWindows: model.avoAppWindows)
        )
        window.installFrostedContent(hosting)

        languageCancellable = model.$language.sink { [weak self] language in
            self?.window?.title = t("同步器", "Synchronizer", language)
        }
        appearanceCancellable = model.$appearance.removeDuplicates().sink { [weak window] mode in
            window?.appearance = CenterModel.appearanceOverride(for: mode)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyPreselection(_ preselect: [String], app: AndroidApp?) {
        panelState.seed(from: model.devices, session: model.syncHub.session, preselect: preselect)
        if app != nil || model.syncHub.session == nil { panelState.setContext(app, model: model) }
    }

    func show() {
        panelState.seed(from: model.devices, session: model.syncHub.session, preselect: [])
        model.refreshSyncStatus()
        model.presentWorkspaceWindow(window)
    }

    func windowWillClose(_ notification: Notification) {
        model.syncActivationPolicy(closing: window)
    }
}

struct SyncPanelView: View {
    @State private var avoForwarded = 0
    private let counterTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @ObservedObject var model: CenterModel
    @ObservedObject var hub: SyncHub
    @ObservedObject var state: SyncPanelState
    @ObservedObject var appWindows: AvoAppWindows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(model: CenterModel, hub: SyncHub, state: SyncPanelState, appWindows: AvoAppWindows? = nil) {
        self.model = model
        self.hub = hub
        self.state = state
        self.appWindows = appWindows ?? model.avoAppWindows
    }

    private var language: Int { model.language }
    private var runningDevices: [Device] { model.devices.filter(\.running) }
    private var activeSession: SyncSessionModel? { hub.session }
    private var isSyncing: Bool { activeSession != nil }

    private var leaderDisplay: SyncDisplaySize? {
        guard let leader = state.leaderID else { return nil }
        if let d = activeSession?.leader_display, activeSession?.leader == leader {
            return d
        }
        return displaySize(for: leader)
    }

    private func displaySize(for deviceID: String) -> SyncDisplaySize? {
        if let hw = model.cardHardware[deviceID], let w = Int(hw.width), let h = Int(hw.height), w > 0, h > 0 {
            return SyncDisplaySize(width: w, height: h)
        }
        return nil
    }

    private var validationError: String? {
        guard !isSyncing else { return nil }
        let selectedRunning = runningDevices.filter { state.selectedIDs.contains($0.id) }
        if selectedRunning.count < 2 {
            return t("请至少选择两个运行中的引擎", "Select at least two running engines", language)
        }
        guard let leader = state.leaderID, selectedRunning.contains(where: { $0.id == leader }) else {
            return t("请选择一个主控引擎", "Choose a leader engine", language)
        }
        if state.contextApp != nil {
            for device in selectedRunning {
                let name = model.engineDisplayName(device)
                switch state.appAvailability[device.id] {
                case .installed: break
                case .missing: return t("\(name) 未安装此应用", "\(name) does not have this app", language)
                case .failed: return t("无法检查 \(name) 的应用，请重试", "Could not check apps on \(name); retry", language)
                case .checking, .none: return t("正在检查所选引擎的应用…", "Checking apps on selected engines…", language)
                }
            }
        }
        return nil
    }

    @State private var optionsExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceTitlebar {
                WbWindowHeader(title: t("同步器", "Synchronizer", language)) { syncStatus }
            }
            header
                .padding(.horizontal, 22).padding(.vertical, 16)
            if runningDevices.isEmpty {
                deviceSection.frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(t("运行中的引擎", "Running Engines", language))
                                .font(.subheadline.weight(.semibold))
                            deviceSection
                        }
                        if runningDevices.count >= 2 || isSyncing {
                            DisclosureGroup(isExpanded: $optionsExpanded) {
                                optionsSection.padding(.top, 8)
                            } label: {
                                Text(t("同步选项", "Sync Options", language)).font(.subheadline.weight(.semibold))
                            }
                        }
                    }
                    .padding(.horizontal, 22).padding(.vertical, 16)
                }
                .frame(maxHeight: .infinity)
            }
            Divider()
            actionRow.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
        .tint(WbColor.accent)
        .onChange(of: model.devices) { _ in
            state.seed(from: model.devices, session: hub.session, preselect: [])
            state.refreshApps(model: model)
        }
        .onChange(of: hub.session) { session in
            state.seed(from: model.devices, session: session, preselect: [])
        }
        .onChange(of: activeSession?.id) { _ in avoForwarded = 0 }
        .onReceive(counterTimer) { _ in
            guard !model.usesCenterFixture, model.syncPanel.isVisible, let id = activeSession?.id else { return }
            model.sendCenterRequest("avo.sync_status", [:], onProgress: nil, readTimeout: nil) { result in
                guard hub.session?.id == id, case .success(let value) = result,
                      let status = value as? [String: Any], status["leader"] as? String == id else { return }
                avoForwarded = status["forwarded"] as? Int ?? 0
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(t("主控引擎的操作将实时同步到已选跟随引擎",
                   "Actions on the leader mirror to selected follower engines in real time",
                   language))
                .font(.system(size: 12))
                .foregroundStyle(WbColor.textSecondary)
            if let app = state.contextApp {
                Text(t("当前应用：\(app.name)", "Current app: \(app.name)", language))
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(WbColor.textSecondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var syncStatus: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(isSyncing ? WbColor.positive : WbColor.textTertiary)
                .frame(width: 7, height: 7)
            Text(isSyncing
                 ? String(format: t("同步中 · %d 台", "Syncing · %d", language), activeSession?.memberCount ?? 0)
                 : t("未开启", "Idle", language))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSyncing ? WbColor.textPrimary : WbColor.textSecondary)
        }
    }

    @ViewBuilder
    private var deviceSection: some View {
        if runningDevices.isEmpty {
            VStack(spacing: WbSpace.sm) {
                Image(systemName: "rectangle.on.rectangle.slash")
                    .font(.system(size: 24))
                    .foregroundStyle(WbColor.textTertiary)
                Text(t("没有运行中的引擎", "No running engines", language))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WbColor.textPrimary)
                Text(t("请先启动至少两个引擎再开启同步。", "Start at least two engines before starting sync.", language))
                    .font(.system(size: 12))
                    .foregroundStyle(WbColor.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 150)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(runningDevices) { device in
                    deviceRow(device)
                }
            }

        }
    }

    private func deviceRow(_ device: Device) -> some View {
        let isMember: Bool = {
            if let session = activeSession {
                return session.leader == device.id || session.followers.contains(where: { $0.device == device.id })
            }
            return state.selectedIDs.contains(device.id)
        }()
        let isLeader: Bool = {
            if let session = activeSession { return session.leader == device.id }
            return state.leaderID == device.id && isMember
        }()
        let followerModel = activeSession?.followers.first(where: { $0.device == device.id })
        let size = displaySize(for: device.id)
        let hasMismatch: Bool = {
            guard !isLeader, isMember, let l = leaderDisplay, let f = followerModel?.display ?? size else { return false }
            return l.differsSignificantly(from: f)
        }()

        return SyncDeviceRow(
            device: device,
            name: model.engineDisplayName(device),
            language: language,
            isMember: isMember,
            isLeader: isLeader,
            isSyncing: isSyncing,
            followerStatus: followerModel?.status,
            appStatus: appStatus(device: device, isMember: isMember, isLeader: isLeader),
            onRetry: retryAction(device: device, isMember: isMember, isLeader: isLeader),
            onOpenWindow: openWindowAction(device: device, isMember: isMember, isLeader: isLeader),
            resolutionText: size.map { "\($0.width)×\($0.height)" },
            hasMismatch: hasMismatch,
            onToggleMember: { toggleMember(device.id, currentlyMember: isMember) },
            onSetLeader: { promoteLeader(device.id, currentlyMember: isMember) }
        )
    }

    private func appStatus(device: Device, isMember: Bool, isLeader: Bool) -> String? {
        guard let app = state.contextApp else { return nil }
        if isSyncing && isLeader && !appWindows.hasWindow(device: device.id, package: app.package) {
            return t("主控窗口已关闭", "Leader window closed", language)
        }
        if isSyncing && isMember && !isLeader {
            if appWindows.hasWindow(device: device.id, package: app.package) {
                return t("跟随中", "Following", language)
            }
            switch appWindows.followerStates[AvoAppWindowKey(device: device.id, package: app.package)] {
            case .ready: return t("跟随中", "Following", language)
            case .opening: return t("正在打开应用…", "Opening app…", language)
            case .missing: return t("未安装此应用", "App not installed", language)
            case .closed: return t("窗口已关闭，等待恢复", "Window closed; waiting to resume", language)
            case .failed(let message): return t("打开失败：\(message)", "Open failed: \(message)", language)
            case .none: return t("等待打开应用", "Waiting to open app", language)
            }
        }
        switch state.appAvailability[device.id] {
        case .installed: return t("已安装此应用", "App installed", language)
        case .missing: return t("未安装此应用", "App not installed", language)
        case .failed(let message): return t("检查失败：\(message)", "Check failed: \(message)", language)
        case .checking, .none: return t("正在检查应用…", "Checking app…", language)
        }
    }

    private func openWindowAction(device: Device, isMember: Bool, isLeader: Bool) -> (() -> Void)? {
        guard isSyncing, isMember, !isLeader, let app = state.contextApp,
              !appWindows.hasWindow(device: device.id, package: app.package) else { return nil }
        return { model.openSeparateAppWindow(app, device: device.id) }
    }

    private func retryAction(device: Device, isMember: Bool, isLeader: Bool) -> (() -> Void)? {
        guard let app = state.contextApp else { return nil }
        if isSyncing && isLeader && !appWindows.hasWindow(device: device.id, package: app.package) {
            return { model.openSeparateAppWindow(app, device: device.id) }
        }
        if isSyncing && isMember && !isLeader {
            if appWindows.hasWindow(device: device.id, package: app.package) { return nil }
            switch appWindows.followerStates[AvoAppWindowKey(device: device.id, package: app.package)] {
            case .closed, .failed, .missing:
                return { appWindows.retryFollower(app, device: device.id) }
            default: return nil
            }
        }
        switch state.appAvailability[device.id] {
        case .failed, .missing: return { state.retryAppCheck(device.id, model: model) }
        default: break
        }
        return nil
    }

    private var optionsSection: some View {
        VStack(spacing: 0) {
            HStack {
                Text(t("坐标适配", "Coordinate mapping", language))
                Spacer()
                Picker("", selection: adaptationBinding) {
                    Text(t("拉伸匹配", "Stretch", language)).tag(SyncAdaptation.stretch)
                    Text(t("等比留黑", "Letterbox", language)).tag(SyncAdaptation.letterbox)
                }.labelsHidden().frame(width: 160)
            }.padding(12)
            Divider().opacity(0.5)
            syncOption(t("同步键盘按键", "Sync keyboard", language), optionBinding(\.sync_keyboard))
            Divider().opacity(0.5)
            syncOption(t("同步文本与粘贴", "Sync text & paste", language), optionBinding(\.sync_text))
            Divider().opacity(0.5)
            syncOption(t("同步系统功能键", "Sync tool keys", language), optionBinding(\.sync_tool_keys))
            Divider().opacity(0.5)
            syncOption(t("锁定跟随端输入", "Lock follower input", language), optionBinding(\.lock_followers))
            Divider().opacity(0.5)
            HStack {
                Text(t("同步延迟抖动", "Sync delay jitter", language))
                Spacer()
                Stepper("\((activeSession?.options ?? state.options).jitter_ms) ms", value: jitterBinding, in: 0...20)
                    .fixedSize()
            }.padding(12)
        }
        .font(.system(size: 12))
    }

    private func syncOption(_ title: String, _ value: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }.padding(12)
    }

    private var selectionSummary: String {
        let members = runningDevices.filter { state.selectedIDs.contains($0.id) }
        guard let leader = members.first(where: { $0.id == state.leaderID }) else { return "" }
        let name = model.engineDisplayName(leader)
        return t("主控：\(name) · 跟随 \(members.count - 1) 台", "Leader: \(name) · Followers: \(members.count - 1)", language)
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            if isSyncing {
                sessionStatistics
            } else if runningDevices.count == 1 {
                Text(t("再启动一个引擎即可同步。", "Start a second engine to sync.", language))
                    .font(.caption).foregroundStyle(WbColor.textSecondary)
            } else if runningDevices.count >= 2 {
                Text(validationError ?? selectionSummary)
                    .font(.caption).foregroundStyle(WbColor.textSecondary)
                    .lineLimit(2).help(validationError ?? selectionSummary)
            }
            Spacer(minLength: 8)
            Button(t("关闭", "Close", language)) { model.syncPanel.close() }
                .keyboardShortcut(.cancelAction)
            if !isSyncing && runningDevices.count < 2 {
                let candidates = model.devices.filter { $0.stopped && !model.busy.contains($0.id) }
                if !candidates.isEmpty {
                    Menu(t("启动并加入", "Start and Select", language)) {
                        ForEach(candidates) { engine in
                            Button(model.engineDisplayName(engine)) {
                                model.start(engine.id, batchCompletion: { result in
                                    switch result {
                                    case .success: state.selectedIDs.insert(engine.id)
                                    case .failure(let error): model.showError(error)
                                    }
                                })
                            }
                        }
                    }
                }
                Button(t("管理引擎", "Manage Engines", language)) { model.showAllDevices() }
            } else {
                Button(role: isSyncing ? .destructive : nil, action: primaryAction) {
                    Label(isSyncing ? t("停止同步", "Stop sync", language) : t("开始同步", "Start sync", language),
                          systemImage: isSyncing ? "stop.fill" : "rectangle.on.rectangle")
                }
                .buttonStyle(WbPillButtonStyle(prominent: true))
                .disabled(!isSyncing && validationError != nil)
            }
        }
    }

    @ViewBuilder private var sessionStatistics: some View {
        if let session = activeSession {
            Group {
                if model.usesCenterFixture {
                    Text(String(format: t("%d 个引擎 · %d 次事件 · 平均 %d ms",
                              "%d engines · %d events · %d ms avg", language),
                                session.memberCount, hub.totalEventsRelayed, hub.averageLatencyMs))
                } else {
                    Text(String(format: t("%d 个引擎 · %d 次事件", "%d engines · %d events", language),
                                session.memberCount, avoForwarded))
                }
            }.font(.caption.monospacedDigit()).foregroundStyle(WbColor.textSecondary)
        }
    }

    private var jitterBinding: Binding<Int> {
        Binding(
            get: { (activeSession?.options ?? state.options).jitter_ms },
            set: { value in
                var next = activeSession?.options ?? state.options
                next.jitter_ms = value
                state.options = next
                if isSyncing { model.setSyncOptions(next) }
            }
        )
    }

    private var adaptationBinding: Binding<SyncAdaptation> {
        Binding(
            get: { activeSession?.options.adaptation ?? state.options.adaptation },
            set: { value in
                var next = activeSession?.options ?? state.options
                next.adaptation = value
                state.options = next
                if isSyncing { model.setSyncOptions(next) }
            }
        )
    }

    private func optionBinding(_ keyPath: WritableKeyPath<SyncOptionsModel, Bool>) -> Binding<Bool> {
        Binding(
            get: { (activeSession?.options ?? state.options)[keyPath: keyPath] },
            set: { value in
                var next = activeSession?.options ?? state.options
                next[keyPath: keyPath] = value
                state.options = next
                if isSyncing { model.setSyncOptions(next) }
            }
        )
    }

    private func toggleMember(_ id: String, currentlyMember: Bool) {
        if isSyncing {
            if activeSession?.leader == id { return }
            if currentlyMember {
                model.removeSyncFollower(id)
            } else {
                model.addSyncFollower(id)
            }
            return
        }
        if currentlyMember {
            state.selectedIDs.remove(id)
            if state.leaderID == id {
                state.leaderID = runningDevices.first(where: { state.selectedIDs.contains($0.id) })?.id
            }
        } else {
            state.selectedIDs.insert(id)
            if state.leaderID == nil { state.leaderID = id }
        }
    }

    private func promoteLeader(_ id: String, currentlyMember: Bool) {
        if isSyncing {
            if !currentlyMember {
                model.addSyncFollower(id) { ok in
                    if ok { model.setSyncLeader(id) }
                }
            } else {
                model.setSyncLeader(id)
            }
            return
        }
        state.selectedIDs.insert(id)
        state.leaderID = id
    }

    private func primaryAction() {
        if isSyncing {
            model.stopSync()
            return
        }
        guard let leader = state.leaderID else { return }
        let followers = runningDevices
            .map(\.id)
            .filter { state.selectedIDs.contains($0) && $0 != leader }
        guard !followers.isEmpty else { return }
        model.startSync(leader: leader, followers: followers, options: state.options)
    }
}

private struct SyncDeviceRow: View {
    let device: Device
    let name: String
    let language: Int
    let isMember: Bool
    let isLeader: Bool
    let isSyncing: Bool
    let followerStatus: SyncFollowerStatus?
    let appStatus: String?
    let onRetry: (() -> Void)?
    let onOpenWindow: (() -> Void)?
    let resolutionText: String?
    let hasMismatch: Bool
    let onToggleMember: () -> Void
    let onSetLeader: () -> Void

    @State private var hovered = false
    private var canToggle: Bool { !(isSyncing && isLeader) }

    var body: some View {
        HStack(spacing: WbSpace.sm) {
            Button(action: onToggleMember) {
                HStack(spacing: WbSpace.sm) {
                    Image(systemName: isMember ? "checkmark.square.fill" : "square")
                        .font(.system(size: 15))
                        .foregroundStyle(isMember ? WbColor.accent : WbColor.textTertiary)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(WbColor.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(name)
                            if isLeader {
                                Label(t("主控", "Leader", language), systemImage: "star.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(WbColor.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(WbColor.accent.opacity(0.14), in: Capsule())
                            }
                            if hasMismatch {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(WbColor.warning)
                                    .help(t("分辨率比例或屏幕方向与主控不一致，建议使用「等比留黑」或调整方向",
                                            "Aspect ratio or orientation differs from leader",
                                            language))
                            }
                        }
                        HStack(spacing: 6) {
                            if let resolutionText {
                                Text(resolutionText)
                            }
                            Text("\(Device.apiLabel(device.image.api))")
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(WbColor.textSecondary)
                        if let appStatus {
                            Text(appStatus).font(.system(size: 11)).foregroundStyle(WbColor.textSecondary).lineLimit(2)
                        }
                    }

                    Spacer(minLength: 8)

                    if let followerStatus, appStatus == nil {
                        statusDot(followerStatus)
                    }
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canToggle)
            .accessibilityLabel(t("选择引擎：\(name)", "Select engine: \(name)", language))
            .accessibilityValue(isMember ? t("已选择", "Selected", language) : t("未选择", "Not selected", language))
            .accessibilityAddTraits(isMember ? .isSelected : [])

            if let onRetry {
                Button(t("重试", "Retry", language), action: onRetry).buttonStyle(WbPillButtonStyle()).controlSize(.small)
            } else if let onOpenWindow {
                Button(t("显示窗口", "Show window", language), action: onOpenWindow)
                    .buttonStyle(WbPillButtonStyle())
                    .controlSize(.small)
            }

            if !isLeader {
                Button(t("设为主控", "Set as leader", language), action: onSetLeader)
                    .buttonStyle(WbPillButtonStyle())
                    .controlSize(.small)
                    .accessibilityLabel(t("将 \(name) 设为主控", "Set \(name) as leader", language))
            }
        }
        .padding(.horizontal, 4)
        .background(hovered && canToggle ? WbColor.controlHover : .clear)
        .wbDivider()
        .onHover { hovered = $0 }
        .contextMenu {
            if let onOpenWindow {
                Button(t("显示从端窗口", "Show follower window", language), action: onOpenWindow)
            }
            if !isLeader {
                Button(t("设为主控", "Set as leader", language), action: onSetLeader)
            }
            if canToggle {
                Button(isMember ? t("移出同步", "Remove from sync", language) : t("加入同步", "Add to sync", language),
                       action: onToggleMember)
            }
        }
    }

    @ViewBuilder
    private func statusDot(_ status: SyncFollowerStatus) -> some View {
        switch status {
        case .ready:
            Circle()
                .fill(WbColor.positive)
                .frame(width: 8, height: 8)
                .help(t("已同步", "Synced", language))
        case .lagging:
            Circle()
                .fill(WbColor.warning)
                .frame(width: 8, height: 8)
                .help(t("延迟较高", "Lagging", language))
        case .detached:
            Circle()
                .fill(WbColor.textTertiary)
                .frame(width: 8, height: 8)
                .help(t("已断开", "Detached", language))
        case .error(let message):
            Circle()
                .fill(WbColor.negative)
                .frame(width: 8, height: 8)
                .help(message.isEmpty ? t("同步错误", "Sync error", language) : message)
        }
    }
}
