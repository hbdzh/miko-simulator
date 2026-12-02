// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import CoreServices
import CryptoKit
import ImageIO
import Metal
import SwiftUI
import UniformTypeIdentifiers

enum MikoApplicationIdentity {
    static func isHost(_ identifier: String?) -> Bool {
        identifier == "ly.miko.Miko" || identifier == "local.miko.swiftui.center"
    }
}

// Persistent Finder/Launchpad entries; the actual window remains owned by miko.
enum AvoAppShortcuts {
    private static let queue = DispatchQueue(label: "ly.miko.app-shortcuts", qos: .utility)

    static func update(_ apps: [AndroidApp], device: String) {
        guard MikoApplicationIdentity.isHost(Bundle.main.bundleIdentifier) else { return }
        let host = Bundle.main.bundleURL.path
        queue.async {
            do { _ = try synchronize(apps, device: device, host: host) }
            catch { NSLog("miko app shortcuts: %@", error.localizedDescription) }
        }
    }

    static func reveal(_ apps: [AndroidApp], device: String, package: String, completion: @escaping (Result<URL, Error>) -> Void) {
        let host = Bundle.main.bundleURL.path
        queue.async {
            let result = Result {
                let shortcuts = try synchronize(apps, device: device, host: host)
                guard let shortcut = shortcuts[package] else { throw CocoaError(.fileNoSuchFile) }
                return shortcut
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func component(_ value: String) -> String {
        let cleaned = value.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "App" : cleaned
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func synchronize(_ apps: [AndroidApp], device: String, host: String) throws -> [String: URL] {
        let files = FileManager.default
        let directory = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications/miko Apps/\(component(device))", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let dataHome = ProcessInfo.processInfo.environment["MIKO_HOME"] ?? ""
        let launchEnvironment = dataHome.isEmpty ? "" : " --env " + shellQuote("MIKO_HOME=" + dataHome)
        var expected = Set<String>()
        var shortcuts: [String: URL] = [:]
        let nameCounts = Dictionary(grouping: apps, by: { component($0.name).precomposedStringWithCanonicalMapping.lowercased() }).mapValues(\.count)
        for app in apps {
            let id = digest(device + "\n" + app.package)
            let base = component(app.name)
            let name = nameCounts[base.precomposedStringWithCanonicalMapping.lowercased(), default: 0] > 1 ? "\(base) (\(app.package)).app" : "\(base).app"
            expected.insert(name)
            let bundle = directory.appendingPathComponent(name, isDirectory: true)
            shortcuts[app.package] = bundle
            let plistURL = bundle.appendingPathComponent("Contents/Info.plist")
            let existing = NSDictionary(contentsOf: plistURL)
            let iconData = app.icon.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
            let iconHash = iconData.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""
            if existing?["MikoShortcutDevice"] as? String == device,
               existing?["MikoShortcutPackage"] as? String == app.package,
               existing?["MikoShortcutHost"] as? String == host,
               (existing?["MikoShortcutHome"] as? String ?? "") == dataHome,
               existing?["CFBundleDisplayName"] as? String == app.name,
               existing?["MikoShortcutIconHash"] as? String == iconHash { continue }
            if files.fileExists(atPath: bundle.path),
               (existing?["MikoShortcutDevice"] as? String != device || existing?["MikoShortcutPackage"] as? String != app.package) { continue }
            let temporary = directory.appendingPathComponent(".\(UUID().uuidString).app", isDirectory: true)
            defer { try? files.removeItem(at: temporary) }
            let contents = temporary.appendingPathComponent("Contents", isDirectory: true)
            let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
            let resources = contents.appendingPathComponent("Resources", isDirectory: true)
            try files.createDirectory(at: macOS, withIntermediateDirectories: true)
            try files.createDirectory(at: resources, withIntermediateDirectories: true)
            let script = "#!/bin/sh\nexec /usr/bin/open -n\(launchEnvironment) -a \(shellQuote(host)) --args --miko-open-app \(shellQuote(device)) \(shellQuote(app.package))\n"
            let executable = macOS.appendingPathComponent("Launch")
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let info: [String: Any] = [
                "CFBundlePackageType": "APPL", "CFBundleIdentifier": "ly.miko.Miko.shortcut.\(id)",
                "CFBundleExecutable": "Launch", "CFBundleName": app.name, "CFBundleDisplayName": app.name,
                "CFBundleIconFile": "AppIcon.icns", "LSUIElement": true,
                "MikoShortcutDevice": device, "MikoShortcutPackage": app.package, "MikoShortcutHost": host,
                "MikoShortcutIconHash": iconHash, "MikoShortcutHome": dataHome,
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            if let iconData, let image = NSImage(data: iconData),
               let tiff = image.tiffRepresentation, let cg = NSBitmapImageRep(data: tiff)?.cgImage,
               let destination = CGImageDestinationCreateWithURL(resources.appendingPathComponent("AppIcon.icns") as CFURL, UTType.icns.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, cg, nil)
                CGImageDestinationFinalize(destination)
            }
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", temporary.path]
            try sign.run(); sign.waitUntilExit()
            guard sign.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            if files.fileExists(atPath: bundle.path) { try files.removeItem(at: bundle) }
            try files.moveItem(at: temporary, to: bundle)
            LSRegisterURL(bundle as CFURL, true)
        }
        for bundle in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where bundle.pathExtension == "app" && !expected.contains(bundle.lastPathComponent) {
            let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
            if info?["MikoShortcutDevice"] as? String == device { try files.removeItem(at: bundle) }
        }
        return shortcuts
    }
}

private final class AvoAppInputView: NSView, NSTextInputClient {
    var onText: ((String) -> Void)?
    var onDrop: ((URL) -> Void)?
    var pointerMoved: ((CGFloat) -> Void)?
    private var marked = NSAttributedString(string: "")
    private var markedSelection = NSRange(location: 0, length: 0)
    private let composition = NSTextField(labelWithString: "")
    override var acceptsFirstResponder: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { nil }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited], owner: self))
        super.updateTrackingAreas()
    }
    override func mouseMoved(with event: NSEvent) { pointerMoved?(bounds.maxY - convert(event.locationInWindow, from: nil).y) }
    override func mouseExited(with event: NSEvent) { pointerMoved?(.infinity) }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], urls.count == 1, let url = urls.first else { return false }
        onDrop?(url)
        return true
    }
    func insertText(_ string: Any, replacementRange: NSRange) {
        let value = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        marked = NSAttributedString(string: "")
        composition.removeFromSuperview()
        if !value.isEmpty { onText?(value) }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = (string as? NSAttributedString) ?? NSAttributedString(string: string as? String ?? "")
        markedSelection = selectedRange
        composition.stringValue = marked.string
        composition.font = .systemFont(ofSize: 16)
        composition.textColor = .labelColor
        composition.drawsBackground = true
        composition.backgroundColor = NSColor(WbColor.surface)
        composition.sizeToFit()
        composition.frame.origin = NSPoint(x: 12, y: 12)
        if composition.superview == nil { addSubview(composition, positioned: .above, relativeTo: nil) }
    }
    func unmarkText() { marked = NSAttributedString(string: ""); composition.removeFromSuperview() }
    func selectedRange() -> NSRange { hasMarkedText() ? markedSelection : NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { hasMarkedText() ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound, NSMaxRange(range) <= marked.length else { return nil }
        actualRange?.pointee = range
        return marked.attributedSubstring(from: range)
    }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.foregroundColor, .font] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        return window?.convertToScreen(convert(NSRect(x: 12, y: 12, width: 1, height: 24), to: nil)) ?? .zero
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    override func doCommand(by selector: Selector) { }
}

struct AvoAppWindowKey: Hashable {
    let device: String
    let package: String
}

private struct AvoAppDisplay: Decodable {
    struct Frame: Decodable { let shm_name: String }
    let boot_id: String
    let window_id: String
    let scanout: UInt8
    let width: Int
    let height: Int
    let frame: Frame
    let rotation: UInt32?

    var target: [String: Any] {
        ["boot_id": boot_id, "window_id": window_id, "scanout": Int(scanout)]
    }
}

enum AppFollowerState: Equatable {
    case opening, ready, missing, closed, failed(String)
}

