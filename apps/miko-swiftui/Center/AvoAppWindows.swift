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

    static func cachedMetadata(device: String, package: String) -> (name: String, icon: String?)? {
        let files = FileManager.default
        let directory = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications/miko Apps/\(component(device))", isDirectory: true)
        guard let bundles = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return nil }
        for bundle in bundles where bundle.pathExtension == "app" {
            let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
            guard info?["MikoShortcutPackage"] as? String == package else { continue }
            let name = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String)
            guard let name, !name.isEmpty else { continue }
            let icon = bundle.appendingPathComponent("Contents/Resources/AppIcon.icns")
            return (name, files.fileExists(atPath: icon.path) ? icon.path : nil)
        }
        return nil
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

private final class AvoAppContentView: NSView {
    weak var inputView: NSView?
    weak var sidebarView: NSView?
    var showsSidebar = false { didSet { needsLayout = true } }

    override func layout() {
        super.layout()
        let side = showsSidebar ? WbLayout.windowDeviceToolbarWidth : 0
        inputView?.frame = NSRect(x: 0, y: 0, width: max(0, bounds.width - side), height: bounds.height)
        sidebarView?.frame = NSRect(x: max(0, bounds.width - side), y: 0, width: side, height: bounds.height)
    }
}

private final class AvoAppInputView: NSView, NSTextInputClient {
    weak var videoView: NSView?
    weak var controlsView: NSView?
    var onText: ((String) -> Void)?
    var onASCIIKey: ((UInt16, String, NSEvent.ModifierFlags) -> Void)?
    var onDrop: ((URL) -> Void)?
    var pointerMoved: ((CGFloat) -> Void)?
    var pendingKey: (keyCode: UInt16, key: String, modifiers: NSEvent.ModifierFlags)?
    private var marked = NSAttributedString(string: "")
    private var markedSelection = NSRange(location: 0, length: 0)
    private let composition = NSTextField(labelWithString: "")
    override var acceptsFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool {
        clearComposition()
        return super.resignFirstResponder()
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        videoView?.frame = bounds
        if let controlsView {
            let maxW = max(0, bounds.width - 4)
            let size = controlsView.fittingSize
            let width = min(size.width, maxW)
            let height = size.height
            controlsView.frame = NSRect(x: round((bounds.width - width) / 2),
                                        y: max(0, bounds.height - 7 - height),
                                        width: width, height: height)
        }
    }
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
        let pending = pendingKey
        pendingKey = nil
        let wasMarked = marked.length > 0
        clearComposition()
        if !wasMarked, let pending, value.unicodeScalars.count == 1, let scalar = value.unicodeScalars.first, scalar.isASCII, let onASCIIKey {
            onASCIIKey(pending.keyCode, pending.key, pending.modifiers)
        } else if !value.isEmpty {
            onText?(value)
        }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        pendingKey = nil
        marked = (string as? NSAttributedString) ?? NSAttributedString(string: string as? String ?? "")
        markedSelection = selectedRange
        guard marked.length > 0 else {
            composition.removeFromSuperview()
            return
        }
        composition.stringValue = marked.string
        composition.font = .systemFont(ofSize: 16)
        composition.textColor = .labelColor
        composition.drawsBackground = true
        composition.backgroundColor = NSColor(WbColor.surface)
        composition.sizeToFit()
        composition.frame.origin = NSPoint(x: 12, y: 12)
        if composition.superview == nil { addSubview(composition, positioned: .above, relativeTo: nil) }
    }
    func unmarkText() {
        pendingKey = nil
        clearComposition()
    }
    func clearComposition() {
        marked = NSAttributedString(string: "")
        markedSelection = NSRange(location: 0, length: 0)
        composition.removeFromSuperview()
    }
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

struct AvoAppDisplay: Decodable {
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

struct AvoAppLaunchNotice: Equatable {
    let key: AvoAppWindowKey
    var name: String
    var icon: String?
}

private final class AvoRemoteAppHost {
    let key: AvoAppWindowKey
    let digest: String
    var app: AndroidApp
    var runningApplication: NSRunningApplication?
    var scriptBusy = false
    var ready = false
    var recording = false
    var layout: (NSRect, DeviceWindowLayoutSpec)?

    init(key: AvoAppWindowKey, digest: String, app: AndroidApp, runningApplication: NSRunningApplication?) {
        self.key = key
        self.digest = digest
        self.app = app
        self.runningApplication = runningApplication
    }
}

final class AvoAppWindows: ObservableObject {
    weak var hostedWindow: AvoAppWindow?
    private weak var model: CenterModel?
    @Published private var windows: [AvoAppWindowKey: AvoAppWindow] = [:]
    @Published private var remoteHosts: [AvoAppWindowKey: AvoRemoteAppHost] = [:]
    @Published private(set) var opening = Set<AvoAppWindowKey>()
    @Published private(set) var launchHUDNotice: AvoAppLaunchNotice?
    private var requestedForeground: AvoAppWindowKey?
    private var mappingOnOpen = Set<AvoAppWindowKey>()
    @Published private(set) var followerStates: [AvoAppWindowKey: AppFollowerState] = [:]
    private var waitingForBoot: [String: [(AndroidApp, AvoAppWindowKey, Bool)]] = [:]
    private var pendingLaunchOrder: [AvoAppLaunchNotice] = []
    private var dismissedHUDKeys = Set<AvoAppWindowKey>()
    private var hudRevealWork: DispatchWorkItem?
    private var launchHUD: AvoLaunchHUDController?
    private var syncUpdates: AnyCancellable?
    private var catalogUpdates: AnyCancellable?
    private var hostObservers: [NSObjectProtocol] = []
    private var hostPollTimer: Timer?
    private var pendingClose: (keys: Set<AvoAppWindowKey>, resume: () -> Void)?
    private var closeTimeout: Timer?

