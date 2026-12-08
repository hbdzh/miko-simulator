// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Player chrome
//
final class PlayerWindowBackgroundView: WindowSurfaceView {
    private weak var playerContent: NSView?
    private var titleLabel: NSTextField?
    var showsTitlebar = false {
        didSet { titleLabel?.isHidden = !showsTitlebar; needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        managesWindowBackground = false
        setAccessibilityIdentifier("player-chrome-material")
    }

    required init?(coder: NSCoder) { nil }

    func install(content: NSView, title: String) {
        playerContent = content
        addSubview(content)
        let label = NSTextField(labelWithString: title)
        label.identifier = NSUserInterfaceItemIdentifier("miko.player.title")
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.isHidden = true
        addSubview(label)
        titleLabel = label
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = showsTitlebar ? WbLayout.windowDeviceToolbarWidth : 0
        playerContent?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - height))
        if let titleLabel {
            let textHeight = titleLabel.fittingSize.height
            titleLabel.frame = NSRect(x: 78, y: bounds.height - (height + textHeight) / 2,
                                      width: max(0, bounds.width - 78 - 210), height: textHeight)
        }
    }
}

struct PlayerChromeMaterial: NSViewRepresentable {
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> PlayerWindowBackgroundView {
        PlayerWindowBackgroundView()
    }

    func updateNSView(_ view: PlayerWindowBackgroundView, context: Context) {
    }
}

// Token colours remain dynamic so symbols and separators follow the appearance.
private enum PlayerChromePalette {
    static let hairline = WbColor.borderDefault
    static let icon = WbColor.textPrimary
    static let negative = MikoColor.negative.color
    static let accent = MikoColor.accentFill.color
    static let accentIcon = MikoColor.accentText.color
}

private enum PlayerChromeMetrics {
    /// 40 pt toolbar (WbLayout.windowDeviceToolbarWidth), compact icon targets.
    static let toolButton: CGFloat = 28 * 1.05
    static let toolGlyph: CGFloat = 13 * 1.05
    static let toolSpacing: CGFloat = 3
    static let groupSeparatorWidth: CGFloat = 26
    static let hairline: CGFloat = 1
}

/// One toolbar icon: a native borderless button with a 28 x 28 hit target.
/// macOS owns the hover/press/focus feedback (the previous custom fill was
/// dropped on purpose). Active tools retain a tinted keycap between presses.
private struct PlayerToolButton: View {
    let symbol: String
    let label: String
    var enabled = true
    var active = false
    var activeTint: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: PlayerChromeMetrics.toolGlyph, weight: .medium))
                .foregroundStyle(active ? (activeTint ?? PlayerChromePalette.accentIcon) : PlayerChromePalette.icon)
                .frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton)
                .background(active ? (activeTint ?? WbColor.accentText).opacity(0.15) : .clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? [.isSelected] : [])
    }
}

struct PlayerSidebarTool {
    let symbol: String
    let label: String
    var enabled = true
    var active = false
    var activeTint: Color?
    let action: () -> Void

    static func videoRecording(_ state: PlayerTransport.RecordingState, language: Int,
                               enabled: Bool = true, action: @escaping () -> Void) -> Self {
        switch state {
        case .idle:
            return Self(symbol: WbIcon.record, label: t("开始录屏", "Start Recording", language),
                        enabled: enabled, action: action)
        case .starting:
            return Self(symbol: "hourglass", label: t("准备录屏…", "Preparing recording…", language),
                        enabled: false, active: true, activeTint: WbColor.warning, action: action)
        case .recording:
            return Self(symbol: WbIcon.recordStop, label: t("停止录屏", "Stop Recording", language),
                        enabled: enabled, active: true, activeTint: PlayerChromePalette.negative, action: action)
        case .stopping:
            return Self(symbol: "hourglass", label: t("正在保存录屏…", "Saving recording…", language),
                        enabled: false, active: true, activeTint: WbColor.warning, action: action)
        }
    }
}

struct PlayerToolsSidebar<MoreContent: View>: View {
    let groups: [[PlayerSidebarTool]]
    let language: Int
    @ViewBuilder var moreContent: () -> MoreContent
    @ObservedObject private var blur = MikoWindowBlur.shared

    private let topPadding = WbSpace.sm - 2
    private let bottomPadding = WbSpace.sm
    private let separatorHeight = PlayerChromeMetrics.hairline + 2 * PlayerChromeMetrics.toolSpacing

    var body: some View {
        GeometryReader { geometry in
            let layout = fit(in: geometry.size.height)
            VStack(spacing: PlayerChromeMetrics.toolSpacing) {
                ForEach(layout.visible.indices, id: \.self) { index in
                    if index > 0 { separator }
                    let group = layout.visible[index]
                    ForEach(group.indices, id: \.self) { row in
                        let tool = group[row]
                        PlayerToolButton(symbol: tool.symbol, label: tool.label, enabled: tool.enabled,
                                         active: tool.active, activeTint: tool.activeTint, action: tool.action)
                            .frame(height: PlayerChromeMetrics.toolButton)
                    }
                }
                if layout.separateMore { separator }
                Menu {
                    ForEach(layout.overflow.indices, id: \.self) { index in
                        let tool = layout.overflow[index]
                        Button(action: tool.action) {
                            Label(tool.active ? tool.label + t("（已开启）", " (On)", language) : tool.label,
                                  systemImage: tool.active ? "checkmark" : tool.symbol)
                        }
                        .disabled(!tool.enabled)
                    }
                    if !layout.overflow.isEmpty { Divider() }
                    moreContent()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: PlayerChromeMetrics.toolGlyph, weight: .medium))
                        .foregroundStyle(PlayerChromePalette.icon)
                        .frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(PlayerChromePalette.icon)
                .fixedSize()
                .frame(height: PlayerChromeMetrics.toolButton)
                .help(t("更多", "More", language))
                .accessibilityLabel(t("更多设备工具", "More device tools", language))
            }
            .padding(.top, topPadding)
            .padding(.bottom, bottomPadding)
            .frame(maxWidth: .infinity)
        }
        .frame(width: WbLayout.windowDeviceToolbarWidth)
        .background(blur.isEnabled ? Color.clear : WbColor.chrome)
        .overlay(alignment: .leading) {
            Rectangle().fill(PlayerChromePalette.hairline)
                .frame(width: PlayerChromeMetrics.hairline)
                .allowsHitTesting(false)
        }
    }

    private func fit(in height: CGFloat) -> (visible: [ArraySlice<PlayerSidebarTool>], overflow: [PlayerSidebarTool], separateMore: Bool) {
        let rowSpace = PlayerChromeMetrics.toolButton + PlayerChromeMetrics.toolSpacing
        let separatorSpace = separatorHeight + PlayerChromeMetrics.toolSpacing
        // Reserve the More button before fitting any other tools.
        var available = height - topPadding - bottomPadding - PlayerChromeMetrics.toolButton
        var visible: [ArraySlice<PlayerSidebarTool>] = []
        for group in groups {
            let groupSpacing = visible.isEmpty ? 0 : separatorSpace
            let count = min(group.count, Int(max(0, available - groupSpacing) / rowSpace))
            if count > 0 {
                visible.append(group.prefix(count))
                available -= CGFloat(count) * rowSpace + groupSpacing
            }
            if count < group.count { break }
        }
        let visibleCount = visible.reduce(0) { $0 + $1.count }
        return (visible, Array(groups.joined().dropFirst(visibleCount)), visibleCount > 0 && available >= separatorSpace)
    }

    private var separator: some View {
        Rectangle().fill(PlayerChromePalette.hairline)
            .frame(width: PlayerChromeMetrics.groupSeparatorWidth, height: PlayerChromeMetrics.hairline)
            .padding(.vertical, PlayerChromeMetrics.toolSpacing)
    }
}

/// Player-window chrome that is view state only (never a protocol command):
/// fullscreen + reveal, debug overlay, pixel-perfect chip, panels.
final class PlayerChromeState: ObservableObject {
    let translation = ScreenTranslation()
    @Published var fullscreen = false
    @Published var reveal = false
    @Published var overlay = false
    @Published var pixelPerfect = false
    @Published var pinned = false
    @Published var pictureInPicture = false
    @Published var nativeTitlebar = false
    @Published var corruptedMappingPrompt = false
    @Published var confirmCancelMapping = false
    @Published var mappingPanelMounted = false
    @Published var mappingPanelWidth: CGFloat = 0

    let scripts = PlayerScriptsCoordinator()
    var togglePinAction: (() -> Void)?
    var togglePictureInPictureAction: (() -> Void)?
    var toggleFullscreenAction: (() -> Void)?
    var showCenterAction: (() -> Void)?
    var toggleTitlebarAction: (() -> Void)?

    func beginMapping(transport: PlayerTransport) {
        let mapping = transport.mapping
        guard !mapping.editing else { return }
        if !mapping.begin() {
            if let failure = mapping.failure {
                if failure == .unreadable { corruptedMappingPrompt = true }
                transport.onStatus?(failure.localized(language: transport.language))
            } else {
                transport.onStatus?(t("键位方案尚未加载", "The key mapping has not loaded", transport.language))
            }
        }
    }

    func toggleMapping(transport: PlayerTransport) {
        let mapping = transport.mapping
        if mapping.editing {
            if mapping.hasUnsavedChanges {
                confirmCancelMapping = true
            } else {
                mapping.cancel()
            }
        } else {
            beginMapping(transport: transport)
        }
    }

    var pixelPerfectAction: (() -> Void)?
    var fitAction: (() -> Void)?
    var toggleSidebarAction: (() -> Void)?
    var showGamepadAction: (() -> Void)?
    var chooseScreenshotAction: (() -> Void)?
    var toggleRecordingAction: (() -> Void)?
    var chooseAPKAction: (() -> Void)?
    var chooseFileAction: (() -> Void)?
    var scriptAction: ((PlayerScriptAction, @escaping (Bool) -> Void) -> Void)?

    private var revealHideWork: DispatchWorkItem?

    func showReveal() {
        revealHideWork?.cancel()
        revealHideWork = nil
        if !reveal { reveal = true }
    }

    func hideRevealSoon(after delay: Double = 0.35) {
        guard reveal, revealHideWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.reveal = false
            self?.revealHideWork = nil
        }
        revealHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelHide() {
        revealHideWork?.cancel()
        revealHideWork = nil
    }
}