final class AvoAppWindows: ObservableObject {
    private weak var model: CenterModel?
    @Published private var windows: [AvoAppWindowKey: AvoAppWindow] = [:]
    @Published private var opening = Set<AvoAppWindowKey>()
    private var requestedForeground: AvoAppWindowKey?
    private weak var requestingWindow: NSWindow?
    private var requestingApplication: pid_t?
    private var frontWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.orderedWindows.first { $0.isVisible && !$0.isMiniaturized && $0.isOnActiveSpace }
    }
    private var mappingOnOpen = Set<AvoAppWindowKey>()
    @Published private(set) var followerStates: [AvoAppWindowKey: AppFollowerState] = [:]
    private var waitingForBoot: [String: [(AndroidApp, AvoAppWindowKey, Bool)]] = [:]
    private var syncUpdates: AnyCancellable?

    func deviceID(for window: NSWindow?) -> String? {
        windows.first { $0.value.window === window }?.key.device
    }

    func sidebarVisible(for window: NSWindow?) -> Bool? {
        windows.values.first { $0.window === window }?.menuSidebarVisible
    }

    func toggleSidebar(for window: NSWindow?) {
        windows.values.first { $0.window === window }?.toggleSidebarFromMenu()
    }

    func toggleControls(for window: NSWindow?) {
        windows.values.first { $0.window === window }?.toggleControlsFromMenu()
    }

    var visibleWindows: [NSWindow] { windows.values.map(\.window).filter { $0.isVisible && !$0.isMiniaturized } }

    init(model: CenterModel) {
        self.model = model
        syncUpdates = model.syncHub.$session.sink { [weak self] session in
            guard let self else { return }
            guard let session else { self.followerStates.removeAll(); return }
            for (key, window) in Array(self.windows) where key.device == session.leader {
                for follower in session.followers where self.windows[AvoAppWindowKey(device: follower.device, package: key.package)] == nil {
                    let followerKey = AvoAppWindowKey(device: follower.device, package: key.package)
                    if self.followerStates[followerKey] == nil { self.open(window.app, device: follower.device, activate: false) }
                }
            }
        }
    }

    func stopRecording(device: String) -> Bool {
        for (key, window) in windows where key.device == device && window.stopRecordingIfActive() { return true }
        return false
    }

    func hasWindow(device: String) -> Bool { windows.keys.contains { $0.device == device } }
    func hasWindow(device: String, package: String) -> Bool { windows[AvoAppWindowKey(device: device, package: package)] != nil }
    func isOpening(device: String, package: String) -> Bool { opening.contains(AvoAppWindowKey(device: device, package: package)) }
    var layoutWindows: [(NSWindow, DeviceWindowLayoutSpec?)] {
        windows.values.sorted { $0.window.windowNumber < $1.window.windowNumber }.map { ($0.window, $0.gridLayoutSpec) }
    }
    var hasWindows: Bool { !windows.isEmpty }

    func setBadge(device: String, package: String, count: Int) {
        windows[AvoAppWindowKey(device: device, package: package)]?.setBadge(count)
    }

    func receivePlayback(_ data: [String: Any]) {
        for window in windows.values { window.receivePlayback(data) }
    }

    func receiveGamepadFeedback(device: String, boot: String, vibrating: Bool) {
        for window in windows.values { window.receiveGamepadFeedback(device: device, boot: boot, vibrating: vibrating) }
    }

    func followersReady(device: String, package: String) -> Bool {
        guard let session = model?.syncHub.session, session.leader == device else { return true }
        return session.followers.allSatisfy { windows[AvoAppWindowKey(device: $0.device, package: package)] != nil }
    }

    func retryFollower(_ app: AndroidApp, device: String) {
        guard let model else { return }
        let key = AvoAppWindowKey(device: device, package: app.package)
        followerStates[key] = .opening
        model.start(device, batchCompletion: { [weak self, weak model] started in
            guard let self, let model else { return }
            if case .failure(let error) = started { self.followerStates[key] = .failed(model.readable(error)); return }
            model.call("app.list", ["device": device]) { [weak self, weak model] result in
                guard let self, let model else { return }
                do {
                    let list = try model.decode(result.get(), as: AppList.self)
                    model.rememberApps(list.apps, device: device)
                    guard list.apps.contains(where: { $0.package == app.package }) else { self.followerStates[key] = .missing; return }
                    self.followerStates.removeValue(forKey: key)
                    self.open(app, device: device, activate: false)
                } catch { self.followerStates[key] = .failed(model.readable(error)) }
            }
        })
    }

    func focus(device: String, package: String) -> Bool {
        guard let window = windows[AvoAppWindowKey(device: device, package: package)] else { return false }
        window.focus()
        return true
    }

    func openMapping(_ app: AndroidApp, device: String) {
        let key = AvoAppWindowKey(device: device, package: app.package)
        if let window = windows[key] { window.focus(); window.openMapping(); return }
        guard model?.devices.contains(where: { $0.id == device }) == true else { return }
        mappingOnOpen.insert(key)
        open(app, device: device)
    }

    func open(_ app: AndroidApp, device: String, activate: Bool = true) {
        guard let model, let entry = model.devices.first(where: { $0.id == device }) else { return }
        let key = AvoAppWindowKey(device: device, package: app.package)
        if activate {
            requestedForeground = windows[key] == nil ? key : nil
            requestingWindow = frontWindow
            requestingApplication = NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        if let existing = windows[key] {
            if activate { model.rememberOpenedApp(app, device: device); existing.focus() }
            return
        }
        guard opening.insert(key).inserted else { return }
        if !activate {
            if let apps = model.lastInstalledApps[device], !apps.contains(where: { $0.package == app.package }) {
                opening.remove(key); followerStates[key] = .missing; return
            }
            followerStates[key] = .opening
        }
        if waitingForBoot[device] != nil {
            waitingForBoot[device]?.append((app, key, activate))
        } else if entry.running {
            model.call("avo.status", ["device": device, "hold_active": true]) { [weak self, weak model] result in
                switch result {
                case .success: self?.launch(app, key: key, activate: activate)
                case .failure(let error):
                    self?.opening.remove(key)
                    if self?.requestedForeground == key { self?.requestedForeground = nil }
                    self?.mappingOnOpen.remove(key)
                    if activate { model?.showError(error) } else { self?.followerStates[key] = .failed(model?.readable(error) ?? error.localizedDescription) }
                }
            }
        } else {
            waitingForBoot[device] = [(app, key, activate)]
            model.start(device, batchCompletion: { [weak self, weak model] result in
                guard let self else { return }
                let requests = self.waitingForBoot.removeValue(forKey: device) ?? []
                switch result {
                case .success:
                    for (app, key, activate) in requests { self.launch(app, key: key, activate: activate) }
                case .failure(let error):
                    for (_, key, _) in requests {
                        self.opening.remove(key)
                        self.mappingOnOpen.remove(key)
                        if self.requestedForeground == key { self.requestedForeground = nil }
                    }
                    for (_, key, activate) in requests {
                        if activate { model?.showError(error) } else { self.followerStates[key] = .failed(model?.readable(error) ?? error.localizedDescription) }
                    }
                }
            })
        }
    }

    private func launch(_ app: AndroidApp, key: AvoAppWindowKey, activate: Bool) {
        model?.call("avo.app_window_open", ["device": key.device, "package": key.package]) { [weak self] result in
            guard let self, let model = self.model else { return }
            self.opening.remove(key)
            do {
                let display = try model.decode(result.get(), as: AvoAppDisplay.self)
                do {
                    let window = try AvoAppWindow(app: app, display: display, device: key.device, model: model)
                    self.windows[key] = window
                    if !activate { self.followerStates[key] = .ready }
                    else { self.followerStates.removeValue(forKey: key) }
                    window.onClose = { [weak self] in
                        guard let self else { return }
                        self.windows.removeValue(forKey: key)
                        if let session = self.model?.syncHub.session,
                           session.leader == key.device || session.followers.contains(where: { $0.device == key.device }) {
                            self.followerStates[key] = .closed
                        }
                    }
                    let requested = self.requestedForeground == key
                    let shouldFocus = requested && self.requestingWindow === self.frontWindow &&
                        self.requestingApplication == NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let openMapping = self.mappingOnOpen.remove(key) != nil
                    if requested { self.requestedForeground = nil }
                    if activate || requested { model.rememberOpenedApp(app, device: key.device) }
                    if shouldFocus {
                        window.focus()
                        if openMapping { window.openMapping() }
                    } else {
                        window.mappingWhenFocused = openMapping
                        window.window.orderBack(nil)
                    }
                    window.startDockIcon(app: app)
                    window.setBadge(model.avoMacBridge.count(device: key.device, package: key.package))
                    if let session = model.syncHub.session, session.leader == key.device {
                        for follower in session.followers {
                            let followerKey = AvoAppWindowKey(device: follower.device, package: app.package)
                            if self.followerStates[followerKey] == nil { self.open(app, device: follower.device, activate: false) }
                        }
                    }
                } catch {
                    model.call("avo.app_window_close", display.target) { _ in }
                    throw error
                }
            } catch {
                self.mappingOnOpen.remove(key)
                if self.requestedForeground == key { self.requestedForeground = nil }
                if activate { model.showError(error) } else { self.followerStates[key] = .failed(model.readable(error)) }
            }
        }
    }

    func closeAll() {
        for window in Array(windows.values) { window.window.close() }
    }

    func close(device: String) -> Bool {
        for (key, window) in Array(windows) where key.device == device { window.window.performClose(nil) }
        return !windows.keys.contains { $0.device == device }
    }

    func closeForQuit() -> Bool {
        for window in Array(windows.values) { window.window.performClose(nil) }
        return windows.isEmpty
    }
}