    private var usesIndependentHosts: Bool {
        Bundle.main.bundleIdentifier != nil && model?.usesCenterFixture != true
    }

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
        guard !model.isAppHost else { return }
        let home = AvoAppHostNotification.resolveHomeKey()
        let distributed = DistributedNotificationCenter.default()
        hostObservers = [
            distributed.addObserver(forName: AvoAppHostNotification.state, object: home, queue: .main) { [weak self] note in
                guard let self, let info = note.userInfo, let device = info["device"] as? String,
                      let package = info["package"] as? String, let pid = info["pid"] as? Int,
                      let process = pid_t(exactly: pid), let running = NSRunningApplication(processIdentifier: process) else { return }
                let key = AvoAppWindowKey(device: device, package: package)
                let digest = AvoAppHostNotification.digest(home: home, device: device, package: package)
                guard running.bundleIdentifier == "ly.miko.Miko.app." + digest else { return }
                let app = AndroidApp(package: package, name: info["name"] as? String ?? package, icon: nil)
                let host = self.remoteHosts[key] ?? AvoRemoteAppHost(key: key, digest: digest, app: app, runningApplication: running)
                host.scriptBusy = info["scriptBusy"] as? Bool == true
                host.recording = info["recording"] as? Bool == true
                host.layout = nil
                if let values = info["layout"] as? [Double], values.count == 4,
                   values.allSatisfy({ $0.isFinite && $0 >= 0 }), values[0] > 0, let screen = info["screen"] as? String {
                    host.layout = (NSRectFromString(screen), DeviceWindowLayoutSpec(aspect: values[0], side: values[1],
                        decorations: values[2], minimumHeight: values[3]))
                }
                self.remoteHosts[key] = host
            },
            distributed.addObserver(forName: AvoAppHostNotification.closeBlocked, object: home, queue: .main) { [weak self] note in
                guard let self, let device = note.userInfo?["device"] as? String, let package = note.userInfo?["package"] as? String,
                      self.pendingClose?.keys.contains(.init(device: device, package: package)) == true else { return }
                self.cancelRemoteClose()
            },
            distributed.addObserver(forName: AvoAppHostNotification.ready, object: home, queue: .main) { [weak self] note in
                guard let self,
                      let device = note.userInfo?["device"] as? String,
                      let package = note.userInfo?["package"] as? String else { return }
                let key = AvoAppWindowKey(device: device, package: package)
                self.opening.remove(key)
                self.finishLaunchHUD(key: key)
                if let host = self.remoteHosts[key] {
                    host.ready = true
                    if let pid = note.userInfo?["pid"] as? Int {
                        host.runningApplication = NSRunningApplication(processIdentifier: pid_t(pid))
                    }
                    self.objectWillChange.send()
                }
            },
            distributed.addObserver(forName: AvoAppHostNotification.closed, object: home, queue: .main) { [weak self] note in
                guard let self,
                      let device = note.userInfo?["device"] as? String,
                      let package = note.userInfo?["package"] as? String else { return }
                let key = AvoAppWindowKey(device: device, package: package)
                self.opening.remove(key)
                self.finishLaunchHUD(key: key)
                if self.remoteHosts.removeValue(forKey: key) != nil {
                    self.pendingClose?.keys.remove(key)
                    if let pending = self.pendingClose, pending.keys.isEmpty {
                        self.pendingClose = nil
                        self.closeTimeout?.invalidate()
                        DispatchQueue.main.async(execute: pending.resume)
                    }
                    if let session = self.model?.syncHub.session,
                       session.leader == device || session.followers.contains(where: { $0.device == device }) {
                        self.followerStates[key] = .closed
                    }
                }
            },
        ]
        distributed.postNotificationName(AvoAppHostNotification.report, object: home, userInfo: nil, deliverImmediately: true)
        hostPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, !self.remoteHosts.isEmpty else { return }
            let stale = self.remoteHosts.filter { $0.value.runningApplication?.isTerminated == true }.map(\.key)
            for key in stale {
                self.remoteHosts.removeValue(forKey: key)
                self.opening.remove(key)
                self.finishLaunchHUD(key: key)
            }
        }
        syncUpdates = model.syncHub.$session.sink { [weak self] session in
            guard let self else { return }
            guard let session else { self.followerStates.removeAll(); return }
            let leaderKeys = Set(self.windows.keys.filter { $0.device == session.leader })
                .union(self.remoteHosts.keys.filter { $0.device == session.leader })
            for key in leaderKeys {
                guard let app = self.windows[key]?.app ?? self.remoteHosts[key]?.app else { continue }
                for follower in session.followers where follower.paused != true {
                    let followerKey = AvoAppWindowKey(device: follower.device, package: key.package)
                    if !self.hasWindow(device: follower.device, package: key.package),
                       self.followerStates[followerKey] == nil {
                        self.open(app, device: follower.device, activate: false)
                    }
                }
            }
        }
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            self?.syncLaunchHUD(immediate: true)
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            self?.model?.reloadAppTitlebarStyles()
            self?.syncLaunchHUD(immediate: false)
        }
        catalogUpdates = model.$lastInstalledApps
            .receive(on: RunLoop.main)
            .sink { [weak self] catalog in
                guard let self, !self.pendingLaunchOrder.isEmpty else { return }
                var changed = false
                for index in self.pendingLaunchOrder.indices {
                    let key = self.pendingLaunchOrder[index].key
                    if let app = catalog[key.device]?.first(where: { $0.package == key.package }) {
                        if self.pendingLaunchOrder[index].name != app.name || self.pendingLaunchOrder[index].icon != app.icon {
                            self.pendingLaunchOrder[index].name = app.name
                            self.pendingLaunchOrder[index].icon = app.icon
                            changed = true
                        }
                    }
                }
                if changed { self.syncLaunchHUD(immediate: false) }
            }
    }

    func hasActiveScript(device: String) -> Bool {
        remoteHosts.values.contains { $0.key.device == device && $0.scriptBusy }
            || windows.contains { $0.key.device == device && $0.value.scriptBusy }
    }

    func recordingApps(device: String) -> [String] {
        let remote = remoteHosts.values.filter { $0.key.device == device && $0.recording }.map { $0.app.name }
        return remote + windows.filter { $0.key.device == device && $0.value.recordingVideo }.map { $0.value.app.name }
    }

    func visitRemoteLayouts(_ visit: (NSScreen?, DeviceWindowLayoutSpec?, @escaping (CGRect) -> Void) -> Void) {
        for host in remoteHosts.values.sorted(by: { $0.digest < $1.digest }) {
            let screen = NSScreen.screens.first { $0.frame == host.layout?.0 }
            visit(screen, host.layout?.1) { frame in
                DistributedNotificationCenter.default().postNotificationName(AvoAppHostNotification.arrange,
                    object: host.digest, userInfo: ["frame": NSStringFromRect(frame)], deliverImmediately: true)
            }
        }
    }

    func openAppNames(device: String, excluding package: String?) -> [String] {
        let local = windows.filter { $0.key.device == device && $0.key.package != package }.map { $0.value.app.name }
        let remote = remoteHosts.filter { $0.key.device == device && $0.key.package != package }.map { $0.value.app.name }
        return (local + remote).sorted()
    }

    func hasWindow(device: String) -> Bool {
        windows.keys.contains { $0.device == device } || remoteHosts.keys.contains { $0.device == device }
    }

    func hasWindow(device: String, package: String) -> Bool {
        let key = AvoAppWindowKey(device: device, package: package)
        return windows[key] != nil || remoteHosts[key] != nil
    }

    func isOpening(device: String, package: String) -> Bool { opening.contains(AvoAppWindowKey(device: device, package: package)) }
    var layoutWindows: [(NSWindow, DeviceWindowLayoutSpec?)] {
        windows.values.sorted { $0.window.windowNumber < $1.window.windowNumber }.map { ($0.window, $0.gridLayoutSpec) }
    }
    var hasWindows: Bool { !windows.isEmpty || !remoteHosts.isEmpty }
    var hasBlockingWindows: Bool { hasWindows || !opening.isEmpty }

    func setBadge(device: String, package: String, count: Int) {
        let key = AvoAppWindowKey(device: device, package: package)
        windows[key]?.setBadge(count)
        if let remote = remoteHosts[key] {
            DistributedNotificationCenter.default().postNotificationName(
                AvoAppHostNotification.badge, object: remote.digest,
                userInfo: ["count": count], deliverImmediately: true)
        }
    }

    func receivePlayback(_ data: [String: Any]) {
        hostedWindow?.receivePlayback(data)
        for window in windows.values { window.receivePlayback(data) }
    }

    func receiveGamepadFeedback(device: String, boot: String, vibrating: Bool) {
        hostedWindow?.receiveGamepadFeedback(device: device, boot: boot, vibrating: vibrating)
        for window in windows.values { window.receiveGamepadFeedback(device: device, boot: boot, vibrating: vibrating) }
    }

    func followersReady(device: String, package: String) -> Bool {
        guard let session = model?.syncHub.session, session.leader == device else { return true }
        return session.followers.allSatisfy { follower in
            if follower.paused == true { return true }
            if let apps = model?.lastInstalledApps[follower.device],
               !apps.contains(where: { $0.package == package }) {
                return false
            }
            return true
        }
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
        let key = AvoAppWindowKey(device: device, package: package)
        if let window = windows[key] {
            window.focus()
            return true
        }
        if let remote = remoteHosts[key], remote.runningApplication?.isTerminated != true {
            DistributedNotificationCenter.default().postNotificationName(
                AvoAppHostNotification.activate, object: remote.digest,
                userInfo: ["openMapping": false], deliverImmediately: true)
            remote.runningApplication?.activate(options: [])
            return true
        }
        return false
    }

    func openMapping(_ app: AndroidApp, device: String) {
        let key = AvoAppWindowKey(device: device, package: app.package)
        if let window = windows[key] { window.focus(); window.openMapping(); return }
        if let remote = remoteHosts[key], remote.runningApplication?.isTerminated != true {
            DistributedNotificationCenter.default().postNotificationName(
                AvoAppHostNotification.activate, object: remote.digest,
                userInfo: ["openMapping": true], deliverImmediately: true)
            remote.runningApplication?.activate(options: [])
            return
        }
        guard model?.devices.contains(where: { $0.id == device }) == true else { return }
        mappingOnOpen.insert(key)
        open(app, device: device)
    }

    func beginShortcutLaunch(device: String, package: String) {
        let key = AvoAppWindowKey(device: device, package: package)
        guard !hasWindow(device: device, package: package) else { return }
        let app = model?.lastInstalledApps[device]?.first(where: { $0.package == package })
        let fallback = app == nil ? AvoAppShortcuts.cachedMetadata(device: device, package: package) : nil
        let running = model?.devices.first(where: { $0.id == device })?.running == true
        scheduleLaunchHUD(key: key, name: app?.name ?? fallback?.name ?? package, icon: app?.icon ?? fallback?.icon, immediate: !running)
    }

    func endShortcutLaunch(device: String, package: String) {
        finishLaunchHUD(key: AvoAppWindowKey(device: device, package: package))
    }

    func refreshLaunchHUDVisibility() {
        syncLaunchHUD(immediate: true)
    }

    private var shouldSuppressHUD: Bool {
        guard let center = model?.centerWindow else { return false }
        return NSApp.isActive && center.isVisible && !center.isMiniaturized && center.isOnActiveSpace
    }

    private func scheduleLaunchHUD(key: AvoAppWindowKey, name: String, icon: String?, immediate: Bool) {
        dismissedHUDKeys.remove(key)
        let notice = AvoAppLaunchNotice(key: key, name: name, icon: icon)
        pendingLaunchOrder.removeAll { $0.key == key }
        pendingLaunchOrder.append(notice)
        if immediate || launchHUDNotice != nil {
            syncLaunchHUD(immediate: true)
        } else if hudRevealWork == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.hudRevealWork = nil
                self?.syncLaunchHUD(immediate: true)
            }
            hudRevealWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    private func finishLaunchHUD(key: AvoAppWindowKey) {
        pendingLaunchOrder.removeAll { $0.key == key }
        dismissedHUDKeys.remove(key)
        syncLaunchHUD(immediate: false)
    }

    fileprivate func dismissLaunchHUD(for key: AvoAppWindowKey) {
        dismissedHUDKeys.insert(key)
        syncLaunchHUD(immediate: false)
    }

    private func syncLaunchHUD(immediate: Bool) {
        guard let target = pendingLaunchOrder.last(where: { !dismissedHUDKeys.contains($0.key) }) else {
            hudRevealWork?.cancel()
            hudRevealWork = nil
            launchHUDNotice = nil
            launchHUD?.hide()
            return
        }
        if shouldSuppressHUD {
            launchHUDNotice = nil
            launchHUD?.hide()
            return
        }
        guard immediate || launchHUDNotice != nil else { return }
        hudRevealWork?.cancel()
        hudRevealWork = nil
        launchHUDNotice = target
        if launchHUD == nil, let model {
            launchHUD = AvoLaunchHUDController(model: model, appWindows: self)
        }
        launchHUD?.show()
    }

    func open(_ app: AndroidApp, device: String, activate: Bool = true) {
        guard let model, let entry = model.devices.first(where: { $0.id == device }) else { return }
        let key = AvoAppWindowKey(device: device, package: app.package)
        if activate {
            requestedForeground = windows[key] == nil ? key : nil
        }
        if let existing = windows[key] {
            finishLaunchHUD(key: key)
            if activate { model.rememberOpenedApp(app, device: device); existing.focus() }
            return
        }
        if let remote = remoteHosts[key], remote.runningApplication?.isTerminated != true {
            finishLaunchHUD(key: key)
            if activate {
                model.rememberOpenedApp(app, device: device)
                DistributedNotificationCenter.default().postNotificationName(
                    AvoAppHostNotification.activate, object: remote.digest,
                    userInfo: ["openMapping": false], deliverImmediately: true)
                remote.runningApplication?.activate(options: [])
            }
            return
        }
        remoteHosts.removeValue(forKey: key)
        if activate {
            scheduleLaunchHUD(key: key, name: app.name, icon: app.icon, immediate: !entry.running)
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
                    if activate { self?.finishLaunchHUD(key: key) }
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
                    for (_, key, activate) in requests {
                        self.opening.remove(key)
                        self.mappingOnOpen.remove(key)
                        if activate { self.finishLaunchHUD(key: key) }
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
        // Sync followers without an explicit window use headless offscreen VirtualDisplays
        // inside the daemon so follower Dock apps are never popped up uninvited.
        if !activate {
            model?.call("avo.app_window_open", ["device": key.device, "package": key.package]) { [weak self] result in
                guard let self, let model = self.model else { return }
                self.opening.remove(key)
                switch result {
                case .success:
                    self.followerStates[key] = .ready
                case .failure(let error):
                    self.followerStates[key] = .failed(model.readable(error))
                }
            }
            return
        }
        if usesIndependentHosts,
           let executable = Bundle.main.executableURL {
            launchStandaloneProcess(app, key: key, executable: executable)
            return
        }
        model?.call("avo.app_window_open", ["device": key.device, "package": key.package]) { [weak self] result in
            guard let self, let model = self.model else { return }
            self.opening.remove(key)
            if activate { self.finishLaunchHUD(key: key) }
            do {
                let display = try model.decode(result.get(), as: AvoAppDisplay.self)
                do {
                    let window = try AvoAppWindow(app: app, display: display, device: key.device, model: model)
                    self.windows[key] = window
                    self.followerStates.removeValue(forKey: key)
                    window.onClose = { [weak self] in
                        guard let self else { return }
                        self.windows.removeValue(forKey: key)
                        if let session = self.model?.syncHub.session,
                           session.leader == key.device || session.followers.contains(where: { $0.device == key.device }) {
                            self.followerStates[key] = .closed
                        }
                    }
                    let shouldFocus = self.requestedForeground == key
                    let openMapping = self.mappingOnOpen.remove(key) != nil
                    if shouldFocus { self.requestedForeground = nil }
                    if activate || shouldFocus { model.rememberOpenedApp(app, device: key.device) }
                    if shouldFocus {
                        window.focus()
                        if openMapping { window.openMapping() }
                    } else {
                        window.mappingWhenFocused = openMapping
                        window.window.orderBack(nil)
                    }
                    window.setBadge(model.avoMacBridge.count(device: key.device, package: key.package))
                    if let session = model.syncHub.session, session.leader == key.device {
                        for follower in session.followers where follower.paused != true {
                            let followerKey = AvoAppWindowKey(device: follower.device, package: app.package)
                            if !self.hasWindow(device: follower.device, package: app.package),
                               self.followerStates[followerKey] == nil {
                                self.open(app, device: follower.device, activate: false)
                            }
                        }
                    }
                } catch {
                    model.call("avo.app_window_close", display.target) { _ in }
                    throw error
                }
            } catch {
                self.mappingOnOpen.remove(key)
                if self.requestedForeground == key { self.requestedForeground = nil }
                model.showError(error)
            }
        }
    }

    private func launchStandaloneProcess(_ app: AndroidApp, key: AvoAppWindowKey, executable: URL) {
        guard let model else { return }
        let home = AvoAppHostNotification.resolveHomeKey()
        let envHome = ProcessInfo.processInfo.environment["MIKO_HOME"] ?? ""
        let root = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("app-windows", isDirectory: true)
        let hostBundle = Bundle.main.bundleURL
        let deviceName = model.devices.first(where: { $0.id == key.device })?.name ?? key.device
        let multipleDevices = model.lastInstalledApps.values.filter { $0.contains(where: { $0.package == app.package }) }.count > 1
        let title = multipleDevices ? "\(app.name) — \(deviceName)" : app.name
        let labeledApp = AndroidApp(package: app.package, name: title, icon: app.icon)
        let icon = app.icon.flatMap { WbImageCache.image(atPath: $0)?.tiffRepresentation }
            ?? NSApp.applicationIconImage?.tiffRepresentation
        let openMapping = mappingOnOpen.remove(key) != nil
        if requestedForeground == key { requestedForeground = nil }
        let digest = AvoAppHostNotification.digest(home: home, device: key.device, package: key.package)

        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak model] in
            do {
                let bundle = try AvoAppHostBundle.build(root: root, home: home, envHome: envHome, device: key.device, app: labeledApp,
                                                        hostBundle: hostBundle, executable: executable, icon: icon)
                DispatchQueue.main.async {
                    guard let self, let model else { return }
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = true
                    if openMapping { configuration.arguments = [AvoAppHostNotification.openMappingArgument] }
                    NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { [weak self, weak model] runningApp, error in
                        DispatchQueue.main.async {
                            guard let self, let model else { return }
                            if let error {
                                self.opening.remove(key)
                                self.finishLaunchHUD(key: key)
                                model.showError(error)
                                return
                            }
                            let host = self.remoteHosts[key] ?? AvoRemoteAppHost(key: key, digest: digest, app: app, runningApplication: runningApp)
                            self.remoteHosts[key] = host
                            self.followerStates.removeValue(forKey: key)
                            model.rememberOpenedApp(app, device: key.device)
                            if let session = model.syncHub.session, session.leader == key.device {
                                for follower in session.followers where follower.paused != true {
                                    let followerKey = AvoAppWindowKey(device: follower.device, package: app.package)
                                    if !self.hasWindow(device: follower.device, package: app.package),
                                       self.followerStates[followerKey] == nil {
                                        self.open(app, device: follower.device, activate: false)
                                    }
                                }
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                                guard let self, self.opening.contains(key) else { return }
                                self.opening.remove(key)
                                self.finishLaunchHUD(key: key)
                            }
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.opening.remove(key)
                    self?.finishLaunchHUD(key: key)
                    model?.showError(error)
                }
            }
        }
    }

    func closeAll() {
        let home = AvoAppHostNotification.resolveHomeKey()
        if !remoteHosts.isEmpty {
            DistributedNotificationCenter.default().postNotificationName(AvoAppHostNotification.close, object: home, userInfo: nil, deliverImmediately: true)
            remoteHosts.removeAll()
        }
        for window in Array(windows.values) { window.window.close() }
    }

    func needsAttentionBeforeStop(device: String) -> Bool {
        windows.contains { $0.key.device == device && $0.value.needsAttentionBeforeStop }
    }

    // Leave hosts registered until their windows actually close. A refusal or timeout cancels the operation.
    func waitForAppWindows(devices: Set<String>? = nil, resume: @escaping () -> Void) -> Bool {
        let matches: (AvoAppWindowKey) -> Bool = { devices?.contains($0.device) ?? true }
        if opening.contains(where: matches) {
            model?.showError(model?.text("请等待应用窗口启动完成。", "Wait for app windows to finish opening.") ?? "")
            return true
        }
        let keys = Set(remoteHosts.keys.filter(matches))
        guard !keys.isEmpty else { return false }
        guard pendingClose == nil else { return true }
        pendingClose = (keys, resume)
        closeTimeout = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in self?.cancelRemoteClose() }
        DistributedNotificationCenter.default().postNotificationName(AvoAppHostNotification.close,
            object: AvoAppHostNotification.resolveHomeKey(), userInfo: ["devices": Array(Set(keys.map(\.device)))],
            deliverImmediately: true)
        return true
    }

    private func cancelRemoteClose() {
        closeTimeout?.invalidate()
        pendingClose = nil
        guard let model else { return }
        model.showError(model.text("操作已取消。请先处理独立窗口中的录制、编辑或对话框。", "Operation cancelled. Resolve recordings, edits or dialogs in app windows first."))
    }

    func close(device: String) -> Bool {
        guard !remoteHosts.keys.contains(where: { $0.device == device }) else { return false }
        for (key, window) in Array(windows) where key.device == device { window.window.performClose(nil) }
        return !windows.keys.contains { $0.device == device }
    }

    func closeForQuit() -> Bool {
        for window in Array(windows.values) { window.window.performClose(nil) }
        return windows.isEmpty
    }
}

