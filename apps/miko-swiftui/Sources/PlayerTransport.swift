// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// A small, opt-in measurement sample carried with its matching image. It never
/// retains frame pixels or asks CGDataProvider to copy a full image for a probe.
struct PlayerFrameProbeSample {
    let receivedAt: TimeInterval
    let red: Double
    let green: Double
    let blue: Double
}

// This prototype intentionally requires an explicit device and data directory.
// It never starts, stops, or changes the configuration of an emulator.
final class PlayerTransport: ObservableObject, SyncBridgeTarget {
    enum RecordingState { case idle, starting, recording, stopping }

    @Published var recording: RecordingState = .idle {
        didSet {
            if recording == .idle { recordingStartedAt = nil }
            if recording != oldValue { onRecordingChange?(recording) }
        }
    }
    @Published var connectionEnded = false
    @Published var stoppingDevice = false
    @Published var recordingStateUnknown = false
    @Published var language = 1
    @Published var recordAudio = true
    @Published var outputVolume = 100
    @Published var outputVolumeBusy = false
    var onRefreshOutputVolume: (() -> Void)?
    var onSetOutputVolume: ((Int) -> Void)?
    /// What the window shows when there is no live frame (booting/stopped/lost).
    @Published private(set) var linkState: PlayerLinkState = .connecting
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var dropHover: PlayerDrop.Label?
    @Published private(set) var reinstallPrompt: PlayerReinstallPrompt?
    @Published private(set) var frameWidth = 0
    @Published private(set) var frameHeight = 0
    @Published var windowQuality: UInt8 = 1
    @Published var windowQualityPending = false
    @Published private(set) var device: String?
    @Published private(set) var dataDirectory: String?

    // MARK: Operation recordings (docs/player-scripts.md)
    enum ScriptRecordingState: Equatable { case idle, recording, paused }
    enum ScriptPlaybackState: Equatable { case idle, playing, paused }
    @Published var gamepadState: GamepadState = .disconnected
    @Published var gamepadMode: GamepadInputMode = .native
    @Published var gamepadRecovering = false
    @Published var gamepads: [GamepadController] = []
    @Published var gamepadListError: String?
    var gamepadRefreshPending = false
    var onRefreshGamepads: (() -> Void)?
    var onRefreshGamepadStatus: (() -> Void)?
    var gamepadStatusPending = false
    var gamepadPanelOpen = false
    @Published var gamepadTestOnly = false {
        didSet { if oldValue != gamepadTestOnly { onGamepadTestChanged?() } }
    }
    var onGamepadTestChanged: (() -> Void)?
    private var gamepadStatusTimer: Timer?
    var onSelectGamepad: ((Int) -> Void)?
    var onToggleGamepad: (() -> Void)?
    var onStopGamepad: (() -> Void)?
    var onGamepadEvent: (([String: Any]) -> Void)?
    var onGamepadReset: (() -> Void)?
    /// Optional observer used by the player lifecycle regression fixture.
    var inputObserver: (([String: Any]) -> Void)?
    private var gamepadAccepting = false
    var gamepadManualTakeover = false
    var gamepadExpectedSession: String?
    private var gamepadSequence: UInt64 = 0
    private var gamepadLastEvent: TimeInterval?
    private var gamepadLastStatusPoll: TimeInterval?

    private func resetGamepadEvents() {
        gamepadSequence = 0
        gamepadLastEvent = nil
        onGamepadReset?()
    }

    func beginGamepadCapture() -> String {
        resetGamepadEvents()
        onReleasePlayerInput?()
        gamepadAccepting = true
        gamepadManualTakeover = false
        let session = UUID().uuidString.lowercased()
        gamepadExpectedSession = session
        gamepadLastEvent = ProcessInfo.processInfo.systemUptime
        return session
    }

    @discardableResult func stopGamepadCapture() -> Bool {
        guard gamepadAccepting || gamepadExpectedSession != nil else { return false }
        stopAcceptingGamepadEvents()
        onStopGamepad?()
        return true
    }

    func finishGamepadCapture() {
        stopAcceptingGamepadEvents()
        gamepadExpectedSession = nil
    }

    private func stopAcceptingGamepadEvents() {
        guard gamepadAccepting else { return }
        gamepadAccepting = false
        resetGamepadEvents()
        onReleasePlayerInput?()
    }

    func takeOverGamepadMapping() {
        guard gamepadMode == .touch, gamepadAccepting else { return }
        gamepadManualTakeover = true
        stopGamepadCapture()
        onStatus?(t("手柄已断开：手动输入已接管", "Controller disconnected: manual input took over", language))
    }

    private func releaseInputAfterFailure() {
        let captureWillRelease = gamepadMode == .touch && gamepadAccepting
        if gamepadMode == .touch { stopGamepadCapture() }
        if !captureWillRelease { onReleasePlayerInput?() }
    }

    func handleInputFailure(_ detail: String) {
        releaseInputAfterFailure()
        let message = t("输入失败，已停止发送并尝试释放触点：", "Input failed; sending stopped and release was attempted: ", language) + detail
        if syncRole == .follower { onSyncInputFailure?(message) }
        else if syncRole == .leader { onSyncBusy?(message) }
        onStatus?(message)
        send(["type": "input_reset"])
    }

    func receiveGamepadEvent(_ data: [String: Any]) {
        guard gamepadMode == .touch, gamepadAccepting, let session = data["session"] as? String,
              let sequenceNumber = data["sequence"] as? NSNumber,
              let event = data["event"] as? [String: Any] else { return }
        let sequence = sequenceNumber.uint64Value
        guard session == gamepadExpectedSession else { return }
        guard sequence == gamepadSequence + 1 else {
            stopGamepadCapture()
            return
        }
        gamepadSequence = sequence
        gamepadLastEvent = ProcessInfo.processInfo.systemUptime
        if event["kind"] as? String == "ended" {
            gamepadState = .disconnected
            gamepadRecovering = event["reason"] as? String == "unplugged"
            if gamepadRecovering {
                gamepadLastEvent = nil
                onGamepadReset?()
                onReleasePlayerInput?()
            } else {
                stopAcceptingGamepadEvents()
            }
            return
        }
        onGamepadEvent?(event)
    }