private final class AvoDebugHostingView: NSHostingView<PlayerDebugOverlay> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class AvoAppWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let app: AndroidApp
    private let video: AvoPlayerView
    private let translation = ScreenTranslation()
    private weak var model: CenterModel?
    private var display: AvoAppDisplay
    private let device: String
    private let input = AvoAppInputView(frame: .zero)
    private let content = NSView()
    private var inputTrailing: NSLayoutConstraint?
    private var sidebarView: NSView?
    private var sidebarShown = false
    private var recordingStatusView: NSView?
    private var closeRecordingProgress: NSAlert?
    private var closingWithRecording = false

    var menuSidebarVisible: Bool? {
        guard !chrome.pictureInPicture, !window.styleMask.contains(.fullScreen) else { return nil }
        return chrome.sidebarVisible
    }

    func toggleSidebarFromMenu() {
        guard menuSidebarVisible != nil else { return }
        chrome.sidebarVisible.toggle()
        updateSidebar(controls: nil)
    }
    func toggleControlsFromMenu() {
        if let floatingControls { floatingControls.isHidden.toggle() }
        else if let titlebarControls { titlebarControls.view.isHidden.toggle() }
    }

    private var videoAspect: CGFloat = 1
    private let mappingTransport = PlayerTransport()
    private let mappingChrome = PlayerChromeState()
    private let mappingScreen = ScreenView(frame: .zero)
    private var gamepadSession: AvoPlayerSession?
    private var audioTap: AvoAudioTap?
    private var mappingPanel: NSPanel?
    private var gamepadPanel: NSPanel?
    private var gamepadPanelClose: AnyCancellable?
    private let scripts = PlayerScriptsCoordinator()
    private var languageUpdates: AnyCancellable?
    private var mappingUpdates: AnyCancellable?
    private var playbackUpdates: AnyCancellable?
    private var syncUpdates: AnyCancellable?
    private var mappedPoints: [Int: (Int, Int)] = [:]
    private var pressedKeys: [UInt16: String] = [:]
    private var keyMeta = 0
    private var waitingSyncNotice = false
    private let chrome = AvoAppChromeState()
    private var titlebarControls: NSTitlebarAccessoryViewController?
    private var floatingControls: NSView?
    private var debugOverlay: NSView?
    private var nativeTitlebar = false
    private var pictureRestore: (frame: NSRect, level: NSWindow.Level, behavior: NSWindow.CollectionBehavior)?
    private var poll: Timer?
    private var eventMonitor: Any?
    private var dock: AvoAppDockIcon?
    private var touching = false
    private var sending = false
    private var queuedInputs: [(params: [String: Any], drag: Bool)] = []
    var onClose: (() -> Void)?
    var mappingWhenFocused = false

    init(app: AndroidApp, display: AvoAppDisplay, device: String, model: CenterModel) throws {
        guard let metal = MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
        video = try AvoPlayerView(renderingWith: metal)
        self.app = app
        self.display = display
        self.device = device
        self.model = model
        let aspect = CGFloat(display.width) / CGFloat(display.height)
        videoAspect = aspect
        let size = GameWindowDefaultSize.content(visible: NSScreen.main?.visibleFrame, aspect: aspect, side: 0, decorations: 28)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.hidesOnDeactivate = false
        let deviceName = model.devices.first(where: { $0.id == device })?.name ?? device
        let multipleDevices = model.lastInstalledApps.values.filter { $0.contains(where: { $0.package == app.package }) }.count > 1
        let title = multipleDevices ? "\(app.name) — \(deviceName)" : app.name
        window.title = title
        window.contentAspectRatio = NSSize(width: display.width, height: display.height)
        window.isReleasedWhenClosed = false
        let background = PlayerWindowBackgroundView()
        background.install(content: content, title: title)
        window.contentView = background
        input.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(input)
        let trailing = input.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        inputTrailing = trailing
        NSLayoutConstraint.activate([input.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                                     input.topAnchor.constraint(equalTo: content.topAnchor),
                                     input.bottomAnchor.constraint(equalTo: content.bottomAnchor), trailing])
        video.translatesAutoresizingMaskIntoConstraints = false
        input.addSubview(video)
        NSLayoutConstraint.activate([
            video.leadingAnchor.constraint(equalTo: input.leadingAnchor), video.trailingAnchor.constraint(equalTo: input.trailingAnchor),
            video.topAnchor.constraint(equalTo: input.topAnchor), video.bottomAnchor.constraint(equalTo: input.bottomAnchor)
        ])
        languageUpdates = model.$language.sink { [weak self] language in
            self?.mappingTransport.language = language
            self?.translation.language = language
        }
        mappingTransport.prepareStreaming(device: device, width: display.width, height: display.height, executable: "")
        mappingTransport.avoFrameSize(NSSize(width: display.width, height: display.height))
        mappingTransport.avoPresentedFrame()
        if let directory = model.dataDirectory {
            mappingTransport.mapping.load(path: URL(fileURLWithPath: directory).appendingPathComponent("avo-keymaps/\(device).json").path)
            mappingTransport.mapping.updateForeground(app.package) { }
        }
        mappingTransport.inputObserver = { [weak self] message in self?.sendMappingInput(message) }
        mappingTransport.onReleasePlayerInput = { [weak self] in self?.mappingScreen.releaseHeldInputs() }
        mappingTransport.onGamepadEvent = { [weak self] event in self?.mappingScreen.receiveGamepadEvent(event) }
        mappingTransport.onGamepadReset = { [weak self] in self?.mappingScreen.resetGamepadPhysicalState() }
        mappingTransport.onStatus = { [weak self] text in
            guard let self, !text.isEmpty else { return }
            if self.closingWithRecording, self.mappingTransport.scriptRecording == .idle {
                if let error = self.mappingTransport.scriptError { self.finishCloseRecording(error: error) }
                else { self.continueClosingWithRecording() }
            } else { self.model?.showError(text) }
        }
        mappingScreen.transport = mappingTransport
        let gamepad = try AvoPlayerSession(model: model, transport: mappingTransport, name: device, width: display.width, height: display.height)
        gamepad.isGamepadWindowActive = { [weak self] in
            self?.window.isKeyWindow == true || self?.mappingPanel?.isKeyWindow == true || self?.gamepadPanel?.isKeyWindow == true
        }
        gamepad.startGamepadForAppWindow(boot: display.boot_id, window: window, target: display.target)
        gamepadSession = gamepad
        mappingScreen.showsExternalVideo = true
        mappingScreen.setAvoGeometry(NSSize(width: display.width, height: display.height), rotation: 0)
        mappingScreen.frame = input.bounds
        mappingScreen.autoresizingMask = [.width, .height]
        input.addSubview(mappingScreen, positioned: .above, relativeTo: video)
        translation.capture = { [weak video] in video?.translationFrame() }
        let translationOverlay = translation.makeView()
        translationOverlay.frame = input.bounds
        translationOverlay.autoresizingMask = [.width, .height]
        input.addSubview(translationOverlay, positioned: .above, relativeTo: mappingScreen)
        mappingTransport.mapping.onChange = { [weak self] in
            guard let self else { return }
            if !self.mappingTransport.mapping.enabled || self.mappingTransport.mapping.editing { self.mappingScreen.releaseHeldInputs() }
            self.mappingScreen.needsDisplay = true
            self.mappingScreen.isHidden = !self.mappingTransport.mapping.enabled && !self.mappingTransport.mapping.editing
            if !self.mappingScreen.isHidden, self.window.isKeyWindow { self.window.makeFirstResponder(self.mappingScreen) }
        }
        mappingScreen.isHidden = !mappingTransport.mapping.enabled
        mappingUpdates = mappingTransport.mapping.$editing.sink { [weak self] editing in
            if !editing, let panel = self?.mappingPanel {
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        }
        playbackUpdates = mappingTransport.$scriptPlayback.sink { [weak self] state in
            self?.mappingScreen.setScriptPlaybackBlocked(state != .idle)
        }
        syncUpdates = model.syncHub.$session.sink { [weak self] session in
            guard let self else { return }
            let follower = session?.followers.contains(where: { $0.device == self.device }) == true
            let role: PlayerSyncRole = follower ? .follower : session?.leader == self.device ? .leader : .off
            self.mappingTransport.syncRole = role
            let locked = follower && (session?.options.lock_followers ?? true)
            self.mappingTransport.syncFollowerLocked = locked
            self.mappingScreen.setSyncState(role: role, locked: locked)
        }
        input.onText = { [weak self] in self?.sendText($0) }
        input.onDrop = { [weak self] url in
            guard let self else { return }
            if PlayerDrop.isPackage(url) { self.model?.installAppPackages([url], preferredDevice: self.device) }
            else { self.model?.operation("file.push", id: self.device, params: ["local": url.path]) }
        }
        input.pointerMoved = { [weak self] distance in self?.floatingControls?.isHidden = distance > 52 }
        window.acceptsMouseMovedEvents = true
        switch model.appTitlebarStyles[app.package] {
        case "system": nativeTitlebar = true
        case "floating": nativeTitlebar = false
        default: nativeTitlebar = UserDefaults.standard.bool(forKey: "playerNativeTitlebar")
        }
        chrome.sidebarVisible = nativeTitlebar
        applyTitlebarStyle()
        window.center()
        video.onDisplaySize = { [weak self] size in
            guard let self, size.height > 0 else { return }
            let aspect = size.width / size.height
            let changedOrientation = (aspect > 1) != (self.videoAspect > 1)
            self.videoAspect = aspect
            self.window.contentAspectRatio = self.nativeTitlebar || self.sidebarShown ? .zero : size
            self.mappingTransport.avoFrameSize(size)
            self.mappingScreen.setAvoGeometry(size, rotation: Int(self.display.rotation ?? 0))
            if changedOrientation, let spec = self.gridLayoutSpec {
                let old = self.window.frame
                let visible = (self.window.screen ?? NSScreen.main)?.visibleFrame ?? old
                let width = min(old.height - spec.decorations, visible.width - spec.side, (visible.height - spec.decorations) * aspect)
                let frame = NSRect(x: old.midX - (width + spec.side) / 2,
                                   y: old.midY - (width / aspect + spec.decorations) / 2,
                                   width: width + spec.side, height: width / aspect + spec.decorations)
                self.window.setFrame(self.window.constrainFrameRect(frame, to: self.window.screen), display: true)
            }
        }
        video.useFrame(named: display.frame.shm_name, rotation: display.rotation ?? 0)
        video.onFramePresented = { [weak self] width, height, rotation in
            self?.mappingTransport.avoFramePresented(width: width, height: height, rotation: rotation)
        }
        poll = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel]) {
            [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .keyDown, !event.isARepeat,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .option],
               event.charactersIgnoringModifiers?.lowercased() == "i", NSApp.modalWindow == nil, self.window.attachedSheet == nil {
                self.toggleDebugOverlay()
                return nil
            }
            if event.type == .keyDown, !event.isARepeat,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .shift],
               event.charactersIgnoringModifiers?.lowercased() == "t", NSApp.modalWindow == nil, self.window.attachedSheet == nil {
                self.translation.toggle()
                return nil
            }
            if event.type == .leftMouseUp, self.touching {
                self.releaseTouch()
                return nil
            }
            if event.type != .keyDown && event.type != .keyUp && event.type != .flagsChanged,
               !self.input.bounds.contains(self.input.convert(event.locationInWindow, from: nil)) {
                if event.type == .leftMouseUp, !self.mappingScreen.isHidden {
                    self.mappingScreen.mouseUp(with: event)
                }
                return event
            }
            if event.type == .mouseMoved { self.input.mouseMoved(with: event); return event }
            if event.type == .leftMouseDown || event.type == .leftMouseUp || event.type == .leftMouseDragged,
               let controls = self.recordingStatusView,
               controls.bounds.contains(controls.convert(event.locationInWindow, from: nil)) {
                return event
            }
            if self.mappingTransport.syncFollowerLocked {
                if let bar = self.floatingControls, !bar.isHidden, bar.frame.contains(self.input.convert(event.locationInWindow, from: nil)), event.type != .keyDown, event.type != .keyUp { return event }
                if event.type == .keyDown && event.modifierFlags.contains(.command) { return event }
                return nil
            }
            if let model = self.model, !model.avoAppWindows.followersReady(device: self.device, package: self.app.package) {
                if let bar = self.floatingControls, !bar.isHidden, bar.frame.contains(self.input.convert(event.locationInWindow, from: nil)), event.type != .keyDown, event.type != .keyUp { return event }
                if event.type == .keyDown && event.modifierFlags.contains(.command) { return event }
                if !self.waitingSyncNotice {
                    self.waitingSyncNotice = true
                    self.model?.showError(self.model?.text("跟随应用尚未就绪，请打开同步器查看状态并重试。", "Follower apps are not ready. Check the synchronizer and retry.") ?? "Follower apps are not ready")
                }
                return nil
            }
            self.waitingSyncNotice = false
            if event.type == .keyDown, self.handleEditingShortcut(event) { return nil }
            if !self.mappingScreen.isHidden {
                if let bar = self.floatingControls, !bar.isHidden, bar.frame.contains(self.input.convert(event.locationInWindow, from: nil)), event.type != .keyDown, event.type != .keyUp { return event }
                switch event.type {
                case .keyDown: self.mappingScreen.keyDown(with: event); return nil
                case .keyUp: self.mappingScreen.keyUp(with: event); return nil
                case .flagsChanged: self.mappingScreen.flagsChanged(with: event); return nil
                case .leftMouseDown: self.window.makeFirstResponder(self.mappingScreen); self.mappingScreen.mouseDown(with: event); return nil
                case .leftMouseDragged: self.mappingScreen.mouseDragged(with: event); return nil
                case .leftMouseUp: self.mappingScreen.mouseUp(with: event); return nil
                default: break
                }
            }
            return self.forward(event) ? nil : event
        }
    }

    func focus() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(input)
    }

    func startDockIcon(app: AndroidApp) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let dock = AvoAppDockIcon(token: display.window_id, focus: { [weak self] in self?.focus() }, close: { [weak self] in self?.window.performClose(nil) })
        self.dock = dock
        dock.launch(app: AndroidApp(package: app.package, name: window.title, icon: app.icon))
    }

    func setBadge(_ count: Int) { dock?.setBadge(count) }

    private func refresh() {
        model?.call("avo.status", ["device": device]) { [weak self] result in
            guard let self, let model = self.model, let value = try? result.get(),
                  let status = try? model.decode(value, as: AvoPlayerConnection.self), status.boot_id == self.display.boot_id else { return }
            self.audioTap = status.audio_tap
        }
        model?.call("avo.app_window_info", display.target) { [weak self] result in
            guard let self, let model = self.model else { return }
            switch result {
            case .success(let value):
                if let next = try? model.decode(value, as: AvoAppDisplay.self) {
                    if !self.chrome.rotating { self.applyDisplay(next) }
                }
            case .failure(let error):
                if (error as? CenterMessageError)?.code == "not_found" { self.window.close() }
            }
        }
    }

    var gridLayoutSpec: DeviceWindowLayoutSpec? {
        guard !window.styleMask.contains(.fullScreen) else { return nil }
        return DeviceWindowLayoutSpec(aspect: videoAspect, side: sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0,
                                      decorations: nativeTitlebar ? WbLayout.windowDeviceToolbarWidth : 0, minimumHeight: minimumVideoHeight)
    }

    private func applyDisplay(_ next: AvoAppDisplay) {
        if display.rotation != next.rotation {
            releaseTouch()
            mappingScreen.releaseHeldInputs()
        }
        display = next
        video.useFrame(named: next.frame.shm_name, rotation: next.rotation ?? 0)
    }

    private func rotateWindow() {
        guard !chrome.rotating, let model else { return }
        chrome.rotating = true
        releaseTouch()
        mappingScreen.releaseHeldInputs()
        model.call("avo.app_window_rotate", display.target) { [weak self] result in
            guard let self else { return }
            self.chrome.rotating = false
            switch result {
            case .success(let value):
                guard let next = try? model.decode(value, as: AvoAppDisplay.self) else { return }
                self.applyDisplay(next)
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = model.text("旋转窗口失败", "Could not rotate window")
                alert.informativeText = model.readable(error)
                alert.beginSheetModal(for: self.window)
            }
        }
    }

    private func forward(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged:
            if let bar = floatingControls, !bar.isHidden,
               bar.frame.contains(input.convert(event.locationInWindow, from: nil)) { return false }
            if event.type == .leftMouseDown { window.makeFirstResponder(input) }
            let location = video.convert(event.locationInWindow, from: nil)
            let bounds = video.bounds
            let width = min(bounds.width, bounds.height * videoAspect)
            let height = min(bounds.height, bounds.width / videoAspect)
            let screen = NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
            if event.type == .leftMouseDown {
                guard screen.contains(location) else { return false }
                touching = true
            }
            guard touching else { return false }
            mappingTransport.noteInput()
            let x = normalized((location.x - screen.minX) / screen.width)
            let y = normalized((screen.maxY - location.y) / screen.height)
            enqueue(["position": naturalPoint(x, y)], drag: event.type == .leftMouseDragged)
            return true
        case .leftMouseUp:
            guard touching else { return false }
            releaseTouch()
            return true
        case .scrollWheel:
            let point = video.convert(event.locationInWindow, from: nil)
            guard video.bounds.contains(point), !touching else { return false }
            let x = normalized(point.x / video.bounds.width)
            let y = normalized(1 - point.y / video.bounds.height)
            let distance = Int(max(-6000, min(6000, event.scrollingDeltaY * 220)))
            guard distance != 0 else { return true }
            mappingTransport.noteInput()
            enqueue(["position": naturalPoint(x, y)])
            enqueue(["position": naturalPoint(x, min(32767, max(0, y + distance)))], drag: true)
            enqueue([:])
            return true
        case .keyDown:
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "v" {
                if let text = NSPasteboard.general.string(forType: .string) { enqueue(["paste": text]) }
                return true
            }
            guard !event.modifierFlags.contains(.command) else { return false }
            let specials: [UInt16: String] = [53: "Escape", 48: "Tab", 36: "Enter", 76: "Enter", 51: "Backspace", 117: "Delete", 123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp"]
            let key = specials[event.keyCode] ?? event.charactersIgnoringModifiers
            let composing = input.hasMarkedText() || (specials[event.keyCode] == nil && (NSTextInputContext.current?.selectedKeyboardInputSource?.lowercased().contains("inputmethod") ?? false))
            if let key, let code = androidKey(key), !composing {
                guard !event.isARepeat else { return true }
                pressedKeys[event.keyCode] = key
                enqueue(["key": code, "key_name": key, "key_down": true, "key_meta": androidMeta(event.modifierFlags)])
            } else { input.interpretKeyEvents([event]) }
            return true
        case .keyUp:
            guard let key = pressedKeys.removeValue(forKey: event.keyCode), let code = androidKey(key) else { return false }
            enqueue(["key": code, "key_name": key, "key_down": false, "key_meta": androidMeta(event.modifierFlags)])
            return true
        default: return false
        }
    }

    private func androidKey(_ key: String) -> Int? {
        let codes = ["Enter": 66, "Tab": 61, "Backspace": 67, "Escape": 4, "Delete": 112,
                     "ArrowLeft": 21, "ArrowRight": 22, "ArrowDown": 20, "ArrowUp": 19,
                     "MoveHome": 122, "MoveEnd": 123,
                     "Shift": 59, "Control": 113, "Alt": 57, " ": 62,
                     ",": 55, ".": 56, "`": 68, "-": 69, "=": 70, "[": 71, "]": 72, "\\": 73, ";": 74, "'": 75, "/": 76]
        if let code = codes[key] { return code }
        guard let scalar = key.uppercased().unicodeScalars.first, key.unicodeScalars.count == 1 else { return nil }
        if (65...90).contains(scalar.value) { return Int(scalar.value - 65) + 29 }
        if (48...57).contains(scalar.value) { return Int(scalar.value - 48) + 7 }
        return nil
    }

    private func androidMeta(_ flags: NSEvent.ModifierFlags) -> Int {
        (flags.contains(.shift) ? 1 : 0) | (flags.contains(.option) ? 2 : 0) | (flags.contains(.control) ? 0x1000 : 0)
    }

    private func handleEditingShortcut(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), !event.modifierFlags.contains(.option), !event.modifierFlags.contains(.control) else { return false }
        switch event.keyCode {
        case 123: editingChord("MoveHome"); return true
        case 124: editingChord("MoveEnd"); return true
        case 125: editingChord("MoveEnd", modifier: "Control"); return true
        case 126: editingChord("MoveHome", modifier: "Control"); return true
        case 51:
            editingChord("MoveHome", modifier: "Shift")
            editingChord("Backspace")
            return true
        default: break
        }
        guard let key = event.charactersIgnoringModifiers?.lowercased(), ["a", "c", "v", "x", "z"].contains(key) else { return false }
        if event.isARepeat { return true }
        if key == "v" {
            if let text = NSPasteboard.general.string(forType: .string) { enqueue(["paste": text]) }
            return true
        }
        editingChord(key, modifier: "Control")
        return true
    }

    private func editingChord(_ key: String, modifier: String? = nil) {
        guard let code = androidKey(key) else { return }
        let meta = modifier == "Control" ? 0x1000 : (modifier == "Shift" ? 1 : 0)
        if let modifier, let modifierCode = androidKey(modifier) {
            enqueue(["key": modifierCode, "key_name": modifier, "key_down": true, "key_meta": meta])
        }
        enqueue(["key": code, "key_name": key, "key_down": true, "key_meta": meta])
        enqueue(["key": code, "key_name": key, "key_down": false, "key_meta": meta])
        if let modifier, let modifierCode = androidKey(modifier) {
            enqueue(["key": modifierCode, "key_name": modifier, "key_down": false, "key_meta": 0])
        }
    }

    private func sendText(_ text: String) {
        var part = ""
        for character in text {
            if part.utf8.count + character.utf8.count > 256, !part.isEmpty {
                enqueue(["text": part]); part = ""
            }
            part.append(character)
        }
        if !part.isEmpty { enqueue(["text": part]) }
    }

    private func applyTitlebarStyle() {
        if let accessory = titlebarControls, let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        titlebarControls = nil
        floatingControls?.removeFromSuperview()
        floatingControls = nil
        recordingStatusView?.removeFromSuperview()
        let controls = AvoAppWindowControls(native: nativeTitlebar,
            back: { [weak self] in self?.enqueue(["key": 4]) },
            home: { [weak self] in self?.enqueue(["key": 3]) },
            rotate: { [weak self] in self?.rotateWindow() },
            mapping: { [weak self] in self?.openMapping() },
            sync: { [weak self] in guard let self else { return }; self.model?.openSyncPanel(preselect: [self.device], app: self.app) },
            gamepad: { [weak self] in self?.openGamepad() },
            scripts: { [weak self] in guard let self else { return }; self.scripts.present(transport: self.mappingTransport) },
            scriptRecord: { [weak self] in self?.mappingTransport.scriptRecordStart() },
            scriptStop: { [weak self] in guard let self else { return }; self.mappingTransport.scriptRecordStop(name: PlayerScriptFormat.suggestedRecordingName(language: self.mappingTransport.language)) },
            center: { (NSApp.delegate as? CenterWindowPresenting)?.showCenterWindow() },
            tools: { [weak self] in guard let self else { return }; self.model?.openAdvanced(self.device, name: self.window.title, relativeTo: self.window) },
            screenshot: { [weak self] in self?.saveScreenshot() }, translation: translation,
            debug: { [weak self] in self?.toggleDebugOverlay() },
            record: { [weak self] in self?.toggleRecording() },
            install: { [weak self] in guard let self else { return }; self.model?.chooseFile(device: self.device, apk: true) },
            send: { [weak self] in guard let self else { return }; self.model?.chooseFile(device: self.device, apk: false) },
            fullscreen: { [weak self] in
                guard let self else { return }
                if self.chrome.pictureInPicture { self.togglePictureInPicture() }
                self.window.toggleFullScreen(nil)
            },
            pin: { [weak self] in
                guard let self else { return }
                self.chrome.pinned.toggle()
                self.window.level = self.chrome.pinned ? .floating : .normal
            },
            picture: { [weak self] in self?.togglePictureInPicture() },
            toggleSidebar: { [weak self] in
                guard let self, !self.window.styleMask.contains(.fullScreen) else { return }
                self.chrome.sidebarVisible.toggle()
                self.updateSidebar(controls: nil)
            },
            toggle: { [weak self] in
                guard let self, !self.window.styleMask.contains(.fullScreen) else { return }
                self.nativeTitlebar.toggle()
                self.chrome.sidebarVisible = self.nativeTitlebar
                self.model?.setAppTitlebarStyle(self.app.package, style: self.nativeTitlebar ? "system" : "floating")
                self.applyTitlebarStyle()
            },
            chrome: chrome, transport: mappingTransport)
        let status = NSHostingView(rootView: AvoAppRecordingStatus(controls: controls, chrome: chrome, transport: mappingTransport))
        status.sizingOptions = [.intrinsicContentSize]
        status.translatesAutoresizingMaskIntoConstraints = false
        input.addSubview(status, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: input.topAnchor, constant: nativeTitlebar ? 8 : 42),
            status.trailingAnchor.constraint(equalTo: input.trailingAnchor, constant: -8),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: input.leadingAnchor, constant: 4)
        ])
        recordingStatusView = status
        updateSidebar(controls: controls)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.styleMask.insert(.fullSizeContentView)
        window.toolbar = nativeTitlebar ? NSToolbar(identifier: "miko.player.titlebar") : nil
        window.toolbarStyle = .unifiedCompact
        (window.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = nativeTitlebar && !window.styleMask.contains(.fullScreen)
        if nativeTitlebar {
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .right
            let view = NSHostingView(rootView: controls)
            view.frame = NSRect(x: 0, y: 0, width: chrome.pictureInPicture ? 29 : (chrome.sidebarVisible ? 156 : 185), height: 28)
            accessory.view = view
            window.addTitlebarAccessoryViewController(accessory)
            titlebarControls = accessory
        } else {
            let view = NSHostingView(rootView: controls)
            view.translatesAutoresizingMaskIntoConstraints = false
            input.addSubview(view, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([view.centerXAnchor.constraint(equalTo: input.centerXAnchor),
                                         view.leadingAnchor.constraint(greaterThanOrEqualTo: input.leadingAnchor, constant: 2),
                                         view.trailingAnchor.constraint(lessThanOrEqualTo: input.trailingAnchor, constant: -2),
                                         view.topAnchor.constraint(equalTo: input.topAnchor, constant: 7)])
            floatingControls = view
        }
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = !nativeTitlebar
        }
        if !window.styleMask.contains(.fullScreen), !chrome.pictureInPicture {
            var frame = window.frame
            let top = frame.maxY
            let side = sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0
            frame.size.height = round((frame.width - side) / videoAspect) + (nativeTitlebar ? WbLayout.windowDeviceToolbarWidth : 0)
            frame.origin.y = top - frame.height
            window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
        }
    }

    private func toggleDebugOverlay() {
        if let debugOverlay {
            debugOverlay.removeFromSuperview()
            self.debugOverlay = nil
            chrome.debugOverlay = false
            return
        }
        let view = AvoDebugHostingView(rootView: PlayerDebugOverlay(transport: mappingTransport) { [weak self] done in
            guard let session = self?.gamepadSession else { done(nil); return }
            session.sampleHostMemory(done)
        })
        view.frame = input.bounds
        view.autoresizingMask = [.width, .height]
        input.addSubview(view, positioned: .above, relativeTo: mappingScreen)
        debugOverlay = view
        chrome.debugOverlay = true
    }

    private func updateSidebar(controls: AvoAppWindowControls?) {
        if let controls {
            sidebarView?.removeFromSuperview()
            let view = NSHostingView(rootView: AvoAppToolSidebar(controls: controls, transport: mappingTransport,
                chrome: chrome, key: { [weak self] key in self?.enqueue(["key": key]) }))
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            NSLayoutConstraint.activate([view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                                         view.topAnchor.constraint(equalTo: content.topAnchor),
                                         view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                                         view.widthAnchor.constraint(equalToConstant: WbLayout.windowDeviceToolbarWidth)])
            sidebarView = view
        }
        let show = chrome.sidebarVisible && !chrome.pictureInPicture
        titlebarControls?.view.frame.size.width = chrome.pictureInPicture ? 29 : (chrome.sidebarVisible ? 156 : 185)
        let delta = (show ? WbLayout.windowDeviceToolbarWidth : 0) - (sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0)
        sidebarShown = show
        sidebarView?.isHidden = !show
        inputTrailing?.constant = show ? -WbLayout.windowDeviceToolbarWidth : 0
        window.contentAspectRatio = (nativeTitlebar || show) ? .zero : NSSize(width: videoAspect, height: 1)
        if delta != 0, !window.styleMask.contains(.fullScreen) {
            var frame = window.frame
            frame.size.width += delta
            window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
        }
    }

    private var minimumVideoHeight: CGFloat {
        if nativeTitlebar {
            return DeviceWindowLayout.minimumVideoHeight(aspect: videoAspect, nativeControlsWidth: chrome.pictureInPicture ? 29 : 185)
        }
        return max(180, ceil(200 / videoAspect))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !sender.styleMask.contains(.fullScreen) else { return frameSize }
        let decoration = nativeTitlebar ? WbLayout.windowDeviceToolbarWidth : 0
        let side = sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0
        let proposedHeight = max(minimumVideoHeight, frameSize.height - decoration)
        let widthHeight = max(minimumVideoHeight, (frameSize.width - side) / videoAspect)
        let currentHeight = sender.frame.height - decoration
        let height = abs(proposedHeight - currentHeight) >= abs(widthHeight - currentHeight) ? proposedHeight : widthHeight
        return NSSize(width: round(height * videoAspect) + side, height: round(height) + decoration)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        chrome.fullScreen = true
        (window.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        chrome.fullScreen = false
        (window.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = nativeTitlebar
    }

    private func togglePictureInPicture() {
        guard !window.styleMask.contains(.fullScreen) else {
            model?.showError(model?.text("请先退出全屏，再使用画中画。", "Exit full screen before using picture in picture.") ?? "Exit full screen first.")
            return
        }
        if let restore = pictureRestore {
            pictureRestore = nil
            chrome.pictureInPicture = false
            window.collectionBehavior = restore.behavior
            window.level = restore.level
            applyTitlebarStyle()
            window.setFrame(window.constrainFrameRect(restore.frame, to: window.screen), display: true, animate: true)
        } else {
            pictureRestore = (window.frame, window.level, window.collectionBehavior)
            chrome.pictureInPicture = true
            window.level = .floating
            window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
            applyTitlebarStyle()
            let aspect = videoAspect
            let content = aspect >= 1 ? NSSize(width: 320, height: 320 / aspect) : NSSize(width: 320 * aspect, height: 320)
            let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
            let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
            let frame = NSRect(x: visible.maxX - size.width - 20, y: visible.minY + 20, width: size.width, height: size.height)
            window.setFrame(frame, display: true, animate: true)
        }
    }

    func openMapping() {
        guard !mappingTransport.syncFollowerLocked else { model?.showError(model?.text("同步跟随设备不能编辑键位。", "A sync follower cannot edit key mappings.") ?? "Sync follower locked"); return }
        if !mappingTransport.mapping.editing { mappingChrome.beginMapping(transport: mappingTransport) }
        guard mappingTransport.mapping.editing else { return }
        if mappingPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 580),
                                styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
            panel.title = model?.text("键位映射", "Key Mapping") ?? "Key Mapping"
            panel.isReleasedWhenClosed = false
            panel.useContentTitlebar()
            panel.contentView = NSHostingView(rootView: AvoMappingPanel(transport: mappingTransport, chrome: mappingChrome).background(WbColor.surface))
            mappingPanel = panel
        }
        if let mappingPanel { presentGamePanel(mappingPanel) }
    }

    private func openGamepad() {
        if gamepadPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 520), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
            panel.title = model?.text("游戏手柄", "Game Controllers") ?? "Game Controllers"
            panel.isReleasedWhenClosed = false
            panel.useContentTitlebar()
            panel.contentView = NSHostingView(rootView: GamepadPanel(transport: mappingTransport))
            gamepadPanelClose = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: panel)
                .sink { [weak self, weak panel] _ in
                    if let panel { panel.parent?.removeChildWindow(panel) }
                    self?.mappingTransport.gamepadTestOnly = false
                }
            gamepadPanel = panel
        }
        if let gamepadPanel { presentGamePanel(gamepadPanel) }
    }

    private func presentGamePanel(_ panel: NSPanel) {
        panel.positionForOpening(relativeTo: window)
        if panel.parent !== window { window.addChildWindow(panel, ordered: .above) }
        panel.makeKeyAndOrderFront(nil)
    }

    private func sendMappingInput(_ message: [String: Any]) {
        guard !mappingTransport.syncFollowerLocked else { return }
        guard let type = message["type"] as? String else { return }
        switch type {
        case "touch", "mapped_touch":
            guard let x = message["x"] as? Double, let y = message["y"] as? Double,
                  let down = message["down"] as? Bool else { return }
            let id = message["id"] as? Int ?? 1
            if down {
                let point = naturalPoint(normalized(CGFloat(x)), normalized(CGFloat(y)))
                mappedPoints[id] = (point[0], point[1])
            } else { mappedPoints.removeValue(forKey: id) }
            let points = mappedPoints.sorted { $0.key < $1.key }.map { ["id": $0.key, "x": $0.value.0, "y": $0.value.1] }
            enqueue(["points": points])
        case "text", "paste":
            if let text = message["text"] as? String { sendText(text) }
        case "key":
            guard let down = message["down"] as? Bool, let key = message["key"] as? String else { return }
            let modifier = ["Shift": 1, "Alt": 2, "Control": 0x1000][key] ?? 0
            if down { keyMeta |= modifier } else { keyMeta &= ~modifier }
            if let code = androidKey(key) { enqueue(["key": code, "key_name": key, "key_down": down, "key_meta": keyMeta]) }
            else if down, key.count == 1 { sendText(key) }
        case "release":
            mappedPoints.removeAll()
            enqueue(["points": []])
        default:
            if type.hasPrefix("script_") { gamepadSession?.receive(message) }
        }
    }

    func receivePlayback(_ data: [String: Any]) { gamepadSession?.receivePlayback(data) }
    func receiveGamepadFeedback(device: String, boot: String, vibrating: Bool) {
        gamepadSession?.receiveGamepadFeedback(device: device, bootID: boot, vibrating: vibrating)
    }

    private func saveScreenshot() {
        guard let image = video.screenshot() else { model?.showError(model?.text("画面尚未就绪。", "The display is not ready.") ?? "Display unavailable"); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "\(window.title).png"
        guard panel.runOwnedModal(for: window) == .OK, let url = panel.url else { return }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            model?.showError(CocoaError(.fileWriteUnknown)); return
        }
        CGImageDestinationAddImage(destination, image, nil)
        if !CGImageDestinationFinalize(destination) { model?.showError(CocoaError(.fileWriteUnknown)) }
    }

    func stopRecordingIfActive() -> Bool {
        guard chrome.recording else { return false }
        if !chrome.finishingVideo {
            chrome.finishingVideo = true
            video.finishRecording()
        }
        return true
    }

    private func toggleRecording() {
        if stopRecordingIfActive() { return }
        guard model?.recording.contains(device) == false else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "\(window.title).mp4"
        guard panel.runOwnedModal(for: window) == .OK, let url = panel.url else { return }
        do {
            let includeAudio = model?.recordAudio == true
            try video.startRecording(url: url, audio: includeAudio ? audioTap : nil) { [weak self] result in
                guard let self else { return }
                self.chrome.recording = false
                self.chrome.finishingVideo = false
                self.model?.recording.remove(self.device)
                if self.closingWithRecording {
                    switch result {
                    case .success: self.continueClosingWithRecording()
                    case .failure(let error): self.finishCloseRecording(error: self.model?.readable(error) ?? error.localizedDescription)
                    }
                    return
                }
                switch result {
                case .failure(let error): self.model?.showError(error)
                case .success(let saved):
                    if includeAudio && (!saved.audio || !saved.audioReceived) {
                        self.model?.showToast(self.model?.text("录屏已保存，但没有接收到设备声音。", "Recording saved without device audio.") ?? "Recording saved without audio.")
                    }
                }
            }
            chrome.recording = true
            model?.recording.insert(device)
        } catch { model?.showError(error) }
    }

    private func naturalPoint(_ x: Int, _ y: Int) -> [Int] {
        switch display.rotation {
        case 1: return [32767 - y, x]
        case 2: return [32767 - x, 32767 - y]
        case 3: return [y, 32767 - x]
        default: return [x, y]
        }
    }

    private func normalized(_ position: CGFloat) -> Int { Int((min(1, max(0, position)) * 32_767).rounded()) }

    private func enqueue(_ params: [String: Any], drag: Bool = false) {
        if drag, queuedInputs.last?.drag == true { queuedInputs.removeLast() }
        queuedInputs.append((params, drag))
        sendNext()
    }

    private func sendNext() {
        guard !sending, !queuedInputs.isEmpty, let model else { return }
        sending = true
        let next = queuedInputs.removeFirst()
        model.call("avo.app_window_input", display.target.merging(next.params) { _, new in new }) { [weak self] result in
            guard let self else { return }
            self.sending = false
            switch result {
            case .success(let value):
                if let count = (value as? [String: Any])?["event_count"] as? Int, self.mappingTransport.scriptRecording != .idle {
                    self.mappingTransport.applyScriptNotification(["op": "record", "event_count": count])
                }
                self.sendNext()
            case .failure(let error):
                self.queuedInputs.removeAll()
                self.releaseTouch()
                self.model?.showError(error)
            }
        }
    }

    private func releaseTouch() {
        guard touching else { return }
        touching = false
        enqueue([:])
    }

    func windowDidResignKey(_ notification: Notification) {
        releaseTouch()
        mappingScreen.releaseHeldInputs()
        for key in pressedKeys.values { if let code = androidKey(key) { enqueue(["key": code, "key_name": key, "key_down": false, "key_meta": 0]) } }
        pressedKeys.removeAll()
        keyMeta = 0
        gamepadSession?.release()
    }

    private func continueClosingWithRecording() {
        if mappingTransport.scriptRecording != .idle {
            mappingTransport.scriptRecordStop(name: PlayerScriptFormat.suggestedRecordingName(language: mappingTransport.language))
        } else if !stopRecordingIfActive() {
            finishCloseRecording()
        }
    }

    private func finishCloseRecording(error: String? = nil) {
        if let progress = closeRecordingProgress { window.endSheet(progress.window) }
        closeRecordingProgress = nil
        closingWithRecording = false
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let error {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = t("录制保存失败", "Could Not Save Recording", self.mappingTransport.language)
                alert.informativeText = error
                alert.beginSheetModal(for: self.window)
            } else { self.window.performClose(nil) }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closingWithRecording || sender.attachedSheet != nil { return false }
        if mappingTransport.scriptRecording != .idle || chrome.recording {
            let alert = NSAlert()
            let language = mappingTransport.language
            alert.messageText = t("关闭前保存录制？", "Save Recordings Before Closing?", language)
            alert.informativeText = t("此窗口仍在录屏或录制操作。保存完成后会关闭窗口。", "This window is still recording. It will close after the recordings are saved.", language)
            alert.addButton(withTitle: t("继续录制", "Continue Recording", language))
            alert.addButton(withTitle: t("停止并保存", "Stop and Save", language)).keyEquivalent = ""
            alert.beginSheetModal(for: sender) { [weak self] response in
                guard let self, response == .alertSecondButtonReturn else { return }
                self.closingWithRecording = true
                let progress = NSAlert()
                progress.messageText = t("正在保存录制…", "Saving Recordings…", language)
                let indicator = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 230, height: 16))
                indicator.startAnimation(nil)
                progress.accessoryView = indicator
                progress.addButton(withTitle: t("关闭窗口", "Close Window", language)).isEnabled = false
                self.closeRecordingProgress = progress
                progress.beginSheetModal(for: sender)
                self.continueClosingWithRecording()
            }
            return false
        }
        if mappingTransport.mapping.hasUnsavedChanges {
            let alert = NSAlert()
            alert.messageText = model?.text("放弃未保存的键位修改？", "Discard unsaved key mapping changes?") ?? "Discard changes?"
            alert.addButton(withTitle: model?.text("继续编辑", "Keep Editing") ?? "Keep Editing")
            alert.addButton(withTitle: model?.text("放弃并关闭", "Discard and Close") ?? "Discard and Close")
            guard alert.runOwnedModal(for: window) == .alertSecondButtonReturn else { return false }
        }
        if mappingTransport.mapping.editing { mappingTransport.mapping.cancel() }
        return true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if mappingWhenFocused {
            mappingWhenFocused = false
            openMapping()
        }
    }

    func windowWillClose(_ notification: Notification) {
        debugOverlay?.removeFromSuperview()
        debugOverlay = nil
        if translation.active { translation.toggle() }
        gamepadSession?.stop()
        scripts.close()
        gamepadPanel?.close()
        mappingScreen.releaseHeldInputs()
        mappingPanel?.close()
        poll?.invalidate()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        queuedInputs.removeAll()
        dock?.close()
        model?.call("avo.app_window_close", display.target) { _ in }
        onClose?()
    }
}