private final class AvoLaunchHUDController {
    private weak var model: CenterModel?
    private let panel: NSPanel
    private let hosting: NSHostingView<AvoLaunchHUDView>

    init(model: CenterModel, appWindows: AvoAppWindows) {
        self.model = model
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 336, height: 74),
                        styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hosting = NSHostingView(rootView: AvoLaunchHUDView(model: model, appWindows: appWindows) { [weak appWindows] key in
            appWindows?.dismissLaunchHUD(for: key)
        })
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = MikoGlassPanelSurface.makeBackdrop(content: hosting, cornerRadius: 18)
    }

    func show() {
        panel.appearance = model?.windowAppearance
        hosting.layoutSubtreeIfNeeded()
        let size = NSSize(width: max(320, hosting.fittingSize.width), height: max(68, hosting.fittingSize.height))
        let screen = model?.centerWindow?.screen
            ?? NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let origin = NSPoint(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 14)
            panel.setFrame(NSRect(origin: origin, size: size), display: true)
        } else {
            panel.setContentSize(size)
        }
        panel.orderFrontRegardless()
        panel.invalidateShadow()
    }

    func hide() {
        panel.orderOut(nil)
    }
}

private struct AvoLaunchHUDView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject var appWindows: AvoAppWindows
    let dismiss: (AvoAppWindowKey) -> Void

    var body: some View {
        if let notice = appWindows.launchHUDNotice {
            let resolvedApp = model.lastInstalledApps[notice.key.device]?.first { $0.package == notice.key.package }
            let displayName = resolvedApp?.name ?? notice.name
            let iconPath = resolvedApp?.icon ?? notice.icon
            let device = model.devices.first { $0.id == notice.key.device }
            let engineName = device.map { model.engineDisplayName($0) }
            let status = model.progress(for: notice.key.device)
                ?? (device?.running == true
                    ? model.text("正在打开应用窗口…", "Opening app window…")
                    : model.text("正在启动引擎…", "Starting the engine…"))
            let fraction = model.bootProgressFraction(for: notice.key.device)
            HStack(spacing: 12) {
                WbAppIcon(symbol: WbIcon.appEmpty, imagePath: iconPath, size: 38)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Text(displayName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WbColor.textPrimary)
                            .lineLimit(1)
                        if let engineName {
                            Text("· \(engineName)")
                                .font(.system(size: 11))
                                .foregroundStyle(WbColor.textPrimary.opacity(0.72))
                                .lineLimit(1)
                        }
                    }
                    Text(status)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(WbColor.textPrimary.opacity(0.76))
                        .lineLimit(1)
                    AvoSlimProgressBar(value: fraction,
                                       trackColor: WbColor.textPrimary.opacity(0.14),
                                       fillColor: WbColor.accent)
                        .padding(.top, 1)
                }
                Spacer(minLength: 4)
                Button { dismiss(notice.key) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WbColor.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(WbColor.textPrimary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help(model.text("隐藏启动提示", "Hide launch indicator"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(width: 336)
            .modifier(AvoHUDRimFallback(cornerRadius: 18))
        }
    }
}

private struct AvoHUDRimFallback: ViewModifier {
    let cornerRadius: CGFloat
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(WbColor.textPrimary.opacity(0.12), lineWidth: 1))
        }
    }
}

