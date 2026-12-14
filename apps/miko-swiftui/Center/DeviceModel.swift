// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI
import Foundation
import UniformTypeIdentifiers

private enum CenterManagedPanel: Equatable {
    case palette, tasks
    case device(CenterSheet)
}

enum EnginePage {
    case configuration(Details)
    case sharing(Device)
    case root(Device)

    var deviceID: String {
        switch self {
        case .configuration(let details): return details.device.id
        case .sharing(let device), .root(let device): return device.id
        }
    }
}

enum AppLibrarySection: Int, CaseIterable { case home, all, favorites, recent }

final class CenterModel: ObservableObject {
    @Published var appLibrarySection: AppLibrarySection? = .all
    @Published var favoritePackages = Set(UserDefaults.standard.stringArray(forKey: "appLibraryFavorites") ?? [])
    @Published var recentPackages = UserDefaults.standard.stringArray(forKey: "appLibraryRecent") ?? []
    var lastOpenedAppDevices = UserDefaults.standard.dictionary(forKey: "appLibraryLastOpenedDevices") as? [String: String] ?? [:]
    @Published var engineSearchFocusRequest = 0
    @Published var appPreferredDevices = UserDefaults.standard.dictionary(forKey: "appLibraryDevices") as? [String: String] ?? [:]
    @Published var sharedAppEngineID = UserDefaults.standard.string(forKey: "appLibrarySharedEngine")
    let titlebarDefaults: UserDefaults
    @Published var appTitlebarStyles: [String: String]
    @Published var appInstallation: AppInstallationProgress?
    var installingAppPackages: Bool { appInstallation != nil }
    @Published var creatingAppInstance = false
    @Published var devices: [Device] = []
    @Published var deviceListLoaded = false
    @Published private(set) var deviceListLoading = false
    @Published private(set) var deviceListError: String?
    @Published private(set) var refusedStartBudget: (deviceID: String, refusal: BudgetRefusal)?
    @Published var engineMultiSelectionRequest = 0
    @Published var gridView = false
    @Published var sidebarVisible = true
    @Published private(set) var showingAllDevices = false
    @Published private(set) var engineManagementRequest = 0
    var isEmptyDeviceLibrary: Bool { deviceListLoaded && devices.isEmpty && deviceListError == nil }
    @Published var selected: String?
    @Published private(set) var deviceThumbnails: [String: CGImage] = [:]
    @Published private(set) var cardHardware: [String: DeviceHardware] = [:]
    private var cardHardwareQueue: [String] = []
    private var cardHardwareInFlight: String?
    private var cardHardwareGeneration: [String: Int] = [:]
    /// Visible list focus used only for keyboard navigation, never as a menu target.
    @Published var keyboardDevice: String?
    var listHasKeyboardFocus = false
    @Published var details: Details?
    @Published var detailsLoading = false
    @Published var detailsError: String?
    var detailsReadTimeout: TimeInterval = 8
    @Published var apps: [AndroidApp] = []
    @Published private(set) var lastInstalledApps: [String: [AndroidApp]] = [:]
    private var catalogLoaders: [String: AppListLoader<AppList>] = [:]
    private var appRefreshWork: [String: DispatchWorkItem] = [:]
    lazy var avoAppWindows = AvoAppWindows(model: self)
    lazy var androidWidgets = AndroidWidgetWindows(model: self)
    private var playerDockIcons: [String: AvoAppDockIcon] = [:]
    lazy var avoMacBridge = AvoMacBridge(model: self)
    @Published var appsLoading = false
    @Published var appsError: String?
    @Published var appsNote: String?
    private let appListLoader = AppListLoader<AppList>()
    @Published var notice = ""
    @Published var busy = Set<String>()
    let batchOperations = BatchDeviceOperations()
    private var batchStopJob: String?
    private var batchStopDevices = Set<String>()
    private var batchPoll: DispatchWorkItem?
    private var batchMutationPending = false
    private var batchRequest = 0
    private lazy var avoClipboard = AvoClipboard(model: self)
    private let bluetoothCoordinator = MikoBluetoothCoordinator()
    @Published var shareMacBluetooth = UserDefaults.standard.bool(forKey: "shareMacBluetooth")
    @Published private(set) var activeBluetoothDevice: String?
    private var bluetoothSyncGeneration = 0
    private let lifecycle = CenterDeviceLifecycle()
    @Published var recording = Set<String>()
    @Published private var bootProgress: [String:Double] = [:]
    @Published var language = 1
    @Published var appearance = 0
    @Published var recordAudio = true
    @Published var frostedWindows = false {
        didSet { MikoWindowBlur.shared.setEnabled(frostedWindows) }
    }
    @Published private(set) var migratingStorage = false
    weak var centerWindow: NSWindow?
    @Published var deviceQuery = "" {
        didSet {
            if oldValue != deviceQuery { searchDeviceApps(); reconcileSearchSelection() }
        }
    }
    @Published private(set) var appSearchMatches: [String: String] = [:]
    private lazy var appSearch = DeviceAppSearch(request: { [weak self] id, completion in
        guard let self else { return }
        self.callImpl("app.list", ["device": id], onProgress: nil, readTimeout: 30) { [weak self] result in
            guard let self else { return }
            completion(result.flatMap { value in
                Result { try self.decode(value, as: AppList.self).apps.map { DeviceSearchApp(name: $0.name, package: $0.package) } }
            })
        }
    }, publish: { [weak self] matches in
        self?.appSearchMatches = matches
    })
    var filteredDevices: [Device] {
        devices.filter { deviceQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(deviceQuery) || appSearchMatches[$0.id] != nil }
    }
    private func searchDeviceApps() {
        appSearch.scheduleUpdate(query: deviceQuery, running: devices.filter(\.running).map(\.id))
    }
    private func reconcileSearchSelection() {
        if let id = selected, !filteredDevices.contains(where: { $0.id == id }) {
            setDeviceSelection(nil)
        }
    }
    @Published var settingsCategory = 0
    private(set) var settingsWindow: SettingsWindowController?
    @Published var systemStatusDevice: String?
    var systemStatusWindow: SystemStatusWindowController?
    var engineManagementWindow: EngineManagementWindowController?
    var flowEditorWindows: [FlowEditorWindowController] = []
    private(set) var deviceSheetPanel: DeviceSheetPanelController?
    private var pendingSDKPresentation = false
    private var pendingSettingsPresentation = false
    private var sdkSheetIsClosing = false
    private var pendingForm: CenterManagedPanel?
    private var pendingPanelAfterSDK: CenterManagedPanel?
    @Published private(set) var enginePage: EnginePage?
    @Published var settingsShowsImages = false
    private weak var imageReturnWindow: NSWindow?
    private var imageFromCreation = false
    private var hideSettingsOnReturn = false

    var imageReturnTitle: String {
        guard imageReturnWindow?.isVisible == true else { return text("返回存储设置", "Back to Storage") }
        return imageFromCreation ? text("返回新建引擎", "Back to New Engine") : text("返回原窗口", "Back to Previous Window")
    }
    private var afterEngineEdit: (() -> Void)?
    private var formOwner: NSWindow?
    weak var taskButtonAnchor: NSView?
    private(set) weak var taskOwner: NSWindow?
    private lazy var panelCoordinator = makePanelCoordinator()
    private lazy var overlayCoordinator = makePanelCoordinator()

    private func makePanelCoordinator() -> PanelCoordinator<CenterManagedPanel> {
        PanelCoordinator<CenterManagedPanel>(
            present: { [weak self] panel in self?.showManagedPanel(panel) },
            dismiss: { [weak self] panel, completion in
                guard let self else { completion(); return }
                self.hideManagedPanel(panel, completion: completion)
            },
            didDismiss: { [weak self] panel in self?.managedPanelDidClose(panel) }
        )
    }
    private(set) var taskPanel: TaskPanelController?
    weak var paletteOwner: NSWindow?
    private(set) var paletteWindow: PaletteWindowController?
    @Published var tileURL = ""
    @Published var dataDirectory: String?
    @Published var libraryRevision = 0
    @Published var flowLogsURL: URL?
    @Published var compatibilityVisible = false
    @Published var fullRoot: [String:FullRootState] = [:]
    // Connection to the daemon through the center bridge.
    @Published private(set) var connection: ConnectionPhase = .connecting
    private let reconnectPolicy = ReconnectPolicy.standard
    private var reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var health = ConnectionHealth()
    private var heartbeat: Timer?
    private var heartbeatGeneration = 0
    private var heartbeatPending = false
    private var stopping = false
    private var bridgeSession = 0
    /// When the current bridge session last became usable; a session that dies
    /// sooner than `stableSessionDuration` is a flap and must not reset the
    /// retry budget.
    private var onlineSince: Date?
    private let stableSessionDuration: TimeInterval = 5
    /// Methods answered by the bridge itself, without the daemon. A reply to
    /// one of them does not prove the daemon is reachable.
    private let localMethods: Set<String> = ["center.prefs.get", "center.prefs.set", "center.paths",
                                             "center.about", "center.storage.estimate", "center.storage.migrate"]

    // Background tasks (daemon jobs).
    @Published private(set) var jobs: [JobInfo] = []
    @Published var jobsError: String?
    private var jobsTimer: Timer?
    private var microphoneSessions: [String: MicrophoneSession] = [:]
    func microphoneSession(for id: String) -> MicrophoneSession {
        if let session = microphoneSessions[id] { return session }
        let session = MicrophoneSession()
        microphoneSessions[id] = session
        return session
    }

    // Transient feedback and overlays.
    @Published var toast: Toast?
    private(set) var toastAction: (title: String, perform: () -> Void)?
    private(set) var toastInEngineWindow = false
    private var toastDismissWork: DispatchWorkItem?
    @Published private(set) var paletteOpen = false
    @Published private(set) var tasksOpen = false
    @Published private(set) var quitReason: String?
    @Published private(set) var sheet: CenterSheet?
    @Published private(set) var imageInventoryRevision: UInt64 = 0
    let imageDownload = ImageDownloadState()
    func imageInventoryDidChange() { imageInventoryRevision &+= 1 }
    @Published var searchFocusRequest = 0
    var deleteTarget: DeviceDeletionTarget?