private struct AvoMappingPanel: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var chrome: PlayerChromeState

    var body: some View {
        KeyMappingSidePanel(transport: transport, mapping: transport.mapping, chrome: chrome)
            .alert(t("放弃未保存的键位修改？", "Discard unsaved key mapping changes?", transport.language),
                   isPresented: $chrome.confirmCancelMapping) {
                Button(t("继续编辑", "Keep Editing", transport.language), role: .cancel) { }
                Button(t("放弃修改", "Discard", transport.language), role: .destructive) { transport.mapping.cancel() }
            }
    }
}

private final class AvoAppChromeState: ObservableObject {
    @Published var recording = false
    @Published var finishingVideo = false
    @Published var pinned = false
    @Published var fullScreen = false
    @Published var pictureInPicture = false
    @Published var sidebarVisible = false
    @Published var debugOverlay = false
    @Published var compactControls = false
    @Published var rotating = false
}

private struct AvoAppWindowControls: View {
    var language: Int { transport.language }
    let native: Bool
    let back: () -> Void
    let home: () -> Void
    let rotate: () -> Void
    let mapping: () -> Void
    let sync: () -> Void
    let gamepad: () -> Void
    let scripts: () -> Void
    let scriptRecord: () -> Void
    let scriptStop: () -> Void
    let center: () -> Void
    let tools: () -> Void
    let screenshot: () -> Void
    @ObservedObject var translation: ScreenTranslation
    let debug: () -> Void
    let record: () -> Void
    let install: () -> Void
    let send: () -> Void
    let fullscreen: () -> Void
    let pin: () -> Void
    let picture: () -> Void
    let toggleSidebar: () -> Void
    let toggle: () -> Void
    @ObservedObject var chrome: AvoAppChromeState
    @ObservedObject var transport: PlayerTransport