private final class AvoDebugHostingView: NSHostingView<PlayerDebugOverlay> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class AvoAppWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let app: AndroidApp
    private let video: AvoPlayerView
    private let translation = ScreenTranslation()
    private weak var model: CenterModel?
    private let standaloneHost: Bool
    private let onConsoleAction: ((String) -> Void)?
    private var display: AvoAppDisplay
    private let device: String
    private let input = AvoAppInputView(frame: .zero)
    private let content = AvoAppContentView()
    private var sidebarView: NSView?
    private var sidebarShown = false
    private var recordingStatusView: NSView?
    private var closeRecordingProgress: NSAlert?
    private var closingWithRecording = false

    private var liveResizing = false
    private var resizeStartSize: NSSize?
    private var nativeControlsWidth: CGFloat {
        if chrome.pictureInPicture { return ceil(PlayerChromeMetrics.toolButton) }
        let buttons: CGFloat = chrome.sidebarVisible ? 4 : 5
        return ceil(buttons * PlayerChromeMetrics.toolButton + WbLayout.windowDeviceToolbarWidth)
    }

    var menuSidebarVisible: Bool? {
        guard !chrome.pictureInPicture, !window.styleMask.contains(.fullScreen) else { return nil }
        return chrome.sidebarVisible
    }

    func toggleSidebarFromMenu() {
        guard menuSidebarVisible != nil else { return }
        chrome.sidebarVisible.toggle()
        updateSidebar(controls: nil)
    }
    var menuControlsVisible: Bool? { chrome.pictureInPicture ? nil : !chrome.controlsHidden }

    func toggleControlsFromMenu() {
        guard menuControlsVisible != nil else { return }
        chrome.controlsHidden.toggle()
        floatingControls?.isHidden = chrome.controlsHidden
        titlebarControls?.view.isHidden = chrome.controlsHidden
    }

    private var videoAspect: CGFloat = 1
    private let mappingTransport = PlayerTransport()
    private let mappingChrome = PlayerChromeState()
    private let mappingScreen = ScreenView(frame: .zero)
    private var gamepadSession: AvoPlayerSession?
    private var audioTap: AvoAudioTap?
    private var mappingPanel: NSWindow?
    private var screenChanges: AnyCancellable?
    private var layouts: DisplayLayoutMemory?

    func windowDidMove(_ notification: Notification) {
        guard !chrome.pictureInPicture, !chrome.fullScreen else { return }
        layouts?.remember(window)
    }
    private let scripts = PlayerScriptsCoordinator()
    private var languageUpdates: AnyCancellable?
    private var mappingUpdates: AnyCancellable?
    private var scriptActivity: AnyCancellable?
    private var playbackUpdates: AnyCancellable?
    private var syncUpdates: AnyCancellable?
    private var catalogUpdates: AnyCancellable?
    private var mappedPoints: [Int: (Int, Int)] = [:]
    private var pressedKeys: [UInt16: String] = [:]
    private var keyMeta = 0
    private var waitingSyncNotice = false
    private let chrome = AvoAppChromeState()
    private var titlebarControls: NSTitlebarAccessoryViewController?
    private var floatingControls: NSView?
    private var debugOverlay: NSView?
    private var nativeTitlebar = false
    private var frameName: String { "miko.app.\(device).\(app.package)" }
    private var pictureRestore: (frame: NSRect, level: NSWindow.Level, behavior: NSWindow.CollectionBehavior)?
    private var poll: Timer?
    private var displayRefreshPending = false
    private var nextProcessCheck: TimeInterval = 0
    private var processCheckPending = false
    private enum ProcessState { case unknown, running, missing }
    private var processState: ProcessState = .unknown
    private var checkAfterBackUntil: TimeInterval = 0
    private var nextHiddenRefresh: TimeInterval = 0
    private var audioRefreshPending = false
    private var eventMonitor: Any?
    private var touching = false
    private var pinchState: (centerX: Double, centerY: Double, separation: Double)?
    private var sending = false
    private var queuedInputs: [(params: [String: Any], drag: Bool)] = []
    var onClose: (() -> Void)?
    var onDisplayClosed: (() -> Void)?
    var onStateChange: (() -> Void)?
    var scriptBusy: Bool { mappingTransport.scriptRecording != .idle || mappingTransport.scriptPlaybackActive }
    var recordingVideo: Bool { chrome.recording }
    func windowDidChangeScreen(_ notification: Notification) { onStateChange?() }
    var mappingWhenFocused = false

    init(app: AndroidApp, display: AvoAppDisplay, device: String, model: CenterModel,
         standaloneHost: Bool = false, onConsoleAction: ((String) -> Void)? = nil) throws {
        guard let metal = MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
        video = try AvoPlayerView(renderingWith: metal)
        self.app = app
        self.display = display
        self.device = device
        self.model = model
        self.standaloneHost = standaloneHost
        self.onConsoleAction = onConsoleAction
        let initialNative: Bool
        switch model.appTitlebarStyles[app.package] {
        case "system": initialNative = true
        case "floating": initialNative = false
        default: initialNative = model.titlebarDefaults.bool(forKey: "playerNativeTitlebar")
        }
        let initialSide = initialNative ? WbLayout.windowDeviceToolbarWidth : 0
        let initialDecorations = initialNative ? WbLayout.windowDeviceToolbarWidth : 0
        let aspect = CGFloat(display.width) / CGFloat(display.height)
        videoAspect = aspect
        let contentSize = GameWindowDefaultSize.content(visible: NSScreen.main?.visibleFrame, aspect: aspect, side: initialSide, decorations: initialDecorations)
        let windowSize = NSSize(width: contentSize.width, height: contentSize.height + initialDecorations)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: windowSize),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.hidesOnDeactivate = false
        let deviceName = model.devices.first(where: { $0.id == device })?.name ?? device
        let multipleDevices = model.lastInstalledApps.values.filter { $0.contains(where: { $0.package == app.package }) }.count > 1
        let title = multipleDevices ? "\(app.name) — \(deviceName)" : app.name
        window.title = title
        window.isReleasedWhenClosed = false
        content.frame = NSRect(x: 0, y: 0, width: windowSize.width, height: max(0, windowSize.height - initialDecorations))
        content.wantsLayer = true
        content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true
        let background = PlayerWindowBackgroundView()
        background.install(content: content, title: title)
        window.contentView = background
        input.frame = content.bounds
        content.inputView = input
        content.addSubview(input)
        video.frame = input.bounds
        video.autoresizingMask = [.width, .height]
        input.videoView = video
        input.addSubview(video)
        languageUpdates = model.$language.sink { [weak self] language in
            self?.mappingTransport.language = language
            self?.translation.language = language
            self?.mappingPanel?.title = t("键位映射", "Key Mapping", language)
        }
        mappingTransport.prepareStreaming(device: device, width: display.width, height: display.height, executable: "")
        mappingTransport.avoFrameSize(NSSize(width: display.width, height: display.height))
        mappingTransport.avoPresentedFrame()
        if let directory = model.dataDirectory {
            mappingTransport.mapping.load(path: URL(fileURLWithPath: directory).appendingPathComponent("avo-keymaps/\(device).json").path)
            mappingTransport.mapping.updateForeground(app.package) { }
        }
        mappingTransport.inputObserver = { [weak self] message in self?.sendMappingInput(message) }
        mappingTransport.onReleasePlayerInput = { [weak self] in self?.releaseWindowInput() }
        mappingTransport.onGamepadEvent = { [weak self] event in self?.mappingScreen.receiveGamepadEvent(event) }
        mappingTransport.onGamepadReset = { [weak self] in self?.mappingScreen.resetGamepadPhysicalState() }
        mappingTransport.onStatus = { [weak self] text in
            guard let self, !text.isEmpty else { return }
            if self.closingWithRecording, let error = self.mappingTransport.scriptError, !self.mappingTransport.scriptRecordFinishing {
                self.finishCloseRecording(error: error)
            } else if self.closingWithRecording, self.mappingTransport.scriptRecording == .idle {
                self.continueClosingWithRecording()
            } else {
                self.model?.showToast(text, tone: self.mappingTransport.scriptError == text ? .negative : .positive)
            }
        }
        mappingScreen.transport = mappingTransport
        let gamepad = try AvoPlayerSession(model: model, transport: mappingTransport, name: device, width: display.width, height: display.height)
        gamepad.isGamepadWindowActive = { [weak self] in
            guard let self, !self.chrome.rotating else { return false }
            return self.window.isKeyWindow || self.mappingPanel?.isKeyWindow == true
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
        scriptActivity = mappingTransport.$scriptRecording.combineLatest(mappingTransport.$scriptPlayback)
            .map { $0 != .idle || $1 != .idle }.removeDuplicates()
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.onStateChange?() }
        playbackUpdates = mappingTransport.$scriptPlayback.sink { [weak self] state in
            self?.mappingScreen.setScriptPlaybackBlocked(state != .idle)
        }
        syncUpdates = model.syncHub.$session.sink { [weak self] session in
            guard let self else { return }
            let follower = session?.followers.contains(where: { $0.device == self.device && $0.paused != true }) == true
            let role: PlayerSyncRole = follower ? .follower : session?.leader == self.device ? .leader : .off
            let locked = follower && (session?.options.lock_followers ?? true)
            if self.mappingTransport.syncRole != role || (locked && !self.mappingTransport.syncFollowerLocked) {
                self.releaseWindowInput()
            }
            self.mappingTransport.syncRole = role
            self.mappingTransport.syncFollowerLocked = locked
            self.mappingScreen.setSyncState(role: role, locked: locked)
            self.applyAspectPolicy()
        }
        input.onText = { [weak self] in self?.sendText($0) }
        input.onASCIIKey = { [weak self] code, key, modifiers in
            guard let self else { return }
            if let android = self.androidKey(key) {
                self.pressedKeys[code] = key
                self.enqueue(["key": android, "key_name": key, "key_down": true, "key_meta": self.androidMeta(modifiers)])
            } else {
                self.sendText(key)
            }
        }
        input.onDrop = { [weak self] url in
            guard let self else { return }
            PlayerDrop.handleDrop(url, in: self.window, language: self.mappingTransport.language, install: {
                self.model?.installAppPackages([url], preferredDevice: self.device, presentingWindow: self.window)
            }, push: {
                self.model?.sendToEngine(url, device: self.device)
            })
        }
        input.pointerMoved = { [weak self] distance in
            guard let self else { return }
            self.floatingControls?.isHidden = !self.chrome.pictureInPicture && (self.chrome.controlsHidden || (distance > 52 && !self.chrome.panelOpen))
        }
        window.acceptsMouseMovedEvents = true
        nativeTitlebar = initialNative
        chrome.sidebarVisible = initialNative
        window.center()
        applyTitlebarStyle()
        applyAspectPolicy()
        if !window.setFrameUsingName(frameName) ||
            !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            window.center()
        }
        layouts = DisplayLayoutMemory(key: (model.dataDirectory ?? "") + "." + frameName, defaults: model.titlebarDefaults)
        restoreLayout()
        screenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in
                self?.restoreLayout()
                self?.onStateChange?()
            }
        chrome.pinned = model.titlebarDefaults.bool(forKey: frameName + ".pinned")
        window.level = chrome.pinned ? .floating : .normal
        let sharpnessKey = frameName + ".sharpness"
        let defaults = model.titlebarDefaults
        let fpsKey = frameName + ".fps"
        let scaleKey = frameName + ".renderPercent"
        chrome.renderPercent = defaults.object(forKey: scaleKey) as? Int ?? 100
        video.renderPercent = chrome.renderPercent
        chrome.setRenderPercent = { [weak self] percent in
            self?.chrome.renderPercent = percent
            self?.video.renderPercent = percent
            defaults.set(percent, forKey: scaleKey)
        }
        let scrollKey = frameName + ".scroll"
        let modeKey = frameName + ".background"
        chrome.background = defaults.string(forKey: modeKey) ?? ""
        video.backgroundOverride = BackgroundFrameMode(rawValue: chrome.background)
        chrome.setBackground = { [weak self] mode in
            self?.chrome.background = mode
            self?.video.backgroundOverride = BackgroundFrameMode(rawValue: mode)
            defaults.set(mode, forKey: modeKey)
        }
        chrome.frameLimit = defaults.object(forKey: fpsKey) as? Int ?? 60
        chrome.scrollPercent = defaults.object(forKey: scrollKey) as? Int ?? 100
        video.frameLimit = chrome.frameLimit
        chrome.setFrameLimit = { [weak self] value in
            self?.chrome.frameLimit = value
            self?.video.frameLimit = value
            defaults.set(value, forKey: fpsKey)
        }
        chrome.setScrollPercent = { [weak self] value in
            self?.chrome.scrollPercent = value
            defaults.set(value, forKey: scrollKey)
        }
        chrome.appSharpness = defaults.object(forKey: sharpnessKey) as? Int
        video.sharpnessOverride = chrome.appSharpness
        chrome.setSharpness = { [weak self] value in
            defaults.set(value, forKey: sharpnessKey)
            self?.chrome.appSharpness = value
            self?.video.sharpnessOverride = value
        }
        video.onDisplaySize = { [weak self] size in
            guard let self, size.height > 0 else { return }
            let aspect = size.width / size.height
            let changedOrientation = (aspect > 1) != (self.videoAspect > 1)
            self.videoAspect = aspect
            self.onStateChange?()
            self.applyAspectPolicy()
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
            guard let self else { return }
            self.mappingTransport.avoFramePresented(width: width, height: height, rotation: rotation)
        }
        poll = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        refreshAudioTap()
        refresh()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel, .magnify]) {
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
            if event.type == .magnify, self.pinchState != nil, event.phase == .ended || event.phase == .cancelled {
                self.releasePinch()
                return nil
            }
            if event.type != .keyDown && event.type != .keyUp && event.type != .flagsChanged {
                if self.liveResizing { return event }
                let hit = self.window.contentView?.superview?.hitTest(event.locationInWindow)
                let overControls = hit?.isDescendant(of: translationOverlay) == true ||
                    self.recordingStatusView.map { hit?.isDescendant(of: $0) == true } == true ||
                    self.floatingControls.map { hit?.isDescendant(of: $0) == true } == true
                if hit?.isDescendant(of: self.input) != true || overControls {
                    if event.type == .leftMouseUp, !self.mappingScreen.isHidden {
                        self.mappingScreen.mouseUp(with: event)
                    }
                    return event
                }
                if event.type == .mouseMoved { self.input.mouseMoved(with: event); return event }
            }
            if self.mappingTransport.syncFollowerLocked || self.mappingTransport.scriptPlaybackActive || self.chrome.rotating {
                if event.type == .keyDown && event.modifierFlags.contains(.command) { return event }
                return nil
            }
            if let model = self.model, !model.avoAppWindows.followersReady(device: self.device, package: self.app.package) {
                if event.type == .keyDown && event.modifierFlags.contains(.command) { return event }
                if !self.waitingSyncNotice {
                    self.waitingSyncNotice = true
                    self.model?.showError(self.model?.text("跟随应用尚未就绪，请打开同步器查看状态并重试。", "Follower apps are not ready. Check the synchronizer and retry.") ?? "Follower apps are not ready")
                }
                return nil
            }
            self.waitingSyncNotice = false
            if event.type == .keyDown, event.modifierFlags.contains(.command) {
                return self.handleEditingShortcut(event) ? nil : event
            }
            if !self.mappingScreen.isHidden {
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

    func setBadge(_ count: Int) {
        if standaloneHost {
            NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
        }
    }

    private func applyAspectPolicy() {
        window.contentAspectRatio = .zero
    }

    private func refreshAudioTap() {
        guard audioTap == nil, !audioRefreshPending, let model else { return }
        audioRefreshPending = true
        model.call("avo.status", ["device": device]) { [weak self] result in
            guard let self else { return }
            self.audioRefreshPending = false
            guard let value = try? result.get(), let status = try? model.decode(value, as: AvoPlayerConnection.self),
                  status.boot_id == self.display.boot_id else { return }
            self.audioTap = status.audio_tap
        }
    }

    private func refresh() {
        if let defaults = model?.titlebarDefaults {
            video.backgroundMode = BackgroundFrameMode(rawValue: defaults.string(forKey: BackgroundFrameMode.defaultsKey) ?? "") ?? .saveResources
        }
        if model?.recordAudio == true { refreshAudioTap() }
        guard !displayRefreshPending, !chrome.rotating, let model else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let hidden = !window.occlusionState.contains(.visible) && !chrome.recording
        let checkSoon = nextProcessCheck == 0 || now < checkAfterBackUntil || processState == .missing
        if hidden && !checkSoon {
            guard now >= nextHiddenRefresh else { return }
            nextHiddenRefresh = now + 5
        } else {
            if let warning = video.checkPicture() {
                model.showError(warning == .black
                    ? model.text("画面持续黑屏，请检查应用状态。", "The display stayed black. Check the app.")
                    : model.text("操作后画面长时间未变化，请检查应用是否响应。", "The display has not changed after input. Check the app."))
            }
        }
        if !processCheckPending, checkSoon || (!hidden && now >= nextProcessCheck) {
            nextProcessCheck = now + 12
            processCheckPending = true
            model.call("app.health", ["device": device, "package": app.package]) { [weak self] result in
                guard let self, self.poll?.isValid == true else { return }
                self.processCheckPending = false
                guard let info = try? result.get() as? [String: Any],
                      info["boot_id"] as? String == self.display.boot_id,
                      let running = info["running"] as? Bool else { return }
                if running {
                    self.processState = .running
                } else if self.processState == .running {
                    // A game may briefly restart its main process while loading.
                    self.processState = .missing
                } else if self.processState == .missing {
                    guard self.window.attachedSheet == nil, model.appInstallation?.device != self.device else { return }
                    self.processState = .unknown
                    let reason = info["last_exit_reason"] as? Int ?? 0
                    if (3...6).contains(reason) {
                        model.showError(model.text("应用异常退出，请查看兼容性诊断。", "The app exited unexpectedly. Check compatibility."))
                    }
                    self.window.performClose(nil)
                }
            }
        }
        displayRefreshPending = true
        let source = display.frame.shm_name
        model.call("avo.app_window_info", display.target) { [weak self] result in
            guard let self else { return }
            self.displayRefreshPending = false
            guard !self.chrome.rotating, self.display.frame.shm_name == source else { return }
            switch result {
            case .success(let value):
                if let next = try? model.decode(value, as: AvoAppDisplay.self) { self.applyDisplay(next) }
            case .failure(let error):
                if (error as? CenterMessageError)?.code == "not_found" { self.window.close() }
            }
        }
    }

    var gridLayoutSpec: DeviceWindowLayoutSpec? {
        guard !window.styleMask.contains(.fullScreen), !chrome.pictureInPicture else { return nil }
        return DeviceWindowLayoutSpec(aspect: videoAspect, side: sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0,
                                      decorations: nativeTitlebar ? WbLayout.windowDeviceToolbarWidth : 0, minimumHeight: minimumVideoHeight)
    }

    private func restoreLayout() {
        guard !liveResizing, !chrome.fullScreen, let spec = gridLayoutSpec,
              let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        if layouts?.restore(window, spec: spec) == true { return }
        let frame = DeviceWindowLayout.restored(window.frame, spec: spec, visible: visible)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    private func applyDisplay(_ next: AvoAppDisplay) {
        if display.rotation != next.rotation || display.frame.shm_name != next.frame.shm_name {
            releaseWindowInput()
        }
        display = next
        video.useFrame(named: next.frame.shm_name, rotation: next.rotation ?? 0)
    }

    private func rotateWindow() {
        guard !chrome.rotating, !mappingTransport.syncFollowerLocked, !mappingTransport.scriptPlaybackActive, let model else { return }
        releaseWindowInput()
        chrome.rotating = true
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

    private var videoRect: NSRect {
        let bounds = video.bounds
        let width = min(bounds.width, bounds.height * videoAspect)
        let height = min(bounds.height, bounds.width / videoAspect)
        return NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    private func forward(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged:
            if event.type == .leftMouseDown {
                input.clearComposition()
                window.makeFirstResponder(input)
            }
            let location = video.convert(event.locationInWindow, from: nil)
            let screen = videoRect
            guard !screen.isEmpty, pinchState == nil else { return false }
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
            let screen = videoRect
            guard screen.contains(point), !touching, pinchState == nil, mappedPoints.isEmpty,
                  !mappingTransport.mapping.editing else { return false }
            let x = normalized((point.x - screen.minX) / screen.width)
            let y = normalized((screen.maxY - point.y) / screen.height)
            let delta = event.scrollingDeltaY * 220 * CGFloat(chrome.scrollPercent) / 100
            let distance = Int(max(-6000, min(6000, delta)))
            guard distance != 0 else { return true }
            mappingTransport.noteInput()
            enqueue(["position": naturalPoint(x, y)])
            enqueue(["position": naturalPoint(x, min(32767, max(0, y + distance)))], drag: true)
            enqueue([:])
            return true
        case .magnify:
            let screen = videoRect
            guard !screen.isEmpty, !touching, mappedPoints.isEmpty, !mappingTransport.mapping.editing else { return true }
            switch event.phase {
            case .began:
                let loc = video.convert(event.locationInWindow, from: nil)
                guard screen.contains(loc) else { return true }
                let cx = Double((loc.x - screen.minX) / screen.width)
                let cy = Double((screen.maxY - loc.y) / screen.height)
                let separation = 0.14
                guard let pair = PlayerTouch.pinchPair(centerX: cx, centerY: cy, separation: separation) else { return false }
                pinchState = (cx, cy, separation)
                mappingTransport.noteInput()
                let p1 = naturalPoint(normalized(CGFloat(pair.0.x)), normalized(CGFloat(pair.0.y)))
                let p2 = naturalPoint(normalized(CGFloat(pair.1.x)), normalized(CGFloat(pair.1.y)))
                enqueue(["points": [["id": 1, "x": p1[0], "y": p1[1]], ["id": PlayerTouch.secondFingerID, "x": p2[0], "y": p2[1]]]])
                return true
            case .changed:
                guard var state = pinchState else { return false }
                let factor = max(0.2, 1.0 + Double(event.magnification))
                state.separation = min(0.90, max(0.03, state.separation * factor))
                guard let pair = PlayerTouch.pinchPair(centerX: state.centerX, centerY: state.centerY, separation: state.separation) else { return false }
                pinchState = state
                mappingTransport.noteInput()
                let p1 = naturalPoint(normalized(CGFloat(pair.0.x)), normalized(CGFloat(pair.0.y)))
                let p2 = naturalPoint(normalized(CGFloat(pair.1.x)), normalized(CGFloat(pair.1.y)))
                enqueue(["points": [["id": 1, "x": p1[0], "y": p1[1]], ["id": PlayerTouch.secondFingerID, "x": p2[0], "y": p2[1]]]], drag: true)
                return true
            default:
                return false
            }
        case .keyDown:
            let specials: [UInt16: String] = [53: "Escape", 48: "Tab", 36: "Enter", 76: "Enter", 51: "Backspace", 117: "Delete", 123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp"]
            if !input.hasMarkedText(), let key = specials[event.keyCode], let code = androidKey(key) {
                guard !event.isARepeat else { return true }
                pressedKeys[event.keyCode] = key
                enqueue(["key": code, "key_name": key, "key_down": true, "key_meta": androidMeta(event.modifierFlags)])
                return true
            }
            if !input.hasMarkedText(), event.modifierFlags.contains(.control),
               let key = event.charactersIgnoringModifiers, let code = androidKey(key) {
                guard !event.isARepeat else { return true }
                pressedKeys[event.keyCode] = key
                enqueue(["key": code, "key_name": key, "key_down": true, "key_meta": androidMeta(event.modifierFlags)])
                return true
            }
            if !input.hasMarkedText(),
               !event.modifierFlags.contains(.control),
               let key = event.charactersIgnoringModifiers,
               key.unicodeScalars.count == 1,
               let scalar = key.unicodeScalars.first, scalar.isASCII {
                guard !event.isARepeat else { return true }
                input.pendingKey = (event.keyCode, key, event.modifierFlags)
                input.interpretKeyEvents([event])
                input.pendingKey = nil
                return true
            }
            input.pendingKey = nil
            input.interpretKeyEvents([event])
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
        guard !text.isEmpty else { return }
        enqueue(["text": text])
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
            rotate: { [weak self] in self?.rotateWindow() },
            mapping: { [weak self] in self?.openMapping() },
            sync: { [weak self] in
                guard let self else { return }
                if self.standaloneHost { self.onConsoleAction?("sync") }
                else { self.model?.openSyncPanel(preselect: [self.device], app: self.app) }
            },
            scripts: { [weak self] in guard let self else { return }; self.scripts.present(transport: self.mappingTransport) },
            scriptRecord: { [weak self] in self?.mappingTransport.scriptRecordStart() },
            scriptStop: { [weak self] in guard let self else { return }; self.mappingTransport.scriptRecordStop(name: PlayerScriptFormat.suggestedRecordingName(language: self.mappingTransport.language)) },
            tools: { [weak self] in
                guard let self, let model = self.model else { return }
                let name = model.devices.first { $0.id == self.device }.map(model.engineDisplayName) ?? self.device
                model.openAdvanced(self.device, name: name, relativeTo: self.window)
            },
            screenshot: { [weak self] in self?.saveScreenshot() }, translation: translation,
            debug: { [weak self] in self?.toggleDebugOverlay() },
            record: { [weak self] in self?.toggleRecording() },
            install: { [weak self] in
                guard let self else { return }
                self.model?.chooseFile(device: self.device, apk: true, relativeTo: self.window)
            },
            send: { [weak self] in
                guard let self else { return }
                self.model?.chooseFile(device: self.device, apk: false, relativeTo: self.window)
            },
            fullscreen: { [weak self] in
                guard let self else { return }
                if self.chrome.pictureInPicture { self.togglePictureInPicture() }
                self.window.toggleFullScreen(nil)
            },
            pin: { [weak self] in
                guard let self else { return }
                self.chrome.pinned.toggle()
                self.model?.titlebarDefaults.set(self.chrome.pinned, forKey: self.frameName + ".pinned")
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
                self.model?.setAppTitlebarStyle(self.app.package, style: self.nativeTitlebar ? "system" : "floating")
                self.applyTitlebarStyle()
            },
            resetStyle: { [weak self] in
                guard let self, let model = self.model else { return }
                model.setAppTitlebarStyle(self.app.package, style: nil)
                self.nativeTitlebar = model.titlebarDefaults.bool(forKey: "playerNativeTitlebar")
                self.applyTitlebarStyle()
            },
            followsDefault: model?.appTitlebarStyles[app.package] == nil,
            chrome: chrome, transport: mappingTransport)
        let status = NSHostingView(rootView: AvoAppRecordingStatus(controls: controls, chrome: chrome,
            transport: mappingTransport, host: standaloneHost ? model : nil))
        status.sizingOptions = [.intrinsicContentSize]
        status.translatesAutoresizingMaskIntoConstraints = false
        input.addSubview(status, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: input.topAnchor, constant: nativeTitlebar ? 8 : 42),
            status.trailingAnchor.constraint(equalTo: input.trailingAnchor, constant: -8),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: input.leadingAnchor, constant: 4),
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
            view.sizingOptions = []
            view.frame = NSRect(x: 0, y: 0, width: nativeControlsWidth, height: 28)
            accessory.view = view
            window.addTitlebarAccessoryViewController(accessory)
            titlebarControls = accessory
        } else {
            let view = NSHostingView(rootView: controls)
            view.sizingOptions = [.intrinsicContentSize]
            input.controlsView = view
            input.addSubview(view, positioned: .above, relativeTo: nil)
            floatingControls = view
        }
        let hidden = chrome.controlsHidden && !chrome.pictureInPicture
        floatingControls?.isHidden = hidden
        titlebarControls?.view.isHidden = hidden
        input.needsLayout = true
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = !nativeTitlebar
        }
        content.layer?.cornerRadius = (!nativeTitlebar && !window.styleMask.contains(.fullScreen)) ? 12 : 0
        if !window.styleMask.contains(.fullScreen), !chrome.pictureInPicture {
            var frame = window.frame
            let top = frame.maxY
            let side = sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0
            let decoration = nativeTitlebar ? WbLayout.windowDeviceToolbarWidth : 0
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? frame
            let maxHeight = max(minimumVideoHeight, min(visible.height - decoration, (visible.width - side) / videoAspect))
            let targetHeight = min(maxHeight, max(minimumVideoHeight, round((frame.width - side) / videoAspect)))
            frame.size.width = round(targetHeight * videoAspect) + side
            frame.size.height = targetHeight + decoration
            frame.origin.y = top - frame.height
            window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
        }
        applyAspectPolicy()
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
            session.sampleHostUsage(done)
        })
        view.sizingOptions = []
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
            view.sizingOptions = []
            content.sidebarView = view
            content.addSubview(view)
            sidebarView = view
        }
        let show = chrome.sidebarVisible && !chrome.pictureInPicture
        titlebarControls?.view.frame.size.width = nativeControlsWidth
        let delta = (show ? WbLayout.windowDeviceToolbarWidth : 0) - (sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0)
        sidebarShown = show
        onStateChange?()
        sidebarView?.isHidden = !show
        content.showsSidebar = show
        content.layoutSubtreeIfNeeded()
        applyAspectPolicy()
        if controls == nil, delta != 0, !window.styleMask.contains(.fullScreen) {
            var frame = window.frame
            frame.size.width += delta
            window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
        }
    }

    private var minimumVideoHeight: CGFloat {
        if nativeTitlebar {
            return DeviceWindowLayout.minimumVideoHeight(aspect: videoAspect, nativeControlsWidth: nativeControlsWidth)
        }
        return max(180, ceil(200 / videoAspect))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender === window, !sender.styleMask.contains(.fullScreen) else { return frameSize }
        let decoration = nativeTitlebar ? WbLayout.windowDeviceToolbarWidth : 0
        let side = sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0
        let proposedHeight = max(minimumVideoHeight, frameSize.height - decoration)
        let widthHeight = max(minimumVideoHeight, (frameSize.width - side) / videoAspect)
        let currentHeight = (resizeStartSize?.height ?? sender.frame.height) - decoration
        let height = round(abs(proposedHeight - currentHeight) >= abs(widthHeight - currentHeight) ? proposedHeight : widthHeight)
        return NSSize(width: round(height * videoAspect) + side, height: height + decoration)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        liveResizing = true
        resizeStartSize = window.frame.size
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        liveResizing = false
        resizeStartSize = nil
        if !chrome.pictureInPicture && !chrome.fullScreen { layouts?.remember(window) }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        chrome.fullScreen = true
        onStateChange?()
        (window.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = false
        content.layer?.cornerRadius = 0
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        chrome.fullScreen = false
        onStateChange?()
        (window.contentView as? PlayerWindowBackgroundView)?.showsTitlebar = nativeTitlebar
        content.layer?.cornerRadius = nativeTitlebar ? 0 : 12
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
            if let spec = gridLayoutSpec, let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                let frame = DeviceWindowLayout.restored(restore.frame, spec: spec, visible: visible)
                window.setFrame(frame, display: true, animate: true)
            } else {
                window.setFrame(restore.frame, display: true)
            }
        } else {
            pictureRestore = (window.frame, window.level, window.collectionBehavior)
            chrome.pictureInPicture = true
            window.level = .floating
            window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
            applyTitlebarStyle()
            let aspect = videoAspect
            let side = sidebarShown ? WbLayout.windowDeviceToolbarWidth : 0
            let decoration = nativeTitlebar ? WbLayout.windowDeviceToolbarWidth : 0
            let content = aspect >= 1 ? NSSize(width: 320, height: round(320 / aspect)) : NSSize(width: round(320 * aspect), height: 320)
            let size = NSSize(width: content.width + side, height: content.height + decoration)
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
            let panel = AvoMappingPanel(transport: mappingTransport, chrome: mappingChrome).makeWindow()
            panel.delegate = self
            mappingPanel = panel
        }
        if let mappingPanel { presentGamePanel(mappingPanel) }
    }

    private func presentGamePanel(_ panel: NSWindow) {
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.positionForOpening(relativeTo: window)
        if panel.parent !== window { window.addChildWindow(panel, ordered: .above) }
        panel.makeKeyAndOrderFront(nil)
    }

    private func sendMappingInput(_ message: [String: Any]) {
        guard let type = message["type"] as? String else { return }
        if type.hasPrefix("script_") {
            gamepadSession?.receive(message)
            return
        }
        guard !mappingTransport.syncFollowerLocked, !mappingTransport.scriptPlaybackActive else { return }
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
        default: break
        }
    }

    func receivePlayback(_ data: [String: Any]) { gamepadSession?.receivePlayback(data) }
    func receiveGamepadFeedback(device: String, boot: String, vibrating: Bool) {
        if vibrating && device != self.device {
            guard let sync = model?.syncHub.session, sync.leader == self.device,
                  sync.followers.contains(where: { $0.device == device && $0.paused != true }) else { return }
        }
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
        if CGImageDestinationFinalize(destination) {
            model?.didSaveScreenshot(url)
        } else { model?.showError(CocoaError(.fileWriteUnknown)) }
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
        guard let model else { return }
        guard !model.recording.contains(device) else {
            model.showError(model.text("此引擎已有录屏任务。", "This engine is already recording."))
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "\(window.title).mp4"
        guard panel.runOwnedModal(for: window) == .OK, let url = panel.url else { return }
        do {
            let includeAudio = model.recordAudio
            try video.startRecording(url: url, audio: includeAudio ? audioTap : nil) { [weak self] result in
                guard let self else { return }
                self.chrome.recording = false
                self.onStateChange?()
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
                    } else {
                        self.model?.showToast(t("录屏已保存。", "Recording saved.", self.mappingTransport.language))
                    }
                }
            }
            chrome.recording = true
            onStateChange?()
            model.recording.insert(device)
        } catch { model.showError(error) }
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
        if !params.isEmpty { video.noteInput() }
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
                if next.params["key"] as? Int == 4 {
                    self.checkAfterBackUntil = ProcessInfo.processInfo.systemUptime + 5
                }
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

    private func releasePinch() {
        guard pinchState != nil else { return }
        pinchState = nil
        enqueue(["points": []])
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        releaseWindowInput()
    }

    private func releaseWindowInput() {
        input.clearComposition()
        releaseTouch()
        releasePinch()
        mappingScreen.releaseHeldInputs()
        if !mappedPoints.isEmpty {
            mappedPoints.removeAll()
            enqueue(["points": []])
        }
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

    // A toolbox can switch engines while remaining attached to this window.
    private var pendingToolbox: DeviceToolsPanelController? {
        window.childWindows?.compactMap { $0.windowController as? DeviceToolsPanelController }
            .first { $0.window?.attachedSheet != nil || $0.selection.requestClose != nil }
    }

    var needsAttentionBeforeStop: Bool {
        model?.appInstallation?.device == device || pendingToolbox != nil || mappingTransport.scriptPlaybackActive || closingWithRecording || window.attachedSheet != nil || chrome.recording ||
            mappingTransport.scriptRecording != .idle || mappingTransport.mapping.hasUnsavedChanges
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === mappingPanel {
            if mappingTransport.mapping.editing { mappingChrome.toggleMapping(transport: mappingTransport) }
            return false
        }
        if closingWithRecording || sender.attachedSheet != nil { return false }
        if standaloneHost, model?.appInstallation?.device == device {
            model?.showError(t("请等待应用安装完成。", "Wait for installation to finish.", mappingTransport.language))
            return false
        }
        if let toolbox = pendingToolbox {
            toolbox.window?.makeKeyAndOrderFront(nil)
            if toolbox.window?.attachedSheet == nil {
                toolbox.selection.requestClose? { [weak toolbox, weak sender] in
                    DispatchQueue.main.async {
                        toolbox?.close()
                        sender?.performClose(nil)
                    }
                }
            }
            return false
        }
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
        guard notification.object as? NSWindow === window else { return }
        if mappingWhenFocused {
            mappingWhenFocused = false
            openMapping()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        screenChanges = nil
        if !chrome.fullScreen && !chrome.pictureInPicture && window.isVisible {
            layouts?.remember(window, immediately: true)
            window.saveFrame(usingName: frameName)
        }
        debugOverlay?.removeFromSuperview()
        debugOverlay = nil
        if translation.active { translation.toggle() }
        gamepadSession?.stop()
        scripts.close()
        mappingScreen.releaseHeldInputs()
        mappingPanel?.close()
        poll?.invalidate()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        queuedInputs.removeAll()
        let onDisplayClosed = self.onDisplayClosed
        model?.call("avo.app_window_close", display.target) { _ in
            onDisplayClosed?()
        }
        onClose?()
    }
}

struct AvoMappingPanel: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var chrome: PlayerChromeState

    func makeWindow() -> NSWindow {
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
        panel.title = t("键位映射", "Key Mapping", transport.language)
        panel.isReleasedWhenClosed = false
        panel.tabbingMode = .disallowed
        panel.collectionBehavior.insert(.fullScreenNone)
        panel.minSize = NSSize(width: 420, height: 560)
        panel.configureWorkspaceHeader(identifier: "miko.key-mapping")
        panel.installFrostedContent(NSHostingView(rootView: self))
        return panel
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceTitlebar {
                WbWindowHeader(title: t("键位映射", "Key Mapping", transport.language)) { EmptyView() }
            }
            KeyMappingSidePanel(transport: transport, mapping: transport.mapping, chrome: chrome, standalone: true)
        }
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
        .alert(t("放弃未保存的键位修改？", "Discard unsaved key mapping changes?", transport.language),
               isPresented: $chrome.confirmCancelMapping) {
            Button(t("继续编辑", "Keep Editing", transport.language), role: .cancel) { }
            Button(t("放弃修改", "Discard", transport.language), role: .destructive) { transport.mapping.cancel() }
        }
    }
}

