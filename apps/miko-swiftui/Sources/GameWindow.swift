// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

private let sidebarWidth: CGFloat = WbLayout.windowDeviceToolbarWidth
private let mappingPanelWidth: CGFloat = 420
// Track the edge without putting a hit-testing view over Android gestures.
private final class PlayerWindowCanvas: NSView {
    var pointerMoved: ((CGFloat) -> Void)?

    override func updateTrackingAreas() {
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
            owner: self))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        pointerMoved?(bounds.maxY - convert(event.locationInWindow, from: nil).y)
    }
    override func mouseExited(with event: NSEvent) { pointerMoved?(.infinity) }
}

/// A separate normal-window position for each connected set of displays.
/// Offsets are in AppKit points from the target screen's visible top left.
final class DisplayLayoutMemory {
    private var pending: DispatchWorkItem?
    private let defaults: UserDefaults
    private let prefix: String

    init(key: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        prefix = "miko.displayLayout." + key + "."
    }

    private func id(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private var key: String { prefix + NSScreen.screens.compactMap(id).sorted().joined(separator: "+") }

    func remember(_ window: NSWindow, immediately: Bool = false) {
        guard window.isVisible, !window.isMiniaturized, !window.styleMask.contains(.fullScreen),
              let screen = window.screen, let identifier = id(screen) else { return }
        let visible = screen.visibleFrame
        let frame = window.frame
        let position: [String: Any] = ["screen": identifier, "left": frame.minX - visible.minX,
                                       "top": visible.maxY - frame.maxY, "height": frame.height]
        let destination = key
        pending?.cancel()
        let write = DispatchWorkItem { [defaults] in defaults.set(position, forKey: destination) }
        if immediately { write.perform() }
        else {
            pending = write
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: write)
        }
    }

    func restore(_ window: NSWindow, spec: DeviceWindowLayoutSpec) -> Bool {
        pending?.cancel()
        guard let position = defaults.dictionary(forKey: key),
              let display = position["screen"] as? String,
              let visible = NSScreen.screens.first(where: { id($0) == display })?.visibleFrame,
              let left = position["left"] as? Double, let top = position["top"] as? Double,
              let height = position["height"] as? Double else { return false }
        let frame = NSRect(x: visible.minX + left, y: visible.maxY - top - height,
                           width: window.frame.width, height: height)
        window.setFrame(DeviceWindowLayout.restored(frame, spec: spec, visible: visible), display: window.isVisible)
        return true
    }
}

final class SidebarState: ObservableObject {
    @Published var visible = false
}

final class GameWindowController: NSObject, NSWindowDelegate {
    var onClose: (() -> Void)?
    var onStopRequested: (() -> Void)?
    var canClose: (() -> Bool)?
    var stopDeviceOnClose = true
    var onWarning: ((String) -> Void)?
    let transport = PlayerTransport()
    let chrome = PlayerChromeState()
    /// The daemon device this window shows; the Device menu uses it to act on
    /// the key window's device (same id the center opened the window for).
    private(set) var deviceID = ""
    /// Human name in the window title; kept for the Window menu.
    private(set) var displayTitle = ""
    private let sidebar = SidebarState()
    private var stateStore: GameWindowStateStore?
    private var layouts: DisplayLayoutMemory?

    private func rememberLayout(immediately: Bool = false) {
        guard let window, !chrome.pictureInPicture, !chrome.fullscreen, !chrome.mappingPanelMounted else { return }
        layouts?.remember(window, immediately: immediately)
    }

    func windowDidMove(_ notification: Notification) { rememberLayout() }

    private var visibilityObservers: [NSObjectProtocol] = []
    /// Raw occlusion state observed while the window was known to be on screen.
    /// Some host/SDK combinations (seen on macOS 27 with an older SDK) report an
    /// unrecognised flag instead of `OcclusionState.visible`, so compare against
    /// this baseline rather than trusting the flag alone.
    private var occlusionBaseline: UInt?
    var window: NSWindow?
    private var aspect: CGFloat = 720.0 / 1280.0
    private var side: CGFloat = 0
    var titlebarInset: CGFloat {
        guard let window, chrome.nativeTitlebar, !chrome.fullscreen else { return 0 }
        return max(0, WbLayout.windowDeviceToolbarWidth - (window.frame.height - window.contentLayoutRect.height))
    }
    private var decorations: CGFloat {
        guard chrome.nativeTitlebar, !chrome.fullscreen else { return 0 }
        return WbLayout.windowDeviceToolbarWidth
    }
    private var resizeStartSize: NSSize?
    private var didReceiveSize = false
    private var frameWidth = 0
    private var frameHeight = 0
    private var keyMonitor: Any?
    private var pointerMonitor: Any?
    private var mappingEditingCancellable: AnyCancellable?
    private var fullscreenObservers: [NSObjectProtocol] = []
    /// Re-clamps the window when displays are plugged in, unplugged or resized.
    private var screenChangeObserver: NSObjectProtocol?
    private weak var hostingView: NSView?
    private var titlebarControls: NSTitlebarAccessoryViewController?
    private var pictureRestore: (frame: NSRect, level: NSWindow.Level, behavior: NSWindow.CollectionBehavior, sidebar: Bool)?
    private var panelAnimation: PanelSlideAnimation?