    var body: some View {
        let bar = ViewThatFits(in: .horizontal) {
            controls(compact: false)
            controls(compact: true)
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium))
        if native { bar } else { bar.modifier(FloatingPlayerBarStyle()) }
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 0) {
            if !native {
                FloatingWindowButtons(fullscreen: chrome.fullScreen, toggleFullscreen: fullscreen).fixedSize()
                    .padding(.trailing, 10)
            }
            if chrome.pictureInPicture {
                Button(action: picture) { Image(systemName: "pip.exit").frame(width: 29, height: 28).contentShape(Rectangle()) }
                    .help(t("退出画中画", "Exit Picture in Picture", language)).accessibilityLabel(t("退出画中画", "Exit Picture in Picture", language))
            } else {
                if !compact {
                    Button(action: back) { Image(systemName: WbIcon.back).frame(width: 29, height: 28).contentShape(Rectangle()) }.help(t("返回", "Back", language)).accessibilityLabel(t("返回", "Back", language))
                    Button(action: mapping) { Image(systemName: "keyboard").frame(width: 29, height: 28).contentShape(Rectangle()) }.help(t("键位映射", "Key Mapping", language)).accessibilityLabel(t("键位映射", "Key Mapping", language))
                    Button(action: sync) { Image(systemName: "rectangle.on.rectangle").frame(width: 29, height: 28).contentShape(Rectangle()) }.help(t("同步器", "Synchronizer", language)).accessibilityLabel(t("同步器", "Synchronizer", language))
                }
                recordingMenu
                if native {
                    if !chrome.sidebarVisible { moreControl(compact: compact) }
                    Button(action: toggleSidebar) {
                        Image(systemName: chrome.sidebarVisible ? WbIcon.hideDetails : WbIcon.showDetails).frame(width: WbLayout.windowDeviceToolbarWidth, height: 28).contentShape(Rectangle())
                    }
                        .help(chrome.sidebarVisible ? t("隐藏侧边栏", "Hide Sidebar", language) : t("显示侧边栏", "Show Sidebar", language))
                        .accessibilityLabel(chrome.sidebarVisible ? t("隐藏侧边栏", "Hide Sidebar", language) : t("显示侧边栏", "Show Sidebar", language))
                }
                if !native {
                    Button(action: toggleSidebar) {
                        Image(systemName: chrome.sidebarVisible ? WbIcon.hideDetails : WbIcon.showDetails).frame(width: 29, height: 28).contentShape(Rectangle())
                    }.accessibilityLabel(chrome.sidebarVisible ? t("隐藏侧边栏", "Hide Sidebar", language) : t("显示侧边栏", "Show Sidebar", language))
                }
                if !native { moreControl(compact: compact) }
            }
        }
        .onAppear { chrome.compactControls = compact }
    }

    private var recordingMenu: some View {
        Menu {
            videoRecordingMenuItem
            if transport.scriptRecording == .idle {
                Button(t("开始操作录制", "Start Operation Recording", language), action: scriptRecord)
                    .disabled(transport.scriptPlaybackActive || transport.syncFollowerLocked)
            } else {
                Button(t("停止并保存操作录制", "Stop and Save Operation Recording", language), action: scriptStop)
                    .disabled(transport.scriptRecordFinishing)
            }
            Button(t("管理操作录制…", "Manage Operation Recordings…", language), action: scripts)
        } label: {
            Image(systemName: videoRecording.symbol).frame(width: 29, height: 28).contentShape(Rectangle())
                .foregroundStyle(videoRecording.activeTint ?? Color.primary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(t("录制视频或操作", "Record video or operations", language))
        .accessibilityLabel(t("录制视频或操作", "Record video or operations", language))
    }

    fileprivate var videoRecording: PlayerSidebarTool {
        let state: PlayerTransport.RecordingState = chrome.finishingVideo ? .stopping : chrome.recording ? .recording : .idle
        return .videoRecording(state, language: language, action: record)
    }

    private var videoRecordingMenuItem: some View {
        Button(videoRecording.label, systemImage: videoRecording.symbol, action: videoRecording.action)
            .disabled(!videoRecording.enabled)
    }

    private func moreControl(compact: Bool) -> some View {
        Menu {
            moreMenuContent(compact: compact, includesSidebarTools: true)
        } label: { Image(systemName: "ellipsis").frame(width: 29, height: 28).contentShape(Rectangle()) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(t("更多控制", "More controls", language))
        .accessibilityLabel(t("更多控制", "More controls", language))
    }

    @ViewBuilder
    func moreMenuContent(compact: Bool, includesSidebarTools: Bool) -> some View {
        if compact {
            if includesSidebarTools { Button(t("返回", "Back", language), action: back) }
            Button(t("键位映射", "Key Mapping", language), action: mapping)
            Button(t("同步器", "Synchronizer", language), action: sync)
            Divider()
        }
        Menu(t("画面", "Display", language)) {
            if includesSidebarTools {
                Button(t("旋转窗口", "Rotate Window", language), action: rotate).disabled(chrome.rotating)
            }
            Button(chrome.debugOverlay ? t("隐藏调试浮层", "Hide Debug Overlay", language) : t("显示调试浮层", "Show Debug Overlay", language), action: debug)
            ScreenTranslationMenu(model: translation, language: language)
            AvoSharpnessMenu(language: language)
            if includesSidebarTools {
                Button(t("截图", "Screenshot", language), action: screenshot)
                videoRecordingMenuItem
            }
        }
        if includesSidebarTools {
            Button(t("游戏手柄…", "Game Controllers…", language), action: gamepad)
            Menu(t("文件", "Files", language)) {
                Button(t("安装 APK", "Install APK", language), action: install)
                Button(t("发送文件", "Send File", language), action: send)
            }
        }
        Menu(t("此引擎", "This Engine", language)) {
            Button(transport.outputMuted ? t("取消引擎静音", "Unmute Engine", language) : t("静音此引擎", "Mute This Engine", language)) {
                transport.onSetOutputMute?(!transport.outputMuted)
            }.disabled(transport.outputMuteBusy).onAppear { transport.onRefreshOutputMute?() }
            Button(t("引擎工具箱", "Engine Toolbox", language), action: tools)
        }
        Divider()
        Menu(t("窗口", "Window", language)) {
            Button(chrome.fullScreen ? t("退出全屏", "Exit Full Screen", language) : t("进入全屏", "Enter Full Screen", language), action: fullscreen)
            Button(chrome.pinned ? t("取消置顶", "Stop Keeping on Top", language) : t("窗口置顶", "Keep on Top", language), action: pin)
            Button(chrome.pictureInPicture ? t("退出画中画", "Exit Picture in Picture", language) : t("进入画中画", "Enter Picture in Picture", language), action: picture)
            Button(native ? t("使用悬浮标题栏", "Use Floating Title Bar", language) : t("使用系统标题栏", "Use System Title Bar", language), action: toggle)
        }
        Button(t("打开应用中心", "Open App Center", language), action: center)
    }
}

private struct AvoAppRecordingStatus: View {
    let controls: AvoAppWindowControls
    @ObservedObject var chrome: AvoAppChromeState
    @ObservedObject var transport: PlayerTransport
    private var language: Int { transport.language }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if chrome.recording {
                recordingRow(chrome.finishingVideo ? t("正在保存视频…", "Saving video…", language) : t("正在录制视频", "Recording video", language)) {
                    Button(t("停止", "Stop", language), action: controls.record).disabled(chrome.finishingVideo)
                        .accessibilityLabel(t("停止视频录制", "Stop video recording", language))
                }
            }
            if transport.scriptRecording != .idle {
                let paused = transport.scriptRecording == .paused
                recordingRow(transport.scriptRecordFinishing ? t("正在保存操作…", "Saving operations…", language) :
                             paused ? t("操作录制已暂停", "Operation recording paused", language) : t("正在录制操作", "Recording operations", language)) {
                    Button(paused ? t("继续", "Resume", language) : t("暂停", "Pause", language)) {
                        if paused { transport.scriptRecordResume() } else { transport.scriptRecordPause() }
                    }.disabled(transport.scriptRecordFinishing)
                    Button(t("停止", "Stop", language), action: controls.scriptStop).disabled(transport.scriptRecordFinishing)
                        .accessibilityLabel(t("停止操作录制", "Stop operation recording", language))
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func recordingRow<Actions: View>(_ title: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "record.circle").foregroundStyle(WbColor.negative).accessibilityHidden(true)
            Text(title).lineLimit(1)
            actions().fixedSize()
        }
        .font(.system(size: 11, weight: .medium))
        .buttonStyle(.bordered).controlSize(.mini)
        .padding(.horizontal, 7).padding(.vertical, 4)
        .modifier(PlayerCanvasGlassSurface(cornerRadius: 8))
    }
}

private struct AvoAppToolSidebar: View {
    let controls: AvoAppWindowControls
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var chrome: AvoAppChromeState
    let key: (Int) -> Void

    var body: some View {
        PlayerToolsSidebar(groups: sidebarTools, language: transport.language) {
            controls.moreMenuContent(compact: chrome.compactControls, includesSidebarTools: false)
        }
    }

    private var sidebarTools: [[PlayerSidebarTool]] {
        let language = transport.language
        return [
            [
                PlayerSidebarTool(symbol: WbIcon.back, label: t("返回", "Back", language), action: controls.back),
                PlayerSidebarTool(symbol: WbIcon.circle, label: t("主页", "Home", language), action: controls.home),
                PlayerSidebarTool(symbol: WbIcon.square, label: t("最近使用", "Recents", language)) { key(187) },
            ],
            [
                PlayerSidebarTool(symbol: WbIcon.power, label: t("电源", "Power", language)) { key(26) },
                PlayerSidebarTool(symbol: WbIcon.volumeUp, label: t("音量增大", "Volume Up", language)) { key(24) },
                PlayerSidebarTool(symbol: WbIcon.volumeDown, label: t("音量减小", "Volume Down", language)) { key(25) },
                PlayerSidebarTool(symbol: WbIcon.rotateRight, label: t("旋转窗口", "Rotate Window", language),
                                  enabled: !chrome.rotating, action: controls.rotate),
            ],
            [
                controls.videoRecording,
                PlayerSidebarTool(symbol: WbIcon.camera, label: t("截图", "Screenshot", language), action: controls.screenshot),
                PlayerSidebarTool(symbol: WbIcon.installAPK, label: t("安装 APK", "Install APK", language), action: controls.install),
                PlayerSidebarTool(symbol: WbIcon.folder, label: t("发送文件", "Send File", language), action: controls.send),
                PlayerSidebarTool(symbol: "gamecontroller", label: t("游戏手柄", "Game Controllers", language), action: controls.gamepad),
            ],
        ]
    }
}

final class AvoAppDockIcon {
    private let token: String
    private let focus: () -> Void
    private let closeWindow: () -> Void
    private var application: NSRunningApplication?
    private var observers: [NSObjectProtocol] = []
    private var closed = false
    private var badgeCount = 0

    init(token: String, focus: @escaping () -> Void, close: @escaping () -> Void) {
        self.token = token
        self.focus = focus
        self.closeWindow = close
    }

    func launch(app: AndroidApp) {
        let center = DistributedNotificationCenter.default()
        observers = [
            center.addObserver(forName: AvoDockShim.activate, object: token, queue: .main) { [weak self] _ in self?.focus() },
            center.addObserver(forName: AvoDockShim.quit, object: token, queue: .main) { [weak self] _ in self?.closeWindow() },
            center.addObserver(forName: AvoDockShim.ready, object: token, queue: .main) { [weak self] _ in self?.sendBadge() },
        ]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("miko-app-windows", isDirectory: true)
        guard let executable = Bundle.main.executableURL else { return }
        let token = token
        let icon = app.icon.flatMap { WbImageCache.image(atPath: $0)?.tiffRepresentation }
            ?? NSApp.applicationIconImage?.tiffRepresentation
        let pid = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let bundle = try AvoDockShim.build(root: root, app: app, token: token, pid: pid, executable: executable, icon: icon)
                DispatchQueue.main.async {
                    guard let self, !self.closed else {
                        try? FileManager.default.removeItem(at: bundle)
                        return
                    }
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { app, error in
                        DispatchQueue.main.async {
                            if self.closed { app?.terminate() }
                            else { self.application = app }
                            if let error {
                                try? FileManager.default.removeItem(at: bundle)
                                NSLog("miko Dock shim: %@", error.localizedDescription)
                            }
                        }
                    }
                }
            } catch { NSLog("miko Dock shim: %@", error.localizedDescription) }
        }
    }

    func setBadge(_ count: Int) {
        badgeCount = count
        sendBadge()
    }

    private func sendBadge() {
        DistributedNotificationCenter.default().postNotificationName(AvoDockShim.badge, object: token,
            userInfo: ["count": badgeCount], deliverImmediately: true)
    }

    func close() {
        guard !closed else { return }
        closed = true
        for observer in observers { DistributedNotificationCenter.default().removeObserver(observer) }
        application?.terminate()
    }
}

