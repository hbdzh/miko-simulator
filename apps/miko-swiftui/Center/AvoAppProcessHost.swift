// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

enum AvoAppHostNotification {
    static let report = Notification.Name("ly.miko.Miko.app-host.report")
    static let state = Notification.Name("ly.miko.Miko.app-host.state")
    static let arrange = Notification.Name("ly.miko.Miko.app-host.arrange")
    static let closeBlocked = Notification.Name("ly.miko.Miko.app-host.close-blocked")
    static let activate = Notification.Name("ly.miko.Miko.app-host.activate")
    static let badge = Notification.Name("ly.miko.Miko.app-host.badge")
    static let ready = Notification.Name("ly.miko.Miko.app-host.ready")
    static let closed = Notification.Name("ly.miko.Miko.app-host.closed")
    static let close = Notification.Name("ly.miko.Miko.app-host.close")
    static let consoleAction = Notification.Name("ly.miko.Miko.app-host.console-action")

    static let openMappingArgument = "--miko-app-open-mapping"

    static func digest(home: String, device: String, package: String) -> String {
        let payload = Data("\(home)\n\(device)\n\(package)".utf8)
        return SHA256.hash(data: payload).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    static func resolveHomeKey() -> String {
        if let env = ProcessInfo.processInfo.environment["MIKO_HOME"], !env.isEmpty {
            return env
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/miko").path
    }
}

enum AvoAppHostBundle {
    static func build(root: URL, home: String, envHome: String, device: String, app: AndroidApp, hostBundle: URL, executable: URL, icon: Data?) throws -> URL {
        let id = AvoAppHostNotification.digest(home: home, device: device, package: app.package)
        let bundleID = "ly.miko.Miko.app.\(id)"
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = root.appendingPathComponent("\(id).app", isDirectory: true)
        let attrs = try files.attributesOfItem(atPath: executable.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let stamp = "\(size):\(Int64(mtime.rounded()))"
        let iconHash = icon.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""

        let helpersDir = root.appendingPathComponent(".helpers", isDirectory: true)
        try? stageHelpers(into: helpersDir, hostBundle: hostBundle, stamp: stamp)

        let existingPlist = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        let existingExec = bundle.appendingPathComponent("Contents/MacOS/Miko")
        if existingPlist?["MikoAppHostBinaryStamp"] as? String == stamp,
           existingPlist?["MikoAppHostBundle"] as? String == hostBundle.path,
           existingPlist?["MikoAppHostHome"] as? String == home,
           existingPlist?["MikoAppHostEnvHome"] as? String == envHome,
           existingPlist?["MikoAppHostSchema"] as? Int == 5,
           existingPlist?["MikoAppHostDevice"] as? String == device,
           existingPlist?["MikoAppHostPackage"] as? String == app.package,
           existingPlist?["CFBundleDisplayName"] as? String == app.name,
           existingPlist?["MikoAppHostIconHash"] as? String == iconHash,
           files.isExecutableFile(atPath: existingExec.path) {
            return bundle
        }

        let staging = root.appendingPathComponent(".\(UUID().uuidString).app", isDirectory: true)
        return try buildAdHocBundle(
            staging: staging,
            destination: bundle,
            bundleID: bundleID,
            name: app.name,
            executable: executable,
            icon: icon,
            extraPlist: [
                "MikoAppHostDevice": device,
                "MikoAppHostPackage": app.package,
                "MikoAppHostHome": home,
                "MikoAppHostEnvHome": envHome,
                "MikoAppHostSchema": 5,
                "MikoAppHostBundle": hostBundle.path,
                "MikoAppHostBinaryStamp": stamp,
                "MikoAppHostIconHash": iconHash,
            ]
        )
    }

    private static func stageHelpers(into directory: URL, hostBundle: URL, stamp: String) throws {
        let files = FileManager.default
        let sourceHelpers = hostBundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
        let bridgeSrc = sourceHelpers.appendingPathComponent("miko-center-bridge")
        let daemonSrc = sourceHelpers.appendingPathComponent("miko")
        guard files.isExecutableFile(atPath: bridgeSrc.path),
              files.isExecutableFile(atPath: daemonSrc.path) else { return }
        let bridgeDest = directory.appendingPathComponent("miko-center-bridge")
        let daemonDest = directory.appendingPathComponent("miko")
        let stampFile = directory.appendingPathComponent(".stamp")
        if (try? String(contentsOf: stampFile, encoding: .utf8)) == stamp,
           files.isExecutableFile(atPath: bridgeDest.path),
           files.isExecutableFile(atPath: daemonDest.path) {
            return
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        for (src, dest) in [(bridgeSrc, bridgeDest), (daemonSrc, daemonDest)] {
            let tmp = directory.appendingPathComponent(".\(dest.lastPathComponent).\(UUID().uuidString)")
            try files.copyItem(at: src, to: tmp)
            if files.fileExists(atPath: dest.path) { try files.removeItem(at: dest) }
            try files.moveItem(at: tmp, to: dest)
        }
        try stamp.write(to: stampFile, atomically: true, encoding: .utf8)
    }

    static func buildAdHocBundle(
        staging: URL,
        destination: URL,
        bundleID: String,
        name: String,
        executable: URL,
        icon: Data?,
        extraPlist: [String: Any]
    ) throws -> URL {
        let files = FileManager.default
        let contents = staging.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        do {
            try files.createDirectory(at: macOS, withIntermediateDirectories: true)
            try files.createDirectory(at: resources, withIntermediateDirectories: true)
            try files.copyItem(at: executable, to: macOS.appendingPathComponent("Miko"))
            var plist: [String: Any] = [
                "CFBundlePackageType": "APPL",
                "CFBundleIdentifier": bundleID,
                "CFBundleExecutable": "Miko",
                "CFBundleName": name,
                "CFBundleDisplayName": name,
                "CFBundleIconFile": "AppIcon.icns",
                "NSHighResolutionCapable": true,
            ]
            // Standalone toolbox actions request access in the app host process.
            if let path = extraPlist["MikoAppHostBundle"] as? String, let host = Bundle(path: path) {
                for key in ["NSCameraUsageDescription", "NSMicrophoneUsageDescription"] {
                    plist[key] = host.object(forInfoDictionaryKey: key)
                }
            }
            for (k, v) in extraPlist { plist[k] = v }
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            let iconData = icon.flatMap(Self.dockIconData(from:)) ?? icon
            if let iconData, let image = NSBitmapImageRep(data: iconData)?.cgImage,
               let cgDest = CGImageDestinationCreateWithURL(resources.appendingPathComponent("AppIcon.icns") as CFURL,
                                                            UTType.icns.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(cgDest, image, nil)
                CGImageDestinationFinalize(cgDest)
            }
            if let iconData, let png = NSBitmapImageRep(data: iconData)?.representation(using: .png, properties: [:]) {
                try png.write(to: resources.appendingPathComponent("AppIcon.png"))
            }
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", "--identifier", bundleID, staging.path]
            try sign.run()
            sign.waitUntilExit()
            guard sign.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
            try files.moveItem(at: staging, to: destination)
            return destination
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    private static func dockIconData(from data: Data) -> Data? {
        guard let rep = NSBitmapImageRep(data: data), let source = rep.cgImage else { return nil }
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        guard width > 0, height > 0, source.width > 0, source.height > 0 else { return nil }
        let stepX = max(1, width / 128)
        let stepY = max(1, height / 128)
        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1
        for y in stride(from: 0, to: height, by: stepY) {
            for x in stride(from: 0, to: width, by: stepX) {
                if (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        let trimmed: CGImage
        if maxX >= minX, maxY >= minY {
            let sx = CGFloat(source.width) / CGFloat(width)
            let sy = CGFloat(source.height) / CGFloat(height)
            let cropRect = CGRect(
                x: floor(CGFloat(minX) * sx),
                y: floor(CGFloat(minY) * sy),
                width: ceil(CGFloat(min(width, maxX + stepX) - minX) * sx),
                height: ceil(CGFloat(min(height, maxY + stepY) - minY) * sy)
            ).intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
            trimmed = cropRect.isEmpty ? source : (source.cropping(to: cropRect) ?? source)
        } else {
            trimmed = source
        }
        let canvas = 512
        let bodyRect = CGRect(x: 50, y: 50, width: 412, height: 412)
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: canvas, height: canvas)
        layer.backgroundColor = NSColor.clear.cgColor
        let shadowLayer = CALayer()
        shadowLayer.frame = layer.bounds
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.25
        shadowLayer.shadowOffset = CGSize(width: 0, height: -5)
        shadowLayer.shadowRadius = 8
        let iconLayer = CALayer()
        iconLayer.frame = bodyRect
        iconLayer.contents = trimmed
        iconLayer.contentsGravity = .resizeAspectFill
        iconLayer.cornerRadius = 92.5
        iconLayer.cornerCurve = .continuous
        iconLayer.masksToBounds = true
        shadowLayer.addSublayer(iconLayer)
        layer.addSublayer(shadowLayer)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: canvas, pixelsHigh: canvas,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext else { return nil }
        layer.render(in: ctx)
        return bitmap.representation(using: .png, properties: [:])
    }
}

private final class AvoAppHostLock {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    static func acquire(home: String, digest: String) -> AvoAppHostLock? {
        let directory = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("app-windows", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(".host-\(digest).lock").path
        let fd = Darwin.open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return AvoAppHostLock(fd: -1) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }
        _ = ftruncate(fd, 0)
        let pid = "\(getpid())\n"
        _ = pid.withCString { write(fd, $0, strlen($0)) }
        _ = fsync(fd)
        return AvoAppHostLock(fd: fd)
    }

    func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }
}

enum AvoAppHostRunner {
    static func runIfNeeded() {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let device = info["MikoAppHostDevice"] as? String,
              let package = info["MikoAppHostPackage"] as? String,
              let home = info["MikoAppHostHome"] as? String else { return }

        let fallbackLanguage = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? 1 : 0
        let args = Array(CommandLine.arguments.dropFirst())
        let openMapping = args.contains(AvoAppHostNotification.openMappingArgument)
        let digest = AvoAppHostNotification.digest(home: home, device: device, package: package)

        guard let lock = AvoAppHostLock.acquire(home: home, digest: digest) else {
            DistributedNotificationCenter.default().postNotificationName(
                AvoAppHostNotification.activate, object: digest,
                userInfo: ["openMapping": openMapping], deliverImmediately: true)
            Thread.sleep(forTimeInterval: 0.2)
            exit(0)
        }

        let files = FileManager.default
        let localHelpers = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("app-windows/.helpers", isDirectory: true)
        let localBridge = localHelpers.appendingPathComponent("miko-center-bridge")
        let localDaemon = localHelpers.appendingPathComponent("miko")

        let hostBundle: URL
        let centerBridge: URL
        let daemon: URL
        if files.isExecutableFile(atPath: localBridge.path), files.isExecutableFile(atPath: localDaemon.path) {
            centerBridge = localBridge
            daemon = localDaemon
            hostBundle = (info["MikoAppHostBundle"] as? String).map { URL(fileURLWithPath: $0) } ?? Bundle.main.bundleURL
        } else {
            let resolvedHost: URL? = {
                if let path = info["MikoAppHostBundle"] as? String, files.fileExists(atPath: path) {
                    return URL(fileURLWithPath: path)
                }
                return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "ly.miko.Miko")
                    ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "local.miko.swiftui.center")
            }()
            guard let resolvedHost else {
                let alert = NSAlert()
                alert.messageText = t("找不到 miko 模拟器", "miko simulator Not Found", fallbackLanguage)
                alert.informativeText = t("请确保 miko simulator.app 位于安装目录后重试。", "Ensure miko simulator.app is installed and try again.", fallbackLanguage)
                alert.runModal()
                lock.release()
                exit(1)
            }
            let helpers = resolvedHost.appendingPathComponent("Contents/Helpers", isDirectory: true)
            let bridgeURL = helpers.appendingPathComponent("miko-center-bridge")
            let daemonURL = helpers.appendingPathComponent("miko")
            guard files.isExecutableFile(atPath: bridgeURL.path),
                  files.isExecutableFile(atPath: daemonURL.path) else {
                let alert = NSAlert()
                alert.messageText = t("无法启动应用窗口", "Unable to Launch App Window", fallbackLanguage)
                alert.informativeText = t("miko 模拟器缺少必要的后台组件。", "miko simulator is missing required helper components.", fallbackLanguage)
                alert.runModal()
                lock.release()
                exit(1)
            }
            hostBundle = resolvedHost
            centerBridge = bridgeURL
            daemon = daemonURL
        }

        let envHome = (info["MikoAppHostEnvHome"] as? String) ?? ""
        if !envHome.isEmpty {
            setenv("MIKO_HOME", envHome, 1)
        } else {
            unsetenv("MIKO_HOME")
        }
        if ProcessInfo.processInfo.environment["MIKO_DAEMON_BIN"] == nil {
            setenv("MIKO_DAEMON_BIN", daemon.path, 1)
        }

        let appName = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? package
        let delegate = AvoAppHostDelegate(
            device: device,
            package: package,
            appName: appName,
            home: home,
            envHome: envHome,
            hostBundle: hostBundle,
            bridgePath: centerBridge.path,
            digest: digest,
            lock: lock,
            openMappingOnLaunch: openMapping
        )
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "png").flatMap(NSImage.init(contentsOf:)) {
            app.applicationIconImage = icon
        }
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }
}

private final class AvoAppHostDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let device: String
    private let package: String
    private var appName: String
    private let home: String
    private let envHome: String
    private let hostBundle: URL
    private let bridgePath: String
    private let digest: String
    private let lock: AvoAppHostLock
    private var openMappingOnLaunch: Bool

    private var model: CenterModel?
    private var window: AvoAppWindow?
    private var launchStarted = false
    private var subscriptions = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    private var terminating = false
    private var closing = false
    private var reopenRequested = false
    private var displayCloseCompleted = false
    private var pendingTerminateReply: (() -> Void)?
    private var pendingCloseTerminate: (() -> Void)?
    private var closeTimeoutTimer: Timer?

    init(device: String, package: String, appName: String, home: String, envHome: String, hostBundle: URL,
         bridgePath: String, digest: String, lock: AvoAppHostLock, openMappingOnLaunch: Bool) {
        self.device = device
        self.package = package
        self.appName = appName
        self.home = home
        self.envHome = envHome
        self.hostBundle = hostBundle
        self.bridgePath = bridgePath
        self.digest = digest
        self.lock = lock
        self.openMappingOnLaunch = openMappingOnLaunch
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            // Each standalone app has a separate bundle ID, but title bar preferences belong to the center.
            let defaults = Bundle(url: hostBundle)?.bundleIdentifier.flatMap { UserDefaults(suiteName: $0) }
            let model = try CenterModel(center: bridgePath, bridge: "", isAppHost: true, titlebarDefaults: defaults ?? .standard)
            self.model = model
            model.requestHostRestart = { [weak self] target in self?.forwardConsoleAction("restart", target: target) }
            installMenuBar(language: model.language)
            model.$language.removeDuplicates().sink { [weak self] lang in
                self?.installMenuBar(language: lang)
            }.store(in: &subscriptions)
            model.$appearance.removeDuplicates().sink { mode in
                NSApp.appearance = CenterModel.appearanceOverride(for: mode)
            }.store(in: &subscriptions)
            model.$deviceListLoaded.sink { [weak self] loaded in
                guard let self, loaded, !self.launchStarted else { return }
                self.launchStarted = true
                self.startAppWindow()
            }.store(in: &subscriptions)
            model.$deviceListError.compactMap { $0 }.sink { [weak self] error in
                guard let self, !self.launchStarted else { return }
                self.launchStarted = true
                self.presentFatalError(error)
            }.store(in: &subscriptions)

            let center = DistributedNotificationCenter.default()
            observers.append(center.addObserver(forName: AvoAppHostNotification.activate, object: digest, queue: .main) { [weak self] note in
                guard let self else { return }
                let map = note.userInfo?["openMapping"] as? Bool == true
                if let window = self.window {
                    window.focus()
                    if map { window.openMapping() }
                } else if self.closing, !self.terminating {
                    self.reopenRequested = true
                    if map { self.openMappingOnLaunch = true }
                } else if map {
                    self.openMappingOnLaunch = true
                }
            })
            observers.append(center.addObserver(forName: AvoAppHostNotification.badge, object: digest, queue: .main) { note in
                let count = note.userInfo?["count"] as? Int ?? 0
                NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
            })
            observers.append(center.addObserver(forName: AvoAppHostNotification.report, object: home, queue: .main) { [weak self] _ in
                self?.reportWindow()
            })
            observers.append(center.addObserver(forName: AvoAppHostNotification.arrange, object: digest, queue: .main) { [weak self] note in
                guard let win = self?.window, win.gridLayoutSpec != nil,
                      let value = note.userInfo?["frame"] as? String else { return }
                let frame = NSRectFromString(value)
                guard !frame.isEmpty, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) else { return }
                if win.window.isMiniaturized { win.window.deminiaturize(nil) }
                win.window.setFrame(frame, display: true)
            })
            observers.append(center.addObserver(forName: AvoAppHostNotification.close, object: home, queue: .main) { [weak self] note in
                guard let self else { return }
                let targetDevice = note.userInfo?["device"] as? String
                guard targetDevice == nil || targetDevice == self.device else { return }
                if let targets = note.userInfo?["devices"] as? [String], !targets.contains(self.device) { return }
                if let win = self.window, !win.needsAttentionBeforeStop {
                    win.window.performClose(nil)
                    if self.window == nil { return }
                }
                self.window?.focus()
                center.postNotificationName(AvoAppHostNotification.closeBlocked, object: self.home,
                    userInfo: ["device": self.device, "package": self.package], deliverImmediately: true)
                self.model?.showError(self.model?.text("请先完成录制或保存修改，再重试。", "Finish recording or save changes, then retry.") ?? "")
            })
        } catch {
            let lang = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? 1 : 0
            let alert = NSAlert()
            alert.messageText = t("无法连接后台服务", "Could Not Connect to Background Service", lang)
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    private func startAppWindow() {
        guard let model else { return }
        guard let deviceEntry = model.devices.first(where: { $0.id == device }) else {
            presentFatalError(model.text("找不到此应用对应的引擎。", "The engine for this app could not be found."))
            return
        }
        if deviceEntry.running {
            openDisplayOnRunningDevice()
        } else {
            model.start(device, batchCompletion: { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    self.openDisplayOnRunningDevice()
                case .failure(let error):
                    self.presentFatalError(model.readable(error))
                }
            })
        }
    }

    private func openDisplayOnRunningDevice() {
        guard let model else { return }
        let fallbackIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "png")?.path
        let initialApp = model.lastInstalledApps[device]?.first(where: { $0.package == package })
            ?? AndroidApp(package: package, name: appName, icon: fallbackIcon)
        model.call("avo.app_window_open", ["device": device, "package": package]) { [weak self] result in
            guard let self, let model = self.model else { return }
            do {
                let display = try model.decode(result.get(), as: AvoAppDisplay.self)
                let win: AvoAppWindow
                do {
                    win = try AvoAppWindow(
                        app: initialApp,
                        display: display,
                        device: self.device,
                        model: model,
                        standaloneHost: true,
                        onConsoleAction: { [weak self] action in self?.forwardConsoleAction(action) }
                    )
                } catch {
                    model.call("avo.app_window_close", display.target) { _ in }
                    throw error
                }
                self.window = win
                model.avoAppWindows.hostedWindow = win
                self.closing = false
                self.reopenRequested = false
                self.displayCloseCompleted = false
                win.onDisplayClosed = { [weak self] in
                    guard let self else { return }
                    self.displayCloseCompleted = true
                    self.closeTimeoutTimer?.invalidate()
                    self.closeTimeoutTimer = nil
                    if self.reopenRequested, !self.terminating {
                        self.reopenRequested = false
                        self.closing = false
                        self.pendingCloseTerminate = nil
                        self.openDisplayOnRunningDevice()
                        return
                    }
                    if let finish = self.pendingCloseTerminate {
                        self.pendingCloseTerminate = nil
                        finish()
                    }
                    if let reply = self.pendingTerminateReply {
                        self.pendingTerminateReply = nil
                        reply()
                    }
                }
                win.onClose = { [weak self] in
                    guard let self else { return }
                    self.model?.avoAppWindows.hostedWindow = nil
                    self.window = nil
                    self.closing = true
                    DistributedNotificationCenter.default().postNotificationName(
                        AvoAppHostNotification.closed, object: self.home,
                        userInfo: ["device": self.device, "package": self.package], deliverImmediately: true)
                    if !self.terminating {
                        let terminateApp = { [weak self] in
                            self?.closeTimeoutTimer?.invalidate()
                            self?.closeTimeoutTimer = nil
                            self?.pendingCloseTerminate = nil
                            RunLoop.main.perform { NSApp.terminate(nil) }
                        }
                        if self.displayCloseCompleted {
                            terminateApp()
                        } else {
                            self.pendingCloseTerminate = terminateApp
                            self.closeTimeoutTimer?.invalidate()
                            self.closeTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { _ in
                                terminateApp()
                            }
                        }
                    }
                }
                win.onStateChange = { [weak self] in self?.reportWindow() }
                self.reportWindow()
                win.focus()
                if self.openMappingOnLaunch {
                    self.openMappingOnLaunch = false
                    win.openMapping()
                }
                DistributedNotificationCenter.default().postNotificationName(
                    AvoAppHostNotification.ready, object: self.home,
                    userInfo: ["device": self.device, "package": self.package, "pid": Int(ProcessInfo.processInfo.processIdentifier)],
                    deliverImmediately: true)
            } catch {
                self.presentFatalError(model.readable(error))
            }
        }
    }

    private func reportWindow() {
        guard let win = window else { return }
        var info: [String: Any] = ["device": device, "package": package, "name": appName,
            "pid": Int(ProcessInfo.processInfo.processIdentifier), "recording": win.recordingVideo, "scriptBusy": win.scriptBusy]
        if let spec = win.gridLayoutSpec, let screen = win.window.screen ?? NSScreen.main {
            info["screen"] = NSStringFromRect(screen.frame)
            info["layout"] = [spec.aspect, spec.side, spec.decorations, spec.minimumHeight].map { Double($0) }
        }
        DistributedNotificationCenter.default().postNotificationName(AvoAppHostNotification.state,
            object: home, userInfo: info, deliverImmediately: true)
    }

    private func forwardConsoleAction(_ action: String, target: String? = nil) {
        let iconPath = Bundle.main.url(forResource: "AppIcon", withExtension: "png")?.path ?? ""
        let info = ["action": action, "device": target ?? device, "package": package, "name": appName, "icon": iconPath]
        let home = self.home
        func sendAction() {
            DistributedNotificationCenter.default().postNotificationName(
                AvoAppHostNotification.consoleAction, object: home, userInfo: info, deliverImmediately: true)
        }
        if let identifier = Bundle(url: hostBundle)?.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: { $0.isFinishedLaunching }) {
            sendAction()
        } else {
            let config = NSWorkspace.OpenConfiguration()
            var environment: [String: String] = [:]
            if !envHome.isEmpty { environment["MIKO_HOME"] = envHome }
            config.activates = false
            environment["MIKO_BACKGROUND_LAUNCH"] = "1"
            config.environment = environment
            NSWorkspace.shared.openApplication(at: hostBundle, configuration: config) { [weak self] _, error in
                DispatchQueue.main.async {
                    if let error { self?.model?.showError(error) }
                    else { sendAction() }
                }
            }
        }
    }