final class AvoAppChromeState: ObservableObject {
    @Published var background = ""
    var setBackground: ((String) -> Void)?
    @Published var frameLimit = 60
    @Published var renderPercent = 100
    var setRenderPercent: ((Int) -> Void)?
    @Published var scrollPercent = 100
    var setFrameLimit: ((Int) -> Void)?
    var setScrollPercent: ((Int) -> Void)?
    @Published var appSharpness: Int?
    var setSharpness: ((Int?) -> Void)?
    @Published var recording = false
    @Published var finishingVideo = false
    @Published var pinned = false
    @Published var fullScreen = false
    @Published var pictureInPicture = false
    @Published var sidebarVisible = false
    @Published var debugOverlay = false
    @Published var compactControls = false
    @Published var controlsHidden = false
    var previousVolume = 100
    var panelOpen = false
    @Published var rotating = false
}

private struct AvoAppWindowControls: View {
    var language: Int { transport.language }
    let native: Bool
    let back: () -> Void
    let rotate: () -> Void
    let mapping: () -> Void
    let sync: () -> Void
    let scripts: () -> Void
    let scriptRecord: () -> Void
    let scriptStop: () -> Void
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
    var resetStyle: (() -> Void)? = nil
    var followsDefault = false
    var engine: PlayerChromeState? = nil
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
                Button(action: picture) { Image(systemName: "pip.exit").frame(width: PlayerChromeMetrics.toolButton, height: 28).contentShape(Rectangle()) }
                    .help(t("退出画中画", "Exit Picture in Picture", language)).accessibilityLabel(t("退出画中画", "Exit Picture in Picture", language))
            } else {
                if !compact {
                    Button(action: back) { Image(systemName: WbIcon.back).frame(width: PlayerChromeMetrics.toolButton, height: 28).contentShape(Rectangle()) }.help(t("返回", "Back", language)).accessibilityLabel(t("返回", "Back", language))
                        .disabled(inputLocked)
                    Button(action: mapping) { Image(systemName: "keyboard").frame(width: PlayerChromeMetrics.toolButton, height: 28).contentShape(Rectangle()) }.help(t("键位映射", "Key Mapping", language)).accessibilityLabel(t("键位映射", "Key Mapping", language))
                        .disabled(inputLocked)
                    Button(action: sync) { Image(systemName: transport.syncRole == .off ? "rectangle.on.rectangle" : "rectangle.on.rectangle.fill").foregroundStyle(transport.syncRole == .off ? Color.secondary : WbColor.accentText).frame(width: PlayerChromeMetrics.toolButton, height: 28).contentShape(Rectangle()) }.help(transport.syncButtonTitle).accessibilityLabel(transport.syncButtonTitle)
                }
                AppPanelButton(controls: self, chrome: chrome, transport: transport, recording: true)
                if !chrome.sidebarVisible {
                    AppPanelButton(controls: self, chrome: chrome, transport: transport, compact: compact)
                }
                let sidebarTitle = chrome.sidebarVisible ? t("隐藏侧边栏", "Hide Sidebar", language) : t("显示侧边栏", "Show Sidebar", language)
                Button(action: toggleSidebar) {
                    Image(systemName: chrome.sidebarVisible ? WbIcon.hideDetails : WbIcon.showDetails)
                        .frame(width: native ? WbLayout.windowDeviceToolbarWidth : PlayerChromeMetrics.toolButton, height: 28)
                        .contentShape(Rectangle())
                }
                .disabled(chrome.fullScreen)
                .help(sidebarTitle).accessibilityLabel(sidebarTitle)
            }
        }
        .onAppear { chrome.compactControls = compact }
    }

    fileprivate var inputLocked: Bool { transport.syncFollowerLocked || transport.scriptPlaybackActive || (engine != nil && !transport.linkState.isRunning) }

    fileprivate var videoRecording: PlayerSidebarTool {
        if engine != nil { return .videoRecording(transport.recording, language: language, enabled: transport.linkState.isRunning, action: record) }
        let state: PlayerTransport.RecordingState = chrome.finishingVideo ? .stopping : chrome.recording ? .recording : .idle
        return .videoRecording(state, language: language, action: record)
    }
}