struct PlayerDebugOverlay: View {
    @ObservedObject var transport: PlayerTransport
    let sampleMemory: (@escaping (UInt64?) -> Void) -> Void
    @State private var memory: UInt64?
    @State private var pending = false
    @State private var generation = 0
    private let timer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack {
            Spacer()
            TimelineView(.periodic(from: Date(), by: 0.5)) { _ in
                let snapshot = transport.frameSnapshot()
                let latency = snapshot.latencyMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
                Text(t("绘制", "draw", transport.language) + String(format: " %.0f fps", snapshot.receivedFPS)
                     + " · " + t("画面", "frame", transport.language) + " \(snapshot.width)×\(snapshot.height)"
                     + " · " + t("旋转", "rotation", transport.language) + " \(snapshot.rotation)"
                     + "\n" + t("触摸→下一帧", "touch→frame", transport.language) + " " + latency
                     + " · " + t("VMM 内存", "VMM memory", transport.language) + " " + (memory.map(DeviceBudget.gigabytes) ?? "—"))
                    .wbFont(WbType.code)
                    .foregroundStyle(Color(red: 0.49, green: 0.99, blue: 0))
                    .padding(WbSpace.sm)
                    .background(WbColor.scrim, in: RoundedRectangle(cornerRadius: WbRadius.sm))
            }
            .padding(WbSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .allowsHitTesting(false)
        .onAppear { refresh() }
        .onReceive(timer) { _ in refresh() }
        .onDisappear { generation += 1; pending = false; memory = nil }
    }

    private func refresh() {
        guard !pending else { return }
        pending = true
        let current = generation
        sampleMemory { value in
            guard current == generation else { return }
            pending = false
            memory = value
        }
    }
}

struct ContentView: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var mapping: KeyMappingStore
    @ObservedObject var sidebar: SidebarState
    @ObservedObject var chrome: PlayerChromeState
    @ObservedObject private var blur = MikoWindowBlur.shared
    @State private var notice: String?
    @State private var noticeGeneration = 0
    @State private var gamepadPanelShown = false

    init(transport: PlayerTransport, mapping: KeyMappingStore, sidebar: SidebarState,
         chrome: PlayerChromeState = PlayerChromeState()) {
        _transport = ObservedObject(wrappedValue: transport)
        _mapping = ObservedObject(wrappedValue: mapping)
        _sidebar = ObservedObject(wrappedValue: sidebar)
        _chrome = ObservedObject(wrappedValue: chrome)
    }

