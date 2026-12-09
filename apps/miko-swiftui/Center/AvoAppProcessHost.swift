// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum AvoAppHostNotification {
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

        let existingPlist = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        let existingExec = bundle.appendingPathComponent("Contents/MacOS/Miko")
        if existingPlist?["MikoAppHostBinaryStamp"] as? String == stamp,
           existingPlist?["MikoAppHostBundle"] as? String == hostBundle.path,
           existingPlist?["MikoAppHostHome"] as? String == home,
           existingPlist?["MikoAppHostEnvHome"] as? String == envHome,
           existingPlist?["MikoAppHostSchema"] as? Int == 2,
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
                "MikoAppHostSchema": 2,
                "MikoAppHostBundle": hostBundle.path,
                "MikoAppHostBinaryStamp": stamp,
                "MikoAppHostIconHash": iconHash,
            ]
        )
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
            for (k, v) in extraPlist { plist[k] = v }
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            if let icon, let image = NSBitmapImageRep(data: icon)?.cgImage,
               let cgDest = CGImageDestinationCreateWithURL(resources.appendingPathComponent("AppIcon.icns") as CFURL,
                                                            UTType.icns.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(cgDest, image, nil)
                CGImageDestinationFinalize(cgDest)
            }
            if let icon, let png = NSBitmapImageRep(data: icon)?.representation(using: .png, properties: [:]) {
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
        let hostBundle: URL? = {
            if let path = info["MikoAppHostBundle"] as? String, files.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "ly.miko.Miko")
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "local.miko.swiftui.center")
        }()

        guard let hostBundle else {
            let alert = NSAlert()
            alert.messageText = t("找不到 miko 模拟器", "miko simulator Not Found", fallbackLanguage)
            alert.informativeText = t("请确保 miko simulator.app 位于安装目录后重试。", "Ensure miko simulator.app is installed and try again.", fallbackLanguage)
            alert.runModal()
            lock.release()
            exit(1)
        }

        let helpers = hostBundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
        let centerBridge = helpers.appendingPathComponent("miko-center-bridge")
        let daemon = helpers.appendingPathComponent("miko")
        guard files.isExecutableFile(atPath: centerBridge.path),
              files.isExecutableFile(atPath: daemon.path) else {
            let alert = NSAlert()
            alert.messageText = t("无法启动应用窗口", "Unable to Launch App Window", fallbackLanguage)
            alert.informativeText = t("miko 模拟器缺少必要的后台组件。", "miko simulator is missing required helper components.", fallbackLanguage)
            alert.runModal()
            lock.release()
            exit(1)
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

private final class AvoAppHostDelegate: NSObject, NSApplicationDelegate {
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
            let model = try CenterModel(center: bridgePath, bridge: "", isAppHost: true)
            self.model = model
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
                } else if map {
                    self.openMappingOnLaunch = true
                }
            })
            observers.append(center.addObserver(forName: AvoAppHostNotification.badge, object: digest, queue: .main) { note in
                let count = note.userInfo?["count"] as? Int ?? 0
                NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
            })
            observers.append(center.addObserver(forName: AvoAppHostNotification.close, object: home, queue: .main) { [weak self] note in
                guard let self else { return }
                let targetDevice = note.userInfo?["device"] as? String
                guard targetDevice == nil || targetDevice == self.device else { return }
                if let window = self.window {
                    window.window.performClose(nil)
                } else {
                    NSApp.terminate(nil)
                }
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
                let win = try AvoAppWindow(
                    app: initialApp,
                    display: display,
                    device: self.device,
                    model: model,
                    standaloneHost: true,
                    onConsoleAction: { [weak self] action in self?.forwardConsoleAction(action) }
                )
                self.window = win
                win.onClose = { [weak self] in
                    guard let self else { return }
                    self.window = nil
                    DistributedNotificationCenter.default().postNotificationName(
                        AvoAppHostNotification.closed, object: self.home,
                        userInfo: ["device": self.device, "package": self.package], deliverImmediately: true)
                    if !self.terminating {
                        DispatchQueue.main.async { NSApp.terminate(nil) }
                    }
                }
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

    private func forwardConsoleAction(_ action: String) {
        let iconPath = Bundle.main.url(forResource: "AppIcon", withExtension: "png")?.path ?? ""
        DistributedNotificationCenter.default().postNotificationName(
            AvoAppHostNotification.consoleAction, object: home,
            userInfo: [
                "action": action,
                "device": device,
                "package": package,
                "name": appName,
                "icon": iconPath,
            ],
            deliverImmediately: true
        )
        let runningHost = NSRunningApplication.runningApplications(withBundleIdentifier: "ly.miko.Miko").first
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: "local.miko.swiftui.center").first
        if let runningHost {
            runningHost.activate(options: [])
        } else {
            let config = NSWorkspace.OpenConfiguration()
            if !envHome.isEmpty { config.environment = ["MIKO_HOME": envHome] }
            NSWorkspace.shared.openApplication(at: hostBundle, configuration: config) { _, _ in }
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
        guard let window else { return .terminateNow }
        terminating = true
        if !window.windowShouldClose(window.window) {
            terminating = false
            return .terminateCancel
        }
        var replied = false
        let finishReply = {
            guard !replied else { return }
            replied = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        window.onDisplayClosed = finishReply
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: finishReply)
        window.window.close()
        return .terminateLater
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
        appMenu.addItem(withTitle: t("打开应用中心", "Open App Center", language),
                        action: #selector(menuOpenCenter), keyEquivalent: "0").target = self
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

    @objc private func menuOpenCenter() { forwardConsoleAction("center") }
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