struct EnginePanelButton: View {
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var chrome: PlayerChromeState
    var recording = false
    var compact = false
    var overflow: [PlayerSidebarTool]?

    var body: some View {
        let controls = AvoAppWindowControls(native: chrome.nativeTitlebar,
            back: { transport.send(["type": "tool_key", "key": "back"]) },
            rotate: { transport.send(["type": "rotate", "direction": -1]) },
            mapping: { chrome.toggleMapping(transport: transport) },
            sync: { transport.onOpenSyncPanel?() },
            scripts: { chrome.scripts.present(transport: transport, perform: chrome.scriptAction) },
            scriptRecord: { transport.scriptRecordStart() },
            scriptStop: { transport.scriptRecordStop(name: PlayerScriptFormat.suggestedRecordingName(language: transport.language)) },
            tools: { transport.onAdvanced?() },
            screenshot: { chrome.chooseScreenshotAction?() }, translation: chrome.translation,
            debug: { chrome.overlay.toggle() }, record: { chrome.toggleRecordingAction?() },
            install: { chrome.chooseAPKAction?() }, send: { chrome.chooseFileAction?() },
            fullscreen: { chrome.toggleFullscreenAction?() }, pin: { chrome.togglePinAction?() },
            picture: { chrome.togglePictureInPictureAction?() }, toggleSidebar: { chrome.toggleSidebarAction?() },
            toggle: { chrome.toggleTitlebarAction?() }, engine: chrome,
            chrome: chrome.panelState, transport: transport)
        AppPanelButton(controls: controls, chrome: chrome.panelState, transport: transport,
                       recording: recording, compact: compact, overflow: overflow)
    }
}