    func requestReset(_ id: String, relativeTo owner: NSWindow?, onConfirmed: @escaping () -> Void = {}) {
        guard let device = devices.first(where: { $0.id == id }), device.stopped, !busy.contains(id) else { return }
        let target = DeviceDeletionTarget(id: id, name: device.name)
        guard let owner else { return }
        confirmEngineAction(on: owner, title: text("将“\(device.name)”恢复出厂设置？", "Factory reset “\(device.name)”?"),
                            message: text("引擎内的应用与 Android 数据将被删除，无法撤销。引擎配置和 Mac 共享文件夹会保留。", "Apps and Android data will be permanently deleted. Engine settings and Mac shared folders are kept."),
                            action: text("恢复出厂设置", "Factory reset")) {
            onConfirmed()
            self.confirmReset(target)
        }
    }
    private func confirmReset(_ target: DeviceDeletionTarget) {
        guard let device = devices.first(where: { $0.id == target.id }), device.stopped, !busy.contains(target.id) else {
            showError(text("引擎状态已变化，请停止引擎后重试。", "The engine state changed. Stop it and try again.")); return
        }
        operation("device.reset", id: target.id)
    }
    func requestDeletion(_ id: String, relativeTo owner: NSWindow? = NSApp.keyWindow) {
        guard let owner, let device = devices.first(where: { $0.id == id }), device.stopped, !busy.contains(id) else { return }
        let target = DeviceDeletionTarget(id: id, name: device.name)
        deleteTarget = target
        confirmEngineAction(on: owner, title: text("删除“\(device.name)”及全部数据？", "Delete “\(device.name)” and all its data?"),
                            message: text("此引擎中的应用、游戏和 Android 数据将被永久删除。", "Apps, games and Android data in this engine will be permanently deleted."),
                            action: text("删除", "Delete"), onCancel: {
            if self.deleteTarget == target { self.deleteTarget = nil }
        }) { self.confirmDeletion(target) }
    }
    func confirmEngineAction(on owner: NSWindow, title: String, message: String, action: String,
                             onCancel: @escaping () -> Void = {}, confirm: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: text("取消", "Cancel"))
        alert.addButton(withTitle: action).hasDestructiveAction = true
        alert.beginSheetModal(for: owner) { response in
            if response == .alertSecondButtonReturn { confirm() } else { onCancel() }
        }
    }
    func confirmDeletion(_ target: DeviceDeletionTarget) {
        if deleteTarget == target { deleteTarget = nil }
        guard let device = devices.first(where: { $0.id == target.id }), device.stopped, !busy.contains(target.id) else {
            showError(text("引擎状态已变化，请重新确认删除目标。", "The engine state changed. Review the deletion target again."))
            return
        }
        operation("device.delete", id: target.id)
    }
    @Published var reinstallPrompt: ReinstallPrompt?
    @Published var paletteQuery = "" {
        didSet { if paletteQuery != oldValue { paletteSelectedID = nil } }
    }
    @Published var paletteSelectedID: PaletteEntry.ID?
    private var pendingSheetAfterDetails: CenterSheet?

    @Published private(set) var directEditLoadingID: String?

    private lazy var bridge = CenterBridgeProcess(executable: centerExecutable,
        onEvent: { [weak self] event, session in self?.applyEvent(event, session: session) },
        onTermination: { [weak self] session in self?.bridgeTerminated(session: session) })
    private let decodeQueue = DispatchQueue(label: "local.miko.center.decode", qos: .userInitiated)
    private let requests = CenterRequestTracker()
    private var requestUpdates: AnyCancellable?
    /// Job ids started by this center, so a device held by our own job is not
    /// reported as "in use by another client".
    private(set) var ownJobs = Set<String>()
    var hasMutations: Bool { requests.hasMutations }
    private var refreshGeneration = 0
    private var refreshInFlight = false
    private var refreshPending = false
    private var jobsGeneration = 0
    private var jobsInFlight = false
    private var jobsPending = false
    private var eventRefreshWork: DispatchWorkItem?
    private var detailGeneration = 0
    private var selectionCleared = false
    let windowRegistry = CenterWindowRegistry()
    var players: [String: GameWindowController] { windowRegistry.players }
    let bridgeExecutable: String
    let centerExecutable: String
    let isAppHost: Bool
    var onPlayersChanged: (() -> Void)?
    var requestHostRestart: ((String) -> Void)?
    let syncHub = SyncHub()
    let syncPanel = SyncPanelCoordinator()

    init(center: String, bridge: String, isAppHost: Bool = false, titlebarDefaults: UserDefaults = .standard) throws {
        self.titlebarDefaults = titlebarDefaults
        appTitlebarStyles = titlebarDefaults.dictionary(forKey: "appTitlebarStyles") as? [String: String] ?? [:]
        bridgeExecutable = bridge; centerExecutable = center; self.isAppHost = isAppHost
        requestUpdates = requests.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        try startBridge()
        configureSyncHub()
        bootstrapBridge()
    }

    private func configureSyncHub() {
        syncHub.ensureBridge = { [weak self] id in
            guard let self, self.players[id] == nil else { return }
            self.windowRegistry.markBackground(id)
            self.openGame(id, hidden: true)
        }
        syncHub.releaseBackgroundBridge = { [weak self] id in
            guard let self else { return }
            self.windowRegistry.clearBackground(id)
            self.windowRegistry.consumeVisible(id)
            if let player = self.players[id] {
                player.stopDeviceOnClose = false
                player.window?.close()
            }
        }
        syncHub.reportHealth = { [weak self] device, status, counters in
            guard let self else { return }
            var statusObj: [String: Any]
            switch status {
            case .ready: statusObj = ["state": "ready"]
            case .lagging: statusObj = ["state": "lagging"]
            case .detached: statusObj = ["state": "detached"]
            case .error(let message): statusObj = ["state": "error", "message": message]
            }
            self.call("sync.report", [
                "device": device,
                "status": statusObj,
                "counters": ["forwarded": counters.forwarded, "dropped": counters.dropped],
            ]) { _ in }
        }
    }
    // MARK: - Bridge process lifecycle

    /// Starts a fresh bridge session and resets pending refresh tracking.
    private func startBridge() throws {
        bridgeSession += 1
        resetRefreshTracking()
        try bridge.start(session: bridgeSession)
    }

    /// Requests the state the center needs from a fresh bridge: preferences,
    /// paths, devices and jobs (also used after a reconnect).
    private func bootstrapBridge() {
        if !isAppHost {
            for id in Array(cardHardware.keys) { refreshCardHardware(id) }
        }
        call("center.prefs.get") { [weak self] result in
            if case .success(let value) = result, let prefs = value as? [String:Any] {
                self?.language = prefs["language"] as? Int ?? 1
                self?.appearance = prefs["appearance"] as? Int ?? 0
                self?.tileURL = prefs["tile_url"] as? String ?? ""
                self?.recordAudio = prefs["record_audio"] as? Bool ?? true
                self?.frostedWindows = prefs["frosted_windows"] as? Bool ?? false
            }
        }
        call("center.paths") { [weak self] result in
            if case .success(let value) = result, let paths = value as? [String:Any] {
                self?.dataDirectory = paths["data"] as? String
                self?.flowLogsURL = (paths["logs"] as? String).map { URL(fileURLWithPath: $0).appendingPathComponent("flows") }
                if let self, !self.usesCenterFixture, let data = self.dataDirectory {
                    self.configureLibrary(URL(fileURLWithPath: data))
                }
                if self?.isAppHost == false, let data = paths["data"] as? String {
                    self?.loadAppCatalog(dataDirectory: data)
                }
            }
        }
        refresh()
        refreshSyncStatus()
        if !isAppHost {
            refreshJobs()
            if !usesCenterFixture { refreshRemoteBatch() }
            if !deviceQuery.isEmpty { searchDeviceApps() }
        }
    }

    private func bridgeTerminated(session: Int) {
        guard session == bridgeSession else { return }
        bridge.stopReading()
        bridge.stopWriting()
        appsLoading = false
        failPendingRequests()
        guard !stopping else { return }
        if bridge.incompatibleDaemon {
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            stopHeartbeat()
            connection = .disconnected
            let message = text("后台版本不兼容。请先在旧版中完成任务并停止引擎，再退出旧后台，在此点击重试。",
                               "The background service is incompatible. Finish active tasks and stop engines in the old version, then quit its service and retry here.")
            deviceListError = message
            showError(message)
            return
        }
        noteSessionEnded()
        scheduleReconnect()
    }

    /// A bridge session that lasted long enough retries from a fresh budget;
    /// a flapping one keeps backing off until the attempt cap shows "disconnected".
    private func noteSessionEnded() {
        if let since = onlineSince, Date().timeIntervalSince(since) >= stableSessionDuration {
            reconnectAttempt = 0
        }
        onlineSince = nil
    }

    private func failPendingRequests() {
        appSearch.reset()
        resetRefreshTracking()
        bootProgress.removeAll()
        requests.failAll(connectionEndedError())
    }

    private func connectionEndedError() -> Error {
        CenterMessageError(message: text("后台连接已结束", "The background connection ended"))
    }

    private func scheduleReconnect() {
        guard !stopping, reconnectWorkItem == nil else { return }
        stopHeartbeat()
        reconnectAttempt += 1
        guard !reconnectPolicy.isExhausted(afterAttempt: reconnectAttempt) else {
            connection = .disconnected
            showError(text("无法重新连接到后台服务。请检查后台进程后重试。", "Could not reconnect to the background service. Check the daemon and try again."))
            return
        }
        connection = .reconnecting(attempt: reconnectAttempt)
        let delay = reconnectPolicy.delay(forAttempt: reconnectAttempt)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWorkItem = nil
            self.relaunchBridge()
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func relaunchBridge() {
        guard !stopping else { return }
        do {
            try startBridge()
            bootstrapBridge()
        } catch {
            scheduleReconnect()
        }
    }

    /// The daemon socket closed or stopped answering: fail what is in flight,
    /// restart the bridge, and show "reconnecting" until a reply arrives.
    private func connectionLost() {
        guard !stopping, reconnectWorkItem == nil else { return }
        for player in players.values where player.transport.gamepadMode == .touch {
            player.transport.stopGamepadCapture()
        }
        appsLoading = false
        stopHeartbeat()
        bridge.stopWriting()
        failPendingRequests()
        noteSessionEnded()
        scheduleReconnect()
        bridge.terminate()
    }

    private func bridgeAnswered() {
        // Once a restart is scheduled, replies still draining from the doomed
        // bridge session must not cancel the "reconnecting" state.
        guard !stopping, reconnectWorkItem == nil, connection != .online else { return }
        let wasReconnecting: Bool
        if case .reconnecting = connection { wasReconnecting = true } else { wasReconnecting = false }
        connection = .online
        onlineSince = Date()
        health.recordSuccess()
        startHeartbeat()
        if wasReconnecting { notice = ""; showToast(text("已重新连接到后台服务。", "Reconnected to the background service.")) }
    }

    /// Manual retry from the disconnected banner; starts a fresh backoff run.
    func retryConnection() {
        guard connection == .disconnected else { return }
        reconnectAttempt = 0
        scheduleReconnect()
    }

    private func startHeartbeat() {
        stopHeartbeat()
        let timer = Timer(timeInterval: centerHeartbeatInterval, repeats: true) { [weak self] _ in
            self?.probeDaemon()
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private func stopHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = nil
        heartbeatPending = false
        heartbeatGeneration &+= 1
    }

    /// A cheap `device.list` probe catches a daemon that died while the bridge
    /// process stayed alive (the bridge has no health check of its own).
    private func probeDaemon() {
        guard connection.isOnline, !stopping, !migratingStorage, !heartbeatPending else { return }
        heartbeatPending = true
        heartbeatGeneration &+= 1
        let generation = heartbeatGeneration
        let session = bridgeSession
        call("device.list") { [weak self] result in
            guard let self, generation == self.heartbeatGeneration, session == self.bridgeSession else { return }
            self.heartbeatPending = false
            switch result {
            case .success: self.health.recordSuccess()
            case .failure(let error):
                if self.health.recordFailure(error.localizedDescription) { self.connectionLost() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + centerHeartbeatTimeout) { [weak self] in
            guard let self, generation == self.heartbeatGeneration, self.heartbeatPending, !self.stopping else { return }
            self.heartbeatPending = false
            // A daemon that leaves a probe unanswered for the whole timeout is
            // treated as gone: the bridge is restarted (safe and idempotent).
            self.connectionLost()
        }
    }

    var connectionLabel: String {
        switch connection {
        case .connecting: return text("正在连接…", "Connecting…")
        case .online: return ""
        case .reconnecting(let attempt): return text("正在重新连接…（第 \(attempt) 次）", "Reconnecting… (attempt \(attempt))")
        case .disconnected: return text("后台已断开", "Disconnected")
        }
    }

    var connectionNeedsRetry: Bool { connection == .disconnected }

    // MARK: - Requests

    func call(_ method: String, _ params: [String:Any] = [:], onProgress: ((String,String?,Double?)->Void)? = nil, done: @escaping (Result<Any,Error>) -> Void) {
        callImpl(method, params, onProgress: onProgress, readTimeout: nil, done: done)
    }

    private func callImpl(_ method: String, _ params: [String:Any], onProgress: ((String,String?,Double?)->Void)?, readTimeout: TimeInterval?, done: @escaping (Result<Any,Error>) -> Void) {
        if callAvoCenter(method, params, progress: onProgress, done: done) { return }
        sendCenterRequest(method, params, onProgress: onProgress, readTimeout: readTimeout, done: done)
    }

    func sendCenterRequest(_ method: String, _ params: [String:Any], onProgress: CenterRequestTracker.Progress?, readTimeout: TimeInterval?, done: @escaping CenterRequestTracker.Completion) {
        let id = requests.nextID()
        guard bridge.isRunning, bridge.canWrite, let data = try? JSONSerialization.data(withJSONObject:["id":id,"method":method,"params":params]) else {
            done(.failure(CenterMessageError(message: text("后台未连接", "The background service is not connected")))); return
        }
        let readOnly = ["flow.list", "flow.get", "flow.history", "flow.report", "flow.schedules", "sync.preset.list", "app.instance.preferences", "sync.status", "batch.status", "host.budget", "memory_budget.get", "device.list", "device.details", "avo.list", "avo.previews", "avo.ui_dump", "app.list", "app.health", "app.diagnose", "app.inspect", "image.list", "image.inventory", "image.offer", "image.offers", "profile.list", "sdk.status", "settings.get", "cache.list", "center.about", "center.paths", "center.prefs.get", "center.quit", "center.storage.estimate", "avo.app_window_info", "battery.get", "gps.get", "gps.route_status", "network.get", "network.proxy.get", "network.shaping.get", "identity.get", "file.sync.list", "input.gamepad.list", "input.gamepad.get", "sensor.get", "logcat.dump", "root.cacert.list", "device.props.get", "dev.get", "clipboard.get", "jobs.list", "jobs.get", "daemon.status", "script.list", "flow.status", "flow.validate", "flow.find"]
        requests.register(id: id, method: method, device: params["device"] as? String,
                          mutation: !readOnly.contains(method), progress: onProgress, completion: done)
        if method == "device.details" || method == "host.budget" || readTimeout != nil {
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, let finished = self.requests.finish(id: id) else { return }
                self.bridge.cancel(id: id)
                let message: String
                if method == "host.budget" { message = self.text("读取内存预算超时，请重试。", "Loading the memory budget timed out. Try again.") }
                else if method == "device.details" { message = self.text("读取引擎详情超时，请重试。", "Loading engine details timed out. Try again.") }
                else if method == "batch.status" { message = self.text("读取批量任务状态超时。", "Loading batch status timed out.") }
                else { message = self.text("读取应用列表超时，请重试。", "Loading the app list timed out. Try again.") }
                finished.completion(.failure(CenterMessageError(message: message)))
            }
            requests.setDeadline(timeout, for: id)
            DispatchQueue.main.asyncAfter(deadline: .now() + (readTimeout ?? detailsReadTimeout), execute: timeout)
        }
        let session = bridgeSession
        let accepted = bridge.send(id: id, data: data + Data([10])) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.bridgeSession == session else { return }
                self.connectionLost()
            }
        }
        if !accepted {
            if let finished = requests.finish(id: id) {
                finished.completion(.failure(CenterMessageError(message: text("后台请求队列已满，请稍后重试。", "The background request queue is full. Try again."))))
            }
        }
    }
    private func applyEvent(_ event: [String:Any], session: Int) {
        guard session == bridgeSession else { return }
        guard let kind = event["type"] as? String else { return }
        if kind == "batch_changed" {
            refreshRemoteBatch()
            return
        }
        if kind == "gamepad_events_lost" {
            for player in players.values where player.transport.gamepadMode == .touch {
                player.transport.stopGamepadCapture()
            }
            if let leader = syncHub.session?.leader {
                syncHub.blockNativeSession()
                syncHub.releaseFollowers(from: leader)
                if players[leader]?.transport.gamepadMode == .native {
                    call("input.gamepad.disconnect", ["device": leader]) { _ in }
                }
            }
            return
        }
        if kind == "device_event" {
            bridgeAnswered()
            var immediateRefresh = false
            if let event = event["event"] as? [String:Any], let topic = event["topic"] as? String {
                if topic == "device.library_changed" {
                    if let data = event["data"] as? [String: Any], let method = data["method"] as? String {
                        if method == "app.instance.set" { reloadAppPreferences() }
                        if method.hasPrefix("gamepad.") { GamepadTuningStore.reload() }
                    }
                    libraryRevision += 1
                    return
                }
                if topic == "device.sync.changed" {
                    refreshSyncStatus()
                    return
                }
                if topic == "device.changed", syncHub.session != nil { refreshSyncStatus(checkDisconnect: true) }
                if topic.hasPrefix("device.clipboard."), let data = event["data"] as? [String: Any] {
                    if !isAppHost { avoClipboard.receive(topic, data: data) }
                    return
                }
                if (topic.hasPrefix("device.notification.") || topic == "device.web_link" || topic == "device.media"),
                   let data = event["data"] as? [String: Any] {
                    if !isAppHost { avoMacBridge.receive(topic, data: data) }
                    return
                }
                if topic == "device.apps.changed", let data = event["data"] as? [String: Any],
                   let device = data["device"] as? String {
                    scheduleAppRefresh(device)
                    return
                }
                if topic == "device.script", let data = event["data"] as? [String: Any] {
                    for player in players.values { player.transport.avoSession?.receivePlayback(data) }
                    avoAppWindows.receivePlayback(data)
                    return
                }
                if topic == "device.gamepad.feedback", let data = event["data"] as? [String: Any],
                   let device = data["device"] as? String, let boot = data["boot_id"] as? String,
                   let vibrating = data["vibrating"] as? Bool {
                    avoAppWindows.receiveGamepadFeedback(device: device, boot: boot, vibrating: vibrating)
                    if vibrating {
                        let session = syncHub.session
                        let leader = session?.followers.contains(where: { $0.device == device }) == true ? session?.leader : nil
                        players[leader ?? device]?.transport.avoSession?
                            .receiveGamepadFeedback(device: device, bootID: boot, vibrating: true)
                    } else {
                        for player in players.values {
                            player.transport.avoSession?.receiveGamepadFeedback(device: device, bootID: boot, vibrating: false)
                        }
                    }
                    return
                }
                if topic == "events.lagged" {
                    if !usesCenterFixture { refreshRemoteBatch() }
                    for player in players.values { player.transport.avoSession?.stopGamepadFeedback() }
                    for player in players.values where player.transport.gamepadMode == .touch {
                        player.transport.stopGamepadCapture()
                    }
                    if let leader = syncHub.session?.leader {
                        syncHub.blockNativeSession()
                        syncHub.releaseFollowers(from: leader)
                        if players[leader]?.transport.gamepadMode == .native {
                            call("input.gamepad.disconnect", ["device": leader]) { _ in }
                        }
                    }
                    return
                }
                if topic == "input.gamepad.native", let data = event["data"] as? [String: Any],
                   let device = data["device"] as? String, syncHub.session?.leader == device {
                    if let session = data["session"] as? String { syncHub.observeNativeSession(session) }
                    players[device]?.transport.sendNativeGamepadLeader(data)
                    return
                }
                if topic == "input.gamepad.event", let data = event["data"] as? [String: Any],
                   let device = data["device"] as? String {
                    players[device]?.transport.receiveGamepadEvent(data)
                    return
                }
                if topic == "sync.state" {
                    let data = event["data"] as? [String:Any]
                    CenterSyncSession.apply(data?["session"], to: syncHub)
                    reportCurrentSyncLeaderDisplay()
                    return
                }
                if topic == "sync.follower_error" {
                    if let data = event["data"] as? [String:Any] {
                        let name = data["name"] as? String ?? (data["device"] as? String ?? "")
                        let message = data["message"] as? String ?? ""
                        let detail = message.isEmpty ? name : "\(name): \(message)"
                        syncHub.recordError(detail)
                        showError(text("同步器错误：\(detail)", "Synchronizer error: \(detail)"))
                    }
                    return
                }
            }
            if let event = event["event"] as? [String:Any], let topic = event["topic"] as? String,
               let data = event["data"] as? [String:Any], let device = data["device"] as? String {
                if topic == "device.updated", cardHardware[device] != nil || cardHardwareInFlight == device || cardHardwareQueue.contains(device) {
                    refreshCardHardware(device)
                }
                if topic == "device.boot", let progress = data["progress"] as? Double {
                    // Boot progress is a cheap, high-frequency signal: update it
                    // immediately but never trigger a full list refresh for it.
                    let value = min(1, max(0, progress))
                    if bootProgress[device] != value { bootProgress[device] = value }
                    if !lifecycle.pendingWindowStops.contains(device), !lifecycle.stoppingDevices.contains(device),
                       lifecycle.startingDevices.contains(device) || devices.first(where: { $0.id == device })?.status.state == "booting"
                           || devices.first(where: { $0.id == device })?.status.state == "starting" {
                        applyLaunchState(.booting(progress: value, message: self.progress(for: device) ?? ""), to: device)
                    }
                    return
                } else {
                    if topic == "device.boot_failed" { bootProgress.removeValue(forKey:device) }
                    immediateRefresh = topic == "device.boot_failed"
                        || topic.localizedCaseInsensitiveContains("error")
                        || topic.localizedCaseInsensitiveContains("failed")
                }
            }
            if immediateRefresh { refreshImmediately() } else { scheduleCoalescedRefresh() }
            return
        }
        guard let id = event["id"] as? Int else { return }
        if kind == "progress" {
            bridgeAnswered()
            let message = event["message"] as? String ?? ""
            let progress = requests.updateProgress(id: id, message: message,
                                                   job: event["job"] as? String, fraction: event["progress"] as? Double)
            if !message.isEmpty, !progress.hasDevice, !progress.hasHandler {
                notice = OperationMessages.progress(message, language: language)
            }
            return
        }
        guard let finished = requests.finish(id: id) else { return }
        let method: String? = finished.method
        let requestDevice = finished.device
        let completion = finished.completion
        if kind == "error" {
            let message = event["message"] as? String ?? "操作失败"
            completion(.failure(CenterMessageError(message: message, code: event["code"] as? String, data: event["data"] as? [String: Any])))
            if let method, !localMethods.contains(method) { bridgeAnswered() }
            if !migratingStorage, ConnectionHealth.looksDisconnected(message) { connectionLost() }
        } else {
            if let device = requestDevice, method == "file.install" || method == "file.install_task" || method == "app.uninstall" {
                appSearch.invalidate(device)
                scheduleAppRefresh(device)
            }
            completion(.success(event["result"] ?? NSNull()))
            if let method, !localMethods.contains(method) { bridgeAnswered() }
        }
    }

    // MARK: - Coalesced refresh scheduling

    /// Ordinary device events arrive in bursts; one trailing refresh per short
    /// window avoids one `device.list` + `jobs.list` pair per event.
    private func scheduleCoalescedRefresh() {
        guard eventRefreshWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.eventRefreshWork = nil
            guard !self.stopping, self.bridge.isRunning else { return }
            self.refresh(); self.refreshJobs()
        }
        eventRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func refreshImmediately() {
        eventRefreshWork?.cancel(); eventRefreshWork = nil
        refresh(); refreshJobs()
    }

    private func resetRefreshTracking() {
        refreshInFlight = false; refreshPending = false
        deviceListLoading = false
        jobsInFlight = false; jobsPending = false
        eventRefreshWork?.cancel(); eventRefreshWork = nil
    }

    /// Decode the two large list payloads off the main thread, then hand the
    /// typed value back on the main queue. Callers keep their existing
    /// generation/session checks in the main-thread completion.
    private func decodeDevicesInBackground(_ value: Any,
                                           completion: @escaping (Result<[Device],Error>) -> Void) {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            let result: Result<[Device],Error>
            do { result = .success(try self.decode(value, as: [Device].self)) }
            catch { result = .failure(error) }
            DispatchQueue.main.async { completion(result) }
        }
    }
    private func decodeJobsInBackground(_ value: Any,
                                        completion: @escaping (Result<[JobInfo],Error>) -> Void) {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            let result: Result<[JobInfo],Error>
            do { result = .success(try self.decode(value, as: [JobInfo].self)) }
            catch { result = .failure(error) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func decode<T:Decodable>(_ value:Any, as: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject:value, options:.fragmentsAllowed))
    }
    func text(_ chinese:String, _ english:String) -> String { language == 0 ? english : chinese }
    var runningEngineSummary: String {
        let count = devices.filter(\.running).count
        if count == 0 { return text("没有运行中的引擎", "No engines running") }
        return text("\(count) 个引擎运行中", count == 1 ? "1 engine running" : "\(count) engines running")
    }

    // MARK: - Feedback and overlays

    func showToast(_ text: String, tone: ToastTone = .positive, action: (title: String, perform: () -> Void)? = nil) {
        let toast = tone == .negative ? Toast.negative(text) : Toast.positive(text)
        let engine = engineManagementWindow?.window
        toastInEngineWindow = engine?.isVisible == true && NSApp.orderedWindows.first(where: {
            $0.isVisible && !$0.isMiniaturized && ($0 === engine || $0 === centerWindow)
        }) === engine
        toastAction = action
        self.toast = toast
        toastDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.toast?.id == toast.id else { return }
            self.dismissToast()
        }
        toastDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (action == nil ? toast.duration : 8), execute: work)
    }
    func showError(_ message: String) { showToast(message, tone: .negative) }
    func showError(_ error: Error) { showError(readable(error)) }
    func dismissToast() { toastDismissWork?.cancel(); toastDismissWork = nil; toastAction = nil; toast = nil }
    /// Localizes a daemon/bridge error for the current language.
    func readable(_ error: Error) -> String {
        OperationMessages.error(error.localizedDescription, language: language)
    }

    private func showManagedPanel(_ panel: CenterManagedPanel) {
        switch panel {
        case .palette:
            paletteQuery = ""
            paletteSelectedID = nil
            paletteOpen = true
            if paletteWindow == nil { paletteWindow = PaletteWindowController(model: self) }
            paletteWindow?.present(relativeTo: paletteOwner ?? centerWindow ?? NSApp.mainWindow)
        case .tasks:
            tasksOpen = true
            if taskPanel == nil { taskPanel = TaskPanelController(model: self) }
            taskPanel?.showWindow(taskOwner ?? centerWindow)
            startJobsTimer()
            refreshJobs()
        case .device(let kind):
            let parent = formOwner
            formOwner = nil
            guard let parent, parent.isVisible, !parent.isMiniaturized else {
                panelCoordinator.request(nil)
                return
            }
            sheet = kind
            deviceSheetPanel = DeviceSheetPanelController(model: self)
            deviceSheetPanel?.present(relativeTo: parent)
        }
    }

    private func hideManagedPanel(_ panel: CenterManagedPanel, completion: @escaping () -> Void) {
        switch panel {
        case .palette:
            if let paletteWindow { paletteWindow.dismissPanel(completion: completion) } else { completion() }
        case .tasks:
            if let taskPanel { taskPanel.dismissPanel(completion: completion) } else { completion() }
        case .device:
            if let deviceSheetPanel { deviceSheetPanel.dismissPanel(completion: completion) } else { completion() }
        }
    }

    private func managedPanelDidClose(_ panel: CenterManagedPanel) {
        switch panel {
        case .palette: paletteOpen = false
        case .tasks:
            tasksOpen = false
            if overlayCoordinator.desired != .tasks { quitReason = nil }
            if !hasActiveJobs { stopJobsTimer() }
        case .device:
            deviceSheetPanel = nil
            sheet = nil


        }
        if overlayCoordinator.desired == nil && sheet == nil && !pendingSDKPresentation && !pendingSettingsPresentation {
            switch panel {
            case .palette, .tasks: searchFocusRequest += 1
            case .device: break
            }
        }
    }

    private func requestManagedPanel(_ panel: CenterManagedPanel) {
        pendingSDKPresentation = false
        pendingSettingsPresentation = false
        if sheet == .setupSDK || sdkSheetIsClosing {
            pendingPanelAfterSDK = panel
            if sheet == .setupSDK { dismissSDKSheet() }
        } else {
            dispatchManagedPanel(panel)
        }
    }

    private func dispatchManagedPanel(_ panel: CenterManagedPanel) {
        if case .device = panel {
            pendingForm = panel
            overlayCoordinator.dismissCurrent { [weak self] in
                guard let self, let pending = self.pendingForm else { return }
                self.pendingForm = nil
                self.panelCoordinator.request(pending)
            }
        } else {
            overlayCoordinator.request(panel)
        }
    }

    func formBlocks(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        if sheet == .setupSDK { return window === centerWindow || window.sheetParent === centerWindow }
        guard let form = deviceSheetPanel?.window else { return false }
        return window === form || window === form.sheetParent || window.sheetParent === form
    }

    private func revealForm() {
        guard let window = deviceSheetPanel?.window else { return }
        if let parent = window.sheetParent, parent.isMiniaturized { parent.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func dismissSDKSheet() {
        if sheet == .setupSDK {
            sdkSheetIsClosing = true
            sheet = nil
        }
    }

    func sdkSheetDidDismiss() {
        sdkSheetIsClosing = false
        if pendingSDKPresentation {
            pendingSDKPresentation = false
            pendingPanelAfterSDK = nil
            sheet = .setupSDK
        } else if let pending = pendingPanelAfterSDK {
            pendingPanelAfterSDK = nil
            dispatchManagedPanel(pending)
        }
    }

    func dismissDevicePanel(after completion: @escaping () -> Void = {}) {
        guard case .device = panelCoordinator.active else { completion(); return }
        panelCoordinator.dismissCurrent(after: completion)
    }

    private var centerWorkspaceWindows: [NSWindow] {
        var windows: [NSWindow] = []
        if let centerWindow { windows.append(centerWindow) }
        if let settings = settingsWindow?.window { windows.append(settings) }
        if let engine = engineManagementWindow?.window { windows.append(engine) }
        if let status = systemStatusWindow?.window { windows.append(status) }
        if let sync = syncPanel.window { windows.append(sync) }
        if let sheetWindow = deviceSheetPanel?.window { windows.append(sheetWindow) }
        for controller in flowEditorWindows {
            if let window = controller.window { windows.append(window) }
        }
        return windows
    }

    var hasVisibleCenterWorkspaceWindow: Bool {
        centerWorkspaceWindows.contains { $0.isVisible && !$0.isMiniaturized }
    }

    func miniaturizedCenterSecondaryWindow() -> NSWindow? {
        centerWorkspaceWindows.first { $0 !== centerWindow && $0.isMiniaturized }
    }

    func syncActivationPolicy(closing window: NSWindow? = nil) {
        guard let app = NSApp, app.activationPolicy() != .prohibited else { return }
        let keepRegular = centerWorkspaceWindows.contains {
            $0 !== window && ($0.isVisible || $0.isMiniaturized)
        }
        let target: NSApplication.ActivationPolicy = keepRegular ? .regular : .accessory
        if app.activationPolicy() != target {
            app.setActivationPolicy(target)
        }
        avoAppWindows.refreshLaunchHUDVisibility()
    }

    func visibleWindowOwner(preferring owner: NSWindow? = nil) -> NSWindow? {
        let candidates: [NSWindow?] = [owner, NSApp?.keyWindow, NSApp?.mainWindow, centerWindow]
        return candidates.compactMap { $0 }.first {
            $0.isVisible && !$0.isMiniaturized && !($0 is MikoFloatingGlassPanel)
        }
    }

    func presentWorkspaceWindow(_ window: NSWindow?, relativeTo owner: NSWindow? = nil) {
        guard let window, let app = NSApp, app.activationPolicy() != .prohibited else { return }
        app.setActivationPolicy(.regular)
        window.positionForOpening(relativeTo: visibleWindowOwner(preferring: owner))
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
    }

    func openPalette(relativeTo owner: NSWindow? = NSApp.keyWindow) {
        guard !formBlocks(owner) else { revealForm(); return }
        paletteOwner = visibleWindowOwner(preferring: owner)
        requestManagedPanel(.palette)
    }
    func togglePalette() {
        if overlayCoordinator.desired == .palette { hidePalette() } else { openPalette() }
    }
    func hidePalette() {
        guard overlayCoordinator.desired == .palette else { return }
        overlayCoordinator.request(nil)
    }
    func finishPaletteAction(_ action: @escaping () -> Void) {
        guard overlayCoordinator.desired == .palette else { return }
        overlayCoordinator.dismissCurrent(after: action)
    }
    func closeOverlay() {
        switch overlayCoordinator.desired {
        case .palette, .tasks: overlayCoordinator.request(nil)
        default: break
        }
    }
    func dismissOverlay() { closeOverlay() }
    func openTasks(relativeTo owner: NSWindow? = NSApp.keyWindow) {
        taskOwner = visibleWindowOwner(preferring: owner)
        guard !formBlocks(taskOwner) else { revealForm(); return }
        if !tasksOpen { quitReason = nil }
        requestManagedPanel(.tasks)
    }
    private func setTasksOpen(_ open: Bool) {
        if open { requestManagedPanel(.tasks) }
        else if overlayCoordinator.desired == .tasks { overlayCoordinator.request(nil) }
        if !open && hasActiveJobs { startJobsTimer() }
    }
    func taskPanelDidClose() { setTasksOpen(false) }
    private func openSettingsWindow(relativeTo owner: NSWindow?) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController(model: self) }
        presentWorkspaceWindow(settingsWindow?.window, relativeTo: owner)
    }

    func openFirstEngineSetup() {
        (NSApp.delegate as? CenterWindowPresenting)?.showCenterWindow()
    }

    func presentImages(relativeTo owner: NSWindow?, fromCreation: Bool = false) {
        imageReturnWindow = owner === settingsWindow?.window ? nil : owner
        imageFromCreation = fromCreation
        hideSettingsOnReturn = settingsWindow?.window?.isVisible != true
        settingsCategory = 3
        settingsShowsImages = true
        openSettingsWindow(relativeTo: owner)
    }

    func present(_ sheet: CenterSheet, relativeTo owner: NSWindow? = nil) {
        let owner = owner ?? NSApp.keyWindow ?? centerWindow
        if sheet == .imageManagement {
            presentImages(relativeTo: owner)
            return
        }
        if sheet == .edit {
            if let selected { presentDeviceSettings(selected, relativeTo: owner) }
            return
        }
        if sheet == .folderSync {
            if let selected { openSharedFolder(selected, relativeTo: owner) }
            return
        }
        if sheet == .newDevice && isEmptyDeviceLibrary { openFirstEngineSetup(); return }
        if case .device = panelCoordinator.active {
            if sheet == .settings { openSettingsWindow(relativeTo: owner) } else { revealForm() }
            return
        }
        if sheet == .settings {
            guard self.sheet != .setupSDK && !sdkSheetIsClosing else { return }
            pendingSDKPresentation = false
            pendingSettingsPresentation = true
            overlayCoordinator.dismissCurrent { [weak self] in
                guard let self, self.pendingSettingsPresentation else { return }
                self.pendingSettingsPresentation = false
                self.openSettingsWindow(relativeTo: owner)
            }
        } else if sheet == .setupSDK {
            pendingSettingsPresentation = false
            if sdkSheetIsClosing {
                pendingSDKPresentation = true
                pendingPanelAfterSDK = nil
                return
            }
            guard self.sheet != .setupSDK else { return }
            pendingSDKPresentation = true
            overlayCoordinator.dismissCurrent { [weak self] in
                guard let self, self.pendingSDKPresentation else { return }
                self.pendingSDKPresentation = false
                self.sheet = .setupSDK
            }
        } else {
            if sheet == .newDevice && (owner == nil || owner !== syncPanel.window) {
                revealEngineManager()
                formOwner = engineManagementWindow?.window
            } else {
                formOwner = owner ?? centerWindow
            }
            if let formOwner, formOwner.isMiniaturized { formOwner.deminiaturize(nil) }
            requestManagedPanel(.device(sheet))
        }
    }

    func openSharedFolder(_ id: String, relativeTo owner: NSWindow?) {
        guard let device = devices.first(where: { $0.id == id }) else { return }
        navigateEngine(from: owner) { self.enginePage = .sharing(device) }
    }

    func openRootStatus(_ device: Device) {
        navigateEngine(from: NSApp.keyWindow) { self.enginePage = .root(device) }
    }

    func finishImageManagement() {
        settingsShowsImages = false
        imageInventoryDidChange()
        if let origin = imageReturnWindow, origin.isVisible, !origin.isMiniaturized {
            if hideSettingsOnReturn { settingsWindow?.window?.orderOut(nil) }
            presentWorkspaceWindow(origin)
        }
        imageReturnWindow = nil
    }

    private func navigateEngine(from source: NSWindow?, _ action: @escaping () -> Void) {
        revealEngineManager(unlessNavigatingFrom: source)
        if case .configuration = enginePage {
            afterEngineEdit = action
            guard let manager = engineManagementWindow?.window else { return }
            let window = manager.attachedSheet ?? manager
            guard window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = text("请先完成当前配置", "Finish editing this engine first")
            alert.informativeText = text("保存或取消后，将打开所选页面。", "Save or cancel to open the requested page.")
            alert.addButton(withTitle: text("好", "OK"))
            alert.beginSheetModal(for: window)
        } else {
            directEditLoadingID = nil
            action()
        }
    }

    func finishEnginePage() {
        enginePage = nil
        directEditLoadingID = nil
        let action = afterEngineEdit
        afterEngineEdit = nil
        action?()
    }

    func engineManagerClosed() {
        if deviceSheetPanel != nil { dismissDevicePanel() }
        afterEngineEdit = nil
        enginePage = nil
        directEditLoadingID = nil
        engineManagementWindow = nil
    }

    /// Opens a sheet that needs freshly loaded `device.details`.
    func presentDeviceSheet(_ sheet: CenterSheet, device: String) {
        hidePalette()
        if selected != device || details?.device.id != device {
            select(device)
            pendingSheetAfterDetails = sheet
        } else { present(sheet) }
    }

    /// Open settings from the device list or a player without changing the library selection.
    func presentDeviceSettings(_ id: String, relativeTo parent: NSWindow?) {
        if case .configuration(let current) = enginePage, current.device.id == id {
            revealEngineManager(unlessNavigatingFrom: parent)
            return
        }
        navigateEngine(from: parent) { [weak self] in
            guard let self else { return }
            self.directEditLoadingID = id
            self.call("device.details", ["device": id]) { [weak self] result in
                guard let self, self.directEditLoadingID == id else { return }
                self.directEditLoadingID = nil
                do {
                    let details = try self.decode(result.get(), as: Details.self)
                    guard details.device.id == id, self.devices.contains(where: { $0.id == id }) else { return }
                    self.enginePage = .configuration(details)
                } catch { self.showError(error) }
            }
        }
    }

    // MARK: - Quit guard

    /// Why quitting is unsafe right now; nil means it is safe. The quit path
    /// shows this in the task list instead of blocking silently.
    var quitBlockReason: String? {
        if migratingStorage { return text("正在迁移引擎数据，请等待完成。", "Migrating engine data; wait for it to finish.") }
        if hasActiveRecording || !recording.isEmpty { return text("请先停止录屏并等待保存完成。", "Stop recording and wait for it to be saved first.") }
        if hasPlayers || avoAppWindows.hasBlockingWindows { return self.text("请先关闭游戏窗口。", "Close the game window first.") }
        return quitWorkBlockReason
    }

    /// A stop already acknowledged by the daemon continues even if this
    /// client disconnects. Never leave other work or running devices behind.
    var canQuitWhileStopping: Bool {
        let methods = requests.mutationMethods
        return Self.canLeaveStopsRunning(
            stopping: lifecycle.stoppingDevices,
            deviceStates: Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0.status.state) }),
            mutationMethods: methods,
            mutationCount: requests.mutationCount,
            hasOtherWork: hasActiveRecording || !recording.isEmpty || hasPlayers || hasActiveJobs || !lifecycle.pendingWindowStops.isEmpty
        )
    }

    static func canLeaveStopsRunning(stopping: Set<String>, deviceStates: [String: String],
                                     mutationMethods: [String], mutationCount: Int, hasOtherWork: Bool) -> Bool {
        guard !hasOtherWork, deviceStates.values.contains("stopping"), mutationCount == stopping.count,
              mutationMethods.count == mutationCount,
              mutationMethods.allSatisfy({ $0 == "device.stop" }),
              stopping.allSatisfy({ deviceStates[$0] == "stopping" }) else { return false }
        return deviceStates.values.allSatisfy { state in
            ["stopped", "crashed", "stopping"].contains(state)
        }
    }

    var quitWorkBlockReason: String? {
        if hasActiveRecording || !recording.isEmpty { return text("请先停止录屏并等待保存完成。", "Stop recording and wait for it to be saved first.") }
        let active = activeJobs.filter { !["device.start", "device.restart", "avo.start", "device.stop", "avo.stop"].contains($0.kind) }.count
        if active > 0 {
            return self.text("还有 \(active) 个后台任务正在运行。取消它们或等待完成后再退出。", "\(active) background task(s) are still running. Cancel them or wait for them to finish before quitting.")
        }
        if requests.mutationMethods.contains(where: { !["device.start", "device.restart", "avo.start", "device.stop", "device.stop_task", "avo.status", "avo.foreground", "avo.input", "avo.app_window_input", "avo.app_window_resize", "avo.app_window_close", "input.gamepad.feedback", "input.gamepad.disconnect", "sync.report"].contains($0) }) {
            return self.text("正在等待当前引擎操作完成…", "Waiting for the current engine operation to finish…")
        }
        return nil
    }

    var hasDeviceStopOperations: Bool {
        requests.mutationMethods.contains { ["device.stop", "device.stop_task"].contains($0) }
            || activeJobs.contains { ["device.stop", "avo.stop"].contains($0.kind) }
    }

    func presentQuitBlocker() {
        quitReason = quitBlockReason ?? self.text("暂时无法退出。", "Cannot quit right now.")
        if let panel = deviceSheetPanel?.window {
            // Keep pending edits intact when the app cannot quit. Present the
            // reason on the active panel instead of replacing that panel.
            if panel.attachedSheet == nil {
                let alert = NSAlert()
                alert.messageText = text("暂时无法退出", "Can't quit yet")
                alert.informativeText = quitReason ?? ""
                alert.addButton(withTitle: text("好", "OK"))
                alert.beginSheetModal(for: panel)
            }
            return
        }
        setTasksOpen(true)
        refreshJobs()
    }

    /// Undoes `beginSafeQuit` when the daemon refused to stop, so the center
    /// can keep working (and reconnect if the bridge went away meanwhile).
    func resumeAfterFailedQuit() {
        stopping = false
        if bridge.isRunning { startHeartbeat() } else { scheduleReconnect() }
    }

    /// Pins the model to shutdown so a closing bridge is not restarted.
    func beginSafeQuit() {
        stopping = true
        onlineSince = nil
        stopHeartbeat()
        jobsTimer?.invalidate(); jobsTimer = nil
        hidePalette()
        setTasksOpen(false)
    }

    // MARK: - Jobs

    var activeJobs: [JobInfo] { jobs.filter(\.isActive) }
    var hasActiveJobs: Bool { jobs.contains(where: \.isActive) }

    func refreshJobs() {
        guard !stopping, !migratingStorage, bridge.isRunning else { return }
        if jobsInFlight { jobsPending = true; return }
        jobsInFlight = true
        jobsGeneration += 1; let generation = jobsGeneration
        let session = bridgeSession
        call("jobs.list", ["all": true]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                self.decodeJobsInBackground(value) { [weak self] decoded in
                    guard let self else { return }
                    if session == self.bridgeSession, generation == self.jobsGeneration {
                        switch decoded {
                        case .success(let list):
                            if self.jobs != list { self.jobs = list }
                            self.ownJobs.formIntersection(Set(list.map(\.id)))
                            if self.jobsError != nil { self.jobsError = nil }
                            self.syncJobsTimer()
                        case .failure(let error): self.jobsError = self.readable(error)
                        }
                    }
                    self.finishJobsRefresh(session: session)
                }
            case .failure(let error):
                if session == self.bridgeSession, generation == self.jobsGeneration {
                    self.jobsError = self.readable(error)
                }
                self.finishJobsRefresh(session: session)
            }
        }
    }
    private func finishJobsRefresh(session: Int) {
        guard session == bridgeSession else { return }
        jobsInFlight = false
        if jobsPending { jobsPending = false; refreshJobs() }
    }
    private func syncJobsTimer() {
        if hasActiveJobs || tasksOpen { startJobsTimer() } else { stopJobsTimer() }
    }
    private func startJobsTimer() {
        guard jobsTimer == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refreshJobs() }
        RunLoop.main.add(timer, forMode: .common)
        jobsTimer = timer
    }
    private func stopJobsTimer() {
        jobsTimer?.invalidate(); jobsTimer = nil
    }
    func cancelJob(_ id: String) {
        guard !stopping else { return }
        showToast(text("正在取消任务…", "Cancelling task…"))
        call("jobs.cancel", ["job": id]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success: self.refreshJobs()
            case .failure(let error): self.showError(self.readable(error))
            }
        }
    }

    var displayNotice: String { OperationMessages.notice(notice,language:language) }
    func creationError(_ error:Error) -> String {
        let message = error.localizedDescription
        guard language == 0 else { return message }
        let translations = [
            "请填写名称并选择镜像及配置。":"Enter a name and select an image and profile.",
            "内存必须介于 1024 和 16384 MB 之间。":"Memory must be between 1024 and 16384 MB.",
            "CPU 核心数必须介于 1 和 16 之间。":"CPU cores must be between 1 and 16.",
            "数据盘容量必须介于 2 和 256 GiB 之间。":"Device storage must be between 2 and 256 GiB.",
            "请选择有效的 Root 模式。":"Select a valid root mode.",
            "Play 商店镜像不支持 Shell root，请选择其他 Root 模式。":"Play Store images do not support shell root. Choose another root mode."
        ]
        return translations[message] ?? message
    }
    /// Raw boot fraction for the player window (nil before the first event).
    func bootProgressFraction(for device: String) -> Double? { bootProgress[device] }
    func progress(for device:String) -> String? {
        if lifecycle.stoppingDevices.contains(device) {
            return text("正在安全停止引擎，保存状态可能需要几分钟。", "Stopping safely; saving state may take a few minutes.")
        }
        if let value = bootProgress[device], devices.first(where: { $0.id == device })?.running != true {
            return text("正在启动 \(Int(value * 100))%", "Starting \(Int(value * 100))%")
        }
        return requests.latestMessage(for: device).map { OperationMessages.progress($0,language:language) }
    }
    func retryDeviceList() {
        if bridge.isRunning { refresh() }
        else { retryConnection() }
    }
    func refresh() {
        guard bridge.isRunning, !migratingStorage else { return }
        eventRefreshWork?.cancel(); eventRefreshWork = nil
        if refreshInFlight { refreshPending = true; return }
        refreshInFlight = true
        if devices.isEmpty && !isEmptyDeviceLibrary { deviceListLoading = true }
        refreshGeneration += 1; let generation = refreshGeneration
        let session = bridgeSession
        call("device.list") { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                self.decodeDevicesInBackground(value) { [weak self] decoded in
                    guard let self else { return }
                    if session == self.bridgeSession, generation == self.refreshGeneration {
                        switch decoded {
                        case .success(let list): self.applyDeviceList(list)
                        case .failure(let error): self.showDeviceListError(error)
                        }
                    }
                    self.finishRefresh(session: session)
                }
            case .failure(let error):
                if session == self.bridgeSession, generation == self.refreshGeneration {
                    self.showDeviceListError(error)
                }
                self.finishRefresh(session: session)
            }
        }
    }
    private func showDeviceListError(_ error: Error) {
        deviceListError = readable(error)
    }

    private func finishRefresh(session: Int) {
        guard session == bridgeSession else { return }
        refreshInFlight = false
        deviceListLoading = false
        if refreshPending { refreshPending = false; refresh() }
    }
    private func applyDeviceList(_ list: [Device]) {

        if !isAppHost {
            avoMacBridge.updateDiskFullDevices(list)
            if !usesCenterFixture { androidWidgets.update(list) }
            if !usesCenterFixture { avoClipboard.setRunning(list.contains(where: \.running)) }
            avoMacBridge.retainRunningDevices(Set(list.filter(\.running).map(\.id)))
        }
        let ids = Set(list.map(\.id))
        if let enginePage, !ids.contains(enginePage.deviceID) { afterEngineEdit = nil; finishEnginePage() }
        let retainedApps = lastInstalledApps.filter { ids.contains($0.key) }
        if retainedApps.count != lastInstalledApps.count {
            for id in lastInstalledApps.keys where !ids.contains(id) { AvoAppShortcuts.update([], device: id) }
            lastInstalledApps = retainedApps
            saveAppCatalog()
        }
        if cardHardware.keys.contains(where: { !ids.contains($0) }) {
            cardHardware = cardHardware.filter { ids.contains($0.key) }
        }
        cardHardwareQueue.removeAll { !ids.contains($0) }
        let previousID = selected
        let previousState = devices.first(where: { $0.id == previousID })?.status.state
        if devices != list {
            let previousStates = devices.map { "\($0.id):\($0.status.state)" }
            let priorDevices = devices
            if let session = syncHub.session, !isAppHost {
                let members = Set([session.leader] + session.followers.map(\.device))
                let lost = priorDevices.filter { device in
                    device.running && members.contains(device.id) &&
                    !list.contains(where: { $0.id == device.id && $0.running && $0.boot_id == device.boot_id })
                }
                if !lost.isEmpty {
                    let names = lost.map { engineDisplayName($0) }.joined(separator: ", ")
                    reportSyncError(text("同步设备已断开", "Sync device disconnected") + " · " + names)
                    refreshSyncStatus()
                }
            }
            devices = list
            for device in list where device.running && !priorDevices.contains(where: { $0.running && $0.id == device.id && $0.boot_id == device.boot_id }) {
                scheduleAppRefresh(device.id)
            }
            // Track stops even while the search field is empty, so a restarted
            // device cannot reuse the previous session's app cache.
            if previousStates != list.map({ "\($0.id):\($0.status.state)" }) { searchDeviceApps() }
        }
        if deviceListError != nil { deviceListError = nil }
        if !deviceListLoaded { deviceListLoaded = true }
        for device in list where device.running || (device.stopped && !lifecycle.startingDevices.contains(device.id)) { bootProgress.removeValue(forKey: device.id) }
        // An app host has no engine overview. Avoid selecting and loading a second, unrelated device.
        if isAppHost { return }
        if !list.contains(where: { $0.id == selected }), selected != nil || !selectionCleared {
            if let next = filteredDevices.first?.id {
                let section = appLibrarySection
                select(next)
                appLibrarySection = section
            }
            else {
                let deliberatelyCleared = selectionCleared
                setDeviceSelection(nil)
                selectionCleared = deliberatelyCleared
            }
        } else if let id = selected,
                  (details == nil && detailsError == nil && !detailsLoading) || previousState != list.first(where: { $0.id == id })?.status.state {
            load(id)
        }
        reconcileSearchSelection()
        syncPlayerLaunchStates()
        syncBluetoothBridge()
    }

    func loadCardHardware(_ id: String) {
        guard cardHardware[id] == nil, cardHardwareInFlight != id,
              !cardHardwareQueue.contains(id) else { return }
        cardHardwareQueue.append(id)
        loadNextCardHardware()
    }

    func refreshCardHardware(_ id: String) {
        cardHardware[id] = nil
        cardHardwareGeneration[id, default: 0] += 1
        if !cardHardwareQueue.contains(id) { cardHardwareQueue.append(id) }
        loadNextCardHardware()
    }

    private func loadNextCardHardware() {
        guard cardHardwareInFlight == nil, !cardHardwareQueue.isEmpty else { return }
        let id = cardHardwareQueue.removeFirst()
        let generation = cardHardwareGeneration[id, default: 0]
        cardHardwareInFlight = id
        call("device.details", ["device": id]) { [weak self] result in
            guard let self else { return }
            self.cardHardwareInFlight = nil
            if self.cardHardwareGeneration[id, default: 0] == generation,
               self.devices.contains(where: { $0.id == id }),
               case .success(let value) = result,
               let details = try? self.decode(value, as: Details.self), details.device.id == id {
                self.cardHardware[id] = DeviceHardware(config: details.config)
            }
            self.loadNextCardHardware()
        }
    }

    /// A successful command reply alone does not prove deletion. Read back the
    /// authoritative list before reporting success or changing the selection.
    private func verifyDeletion(_ id: String, then: (() -> Void)?) {
        let session = bridgeSession
        call("device.list") { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                guard session == self.bridgeSession else { return }
                self.busy.remove(id); self.refreshJobs()
                self.showError(self.text("无法确认引擎已删除：", "Could not verify engine deletion: ") + self.readable(error))
            case .success(let value):
                self.decodeDevicesInBackground(value) { [weak self] decoded in
                    guard let self, session == self.bridgeSession else { return }
                    self.busy.remove(id); self.refreshJobs()
                    switch decoded {
                    case .success(let list):
                        self.refreshGeneration += 1 // Retire any older list requests.
                        self.applyDeviceList(list)
                        guard !list.contains(where: { $0.id == id }) else {
                            self.showError(self.text("删除未生效，引擎仍在列表中。请重试或检查后台日志。",
                                                     "Deletion did not take effect. The engine is still listed. Retry or check the background logs."))
                            return
                        }
                        self.showToast(self.text("引擎已删除", "Engine deleted"))
                        then?()
                    case .failure(let error):
                        self.showError(self.text("无法确认引擎已删除：", "Could not verify engine deletion: ") + self.readable(error))
                    }
                }
            }
        }
    }
    func showAllDevices() {
        if case .configuration = enginePage { revealEngineManager(); return }
        enginePage = nil
        directEditLoadingID = nil
        appLibrarySection = nil
        setDeviceSelection(nil)
        showingAllDevices = true
        engineManagementRequest += 1
        revealEngineManager()
    }

    private func revealEngineManager(unlessNavigatingFrom source: NSWindow? = nil) {
        if let window = engineManagementWindow?.window, window === source,
           window.isVisible, !window.isMiniaturized { return }
        if engineManagementWindow == nil {
            showingAllDevices = true
            engineManagementWindow = EngineManagementWindowController(model: self)
        }
        presentWorkspaceWindow(engineManagementWindow?.window, relativeTo: source)
    }
    func setDeviceSelection(_ id: String?) {
        guard let id else {
            selectionCleared = true
            detailGeneration += 1
            appListLoader.cancel()
            pendingSheetAfterDetails = nil
            selected = nil; details = nil; detailsLoading = false; detailsError = nil; apps = []
            appsLoading = false; appsError = nil; appsNote = nil
            return
        }
        if selected != id { select(id) }
        syncBluetoothBridge()
    }

    func setShareMacBluetooth(_ enabled: Bool) {
        guard shareMacBluetooth != enabled else { return }
        shareMacBluetooth = enabled
        UserDefaults.standard.set(enabled, forKey: "shareMacBluetooth")
        syncBluetoothBridge()
    }

    func syncBluetoothBridge() {
        guard !isAppHost else { return }
        bluetoothSyncGeneration &+= 1
        let generation = bluetoothSyncGeneration
        guard shareMacBluetooth, connection.isOnline, !stopping else {
            bluetoothCoordinator.stopActive()
            activeBluetoothDevice = nil
            return
        }
        guard devices.contains(where: \.running) else {
            bluetoothCoordinator.sync(runningEndpoints: [], preferredDevice: selected, enabled: true)
            activeBluetoothDevice = bluetoothCoordinator.activeDevice
            return
        }
        let preferred = selected
        call("avo.list") { [weak self] result in
            guard let self, self.bluetoothSyncGeneration == generation else { return }
            guard self.shareMacBluetooth, !self.stopping, case .success(let value) = result,
                  let list = try? self.decode(value, as: [AvoPlayerConnection].self) else {
                if !self.shareMacBluetooth {
                    self.bluetoothCoordinator.stopActive()
                    self.activeBluetoothDevice = nil
                }
                return
            }
            let endpoints = list.compactMap { item -> (device: String, bootID: String, port: UInt16)? in
                guard let port = item.bluetooth_hci_port, port > 0 else { return nil }
                return (item.device, item.boot_id, port)
            }
            self.bluetoothCoordinator.sync(runningEndpoints: endpoints, preferredDevice: preferred, enabled: true)
            self.activeBluetoothDevice = self.bluetoothCoordinator.activeDevice
        }
    }
    func select(_ id:String) {
        directEditLoadingID = nil
        appLibrarySection = nil
        showingAllDevices = false
        pendingSheetAfterDetails = nil
        if !filteredDevices.contains(where: { $0.id == id }) { deviceQuery = "" }
        selectionCleared = false; selected = id; details = nil; apps = []; appsNote = nil; load(id)
    }
    func retryDetails() { if let id = selected { load(id) } }
    func load(_ id:String) {
        detailGeneration += 1; let generation = detailGeneration
        detailsLoading = true; detailsError = nil
        call("device.details", ["device":id]) { [weak self] result in
            guard let self, self.selected == id, self.detailGeneration == generation else { return }
            self.detailsLoading = false
            do {
                self.details = try self.decode(result.get(), as:Details.self)
                if let pending = self.pendingSheetAfterDetails, self.details?.device.id == id {
                    self.pendingSheetAfterDetails = nil
                    self.present(pending)
                }
            } catch {
                self.details = nil
                self.detailsError = self.readable(error)
            }
        }
        appListLoader.cancel()
        appsError = nil
        appsNote = nil
        guard devices.first(where:{$0.id == id})?.running == true else {
            apps = lastInstalledApps[id] ?? []
            appsLoading = false
            return
        }
        appsLoading = true
        appListLoader.load(isCurrent: { [weak self] in
            guard let self else { return false }
            return self.selected == id && self.detailGeneration == generation && self.devices.first(where:{$0.id == id})?.running == true
        }, request: { [weak self] done in
            guard let self else { return }
            self.call("app.list", ["device":id]) { result in
                done(result.flatMap { value in Result { try self.decode(value, as:AppList.self) } })
            }
        }, onRetry: { }, completion: { [weak self] result in
            guard let self else { return }
            self.appsLoading = false
            switch result {
            case .success(let list):
                self.rememberApps(list.apps, device: id)
                if list.apps.isEmpty {
                    self.appsNote = nil
                } else if list.metadata_available == false {
                    self.appsNote = self.text("未找到 Android 构建工具，暂以包名显示应用。", "App names and icons need Android build tools; package names are shown.")
                } else if list.incomplete_metadata == true {
                    self.appsNote = self.text("部分应用名称或图标暂不可用。", "Some app names or icons are unavailable.")
                } else { self.appsNote = nil }
            case .failure(let error):
                self.appsError = self.text("无法读取应用列表：", "Could not load apps: ") + error.localizedDescription
            }
        })
    }
    private func loadAppCatalog(dataDirectory: String) {
        let url = URL(fileURLWithPath: dataDirectory).appendingPathComponent("app-catalog.json")
        guard let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode([String: [AndroidApp]].self, from: data) else { return }
        for (device, apps) in stored where lastInstalledApps[device] == nil && (!deviceListLoaded || devices.contains(where: { $0.id == device })) {
            lastInstalledApps[device] = apps
            AvoAppShortcuts.update(apps, device: device)
        }
        if let selected, devices.first(where: { $0.id == selected })?.running != true { apps = lastInstalledApps[selected] ?? [] }
    }

    func rememberApps(_ apps: [AndroidApp], device: String) {
        if selected == device {
            self.apps = apps
            appsError = nil
        }
        lastInstalledApps[device] = apps
        saveAppCatalog()
        AvoAppShortcuts.update(apps, device: device)
    }

    func refreshRunningAppCatalogs() {
        for device in devices where device.running { scheduleAppRefresh(device.id) }
    }

    private func scheduleAppRefresh(_ device: String) {
        appRefreshWork[device]?.cancel()
        catalogLoaders.removeValue(forKey: device)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.appRefreshWork.removeValue(forKey: device)
            guard let engine = self.devices.first(where: { $0.id == device && $0.running }) else { return }
            let loader = AppListLoader<AppList>()
            self.catalogLoaders[device] = loader
            loader.load(isCurrent: { [weak self] in
                self?.devices.contains { $0.id == device && $0.running && $0.boot_id == engine.boot_id } == true
            }, request: { [weak self] done in
                guard let self else { return }
                self.call("app.list", ["device": device]) { result in
                    done(result.flatMap { value in Result { try self.decode(value, as: AppList.self) } })
                }
            }, onRetry: {}, completion: { [weak self] result in
                guard let self else { return }
                self.catalogLoaders.removeValue(forKey: device)
                guard case .success(let list) = result else { return }
                self.rememberApps(list.apps, device: device)
            })
        }
        appRefreshWork[device] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func saveAppCatalog() {
        guard !isAppHost, let dataDirectory, let data = try? JSONEncoder().encode(lastInstalledApps) else { return }
        try? data.write(to: URL(fileURLWithPath: dataDirectory).appendingPathComponent("app-catalog.json"), options: .atomic)
    }

    func openSeparateAppWindow(_ app: AndroidApp, device: String) {
        avoAppWindows.open(app, device: device)
    }

    func rememberOpenedApp(_ app: AndroidApp, device: String) {
        lastOpenedAppDevices[app.package] = device
        UserDefaults.standard.set(lastOpenedAppDevices, forKey: "appLibraryLastOpenedDevices")
        recentPackages.removeAll { $0 == app.package }
        recentPackages.insert(app.package, at: 0)
        if recentPackages.count > 30 { recentPackages.removeLast(recentPackages.count - 30) }
        UserDefaults.standard.set(recentPackages, forKey: "appLibraryRecent")
    }

    private func configureLibrary(_ root: URL) {
        do {
            let prefs = root.appendingPathComponent("app-preferences.json")
            if !FileManager.default.fileExists(atPath: prefs.path) {
                let data = try JSONSerialization.data(withJSONObject: ["favorites": Array(favoritePackages), "devices": appPreferredDevices])
                try data.write(to: prefs, options: .withoutOverwriting)
            }
            let presets = root.appendingPathComponent("sync-presets.json")
            if !FileManager.default.fileExists(atPath: presets.path),
               let data = UserDefaults.standard.data(forKey: "miko.sync.presets") {
                try data.write(to: presets, options: .withoutOverwriting)
            }
        } catch { showError(error) }
        reloadAppPreferences()
        GamepadTuningStore.configure(root) { [weak self] profile in
            self?.call("gamepad.save", profile) { result in
                if case .failure(let error) = result { self?.showError(error) }
            }
        }
    }

    private func reloadAppPreferences() {
        guard let dataDirectory else { return }
        let file = URL(fileURLWithPath: dataDirectory).appendingPathComponent("app-preferences.json")
        do {
            let data = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            favoritePackages = Set(data?["favorites"] as? [String] ?? [])
            appPreferredDevices = data?["devices"] as? [String: String] ?? [:]
        } catch { showError(error) }
    }

    private func saveAppPreference(_ params: [String: Any]) {
        call("app.instance.set", params) { [weak self] result in
            if case .failure(let error) = result { self?.reloadAppPreferences(); self?.showError(error) }
        }
    }

    func setPreferredAppDevice(_ package: String, device: String) {
        call("app.instance.set", ["package": package, "device": device]) { [weak self] result in
            switch result {
            case .success: self?.reloadAppPreferences()
            case .failure(let error): self?.showError(error)
            }
        }
    }

    func reloadAppTitlebarStyles() {
        let styles = titlebarDefaults.dictionary(forKey: "appTitlebarStyles") as? [String: String] ?? [:]
        if styles != appTitlebarStyles { appTitlebarStyles = styles }
    }

    func setAppTitlebarStyle(_ package: String, style: String?) {
        reloadAppTitlebarStyles()
        appTitlebarStyles[package] = style
        titlebarDefaults.set(appTitlebarStyles, forKey: "appTitlebarStyles")
    }

    func toggleFavorite(_ package: String) {
        if favoritePackages.contains(package) { favoritePackages.remove(package) }
        else { favoritePackages.insert(package) }
        saveAppPreference(["package": package, "favorite": favoritePackages.contains(package)])
    }

    func operation(_ method:String, id:String, params:[String:Any] = [:], batchProgress: BatchDeviceOperations.Progress? = nil, batchCompletion: BatchDeviceOperations.Completion? = nil, then: (() -> Void)? = nil, valueCompletion: ((Any) -> Void)? = nil) {
        guard !busy.contains(id) else {
            batchCompletion?(.failure(CenterMessageError(message: text("引擎正忙", "Engine is busy")))); return
        }
        let stopping = method == "device.stop" || method == "device.stop_task"
        if stopping { lifecycle.beginStop(id) }
        busy.insert(id); var args = params; args["device"] = id
        call(method,args,onProgress:{ [weak self] message, job, fraction in
            if let job { self?.ownJobs.insert(job) }
            batchProgress?(message, job, fraction)
        }) { [weak self] result in
            guard let self else { return }
            if stopping { self.lifecycle.finishStop(id) }
            if method == "device.delete", batchCompletion == nil, case .success = result {
                self.verifyDeletion(id, then: then)
                return
            }
            self.busy.remove(id)
            let stopPending = self.lifecycle.pendingWindowStops.contains(id)
            switch result {
            case .success(let value):
                if stopping, stopPending {
                    self.lifecycle.finishWindowStop(id)
                    self.finishClosingPlayer(id)
                }
                if batchCompletion == nil && !(stopping && then != nil) { self.showToast(self.text("操作完成", "Completed")) }
                self.refresh(); self.refreshJobs()
                if self.selected == id && !stopping { self.load(id) }
                if !stopPending { then?() }
                valueCompletion?(value)
                batchCompletion?(.success(()))
            case .failure(let error):
                if stopping, stopPending {
                    self.lifecycle.finishWindowStop(id)
                    self.players[id]?.transport.stoppingDevice = false
                }
                let message = error.localizedDescription
                if batchCompletion != nil {
                    batchCompletion?(.failure(CenterMessageError(message: self.readable(error))))
                } else if method == "file.install", message.contains("INSTALL_FAILED_INSUFFICIENT_STORAGE") {
                    self.showError(self.text("安装失败：引擎空间不足。可释放空间，或新建更大容量的引擎。", "Installation failed: the engine is out of storage. Free some space or create a larger engine."))
                } else if method == "file.install", let apk = args["apk"] as? String,
                          URL(fileURLWithPath: apk).pathExtension.lowercased() == "apk", Self.isSignatureMismatch(message) {
                    self.promptReinstall(device:id, apkPath:apk)
                } else {
                    self.showError(self.readable(error))
                }
                self.refresh(); self.refreshJobs()
            }
            self.drainWindowStop(id)
        }
    }
    static func isSignatureMismatch(_ message: String) -> Bool {
        message.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE")
            || message.contains("INSTALL_FAILED_SHARED_USER_INCOMPATIBLE")
            || message.contains("signatures do not match")
    }
    func rootStartJob(_ id: String) -> String? { lifecycle.startJobs[id] }

    func revertFullRoot(_ id: String) {
        func clearMode() {
            operation("root.set", id: id, params: ["mode": "none"], then: { [weak self] in
                self?.startStoppedDevice(id)
            })
        }
        call("device.details", ["device": id]) { result in
            switch result {
            case .success(let value):
                if (value as? [String: Any])?["running"] as? Bool == true {
                    if self.avoAppWindows.waitForAppWindows(devices: [id], resume: { [weak self = self] in self?.revertFullRoot(id) }) { return }
                    guard self.closePlayerForStop(id) else { return }
                    self.operation("device.stop", id: id, then: clearMode)
                } else {
                    clearMode()
                }
            case .failure(let error): self.showError(self.readable(error))
            }
        }
    }

    func setupFullRoot(_ id:String, name:String) {
        guard !busy.contains(id) else { return }
        busy.insert(id); fullRoot[id] = .running
        func finish(_ result: Result<Any, Error>) {
            busy.remove(id)
            if case .success(let value) = result, let reply = value as? [String: Any], reply["verified"] as? Bool == true {
                fullRoot[id] = .verified("")
                showToast(text("完整 Root 验证成功。", "Full root verified."))
            } else {
                let reason: String
                if case .failure(let error) = result { reason = readable(error) }
                else { reason = text("完整 Root 未通过验证。", "Full root verification failed.") }
                fullRoot[id] = .failed(reason)
                showError(reason)
            }
            refresh(); refreshJobs()
            if selected == id { load(id) }
            drainWindowStop(id)
        }
        func verify() { call("root.verify", ["device": id]) { finish($0) } }
        if let device = devices.first(where: { $0.id == id }), device.running {
            guard device.root.mode == "magisk" else {
                finish(.failure(CenterMessageError(message: text("请先停止引擎，再启用完整 Root。", "Stop the engine before enabling full root."))))
                return
            }
            verify()
            return
        }
        call("root.set", ["device": id, "mode": "magisk"]) { result in
            if case .failure = result { finish(result); return }
            self.busy.remove(id)
            self.startStoppedDevice(id, batchCompletion: { result in
                switch result {
                case .success: self.busy.insert(id); verify()
                case .failure(let error): finish(.failure(error))
                }
            })
        }
    }
    func startAndOpenDevice(_ id: String) {
        guard !busy.contains(id) else { return }
        start(id)
        focusOrOpenDeviceWindow(id)
    }

    func focusOrOpenDeviceWindow(_ id: String) {
        if let player = players[id], player.window != nil {
            if playerDockIcons[id] == nil {
                let dock = AvoAppDockIcon(token: UUID().uuidString, focus: { [weak player] in player?.focusFromMenu() }, close: { [weak player] in player?.window?.performClose(nil) })
                playerDockIcons[id] = dock
                dock.launch(app: AndroidApp(package: id, name: player.displayTitle, icon: nil))
            }
            windowRegistry.clearBackground(id)
            syncHub.markWindowVisible(for: id)
            player.focusFromMenu()
        } else {
            openGame(id)
        }
    }

    /// Opens (or reveals) the device window. A device that is still starting
    /// opens in its booting state and a stopped one in its stopped state, with
    /// the window's Start button wired back to `start(_:)` (parity with the
    /// Slint device tab, which keeps the screen visible in every state).
    func openGame(_ id:String, launch: PlayerLaunchState? = nil, hidden: Bool = false, foregroundStart: Bool = false, onOpen: ((GameWindowController) -> Void)? = nil) {
        guard !lifecycle.pendingWindowStops.contains(id), !lifecycle.stoppingDevices.contains(id) else {
            if hidden { windowRegistry.clearBackground(id) }
            return
        }
        let startupScreen = foregroundStart ? centerWindow?.screen ?? NSScreen.main : nil
        if !hidden {
            windowRegistry.requestVisible(id)
        }
        if let existing = players[id], let window = existing.window {
            windowRegistry.consumeVisible(id)
            if GameReconnectPolicy.permits(disconnected:existing.transport.connectionEnded,
                                           editing:existing.transport.mapping.editing,
                                           recording:existing.transport.recording != .idle,
                                           recordingUnknown:existing.transport.recordingStateUnknown) {
                existing.stopDeviceOnClose = false
                window.performClose(nil)
                if players[id] != nil { existing.stopDeviceOnClose = true }
                guard players[id] == nil else { return }
            } else if !hidden {
                if let startupScreen { existing.centerOnScreen(startupScreen) }
                if foregroundStart { centerWindow?.orderOut(nil); syncActivationPolicy(closing: centerWindow) }
                focusOrOpenDeviceWindow(id)
                onOpen?(existing)
                if foregroundStart { DispatchQueue.main.async { [weak existing] in existing?.focusFromMenu() } }
                return
            } else {
                return
            }
        }
        guard windowRegistry.beginOpening(id) else { return }
        call("device.details", ["device":id]) { [weak self] result in
            guard let self else { return }
            self.windowRegistry.endOpening(id)
            let becameVisible = self.windowRegistry.consumeVisible(id)
            let effectiveHidden = hidden && !becameVisible
            if !hidden && launch != nil && !becameVisible { return }
            guard !self.lifecycle.pendingWindowStops.contains(id), !self.lifecycle.stoppingDevices.contains(id) else {
                if effectiveHidden { self.windowRegistry.clearBackground(id) }
                return
            }
            if effectiveHidden && !self.windowRegistry.isBackground(id) {
                return
            }
            do {
                let details = try self.decode(result.get(), as:Details.self)
                guard let width = Int(details.config["hw.lcd.width"] ?? ""),
                      let height = Int(details.config["hw.lcd.height"] ?? "") else {
                    if effectiveHidden { self.windowRegistry.clearBackground(id) }
                    self.showError(self.text("引擎尚未就绪", "Engine is not ready")); return
                }
                guard let dataDirectory = self.dataDirectory else {
                    if effectiveHidden { self.windowRegistry.clearBackground(id) }
                    self.showError(self.text("无法读取数据目录", "Cannot read the data directory")); return
                }
                let quality: UInt8
                do { quality = try WindowQualityStore(dataDirectory:dataDirectory,device:id,avo:!self.usesCenterFixture).load() }
                catch {
                    if effectiveHidden { self.windowRegistry.clearBackground(id) }
                    self.showError(self.readable(error)); return
                }
                let launchState = self.lifecycle.startingDevices.contains(id)
                    ? PlayerLaunchState.booting(progress: self.bootProgressFraction(for: id),
                                                message: self.progress(for: id) ?? self.text("正在启动引擎…", "Starting the engine…"))
                    : (launch ?? self.playerLaunchState(for: details.device))
                self.windowRegistry.setInitialLaunchState(launchState, for: id)
                let player = GameWindowController()
                #if MIKO_TEST_PLAYER
                let usesTestPlayer = ProcessInfo.processInfo.environment["MIKO_PLAYER_FIXTURE"] == "1"
                #else
                let usesTestPlayer = false
                #endif
                if !usesTestPlayer {
                    player.transport.avoSession = try AvoPlayerSession(model: self, transport: player.transport, name: id,
                                                                       width: width, height: height)
                    player.transport.windowQuality = quality
                    player.transport.otherRecording = { [weak self] in self?.avoAppWindows.recordingApps(device: id).first }
                    player.transport.onRecordingChange = { [weak self] state in
                        if state == .idle { self?.recording.remove(id) }
                        else { self?.recording.insert(id) }
                    }
                    let path = URL(fileURLWithPath: dataDirectory).appendingPathComponent("avo-keymaps/\(id).json")
                    player.transport.mapping.load(path: path.path)
                }
                var feedbackBinding: (leader: String, session: String)?
                player.transport.setBackgroundFrameMode(.saved)
                player.chrome.scriptAction = { [weak self] action, completion in
                    self?.performScriptAction(action, completion: completion)
                }
                player.transport.language = self.language
                player.transport.recordAudio = self.recordAudio
                player.transport.onReconnect = { [weak self] in self?.openGame(id) }
                player.transport.onAdvanced = { [weak self] in self?.openAdvanced(id, name:details.device.name) }
                player.transport.onOpenDeviceSettings = { [weak self, weak player] in
                    guard let window = player?.window else { return }
                    self?.presentDeviceSettings(id, relativeTo: window)
                }
                player.transport.onSyncEvent = { [weak self] seq, ev in
                    self?.syncHub.handleLeaderEvent(from: id, seq: seq, event: ev)
                }
                player.transport.onSyncBusy = { [weak self] msg in
                    guard let self else { return }
                    self.showError(msg.isEmpty ? self.text("正在录制或回放脚本的引擎不能作为跟随端加入同步。", "Engines recording or playing a script cannot join sync as a follower.") : msg)
                    if let session = self.syncHub.session {
                        if session.leader == id || (session.followers.count == 1 && session.followers.first?.device == id) {
                            self.stopSync()
                        } else if session.followers.contains(where: { $0.device == id }) {
                            self.removeSyncFollower(id)
                        }
                    }
                }
                player.transport.onSyncInputFailure = { [weak self] message in
                    self?.syncHub.failFollower(id, message: message)
                }
                player.transport.onSyncGamepadFeedback = { [weak self] session, vibrating in
                    guard let self else { return }
                    if vibrating {
                        guard let sync = self.syncHub.session,
                              sync.followers.contains(where: { $0.device == id }) else { return }
                        feedbackBinding = (sync.leader, session)
                    }
                    guard let binding = feedbackBinding, binding.session == session else { return }
                    self.call("input.gamepad.feedback", ["device": binding.leader, "session": session,
                              "source": id, "vibrating": vibrating]) { _ in }
                    if !vibrating { feedbackBinding = nil }
                }
                player.transport.onSyncBridgeLost = { [weak self] in
                    if let binding = feedbackBinding {
                        self?.call("input.gamepad.feedback", ["device": binding.leader, "session": binding.session,
                                   "source": id, "vibrating": false]) { _ in }
                        feedbackBinding = nil
                    }
                    self?.syncHub.markBridgeLost(for: id)
                }
                player.transport.onSyncLeaderRelease = { [weak self] in
                    self?.syncHub.releaseFollowers(from: id)
                }
                player.transport.onSyncDisplaySizeChanged = { [weak self] frameW, frameH in
                    self?.reportSyncDisplayIfNeeded(id: id, frameWidth: frameW, frameHeight: frameH)
                }
                player.transport.onSyncTakeOver = { [weak self] in self?.setSyncLeader(id) }
                player.transport.onOpenSyncPanel = { [weak self] in self?.openSyncPanel(preselect: [id]) }
                player.transport.onToggleGamepad = { [weak self, weak transport = player.transport] in
                    guard let self, let transport else { return }
                    self.toggleGamepad(for: id, transport: transport)
                }
                player.transport.onStopGamepad = { [weak self, weak transport = player.transport] in
                    guard let self, let transport, let session = transport.gamepadExpectedSession else { return }
                    self.call("input.gamepad.disconnect", ["device": id, "session": session]) { _ in }
                }
                player.transport.onSelectGamepad = { [weak self, weak transport = player.transport] controller in
                    guard let self, let transport else { return }
                    self.toggleGamepad(for: id, transport: transport, controller: controller)
                }
                player.transport.onRefreshGamepads = { [weak self, weak transport = player.transport] in
                    guard let self, let transport, !transport.gamepadRefreshPending else { return }
                    transport.gamepadRefreshPending = true
                    self.call("input.gamepad.list") { [weak self, weak transport] result in
                        guard let self, let transport else { return }
                        transport.gamepadRefreshPending = false
                        switch result {
                        case .success(let value):
                            if let controllers = GamepadController.parseList(value) {
                                transport.gamepads = controllers
                                transport.gamepadListError = nil
                            } else {
                                transport.gamepadListError = self.text("无法读取手柄列表", "Could not read game controller list")
                            }
                        case .failure(let error):
                            transport.gamepadListError = OperationMessages.error(error.localizedDescription, language: self.language)
                        }
                    }
                }
                player.transport.onRefreshGamepadStatus = { [weak self, weak transport = player.transport] in
                    guard let self, let transport, transport.linkState.isRunning, !transport.gamepadStatusPending,
                          transport.gamepadState == .connected || transport.gamepadRecovering || transport.gamepadPanelOpen,
                          transport.gamepadState != .connecting else { return }
                    let previous = transport.gamepadState
                    let wasRecovering = transport.gamepadRecovering
                    transport.gamepadStatusPending = true
                    self.call("input.gamepad.get", ["device": id]) { [weak transport] result in
                        guard let transport else { return }
                        transport.gamepadStatusPending = false
                        guard transport.gamepadState == previous, transport.gamepadRecovering == wasRecovering,
                              case .success(let value) = result, let dict = value as? [String: Any],
                              let connected = dict["connected"] as? Bool else { return }
                        transport.gamepadRecovering = dict["recovering"] as? Bool ?? false
                        if dict["mode"] as? String == "touch" {
                            transport.gamepadMode = .touch
                            transport.gamepadExpectedSession = dict["session"] as? String
                        } else {
                            if transport.gamepadMode == .touch && transport.gamepadExpectedSession != nil { transport.finishGamepadCapture() }
                            if connected { transport.gamepadMode = .native }
                        }
                        if connected { transport.gamepadState = .connected }
                        else if transport.gamepadState != .failed { transport.gamepadState = .disconnected }
                    }
                }
                player.transport.avoSession?.configureGamepadControls()
                player.transport.startGamepadStatusPolling()
                if details.device.running, player.transport.avoSession == nil {
                    self.call("input.gamepad.get", ["device": id]) { result in
                        if player.transport.gamepadState == .disconnected,
                           case .success(let value) = result,
                           let dict = value as? [String: Any],
                           let connected = dict["connected"] as? Bool {
                            player.transport.gamepadState = connected ? .connected : .disconnected
                            player.transport.gamepadRecovering = dict["recovering"] as? Bool ?? false
                            if dict["mode"] as? String == "touch" {
                                player.transport.gamepadMode = .touch
                                player.transport.gamepadExpectedSession = dict["session"] as? String
                            } else if connected { player.transport.gamepadMode = .native }
                        }
                    }
                }
                player.onWarning = { [weak self] message in self?.showError(message) }
                player.canClose = { [weak self] in
                    guard let self, self.recording.contains(id) else { return true }
                    self.showError(self.text("请先停止录屏并等待保存完成。", "Stop recording and wait for it to be saved first."))
                    return false
                }
                player.onStopRequested = { [weak self] in self?.stopAfterWindowClose(id) }
                player.onClose = { [weak self, weak player] in
                    self?.playerDockIcons.removeValue(forKey: id)?.close()
                    if player?.transport.gamepadMode == .touch {
                        player?.transport.stopGamepadCapture()
                    }
                    player?.transport.stopGamepadStatusPolling()
                    if let frame = player?.transport.lastFrame { self?.rememberThumbnail(frame, device: id) }
                    self?.syncHub.unregisterBridge(for: id)
                    self?.windowRegistry.clearBackground(id)
                    self?.windowRegistry.removePlayer(id)
                    self?.onPlayersChanged?()
                    if player?.stopDeviceOnClose == true, let self, !self.stopping,
                       let session = self.syncHub.session,
                       session.followers.contains(where: { $0.device == id }),
                       self.devices.contains(where: { $0.id == id && $0.running }) {
                        self.syncHub.applySession(session)
                    }
                }
                self.windowRegistry.setPlayer(player, for: id)
                player.open(device:id,width:width,height:height,executable:self.bridgeExecutable,displayName:details.device.name,quality:quality,dataDirectory:dataDirectory,
                            launch: launchState, hidden: effectiveHidden, centeredOn: startupScreen,
                            onStartDevice: { [weak self] in self?.start(id) })
                if !effectiveHidden {
                    let dock = AvoAppDockIcon(token: UUID().uuidString, focus: { [weak player] in player?.focusFromMenu() }, close: { [weak player] in player?.window?.performClose(nil) })
                    self.playerDockIcons[id] = dock
                    dock.launch(app: AndroidApp(package: id, name: details.device.name, icon: nil))
                }
                if foregroundStart && player.window?.isVisible == true {
                    self.centerWindow?.orderOut(nil)
                    self.syncActivationPolicy(closing: self.centerWindow)
                    DispatchQueue.main.async { [weak player] in player?.focusFromMenu() }
                }
                player.transport.onForegroundChanged = { [weak self, weak player] in
                    guard let self else { return }
                    self.call("app.list", ["device": id]) { [weak self, weak player] result in
                        guard let self, let player, case .success(let value) = result,
                              let list = try? self.decode(value, as: AppList.self) else { return }
                        player.transport.mapping.appNames = Dictionary(uniqueKeysWithValues: list.apps.filter { $0.name != $0.package }.map { ($0.package, $0.name) })
                    }
                }
                self.syncHub.registerBridge(player.transport, for: id, background: effectiveHidden)
                onOpen?(player)
                self.onPlayersChanged?()
            } catch {
                if effectiveHidden { self.windowRegistry.clearBackground(id) }
                self.showError(self.readable(error))
            }
        }
    }

    private func toggleGamepad(for id: String, transport: PlayerTransport, controller: Int? = nil) {
        if transport.gamepadRecovering && controller == nil {
            if transport.gamepadMode == .touch { transport.stopGamepadCapture(); return }
            call("input.gamepad.disconnect", ["device": id]) { [weak self] result in
                if case .failure(let error) = result { self?.showError(error.localizedDescription) }
            }
            return
        }
        switch transport.gamepadState {
        case .disconnected, .failed:
            guard let controller else { return }
            transport.gamepadState = .connecting
            let calibration = transport.gamepads.first(where: { $0.id == controller }).map {
                GamepadTuningStore.load(controller: $0, package: transport.mapping.foregroundPackage).parameters
            } ?? GamepadTuning().parameters
            var hasConnected = false
            let method = transport.gamepadMode == .touch ? "input.gamepad.capture" : "input.gamepad.connect"
            let captureSession = transport.gamepadMode == .touch ? transport.beginGamepadCapture() : nil
            var parameters: [String: Any] = ["device": id, "controller": controller, "calibration": calibration]
            if let captureSession { parameters["session"] = captureSession }
            call(method, parameters, onProgress: { [weak self, weak transport] progressMessage, _, _ in
                guard let self, let transport else { return }
                if let captureSession, transport.gamepadExpectedSession != captureSession { return }
                if progressMessage == "miko.gamepad.disconnected" {
                    transport.gamepadRecovering = true
                    transport.onStatus?(self.text("手柄已断开：物理手柄连接中断", "Controller disconnected: physical controller unavailable"))
                }
                let next = transport.gamepadState.receivingProgress(progressMessage, recovering: transport.gamepadRecovering)
                if next != transport.gamepadState {
                    transport.gamepadState = next
                    if progressMessage == "miko.gamepad.ready" {
                        transport.gamepadRecovering = false
                        if !hasConnected { transport.onStatus?(self.text("已连接游戏手柄", "Game controller connected")) }
                        hasConnected = true
                    }
                }
            }) { [weak self, weak transport] result in
                guard let self, let transport else { return }
                if let captureSession, transport.gamepadExpectedSession != captureSession { return }
                let wasConnected = hasConnected || transport.gamepadState == .connected
                if captureSession != nil { transport.finishGamepadCapture() }
                transport.gamepadRecovering = false
                switch result {
                case .failure(let error):
                    transport.gamepadState = wasConnected ? .disconnected : .failed
                    if wasConnected && error.localizedDescription == "cancelled" {
                        transport.onStatus?(self.text("手柄已断开：手柄转发已取消", "Controller disconnected: forwarding was cancelled"))
                        break
                    }
                    let message = OperationMessages.error(error.localizedDescription, language: self.language)
                    transport.onStatus?(message)
                    self.showError(message)
                case .success(let value):
                    transport.gamepadState = .disconnected
                    let reason = (value as? [String: Any])?["ended"] as? String
                    let message: String
                    switch reason {
                    case "unplugged": message = self.text("手柄已断开：物理手柄连接中断", "Controller disconnected: physical controller unavailable")
                    case "identity_ambiguous": message = self.text("手柄已断开：无法区分同型号手柄", "Controller disconnected: identical controllers cannot be distinguished")
                    case "input_failed": message = self.text("手柄已断开：手柄输入中断", "Controller disconnected: controller input failed")
                    case "device_stopped": message = self.text("手柄已断开：模拟器输入不可用", "Controller disconnected: emulator input unavailable")
                    default:
                        message = captureSession != nil && transport.gamepadManualTakeover
                            ? self.text("手柄已断开：手动输入已接管", "Controller disconnected: manual input took over")
                            : self.text("已断开游戏手柄", "Game controller disconnected")
                    }
                    transport.onStatus?(message)
                }
            }
        case .connected:
            if transport.gamepadMode == .touch { transport.stopGamepadCapture(); break }
            call("input.gamepad.disconnect", ["device": id]) { [weak self, weak transport] result in
                guard let self, let transport else { return }
                switch result {
                case .success:
                    break // The forwarding job reports disconnection after release.
                case .failure(let error):
                    transport.gamepadState = .connected
                    let message = OperationMessages.error(error.localizedDescription, language: self.language)
                    transport.onStatus?(message)
                    self.showError(message)
                }
            }
        case .connecting:
            break
        }
    }
    /// A recording list can target any running device, including one whose
    /// player window is not open yet. Wait for its existing bridge to connect.
    private func performScriptAction(_ action: PlayerScriptAction, completion: @escaping (Bool) -> Void) {
        let running = devices.filter { $0.running }
        guard !running.isEmpty else {
            showError(text("请先启动引擎。", "Start an engine first."))
            completion(false)
            return
        }
        let target: Device
        if let activeLeader = syncHub.session?.leader,
           let leaderDevice = running.first(where: { $0.id == activeLeader }) {
            target = leaderDevice
        } else if running.count == 1 {
            target = running[0]
        } else {
            let alert = NSAlert()
            alert.messageText = text("选择目标引擎", "Choose an engine")
            alert.informativeText = text("选择要录制或回放操作的引擎。", "Choose the engine for recording or playback.")
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
            picker.isBordered = false
            picker.addItems(withTitles: running.map(\.name))
            alert.accessoryView = picker
            alert.addButton(withTitle: text("继续", "Continue"))
            alert.addButton(withTitle: text("取消", "Cancel"))
            guard alert.runOwnedModal() == .alertFirstButtonReturn else { completion(false); return }
            target = running[picker.indexOfSelectedItem]
        }
        if players[target.id] == nil || players[target.id]?.transport.connectionEnded == true {
            openGame(target.id)
        }
        func waitForPlayer(_ remaining: Int) {
            guard let device = self.devices.first(where: { $0.id == target.id }), device.running else {
                self.showError(self.text("引擎已停止。", "The engine has stopped.")); completion(false); return
            }
            if let player = self.players[target.id], player.transport.linkState.isRunning {
                let transport = player.transport
                guard transport.syncRole != .follower else {
                    self.showError(self.text("跟随端同步中无法录制或回放，请在主控端操作。", "Followers cannot record or play scripts during sync. Use the leader device instead."))
                    completion(false); return
                }
                guard transport.scriptRecording == .idle && transport.scriptPlayback == .idle else {
                    self.showError(self.text("目标引擎正在录制或回放。", "The selected engine is already recording or playing."))
                    completion(false); return
                }
                switch action {
                case .record: transport.scriptRecordStart()
                case .play(let script, let options):
                    guard PlayerScriptPrompts.confirmCompatibility(script, transport: transport) else { completion(false); return }
                    transport.scriptPlayStart(id: script.id, options: options)
                }
                if let window = player.window {
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    window.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                completion(true)
                return
            }
            guard remaining > 0 else {
                self.showError(self.text("无法连接目标引擎。", "Could not connect to the selected engine."))
                completion(false); return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitForPlayer(remaining - 1) }
        }
        waitForPlayer(150)
    }

    func openAdvanced(_ id:String, name:String, root:Bool = false, section:Int? = nil,
                      relativeTo requestedOwner:NSWindow? = nil) {
        let owner = requestedOwner ?? NSApp.keyWindow ?? centerWindow
        NSApp.activate(ignoringOtherApps: true)
        if let existing = windowRegistry.tool(id) {
            existing.present(relativeTo: owner, root: root, section: section)
        } else {
            let controller = DeviceToolsPanelController(model: self, id: id, name: name, root: root)
            controller.onClose = { [weak self] in self?.windowRegistry.removeTool(id) }
            windowRegistry.setTool(controller, for: id)
            controller.present(relativeTo: owner, root: root, section: section)
        }
    }
    func closeDeviceTools(_ id: String) { windowRegistry.tool(id)?.close() }
    func reconnectAfterRestart(_ id:String) {
        guard let player = players[id], GameReconnectPolicy.permits(disconnected:player.transport.connectionEnded,
                editing:player.transport.mapping.editing,recording:player.transport.recording != .idle,
                recordingUnknown:player.transport.recordingStateUnknown) else { return }
        openGame(id)
    }
    func isPlayerOpen(_ id:String) -> Bool { players[id] != nil }
    func isStartingDevice(_ id: String) -> Bool { lifecycle.startingDevices.contains(id) }
    func canCancelStart(_ id: String) -> Bool {
        lifecycle.startingDevices.contains(id) && !lifecycle.pendingWindowStops.contains(id)
    }
    func rememberThumbnail(_ frame: CGImage, device id: String) {
        let scale = min(128.0 / CGFloat(frame.width), 224.0 / CGFloat(frame.height), 1)
        let width = max(1, Int(CGFloat(frame.width) * scale))
        let height = max(1, Int(CGFloat(frame.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.interpolationQuality = .high
        context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        if let thumbnail = context.makeImage() { deviceThumbnails[id] = thumbnail }
    }
    var hasPlayers: Bool { !players.isEmpty }

    func arrangePlayerWindows() {
        var displays: [ObjectIdentifier: (NSScreen, [((CGRect) -> Void, DeviceWindowLayoutSpec)])] = [:]
        var skipped = 0
        var arranged = 0
        let mainWindows = players.sorted(by: { $0.key < $1.key }).compactMap { _, controller in
            controller.window.map { ($0, controller.gridLayoutSpec()) }
        }
        let windows = mainWindows + avoAppWindows.layoutWindows
        for (window, layout) in windows where window.isVisible || window.isMiniaturized {
            guard let spec = layout,
                  let screen = window.screen ?? centerWindow?.screen ?? NSScreen.main else { skipped += 1; continue }
            let key = ObjectIdentifier(screen)
            if displays[key] == nil { displays[key] = (screen, []) }
            displays[key]?.1.append(({ frame in
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.setFrame(frame, display: true)
            }, spec))
        }
        avoAppWindows.visitRemoteLayouts { screen, spec, apply in
            guard let screen, let spec else { skipped += 1; return }
            let key = ObjectIdentifier(screen)
            if displays[key] == nil { displays[key] = (screen, []) }
            displays[key]?.1.append((apply, spec))
        }
        for (_, (screen, entries)) in displays {
            guard let frames = DeviceWindowLayout.frames(specs: entries.map { $0.1 }, visible: screen.visibleFrame) else {
                skipped += entries.count; continue
            }
            for (entry, frame) in zip(entries, frames) {
                entry.0(frame)
                arranged += 1
            }
        }
        if skipped > 0 {
            showError(text("已排列 \(arranged) 个窗口，跳过 \(skipped) 个。请退出全屏或画中画，或减少窗口数量。", "Arranged \(arranged), skipped \(skipped). Exit full screen or picture in picture, or reduce the number of windows."))
        } else if arranged > 0 {
            showToast(text("已排列 \(arranged) 个窗口", "Arranged \(arranged) windows"))
        } else {
            showError(text("没有可排列的窗口。", "No windows to arrange."))
        }
    }
    var hasActiveRecording: Bool { players.values.contains { $0.transport.recording != .idle } }
    func closePlayers() {
        androidWidgets.closeAll()
        for (id, player) in Array(players) {
            player.stopDeviceOnClose = false
            player.window?.performClose(nil)
            if players[id] === player { player.stopDeviceOnClose = true }
        }
        _ = avoAppWindows.closeForQuit()
    }
    func closePlayerForStop(_ id:String) -> Bool {
        if avoAppWindows.hostedWindow?.needsAttentionBeforeStop == true || players[id].map({ $0.transport.scriptRecording != .idle }) == true {
            showError(text("请先完成操作录制或保存修改。", "Finish recording or save changes first."))
            return false
        }
        if recording.contains(id) || players[id]?.transport.recording != .idle && players[id] != nil {
            showError(text("请先停止录屏并等待保存完成。", "Stop recording and wait for it to be saved first.")); return false
        }
        let player = players[id]
        player?.stopDeviceOnClose = false
        player?.window?.performClose(nil)
        if players[id] != nil { player?.stopDeviceOnClose = true }
        if players[id] != nil { showError(text("请先关闭游戏窗口。", "Close the game window first.")); return false }
        androidWidgets.close(device: id)
        return avoAppWindows.close(device: id)
    }
    func stop(_ id:String) {
        guard !busy.contains(id) || canCancelStart(id) else { return }
        if avoAppWindows.waitForAppWindows(devices: [id], resume: { [weak self] in self?.stop(id) }) { return }
        if lifecycle.startingDevices.contains(id) {
            guard canCancelStart(id), closePlayerForStop(id) else { return }
            windowRegistry.consumeVisible(id)
            stopAfterWindowClose(id)
            return
        }
        guard !busy.contains(id) else { return }
        guard closePlayerForStop(id) else { return }
        operation("device.stop",id:id)
    }
    private func prepareBatchStop(_ devices: [String]) -> Bool {
        for id in devices {
            if busy.contains(id) {
                showError(text("引擎正忙", "Engine is busy"))
                return false
            }
            let player = players[id]
            if recording.contains(id) || player.map({ $0.transport.recording != .idle || $0.transport.scriptRecording != .idle }) == true {
                showError(text("请先停止录制并等待保存完成。", "Stop recording and wait for it to finish saving."))
                return false
            }
            if player?.transport.mapping.hasUnsavedChanges == true || player?.window?.attachedSheet != nil ||
                avoAppWindows.needsAttentionBeforeStop(device: id) {
                showError(text("请先处理引擎窗口中的录制、未保存的修改或对话框。", "Finish recordings, resolve unsaved edits or dismiss dialogs in the engine windows first."))
                return false
            }
        }
        return true
    }

    private func scheduleBatchRead(after delay: TimeInterval) {
        let session = bridgeSession
        let poll = DispatchWorkItem { [weak self] in
            guard let self, self.bridgeSession == session, !self.stopping, !self.migratingStorage,
                  self.bridge.isRunning, self.bridge.canWrite else { return }
            self.refreshRemoteBatch()
        }
        batchPoll = poll
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: poll)
    }

    private func refreshRemoteBatch(_ method: String = "batch.status", _ params: [String: Any] = [:]) {
        guard !batchMutationPending else { return }
        batchMutationPending = method != "batch.status"
        batchPoll?.cancel()
        batchRequest += 1
        let request = batchRequest
        sendCenterRequest(method, params, onProgress: nil, readTimeout: method == "batch.status" ? 10 : nil) { [weak self] result in
            guard let self, request == self.batchRequest else { return }
            self.batchMutationPending = false
            switch result {
            case .failure(let error):
                if method != "batch.status" {
                    self.showError(self.readable(error))
                    self.refreshRemoteBatch()
                } else if self.bridge.isRunning, self.bridge.canWrite {
                    self.scheduleBatchRead(after: 1)
                }
            case .success(let value):
                self.batchOperations.applyRemote(value)
                if self.batchOperations.remoteOperation == "stop", method != "batch.status" {
                    self.batchStopJob = self.batchOperations.remoteID
                    self.batchStopDevices = Set(params["devices"] as? [String] ?? [params["device"] as? String].compactMap { $0 })
                }
                if let job = self.batchStopJob, job == self.batchOperations.remoteID {
                    for row in self.batchOperations.results where row.status == .succeeded && self.batchStopDevices.remove(row.id) != nil {
                        _ = self.closePlayerForStop(row.id)
                    }
                }
                if !self.batchOperations.running || self.batchStopJob != self.batchOperations.remoteID {
                    self.batchStopDevices.removeAll()
                    self.batchStopJob = nil
                }
                self.batchOperations.cancelRemote = { [weak self] job in
                    self?.call("jobs.cancel", ["job": job]) { result in
                        if case .failure(let error) = result { self?.showError(self?.readable(error) ?? error.localizedDescription) }
                        self?.refreshRemoteBatch()
                    }
                }
                self.batchOperations.retryRemote = { [weak self] job, device in
                    guard let self else { return }
                    if self.batchOperations.remoteOperation == "stop" {
                        guard self.prepareBatchStop([device]) else { return }
                        if self.avoAppWindows.waitForAppWindows(devices: [device], resume: { [weak self] in
                            self?.batchOperations.retryRemote?(job, device)
                        }) { return }
                    }
                    self.refreshRemoteBatch("batch.retry", ["id": job, "device": device])
                }
                if self.batchOperations.running {
                    self.scheduleBatchRead(after: 0.4)
                }
            }
        }
    }

    func beginBatch(_ action: BatchDeviceOperation, ids: Set<String>) {
        let targets = devices.filter { ids.contains($0.id) }.map { ($0.id, $0.name) }
        if !usesCenterFixture {
            let devices = targets.map { $0.0 }
            guard !devices.isEmpty, !batchOperations.running else { return }
            var params: [String: Any] = ["devices": devices]
            switch action {
            case .start(let interval): params["operation"] = "start"; params["interval_s"] = Int(interval)
            case .stop:
                guard prepareBatchStop(devices) else { return }
                if avoAppWindows.waitForAppWindows(devices: ids, resume: { [weak self] in
                    self?.beginBatch(action, ids: ids)
                }) { return }
                params["operation"] = "stop"
            case .install(let path): params["operation"] = "install"; params["apk"] = path
            case .clone: params["operation"] = "clone"
            case .delete: params["operation"] = "delete"
            }
            refreshRemoteBatch("batch.submit", params)
            return
        }
        var cloneNames = Set(devices.map { $0.name.lowercased() })
        batchOperations.begin(action, devices: targets, execute: { [weak self] action, id, progress, completion in
            guard let self else { completion(.failure(CenterMessageError(message: "Center closed"))); return }
            guard let device = self.devices.first(where: { $0.id == id }) else {
                completion(.failure(CenterMessageError(message: self.text("找不到引擎", "Engine not found")))); return
            }
            switch action {
            case .start:
                guard device.stopped || device.running else { completion(.failure(CenterMessageError(message: self.text("引擎状态不允许启动", "Engine cannot be started in its current state")))); return }
                self.start(id, batchProgress: progress, batchCompletion: completion)
            case .stop:
                if device.stopped { completion(.success(())); return }
                guard !self.busy.contains(id), self.closePlayerForStop(id) else {
                    completion(.failure(CenterMessageError(message: self.text("引擎正忙或运行窗口未能关闭", "Engine is busy or its window could not close")))); return
                }
                self.operation("device.stop_task", id: id, batchProgress: progress, batchCompletion: completion)
            case .install(let path):
                guard device.running else { completion(.failure(CenterMessageError(message: self.text("引擎未运行", "Engine is not running")))); return }
                self.operation("file.install_task", id: id, params: ["apk": path, "replace": true], batchProgress: progress, batchCompletion: completion)
            case .clone:
                guard device.stopped else { completion(.failure(CenterMessageError(message: self.text("请先停止引擎", "Stop the engine before cloning")))); return }
                cloneNames.formUnion(self.devices.map { $0.name.lowercased() })
                let name = BatchCloneNaming.next(source: device.name, reserved: &cloneNames)
                self.operation("device.clone_task", id: id, params: ["name": name], batchProgress: progress, batchCompletion: completion)
            case .delete:
                guard device.stopped else {
                    completion(.failure(CenterMessageError(message: self.text("请先停止引擎", "Stop the engine before deleting")))); return
                }
                self.operation("device.delete", id: id, batchProgress: progress, batchCompletion: completion)
            }
        }, cancelJob: { [weak self] job in
            self?.call("jobs.cancel", ["job": job]) { [weak self] result in
                if case .failure(let error) = result { self?.showError(self?.readable(error) ?? error.localizedDescription) }
            }
        })
    }
    private func stopAfterWindowClose(_ id: String) {
        guard lifecycle.requestWindowStop(id) else { return }
        objectWillChange.send()
        players[id]?.transport.stoppingDevice = true
        if busy.contains(id) {
            cancelStartingDeviceIfPossible(id)
        } else {
            drainWindowStop(id)
        }
    }
    private func finishClosingPlayer(_ id: String) {
        guard let player = players[id] else { return }
        player.stopDeviceOnClose = false
        player.window?.performClose(nil)
        if players[id] != nil { player.stopDeviceOnClose = true }
    }
    private func cancelStartingDeviceIfPossible(_ id: String) {
        guard let job = lifecycle.jobToCancel(for: id) else { return }
        call("jobs.cancel", ["job": job]) { [weak self] result in
            if case .failure(let error) = result { self?.showError(self?.readable(error) ?? error.localizedDescription) }
        }
    }
    @discardableResult private func drainWindowStop(_ id: String) -> Bool {
        guard lifecycle.pendingWindowStops.contains(id), !busy.contains(id) else { return false }
        operation("device.stop", id: id)
        return true
    }
    func start(_ id:String, batchProgress: BatchDeviceOperations.Progress? = nil, batchCompletion: BatchDeviceOperations.Completion? = nil) {
        guard let device = devices.first(where: { $0.id == id }) else { batchCompletion?(.failure(CenterMessageError(message: text("找不到引擎", "Engine not found")))); return }
        guard !busy.contains(id) else { batchCompletion?(.failure(CenterMessageError(message: text("引擎正忙", "Engine is busy")))); return }
        if device.running {
            if let batchCompletion {
                call("avo.status", ["device": id, "hold_active": true]) { result in
                    batchCompletion(result.map { _ in () })
                }
            }
            return
        }
        startStoppedDevice(id, batchProgress: batchProgress, batchCompletion: batchCompletion)
    }

    private func startStoppedDevice(_ id: String, restarting: Bool = false,
                                    batchProgress: BatchDeviceOperations.Progress? = nil,
                                    batchCompletion: BatchDeviceOperations.Completion? = nil) {
        busy.insert(id)
        lifecycle.beginStart(id)
        let booting = PlayerLaunchState.booting(progress: bootProgressFraction(for: id),
                                                message: self.text("正在启动引擎…", "Starting the engine…"))
        if players[id] != nil { applyLaunchState(booting, to: id) }
        let params: [String:Any] = ["device": id]
        call(restarting ? "device.restart" : "device.start", params, onProgress: { [weak self] message, job, fraction in
            guard let self else { return }
            if let job {
                self.ownJobs.insert(job)
                self.lifecycle.recordStartJob(job, for: id)
                self.cancelStartingDeviceIfPossible(id)
            }
            batchProgress?(message, job, fraction)
            let text = message.isEmpty ? self.text("正在启动引擎…", "Starting the engine…")
                                       : OperationMessages.progress(message, language: self.language)
            if !self.lifecycle.pendingWindowStops.contains(id) {
                self.applyLaunchState(.booting(progress: self.bootProgressFraction(for: id), message: text), to: id)
            }
        }) { [weak self] result in
            guard let self else { return }
            self.busy.remove(id)
            self.lifecycle.finishStart(id)
            let stopPending = self.lifecycle.pendingWindowStops.contains(id)
            switch result {
            case .success:
                if self.refusedStartBudget?.deviceID == id { self.refusedStartBudget = nil }
                if !stopPending {
                    self.applyLaunchState(.running, to: id)
                    if batchCompletion == nil {
                        self.showToast(restarting ? self.text("引擎已重启。", "Engine restarted.") : self.text("引擎已启动。", "Engine started."))
                    }
                }
            case .failure(let error):
                if stopPending {
                    self.lifecycle.finishWindowStop(id)
                    self.finishClosingPlayer(id)
                }
                let reason: String
                if let failure = error as? CenterMessageError, failure.code == "resource_exhausted",
                   let data = failure.data, let refusal = try? self.decode(data, as: BudgetRefusal.self) {
                    self.refusedStartBudget = (id, refusal)
                    reason = refusal.message(language: self.language)
                } else {
                    reason = self.readable(error)
                }
                if !stopPending { self.applyLaunchState(.stopped(reason: reason), to: id) }
                if batchCompletion == nil && (!stopPending || error.localizedDescription != "cancelled") { self.showError(reason) }
            }
            self.refresh(); self.refreshJobs()
            if self.selected == id { self.load(id) }
            self.drainWindowStop(id)
            switch result {
            case .success: batchCompletion?(.success(()))
            case .failure(let error): batchCompletion?(.failure(CenterMessageError(message: self.readable(error))))
            }
        }
    }
    func restart(_ id:String) {
        guard !busy.contains(id) else { return }
        // An independent toolbox cannot see the other players or outlive its own window.
        if let requestHostRestart { requestHostRestart(id); return }
        if avoAppWindows.waitForAppWindows(devices: [id], resume: { [weak self] in self?.restart(id) }) { return }
        guard closePlayerForStop(id) else { return }
        startStoppedDevice(id, restarting: true)
    }
    private func reportSyncDisplayIfNeeded(id: String, frameWidth: Int, frameHeight: Int) {
        guard let session = syncHub.session,
              frameWidth > 0, frameHeight > 0 else { return }
        let size = SyncDisplaySize(width: frameWidth, height: frameHeight)
        if session.leader == id {
            guard session.leader_display != size else { return }
        } else if let follower = session.followers.first(where: { $0.device == id }) {
            guard follower.display != size else { return }
        } else {
            return
        }
        call("sync.report", [
            "device": id,
            "display": ["width": size.width, "height": size.height],
        ]) { _ in }
    }

    func reportCurrentSyncLeaderDisplay() {
        guard let id = syncHub.session?.leader, let transport = players[id]?.transport else { return }
        reportSyncDisplayIfNeeded(id: id, frameWidth: transport.frameWidth, frameHeight: transport.frameHeight)
    }

    func estimateStorageMigration(to destination: String, completion: @escaping (Result<StorageEstimateInfo, Error>) -> Void) {
        call("center.storage.estimate", ["destination": destination]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                do {
                    completion(.success(try self.decode(value, as: StorageEstimateInfo.self)))
                } catch {
                    completion(.failure(error))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    func migrateStorage(to destination: String,
                        onProgress: @escaping (String, Double?) -> Void,
                        completion: @escaping (Result<StorageMigrationInfo, Error>) -> Void) {
        if hasActiveRecording || !recording.isEmpty || hasActiveJobs {
            completion(.failure(CenterMessageError(message: text("请先等待当前录屏和后台任务完成。", "Wait for active recordings and background jobs to finish first."))))
            return
        }
        guard !migratingStorage else {
            completion(.failure(CenterMessageError(message: text("正在迁移设备数据。", "Storage migration is already in progress."))))
            return
        }
        closePlayers()
        if hasPlayers || avoAppWindows.hasBlockingWindows {
            completion(.failure(CenterMessageError(message: text("请先关闭所有引擎窗口。", "Close all engine windows first."))))
            return
        }
        windowRegistry.closeAllTools()
        syncPanel.close()

        migratingStorage = true
        stopHeartbeat()
        call("center.storage.migrate", ["destination": destination], onProgress: { [weak self] msg, _, progress in
            guard let self else { return }
            let translated = OperationMessages.progress(msg, language: self.language)
            onProgress(translated, progress)
        }) { [weak self] result in
            guard let self else { return }
            self.migratingStorage = false
            self.restartBridgeAfterMigration()
            switch result {
            case .success(let value):
                do {
                    let info = try self.decode(value, as: StorageMigrationInfo.self)
                    self.showToast(self.text("引擎数据已迁移到新位置。", "Engine data migrated to the new location."))
                    completion(.success(info))
                } catch {
                    completion(.failure(error))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func restartBridgeAfterMigration() {
        guard !stopping else { return }
        bridgeSession &+= 1
        reconnectAttempt = 0
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil
        catalogLoaders.values.forEach { $0.cancel() }; catalogLoaders.removeAll()
        appRefreshWork.values.forEach { $0.cancel() }; appRefreshWork.removeAll()
        failPendingRequests()
        bridge.stopWriting()
        bridge.terminate()
        do {
            try startBridge()
            bootstrapBridge()
            connection = .online
            onlineSince = Date()
            startHeartbeat()
        } catch {
            scheduleReconnect()
        }
    }

    func close() {
        stopping = true
        bluetoothCoordinator.stopActive()
        androidWidgets.closeAll()
        avoClipboard.setRunning(false)
        avoAppWindows.closeAll()
        syncPanel.close()
        windowRegistry.closeAllTools()
        panelCoordinator.shutdown()
        overlayCoordinator.shutdown()
        paletteWindow?.close(); paletteWindow = nil
        taskPanel?.close(); taskPanel = nil
        deviceSheetPanel?.dismissPanel(immediately: true); deviceSheetPanel = nil
        settingsWindow?.close(); settingsWindow = nil
        systemStatusWindow?.close(); systemStatusWindow = nil
        engineManagementWindow?.close(); engineManagementWindow = nil
        let flowWindows = flowEditorWindows; flowEditorWindows = []
        flowWindows.forEach { $0.close() }
        requests.cancelDeadlines()
        stopHeartbeat()
        jobsTimer?.invalidate(); jobsTimer = nil
        toastDismissWork?.cancel(); toastDismissWork = nil
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil
        appSearch.reset()
        bridge.stopWriting()
    }
}
