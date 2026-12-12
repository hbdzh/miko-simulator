// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import Foundation
import Combine
import UniformTypeIdentifiers

final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var model: CenterModel?
    var window: NSWindow?
    /// App-wide key monitor: the center's shortcuts (⌘K, ⌘N, ⌘,, ⌘R, /, Esc)
    /// work from any responder, while unclaimed keys and text editing pass through.
    private var shortcutMonitor: Any?
    /// Bounds the safe-quit wait: a daemon that stops answering must not leave
    /// the app stuck in "quitting" forever.
    private var quitWatchdog: DispatchWorkItem?
    /// One center per MIKO_HOME; a second launch activates this one.
    private var singleInstance: CenterSingleInstance?
    /// Distributed-notification handler for "another launch wants this window".
    private var activationObserver: NSObjectProtocol?
    private var appOpenObserver: NSObjectProtocol?
    private var consoleActionObserver: NSObjectProtocol?
    private var appOpenSubscriptions = Set<AnyCancellable>()
    private var appearanceSubscription: AnyCancellable?
    private var pendingApps: [(device: String, package: String)] = []
    private var pendingPackages: [URL] = []
    private var pendingConsoleActions: [(action: String, device: String, app: AndroidApp)] = []
    private var installingPackages = false
    /// Native menu bar + Dock menu.
    private var menuController: CenterMenuController?
    /// The Rust helpers shipped in a packaged app: this executable's `Contents/Helpers`.
    /// Returns nil when that layout is incomplete, so the caller prints the usage line.
    private static func helpersInBundle() -> String? {
        guard let executable = Bundle.main.executableURL ?? CommandLine.arguments.first.map({ URL(fileURLWithPath:$0) }) else { return nil }
        let helpers = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers")
        let center = helpers.appendingPathComponent("miko-center-bridge")
        let daemon = helpers.appendingPathComponent("miko")
        let files = FileManager.default
        guard files.isExecutableFile(atPath:center.path),
              files.isExecutableFile(atPath:daemon.path) else { return nil }
        // The daemon auto-start in miko-client already resolves Contents/Helpers/miko
        // next to the bridge; point it explicitly so the package never falls back to
        // a `miko` on PATH or a development build.
        if ProcessInfo.processInfo.environment["MIKO_DAEMON_BIN"] == nil { setenv("MIKO_DAEMON_BIN", daemon.path, 1) }
        return center.path
    }
    /// The data directory a plain (`MIKO_HOME` unset) launch resolves to: the same
    /// `~/Library/Application Support/miko` the CLI and daemon use.
    private static func standardDataDirectory() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/miko").path
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        let shortcut = args.count == 4 && args[1] == "--miko-open-app" ? (device: args[2], package: args[3]) : nil
        let usage = "usage: MIKO_HOME=<isolated-home> Center CENTER_BRIDGE\n       or launch the packaged app (its Contents/Helpers are found automatically)\n"
        // A packaged production app is launched without
        // arguments: leave MIKO_HOME unset so the bridge and daemon use the same
        // standard paths as the CLI (`~/Library/Application Support/miko` as the
        // data directory). Development builds pass two helper arguments and
        // keep requiring an explicit MIKO_HOME, so a stray target/ launch never
        // writes real data.
        let environmentHome = ProcessInfo.processInfo.environment["MIKO_HOME"]
            .flatMap { $0.isEmpty ? nil : $0 }
        if args.count != 1, shortcut == nil, environmentHome == nil {
            fputs(usage,stderr); NSApp.terminate(nil); return
        }
        let homeKey = environmentHome ?? Self.standardDataDirectory()
        // Single instance: take the per-data-directory lock before anything
        // spawns a bridge (or a daemon). A second launch only asks the running
        // center to show itself and exits, so it opens no window of its own.
        guard let instance = CenterSingleInstance.acquire(home: homeKey) else {
            if let shortcut {
                CenterSingleInstance.requestApp(home: homeKey, device: shortcut.device, package: shortcut.package)
            } else {
                if ProcessInfo.processInfo.environment["MIKO_BACKGROUND_LAUNCH"] != "1" { CenterSingleInstance.requestActivation(home: homeKey) }
            }
            fputs("miko center: already running for \(homeKey); activating it\n", stderr)
            Thread.sleep(forTimeInterval: 0.4)
            exit(0)
        }
        singleInstance = instance
        // The explicit two-path form used by run-center.sh keeps its behaviour;
        // without arguments the packaged app resolves the helpers inside its bundle.
        let paths: (center: String, bridge: String)?
        if args.count == 2 { paths = (args[1], "") }
        else if args.count == 3, ProcessInfo.processInfo.environment["MIKO_CENTER_FIXTURE"] != nil { paths = (args[1], args[2]) }
        else if (args.count == 1 || shortcut != nil), let helper = Self.helpersInBundle() { paths = (helper, "") }
        else { paths = nil }
        guard let paths else { fputs(usage,stderr); NSApp.terminate(nil); return }
        do {
            let model = try CenterModel(center:paths.center,bridge:paths.bridge); self.model = model
            appearanceSubscription = model.$appearance.removeDuplicates().sink { mode in
                NSApp.appearance = CenterModel.appearanceOverride(for: mode)
            }
            let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1024,height:650),styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
            // Keep the native resize limit consistent with CenterView's minimum layout.
            window.contentMinSize = NSSize(width:800,height:550)
            window.title = model.text("miko 模拟器 · 应用中心", "miko simulator · App Center")
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.installFrostedContent(NSHostingView(rootView:CenterView(model:model))); self.window = window
            menuController = CenterMenuController(model:model, presenter:self)
            menuController?.install()
            menuController?.installStatusItem()
            model.avoMacBridge.install()
            activationObserver = CenterSingleInstance.observeActivation(home: homeKey) { [weak self] in
                self?.activateApplicationOrShowCenter()
            }
            appOpenObserver = DistributedNotificationCenter.default().addObserver(forName: .centerAppOpenRequested, object: nil, queue: .main) { [weak self] note in
                guard note.userInfo?[CenterSingleInstance.homeKey] as? String == homeKey,
                      let device = note.userInfo?["device"] as? String,
                      let package = note.userInfo?["package"] as? String else { return }
                self?.queueApp(device: device, package: package)
            }
            consoleActionObserver = DistributedNotificationCenter.default().addObserver(
                forName: AvoAppHostNotification.consoleAction, object: homeKey, queue: .main
            ) { [weak self] note in
                guard let self, let info = note.userInfo,
                      let action = info["action"] as? String,
                      let device = info["device"] as? String,
                      let package = info["package"] as? String else { return }
                if action == "center" { self.showCenterWindow(); return }
                let name = info["name"] as? String ?? package
                let icon = (info["icon"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                self.pendingConsoleActions.append((action, device, AndroidApp(package: package, name: name, icon: icon)))
                self.openPendingConsoleActions()
            }
            model.$deviceListLoaded.combineLatest(model.$dataDirectory).sink { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.openPendingApps()
                    self?.installPendingPackages()
                    self?.openPendingConsoleActions()
                }
            }.store(in: &appOpenSubscriptions)
            window.center()
            if let shortcut {
                NSApp.setActivationPolicy(.accessory)
                queueApp(device: shortcut.device, package: shortcut.package)
            } else if ProcessInfo.processInfo.environment["MIKO_BACKGROUND_LAUNCH"] == "1" {
                NSApp.setActivationPolicy(.accessory)
            } else {
                window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps:true)
            }
            shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                // Only the center window's plain keys (", Esc, palette arrows).
                // Command shortcuts belong to the menu key equivalents, and
                // player/tool windows keep their own shortcuts.
                guard let self, let model = self.model else { return event }
                if event.type == .leftMouseDown, let window = event.window {
                    let point = window.convertPoint(toScreen: event.locationInWindow)
                    var parent = window
                    if !window.frame.contains(point), let owner = window.sheetParent { parent = owner }
                    if parent.frame.contains(point), var sheet = parent.attachedSheet {
                        while let child = sheet.attachedSheet { sheet = child }
                        if !sheet.frame.contains(point), !(sheet is NSSavePanel),
                           let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                        timestamp: event.timestamp, windowNumber: sheet.windowNumber,
                                                        context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                        isARepeat: false, keyCode: 53) {
                            _ = sheet.performKeyEquivalent(with: escape)
                            return nil
                        }
                    }
                }
                if let engineWindow = model.engineManagementWindow?.window, event.window === engineWindow {
                    guard event.type == .keyDown, engineWindow.attachedSheet == nil, model.showingAllDevices, model.enginePage == nil,
                          event.charactersIgnoringModifiers == "/", event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                          !(engineWindow.firstResponder is NSTextView) else { return event }
                    model.engineSearchFocusRequest += 1
                    return nil
                }
                guard event.window === self.window || event.window == nil else { return event }
                if event.type != .keyDown { model.keyboardDevice = nil; return event }
                if event.modifierFlags.contains(.command) { return event }
                return model.handleShortcutEvent(event) ? nil : event
            }
        } catch { fputs("\(error)\n",stderr); NSApp.terminate(nil) }
    }
    private var shuttingDown = false
    func application(_ application: NSApplication, open urls: [URL]) {
        let packages = urls.filter { $0.isFileURL && PlayerDrop.isPackage($0) }
        guard !packages.isEmpty else { return }
        pendingPackages.append(contentsOf: packages)
        installPendingPackages()
    }

    private func openPendingConsoleActions() {
        guard let model, model.deviceListLoaded, model.dataDirectory != nil else { return }
        let actions = pendingConsoleActions
        pendingConsoleActions.removeAll()
        for (action, device, app) in actions {
            guard let engine = model.devices.first(where: { $0.id == device }) else {
                model.showError(model.text("找不到此应用对应的引擎。", "The engine for this app could not be found."))
                continue
            }
            switch action {
            case "sync":
                let installed = model.lastInstalledApps[device]?.first { $0.package == app.package }
                model.openSyncPanel(preselect: [device], app: installed ?? app)
            case "restart":
                let alert = NSAlert()
                let name = model.engineDisplayName(engine)
                alert.messageText = model.text("重启「\(name)」？", "Restart \(name)?")
                alert.informativeText = model.text("此引擎的所有应用窗口都将关闭。正在录制或有未保存修改时会取消重启。",
                                                   "All app windows on this engine will close. Recordings or unsaved changes cancel the restart.")
                alert.addButton(withTitle: model.text("取消", "Cancel"))
                alert.addButton(withTitle: model.text("重启引擎", "Restart Engine"))
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertSecondButtonReturn { model.restart(device) }
            case "tools": model.openAdvanced(device, name: model.engineDisplayName(engine))
            case "install", "send": model.chooseFile(device: device, apk: action == "install")
            default: break
            }
        }
    }

    private func installPendingPackages() {
        guard let model, model.deviceListLoaded, model.dataDirectory != nil, !installingPackages, !pendingPackages.isEmpty else { return }
        let packages = pendingPackages
        pendingPackages.removeAll()
        showCenterWindow()
        installingPackages = true
        model.installAppPackages(packages) { [weak self] in
            self?.installingPackages = false
            self?.installPendingPackages()
        }
    }
    private func queueApp(device: String, package: String) {
        model?.avoAppWindows.beginShortcutLaunch(device: device, package: package)
        pendingApps.append((device, package))
        openPendingApps()
    }

    private func openPendingApps() {
        guard let model, model.deviceListLoaded, model.dataDirectory != nil else { return }
        let requests = pendingApps
        pendingApps.removeAll()
        for request in requests {
            guard model.devices.contains(where: { $0.id == request.device }) else {
                model.avoAppWindows.endShortcutLaunch(device: request.device, package: request.package)
                showCenterWindow()
                model.showError(model.text("找不到快捷方式对应的引擎。", "The engine for this shortcut could not be found."))
                continue
            }
            if let app = model.lastInstalledApps[request.device]?.first(where: { $0.package == request.package }) {
                model.openSeparateAppWindow(app, device: request.device)
                continue
            }
            // A shortcut can be the first request after a catalog reset or a cold boot.
            model.start(request.device, batchCompletion: { result in
                if case .failure(let error) = result {
                    model.avoAppWindows.endShortcutLaunch(device: request.device, package: request.package)
                    model.showError(error)
                    return
                }
                model.call("app.list", ["device": request.device]) { result in
                    do {
                        let list = try model.decode(result.get(), as: AppList.self)
                        model.rememberApps(list.apps, device: request.device)
                        guard let app = list.apps.first(where: { $0.package == request.package }) else {
                            model.avoAppWindows.endShortcutLaunch(device: request.device, package: request.package)
                            model.showError(model.text("此引擎中找不到快捷方式对应的应用。", "The app for this shortcut was not found on this engine."))
                            return
                        }
                        model.openSeparateAppWindow(app, device: request.device)
                    } catch {
                        model.avoAppWindows.endShortcutLaunch(device: request.device, package: request.package)
                        model.showError(error)
                    }
                }
            })
        }
    }
    /// Keep the process in the menu bar after closing the center.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        sender.orderOut(nil)
        model?.syncActivationPolicy(closing: sender)
        return false
    }

    /// The main Dock icon activates existing workspace windows without reordering
    /// them (so Settings or secondary windows stay in front), or opens the center
    /// when no workspace window is currently visible.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        activateApplicationOrShowCenter()
        return false
    }

    func activateApplicationOrShowCenter() {
        if let model, model.hasVisibleCenterWorkspaceWindow {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let minimized = model?.miniaturizedCenterSecondaryWindow() {
            model?.presentWorkspaceWindow(minimized)
            return
        }
        showCenterWindow()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let active = notification.object as? NSWindow, active === window { model?.refreshRunningAppCatalogs() }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        menuController?.dockMenu()
    }
    /// Brings the center window forward, from the Dock, a menu action or a
    /// second launch; deminiaturizes it when needed.
    func showCenterWindow() {
        guard let window else { return }
        NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard !shuttingDown else { return .terminateLater }
        if let reason = model.quitWorkBlockReason {
            showCenterWindow()
            model.presentQuitBlocker()
            model.showError(reason)
            return .terminateCancel
        }
        if model.avoAppWindows.waitForAppWindows(resume: { NSApp.terminate(nil) }) { return .terminateCancel }
        model.closePlayers()
        // Do not block silently: show the task list with the concrete reason
        // (recording, open windows, running jobs, in-flight operations) so the
        // user can cancel the work or wait for it right there.
        if let reason = model.quitBlockReason {
            showCenterWindow()
            model.presentQuitBlocker()
            model.showError(reason)
            return .terminateCancel
        }
        if model.hasDeviceStopOperations {
            shuttingDown = true
            model.notice = model.text("正在停止引擎并退出…", "Stopping engines and quitting…")
            let watchdog = DispatchWorkItem { [weak self, weak model] in
                guard let self, let model, self.shuttingDown else { return }
                self.shuttingDown = false
                model.showError(model.text("等待引擎停止超时，请检查引擎状态。", "Timed out waiting for engines to stop. Check their status."))
                NSApp.reply(toApplicationShouldTerminate: false)
            }
            quitWatchdog = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + 30.0 + 160.0 * Double(model.devices.filter(\.running).count), execute: watchdog)
            waitForDeviceStops(model)
            return .terminateLater
        }
        // Nothing to stop safely when the daemon is already unreachable.
        if !model.connection.isOnline {
            if model.devices.contains(where: \.running) {
                showCenterWindow()
                model.showError(model.text("后台未连接，无法确认运行中的引擎已停止。请先恢复连接。", "The background service is disconnected, so running engines cannot be stopped. Reconnect first."))
                return .terminateCancel
            }
            model.beginSafeQuit()
            DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate:true) }
            return .terminateLater
        }
        shuttingDown = true
        model.beginSafeQuit()
        model.notice = model.text("正在安全停止引擎并退出…", "Stopping engines safely and quitting…")
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.shuttingDown else { return }
            self.shuttingDown = false
            model.resumeAfterFailedQuit()
            model.notice = model.text("安全退出超时：后台没有及时响应。", "Safe quit timed out: the daemon did not answer in time.")
            model.showError(model.notice)
            NSApp.reply(toApplicationShouldTerminate:false)
        }
        quitWatchdog = watchdog
        let timeout = 30.0 + 160.0 * Double(model.devices.filter(\.running).count)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        model.call("center.quit") { [weak self] result in
            guard let self, self.shuttingDown else { return }
            self.quitWatchdog?.cancel(); self.quitWatchdog = nil
            self.shuttingDown = false
            switch result {
            case .success: NSApp.reply(toApplicationShouldTerminate:true)
            case .failure(let error):
                model.resumeAfterFailedQuit()
                model.notice = model.text("无法安全退出", "Unable to quit safely") + " " + error.localizedDescription
                model.showError(model.notice)
                NSApp.reply(toApplicationShouldTerminate:false)
            }
        }
        return .terminateLater
    }

    private func waitForDeviceStops(_ model: CenterModel) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak model] in
            guard let self, let model, self.shuttingDown else { return }
            if model.hasDeviceStopOperations {
                self.waitForDeviceStops(model)
            } else {
                self.quitWatchdog?.cancel(); self.quitWatchdog = nil
                self.shuttingDown = false
                NSApp.reply(toApplicationShouldTerminate: false)
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool { false }
    func applicationWillTerminate(_ notification:Notification) {
        quitWatchdog?.cancel(); quitWatchdog = nil
        if let monitor = shortcutMonitor { NSEvent.removeMonitor(monitor); shortcutMonitor = nil }
        if let activationObserver { DistributedNotificationCenter.default().removeObserver(activationObserver) }
        if let appOpenObserver { DistributedNotificationCenter.default().removeObserver(appOpenObserver) }
        if let consoleActionObserver { DistributedNotificationCenter.default().removeObserver(consoleActionObserver) }
        activationObserver = nil; appOpenObserver = nil; consoleActionObserver = nil
        menuController?.removeStatusItem()
        model?.close()
        singleInstance?.release()
        singleInstance = nil
    }
}

extension Delegate: CenterWindowPresenting {
    var centerWindow: NSWindow? { window }
}
if CommandLine.arguments.dropFirst().first == "--avo-camera-feed" {
    do {
        try AvoCameraFeed.run(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Avo camera feed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
if CommandLine.arguments.dropFirst().first == "--avo-record-screen" {
    do {
        try AvoHeadlessRecording.run(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Avo screen recording: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
AvoAppHostRunner.runIfNeeded()
AvoDockShim.runIfNeeded()
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