    private func presentFatalError(_ message: String) {
        DistributedNotificationCenter.default().postNotificationName(
            AvoAppHostNotification.closed, object: home,
            userInfo: ["device": device, "package": package], deliverImmediately: true)
        guard let model else { NSApp.terminate(nil); return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = model.text("无法打开 \(appName)", "Could Not Open \(appName)")
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.focus()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        var replied = false
        let finishReply = { [weak self] in
            guard !replied else { return }
            replied = true
            self?.closeTimeoutTimer?.invalidate()
            self?.closeTimeoutTimer = nil
            self?.pendingTerminateReply = nil
            self?.pendingCloseTerminate = nil
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        if let window {
            terminating = true
            if !window.windowShouldClose(window.window) {
                terminating = false
                return .terminateCancel
            }
            pendingTerminateReply = finishReply
            closeTimeoutTimer?.invalidate()
            closeTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { _ in
                finishReply()
            }
            window.window.close()
            if displayCloseCompleted {
                finishReply()
                return .terminateNow
            }
            return .terminateLater
        }
        if !displayCloseCompleted, pendingCloseTerminate != nil, model != nil {
            pendingTerminateReply = finishReply
            closeTimeoutTimer?.invalidate()
            closeTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { _ in
                finishReply()
            }
            return .terminateLater
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        for observer in observers { DistributedNotificationCenter.default().removeObserver(observer) }
        observers.removeAll()
        DistributedNotificationCenter.default().postNotificationName(
            AvoAppHostNotification.closed, object: home,
            userInfo: ["device": device, "package": package], deliverImmediately: true)
        model?.close()
        lock.release()
    }

    // MARK: - Standalone App Menu Bar

    private func installMenuBar(language: Int) {
        let mainMenu = NSMenu()
        let appMenu = NSMenu(title: appName)
        appMenu.addItem(withTitle: t("关于 \(appName)", "About \(appName)", language),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "").target = NSApp
        appMenu.addItem(.separator())
        let hideItem = appMenu.addItem(withTitle: t("隐藏 \(appName)", "Hide \(appName)", language),
                                       action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hideItem.target = NSApp
        let hideOthers = appMenu.addItem(withTitle: t("隐藏其他", "Hide Others", language),
                                         action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        hideOthers.target = NSApp
        appMenu.addItem(withTitle: t("显示全部", "Show All", language),
                        action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "").target = NSApp
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: t("退出 \(appName)", "Quit \(appName)", language),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        let appItem = NSMenuItem(title: appName, action: nil, keyEquivalent: "")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editMenu = NSMenu(title: t("编辑", "Edit", language))
        editMenu.addItem(withTitle: t("撤销", "Undo", language), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: t("重做", "Redo", language), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: t("剪切", "Cut", language), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: t("拷贝", "Copy", language), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: t("粘贴", "Paste", language), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: t("全选", "Select All", language), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(title: t("编辑", "Edit", language), action: nil, keyEquivalent: "")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let viewMenu = NSMenu(title: t("显示", "View", language))
        let toggleControls = viewMenu.addItem(withTitle: t("播放器控制条", "Player Controls", language),
                                              action: #selector(menuToggleControls), keyEquivalent: "\\")
        toggleControls.target = self
        let toggleSidebar = viewMenu.addItem(withTitle: t("显示/隐藏侧边栏", "Show/Hide Sidebar", language),
                                             action: #selector(menuToggleSidebar), keyEquivalent: "")
        toggleSidebar.target = self
        viewMenu.addItem(.separator())
        let fullScreen = viewMenu.addItem(withTitle: t("进入全屏", "Enter Full Screen", language),
                                          action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        let viewItem = NSMenuItem(title: t("显示", "View", language), action: nil, keyEquivalent: "")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let windowMenu = NSMenu(title: t("窗口", "Window", language))
        windowMenu.addItem(withTitle: t("最小化", "Minimize", language), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: t("缩放", "Zoom", language), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: t("关闭窗口", "Close Window", language), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windowItem = NSMenuItem(title: t("窗口", "Window", language), action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let language = model?.language ?? 1
        switch menuItem.action {
        case #selector(menuToggleControls):
            let visible = window?.menuControlsVisible
            menuItem.title = visible == false ? t("显示控制条", "Show Controls", language) : t("隐藏控制条", "Hide Controls", language)
            return visible != nil
        case #selector(menuToggleSidebar):
            let visible = window?.menuSidebarVisible
            menuItem.title = visible == true ? t("隐藏侧边栏", "Hide Sidebar", language) : t("显示侧边栏", "Show Sidebar", language)
            return visible != nil
        default: return true
        }
    }

    @objc private func menuToggleControls() { window?.toggleControlsFromMenu() }
    @objc private func menuToggleSidebar() { window?.toggleSidebarFromMenu() }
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

    static func build(root: URL, app: AndroidApp, token: String, pid: Int32, executable: URL, icon: Data?) throws -> URL {
        guard let id = UUID(uuidString: token) else { throw CocoaError(.fileWriteInvalidFileName) }
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = root.appendingPathComponent("\(id.uuidString).app", isDirectory: true)
        let staging = root.appendingPathComponent(".\(UUID().uuidString).app", isDirectory: true)
        return try AvoAppHostBundle.buildAdHocBundle(
            staging: staging,
            destination: bundle,
            bundleID: "ly.miko.Miko.app-window.\(id.uuidString.lowercased())",
            name: app.name,
            executable: executable,
            icon: icon,
            extraPlist: ["MikoAppWindow": token, "MikoAppParent": Int(pid)]
        )
    }
}