    func startGamepadStatusPolling() {
        gamepadStatusTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if self.gamepadMode == .touch, let last = self.gamepadLastEvent, now - last > 1 {
                self.stopGamepadCapture()
            }
            if self.gamepadLastStatusPoll.map({ now - $0 >= 1 }) ?? true {
                self.gamepadLastStatusPoll = now
                self.onRefreshGamepadStatus?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        gamepadStatusTimer = timer
    }

    func stopGamepadStatusPolling() {
        gamepadStatusTimer?.invalidate()
        gamepadStatusTimer = nil
        gamepadLastStatusPoll = nil
    }

    /// Scripts listed by the bridge (`script_list` / `saved` notifications).
    @Published private(set) var scripts: [PlayerScriptSummary] = []
    @Published private(set) var scriptRecording: ScriptRecordingState = .idle
    @Published private(set) var scriptPlayback: ScriptPlaybackState = .idle
    /// Current/total loop for the player HUD (`count == 0` means infinite).
    @Published private(set) var scriptPlaybackLoop = 0
    @Published private(set) var scriptPlaybackTotal = 0
    @Published private(set) var scriptPlaybackName: String?
    @Published private(set) var scriptPlaybackID: String?
    @Published private(set) var scriptPlaybackAction: Int?
    @Published private(set) var scriptPlaybackMode: PlaybackMode = .count
    @Published private(set) var scriptRecordingStartedAt: Date?
    @Published private(set) var scriptRecordedEvents = 0
    @Published private(set) var scriptRecordFinishing = false
    @Published private(set) var scriptError: String?
    @Published private(set) var scriptEditorID: String?
    @Published private(set) var scriptEditorRevision: String?
    @Published private(set) var scriptEditorName = ""
    @Published private(set) var scriptActions: [PlayerScriptActionRow] = []
    var scriptPlaybackActive: Bool { scriptPlayback != .idle }

    @Published var workflowStatus: String?
    var onOpenWorkflow: (() -> Void)?

    // MARK: Multi-device input synchronizer (D45)
    @Published var syncRole: PlayerSyncRole = .off
    var syncButtonTitle: String {
        switch syncRole {
        case .off: return t("同步器", "Synchronizer", language)
        case .leader: return t("同步器 · 主控", "Sync · Leader", language)
        case .follower: return t("同步器 · 跟随端", "Sync · Follower", language)
        }
    }
    @Published var syncFollowerLocked: Bool = false
    @Published var syncMemberCount: Int = 0
    @Published var syncLockedHintVisible: Bool = false
    var onSyncEvent: ((Int, [String: Any]) -> Void)?
    var onSyncBusy: ((String) -> Void)?
    var onSyncInputFailure: ((String) -> Void)?
    var onSyncTakeOver: (() -> Void)?
    var onOpenSyncPanel: (() -> Void)?
    var onSyncBridgeLost: (() -> Void)?
    var onSyncGamepadFeedback: ((String, Bool) -> Void)?
    var onSyncLeaderRelease: (() -> Void)?
    var onSyncDisplaySizeChanged: ((Int, Int) -> Void)?
    private var syncLockedHintWorkItem: DispatchWorkItem?
    var syncDeviceID: String? { device }

    /// Per-device rebindable shortcuts, loaded by the window controller.
    let shortcuts = GameShortcutsStore()
    let mapping = KeyMappingStore()

    var onFrame: ((CGImage, Int) -> Void)?
    var onReleasePlayerInput: (() -> Void)?
    var onForegroundChanged: (() -> Void)?
    private(set) var lastFrame: CGImage?
    var onStatus: ((String) -> Void)?
    var otherRecording: (() -> String?)?
    var onRecordingChange: ((RecordingState) -> Void)?
    var onFrameSize: ((Int, Int) -> Void)?
    /// Optional measurement hooks. Normal app launches leave these nil.
    /// Decode runs on the reader queue; draw runs on the main queue.
    var measureDecodedFrame: ((DecodedFrame) -> PlayerFrameProbeSample)?
    var onMeasuredFramePresented: ((PlayerFrameProbeSample) -> Void)?
    var onFrameDrawn: (() -> Void)?
    var onFrameReplaced: (() -> Void)?
    var bridgeProcessIdentifier: Int32? { process?.processIdentifier }
    var avoSession: AvoPlayerSession?
    var onReconnect: (() -> Void)?
    var onAdvanced: (() -> Void)?
    var onOpenDeviceSettings: (() -> Void)?
    var onPixelPerfect: (() -> Void)?
    var onFitScreen: (() -> Void)?
    var onStartDevice: (() -> Void)?
    var onDataDirectory: ((String) -> Void)?

    private var process: Process?
    private var input: Pipe?
    private var frames: Pipe?
    private var diagnostics: Pipe?
    private let inputQueue = DispatchQueue(label: "miko.prototype.input")
    #if MIKO_TEST_PLAYER
    private let decoder = FrameDecoder()
    private let decoderLock = NSLock()
    #endif
    private var pendingFrame: (CGImage, Int, PlayerFrameProbeSample?)?
    private var frameScheduled = false
    private let frameLock = NSLock()
    private var diagnosticBuffer = Data()
    private var lastDiagnostic = ""
    private var generation = UUID()
    private var stopping = false
    private var startParameters: (device: String, width: Int, height: Int, executable: String, quality: UInt8)?
    private var stats = PlayerFrameStats()
    private var reinstallAPK: URL?
    private var pendingUninstallAPK: URL?
    private let pasteboard: NSPasteboard = {
        if let name = ProcessInfo.processInfo.environment["MIKO_PROTOTYPE_TEST_PASTEBOARD"], !name.isEmpty {
            return NSPasteboard(name: NSPasteboard.Name(name))
        }
        return .general
    }()
    private var copySequence = 0
    private var pendingCopy: (id: Int, changeCount: Int)?
    private var didReceiveFrame = false

    // MARK: Display visibility (decode gating)
    //
    // The window controller writes the latest AppKit visibility on the main
    // thread; the frame reader queue reads it before creating any CGImage. A
    // dedicated lock keeps that read cheap and independent from `frameLock`.
    private let visibilityLock = NSLock()
    private var framePolicy = PlayerFramePolicy()

    /// Whether decoded frames should currently be turned into CGImages and
    /// handed to the window. Frames are always parsed so the bridge never
    /// blocks on a full stdout pipe.
    var displayVisible: Bool {
        visibilityLock.lock()
        defer { visibilityLock.unlock() }
        return framePolicy.canPresent
    }

    /// Called on the main thread from the player window's occlusion/order
    /// notifications. Hiding drops any pending image so a restored window can
    /// only show a frame decoded after it became visible again.
    func setDisplayVisible(_ visible: Bool) {
        visibilityLock.lock()
        let wasPresenting = framePolicy.canPresent
        framePolicy.visible = visible
        let changed = wasPresenting && !framePolicy.canPresent
        visibilityLock.unlock()
        guard changed else { return }
        frameLock.lock()
        pendingFrame = nil
        frameLock.unlock()
    }

    func setDisplayForeground(_ foreground: Bool) {
        visibilityLock.lock()
        framePolicy.foreground = foreground
        visibilityLock.unlock()
    }

    func setBackgroundFrameMode(_ mode: BackgroundFrameMode) {
        visibilityLock.lock()
        let wasPresenting = framePolicy.canPresent
        framePolicy.mode = mode
        let changed = wasPresenting && !framePolicy.canPresent
        visibilityLock.unlock()
        if changed {
            frameLock.lock()
            pendingFrame = nil
            frameLock.unlock()
        }
    }

    private func shouldDecodeFrame() -> Bool {
        visibilityLock.lock()
        defer { visibilityLock.unlock() }
        return framePolicy.shouldDecode(at: ProcessInfo.processInfo.systemUptime)
    }

    /// Records how to reach this device without opening a stream, so a window
    /// opened for a stopped/booting device can start streaming later
    /// (`applyLaunchState(.running)`).
    func prepareStreaming(device: String, width: Int, height: Int, executable: String, quality: UInt8 = 1) {
        self.device = device
        startParameters = (device, width, height, executable, quality)
    }

    func start(device: String, width: Int, height: Int, executable: String, quality: UInt8 = 1) throws {
        prepareStreaming(device: device, width: width, height: height, executable: executable, quality: quality)
        try launch()
    }

    private func launch() throws {
        if let avoSession {
            if !avoSession.isActive {
                linkState = .connecting
                avoSession.start()
            }
            return
        }
        #if MIKO_TEST_PLAYER
        guard let parameters = startParameters, process == nil else { return }
        stopping = false
        connectionEnded = false
        didReceiveFrame = false
        lastDiagnostic = ""
        diagnosticBuffer.removeAll()
        decoder.reset()
        let token = UUID()
        generation = token
        let child = Process(), stdin = Pipe(), framePipe = Pipe(), diagnosticPipe = Pipe()
        child.executableURL = URL(fileURLWithPath: parameters.executable)
        child.arguments = [parameters.device, String(parameters.width), String(parameters.height), String(parameters.quality)]
        child.standardInput = stdin
        child.standardOutput = framePipe
        child.standardError = diagnosticPipe
        framePipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            self?.consumeFrames(data)
        }
        diagnosticPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.consumeDiagnostics(data, generation: token)
            }
        }
        child.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, !self.stopping else { return }
                self.processEnded()
            }
        }
        process = child
        input = stdin
        frames = framePipe
        diagnostics = diagnosticPipe
        try child.run()
        linkState = .connecting
        onStatus?(t("正在连接设备…", "Connecting to the device…", language))
        #else
        throw CenterMessageError(message: t("无法连接引擎。", "Unable to connect to the engine.", language))
        #endif
    }

    /// Starts pulling frames for a device the caller already reported running.
    func beginStreaming() {
        guard process == nil else { return }
        do { try launch() }
        catch { startFailed(error) }
    }

    private func startFailed(_ error: Error) {
        connectionEnded = true
        linkState = .disconnected(reason: error.localizedDescription)
        onStatus?(t("无法启动桥接：", "Unable to start the connection: ", language) + error.localizedDescription)
    }

    private func processEnded() {
        // Diagnostics already queued on the main thread belong to the ended
        // stream and must not put an interrupted recording back into motion.
        generation = UUID()
        process = nil
        input = nil
        frames = nil
        diagnostics = nil
        releaseInputAfterFailure()
        connectionEnded = true
        linkState = PlayerExitClassifier.classify(diagnostic: lastDiagnostic)
        let scriptInterrupted = scriptRecording != .idle || scriptPlayback != .idle
        onStatus?(scriptInterrupted ? t("连接中断，操作录制或回放已停止。", "Connection lost; recording or playback stopped.", language) : "")
        markRecordingInterrupted()
        resetScriptSession()
        if syncRole != .off {
            syncRole = .off
            syncFollowerLocked = false
            syncLockedHintVisible = false
            onSyncBridgeLost?()
        }
        reconnectPromptIfEditing()
    }

    /// A script recording/playback lives inside the bridge process: when the
    /// stream ends, no script can still be running. Clear the UI state so the
    /// HUD cannot stay on a dead connection.
    private func resetScriptSession() {
        scriptRecording = .idle
        scriptPlayback = .idle
        scriptRecordingStartedAt = nil
        scriptRecordedEvents = 0
        scriptRecordFinishing = false
        scriptPlaybackMode = .count
        scriptPlaybackLoop = 0
        scriptPlaybackTotal = 0
        scriptPlaybackName = nil
        scriptPlaybackID = nil
        scriptPlaybackAction = nil
    }

    /// The recording job belongs to the daemon. Losing its reporting stream
    /// cannot establish that the file was saved, but must release the UI's
    /// pending phase so the window can close. Keep the uncertainty explicit.
    private func markRecordingInterrupted() {
        guard recording != .idle else { return }
        recordingStateUnknown = true
        recording = .idle
        onStatus?(t("连接已结束，请在引擎管理中确认录屏状态。",
                    "Connection ended. Check the recording status in Engine Manager.",
                    language))
    }

    private func reconnectPromptIfEditing() {
        // The state card disables Reconnect while an edit or recording is open;
        // this hint explains why, using the same policy as the center.
        if mapping.editing {
            onStatus?(t("请先保存或取消键位编辑。", "Save or cancel the key-mapping edit first", language))
        }
    }

    /// Applies a state the device center owns (device starting or stopped).
    func applyLaunchState(_ state: PlayerLaunchState) {
        switch state {
        case .running:
            connectionEnded = false
            if process == nil {
                beginStreaming()
            } else if !didReceiveFrame {
                linkState = .connecting
            }
        case .booting(let progress, let message):
            onStatus?("")
            markRecordingInterrupted()
            stopProcess()
            connectionEnded = false
            linkState = .booting(progress: progress.map { min(1, max(0, $0)) }, message: message)
        case .stopped(let reason):
            onStatus?("")
            markRecordingInterrupted()
            stopProcess()
            connectionEnded = false
            linkState = .stopped(reason: reason)
        }
    }

    func reconnect() {
        guard GameReconnectPolicy.permits(disconnected: linkState.canReconnect || connectionEnded,
                                          editing: mapping.editing,
                                          recording: recording != .idle,
                                          recordingUnknown: recordingStateUnknown) else { return }
        if let onReconnect {
            // The center uses this flag to retire the disconnected controller.
            // Only a successful new stream may clear it.
            onReconnect()
            return
        }
        beginStreaming()
    }

    func startDevice() { onStartDevice?() }

    func sendSyncMode(
        role: String,
        lock: Bool,
        leader: String?,
        leaderDisplay: SyncDisplaySize?,
        adaptation: String,
        syncKeyboard: Bool,
        syncText: Bool,
        syncToolKeys: Bool
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncRole = PlayerSyncRole(rawValue: role) ?? .off
            self.syncFollowerLocked = (self.syncRole == .follower && lock)
            if self.syncRole != .follower || !lock {
                self.syncLockedHintVisible = false
            }
        }
        var payload: [String: Any] = [
            "type": "sync_mode",
            "role": role,
            "lock": lock,
            "adaptation": adaptation,
            "sync_keyboard": syncKeyboard,
            "sync_text": syncText,
            "sync_tool_keys": syncToolKeys,
        ]
        if let leader {
            payload["leader"] = leader
        }
        if let leaderDisplay {
            payload["leader_display"] = [
                "width": leaderDisplay.width,
                "height": leaderDisplay.height,
            ]
        }
        send(payload)
    }

    func sendSyncInput(seq: Int, event: [String: Any]) {
        if event["type"] as? String == "gamepad" {
            var payload = event
            payload["type"] = "sync_gamepad"
            send(payload)
            return
        }
        send([
            "type": "sync_input",
            "seq": seq,
            "event": event,
        ])
    }

    func sendNativeGamepadLeader(_ data: [String: Any]) {
        var payload = data
        payload.removeValue(forKey: "device")
        payload["type"] = "sync_gamepad_leader"
        send(payload)
    }

    func sendSyncRelease() {
        send(["type": "sync_release"])
    }

    func showSyncLockedHint() {
        syncLockedHintWorkItem?.cancel()
        syncLockedHintVisible = true
        let work = DispatchWorkItem { [weak self] in
            self?.syncLockedHintVisible = false
        }
        syncLockedHintWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func send(_ message: [String: Any]) {
        if let type = message["type"] as? String, PlayerInputOwnership.releasesBeforeToolbarAction(type) {
            if gamepadMode == .touch && gamepadAccepting { takeOverGamepadMapping() }
            else { onReleasePlayerInput?() }
        }
        inputObserver?(message)
        if let avoSession { avoSession.receive(message); return }
        guard JSONSerialization.isValidJSONObject(message),
              let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        inputQueue.async { [weak self] in
            guard let self, let process = self.process, process.isRunning, let input = self.input else { return }
            var line = data
            line.append(10)
            try? input.fileHandleForWriting.write(contentsOf: line)
        }
    }

    /// Writes one command synchronously; only used while tearing the bridge
    /// down so a pending async write cannot lose the final script stop.
    private func sendBestEffort(_ message: [String: Any]) {
        if let avoSession { avoSession.receive(message); return }
        guard JSONSerialization.isValidJSONObject(message),
              let data = try? JSONSerialization.data(withJSONObject: message),
              let process, process.isRunning, let input else { return }
        var line = data
        line.append(10)
        try? input.fileHandleForWriting.write(contentsOf: line)
    }

    func noteInput(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        stats.recordInput(at: now)
    }

    func frameSnapshot() -> PlayerFrameStats.Snapshot {
        stats.snapshot(at: ProcessInfo.processInfo.systemUptime)
    }

    func setDropHover(_ url: URL?) {
        guard let url else { dropHover = nil; return }
        if PlayerDrop.isPackage(url) {
            dropHover = PlayerDrop.Label(title: t("释放以选择操作", "Drop to choose an action", language),
                                         body: t("安装应用或仅发送文件", "Install the app or send the file only", language))
        } else {
            dropHover = PlayerDrop.label(for: PlayerDrop.classify(url), device: device ?? "", language: language)
        }
    }

    // MARK: Commands

    func chooseScreenshot() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = t("miko 截图.png", "miko screenshot.png", language)
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        send(["type": "screenshot", "path": url.path])
        onStatus?(t("正在保存截图…", "Saving the screenshot…", language))
    }

    func toggleRecording() {
        guard !recordingStateUnknown else {
            onStatus?(t("录屏状态未知，请在引擎管理中确认。", "Recording status unknown. Check it in Engine Manager.", language))
            return
        }
        switch recording {
        case .idle:
            if let app = otherRecording?() {
                onStatus?(t("请先在「\(app)」窗口停止录屏。", "Stop recording in the \(app) window first.", language))
                return
            }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.mpeg4Movie]
            panel.nameFieldStringValue = t("miko 录屏.mp4", "miko recording.mp4", language)
            guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
            guard !FileManager.default.fileExists(atPath: url.path) else {
                onStatus?(t("录屏文件已存在，请选择新文件名。", "The recording file already exists. Choose a new name.", language))
                return
            }
            let includeAudio = recordAudio
            recording = .starting
            recordingStartedAt = Date()
            onStatus?(t("正在启动录屏…", "Starting the recording…", language))
            send(["type": "start_recording", "path": url.path, "audio": includeAudio])
        case .recording:
            recording = .stopping
            onStatus?(t("正在保存录屏…", "Saving the recording…", language))
            send(["type": "stop_recording"])
        case .starting, .stopping:
            break
        }
    }

    func chooseFile(apkOnly: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if apkOnly { panel.allowedContentTypes = PlayerDrop.packageTypes }
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        if apkOnly {
            sendFile(url)
        } else { pushFile(url) }
    }

    func pushFile(_ url: URL) {
        send(["type": "push", "path": url.path])
        onStatus?(t("正在发送文件…", "Sending the file…", language))
    }

    func sendFile(_ url: URL) {
        guard url.isFileURL else {
            onStatus?(t("请选择有效的本地文件路径", "Choose a valid local file path", language))
            return
        }
        if url.pathExtension.lowercased() == "apk" { reinstallAPK = url }
        send(["type": "send_file", "path": url.path])
        onStatus?(PlayerDrop.isPackage(url)
                  ? t("正在安装应用…", "Installing the app…", language)
                  : t("正在发送文件…", "Sending the file…", language))
    }

    /// Confirms a signature-conflict reinstall: inspect the APK to find its
    /// package, uninstall it (data is lost) and install the APK again.
    func confirmReinstall() {
        guard let prompt = reinstallPrompt else { return }
        reinstallPrompt = nil
        guard !prompt.apkPath.isEmpty else {
            onStatus?(t("无法确定要重装的应用；请重新选择 APK。", "Cannot tell which app to reinstall. Choose the APK again.", language))
            return
        }
        pendingUninstallAPK = URL(fileURLWithPath: prompt.apkPath)
        send(["type": "app_inspect", "path": prompt.apkPath])
        onStatus?(t("正在检查应用包名…", "Checking the app package…", language))
    }

    func cancelReinstall() { reinstallPrompt = nil }

    func paste() {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            onStatus?(t("Mac 剪贴板中没有可粘贴的文本", "The Mac clipboard has no text to paste", language))
            return
        }
        send(["type": "paste", "text": text])
    }

    func copy(cut: Bool) {
        copySequence += 1
        let id = copySequence
        pendingCopy = (id, pasteboard.changeCount)
        send(["type": cut ? "cut" : "copy", "request_id": id])
        // The bridge answers from the Android clipboard stream; tell the user
        // when no new Android clipboard event arrives instead of staying silent.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, let pending = self.pendingCopy, pending.id == id else { return }
            self.pendingCopy = nil
            self.onStatus?(t("复制超时：Android 剪贴板没有更新。", "Copy timed out: the Android clipboard did not update.", self.language))
        }
    }

    // MARK: Operation recording commands (docs/player-scripts.md)

    func scriptRecordStart() {
        scriptRecordedEvents = 0
        clearScriptError()
        send(["type": "script_record_start"])
    }

    func scriptRecordPause() { send(["type": "script_record_pause"]) }

    func scriptRecordResume() { send(["type": "script_record_resume"]) }

    func scriptRecordStop(name: String) {
        guard !scriptRecordFinishing else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 80 else { return }
        scriptRecordFinishing = true
        send(["type": "script_record_stop", "name": value])
    }

    func scriptRecordCancel() { send(["type": "script_record_cancel"]) }

    func scriptList() { send(["type": "script_list"]) }

    func scriptActionsGet(id: String) {
        scriptEditorID = nil
        scriptEditorRevision = nil
        scriptActions = []
        clearScriptError()
        send(["type": "script_actions_get", "id": id])
    }

    func scriptActionDelete(id: String, index: Int) {
        guard scriptEditorID == id, let revision = scriptEditorRevision else { return }
        send(["type": "script_action_delete", "id": id, "revision": revision, "index": index])
    }

    func scriptActionWait(id: String, index: Int, milliseconds: Int) {
        guard scriptEditorID == id, let revision = scriptEditorRevision,
              milliseconds >= 0, milliseconds <= 86_400_000 else { return }
        send(["type": "script_action_wait", "id": id, "revision": revision, "index": index, "wait_ms": milliseconds])
    }

    func scriptActionMove(id: String, from: Int, to: Int) {
        guard scriptEditorID == id, let revision = scriptEditorRevision else { return }
        send(["type": "script_action_move", "id": id, "revision": revision, "from": from, "to": to])
    }

    func scriptActionGesture(id: String, index: Int, x: Double, y: Double, endX: Double, endY: Double, duration: Int) {
        guard scriptEditorID == id, let revision = scriptEditorRevision else { return }
        send(["type": "script_action_gesture", "id": id, "revision": revision, "index": index, "x": x, "y": y, "end_x": endX, "end_y": endY, "duration_ms": duration])
    }

    func scriptActionCall(id: String, fragment: String) {
        guard scriptEditorID == id, let revision = scriptEditorRevision else { return }
        send(["type": "script_action_call", "id": id, "revision": revision, "script": fragment])
    }

    func scriptDelete(id: String) { send(["type": "script_delete", "id": id]) }

    func scriptRename(id: String, name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 80 else { return }
        send(["type": "script_rename", "id": id, "name": value])
    }

    func scriptImport(path: String) { send(["type": "script_import", "path": path]) }

    func scriptExport(id: String, path: String) {
        send(["type": "script_export", "id": id, "path": path])
    }

    func scriptPlayStart(id: String, options: PlaybackOptions) {
        clearScriptError()
        onReleasePlayerInput?()
        scriptPlaybackMode = options.mode
        send(["type": "script_play_start", "id": id, "options": options.jsonObject])
    }

    func scriptPlayDefault(id: String) {
        clearScriptError()
        onReleasePlayerInput?()
        send(["type": "script_play_start", "id": id])
    }

    func scriptPlayPause() { send(["type": "script_play_pause"]) }

    func scriptPlayResume() { send(["type": "script_play_resume"]) }

    func scriptPlayStop() { send(["type": "script_play_stop"]) }

    func clearScriptError() { scriptError = nil }

    @discardableResult
    func stop() -> Bool {
        onReleasePlayerInput?()
        // Closing the window exits the bridge; send the script stop first so
        // the recorder/player can release held inputs cleanly.
        if scriptRecording != .idle { sendBestEffort(["type": "script_record_cancel"]) }
        if scriptPlayback != .idle { sendBestEffort(["type": "script_play_stop"]) }
        resetScriptSession()
        stopping = true
        stopProcess()
        return true
    }

    func avoPresentedFrame() {
        linkState = .running
        connectionEnded = false
        didReceiveFrame = true
        onStatus?("")
    }

    func avoFramePresented(width: Int, height: Int, rotation: Int) {
        stats.recordFrame(width: width, height: height, rotation: rotation,
                          at: ProcessInfo.processInfo.systemUptime)
    }

    func avoFrameSize(_ size: NSSize) {
        frameWidth = Int(size.width)
        frameHeight = Int(size.height)
        onFrameSize?(frameWidth, frameHeight)
    }

    func avoRecordingStarted() {
        recording = .recording
        onStatus?(t("正在录屏", "Recording", language))
    }

    func avoRecordingFinished(_ result: Result<AvoScreenRecorder.Saved, Error>, includeAudio: Bool) {
        recording = .idle
        recordingStateUnknown = false
        switch result {
        case .success(let movie):
            if includeAudio && !movie.audio {
                onStatus?(t("录屏已保存，但设备音频不可用。", "Recording saved, but device audio was unavailable.", language))
            } else if includeAudio && !movie.audioReceived {
                onStatus?(t("录屏已保存，但未收到设备音频。", "Recording saved, but no device audio was received", language))
            } else {
                onStatus?(t("录屏已保存", "Recording saved", language))
            }
        case .failure(let error):
            onStatus?(t("录屏失败：", "Recording failed: ", language) + error.localizedDescription)
        }
    }

    private func stopProcess() {
        avoSession?.stop()
        stopping = true
        generation = UUID()
        frames?.fileHandleForReading.readabilityHandler = nil
        diagnostics?.fileHandleForReading.readabilityHandler = nil
        try? input?.fileHandleForWriting.close()
        let child = process
        process = nil
        input = nil
        frames = nil
        diagnostics = nil
        if child?.isRunning == true { child?.terminate() }
    }

    // MARK: Frame and diagnostic streams

    #if MIKO_TEST_PLAYER
    private func consumeFrames(_ data: Data) {
        decoderLock.lock()
        defer { decoderLock.unlock() }
        let valid = autoreleasepool {
            decoder.consume(data, shouldDecode: { shouldDecodeFrame() }) { frame in
                // Visibility may have changed while a frame was being read.
                // The stream keeps flowing even when presentation is skipped.
                guard displayVisible else {
                    frameLock.lock()
                    pendingFrame = nil
                    frameLock.unlock()
                    return
                }
                let measurement = measureDecodedFrame?(frame)
                let width = frame.width, height = frame.height, rotation = frame.rotation
                let pixels = frame.pixels
                guard let provider = CGDataProvider(data: pixels as CFData),
                      let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
                frameLock.lock()
                if pendingFrame != nil { onFrameReplaced?() }
                pendingFrame = (image, rotation, measurement)
                let schedule = !frameScheduled
                if schedule { frameScheduled = true }
                frameLock.unlock()
                if schedule {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.frameLock.lock()
                        let frame = self.pendingFrame
                        self.pendingFrame = nil
                        self.frameScheduled = false
                        self.frameLock.unlock()
                        guard let frame, self.displayVisible else { return }
                        self.display(frame.0, width: width, height: height, rotation: frame.1, measurement: frame.2)
                    }
                }
            }
        }
        if !valid { stop() }
    }

    #endif

    private func display(_ image: CGImage, width: Int, height: Int, rotation: Int, measurement: PlayerFrameProbeSample?) {
        lastFrame = image
        stats.recordFrame(width: width, height: height, rotation: rotation,
                          at: ProcessInfo.processInfo.systemUptime)
        if !didReceiveFrame {
            didReceiveFrame = true
            connectionEnded = false
            linkState = .running
        }
        if frameWidth != width || frameHeight != height {
            frameWidth = width
            frameHeight = height
            onFrameSize?(width, height)
            onSyncDisplaySizeChanged?(width, height)
        }
        onFrame?(image, rotation)
        if let measurement { onMeasuredFramePresented?(measurement) }
    }

    private func consumeDiagnostics(_ data: Data, generation token: UUID) {
        diagnosticBuffer.append(data)
        while let newline = diagnosticBuffer.firstIndex(of: 10) {
            let line = String(decoding: diagnosticBuffer.prefix(upTo: newline), as: UTF8.self)
            diagnosticBuffer.removeSubrange(...newline)
            if !line.isEmpty { lastDiagnostic = line }
            handleDiagnostic(line, generation: token)
        }
    }

    private func handleDiagnostic(_ line: String, generation token: UUID) {
        if line.hasPrefix("MIKO_CLIPBOARD:") {
            let payload = String(line.dropFirst("MIKO_CLIPBOARD:".count))
            if let data = payload.data(using: .utf8),
               let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let id = value["request_id"] as? Int, let text = value["text"] as? String {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, let pending = self.pendingCopy, pending.id == id else { return }
                    self.pendingCopy = nil
                    guard self.pasteboard.changeCount == pending.changeCount else {
                        self.onStatus?(t("Mac 剪贴板已变化，请重新复制", "The Mac clipboard changed. Copy again", self.language))
                        return
                    }
                    self.pasteboard.clearContents()
                    self.pasteboard.setString(text, forType: .string)
                }
            }
        } else if line.hasPrefix("MIKO_FOREGROUND:") {
            let payload = String(line.dropFirst("MIKO_FOREGROUND:".count))
            if let data = payload.data(using: .utf8),
               let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let package = result["package"] as? String {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.updateForegroundApp(package, isLauncher: result["is_launcher"] as? Bool)
                }
            }
        } else if line.hasPrefix("MIKO_MAPPING_PATH:") {
            let payload = String(line.dropFirst("MIKO_MAPPING_PATH:".count))
            if let data = payload.data(using: .utf8),
               let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let path = result["path"] as? String {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.mapping.load(path: path)
                    let url = URL(fileURLWithPath: path)
                    let root = url.deletingLastPathComponent().deletingLastPathComponent().path
                    self.dataDirectory = root
                    self.onDataDirectory?(root)
                    let prefs = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("gui-prefs.json")
                    if let data = try? Data(contentsOf: prefs),
                       let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                       let value = object["language"] as? Int, (0...1).contains(value) {
                        self.language = value
                    }
                }
            }
        } else if line.hasPrefix("MIKO_RECORD:") {
            let payload = String(line.dropFirst("MIKO_RECORD:".count))
            if let data = payload.data(using: .utf8),
               let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let state = result["state"] as? String, let message = result["message"] as? String {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    switch state {
                    case "recording":
                        self.recording = .recording
                        if self.recordingStartedAt == nil { self.recordingStartedAt = Date() }
                    case "finished", "failed":
                        self.recording = .idle
                        self.recordingStateUnknown = false
                    case "stop_failed":
                        if self.recording == .stopping { self.recording = .recording }
                    default:
                        break
                    }
                    self.onStatus?(message)
                }
            }
        } else if line.hasPrefix("MIKO_APP:") {
            let payload = String(line.dropFirst("MIKO_APP:".count))
            guard let data = payload.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                let ok = result["ok"] as? Bool == true
                switch result["op"] as? String {
                case "inspect":
                    if ok, let package = result["package"] as? String, !package.isEmpty {
                        self.send(["type": "app_uninstall", "package": package])
                        self.onStatus?(t("正在卸载旧版本…", "Uninstalling the installed version…", self.language))
                    } else {
                        self.pendingUninstallAPK = nil
                        self.onStatus?(self.appFailureMessage(result["message"] as? String))
                    }
                case "uninstall":
                    if ok {
                        guard let apk = self.pendingUninstallAPK else {
                            let package = result["package"] as? String ?? ""
                            self.onStatus?(t("已卸载 %@", "Uninstalled %@", self.language)
                                .replacingOccurrences(of: "%@", with: package))
                            return
                        }
                        self.pendingUninstallAPK = nil
                        self.sendFile(apk)
                        self.onStatus?(t("旧版本已卸载，正在重新安装…", "The old version was uninstalled; reinstalling…", self.language))
                    } else {
                        self.pendingUninstallAPK = nil
                        self.onStatus?(self.appFailureMessage(result["message"] as? String))
                    }
                default:
                    break
                }
            }
        } else if line.hasPrefix("MIKO_OPERATION:") {
            let payload = String(line.dropFirst("MIKO_OPERATION:".count))
            guard let data = payload.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let message = result["message"] as? String else { return }
            let readable: String
            if message.contains("INSTALL_FAILED_INSUFFICIENT_STORAGE") {
                readable = t("安装失败：模拟器存储空间不足，请先释放空间。",
                             "Install failed: the emulator is out of storage. Free some space first.",
                             language)
            } else if message.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") || message.contains("signatures do not match") {
                readable = t("安装失败：应用签名不匹配，原应用及数据未删除。",
                             "Install failed: the app signature does not match. The installed app and its data were not deleted.",
                             language)
            } else {
                readable = message
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                if result["ok"] as? Bool == false,
                   message.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") || message.contains("signatures do not match"),
                   let apk = self.reinstallAPK {
                    self.reinstallPrompt = PlayerReinstallPrompt(apkPath: apk.path,
                                                                 fileName: apk.lastPathComponent,
                                                                 signatureMismatch: true)
                }
                self.onStatus?(readable)
            }
        } else if line.hasPrefix("MIKO_INPUT:") {
            let payload = String(line.dropFirst("MIKO_INPUT:".count))
            guard let data = payload.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  result["state"] as? String == "failed" else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.handleInputFailure(result["message"] as? String ?? "")
            }
        } else if line.hasPrefix("MIKO_SCRIPT:") {
            let payload = String(line.dropFirst("MIKO_SCRIPT:".count))
            guard let data = payload.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.applyScriptNotification(result)
            }
        } else if line.hasPrefix("MIKO_SYNC:") {
            let payload = String(line.dropFirst("MIKO_SYNC:".count))
            guard let data = payload.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let seq = result["seq"] as? Int,
                  let event = result["event"] as? [String: Any] else { return }
            let now = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.onSyncEvent?(seq, event)
                _ = now
            }
        } else if line.hasPrefix("MIKO_GAMEPAD_FEEDBACK:") {
            let payload = String(line.dropFirst("MIKO_GAMEPAD_FEEDBACK:".count))
            guard let data = payload.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let session = result["session"] as? String,
                  let vibrating = result["vibrating"] as? Bool else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.onSyncGamepadFeedback?(session, vibrating)
            }
        } else if line.hasPrefix("MIKO_SYNC_STATUS:") {
            let payload = String(line.dropFirst("MIKO_SYNC_STATUS:".count))
            guard let data = payload.data(using: .utf8),
                  let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            let message = result["message"] as? String ?? ""
            let state = result["state"] as? String
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                switch state {
                case "busy":
                    self.syncRole = .off
                    self.syncFollowerLocked = false
                    self.syncLockedHintVisible = false
                    self.onSyncBusy?(message)
                case "release":
                    self.onSyncLeaderRelease?()
                case "gamepad_error":
                    self.onSyncInputFailure?(message)
                    self.onStatus?(message)
                default:
                    self.onSyncBusy?(message)
                }
            }
        } else if line.hasPrefix("Invalid input") || line.contains("unknown variant") {
            // The player bridge does not know a command yet (the M2 commands
            // arrive with the pending bridge increment); say so instead of
            // presenting the raw serde error as a successful action.
            let detail = line.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.onStatus?(self.unsupportedBridgeMessage(detail))
            }
        } else if !line.isEmpty {
            // A bridge crash prints its final Rust error; the state card shows
            // the translated diagnosis, so do not duplicate it as a transient
            // status bubble.
            guard !line.hasPrefix("Error:") else { return }
            let value = line
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.onStatus?(value)
            }
        }
    }

    func updateForegroundApp(_ package: String?, isLauncher: Bool?) {
        let changed = mapping.foregroundPackage != package
        mapping.updateForeground(package, isLauncher: isLauncher) { onReleasePlayerInput?() }
        if changed && package != nil { onForegroundChanged?() }
    }

    /// Applies one `MIKO_SCRIPT:` notification from the bridge on the main queue.
    func applyScriptNotification(_ value: [String: Any]) {
        let op = value["op"] as? String ?? ""
        switch op {
        case "record":
            if let count = value["event_count"] as? Int { scriptRecordedEvents = max(0, count) }
            let state = value["state"] as? String ?? ""
            switch state {
            case "recording":
                scriptRecording = .recording
                if scriptRecordingStartedAt == nil { scriptRecordingStartedAt = Date() }
                scriptError = nil
            case "paused":
                scriptRecording = .paused
            case "saved":
                scriptRecordFinishing = false
                scriptRecording = .idle
                scriptRecordingStartedAt = nil
                upsertScriptSummary(value["script"])
                NotificationCenter.default.post(name: .playerScriptsChanged, object: nil)
                onStatus?(t("录制已保存", "Recording saved", language))
                scriptList()
            case "stopped":
                scriptRecordFinishing = false
                scriptRecording = .idle
                scriptRecordingStartedAt = nil
                scriptList()
            case "failed":
                scriptRecordFinishing = false
                scriptRecording = .idle
                scriptRecordingStartedAt = nil
                scriptError = PlayerScriptText.error(code: value["code"] as? String,
                                                    message: value["message"] as? String,
                                                    language: language)
                onStatus?(scriptError ?? "")
            default:
                break
            }
        case "list":
            scripts = (value["scripts"] as? [Any])?.compactMap { PlayerScriptSummary.decode($0) } ?? []
            scripts.sort { $0.created_at > $1.created_at }
        case "actions":
            guard let id = value["id"] as? String,
                  let revision = value["revision"] as? String,
                  let raw = value["actions"],
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let actions = try? JSONDecoder().decode([PlayerScriptActionRow].self, from: data) else { return }
            scriptEditorID = id
            scriptEditorRevision = revision
            scriptEditorName = value["name"] as? String ?? ""
            scriptActions = actions
        case "play":
            if let id = value["id"] as? String {
                if scriptPlaybackID != id || (value["state"] as? String == "playing" && value["action_index"] is NSNull) { scriptPlaybackAction = nil }
                scriptPlaybackID = id
            }
            if let index = value["action_index"] as? Int { scriptPlaybackAction = index }
            if let loop = value["loop"] as? Int { scriptPlaybackLoop = loop }
            scriptPlaybackTotal = value["count"] as? Int ?? 0
            if value["duration_ms"] != nil {
                scriptPlaybackMode = .duration
            } else if scriptPlaybackTotal == 0 {
                scriptPlaybackMode = .infinite
            } else {
                scriptPlaybackMode = .count
            }
            if let name = value["name"] as? String, !name.isEmpty { scriptPlaybackName = name }
            switch value["state"] as? String ?? "" {
            case "playing":
                scriptPlayback = .playing
                scriptError = nil
            case "paused":
                scriptPlayback = .paused
            case "finished", "stopped":
                scriptPlayback = .idle
                scriptPlaybackLoop = 0
                scriptPlaybackAction = nil
                onStatus?((value["state"] as? String) == "finished"
                          ? t("回放已完成", "Playback finished", language)
                          : t("回放已停止", "Playback stopped", language))
            case "failed":
                scriptPlayback = .idle
                scriptPlaybackLoop = 0
                scriptError = PlayerScriptText.error(code: value["code"] as? String,
                                                    message: value["message"] as? String,
                                                    language: language)
                if let index = scriptPlaybackAction {
                    scriptError = t("动作 \(index + 1) 失败：", "Action \(index + 1) failed: ", language) + (scriptError ?? "")
                }
                onStatus?(scriptError ?? "")
            default:
                break
            }
        case "error":
            scriptRecordFinishing = false
            scriptError = PlayerScriptText.error(code: value["code"] as? String,
                                                message: value["message"] as? String,
                                                language: language)
            onStatus?(scriptError ?? "")
        default:
            break
        }
    }

    private func upsertScriptSummary(_ raw: Any?) {
        guard let summary = PlayerScriptSummary.decode(raw) else { return }
        if let index = scripts.firstIndex(where: { $0.id == summary.id }) {
            scripts[index] = summary
        } else {
            scripts.append(summary)
        }
        scripts.sort { $0.created_at > $1.created_at }
    }

    private func unsupportedBridgeMessage(_ detail: String?) -> String {
        let base = t("当前设备暂不支持此操作。",
                     "This action is not available for the current device.",
                     language)
        guard let detail, !detail.isEmpty else { return base }
        return base + " " + detail
    }

    /// Readable text for an app.inspect/app.uninstall failure: never present a
    /// failure as success and keep the package lookup failure actionable.
    private func appFailureMessage(_ raw: String?) -> String {
        let detail = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if detail.isEmpty {
            return t("操作未完成，请重试。", "The operation did not complete. Try again.", language)
        }
        if detail.contains("not_found") || detail.contains("not found") {
            return t("设备上找不到该应用，请确认包名。", "The app was not found on the device. Check the package name.", language)
        }
        return t("操作失败：", "The operation failed: ", language) + detail
    }
}

extension PlayerDrop {
    static func handleDrop(_ url: URL, in window: NSWindow?, language: Int, install: @escaping () -> Void, push: @escaping () -> Void) {
        guard isPackage(url) else { push(); return }
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = t("如何处理安装包？", "What would you like to do with this package?", language)
        alert.informativeText = url.lastPathComponent
        alert.addButton(withTitle: t("安装应用", "Install App", language))
        alert.addButton(withTitle: t("仅发送文件", "Send File Only", language))
        alert.addButton(withTitle: t("取消", "Cancel", language)).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { result in
            if result == .alertFirstButtonReturn { install() }
            if result == .alertSecondButtonReturn { push() }
        }
    }
}