final class AvoDockShim: NSObject, NSApplicationDelegate {
    static let activate = Notification.Name("ly.miko.Miko.app-window.activate")
    static let quit = Notification.Name("ly.miko.Miko.app-window.quit")
    static let ready = Notification.Name("ly.miko.Miko.app-window.ready")
    static let badge = Notification.Name("ly.miko.Miko.app-window.badge")
    private let token: String
    private let parent: NSRunningApplication
    private var poll: Timer?
    private var badgeObserver: NSObjectProtocol?

    private init(token: String, parent: NSRunningApplication) {
        self.token = token
        self.parent = parent
    }

    static func runIfNeeded() {
        guard let token = Bundle.main.object(forInfoDictionaryKey: "MikoAppWindow") as? String,
              let pid = Bundle.main.object(forInfoDictionaryKey: "MikoAppParent") as? Int32 else { return }
        guard let parent = NSRunningApplication(processIdentifier: pid), MikoApplicationIdentity.isHost(parent.bundleIdentifier) else { exit(0) }
        let shim = AvoDockShim(token: token, parent: parent)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = shim
        if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "png").flatMap(NSImage.init(contentsOf:)) {
            app.applicationIconImage = icon
        }
        withExtendedLifetime(shim) { app.run() }
        exit(0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        badgeObserver = DistributedNotificationCenter.default().addObserver(forName: Self.badge, object: token, queue: .main) { note in
            let count = note.userInfo?["count"] as? Int ?? 0
            NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
        }
        DistributedNotificationCenter.default().postNotificationName(Self.ready, object: token, deliverImmediately: true)
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            if self?.parent.isTerminated == true { NSApp.terminate(nil) }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) { requestFocus() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        requestFocus()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        poll?.invalidate()
        if let badgeObserver { DistributedNotificationCenter.default().removeObserver(badgeObserver) }
        DistributedNotificationCenter.default().postNotificationName(Self.quit, object: token, deliverImmediately: true)
        try? FileManager.default.removeItem(at: Bundle.main.bundleURL)
    }