private struct AppPanelButton: View {
    let controls: AvoAppWindowControls
    @ObservedObject var chrome: AvoAppChromeState
    @ObservedObject var transport: PlayerTransport
    var recording = false
    var compact = false
    var overflow: [PlayerSidebarTool]?
    @State private var presented = false

    var body: some View {
        let language = transport.language
        let title = recording ? t("录制视频或操作", "Record video or operations", language) : t("更多控制", "More controls", language)
        let script = transport.scriptRecording != .idle
        let video = controls.videoRecording
        Button { presented.toggle() } label: {
            Image(systemName: recording ? (script ? "record.circle.fill" : video.symbol) : "ellipsis")
                .foregroundStyle(recording ? (script ? WbColor.negative : video.activeTint ?? .primary) : .primary)
                .frame(width: PlayerChromeMetrics.toolButton, height: overflow == nil ? 28 : PlayerChromeMetrics.toolButton)
                .background(.primary.opacity(presented ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title).accessibilityLabel(title)
        .onChange(of: presented) { _, open in
            if !open && !recording && transport.gamepadPanelOpen { transport.closeGamepadPanel() }
        }
        .popover(isPresented: $presented, arrowEdge: overflow == nil ? .top : .trailing) {
            AppToolsPanel(controls: controls, chrome: chrome, transport: transport, translation: controls.translation,
                          recording: recording, compact: compact, overflow: overflow)
                .onAppear {
                    chrome.panelOpen = true
                    controls.engine?.cancelHide()
                }
                .onDisappear {
                    chrome.panelOpen = false
                    controls.engine?.hideRevealSoon()
                }
        }
    }
}

private struct AppToolsPanel: View {
    let controls: AvoAppWindowControls
    @ObservedObject var chrome: AvoAppChromeState
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var translation: ScreenTranslation
    let recording: Bool
    let compact: Bool
    let overflow: [PlayerSidebarTool]?
    @Environment(\.dismiss) private var dismiss
    @State private var showingGamepad = false
    @State private var advanced = false
    @State private var contentHeight: CGFloat?
    @AppStorage("avoSharpness") private var sharpness = 0
    private var language: Int { transport.language }

    private var fullScreen: Bool { controls.engine?.fullscreen ?? chrome.fullScreen }
    private var pinned: Bool { controls.engine?.pinned ?? chrome.pinned }
    private var includeRecording: Bool { chrome.controlsHidden || (controls.engine != nil && compact) }
    private var running: Bool { controls.engine == nil || transport.linkState.isRunning }

    var body: some View {
        if showingGamepad {
            GamepadPanel(transport: transport, onBack: { showingGamepad = false })
        } else {
            tools
        }
    }

    private var tools: some View {
        let limit = min(560, (NSScreen.main?.visibleFrame.height ?? 680) - 100)
        return ScrollView {
            panel
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { contentHeight = $0 }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 312, height: contentHeight.map { min($0, limit) })
        .presentationSizing(.fitted)
        .onAppear { if !recording { transport.onRefreshOutputVolume?() } }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if recording || includeRecording { recordingControls }
            if !recording {
                if includeRecording { Divider() }
                if !shortcuts.isEmpty {
                    grid(shortcuts)
                    Divider()
                }
                soundAndDisplay
                Divider()
                windowControls
                Divider()
                if controls.engine == nil || transport.onAdvanced != nil {
                    row(t("引擎工具箱", "Engine Toolbox", language), "wrench.and.screwdriver", controls.tools)
                }
                if controls.engine != nil, let settings = transport.onOpenDeviceSettings {
                    row(t("引擎配置", "Engine Settings", language), "gearshape", settings)
                }
            }
        }
        .padding(14)
        .buttonStyle(.borderless)
    }

    private func perform(_ action: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.async { action() }
    }

    private var shortcuts: [PlayerSidebarTool] {
        var items: [PlayerSidebarTool] = []
        if compact || includeRecording {
            items = [
                .init(symbol: WbIcon.back, label: t("返回", "Back", language), enabled: !controls.inputLocked, action: controls.back),
                .init(symbol: "keyboard", label: t("键位映射", "Key Mapping", language), enabled: !controls.inputLocked, action: controls.mapping),
                .init(symbol: "rectangle.on.rectangle", label: transport.syncButtonTitle, action: controls.sync)
            ]
        }
        return items + (overflow ?? [
            .init(symbol: WbIcon.camera, label: t("截图", "Screenshot", language), enabled: running, action: controls.screenshot),
            .init(symbol: WbIcon.rotateRight, label: t("旋转", "Rotate", language), enabled: !chrome.rotating && !controls.inputLocked, action: controls.rotate),
            .init(symbol: "gamecontroller", label: t("手柄", "Controllers", language), enabled: running, gamepad: transport),
            .init(symbol: WbIcon.installAPK, label: t("安装应用", "Install Apps", language), enabled: running, action: controls.install),
            .init(symbol: WbIcon.folder, label: t("发送文件", "Send File", language), enabled: running, action: controls.send)
        ])
    }

    private func grid(_ tools: [PlayerSidebarTool]) -> some View {
        VStack(spacing: 5) {
            ForEach(0..<((tools.count + 2) / 3), id: \.self) { row in
                HStack(spacing: 5) {
                    ForEach((row * 3)..<min(row * 3 + 3, tools.count), id: \.self) { index in
                        tile(tools[index])
                    }
                }
            }
        }
    }

    private func tile(_ tool: PlayerSidebarTool) -> some View {
        Button {
            if tool.gamepad != nil { showingGamepad = true }
            else { perform(tool.action) }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: tool.symbol).font(.system(size: 16)).frame(height: 19)
                Text(tool.label).font(.caption).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(tool.active ? Color.accentColor : .primary)
            .background(tool.active ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.045),
                        in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .disabled(!tool.enabled)
        .accessibilityAddTraits(tool.active ? [.isSelected] : [])
    }

    private var soundAndDisplay: some View {
        VStack(alignment: .leading, spacing: 9) {
            let volume = transport.outputVolume
            let mute = volume == 0 ? t("取消静音", "Unmute", language) : t("静音", "Mute", language)
            HStack {
                Button {
                    if volume > 0 { chrome.previousVolume = volume }
                    transport.onSetOutputVolume?(volume == 0 ? chrome.previousVolume : 0)
                } label: {
                    Image(systemName: volume == 0 ? "speaker.slash.fill" : volume < 50 ? "speaker.wave.1.fill" : "speaker.wave.3.fill")
                        .frame(width: 24, height: 24)
                }.help(mute).accessibilityLabel(mute)
                Slider(value: Binding(get: { Double(transport.outputVolume) }, set: { value in
                    let next = Int(value.rounded())
                    guard next != transport.outputVolume else { return }
                    if next == 0 { chrome.previousVolume = transport.outputVolume }
                    transport.onSetOutputVolume?(next)
                }), in: 0...100)
                .accessibilityLabel(t("引擎音量", "Engine Volume", language))
                Text("\(volume)%").monospacedDigit().font(.callout).frame(width: 42, alignment: .trailing)
            }
            HStack {
                let title = t("屏幕翻译", "Screen Translation", language)
                Text(title)
                Spacer(minLength: 4)
                TranslationTargetPicker(model: translation, language: language)
                    .labelsHidden().controlSize(.small).fixedSize()
                Toggle(title, isOn: Binding(
                    get: { translation.active }, set: { if $0 != translation.active { translation.toggle() } }
                )).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if translation.active && translation.failedTranslation {
                Button(t("重试屏幕翻译", "Retry Screen Translation", language), action: translation.retry)
            }
            VStack(alignment: .leading, spacing: 6) {
                let title = t("画面锐化", "Sharpness", language)
                HStack {
                    Text(title)
                    Spacer()
                    if chrome.appSharpness != nil {
                        Button(t("跟随默认", "Use Default", language)) { chrome.setSharpness?(nil) }
                            .buttonStyle(.plain).foregroundStyle(WbColor.accentText)
                    }
                }
                WbSegmentedControl(
                    label: title, selectedLabel: t("已选择", "Selected", language),
                    selection: Binding(get: { chrome.appSharpness ?? sharpness }, set: { value in
                        if let set = chrome.setSharpness { set(value) } else { sharpness = value }
                    }),
                    options: [
                        .init(value: 0, title: t("关闭", "Off", language)),
                        .init(value: 25, title: t("轻度", "Low", language)),
                        .init(value: 50, title: t("中度", "Medium", language)),
                        .init(value: 100, title: t("强", "High", language))
                    ], segmentHeight: 24, inset: 2
                )
            }
        }
    }

    private func settingPicker<Value: Hashable, Options: View>(
        _ title: String, selection: Binding<Value>, @ViewBuilder options: () -> Options
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 0)
            Picker(title, selection: selection, content: options)
                .labelsHidden().wbDropdownStyle().fixedSize()
        }
        .frame(minHeight: 24)
    }