    private final class PanelSlideAnimation: NSAnimation {
        private let onStep: (CGFloat) -> Void
        private let onFinish: () -> Void
        private var finished = false

        init(duration: TimeInterval = 0.22, onStep: @escaping (CGFloat) -> Void, onFinish: @escaping () -> Void) {
            self.onStep = onStep
            self.onFinish = onFinish
            super.init(duration: duration, animationCurve: .easeInOut)
            animationBlockingMode = .nonblocking
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var currentProgress: NSAnimation.Progress {
            didSet {
                onStep(CGFloat(currentValue))
                if currentProgress >= 1, !finished {
                    finished = true
                    onFinish()
                }
            }
        }

        func cancel() {
            finished = true
            stop()
        }
    }

    private func updateSideWidth(fit: Bool) {
        let base = sidebar.visible ? sidebarWidth : 0
        let panel = (chrome.mappingPanelMounted && !chrome.fullscreen) ? chrome.mappingPanelWidth : 0
        side = base + panel
        if fit, let window, !window.styleMask.contains(.fullScreen) {
            fitWindow()
        }
    }

    private func fittedWindowFrame(forSide nextSide: CGFloat, on screen: NSScreen? = nil) -> NSRect? {
        guard let window else { return nil }
        let visible = (screen ?? window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let maxHeight = max(200, visible.height - 24)
        let maxWidth = max(200, visible.width - 24)
        let height = floor(min(max(minimumVideoHeight, window.frame.height - decorations), maxHeight - decorations, (maxWidth - nextSide) / aspect))
        var frame = window.frame
        frame.size = NSSize(width: round(height * aspect) + nextSide, height: height + decorations)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        return frame
    }

    private func fitWindow() {
        guard let window, !window.styleMask.contains(.fullScreen), let frame = fittedWindowFrame(forSide: side) else { return }
        window.setFrame(frame, display: true)
    }

    func centerOnScreen(_ screen: NSScreen) {
        guard let window, !window.styleMask.contains(.fullScreen),
              var frame = fittedWindowFrame(forSide: side, on: screen) else { return }
        let visible = screen.visibleFrame
        frame.origin = NSPoint(x: (visible.midX - frame.width / 2).rounded(),
                               y: (visible.midY - frame.height / 2).rounded())
        window.setFrame(frame, display: window.isVisible)
    }

    private func animateMappingPanel(editing: Bool) {
        panelAnimation?.cancel()
        panelAnimation = nil

        let base = sidebar.visible ? sidebarWidth : 0
        let targetPanel: CGFloat = (editing && !chrome.fullscreen) ? mappingPanelWidth : 0
        let targetSide = base + targetPanel

        guard !chrome.fullscreen, let window, window.isVisible, !window.styleMask.contains(.fullScreen) else {
            chrome.mappingPanelMounted = !chrome.fullscreen && editing
            chrome.mappingPanelWidth = targetPanel
            side = targetSide
            if !chrome.fullscreen { fitWindow() }
            return
        }

        let startPanel = chrome.mappingPanelWidth
        let startFrame = window.frame
        guard abs(targetPanel - startPanel) > 0.5, let endFrame = fittedWindowFrame(forSide: targetSide) else {
            chrome.mappingPanelMounted = editing
            chrome.mappingPanelWidth = targetPanel
            side = targetSide
            return
        }

        chrome.mappingPanelMounted = true
        let animation = PanelSlideAnimation(
            duration: 0.22,
            onStep: { [weak self] eased in
                guard let self, let window = self.window else { return }
                let panel = startPanel + (targetPanel - startPanel) * eased
                let frame = NSRect(
                    x: startFrame.origin.x + (endFrame.origin.x - startFrame.origin.x) * eased,
                    y: startFrame.origin.y + (endFrame.origin.y - startFrame.origin.y) * eased,
                    width: startFrame.width + (endFrame.width - startFrame.width) * eased,
                    height: startFrame.height + (endFrame.height - startFrame.height) * eased
                )
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.side = base + panel
                self.chrome.mappingPanelWidth = panel
                window.setFrame(frame, display: false)
                self.hostingView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.commit()
                NSAnimationContext.endGrouping()
            },
            onFinish: { [weak self] in
                guard let self else { return }
                self.panelAnimation = nil
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.side = targetSide
                self.chrome.mappingPanelWidth = targetPanel
                if !editing {
                    self.chrome.mappingPanelMounted = false
                }
                self.window?.setFrame(endFrame, display: true)
                self.hostingView?.layoutSubtreeIfNeeded()
                CATransaction.commit()
                NSAnimationContext.endGrouping()
            }
        )
        panelAnimation = animation
        animation.start()
    }

    private func setPlayerContentSize(_ size: NSSize) {
        guard let window else { return }
        var frame = window.frame
        frame.size = NSSize(width: size.width, height: size.height + decorations)
        window.setFrame(frame, display: true)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        resizeStartSize = window?.frame.size
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        resizeStartSize = nil
        rememberLayout()
    }

    private var minimumVideoHeight: CGFloat {
        if chrome.nativeTitlebar {
            return DeviceWindowLayout.minimumVideoHeight(aspect: aspect, nativeControlsWidth: chrome.pictureInPicture ? 29 : 187)
        }
        return max(180, ceil(144 / aspect))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !sender.styleMask.contains(.fullScreen) else { return frameSize }
        let old = resizeStartSize ?? sender.frame.size
        let proposedHeight = max(minimumVideoHeight, frameSize.height - decorations)
        let widthHeight = max(minimumVideoHeight, (frameSize.width - side) / aspect)
        let oldHeight = old.height - decorations
        let height = round(abs(proposedHeight - oldHeight) >= abs(widthHeight - oldHeight) ? proposedHeight : widthHeight)
        return NSSize(width: round(height * aspect) + side, height: height + decorations)
    }

    func gridLayoutSpec() -> DeviceWindowLayoutSpec? {
        guard let window, !window.styleMask.contains(.fullScreen) else { return nil }
        return DeviceWindowLayoutSpec(aspect: aspect, side: side,
                                      decorations: decorations,
                                      minimumHeight: minimumVideoHeight)
    }

    @objc private func toggleSidebar() {
        panelAnimation?.cancel()
        panelAnimation = nil
        let editing = transport.mapping.editing
        chrome.mappingPanelMounted = !chrome.fullscreen && editing
        chrome.mappingPanelWidth = (!chrome.fullscreen && editing) ? mappingPanelWidth : 0
        sidebar.visible.toggle()
        titlebarControls?.view.frame.size.width = sidebar.visible ? 158 : 187
        updateSideWidth(fit: true)
    }

    private func togglePin() {
        guard let window else { return }
        window.level = window.level == .floating ? .normal : .floating
        chrome.pinned = window.level == .floating
    }

    private func togglePictureInPicture() {
        guard let window, !chrome.fullscreen else { return }
        if let restore = pictureRestore {
            pictureRestore = nil
            chrome.pictureInPicture = false
            sidebar.visible = restore.sidebar
            window.level = restore.level
            window.collectionBehavior = restore.behavior
            updateSideWidth(fit: false)
            applyTitlebarStyle()
            window.setFrame(window.constrainFrameRect(restore.frame, to: window.screen), display: true, animate: true)
        } else {
            guard !transport.mapping.editing else { return }
            pictureRestore = (window.frame, window.level, window.collectionBehavior, sidebar.visible)
            chrome.pictureInPicture = true
            sidebar.visible = false
            updateSideWidth(fit: false)
            window.level = .floating
            window.collectionBehavior.remove(.fullScreenPrimary)
            window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
            applyTitlebarStyle()
            let height: CGFloat = aspect >= 1 ? 320 / aspect : 320
            let size = NSSize(width: round(height * aspect), height: round(height) + decorations)
            let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
            window.setFrame(NSRect(x: visible.maxX - size.width - 20, y: visible.minY + 20,
                                   width: size.width, height: size.height), display: true, animate: true)
        }
    }

    private func saveState() {
        guard let window, let stateStore, !window.styleMask.contains(.fullScreen), !window.isMiniaturized else { return }
        let frame = pictureRestore?.frame ?? window.frame
        let savedWidth = frame.width - (chrome.fullscreen ? 0 : chrome.mappingPanelWidth)
        let state = GameWindowState(x: frame.minX, y: frame.minY, width: savedWidth, height: frame.height,
                                    sidebar: pictureRestore?.sidebar ?? sidebar.visible, onTop: (pictureRestore?.level ?? window.level) == .floating, landscape: aspect > 1,
                                    screen: displayIdentifier(window.screen))
        do { try stateStore.save(state) } catch { onWarning?(windowStateMessage(error)) }
    }

    /// Display text for a window-state error: the store reports stable codes,
    /// the player window is where the current language is known.
    private func windowStateMessage(_ error: Error) -> String {
        guard let state = error as? GameWindowStateStore.StateError else { return error.localizedDescription }
        switch state.code {
        case "windowstate.invalid_device":
            return t("设备标识无效。", "Invalid device identifier.", transport.language)
        case "windowstate.invalid_state":
            return t("窗口设置无效，原文件未覆盖。", "The window settings are invalid; the file was not overwritten.", transport.language)
        case "windowstate.changed":
            return t("窗口设置已被其他程序修改，未覆盖原文件。", "The window settings were changed by another program; the file was not overwritten.", transport.language)
        case "windowstate.data_unavailable":
            return t("数据目录不可用，未保存窗口设置。", "The data directory is unavailable; the window settings were not saved.", transport.language)
        default:
            return state.code
        }
    }

    func open(device: String, width: Int, height: Int, executable: String, displayName: String? = nil,
              quality: UInt8 = 1, dataDirectory: String? = nil,
              launch: PlayerLaunchState = .running, hidden: Bool = false,
              centeredOn screen: NSScreen? = nil,
              onStartDevice: (() -> Void)? = nil) {
        guard width > 0, height > 0 else { return }
        deviceID = device
        displayTitle = displayName ?? device
        aspect = CGFloat(width) / CGFloat(height)
        var saved: GameWindowState?
        var legacy: (sidebar: Bool, onTop: Bool)?
        if let dataDirectory {
            do {
                let store = try GameWindowStateStore(dataDirectory: dataDirectory, device: device, avo: transport.avoSession != nil)
                saved = try store.load()
                stateStore = store
                if saved == nil { legacy = try store.legacyPreferences() }
            } catch {
                onWarning?(windowStateMessage(error))
            }
            transport.shortcuts.load(dataDirectory: dataDirectory, device: device)
            GlobalScriptShortcuts.shared.configure(dataDirectory: dataDirectory)
            GlobalScriptShortcuts.shared.register(device: device) { [weak transport = self.transport] script in
                transport?.scriptPlayDefault(id: script)
            }
            if transport.avoSession == nil {
                // The fixture has no daemon connect_info response to supply
                // this path. Keep local mapping editing usable in its temp home.
                transport.mapping.load(path: URL(fileURLWithPath: dataDirectory)
                    .appendingPathComponent("keymaps").appendingPathComponent("\(device).json").path)
            }
        }
        let initialHeight: CGFloat = 740
        occlusionBaseline = nil
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: initialHeight * aspect + side, height: initialHeight),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "\(displayName ?? device) — miko simulator"
        window.titleVisibility = .hidden
        window.delegate = self
        window.backgroundColor = .clear
        window.isOpaque = false
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.acceptsMouseMovedEvents = true
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        let canvas = PlayerWindowCanvas(frame: NSRect(origin: .zero, size: window.frame.size))
        canvas.wantsLayer = true
        canvas.layer?.cornerRadius = 12
        canvas.layer?.cornerCurve = .continuous
        canvas.layer?.masksToBounds = true
        canvas.pointerMoved = { [weak chrome] distance in
            guard let chrome else { return }
            if distance <= (chrome.reveal ? 52 : 6) { chrome.showReveal() }
            else { chrome.hideRevealSoon() }
        }
        let hosting = NSHostingView(rootView: ContentView(transport: transport, mapping: transport.mapping,
                                                         sidebar: sidebar, chrome: chrome))
        hosting.frame = canvas.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.safeAreaRegions = []
        canvas.addSubview(hosting)
        let background = PlayerWindowBackgroundView()
        background.install(content: canvas, title: window.title)
        window.contentView = background
        hostingView = hosting
        self.window = window
        chrome.nativeTitlebar = UserDefaults.standard.bool(forKey: "playerNativeTitlebar")
        sidebar.visible = chrome.nativeTitlebar
        updateSideWidth(fit: false)
        applyTitlebarStyle()
        window.level = (saved?.onTop ?? legacy?.onTop ?? false) ? .floating : .normal
        chrome.pinned = window.level == .floating
        observeFullscreen(window)
        observeDisplayVisibility(window)
        installKeyMonitor()
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak window, weak canvas] event in
            if let window, event.window === window { canvas?.mouseMoved(with: event) }
            return event
        }
        mappingEditingCancellable = transport.mapping.$editing
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] editing in
                self?.animateMappingPanel(editing: editing)
            }
        wireChrome()
        transport.onPixelPerfect = { [weak self] in self?.applyPixelPerfectSize() }
        transport.onFitScreen = { [weak self] in self?.fitScreen() }
        transport.onFrameSize = { [weak self] width, height in
            guard let self, width > 0, height > 0 else { return }
            self.frameWidth = width
            self.frameHeight = height
            let next = CGFloat(width) / CGFloat(height)
            if !self.didReceiveSize || abs(next - self.aspect) > 0.001 {
                self.aspect = next
                self.didReceiveSize = true
                self.fitWindow()
                if self.chrome.pixelPerfect { self.applyPixelPerfectSize() }
            }
        }
        transport.onDataDirectory = { [weak self] path in
            guard let self else { return }
            self.transport.shortcuts.load(dataDirectory: path, device: device)
            GlobalScriptShortcuts.shared.configure(dataDirectory: path)
            GlobalScriptShortcuts.shared.register(device: device) { [weak transport = self.transport] script in
                transport?.scriptPlayDefault(id: script)
            }
        }
        transport.onStartDevice = onStartDevice
        if let saved, let frame = restoredFrame(saved) {
            // Restores the saved display when it still exists and clamps the
            // frame into that display's visible area (multi-display + Retina:
            // everything here is AppKit points, never pixels).
            window.setFrame(frame, display: false)
            // Old saved frames may use another sidebar or titlebar size.
            // Refit every restored frame so the video fills its viewport.
            if screen == nil { fitWindow() }
        } else {
            let size = GameWindowDefaultSize.content(visible: (screen ?? NSScreen.main)?.visibleFrame,
                                                     aspect: aspect, side: side, decorations: 0)
            setPlayerContentSize(size)
            if screen == nil {
                fitWindow()
                window.center()
            }
        }
        if let dataDirectory {
            layouts = DisplayLayoutMemory(key: dataDirectory + ".main." + device)
        }
        if let screen { centerOnScreen(screen) }
        else if let spec = gridLayoutSpec() { _ = layouts?.restore(window, spec: spec) }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, let window = self.window, !self.chrome.pictureInPicture,
                  !window.isMiniaturized, let spec = self.gridLayoutSpec() else { return }
            if self.layouts?.restore(window, spec: spec) != true { self.clampToVisibleScreen() }
        }
        switch launch {
        case .running:
            do {
                try transport.start(device: device, width: width, height: height, executable: executable, quality: quality)
            } catch {
                transport.onStatus?(t("无法启动桥接：", "Unable to start the connection: ", transport.language) + error.localizedDescription)
            }
        case .booting, .stopped:
            transport.prepareStreaming(device: device, width: width, height: height,
                                       executable: executable, quality: quality)
            transport.applyLaunchState(launch)
        }
        if !hidden {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            transport.setDisplayVisible(false)
        }
    }

    /// The `NSScreenNumber` of a display, as stored in the window state.
    private func displayIdentifier(_ screen: NSScreen?) -> String? {
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return number.stringValue
    }

    private var screenGeometries: [GameWindowScreen] {
        NSScreen.screens.map { GameWindowScreen(id: displayIdentifier($0), visible: $0.visibleFrame) }
    }

    /// Frame to restore: same display when it exists, clamped into its visible
    /// area; falls back to the main display when that monitor is gone.
    private func restoredFrame(_ saved: GameWindowState) -> NSRect? {
        GameWindowRestore.restoreFrame(saved, screens: screenGeometries, fallback: NSScreen.main?.visibleFrame)
    }

    /// Displays changed (unplugged, resolution change): keep the window fully
    /// reachable and keep the device aspect after the clamp.
    private func clampToVisibleScreen() {
        guard let window, !window.styleMask.contains(.fullScreen), !window.isMiniaturized else { return }
        let visible = screenGeometries.first { $0.id == displayIdentifier(window.screen) }?.visible
            ?? NSScreen.main?.visibleFrame
        guard let visible else { return }
        let clamped = GameWindowRestore.clamp(window.frame, to: visible)
        if clamped != window.frame { window.setFrame(clamped, display: true) }
        fitWindow()
    }

    // MARK: Menu accessors

    /// "View ▸ Show/Hide Sidebar" for the key window.
    var sidebarVisible: Bool { sidebar.visible }
    func toggleSidebarFromMenu() { toggleSidebar() }

    /// Dock/menu "open this device": never opens a duplicate window.
    func focusFromMenu() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        transport.setDisplayVisible(true)
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Chrome state

    private func wireChrome() {
        chrome.toggleFullscreenAction = { [weak self] in self?.toggleFullscreen() }
        chrome.toggleTitlebarAction = { [weak self] in
            guard let self else { return }
            self.chrome.nativeTitlebar.toggle()
            self.sidebar.visible = self.chrome.nativeTitlebar
            self.updateSideWidth(fit: false)
            UserDefaults.standard.set(self.chrome.nativeTitlebar, forKey: "playerNativeTitlebar")
            self.applyTitlebarStyle()
            self.fitWindow()
        }
        chrome.togglePinAction = { [weak self] in self?.togglePin() }
        chrome.togglePictureInPictureAction = { [weak self] in self?.togglePictureInPicture() }
        chrome.pixelPerfectAction = { [weak self] in self?.applyPixelPerfectSize() }
        chrome.fitAction = { [weak self] in self?.fitScreen() }
        chrome.toggleSidebarAction = { [weak self] in self?.toggleSidebar() }
        chrome.chooseScreenshotAction = { [weak self] in self?.transport.chooseScreenshot() }
        chrome.toggleRecordingAction = { [weak self] in self?.transport.toggleRecording() }
        chrome.chooseAPKAction = { [weak self] in self?.transport.chooseFile(apkOnly: true) }
        chrome.chooseFileAction = { [weak self] in self?.transport.chooseFile(apkOnly: false) }
    }

    private func applyTitlebarStyle() {
        guard let window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbar = chrome.nativeTitlebar ? NSToolbar(identifier: "miko.player.titlebar") : nil
        window.toolbarStyle = .unifiedCompact
        (window.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = chrome.nativeTitlebar && !chrome.fullscreen
        if chrome.nativeTitlebar {
            if titlebarControls == nil {
                let accessory = NSTitlebarAccessoryViewController()
                accessory.layoutAttribute = .right
                let view = NSHostingView(rootView: PlayerNativeTitlebarControls(transport: transport, mapping: transport.mapping, chrome: chrome, sidebar: sidebar))
                view.frame = NSRect(x: 0, y: 0, width: 158, height: 28)
                accessory.view = view
                window.addTitlebarAccessoryViewController(accessory)
                titlebarControls = accessory
            }
            titlebarControls?.view.frame.size.width = chrome.pictureInPicture ? 29 : (sidebar.visible ? 158 : 187)
        } else {
            if let accessory = titlebarControls, let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
            titlebarControls = nil
        }
        window.contentView?.layer?.cornerRadius = chrome.nativeTitlebar ? 0 : 12
        window.titleVisibility = .hidden
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = !chrome.nativeTitlebar
        }
    }

    private func fitScreen() {
        chrome.pixelPerfect = false
        fitWindow()
    }

    private func applyPixelPerfectSize() {
        guard let window, frameWidth > 0, frameHeight > 0, let screen = window.screen else { return }
        let scale = window.backingScaleFactor
        let size = NSSize(width: CGFloat(frameWidth) / scale + side, height: CGFloat(frameHeight) / scale)
        guard !window.styleMask.contains(.fullScreen),
              size.width <= screen.visibleFrame.width, size.height <= screen.visibleFrame.height else {
            transport.onStatus?(t("原始像素大小超出当前屏幕", "The original size does not fit this display", transport.language))
            return
        }
        setPlayerContentSize(size)
        let frame = window.frame, visible = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: min(max(frame.minX, visible.minX), visible.maxX - frame.width),
                                      y: min(max(frame.minY, visible.minY), visible.maxY - frame.height)))
        chrome.pixelPerfect = true
    }

    func toggleControls() {
        if chrome.reveal {
            chrome.cancelHide()
            chrome.reveal = false
        } else {
            chrome.showReveal()
            chrome.hideRevealSoon(after: 3)
        }
    }

    private func toggleFullscreen() {
        if chrome.pictureInPicture { togglePictureInPicture() }
        window?.toggleFullScreen(nil)
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        if chrome.pictureInPicture { togglePictureInPicture() }
    }

    private func toggleOverlay() {
        chrome.overlay.toggle()
    }

    /// Mirrors the window's on-screen visibility into the transport. Frames
    /// keep being parsed while hidden, but no CGImage or display work happens
    /// until the window is visible again.
    private func observeDisplayVisibility(_ window: NSWindow) {
        let center = NotificationCenter.default
        let update: (Notification) -> Void = { [weak self] _ in self?.refreshDisplayVisibility() }
        for name in [NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            visibilityObservers.append(center.addObserver(forName: name, object: window, queue: .main, using: update))
        }
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            visibilityObservers.append(center.addObserver(forName: name, object: nil, queue: .main, using: update))
        }
    }

    /// A window counts as shown when it is on the active Space, ordered in, not
    /// miniaturized, the app is not hidden and the occlusion state does not
    /// contradict that.
    private func refreshDisplayVisibility() {
        guard let window else {
            transport.setDisplayVisible(false)
            return
        }
        transport.setDisplayForeground(window.isKeyWindow && NSApp.isActive)
        if !window.isKeyWindow || !NSApp.isActive { chrome.hideRevealSoon() }
        let onScreen = window.isVisible && !window.isMiniaturized && window.isOnActiveSpace && !NSApp.isHidden
        guard onScreen else {
            transport.setDisplayVisible(false)
            return
        }
        let state = window.occlusionState
        if occlusionBaseline == nil, state.contains(.visible) || state.rawValue != 0 {
            occlusionBaseline = state.rawValue
        }
        // A different, non-visible state than the known on-screen baseline means
        // AppKit reports the window as fully occluded. When the host does not
        // expose a usable state at all (baseline nil) stay visible instead of
        // freezing on a value we cannot interpret.
        if let baseline = occlusionBaseline,
           state.rawValue != baseline,
           !state.contains(.visible) {
            transport.setDisplayVisible(false)
            return
        }
        transport.setDisplayVisible(true)
    }

    private func observeFullscreen(_ window: NSWindow) {
        let center = NotificationCenter.default
        fullscreenObservers.append(center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.panelAnimation?.cancel()
            self.panelAnimation = nil
            self.chrome.fullscreen = true
            (self.window?.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = false
            self.chrome.mappingPanelMounted = false
            self.chrome.mappingPanelWidth = 0
            self.window?.contentView?.layer?.cornerRadius = 0
            self.chrome.reveal = false
            self.updateSideWidth(fit: false)
        })
        fullscreenObservers.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.panelAnimation?.cancel()
            self.panelAnimation = nil
            self.chrome.fullscreen = false
            (self.window?.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = self.chrome.nativeTitlebar
            let editing = self.transport.mapping.editing
            self.chrome.mappingPanelMounted = editing
            self.chrome.mappingPanelWidth = editing ? mappingPanelWidth : 0
            self.window?.contentView?.layer?.cornerRadius = self.chrome.nativeTitlebar ? 0 : 12
            for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                self.window?.standardWindowButton(button)?.isHidden = !self.chrome.nativeTitlebar
            }
            self.chrome.reveal = false
            self.updateSideWidth(fit: true)
        })
    }

    // MARK: Window shortcuts

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window != nil, event.window === self.window else { return event }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    private func removeMonitors() {
        panelAnimation?.cancel()
        panelAnimation = nil
        mappingEditingCancellable?.cancel()
        mappingEditingCancellable = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
            self.pointerMonitor = nil
        }
        for observer in fullscreenObservers { NotificationCenter.default.removeObserver(observer) }
        fullscreenObservers.removeAll()
        for observer in visibilityObservers { NotificationCenter.default.removeObserver(observer) }
        visibilityObservers.removeAll()
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
            self.screenChangeObserver = nil
        }
    }

    /// Returns true when the player consumed the key (it then never reaches the
    /// device). Esc only leaves fullscreen; otherwise it is a game key.
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let characters = event.charactersIgnoringModifiers ?? ""
        let key = characters.lowercased()
        let language = transport.language
        if flags == [.command, .shift], key == "t", !event.isARepeat, NSApp.modalWindow == nil, window?.attachedSheet == nil {
            chrome.translation.toggle()
            return true
        }
        if GlobalScriptShortcuts.shared.handle(event) { return true }
        if NSApp.modalWindow == nil, window?.attachedSheet == nil,
           let screen = window?.firstResponder as? ScreenView,
           screen.handleSkillCancelKeyDown(event) { return true }
        if transport.shortcuts.capture != nil {
            if event.keyCode == 53 {
                transport.shortcuts.cancelCapture()
                return true
            }
            if let failure = transport.shortcuts.assign(key: characters,
                                                        command: flags.contains(.command),
                                                        control: flags.contains(.control),
                                                        shift: flags.contains(.shift),
                                                        alt: flags.contains(.option)) {
                onStatusNotice(ShortcutFailure.describe(failure, language: language))
            } else {
                onStatusNotice(t("快捷键已更新。", "Shortcut updated.", language))
            }
            return true
        }
        if event.keyCode == 53 && chrome.fullscreen, NSApp.modalWindow == nil, window?.attachedSheet == nil {
            toggleFullscreen()
            return true
        }
        if flags == [.command], (key == "\\" || event.keyCode == 42),
           NSApp.modalWindow == nil, window?.attachedSheet == nil {
            if !event.isARepeat { toggleControls() }
            return true
        }
        if flags == [.control, .command], key == "f" {
            toggleFullscreen()
            return true
        }
        if flags == [.command, .option], key == "i" {
            toggleOverlay()
            return true
        }
        if flags == [.command, .option], key == "0" {
            applyPixelPerfectSize()
            return true
        }
        if !event.isARepeat, !transport.mapping.editing, !(window?.firstResponder is NSTextView), NSApp.modalWindow == nil,
           window?.attachedSheet == nil,
           let id = transport.shortcuts.scriptForShortcut(key: key, command: flags.contains(.command),
                control: flags.contains(.control), shift: flags.contains(.shift), alt: flags.contains(.option)) {
            transport.scriptPlayDefault(id: id)
            return true
        }
        if let binding = ShortcutBinding.make(key: characters,
                                              command: flags.contains(.command),
                                              control: flags.contains(.control),
                                              shift: flags.contains(.shift),
                                              alt: flags.contains(.option)),
           let action = transport.shortcuts.action(for: binding) {
            perform(action)
            return true
        }
        if flags == [.command, .option], key == "k", !transport.mapping.editing {
            if transport.mapping.scheme.isEmpty {
                onStatusNotice(t("当前没有已保存的键位方案", "No saved key mapping", language))
            } else {
                transport.mapping.enabled.toggle()
                onStatusNotice(transport.mapping.enabled
                    ? t("已启用键位 (⌥⌘K)", "Key mapping enabled (⌥⌘K)", language)
                    : t("已停用键位 (⌥⌘K)", "Key mapping disabled (⌥⌘K)", language))
            }
            return true
        }
        return false
    }

    private func perform(_ action: GameShortcutAction) {
        switch action {
        case .screenshot: transport.chooseScreenshot()
        case .fullscreen: toggleFullscreen()
        case .sidebar: toggleSidebar()
        case .overlay: toggleOverlay()
        case .advanced: transport.onAdvanced?()
        }
    }

    private func onStatusNotice(_ text: String) {
        transport.onStatus?(text)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard transport.recording == .idle else {
            transport.onStatus?(t("请先停止录屏并等待保存完成", "Stop recording and wait for it to finish saving first", transport.language))
            return false
        }
        if transport.mapping.hasUnsavedChanges {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = t("放弃未保存的键位修改？", "Discard unsaved key mapping changes?", transport.language)
            alert.informativeText = t("当前键位编辑尚未保存，关闭窗口将丢失这些修改。",
                                      "Your key mapping edits have not been saved and will be lost if you close the window.",
                                      transport.language)
            alert.addButton(withTitle: t("继续编辑", "Keep Editing", transport.language))
            let discard = alert.addButton(withTitle: t("放弃并关闭", "Discard & Close", transport.language))
            discard.hasDestructiveAction = true
            guard alert.runOwnedModal(for: sender) == .alertSecondButtonReturn else { return false }
            transport.mapping.cancel()
        } else if transport.mapping.editing {
            transport.mapping.cancel()
        }
        guard canClose?() ?? true else { return false }
        if stopDeviceOnClose, transport.avoSession == nil, let onStopRequested {
            onStopRequested()
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        GlobalScriptShortcuts.shared.unregister(device: deviceID)
        rememberLayout(immediately: true)
        saveState()
        removeMonitors()
        transport.setDisplayVisible(false)
        transport.stop()
        onClose?()
        // AppKit may still be processing the close event after its delegate returns.
        DispatchQueue.main.async { [self] in _ = self }
    }

    deinit {
        if let screenChangeObserver { NotificationCenter.default.removeObserver(screenChangeObserver) }
    }
}