    private func requestFocus() {
        DistributedNotificationCenter.default().postNotificationName(Self.activate, object: token, deliverImmediately: true)
    }

    // Avo ShimBuilder's per-app bundle and ad-hoc signing, scoped to the window's lifetime.
    static func build(root: URL, app: AndroidApp, token: String, pid: Int32, executable: URL, icon: Data?) throws -> URL {
        guard let id = UUID(uuidString: token) else { throw CocoaError(.fileWriteInvalidFileName) }
        let bundleID = "ly.miko.Miko.app-window.\(id.uuidString.lowercased())"
        let bundle = root.appendingPathComponent("\(id.uuidString).app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: macOS, withIntermediateDirectories: true)
        do {
            try files.createDirectory(at: resources, withIntermediateDirectories: true)
            try files.copyItem(at: executable, to: macOS.appendingPathComponent("Miko"))
            let plist: [String: Any] = [
                "CFBundlePackageType": "APPL", "CFBundleIdentifier": bundleID, "CFBundleExecutable": "Miko",
                "CFBundleName": app.name, "CFBundleDisplayName": app.name, "CFBundleIconFile": "AppIcon.icns",
                "MikoAppWindow": token, "MikoAppParent": Int(pid),
            ]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            if let icon, let image = NSBitmapImageRep(data: icon)?.cgImage,
               let destination = CGImageDestinationCreateWithURL(resources.appendingPathComponent("AppIcon.icns") as CFURL,
                                                                 UTType.icns.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                CGImageDestinationFinalize(destination)
            }
            if let icon, let png = NSBitmapImageRep(data: icon)?.representation(using: .png, properties: [:]) {
                try png.write(to: resources.appendingPathComponent("AppIcon.png"))
            }
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", "--identifier", bundleID, bundle.path]
            try sign.run()
            sign.waitUntilExit()
            guard sign.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            return bundle
        } catch {
            try? files.removeItem(at: bundle)
            throw error
        }
    }
}