    private var windowControls: some View {
        VStack(spacing: 8) {
            grid([
                .init(symbol: fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      label: fullScreen ? t("退出全屏", "Exit Full Screen", language) : t("全屏", "Full Screen", language),
                      active: fullScreen, action: controls.fullscreen),
                .init(symbol: pinned ? "pin.fill" : "pin", label: pinned ? t("取消置顶", "Unpin", language) : t("置顶", "Keep on Top", language),
                      active: pinned, action: controls.pin),
                .init(symbol: "pip.enter", label: t("画中画", "Picture in Picture", language), enabled: !fullScreen && !transport.mapping.editing, action: controls.picture)
            ])
            Button { advanced.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3").frame(width: 22)
                    Text(t("高级设置", "Advanced", language))
                    Spacer()
                    Image(systemName: advanced ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundStyle(.secondary)
                }.foregroundStyle(.primary).frame(minHeight: 28).contentShape(Rectangle())
            }
            .accessibilityValue(advanced ? t("已展开", "Expanded", language) : t("已折叠", "Collapsed", language))
            if advanced {
                if let setLimit = chrome.setFrameLimit, let setScroll = chrome.setScrollPercent {
                    HStack {
                        Text(t("仅此引擎的当前应用", "This app on this engine", language)).foregroundStyle(.secondary)
                        Spacer()
                        Button(t("恢复默认", "Reset", language)) {
                            setLimit(60)
                            chrome.setRenderPercent?(100)
                            chrome.setBackground?("")
                            setScroll(100)
                            chrome.setSharpness?(nil)
                        }.disabled(chrome.frameLimit == 60 && chrome.renderPercent == 100 && chrome.background.isEmpty &&
                                   chrome.scrollPercent == 100 && chrome.appSharpness == nil)
                        .help(t("重置帧率、渲染比例、后台绘制、滚动灵敏度和锐化", "Reset FPS, render scale, background drawing, scrolling and sharpness", language))
                    }.font(.caption)
                    settingPicker(t("窗口帧率上限", "Window FPS limit", language),
                           selection: Binding(get: { chrome.frameLimit }, set: setLimit)) {
                        ForEach([15, 30, 60], id: \.self) { fps in Text("\(fps) FPS").tag(fps) }
                    }
                    if let setScale = chrome.setRenderPercent {
                        settingPicker(t("窗口渲染比例", "Render scale", language),
                               selection: Binding(get: { chrome.renderPercent }, set: setScale)) {
                            ForEach([50, 75, 100], id: \.self) { percent in Text("\(percent)%").tag(percent) }
                        }.help(t("只改变 Mac 窗口的绘制分辨率，截图与录屏保持原尺寸。",
                                 "Only affects the Mac window. Screenshots and recordings keep their original size.", language))
                    }
                    if let setMode = chrome.setBackground {
                        settingPicker(t("后台绘制", "Background drawing", language),
                               selection: Binding(get: { chrome.background }, set: setMode)) {
                            Text(t("跟随默认", "Use default", language)).tag("")
                            Text(t("节省资源", "Save resources", language)).tag(BackgroundFrameMode.saveResources.rawValue)
                            Text(t("实时", "Real time", language)).tag(BackgroundFrameMode.realTime.rawValue)
                        }
                    }
                    settingPicker(t("滚动灵敏度", "Scroll sensitivity", language),
                           selection: Binding(get: { chrome.scrollPercent }, set: setScroll)) {
                        ForEach([50, 75, 100, 125, 150, 200], id: \.self) { percent in Text("\(percent)%").tag(percent) }
                    }
                }
                if let engine = controls.engine {
                    if let session = transport.avoSession {
                        settingPicker(t("画质", "Display quality", language), selection: Binding(
                            get: { transport.windowQuality }, set: { session.setWindowQuality($0) }
                        )) {
                            Text(t("流畅", "Smooth", language)).tag(UInt8(0))
                            Text(t("清晰", "Sharp", language)).tag(UInt8(1))
                            Text(t("节能", "Power saving", language)).tag(UInt8(2))
                        }.disabled(!running || transport.windowQualityPending)
                    }
                    row(t("画面原始像素大小", "Original Pixel Size", language), "viewfinder") { engine.pixelPerfectAction?() }
                        .disabled(!running)
                }
                Divider()
                HStack {
                    let title = t("标题栏样式", "Title Bar Style", language)
                    Text(title)
                    Spacer(minLength: 4)
                    WbSegmentedControl(
                        label: title, selectedLabel: t("已选择", "Selected", language),
                        selection: Binding(get: { controls.native }, set: {
                            if $0 != controls.native { perform(controls.toggle) }
                        }),
                        options: [
                            .init(value: true, title: t("系统", "System", language), symbol: "macwindow"),
                            .init(value: false, title: t("悬浮", "Floating", language), symbol: "menubar.rectangle")
                        ], segmentHeight: 24, fontSize: 11, inset: 2
                    ).frame(width: 170).disabled(fullScreen)
                }
                if let reset = controls.resetStyle {
                    Button(controls.followsDefault ? t("此应用已跟随全局默认", "Using global default", language)
                           : t("此应用恢复跟随全局默认", "Use global default for this app", language)) { perform(reset) }
                        .disabled(controls.followsDefault || fullScreen).font(.caption)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                HStack {
                    let title = t("调试浮层", "Debug Overlay", language)
                    Text(title)
                    Spacer()
                    Toggle(title, isOn: Binding(
                        get: { controls.engine?.overlay ?? chrome.debugOverlay }, set: { _ in controls.debug() }
                    )).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
        }
    }

    private func row(_ label: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button { perform(action) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 22)
                Text(label)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.foregroundStyle(.primary).frame(minHeight: 28).contentShape(Rectangle())
        }
    }

    private var recordingControls: some View {
        let video = controls.videoRecording
        let paused = transport.scriptRecording == .paused
        return VStack(alignment: .leading, spacing: 8) {
            Text(controls.engine == nil ? t("录制应用画面", "App video", language) : t("录制引擎画面", "Engine video", language)).font(.caption).foregroundStyle(.secondary)
            row(video.label, video.symbol, video.action).disabled(!video.enabled)
            Divider()
            Text(t("操作录制", "Operation Recording", language)).font(.caption).foregroundStyle(.secondary)
            if transport.scriptRecording == .idle {
                row(t("开始操作录制", "Start Operation Recording", language), "record.circle", controls.scriptRecord)
                    .disabled(controls.inputLocked)
            } else {
                HStack {
                    Button(paused ? t("继续", "Resume", language) : t("暂停", "Pause", language),
                           systemImage: paused ? "play" : "pause") {
                        if paused { transport.scriptRecordResume() } else { transport.scriptRecordPause() }
                    }
                    Spacer()
                    Button(transport.scriptRecordFinishing ? t("正在保存…", "Saving…", language) : t("停止并保存", "Stop and Save", language),
                           systemImage: "stop.circle") { perform(controls.scriptStop) }
                }.buttonStyle(.bordered).disabled(transport.scriptRecordFinishing)
            }
            row(t("管理操作录制", "Manage Operation Recordings", language), "list.bullet", controls.scripts)
        }
    }
}

private struct AvoAppRecordingStatus: View {
    let controls: AvoAppWindowControls
    @ObservedObject var chrome: AvoAppChromeState
    @ObservedObject var transport: PlayerTransport
    let host: CenterModel?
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
            if let host { AvoAppFeedback(model: host) }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func recordingRow<Actions: View>(_ title: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "record.circle").foregroundStyle(WbColor.negative).accessibilityHidden(true)
            Text(title).lineLimit(1)
            actions().fixedSize()
        }
        .font(.system(size: 11, weight: .medium))
        .buttonStyle(WbPillButtonStyle()).controlSize(.mini)
        .padding(.horizontal, 7).padding(.vertical, 4)
        .modifier(PlayerCanvasGlassSurface(cornerRadius: 8))
    }
}

private struct AvoAppFeedback: View {
    @ObservedObject var model: CenterModel

    var body: some View {
        if let progress = model.appInstallation {
            InstallationStatusView(status: progress).frame(maxWidth: 340)
        } else if let toast = model.toast {
            ToastOverlay(toast: toast, action: model.toastAction) { model.dismissToast() }
                .frame(maxWidth: 340)
        }
    }
}

private struct AvoAppToolSidebar: View {
    let controls: AvoAppWindowControls
    @ObservedObject var transport: PlayerTransport
    @ObservedObject var chrome: AvoAppChromeState
    let key: (Int) -> Void

    var body: some View {
        PlayerToolsSidebar(groups: sidebarTools) { overflow in
            AppPanelButton(controls: controls, chrome: chrome, transport: transport,
                           compact: chrome.compactControls, overflow: overflow)
        }
    }

    private var sidebarTools: [[PlayerSidebarTool]] {
        let language = transport.language
        return [
            [
                PlayerSidebarTool(symbol: WbIcon.power, label: t("引擎电源键", "Engine Power Button", language), enabled: !controls.inputLocked) { key(26) },
                PlayerSidebarTool(symbol: WbIcon.rotateRight, label: t("旋转窗口", "Rotate Window", language),
                                  enabled: !chrome.rotating && !controls.inputLocked, action: controls.rotate),
            ],
            [
                PlayerSidebarTool(symbol: WbIcon.camera, label: t("截图", "Screenshot", language), action: controls.screenshot),
                PlayerSidebarTool(symbol: WbIcon.installAPK, label: t("安装应用…", "Install Apps…", language), action: controls.install),
                PlayerSidebarTool(symbol: WbIcon.folder, label: t("发送文件", "Send File", language), action: controls.send),
                PlayerSidebarTool(symbol: "gamecontroller", label: t("游戏手柄", "Game Controllers", language), gamepad: transport),
            ],
        ]
    }
}