    private var language: Int { transport.language }
    private var linkState: PlayerLinkState { transport.linkState }
    private var canReconnect: Bool {
        GameReconnectPolicy.permits(disconnected: linkState.canReconnect || transport.connectionEnded,
                                    editing: mapping.editing,
                                    recording: transport.recording != .idle,
                                    recordingUnknown: transport.recordingStateUnknown)
    }
    private var inputEnabled: Bool {
        linkState.isRunning
            && !transport.stoppingDevice
            && !(transport.syncRole == .follower && transport.syncFollowerLocked)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: WbSpace.zero) {
                screenArea
                if chrome.mappingPanelMounted && !chrome.fullscreen {
                    KeyMappingSidePanel(transport: transport, mapping: mapping, chrome: chrome)
                        .frame(width: chrome.mappingPanelWidth, alignment: .leading)
                        .opacity(min(1, max(0, chrome.mappingPanelWidth / mappingConfigPanelWidth)))
                        .clipped()
                }
                if !chrome.fullscreen && sidebar.visible {
                    sidebarColumn
                }
            }
            if chrome.fullscreen {
                if mapping.editing {
                    KeyMappingSidePanel(transport: transport, mapping: mapping, chrome: chrome)
                        .padding(.top, chrome.reveal ? 50 : 0)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }

            }
        }
        .animation(.easeInOut(duration: 0.18), value: chrome.reveal)
        .animation(.easeInOut(duration: 0.22), value: chrome.fullscreen ? mapping.editing : false)
        .tint(PlayerChromePalette.accent)
        .environment(\.locale, Locale(identifier: language == 0 ? "en" : "zh-Hans"))
        .onAppear(perform: installHandlers)
        .onChange(of: transport.linkState) { state in
            if !state.isRunning {
                chrome.scripts.close()
                if chrome.translation.active { chrome.translation.toggle() }
            }
        }
        .onDisappear {
            chrome.scripts.close()
            if chrome.translation.active { chrome.translation.toggle() }
        }
        .alert(t("重新安装应用？", "Reinstall the app?", language),
               isPresented: Binding(get: { transport.reinstallPrompt != nil },
                                    set: { if !$0 { transport.cancelReinstall() } })) {
            Button(t("取消", "Cancel", language), role: .cancel) { transport.cancelReinstall() }
            Button(t("卸载后重装", "Uninstall and reinstall", language), role: .destructive) { transport.confirmReinstall() }
        } message: {
            Text(t("已安装应用使用了不同的签名。重装会先卸载它，并删除该应用的应用数据。",
                   "The installed app was signed with a different key. Reinstalling uninstalls it first, which deletes its app data.",
                   language))
        }
        .alert(t("放弃未保存的键位修改？", "Discard unsaved key mapping changes?", language),
               isPresented: $chrome.confirmCancelMapping) {
            Button(t("继续编辑", "Keep Editing", language), role: .cancel) { }
            Button(t("放弃修改", "Discard", language), role: .destructive) { mapping.cancel() }
        } message: {
            Text(t("当前键位编辑尚未保存，取消将丢失这些修改。",
                   "Your key mapping edits have not been saved and will be lost.",
                   language))
        }
        .alert(t("键位方案无法读取", "Key Mapping File Unreadable", language),
               isPresented: $chrome.corruptedMappingPrompt) {
            Button(t("重置并继续编辑", "Reset & Edit", language)) {
                _ = mapping.resetCorruptedForEditing()
            }
            if let url = mapping.currentFileURL {
                Button(t("在访达中显示", "Reveal in Finder", language)) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            Button(t("重新加载", "Reload", language)) {
                mapping.reloadCurrent()
                if mapping.failure == nil {
                    transport.onStatus?(t("键位方案已重新加载", "Key mapping reloaded", language))
                }
            }
            Button(t("取消", "Cancel", language), role: .cancel) { }
        } message: {
            Text(t("当前配置文件格式损坏或包含无效键位，已保留原文件未做覆盖。你可以重置为空方案继续编辑（保存时才写入文件），或在访达中检查原文件。",
                   "The key mapping file is corrupted or invalid. The original file was not overwritten. You can reset to an empty scheme to continue editing (written only on save), or inspect the file in Finder.",
                   language))
        }
    }

    // MARK: Screen + window state

    private var screenArea: some View {
        ZStack {
            PlayerView(transport: transport, translation: chrome.translation)
                .accessibilityLabel(t("设备画面", "Device screen", language))
                .accessibilityHint(t("按 ⌘\\ 显示播放器控制条。", "Press ⌘\\ to show player controls.", language))
            if chrome.pixelPerfect {
                pixelChip
            }
            if mapping.editing {
                inCanvasSelectionOverlay
            }
            if let drop = transport.dropHover {
                dropOverlay(drop)
            }
            if chrome.overlay {
                debugOverlay
            }
            if transport.syncRole != .off {
                syncStatusOverlay
            }
            if transport.syncLockedHintVisible {
                syncLockedHintOverlay
            }
        }
        .background(.black)
        .overlay {
            if transport.stoppingDevice || !linkState.isRunning {
                stateCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black)
            }
        }
        .overlay {
            if let notice {
                noticeBubble(notice)
            }
        }
        .overlay(alignment: .topTrailing) { recordingPill }
        .overlay(alignment: .top) {
            if scriptHUDActive {
                scriptHUD
                    .frame(maxWidth: 420)
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
            }
        }
        .overlay(alignment: .topLeading) {
            if ProcessInfo.processInfo.environment["MIKO_UI_PREVIEW"] == "1" {
                Text(t("界面预览 · 未连接真实模拟器", "UI preview · No real emulator connected", language))
                    .font(.caption).foregroundStyle(.white)
                    .padding(8).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                    .padding(8).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if chrome.reveal && (!chrome.nativeTitlebar || chrome.fullscreen) {
                floatingControls
                    .padding(.horizontal, 6)
                    .padding(.top, 7)
                    .transition(.offset(y: -8).combined(with: .opacity))
            }
        }
    }

    private var syncStatusOverlay: some View {
        VStack {
            HStack {
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(transport.syncRole == .leader ? WbColor.accent : WbColor.positive)
                        .frame(width: 6, height: 6)
                    Text(transport.syncRole == .leader
                         ? t("同步中 · 主控", "Syncing · Leader", language)
                         : t("同步中 · 跟随", "Syncing · Following", language))
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .modifier(PlayerCanvasGlassSurface(cornerRadius: 999))
            }
            .padding(.horizontal, 10)
            .padding(.top, scriptHUDActive ? PlayerScriptControlMetrics.height + 16 : 10)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    private var syncLockedHintOverlay: some View {
        VStack {
            Spacer()
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                Text(t("由主控设备控制", "Controlled by the leader", language))
                    .font(.system(size: 12, weight: .medium))
                Button(t("接管为主控", "Take over", language)) {
                    transport.onSyncTakeOver?()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .modifier(PlayerCanvasGlassSurface(cornerRadius: 999))
            .padding(.bottom, 16)
        }
    }

    private var stateCard: some View {
        VStack(spacing: WbSpace.md) {
            if transport.stoppingDevice {
                ProgressView().controlSize(.small)
                Text(t("正在停止引擎…", "Stopping the engine…", language)).wbFont(WbType.body)
                Text(t("正在等待模拟器退出。",
                       "Waiting for the emulator to exit.", language))
                    .wbFont(WbType.caption).foregroundStyle(Color.white.opacity(0.72)).multilineTextAlignment(.center)
            } else { switch linkState {
            case .running:
                EmptyView()
            case .connecting:
                ProgressView().controlSize(.small)
                Text(t("正在连接引擎…", "Connecting to the engine…", language)).wbFont(WbType.body)
            case .booting(let progress, let message):
                let title = t("正在启动引擎…", "Starting the engine…", language)
                Text(title).wbFont(WbType.title)
                if let progress {
                    ProgressView(value: progress).frame(maxWidth: 220)
                } else {
                    ProgressView().controlSize(.small)
                }
                if !message.isEmpty && message != title {
                    Text(message).wbFont(WbType.caption).foregroundStyle(Color.white.opacity(0.72)).multilineTextAlignment(.center)
                }
            case .stopped(let reason):
                Image(systemName: WbIcon.power).font(.system(size: WbIconSize.iconLg)).foregroundStyle(Color.white.opacity(0.72))
                Text(t("引擎已停止", "The engine is stopped", language)).wbFont(WbType.title)
                Text(PlayerDiagnosis.describe(reason, language: language))
                    .wbFont(WbType.caption).foregroundStyle(Color.white.opacity(0.72)).multilineTextAlignment(.center)
                HStack(spacing: WbSpace.sm) {
                    if transport.onStartDevice != nil {
                        Button(t("启动引擎", "Start engine", language)) { transport.startDevice() }
                            .buttonStyle(.borderedProminent)
                    }
                    Button(t("重新连接", "Reconnect", language)) { transport.reconnect() }
                        .disabled(!canReconnect)
                }
            case .disconnected(let reason):
                Image(systemName: WbIcon.disconnected).font(.system(size: WbIconSize.iconLg)).foregroundStyle(Color.white.opacity(0.72))
                Text(t("连接已断开", "The connection was lost", language)).wbFont(WbType.title)
                Text(PlayerDiagnosis.describe(reason, language: language))
                    .wbFont(WbType.caption).foregroundStyle(Color.white.opacity(0.72)).multilineTextAlignment(.center)
                Button(t("重新连接", "Reconnect", language)) { transport.reconnect() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canReconnect)
                if !canReconnect {
                    Text(reconnectBlocker).wbFont(WbType.caption).foregroundStyle(Color.white.opacity(0.72))
                }
            } }
        }
        .padding(WbSpace.lg)
        .frame(maxWidth: WbLayout.windowDeviceWidgetPanelWidth)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var reconnectBlocker: String {
        if mapping.editing { return t("请先保存或取消键位编辑。", "Save or cancel the key-mapping edit first", language) }
        if transport.recordingStateUnknown { return t("录屏状态未知，请先在设备中心确认。", "The recording state is unknown. Confirm it in the device center first.", language) }
        return t("请先停止录屏并等待保存完成。", "Stop recording and wait for it to finish saving first.", language)
    }

    private func canvasImageRect(in size: CGSize) -> CGRect {
        let fw = CGFloat(transport.frameWidth), fh = CGFloat(transport.frameHeight)
        guard fw > 0, fh > 0, size.width > 0, size.height > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let scale = min(size.width / fw, size.height / fh)
        let w = fw * scale, h = fh * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func anchoredCardPosition(anchor: CGPoint, anchorRadius: CGFloat, cardSize: CGSize, in bounds: CGSize) -> CGPoint {
        let margin: CGFloat = 10
        let gap: CGFloat = 10
        let halfW = cardSize.width / 2
        let halfH = cardSize.height / 2
        let x = min(max(anchor.x, margin + halfW), max(margin + halfW, bounds.width - margin - halfW))
        let belowY = anchor.y + anchorRadius + gap + halfH
        let aboveY = anchor.y - anchorRadius - gap - halfH
        let y: CGFloat
        if belowY + halfH <= bounds.height - margin {
            y = belowY
        } else if aboveY - halfH >= margin {
            y = aboveY
        } else {
            y = min(max(belowY, margin + halfH), max(margin + halfH, bounds.height - margin - halfH))
        }
        return CGPoint(x: x, y: y)
    }

    private var inCanvasSelectionOverlay: some View {
        GeometryReader { geo in
            let rect = canvasImageRect(in: geo.size)
            let rotation = mapping.currentRotation
            if let pending = mapping.pendingPoint, pending.rotation == rotation {
                let anchor = CGPoint(x: rect.minX + rect.width * pending.x, y: rect.minY + rect.height * pending.y)
                let cardSize = CGSize(width: 176, height: 34)
                HStack(spacing: WbSpace.xs) {
                    Text(t("按键盘或已连接手柄控件绑定…", "Press a key or connected controller button…", language))
                        .wbFont(WbType.caption.weighted(.medium))
                    Button {
                        mapping.clearSelection()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(WbColor.textSecondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(t("取消选点 (Esc)", "Cancel placement (Esc)", language))
                }
                .padding(.horizontal, WbSpace.sm)
                .frame(width: cardSize.width, height: cardSize.height)
                .modifier(PlayerCanvasGlassSurface(cornerRadius: 17))
                .position(anchoredCardPosition(anchor: anchor, anchorRadius: 17, cardSize: cardSize, in: geo.size))
            } else if let selected = mapping.selectedKey,
                      let binding = mapping.draft.bindings.first(where: { $0.key == selected && $0.rotation == rotation }) {
                let anchor = CGPoint(x: rect.minX + rect.width * binding.x, y: rect.minY + rect.height * binding.y)
                let cardSize = CGSize(width: 186, height: 36)
                HStack(spacing: WbSpace.sm) {
                    Text(MappingKey.displayLabel(selected))
                        .wbFont(WbType.label.weighted(.bold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(WbColor.control, in: RoundedRectangle(cornerRadius: 5))
                    Text(t("按键重绑", "Press to rebind", language))
                        .wbFont(WbType.caption)
                        .foregroundStyle(WbColor.textSecondary)
                    Spacer(minLength: 0)
                    Button {
                        let label = MappingKey.displayLabel(selected)
                        if mapping.remove(key: selected, rotation: rotation) {
                            transport.onStatus?(t("已删除键位 ", "Removed ", language) + label)
                        }
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(WbColor.negative)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(t("删除键位 (Delete)", "Delete binding (Delete)", language))
                }
                .padding(.horizontal, WbSpace.sm)
                .frame(width: cardSize.width, height: cardSize.height)
                .modifier(PlayerCanvasGlassSurface(cornerRadius: WbRadius.md))
                .position(anchoredCardPosition(anchor: anchor, anchorRadius: 17, cardSize: cardSize, in: geo.size))
            } else if let idx = mapping.selectedJoystickIndex,
                      mapping.draft.joysticks.indices.contains(idx),
                      mapping.draft.joysticks[idx].rotation == rotation {
                let joystick = mapping.draft.joysticks[idx]
                let anchor = CGPoint(x: rect.minX + rect.width * joystick.x, y: rect.minY + rect.height * joystick.y)
                let ringRadius = max(20, min(rect.width, rect.height) * joystick.radius)
                let cardSize = CGSize(width: 224, height: 68)
                VStack(spacing: 8) {
                    HStack(spacing: WbSpace.xs) {
                        Button {
                            let target: JoystickPreset = joystick.preset == .arrows ? .wasd : .arrows
                            if !mapping.setJoystickPreset(at: idx, preset: target) {
                                transport.onStatus?(t("目标按键已被其他键位占用", "Target keys are already bound", language))
                            }
                        } label: {
                            Text(joystick.preset == .arrows ? "↑↓←→" : "WASD")
                                .wbFont(WbType.caption.weighted(.semibold))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(WbColor.control, in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help(t("切换 WASD / 方向键", "Switch WASD / Arrow keys", language))
                        Spacer(minLength: 0)
                        Text("\(Int((joystick.radius * 100).rounded()))%")
                            .wbFont(WbType.code)
                            .foregroundStyle(WbColor.textSecondary)
                        Button {
                            if mapping.removeJoystick(at: idx) {
                                transport.onStatus?(t("已删除摇杆", "Removed joystick", language))
                            }
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(WbColor.negative)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(t("删除摇杆 (Delete)", "Delete joystick (Delete)", language))
                    }
                    HStack(spacing: 8) {
                        Button {
                            _ = mapping.resizeJoystick(at: idx, radius: joystick.radius - 0.02)
                        } label: {
                            Image(systemName: "minus.circle")
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(joystick.radius <= 0.055)
                        Slider(value: Binding(
                            get: { joystick.radius },
                            set: { _ = mapping.resizeJoystick(at: idx, radius: $0) }
                        ), in: 0.05...0.35)
                        .controlSize(.small)
                        Button {
                            _ = mapping.resizeJoystick(at: idx, radius: joystick.radius + 0.02)
                        } label: {
                            Image(systemName: "plus.circle")
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(joystick.radius >= 0.345)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(width: cardSize.width, height: cardSize.height)
                .modifier(PlayerCanvasGlassSurface(cornerRadius: WbRadius.md))
                .position(anchoredCardPosition(anchor: anchor, anchorRadius: ringRadius, cardSize: cardSize, in: geo.size))
            }
        }
    }

    private var pixelChip: some View {
        VStack {
            HStack(spacing: WbSpace.sm) {
                Text(t("原始像素 · 1 设备像素 = 1 屏幕像素", "Pixel-perfect · 1 device pixel = 1 screen pixel", language))
                    .wbFont(WbType.label)
                Text("\(transport.frameWidth)×\(transport.frameHeight)")
                    .wbFont(WbType.code).foregroundStyle(WbColor.textSecondary)
                Button(t("适应", "Fit", language)) { transport.onFitScreen?() }.controlSize(.small)
            }
            .padding(.horizontal, WbSpace.md).padding(.vertical, WbSpace.sm)
            .modifier(PlayerCanvasGlassSurface(cornerRadius: 20))
            Spacer()
        }
        .padding(WbSpace.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func dropOverlay(_ drop: PlayerDrop.Label) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: WbRadius.xl)
                .strokeBorder(WbColor.accent, lineWidth: WbBorder.focus)
                .background(WbColor.accentContainer.opacity(0.6), in: RoundedRectangle(cornerRadius: WbRadius.xl))
            VStack(alignment: .leading, spacing: WbSpace.xs) {
                Text(drop.title).wbFont(WbType.body.weighted(.semibold))
                Text(drop.body).wbFont(WbType.label).foregroundStyle(WbColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(WbSpace.lg)
            .frame(width: 290, alignment: .leading)
            .modifier(PlayerCanvasGlassSurface(cornerRadius: WbRadius.lg))
        }
        .padding(WbSpace.md)
        .allowsHitTesting(false)
    }

    private func noticeBubble(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(PlayerStatusText.translate(text, language: language))
                .wbFont(WbType.body)
                .padding(WbSpace.md)
                .modifier(PlayerCanvasGlassSurface(cornerRadius: WbRadius.md))
                .padding(WbSpace.sm)
        }
        .padding(.bottom, 0)
        .allowsHitTesting(false)
    }

    @ViewBuilder private var recordingPill: some View {
        if transport.recording != .idle {
            HStack(spacing: WbSpace.sm) {
                Circle().fill(WbColor.negative).frame(width: 8, height: 8).accessibilityHidden(true)
                TimelineView(.periodic(from: Date(), by: 1)) { _ in
                    Text(recordingText).wbFont(WbType.label.weighted(.medium)).monospacedDigit()
                }
                if transport.recording == .recording, let stop = chrome.toggleRecordingAction {
                    Button(t("停止", "Stop", language), action: stop)
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityLabel(t("停止视频录制", "Stop video recording", language))
                }
            }
            .padding(.horizontal, WbSpace.md).padding(.vertical, WbSpace.xs)
            .modifier(PlayerCanvasGlassSurface(cornerRadius: 20))
            .padding(WbSpace.md)
            .padding(.top, scriptHUDActive ? PlayerScriptControlMetrics.height + 8 : 0)
        }
    }

    private var recordingText: String {
        switch transport.recording {
        case .idle:
            return ""
        case .starting:
            return t("准备录屏…", "Preparing recording…", language)
        case .stopping:
            return t("保存中…", "Saving…", language)
        case .recording:
            let started = transport.recordingStartedAt ?? Date()
            return t("视频录制", "Video", language) + " " + PlayerRecordingClock.text(elapsed: Date().timeIntervalSince(started))
        }
    }

    // MARK: Operation-recording HUD

    private var scriptHUDActive: Bool {
        transport.scriptRecording != .idle || transport.scriptPlayback != .idle
    }

    private var scriptHUD: some View {
        HStack(spacing: WbSpace.sm) {
            Image(systemName: transport.scriptRecording != .idle ? "record.circle" : WbIcon.play)
                .foregroundStyle(transport.scriptRecording != .idle ? PlayerChromePalette.negative : PlayerChromePalette.accentIcon)
            scriptHUDText
            Spacer(minLength: 4)
            scriptHUDActions
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .modifier(PlayerGlassSurface(cornerRadius: 10))
        .padding(.horizontal, 6).padding(.vertical, 4)
        .frame(height: PlayerScriptControlMetrics.height)
        .accessibilityIdentifier("player-script-controls")
    }

    @ViewBuilder private var scriptHUDText: some View {
        if transport.scriptRecording != .idle {
            if transport.scriptRecording == .recording {
                TimelineView(.periodic(from: Date(), by: 1)) { _ in
                    Text(PlayerScriptText.recordingState(transport.scriptRecording, language: language)
                         + " · " + PlayerScriptFormat.elapsed(elapsedScriptRecording)
                         + " · " + String(format: t("%d 个事件", "%d events", language), transport.scriptRecordedEvents))
                        .wbFont(WbType.label.weighted(.medium))
                        .monospacedDigit()
                }
            } else {
                Text(PlayerScriptText.recordingState(transport.scriptRecording, language: language)
                     + " · " + PlayerScriptFormat.elapsed(elapsedScriptRecording)
                     + " · " + String(format: t("%d 个事件", "%d events", language), transport.scriptRecordedEvents))
                    .wbFont(WbType.label.weighted(.medium))
            }
        } else {
            Text(PlayerScriptText.playbackState(transport.scriptPlayback, language: language)
                 + " · " + PlayerScriptText.loop(loop: transport.scriptPlaybackLoop,
                                                 total: transport.scriptPlaybackTotal,
                                                 mode: transport.scriptPlaybackMode,
                                                 language: language))
                .wbFont(WbType.label.weighted(.medium))
                .monospacedDigit()
        }
    }

    @ViewBuilder private var scriptHUDActions: some View {
        if transport.scriptRecording != .idle {
            if transport.scriptRecording == .paused {
                Button(t("继续", "Resume", language)) { transport.scriptRecordResume() }
                    .buttonStyle(.borderless).disabled(transport.scriptRecordFinishing)
                    .help(t("继续录制", "Resume recording", language))
            } else {
                Button(t("暂停", "Pause", language)) { transport.scriptRecordPause() }
                    .buttonStyle(.borderless).disabled(transport.scriptRecordFinishing)
                    .help(t("暂停录制", "Pause recording", language))
            }
            Button(transport.scriptRecordFinishing ? t("保存中…", "Saving…", language) : t("停止", "Stop", language)) { stopRecordingFromHUD() }
                .buttonStyle(.borderedProminent).controlSize(.small).tint(PlayerChromePalette.negative)
                .disabled(transport.scriptRecordFinishing)
                .help(t("停止并保存录制", "Stop and save the recording", language))
        } else {
            if transport.scriptPlayback == .paused {
                Button(t("继续", "Resume", language)) { transport.scriptPlayResume() }
                    .buttonStyle(.borderless)
                    .help(t("继续回放", "Resume playback", language))
            } else {
                Button(t("暂停", "Pause", language)) { transport.scriptPlayPause() }
                    .buttonStyle(.borderless)
                    .help(t("暂停回放", "Pause playback", language))
            }
            Button(t("停止", "Stop", language)) { transport.scriptPlayStop() }
                .buttonStyle(WbPillButtonStyle()).controlSize(.small)
                .help(t("停止回放", "Stop playback", language))
        }
    }

    private var elapsedScriptRecording: TimeInterval {
        guard let started = transport.scriptRecordingStartedAt else { return 0 }
        return Date().timeIntervalSince(started)
    }

    private func stopRecordingFromHUD() {
        transport.scriptRecordStop(name: PlayerScriptFormat.suggestedRecordingName(language: language))
    }

    private var debugOverlay: some View {
        PlayerDebugOverlay(transport: transport) { done in
            guard let session = transport.avoSession else { done(nil); return }
            session.sampleHostMemory(done)
        }
    }

    // MARK: Sidebar

    private var gamepadTitle: String {
        switch transport.gamepadState {
        case .connected: return t("游戏手柄已连接", "Game controller connected", language)
        case .connecting: return t("正在连接游戏手柄…", "Connecting game controller…", language)
        case .disconnected: return t("游戏手柄", "Game controllers", language)
        case .failed: return t("游戏手柄连接失败", "Game controller connection failed", language)
        }
    }

    private func tool(_ title: String, _ symbol: String, enabled: Bool = true,
                      active: Bool = false, activeTint: Color? = nil,
                      action: @escaping () -> Void) -> some View {
        PlayerToolButton(symbol: symbol,
                         label: PlayerStatusText.translate(title, language: language)
                            + (enabled ? "" : t("（设备连接后可用）", " (available after connecting)", language)),
                         enabled: enabled, active: active, activeTint: activeTint,
                         action: action)
    }

    private func androidKey(_ key: String) {
        transport.send(["type": "tool_key", "key": key])
    }

    private enum FloatingControlsLayout { case full, menuOnly }

    private var floatingControls: some View {
        Group {
        if chrome.pictureInPicture {
            HStack(spacing: 1) {
                windowButtons
                tool(t("退出画中画", "Exit Picture in Picture", language), "pip.exit") { chrome.togglePictureInPictureAction?() }
            }
        } else {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 1) {
                windowButtons
                tool("返回", WbIcon.back, enabled: inputEnabled) { androidKey("back") }
                PlayerToolbarActions(transport: transport, mapping: mapping, chrome: chrome)
                floatingMenu(.full)
            }
            HStack(spacing: 1) {
                windowButtons
                floatingMenu(.menuOnly)
            }
        }
        }
        }
        .modifier(FloatingPlayerBarStyle())
    }

    private var windowButtons: some View {
        FloatingWindowButtons(fullscreen: chrome.fullscreen) { chrome.toggleFullscreenAction?() }
            .fixedSize().padding(.trailing, 10)
    }

    private func floatingMenu(_ layout: FloatingControlsLayout) -> some View {
        Menu {
            PlayerMoreMenuContent(transport: transport, chrome: chrome, compact: layout == .menuOnly)
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton)
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(t("更多控制", "More controls", language))
        .accessibilityLabel(t("更多控制", "More controls", language))
    }

    private var sidebarColumn: some View {
        PlayerToolsSidebar(groups: sidebarTools, language: language) {
            PlayerMoreMenuContent(transport: transport, chrome: chrome, compact: false, includesSidebarTools: false)
        }
        .background {
            if !blur.isEnabled && (!chrome.nativeTitlebar || chrome.fullscreen) {
                PlayerChromeMaterial(blendingMode: chrome.fullscreen ? .withinWindow : .behindWindow)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $gamepadPanelShown) {
            VStack(alignment: .trailing) {
                GamepadPanel(transport: transport)
                Button(t("完成", "Done", language)) { gamepadPanelShown = false }
                    .keyboardShortcut(.cancelAction)
                    .padding([.bottom, .trailing])
            }
        }
    }

    private var sidebarTools: [[PlayerSidebarTool]] {
        let gamepadConnected = transport.gamepadState == .connected
        let gamepadConnecting = transport.gamepadState == .connecting
        let running = linkState.isRunning
        return [
            [
                PlayerSidebarTool(symbol: WbIcon.back, label: t("返回", "Back", language), enabled: inputEnabled) { androidKey("back") },
                PlayerSidebarTool(symbol: WbIcon.circle, label: t("主页", "Home", language), enabled: inputEnabled) { androidKey("home") },
                PlayerSidebarTool(symbol: WbIcon.square, label: t("最近使用", "Recents", language), enabled: inputEnabled) { androidKey("recents") },
            ],
            [
                PlayerSidebarTool(symbol: WbIcon.power, label: t("电源", "Power", language), enabled: inputEnabled) { androidKey("power") },
                PlayerSidebarTool(symbol: WbIcon.volumeUp, label: t("音量增大", "Volume Up", language), enabled: inputEnabled) { androidKey("volume_up") },
                PlayerSidebarTool(symbol: WbIcon.volumeDown, label: t("音量减小", "Volume Down", language), enabled: inputEnabled) { androidKey("volume_down") },
                PlayerSidebarTool(symbol: WbIcon.rotateLeft, label: t("向左旋转", "Rotate Left", language), enabled: inputEnabled) { transport.send(["type": "rotate", "direction": 1]) },
                PlayerSidebarTool(symbol: WbIcon.rotateRight, label: t("向右旋转", "Rotate Right", language), enabled: inputEnabled) { transport.send(["type": "rotate", "direction": -1]) },
            ],
            [
                .videoRecording(transport.recording, language: language, enabled: running) { chrome.toggleRecordingAction?() },
                PlayerSidebarTool(symbol: WbIcon.camera, label: t("截图", "Screenshot", language), enabled: running) { chrome.chooseScreenshotAction?() },
                PlayerSidebarTool(symbol: WbIcon.installAPK, label: t("安装 APK", "Install APK", language), enabled: running) { chrome.chooseAPKAction?() },
                PlayerSidebarTool(symbol: WbIcon.folder, label: t("发送文件", "Send File", language), enabled: running) { chrome.chooseFileAction?() },
                PlayerSidebarTool(symbol: gamepadConnected ? "gamecontroller.fill" : "gamecontroller", label: gamepadTitle,
                                  enabled: running && !gamepadConnecting, active: gamepadConnected || gamepadConnecting,
                                  activeTint: gamepadConnecting ? WbColor.warning : WbColor.accent) { gamepadPanelShown.toggle() },
            ],
        ]
    }

    // MARK: Handlers

    private func installHandlers() {
        let gamepadShown = $gamepadPanelShown
        chrome.showGamepadAction = { [weak chrome, weak sidebar] in
            if sidebar?.visible == false { chrome?.toggleSidebarAction?() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { gamepadShown.wrappedValue = true }
        }
        transport.onStatus = { message in
            noticeGeneration += 1
            let generation = noticeGeneration
            guard !message.isEmpty else { notice = nil; return }
            notice = message
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                if generation == noticeGeneration { notice = nil }
            }
        }
    }

}

private let mappingConfigPanelWidth: CGFloat = 420

private enum KeyMappingActions {
    static func profileTitle(_ mapping: KeyMappingStore, language: Int) -> String {
        mapping.activeProfileName ?? t("默认方案", "Default", language)
    }

    static func selectProfile(_ name: String?, mapping: KeyMappingStore, transport: PlayerTransport, language: Int) {
        if mapping.hasUnsavedChanges {
            transport.onStatus?(t("请先保存或取消当前键位修改", "Save or cancel your current changes first", language))
            return
        }
        transport.onReleasePlayerInput?()
        _ = mapping.selectProfile(name)
    }

    static func createProfile(mapping: KeyMappingStore, transport: PlayerTransport, duplicate: Bool, language: Int) {
        if mapping.hasUnsavedChanges && !duplicate {
            transport.onStatus?(t("请先保存或取消当前键位修改", "Save or cancel your current changes first", language))
            return
        }
        let title = duplicate ? t("复制键位方案", "Duplicate Key Mapping", language) : t("新建键位方案", "New Key Mapping", language)
        let action = duplicate ? t("复制", "Duplicate", language) : t("创建", "Create", language)
        guard let name = KeyMappingPrompts.askProfileName(title: title, action: action, defaultValue: "", language: language) else { return }
        if mapping.createProfile(named: name, duplicateCurrent: duplicate) {
            if !duplicate { _ = mapping.begin() }
            transport.onStatus?(t("已切换到方案 ", "Switched to ", language) + name)
        } else {
            transport.onStatus?(t("方案名称无效或已存在", "Invalid or duplicate profile name", language))
        }
    }

    static func saveAsNewProfile(mapping: KeyMappingStore, transport: PlayerTransport, language: Int) {
        guard let name = KeyMappingPrompts.askProfileName(
            title: t("另存为新方案", "Save As New Profile", language),
            action: t("保存", "Save", language),
            defaultValue: "",
            language: language
        ) else { return }
        if mapping.saveAsProfile(named: name) {
            transport.onStatus?(t("已保存方案 ", "Saved profile ", language) + name)
        } else {
            transport.onStatus?(t("无法保存（名称无效、已存在或存在未绑定选点）", "Cannot save (invalid/duplicate name or pending point)", language))
        }
    }

    static func renameActiveProfile(mapping: KeyMappingStore, transport: PlayerTransport, current: String, language: Int) {
        guard let name = KeyMappingPrompts.askProfileName(
            title: t("重命名键位方案", "Rename Key Mapping", language),
            action: t("重命名", "Rename", language),
            defaultValue: current,
            language: language
        ) else { return }
        if mapping.renameProfile(from: current, to: name) {
            transport.onStatus?(t("已重命名为 ", "Renamed to ", language) + name)
        } else {
            transport.onStatus?(t("方案名称无效或已存在", "Invalid or duplicate profile name", language))
        }
    }

    static func deleteActiveProfile(mapping: KeyMappingStore, transport: PlayerTransport, current: String, language: Int) {
        guard KeyMappingPrompts.confirmDeleteProfile(name: current, language: language) else { return }
        if mapping.deleteProfile(named: current) {
            transport.onStatus?(t("已删除方案 ", "Deleted profile ", language) + current)
        }
    }

    static func importFromPanel(mapping: KeyMappingStore, transport: PlayerTransport, language: Int) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        do {
            try mapping.importScheme(from: url)
            transport.onStatus?(t("已导入方案，请检查并保存", "Profile imported; review and save", language))
        } catch {
            transport.onStatus?(KeyMappingFailure.describe(error, language: language))
        }
    }

    static func exportToPanel(mapping: KeyMappingStore, transport: PlayerTransport, language: Int) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        let baseName = mapping.activeProfileName ?? t("默认键位", "default-keymap", language)
        panel.nameFieldStringValue = "\(baseName).json"
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        do {
            let data = try mapping.exportData()
            try data.write(to: url, options: .atomic)
            transport.onStatus?(t("键位方案已导出", "Key mapping exported", language))
        } catch {
            transport.onStatus?(t("导出失败，请检查目标路径权限", "Export failed; check destination permissions", language))
        }
    }
}

private struct KeyMappingGlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 8
    var selected = false
    var hovered = false
    var pressed = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fill: Color = if selected {
            PlayerChromePalette.accent.opacity(pressed ? 0.22 : (hovered ? 0.16 : 0.12))
        } else {
            Color.primary.opacity(pressed ? 0.10 : (hovered ? 0.065 : 0.035))
        }
        let border: Color = if selected {
            PlayerChromePalette.accent.opacity(0.55)
        } else {
            WbColor.borderDefault.opacity(hovered ? 1.0 : 0.8)
        }

        content
            .background(fill, in: shape)
            .overlay(
                shape.strokeBorder(border, lineWidth: 1)
                    .allowsHitTesting(false)
            )
    }
}

private enum KeyMappingMenuOption {
    case item(title: String, selected: Bool = false, destructive: Bool = false, action: () -> Void)
    case separator
}

private struct KeyMappingMenuTriggerOverlay: NSViewRepresentable {
    let options: () -> [KeyMappingMenuOption]

    func makeCoordinator() -> Coordinator {
        Coordinator(options: options)
    }

    func makeNSView(context: Context) -> FlippedButton {
        let button = FlippedButton()
        button.isBordered = false
        button.title = ""
        button.target = context.coordinator
        button.action = #selector(Coordinator.openMenu(_:))
        return button
    }

    func updateNSView(_ nsView: FlippedButton, context: Context) {
        context.coordinator.options = options
    }

    final class FlippedButton: NSButton {
        override var isFlipped: Bool { true }
    }

    final class Coordinator: NSObject {
        var options: () -> [KeyMappingMenuOption]
        private var handlers: [() -> Void] = []

        init(options: @escaping () -> [KeyMappingMenuOption]) {
            self.options = options
        }

        @objc func openMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            handlers.removeAll()
            for entry in options() {
                switch entry {
                case .separator:
                    menu.addItem(.separator())
                case let .item(title, selected, destructive, action):
                    let idx = handlers.count
                    handlers.append(action)
                    let item = NSMenuItem(title: title, action: #selector(triggerItem(_:)), keyEquivalent: "")
                    item.target = self
                    item.tag = idx
                    item.state = selected ? .on : .off
                    if destructive {
                        item.attributedTitle = NSAttributedString(
                            string: title,
                            attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.systemRed]
                        )
                    }
                    menu.addItem(item)
                }
            }
            menu.minimumWidth = sender.bounds.width
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @objc private func triggerItem(_ sender: NSMenuItem) {
            guard handlers.indices.contains(sender.tag) else { return }
            handlers[sender.tag]()
        }
    }
}

private struct KeyMappingGlassDropdown: View {
    let text: String
    var muted = false
    let options: () -> [KeyMappingMenuOption]

    var body: some View {
        HStack(spacing: 3) {
            Text(text)
                .font(.system(size: 12.5, weight: muted ? .regular : .medium))
                .foregroundStyle(muted ? .secondary : .primary)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .overlay {
            KeyMappingMenuTriggerOverlay(options: options)
                .accessibilityLabel(text)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct KeyMappingListRow<MenuContent: View>: View {
    let icon: String
    let title: String
    let detail: String
    let selected: Bool
    let selectAction: () -> Void
    @ViewBuilder let menuContent: () -> MenuContent
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: selectAction) {
                HStack(spacing: 9) {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                        .frame(width: 18)
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(selected ? PlayerChromePalette.accentIcon : .primary)
                    Spacer(minLength: 4)
                    Text(detail)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? PlayerChromePalette.accentIcon : .secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                menuContent()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? PlayerChromePalette.accentIcon : .secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(.secondary)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            selected
                ? PlayerChromePalette.accent.opacity(hovered ? 0.18 : 0.14)
                : (hovered ? Color.primary.opacity(0.05) : Color.clear)
        )
        .animation(.easeOut(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
    }
}

private struct KeyMappingFooterButtonModifier: ViewModifier {
    var prominent = false

    @ViewBuilder func body(content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent).tint(WbColor.accent).controlSize(.regular)
        } else {
            content.buttonStyle(KeyMappingGlassFooterButtonStyle())
        }
    }
}

private struct KeyMappingGlassFooterButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(WbColor.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: 28)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .modifier(
                KeyMappingGlassSurface(
                    cornerRadius: 8,
                    hovered: hovered && isEnabled,
                    pressed: configuration.isPressed && isEnabled
                )
            )
            .opacity(isEnabled ? 1 : 0.42)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: hovered)
            .onHover { hovered = $0 }
    }
}

private struct SchemeActionStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .contentShape(Rectangle())
            .background(Color.primary.opacity(configuration.isPressed ? 0.10 : (hovered ? 0.05 : 0)))
            .onHover { hovered = $0 }
    }
}

struct KeyMappingSidePanel: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var mapping: KeyMappingStore
    @ObservedObject var chrome: PlayerChromeState
    @ObservedObject private var blur = MikoWindowBlur.shared
    @State private var appliedTemplate: MappingTemplate?
    @AppStorage("miko.keymap.autoSwitch") private var globalAutoSwitch = false

    private var language: Int { transport.language }
    private var rotation: Int { mapping.currentRotation }

    private func templateTitle(_ template: MappingTemplate) -> String {
        switch template {
        case .moba: return t("MOBA / 动作", "MOBA / Action", language)
        case .shooter: return t("射击 / 战术", "Shooter", language)
        case .arcade: return t("街机 / 横版", "Arcade", language)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                addSection
                unifiedListSection
                    .frame(maxHeight: .infinity)
                    .layoutPriority(1)
                schemeSection
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            Rectangle()
                .fill(PlayerChromePalette.hairline)
                .frame(height: PlayerChromeMetrics.hairline)
            footer
        }
        .frame(width: mappingConfigPanelWidth)
        .onAppear { transport.scriptList() }
        .background {
            if blur.isEnabled {
                if chrome.fullscreen {
                    Rectangle().fill(.ultraThinMaterial)
                }
            } else {
                WbColor.chrome
            }
        }
        .tint(WbColor.accent)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(PlayerChromePalette.hairline)
                .frame(width: PlayerChromeMetrics.hairline)
                .allowsHitTesting(false)
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.primary)
    }

    private func inspectorGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
    }

    private var addSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel(t("添加键位", "Add Control", language))
            placementControl
            if transport.scripts.isEmpty {
                Text(t("运行脚本前，请先录制并保存脚本。", "Record and save a script before using Run Script.", language))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var placementControl: some View {
        let tools: [(MappingPlacementMode, String, String)] = [
            (.none, t("无", "None", language), "cursorarrow"),
            (.tap, t("单点", "Tap", language), "hand.tap"),
            (.joystick, t("方向摇杆", "Joystick", language), "dpad"),
            (.repeatTap, t("连点", "Repeat", language), "repeat"),
            (.swipe, t("滑动", "Swipe", language), "arrow.right"),
            (.gesture, t("录制手势", "Gesture", language), "scribble"),
            (.fpsView, t("射击视角", "FPS View", language), "viewfinder"),
            (.skillAim, t("技能瞄准", "Skill Aim", language), "scope"),
            (.script, t("运行脚本", "Run Script", language), "play.rectangle")
        ]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3), spacing: 5) {
            ForEach(tools, id: \.0) { mode, title, icon in
                placementButton(title, icon: icon, mode: mode)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("添加键位", "Add Control", language))
    }

    private func placementButton(_ title: String, icon: String, mode: MappingPlacementMode) -> some View {
        let selected = mapping.placementMode == mode
        let unavailable = mode == .script && transport.scripts.isEmpty
        return Button {
            if mode == .script { mapping.placementScriptID = transport.scripts.first?.id }
            mapping.placementMode = mode
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10, weight: .medium))
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(selected ? WbColor.accentOnAccent : WbColor.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(selected ? WbColor.accent : WbColor.controlHover,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(unavailable)
        .help(unavailable ? t("请先录制并保存脚本", "Record and save a script first", language) : title)
        .accessibilityValue(selected ? t("已选择", "Selected", language) : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func actionTitle(_ action: MappingAction) -> String {
        switch action {
        case .tap: return t("单点按键", "Tap Key", language)
        case .holdToggle: return t("切换长按", "Toggle hold", language)
        case .repeatHold: return t("按住连点", "Hold to repeat", language)
        case .repeatToggle: return t("切换连点", "Toggle repeat", language)
        case .swipe: return t("滑动", "Swipe", language)
        case .gesture: return t("录制手势", "Recorded gesture", language)
        case .fpsView: return t("射击视角", "FPS view", language)
        case .skillAim: return t("技能瞄准", "Skill aim", language)
        case .script: return t("运行脚本", "Run script", language)
        }
    }

    @ViewBuilder private var selectedBindingSection: some View {
        if let key = mapping.selectedKey,
           let binding = mapping.draft.bindings.first(where: { $0.key == key && $0.rotation == rotation }) {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel(t("按键行为", "Key behavior", language))
                inspectorGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker(t("模式", "Mode", language), selection: Binding(
                            get: { binding.action },
                            set: { action in
                                if action == .script, let script = transport.scripts.first { _ = mapping.setScriptAction(key: key, rotation: rotation, scriptID: script.id) }
                                else { _ = mapping.setAction(key: key, rotation: rotation, action: action, repeatIntervalMs: binding.repeatIntervalMs) }
                            }
                        )) {
                            Text(t("按住触碰", "Hold touch", language)).tag(MappingAction.tap)
                            Text(t("切换长按", "Toggle hold", language)).tag(MappingAction.holdToggle)
                            Text(t("按住连点", "Hold to repeat", language)).tag(MappingAction.repeatHold)
                            Text(t("切换连点", "Toggle repeat", language)).tag(MappingAction.repeatToggle)
                            Text(t("滑动", "Swipe", language)).tag(MappingAction.swipe)
                            Text(t("录制手势", "Recorded gesture", language)).tag(MappingAction.gesture)
                            Text(t("射击视角", "FPS view", language)).tag(MappingAction.fpsView)
                            Text(t("技能瞄准", "Skill aim", language)).tag(MappingAction.skillAim)
                            Text(t("运行脚本", "Run script", language)).tag(MappingAction.script).disabled(transport.scripts.isEmpty)
                        }.wbDropdownStyle()
                        if binding.action == .script {
                            Picker(t("脚本", "Script", language), selection: Binding(
                                get: { binding.scriptID },
                                set: { _ = mapping.setScriptAction(key: key, rotation: rotation, scriptID: $0) }
                            )) {
                                ForEach(transport.scripts) { script in Text(script.name).tag(script.id) }
                            }.wbDropdownStyle()
                        }
                        if binding.action == .repeatHold || binding.action == .repeatToggle {
                            Stepper(value: Binding(
                                get: { binding.repeatIntervalMs },
                                set: { _ = mapping.setAction(key: key, rotation: rotation, action: binding.action, repeatIntervalMs: $0) }
                            ), in: 40...5000, step: 20) {
                                Text(t("连点间隔：\(binding.repeatIntervalMs) 毫秒", "Repeat interval: \(binding.repeatIntervalMs) ms", language))
                            }
                        }
                        if binding.action == .swipe {
                            Text(t("终点 X：\(Int(binding.endX * 100))%", "End X: \(Int(binding.endX * 100))%", language)).font(.caption)
                            Slider(value: Binding(get: { binding.endX }, set: { _ = mapping.setSwipe(key: key, rotation: rotation, endX: $0, endY: binding.endY, durationMs: binding.durationMs) }), in: 0...1)
                            Text(t("终点 Y：\(Int(binding.endY * 100))%", "End Y: \(Int(binding.endY * 100))%", language)).font(.caption)
                            Slider(value: Binding(get: { binding.endY }, set: { _ = mapping.setSwipe(key: key, rotation: rotation, endX: binding.endX, endY: $0, durationMs: binding.durationMs) }), in: 0...1)
                            Stepper(value: Binding(get: { binding.durationMs }, set: { _ = mapping.setSwipe(key: key, rotation: rotation, endX: binding.endX, endY: binding.endY, durationMs: $0) }), in: 40...10000, step: 20) {
                                Text(t("滑动时长：\(binding.durationMs) 毫秒", "Swipe duration: \(binding.durationMs) ms", language))
                            }
                        }
                        if binding.action == .gesture {
                            if mapping.traceTarget != nil {
                                Text(t("在屏幕上按住并拖动以录制轨迹。", "Press and drag on the screen to record a path.", language)).font(.caption).foregroundStyle(.secondary)
                                Button(t("取消录制", "Cancel recording", language)) { mapping.cancelTrace() }
                            } else {
                                Button(t("录制轨迹", "Record path", language)) {
                                    _ = mapping.beginTrace(key: key, rotation: rotation)
                                }
                            }
                        }
                        if binding.action == .fpsView || binding.action == .skillAim {
                            Text(t("视角灵敏度：\(String(format: "%.1f", binding.sensitivity))", "Aim sensitivity: \(String(format: "%.1f", binding.sensitivity))", language)).font(.caption)
                            Slider(value: Binding(get: { binding.sensitivity }, set: { _ = mapping.setAim(key: key, rotation: rotation, sensitivity: $0, radius: binding.aimRadius, cancelX: binding.endX, cancelY: binding.endY) }), in: 0.1...5)
                            Text(t("触控范围：\(Int(binding.aimRadius * 100))%", "Touch radius: \(Int(binding.aimRadius * 100))%", language)).font(.caption)
                            Slider(value: Binding(get: { binding.aimRadius }, set: { _ = mapping.setAim(key: key, rotation: rotation, sensitivity: binding.sensitivity, radius: $0, cancelX: binding.endX, cancelY: binding.endY) }), in: 0.05...0.45)
                            if binding.action == .skillAim {
                                Text(t("右键取消时拖至游戏的取消区域；请设置该区域坐标。", "Right-click drags to the game's cancel area; set its position below.", language)).font(.caption).foregroundStyle(.secondary)
                                Picker(t("额外取消键", "Additional cancel key", language), selection: Binding(
                                    get: { binding.cancelKey ?? "" },
                                    set: { _ = mapping.setSkillCancelKey(key: key, rotation: rotation, cancelKey: $0.isEmpty ? nil : $0) }
                                )) {
                                    Text(t("仅右键", "Right-click only", language)).tag("")
                                    ForEach((Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789").map(String.init) + ["ESC", "SPACE", "TAB", "ENTER", "UP", "DOWN", "LEFT", "RIGHT", "PAD_SOUTH", "PAD_EAST", "PAD_WEST", "PAD_NORTH", "PAD_LEFTBUMPER", "PAD_RIGHTBUMPER", "PAD_LEFTTRIGGER", "PAD_RIGHTTRIGGER"]).filter { $0 != key }, id: \.self) { candidate in
                                        Text(MappingKey.displayLabel(candidate)).tag(candidate)
                                    }
                                }.wbDropdownStyle()
                                Text(t("取消位置 X：\(Int(binding.endX * 100))%", "Cancel X: \(Int(binding.endX * 100))%", language)).font(.caption)
                                Slider(value: Binding(get: { binding.endX }, set: { _ = mapping.setAim(key: key, rotation: rotation, sensitivity: binding.sensitivity, radius: binding.aimRadius, cancelX: $0, cancelY: binding.endY) }), in: 0...1)
                                Text(t("取消位置 Y：\(Int(binding.endY * 100))%", "Cancel Y: \(Int(binding.endY * 100))%", language)).font(.caption)
                                Slider(value: Binding(get: { binding.endY }, set: { _ = mapping.setAim(key: key, rotation: rotation, sensitivity: binding.sensitivity, radius: binding.aimRadius, cancelX: binding.endX, cancelY: $0) }), in: 0...1)
                            } else {
                                Text(MappingKey.isGamepad(key) ? t("按绑定手柄键切换视角，使用右摇杆移动。", "Toggle the view with the bound button and move with the right stick.", language) : t("按绑定键切换鼠标捕获，按 Esc 释放。", "Toggle mouse capture with the bound key. Press Esc to release.", language)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.padding(12)
                }
            }
        }
    }

    private var unifiedListSection: some View {
        let joysticks = mapping.draft.joysticks.enumerated().filter { $0.element.rotation == rotation }
        let bindings = mapping.draft.bindings.filter { $0.rotation == rotation }
        let total = joysticks.count + bindings.count
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
            sectionLabel(t("已添加键位", "Added Controls", language) + " · \(total)")
            if total == 0 {
                VStack(spacing: 5) {
                    Image(systemName: "cursorarrow.click")
                        .font(.system(size: 20))
                    Text(t("轻触左侧画面添加", "Click the screen to add", language))
                    Text(t("支持点击、长按与方向映射", "Supports taps, holds and directional mapping", language))
                        .font(.system(size: 11))
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                inspectorGroup {
                    VStack(spacing: 0) {
                        ForEach(Array(joysticks.enumerated()), id: \.element.offset) { pos, item in
                            let index = item.offset
                            let stick = item.element
                            KeyMappingListRow(
                                icon: "dpad",
                                title: t("方向摇杆", "Joystick", language),
                                detail: stick.preset == .arrows ? "↑↓←→" : "WASD",
                                selected: mapping.selectedJoystickIndex == index,
                                selectAction: { _ = mapping.selectJoystick(at: index) }
                            ) {
                                Button(stick.preset == .arrows ? t("切换为 WASD", "Switch to WASD", language) : t("切换为方向键", "Switch to Arrows", language)) {
                                    let target: JoystickPreset = stick.preset == .arrows ? .wasd : .arrows
                                    if !mapping.setJoystickPreset(at: index, preset: target) {
                                        transport.onStatus?(t("目标按键已被其他键位占用", "Target keys are already bound", language))
                                    }
                                }
                                Divider()
                                Button(t("删除此键位", "Delete", language), role: .destructive) {
                                    _ = mapping.removeJoystick(at: index)
                                }
                            }
                            if pos < joysticks.count - 1 || !bindings.isEmpty {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.06))
                                    .frame(height: 0.5)
                                    .padding(.leading, 38)
                            }
                        }
                        ForEach(Array(bindings.enumerated()), id: \.element.key) { pos, binding in
                            KeyMappingListRow(
                                icon: "smallcircle.filled.circle",
                                title: actionTitle(binding.action),
                                detail: MappingKey.displayLabel(binding.key),
                                selected: mapping.selectedKey == binding.key,
                                selectAction: { _ = mapping.select(key: binding.key, rotation: rotation) }
                            ) {
                                Button(t("删除此键位", "Delete", language), role: .destructive) {
                                    _ = mapping.remove(key: binding.key, rotation: rotation)
                                }
                            }
                            if pos < bindings.count - 1 {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.06))
                                    .frame(height: 0.5)
                                    .padding(.leading, 38)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if mapping.selectedKey != nil {
                ScrollView {
                    selectedBindingSection
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func profileMenuOptions() -> [KeyMappingMenuOption] {
        var items: [KeyMappingMenuOption] = [
            .item(title: t("默认方案", "Default", language), selected: mapping.activeProfileName == nil) {
                appliedTemplate = nil
                KeyMappingActions.selectProfile(nil, mapping: mapping, transport: transport, language: language)
            }
        ]
        for name in mapping.profiles {
            items.append(
                .item(title: name, selected: mapping.activeProfileName == name) {
                    appliedTemplate = nil
                    KeyMappingActions.selectProfile(name, mapping: mapping, transport: transport, language: language)
                }
            )
        }
        items.append(.separator)
        items.append(.item(title: t("新建方案…", "New Profile…", language)) {
            KeyMappingActions.createProfile(mapping: mapping, transport: transport, duplicate: false, language: language)
        })
        items.append(.item(title: t("复制当前方案…", "Duplicate Current…", language)) {
            KeyMappingActions.createProfile(mapping: mapping, transport: transport, duplicate: true, language: language)
        })
        if let active = mapping.activeProfileName {
            items.append(.item(title: t("重命名当前方案…", "Rename Current…", language)) {
                KeyMappingActions.renameActiveProfile(mapping: mapping, transport: transport, current: active, language: language)
            })
            items.append(.item(title: t("删除当前方案", "Delete Current", language), destructive: true) {
                KeyMappingActions.deleteActiveProfile(mapping: mapping, transport: transport, current: active, language: language)
            })
        }
        return items
    }

    private func templateMenuOptions() -> [KeyMappingMenuOption] {
        [
            .item(title: t("MOBA / 动作 (WASD + 技能)", "MOBA / Action (WASD + Skills)", language), selected: appliedTemplate == .moba) {
                mapping.applyTemplate(.moba, rotation: rotation)
                appliedTemplate = .moba
            },
            .item(title: t("射击 / 战术 (WASD + 空格/R/F)", "Shooter (WASD + Space/R/F)", language), selected: appliedTemplate == .shooter) {
                mapping.applyTemplate(.shooter, rotation: rotation)
                appliedTemplate = .shooter
            },
            .item(title: t("街机 / 横版 (方向键 + Z/X/空格)", "Arcade (Arrows + Z/X/Space)", language), selected: appliedTemplate == .arcade) {
                mapping.applyTemplate(.arcade, rotation: rotation)
                appliedTemplate = .arcade
            },
        ]
    }

    private var schemeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(t("键位方案", "Key Mapping Profiles", language))
            VStack(spacing: 0) {
                    schemeRow(t("当前方案", "Current Profile", language)) {
                        KeyMappingGlassDropdown(text: KeyMappingActions.profileTitle(mapping, language: language), options: profileMenuOptions)
                            .frame(width: 150)
                    }
                    schemeDivider
                    schemeRow(t("关联应用", "Linked App", language)) {
                        if let package = mapping.currentProfilePackage {
                            HStack(spacing: 5) {
                                Circle().fill(WbColor.positive).frame(width: 6, height: 6)
                                Text(mapping.appNames[package] ?? package)
                                    .lineLimit(1).truncationMode(.tail).help(package)
                                Button(t("解除", "Unlink", language)) {
                                    if !mapping.removeForegroundAssociation() { transport.onStatus?(mapping.associationError ?? t("无法保存应用关联", "Could not save app association", language)) }
                                }.buttonStyle(.link)
                            }
                        } else {
                            HStack(spacing: 4) {
                                Text(mapping.foregroundIsLauncher == true ? t("当前为系统桌面", "Home screen", language) : t("未绑定", "Not linked", language)).foregroundStyle(.secondary)
                                Text("·").foregroundStyle(.secondary)
                                Button(t("绑定当前", "Link Current", language)) {
                                    if !mapping.associateForegroundWithCurrentProfile() { transport.onStatus?(mapping.associationError ?? t("无法保存应用关联", "Could not save app association", language)) }
                                }
                                .buttonStyle(.link)
                                .disabled(mapping.foregroundPackage == nil || mapping.foregroundIsLauncher != false || mapping.associationError != nil)
                                .help(mapping.foregroundIsLauncher == true ? t("当前为系统桌面", "The home screen is in the foreground", language) : t("绑定当前前台应用", "Link the foreground app", language))
                            }
                        }
                    }
                    schemeDivider
                    schemeRow(t("自动切换方案", "Auto-switch", language)) {
                        Toggle("", isOn: Binding(get: { globalAutoSwitch }, set: {
                            if !mapping.setAutoSwitch($0) { transport.onStatus?(mapping.associationError ?? t("无法保存应用关联", "Could not save app association", language)) }
                        }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .disabled(mapping.associationError != nil)
                    }
                    schemeDivider
                    schemeRow(t("预设模板", "Template", language)) {
                        KeyMappingGlassDropdown(text: appliedTemplate.map { templateTitle($0) } ?? t("选择模板…", "Choose Template…", language), muted: appliedTemplate == nil, options: templateMenuOptions)
                            .frame(width: 150)
                    }
                    schemeDivider
                    HStack(spacing: 0) {
                        schemeAction(t("另存为", "Save As", language)) { KeyMappingActions.saveAsNewProfile(mapping: mapping, transport: transport, language: language) }
                        Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 0.5, height: 20)
                        schemeAction(t("导入", "Import", language)) { KeyMappingActions.importFromPanel(mapping: mapping, transport: transport, language: language) }
                        Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 0.5, height: 20)
                        schemeAction(t("导出", "Export", language)) { KeyMappingActions.exportToPanel(mapping: mapping, transport: transport, language: language) }
                    }.frame(height: 39)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var schemeDivider: some View {
        Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 0.5)
    }

    private func schemeRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 4) {
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            content()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(height: 39)
    }

    private func schemeAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle()) }
            .buttonStyle(SchemeActionStyle())
    }

    @ViewBuilder private var clearControl: some View {
        let hasCurrent = mapping.hasBindings(for: rotation)
        if mapping.hasOtherRotationBindings(for: rotation) {
            HStack(spacing: 4) {
                Text(t("清空", "Clear", language))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(minHeight: 26)
            .modifier(KeyMappingGlassSurface(cornerRadius: 8))
            .overlay {
                KeyMappingMenuTriggerOverlay {
                    var items: [KeyMappingMenuOption] = []
                    if hasCurrent {
                        items.append(.item(title: t("清空当前方向", "Clear current orientation", language)) {
                            mapping.clear(rotation: rotation)
                            appliedTemplate = nil
                        })
                    }
                    items.append(.item(title: t("清空全部方向", "Clear all orientations", language), destructive: true) {
                        mapping.clear()
                        appliedTemplate = nil
                    })
                    return items
                }
            }
        } else {
            Button(t("清空", "Clear", language)) {
                mapping.clear(rotation: rotation)
                appliedTemplate = nil
            }
            .modifier(KeyMappingFooterButtonModifier())
            .disabled(!hasCurrent)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            clearControl
            Spacer(minLength: 0)
            Button(t("取消", "Cancel", language)) {
                if mapping.hasUnsavedChanges {
                    chrome.confirmCancelMapping = true
                } else {
                    mapping.cancel()
                }
            }
            .modifier(KeyMappingFooterButtonModifier())
            Button(t("保存", "Save", language)) {
                do {
                    try mapping.save()
                    transport.onStatus?(t("键位方案已保存", "Key mapping saved", language))
                } catch {
                    transport.onStatus?(KeyMappingFailure.describe(error, language: language))
                }
            }
            .modifier(KeyMappingFooterButtonModifier(prominent: true))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

struct PlayerNativeTitlebarControls: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var mapping: KeyMappingStore
    @ObservedObject var chrome: PlayerChromeState
    @ObservedObject var sidebar: SidebarState

    private var language: Int { transport.language }

    var body: some View {
        HStack(spacing: 0) {
            if chrome.pictureInPicture {
                Button { chrome.togglePictureInPictureAction?() } label: {
                    Image(systemName: "pip.exit").frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton).contentShape(Rectangle())
                }.help(t("退出画中画", "Exit Picture in Picture", language))
            } else {
            Button { transport.send(["type": "tool_key", "key": "back"]) } label: {
                Image(systemName: "chevron.left").frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton).contentShape(Rectangle())
            }.help(t("返回", "Back", language))
            PlayerToolbarActions(transport: transport, mapping: mapping, chrome: chrome)
            if !sidebar.visible {
                Menu {
                    PlayerMoreMenuContent(transport: transport, chrome: chrome, compact: false)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(t("更多控制", "More controls", language))
                .accessibilityLabel(t("更多控制", "More controls", language))
            }
            Button { chrome.toggleSidebarAction?() } label: {
                Image(systemName: sidebar.visible ? WbIcon.hideDetails : WbIcon.showDetails)
                    .frame(width: WbLayout.windowDeviceToolbarWidth, height: PlayerChromeMetrics.toolButton).contentShape(Rectangle())
            }.disabled(chrome.fullscreen)
                .help(sidebar.visible ? t("隐藏侧边栏", "Hide Sidebar", language) : t("显示侧边栏", "Show Sidebar", language))
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.secondary)
    }
}

private struct PlayerMoreMenuContent: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var chrome: PlayerChromeState
    let compact: Bool
    var includesSidebarTools = true
    private var language: Int { transport.language }

    var body: some View {
        if compact {
            Button(t("返回", "Back", language)) { transport.send(["type": "tool_key", "key": "back"]) }
            Button(t("操作录制", "Operation Recordings", language)) { chrome.scripts.present(transport: transport, perform: chrome.scriptAction) }
            Button(t("键位映射", "Key Mapping", language)) { chrome.toggleMapping(transport: transport) }
            Button(t("同步器", "Synchronizer", language)) { transport.onOpenSyncPanel?() }
            Divider()
        }
        Menu(t("画面", "Display", language)) {
            Button(chrome.overlay ? t("隐藏调试浮层", "Hide Debug Overlay", language) : t("显示调试浮层", "Show Debug Overlay", language)) { chrome.overlay.toggle() }
                .disabled(!transport.linkState.isRunning)
            Button(t("画面原始像素大小", "Original Pixel Size", language)) { chrome.pixelPerfectAction?() }
                .disabled(!transport.linkState.isRunning)
            if let session = transport.avoSession {
                Picker(t("画质", "Display quality", language), selection: Binding(
                    get: { transport.windowQuality }, set: { session.setWindowQuality($0) }
                )) {
                    Text(t("流畅", "Smooth", language)).tag(UInt8(0))
                    Text(t("清晰", "Sharp", language)).tag(UInt8(1))
                    Text(t("节能", "Power saving", language)).tag(UInt8(2))
                }.disabled(!transport.linkState.isRunning || transport.windowQualityPending)
            }
            ScreenTranslationMenu(model: chrome.translation, language: language)
            AvoSharpnessMenu(language: language)
            if includesSidebarTools {
                Button(t("截图", "Screenshot", language)) { chrome.chooseScreenshotAction?() }
                let recording = PlayerSidebarTool.videoRecording(transport.recording, language: language,
                                                                 enabled: transport.linkState.isRunning) { chrome.toggleRecordingAction?() }
                Button(recording.label, systemImage: recording.symbol, action: recording.action)
                    .disabled(!recording.enabled)
            }
        }
        Menu(t("游戏与输入", "Game & Input", language)) {
            if includesSidebarTools {
                Button(t("游戏手柄", "Game Controllers", language)) { chrome.showGamepadAction?() }
            }
            Button(t("管理录制…", "Manage Recordings…", language)) { chrome.scripts.present(transport: transport, perform: chrome.scriptAction) }
            Button(t("开始操作录制", "Start Operation Recording", language)) { transport.scriptRecordStart() }
                .disabled(transport.scriptRecording != .idle || transport.scriptPlaybackActive || transport.syncFollowerLocked)
            Button(t("停止并保存操作录制", "Stop and Save Operation Recording", language)) { transport.scriptRecordStop(name: PlayerScriptFormat.suggestedRecordingName(language: language)) }
                .disabled(transport.scriptRecording == .idle || transport.scriptRecordFinishing)
        }
        if includesSidebarTools {
            Menu(t("文件", "Files", language)) {
                Button(t("安装 APK", "Install APK", language)) { chrome.chooseAPKAction?() }
                Button(t("发送文件", "Send File", language)) { chrome.chooseFileAction?() }
            }
        }
        Menu(t("此引擎", "This Engine", language)) {
            Button(transport.outputMuted ? t("取消引擎静音", "Unmute Engine", language) : t("静音此引擎", "Mute This Engine", language)) {
                transport.onSetOutputMute?(!transport.outputMuted)
            }.disabled(transport.outputMuteBusy).onAppear { transport.onRefreshOutputMute?() }
            if let action = transport.onAdvanced { Button(t("引擎工具箱", "Engine Toolbox", language), action: action) }
            if let action = transport.onOpenDeviceSettings { Button(t("引擎设置", "Engine Settings", language), action: action) }
        }
        Divider()
        Menu(t("窗口", "Window", language)) {
            Button(chrome.pictureInPicture ? t("退出画中画", "Exit Picture in Picture", language) : t("进入画中画", "Enter Picture in Picture", language)) { chrome.togglePictureInPictureAction?() }
                .disabled(chrome.fullscreen || transport.mapping.editing)
            Button(t("切换全屏", "Toggle Full Screen", language)) { chrome.toggleFullscreenAction?() }
            Button(t("切换窗口置顶", "Toggle Keep on Top", language)) { chrome.togglePinAction?() }
            Button(chrome.nativeTitlebar ? t("使用悬浮标题栏", "Use Floating Title Bar", language) : t("使用系统标题栏", "Use System Title Bar", language)) { chrome.toggleTitlebarAction?() }.disabled(chrome.fullscreen)
        }
        Button(t("打开应用中心", "Open App Center", language)) { chrome.showCenterAction?() }
    }
}

/// Player actions remain available independently of sidebar visibility.
struct PlayerToolbarActions: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var mapping: KeyMappingStore
    @ObservedObject var chrome: PlayerChromeState

    private var language: Int { transport.language }

    private var mappingButtonTint: Color {
        if mapping.failure == .unreadable { return WbColor.warning }
        if mapping.editing || mapping.enabled { return PlayerChromePalette.accentIcon }
        return .secondary
    }

    private var mappingButtonHelp: String {
        if mapping.editing { return t("退出键位编辑", "Exit key mapping edit", language) }
        if mapping.enabled { return t("键位映射（已启用，⌥⌘K 切换）", "Key mapping (enabled, ⌥⌘K to toggle)", language) }
        return t("键位映射", "Key mapping", language)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button { chrome.scripts.present(transport: transport, perform: chrome.scriptAction) } label: {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton).contentShape(Rectangle())
            }
            .disabled(!transport.linkState.isRunning)
            .help(t("操作录制", "Operation Recordings", language))
            .accessibilityLabel(t("操作录制", "Operation Recordings", language))
            Button { chrome.toggleMapping(transport: transport) } label: {
                Image(systemName: mapping.editing ? "keyboard.fill" : WbIcon.keyboard)
                    .frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton).contentShape(Rectangle())
                    .foregroundStyle(mappingButtonTint)
                    .background(
                        RoundedRectangle(cornerRadius: WbRadius.sm)
                            .fill(mapping.editing ? PlayerChromePalette.accent.opacity(0.16) : Color.clear)
                    )
            }
            .disabled(!transport.linkState.isRunning || transport.scriptPlayback != .idle)
            .help(mappingButtonHelp)
            .accessibilityLabel(t("键位映射", "Key mapping", language))
            .contextMenu {
                if mapping.failure == .unreadable {
                    Button(t("恢复损坏的键位文件…", "Recover Corrupted Key Map…", language)) {
                        chrome.corruptedMappingPrompt = true
                    }
                }
                if !mapping.scheme.isEmpty {
                    Button {
                        mapping.enabled.toggle()
                    } label: {
                        if mapping.enabled {
                            Label(t("停用键位 (⌥⌘K)", "Disable Key Mapping (⌥⌘K)", language), systemImage: "checkmark")
                        } else {
                            Text(t("启用键位 (⌥⌘K)", "Enable Key Mapping (⌥⌘K)", language))
                        }
                    }
                    Button {
                        mapping.hints.toggle()
                    } label: {
                        if mapping.hints {
                            Label(t("隐藏键位提示", "Hide Key Hints", language), systemImage: "checkmark")
                        } else {
                            Text(t("显示键位提示", "Show Key Hints", language))
                        }
                    }
                }
            }
            Button { transport.onOpenSyncPanel?() } label: {
                Image(systemName: transport.syncRole != .off ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
                    .frame(width: PlayerChromeMetrics.toolButton, height: PlayerChromeMetrics.toolButton).contentShape(Rectangle())
                    .foregroundStyle(transport.syncRole != .off ? PlayerChromePalette.accentIcon : .secondary)
                    .background(
                        RoundedRectangle(cornerRadius: WbRadius.sm)
                            .fill(transport.syncRole != .off ? PlayerChromePalette.accent.opacity(0.16) : Color.clear)
                    )
            }
            .disabled(!transport.linkState.isRunning)
            .help(t("同步器", "Synchronizer", language))
            .accessibilityLabel(t("同步器", "Synchronizer", language))
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.secondary)
    }
}

private enum KeyMappingPrompts {
    static func askProfileName(title: String, action: String, defaultValue: String, language: Int) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = t("输入方案名称（1–40 个字符，不能包含 / \\ :）。",
                                  "Enter a profile name (1–40 characters, no / \\ :).", language)
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: t("取消", "Cancel", language))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultValue
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runOwnedModal() == .alertFirstButtonReturn else { return nil }
        return KeyMappingStore.sanitizedProfileName(field.stringValue)
    }

    static func confirmDeleteProfile(name: String, language: Int) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = t("删除键位方案？", "Delete key mapping profile?", language)
        alert.informativeText = t("确定要删除方案“", "Delete profile \"", language) + name + t("”吗？此操作无法撤销。", "\"? This cannot be undone.", language)
        let delete = alert.addButton(withTitle: t("删除", "Delete", language))
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: t("取消", "Cancel", language))
        return alert.runOwnedModal() == .alertFirstButtonReturn
    }
}

private extension KeyMappingFailure {
    func localized(language: Int) -> String {
        switch self {
        case .unreadable:
            return t("键位方案无法读取，请检查原文件；未进行覆盖。",
                     "The key map could not be read. Check the original file; it was not overwritten.", language)
        case .bindingRequired:
            return t("请先为选中的位置绑定按键", "Bind a key to the selected position first", language)
        case .conflict:
            return t("键位方案已在其他位置修改，请取消编辑后重新打开。",
                     "The key map changed elsewhere. Cancel the edit and open it again.", language)
        case .invalidImportFile:
            return t("导入失败：所选键位方案文件格式无效", "Import failed: the selected key map file is invalid.", language)
        case .cannotEnterEdit:
            return t("当前无法进入键位编辑模式", "Cannot enter key-mapping edit mode right now.", language)
        }
    }

    static func describe(_ error: Error, language: Int) -> String {
        let nsError = error as NSError
        if nsError.domain == "MikoMapping", let failure = KeyMappingFailure(rawValue: nsError.code) {
            return failure.localized(language: language)
        }
        if error is DecodingError {
            return KeyMappingFailure.invalidImportFile.localized(language: language)
        }
        return error.localizedDescription
    }
}
