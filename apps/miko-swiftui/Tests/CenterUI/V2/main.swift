// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}
func pump(_ seconds: TimeInterval = 0.15) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        NSApp.updateWindows()
    }
}
func eventually(_ message: String, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline { pump(0.02) }
    require(condition(), message)
}
func descendants<T: NSView>(_ root: NSView, _ type: T.Type) -> [T] {
    ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { descendants($0, type) }
}
func render<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> NSBitmapImageRep {
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless()
    pump()
    host.layoutSubtreeIfNeeded()
    let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: bitmap)
    window.orderOut(nil)
    return bitmap
}
func lightPreviewPixels(_ bitmap: NSBitmapImageRep) -> Int {
    var count = 0
    // The current appearance chooser has System, Light and Dark in that order.
    for y in 0..<bitmap.pixelsHigh {
        for x in (bitmap.pixelsWide / 3)..<(bitmap.pixelsWide * 2 / 3) {
            if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
               color.redComponent > 0.9, color.greenComponent > 0.9, color.blueComponent > 0.9 { count += 1 }
        }
    }
    return count
}
func greenPixelCount(_ view: NSView) -> Int {
    view.layoutSubtreeIfNeeded()
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: bitmap)
    var count = 0
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if color.greenComponent > 0.35 && color.greenComponent > color.redComponent * 1.3 && color.greenComponent > color.blueComponent * 1.15 { count += 1 }
        }
    }
    return count
}
final class AdvancedInfoTestState: ObservableObject { @Published var expanded = false }
struct AdvancedInfoTestHost: View {
    @ObservedObject var state: AdvancedInfoTestState
    let model: CenterModel
    let device: Device
    var body: some View {
        DeviceAdvancedInformation(model: model, device: device, isExpanded: $state.expanded).padding(24)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.finishLaunching()
setenv("MIKO_UI_IMAGE_PROGRESS", "1", 1)
let model = try CenterModel(center: CommandLine.arguments[1], bridge: "/usr/bin/false")
unsetenv("MIKO_UI_IMAGE_PROGRESS")
eventually("fixture loads") { model.connection.isOnline && model.details != nil }
model.language = 1
model.appearance = 1
let directDeviceView = NewDeviceView(model: model, startAtDeviceSetup: true)
let initialDeviceStep = Mirror(reflecting: directDeviceView).children.first { $0.label == "_step" }?.value as? State<Int>
require(initialDeviceStep?.wrappedValue == 3, "new-engine form starts on its configuration step")
model.notice = "Unrelated notice"
var sdkProgressReceived = false
var sdkRequestFinished = false
model.call("image.install", onProgress: { message, _, _ in
    sdkProgressReceived = message == "Downloading system image"
}) { _ in sdkRequestFinished = true }
eventually("synthetic image installation finishes") { sdkRequestFinished }
require(sdkProgressReceived && model.notice == "Unrelated notice",
        "handled installation progress does not overwrite unrelated notices")
model.notice = ""
let infoState = AdvancedInfoTestState()
let infoWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
infoWindow.isReleasedWhenClosed = false
infoWindow.contentView = NSHostingView(rootView: AdvancedInfoTestHost(
    state: infoState, model: model, device: model.devices.first { $0.running }!))
infoWindow.orderFrontRegardless()
pump()
let collapsedHeight = infoWindow.contentView!.fittingSize.height
infoState.expanded = true
pump()
require(infoWindow.contentView!.fittingSize.height > collapsedHeight + 100,
        "expanding engine information reveals its technical fields")
infoState.expanded = false
pump()
require(abs(infoWindow.contentView!.fittingSize.height - collapsedHeight) < 2,
        "collapsing engine information restores its compact layout")
infoWindow.close()
let thumbnailContext = CGContext(data: nil, width: 320, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
thumbnailContext.setFillColor(NSColor.systemGreen.cgColor)
thumbnailContext.fill(CGRect(x: 0, y: 0, width: 320, height: 640))
let thumbnailDevice = model.devices[0].id
model.rememberThumbnail(thumbnailContext.makeImage()!, device: thumbnailDevice)
require(model.deviceThumbnails[thumbnailDevice]?.height == 224 && model.deviceThumbnails[model.devices[1].id] == nil,
        "engine thumbnails are reduced and isolated by engine")
let appearancePreview = SettingsView.AppearancePreviewCard(model: model)
let lightPreview = render(appearancePreview.environment(\.colorScheme, .light), width: 450, height: 150)
let darkPreview = render(appearancePreview.environment(\.colorScheme, .dark), width: 450, height: 150)
let lightPixels = lightPreviewPixels(lightPreview)
let darkPixels = lightPreviewPixels(darkPreview)
require(darkPixels > 5000, "the Light appearance thumbnail remains bright in a dark parent")
require(abs(lightPixels - darkPixels) < 3000, "the Light thumbnail remains consistent across parent appearances")
for image in [lightPreview, darkPreview] {
    let color = image.colorAt(x: image.pixelsWide * 5 / 6, y: image.pixelsHigh / 4)!.usingColorSpace(.sRGB)!
    require(color.redComponent < 0.4 && color.greenComponent < 0.4 && color.blueComponent < 0.4,
            "the Dark appearance thumbnail remains dark in either parent appearance")
}

let animatedPanel = LightweightPanel(size: NSSize(width: 120, height: 80))
let restingOrigin = NSPoint(x: 500, y: 500)
animatedPanel.preparePosition(restingOrigin)
animatedPanel.showAnimated()
let appearanceDeadline = Date().addingTimeInterval(5)
while (!animatedPanel.isVisible || animatedPanel.alphaValue <= 0.99 || abs(animatedPanel.frame.origin.y - restingOrigin.y) >= 0.5), Date() < appearanceDeadline { pump(0.02) }
require(animatedPanel.isVisible && animatedPanel.alphaValue > 0.99 && abs(animatedPanel.frame.origin.y - restingOrigin.y) < 0.5,
        "lightweight panel fails to finish appearing: visible=\(animatedPanel.isVisible), alpha=\(animatedPanel.alphaValue), origin=\(animatedPanel.frame.origin), appActive=\(app.isActive)")
var staleDismissal = false
if app.isActive {
    animatedPanel.hideAnimated { staleDismissal = true }
    animatedPanel.showAnimated()
    pump(0.5)
    require(animatedPanel.isVisible && animatedPanel.alphaValue > 0.99 && !staleDismissal,
            "reopening prevents an old dismissal from hiding a panel")
}
var hiddenAlpha: CGFloat?
animatedPanel.hideAnimated { hiddenAlpha = animatedPanel.alphaValue }
eventually("lightweight panel finishes disappearing") { !animatedPanel.isVisible && hiddenAlpha != nil }
require((hiddenAlpha ?? 1) < 0.01, "the dismissed panel remains transparent")
animatedPanel.reduceMotionOverride = true
animatedPanel.showAnimated()
require(animatedPanel.isVisible && animatedPanel.alphaValue == 1, "reduced motion presents immediately")
animatedPanel.hideAnimated()
require(!animatedPanel.isVisible, "reduced motion dismisses immediately")

final class InterruptedDismissalPanel: LightweightPanel {
    var interruptedCompletion: (() -> Void)?
    override func animateDismissal(to destination: NSRect, completion: @escaping () -> Void) {
        alphaValue = 0
        interruptedCompletion = completion
    }
}
let interruptedPanel = InterruptedDismissalPanel(size: NSSize(width: 120, height: 80))
interruptedPanel.reduceMotionOverride = true
interruptedPanel.preparePosition(NSPoint(x: 500, y: 500))
interruptedPanel.showAnimated()
eventually("interrupted panel appears") { interruptedPanel.isVisible && interruptedPanel.alphaValue > 0.99 }
var interruptedCallbacks = 0
interruptedPanel.reduceMotionOverride = false
interruptedPanel.hideAnimated { interruptedCallbacks += 1 }
eventually("a missing AppKit completion cannot strand the panel") {
    interruptedCallbacks == 1 && !interruptedPanel.isVisible && !interruptedPanel.isDismissing
}
interruptedPanel.interruptedCompletion?()
require(interruptedCallbacks == 1, "a late completion cannot call back twice after fallback")
interruptedPanel.reduceMotionOverride = true
interruptedPanel.showAnimated()
interruptedPanel.interruptedCompletion?()
pump(0.3)
require(interruptedCallbacks == 1 && interruptedPanel.isVisible,
        "a late animation completion cannot close a reopened panel or call back twice")
interruptedPanel.hideAnimated(immediately: true)

let center = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 550),
                      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
center.isReleasedWhenClosed = false
center.contentView = NSHostingView(rootView: CenterView(model: model))
app.activate(ignoringOtherApps: true)
center.makeKeyAndOrderFront(nil)
pump(0.3)
require(model.centerWindow === center, "the application library must own its native window")
eventually("the interactive test session grants keyboard focus to the library window") {
    if !center.isKeyWindow {
        app.activate(ignoringOtherApps: true)
        center.makeKeyAndOrderFront(nil)
    }
    return center.isKeyWindow
}
model.searchFocusRequest += 1
func headerSearch() -> NSSearchField? {
    center.titlebarAccessoryViewControllers.flatMap { descendants($0.view, NSSearchField.self) }.first { $0.identifier?.rawValue == "app-library-search" }
}
eventually("search opens in the app library title bar") { headerSearch()?.window != nil }
require(!descendants(center.contentView!, NSTableView.self).contains { $0.accessibilityIdentifier() == "library-devices" },
        "the app library does not restore the old device sidebar")
eventually("the native library search receives its field editor") {
    guard let field = headerSearch(), let window = field.window else { return false }
    if field.currentEditor() == nil { field.selectText(nil); window.makeFirstResponder(field) }
    return field.currentEditor() is NSTextView
}
let appSearch = headerSearch()!
let appSearchEditor = appSearch.currentEditor() as! NSTextView
appSearchEditor.insertText("example", replacementRange: NSRange(location: NSNotFound, length: 0))
pump()
require(appSearch.stringValue == "example", "native application search accepts input")
(appSearch.cell as! NSSearchFieldCell).cancelButtonCell!.performClick(appSearch)
pump()
require(appSearch.stringValue.isEmpty, "native application search clears with its cancel button")
let originalID = model.selected!
model.showAllDevices()
eventually("engine management opens without a sidebar") {
    model.showingAllDevices && model.selected == nil &&
    model.engineManagementWindow?.window?.isVisible == true
}
model.select(originalID)
eventually("selecting an engine loads its details") { model.details?.device.id == originalID }
eventually("engine overview applications load") {
    !model.appsLoading && !model.apps.isEmpty && model.engineManagementWindow?.window?.contentView != nil
}
let overview = model.engineManagementWindow!.window!
eventually("engine overview search appears") {
    descendants(overview.contentView!, NSSearchField.self).contains { $0.identifier?.rawValue == "overview-app-search" }
}
let overviewSearch = descendants(overview.contentView!, NSSearchField.self).first { $0.identifier?.rawValue == "overview-app-search" }!
require(overviewSearch.isEnabled, "a running engine allows application search")
overview.makeFirstResponder(overviewSearch)
pump()
let overviewEditor = overviewSearch.currentEditor() as! NSTextView
overviewEditor.insertText("com.example.test", replacementRange: NSRange(location: NSNotFound, length: 0))
pump()
require(model.selected == originalID && model.deviceQuery.isEmpty && model.apps.count == 2,
        "overview search does not change engine selection or the source application list")
model.notice = "Overview rerender"
pump()
require(overviewSearch.stringValue == "com.example.test", "overview search survives unrelated updates")
(overviewSearch.cell as! NSSearchFieldCell).cancelButtonCell!.performClick(overviewSearch)
pump()
require(overviewSearch.stringValue.isEmpty, "overview search clears through its native control")
model.notice = ""
let stoppedOverviewID = model.devices.first { $0.stopped }!.id
model.select(stoppedOverviewID)
eventually("stopped engine overview loads") { model.details?.device.id == stoppedOverviewID }
eventually("stopped engine overview search appears") {
    guard let content = overview.contentView else { return false }
    return descendants(content, NSSearchField.self).contains { $0.identifier?.rawValue == "overview-app-search" }
}
let stoppedSearch = descendants(overview.contentView!, NSSearchField.self).first { $0.identifier?.rawValue == "overview-app-search" }!
require(!stoppedSearch.isEnabled && model.apps.isEmpty, "a stopped engine exposes no stale launchable apps")
model.select(originalID)
eventually("running engine overview returns") { model.details?.device.id == originalID && !model.appsLoading }
model.setDeviceSelection(nil)
require(model.details == nil && model.apps.isEmpty && !model.appsLoading,
        "clearing engine selection removes stale detail and application data")
model.refresh()
var selectionCheckpoint = false
model.call("device.list") { _ in selectionCheckpoint = true }
eventually("refresh after deselection finishes") { selectionCheckpoint }
require(model.selected == nil, "refresh preserves deliberate deselection")
model.select(originalID)
model.setDeviceSelection(nil)
selectionCheckpoint = false
model.call("device.list") { _ in selectionCheckpoint = true }
eventually("requests after rapid deselection finish") { selectionCheckpoint }
require(model.selected == nil && model.details == nil && model.apps.isEmpty,
        "late replies do not restore a cleared engine selection")
model.select(originalID)
eventually("engine details can be reopened") { model.details?.device.id == originalID }
model.deviceQuery = "audit-no-matching-engine"
require(model.filteredDevices.isEmpty && model.selected == nil && model.details == nil && model.apps.isEmpty,
        "filtering out an engine clears its actionable details")
model.refresh()
pump()
require(model.selected == nil, "refresh cannot select an engine excluded by the filter")
model.deviceQuery = ""
model.select(originalID)
eventually("engine selection returns after clearing filter") { model.details?.device.id == originalID }
model.deviceQuery = "示例应用"
eventually("application name finds its engine") { model.filteredDevices.count == 1 && model.filteredDevices.first?.id == originalID }
require(model.appSearchMatches[originalID] == "示例应用", "application search identifies its match")
model.deviceQuery = ""
model.select(originalID)
eventually("engine selection returns after application search") { model.details?.device.id == originalID }
let testHome = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MIKO_HOME"]!)
let failedDetails = testHome.appendingPathComponent("fail-details")
try Data().write(to: failedDetails)
model.load(originalID)
eventually("failed engine details are reported") { model.detailsError != nil && !model.detailsLoading }
require(model.details == nil, "a failed read does not retain stale engine details")
try FileManager.default.removeItem(at: failedDetails)
model.retryDetails()
eventually("engine details can be retried") { model.details != nil && model.detailsError == nil }
let droppedDetails = testHome.appendingPathComponent("drop-details")
try Data().write(to: droppedDetails)
model.detailsReadTimeout = 0.12
model.load(originalID)
eventually("unanswered engine details time out") { model.detailsError?.contains("超时") == true && !model.detailsLoading }
try FileManager.default.removeItem(at: droppedDetails)
model.detailsReadTimeout = 8
model.retryDetails()
eventually("retry after timeout succeeds") { model.details != nil && model.detailsError == nil }
try Data().write(to: failedDetails)
model.presentDeviceSheet(.edit, device: model.devices[1].id)
eventually("requested engine details fail") { model.detailsError != nil && !model.detailsLoading }
try FileManager.default.removeItem(at: failedDetails)
model.select(originalID)
eventually("changing selection reloads the intended engine") { model.details?.device.id == originalID }
require(model.sheet == nil, "a failed pending form never opens for a different engine")
func newEngineSheet() -> NSWindow {
    model.present(.newDevice, relativeTo: center)
    eventually("new-engine sheet attaches to engine management") {
        guard let sheet = model.deviceSheetPanel?.window else { return false }
        return sheet.isVisible && sheet.sheetParent === overview && overview.attachedSheet === sheet
    }
    return model.deviceSheetPanel!.window!
}
func closeEngineSheet(_ sheet: NSWindow) {
    var callbacks = 0
    model.dismissDevicePanel { callbacks += 1 }
    eventually("native sheet detaches and releases its controller once") {
        callbacks == 1 && sheet.sheetParent == nil && !sheet.isVisible &&
            model.sheet == nil && model.deviceSheetPanel == nil
    }
}
if ProcessInfo.processInfo.environment["MIKO_PANEL_FOCUSED_ONLY"] == "1" {
    let sheet = newEngineSheet()
    require(model.formBlocks(overview) && !model.formBlocks(center), "native sheet blocks its own window")
    closeEngineSheet(sheet)
    print("Focused panel close passed")
    exit(0)
}
let centerFrame = center.frame
let rapidIterations = Int(ProcessInfo.processInfo.environment["MIKO_PANEL_RAPID_ITERATIONS"] ?? "3") ?? 3
for delay: TimeInterval in [0, 0.02, 0.08, 0.15, 0.24] {
    for _ in 0..<rapidIterations {
        let sheet = newEngineSheet()
        if delay > 0 { pump(delay) }
        model.present(.newDevice)
        require(model.deviceSheetPanel?.window === sheet, "repeated requests reuse the active form")
        closeEngineSheet(sheet)
        require(center.frame == centerFrame, "closing the form preserves the library window frame")
    }
}
for delay: TimeInterval in [0, 0.02, 0.08] {
    for iteration in 0..<3 {
        model.openPalette()
        eventually("palette opens before rapid task handoff") { model.paletteWindow?.window?.isVisible == true }
        if delay > 0 { pump(delay) }
        model.openTasks(relativeTo: center)
        eventually("task panel replaces palette after \(delay)s on iteration \(iteration)") {
            model.tasksOpen && model.taskPanel?.window?.isVisible == true &&
            !model.paletteOpen && model.paletteWindow?.window?.isVisible == false
        }
        model.taskPanelDidClose()
        eventually("task panel closes after rapid handoff") { !model.tasksOpen && model.taskPanel?.window?.isVisible == false }
    }
}
if ProcessInfo.processInfo.environment["MIKO_PANEL_RAPID_ONLY"] == "1" {
    center.close()
    model.close()
    print("Rapid panel transitions passed")
    exit(0)
}
pump(0.5)
model.select(originalID)
eventually("engine selected for navigation") { model.details?.device.id == originalID }
model.present(.folderSync)
eventually("shared folder opens in the engine manager") {
    if case .sharing(let device) = model.enginePage { return device.id == originalID && overview.isVisible }
    return false
}
model.finishEnginePage()
model.present(.edit)
eventually("engine configuration opens in the engine manager") {
    if case .configuration(let details) = model.enginePage { return details.device.id == originalID && overview.isVisible }
    return false
}
model.finishEnginePage()
let editingPanel = newEngineSheet()
model.presentQuitBlocker()
eventually("quit blocker appears on the active form") { editingPanel.attachedSheet != nil }
editingPanel.endSheet(editingPanel.attachedSheet!)
closeEngineSheet(editingPanel)
model.showAllDevices()
let requestLog = (try? String(contentsOf: testHome.appendingPathComponent("requests.jsonl"), encoding: .utf8)) ?? ""
require(!requestLog.split(separator: "\n").contains { line in
    guard let value = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return false }
    return value["method"] as? String == "snapshot.list"
}, "the center does not request retired runtime snapshots")

model.openPalette()
eventually("palette opens before SDK setup") { model.paletteWindow?.window?.isVisible == true }
model.present(.setupSDK)
eventually("SDK setup follows the palette") { model.sheet == .setupSDK && center.attachedSheet != nil }
model.present(.newDevice)
eventually("new engine follows SDK setup") {
    model.sheet == .newDevice && center.attachedSheet == nil && model.deviceSheetPanel?.window?.isVisible == true
}
model.dismissDevicePanel()
eventually("new-engine form closes after SDK handoff") { model.sheet == nil && model.deviceSheetPanel == nil }
model.present(.setupSDK)
eventually("SDK setup opens for request replacement") { model.sheet == .setupSDK && center.attachedSheet != nil }
model.present(.newDevice)
model.present(.setupSDK)
eventually("latest SDK request wins after sheet dismissal") {
    model.sheet == .setupSDK && center.attachedSheet != nil && model.deviceSheetPanel == nil
}
model.dismissSDKSheet()
eventually("SDK setup closes after request replacement") { model.sheet == nil && center.attachedSheet == nil }
model.present(.imageManagement)
eventually("image manager opens in settings") { model.settingsShowsImages && model.settingsWindow?.window?.isVisible == true }
let imageRevision = model.imageInventoryRevision
model.finishImageManagement()
require(!model.settingsShowsImages && model.imageInventoryRevision == imageRevision + 1, "returning from image management refreshes inventory")
model.present(.settings)
eventually("settings opens as an independent window") { model.settingsWindow?.window?.isVisible == true }
let settings = model.settingsWindow!
require(center.attachedSheet == nil, "settings does not block the main window")
let settingsSize = settings.window!.frame.size
for category in 0...6 {
    model.settingsCategory = category
    pump(0.15)
    require(settings.window!.frame.width == settingsSize.width && settings.window!.frame.height <= settings.window!.screen!.visibleFrame.height,
            "settings preserves its width and fits the active screen")
    require(!descendants(settings.window!.contentView!, NSScrollView.self).isEmpty,
            "each settings category has a scrollable content area")
}
settings.window!.setContentSize(NSSize(width: 650, height: 440))
model.settingsCategory = 3
pump()
require(descendants(settings.window!.contentView!, NSScrollView.self).contains { $0.documentView != nil && $0.contentSize.height > 0 },
        "settings remains scrollable at the minimum size")
model.settingsCategory = 2
pump()
eventually("engine policy editor loads") {
    descendants(settings.window!.contentView!, NSTextField.self).contains { $0.isEditable && $0.stringValue == "80" }
}
let budgetField = descendants(settings.window!.contentView!, NSTextField.self).first {
    $0.isEditable && $0.stringValue == "80"
}!
settings.window!.makeKeyAndOrderFront(nil)
settings.window!.makeFirstResponder(budgetField)
let budgetEditor = budgetField.currentEditor() as! NSTextView
budgetEditor.selectAll(nil)
budgetEditor.insertText("75", replacementRange: budgetEditor.selectedRange())
pump()
center.makeKeyAndOrderFront(nil)
model.present(.imageManagement)
eventually("image management opens while settings remains open") { model.settingsShowsImages && settings.window?.isVisible == true }
model.finishImageManagement()
model.settingsCategory = 2
pump()
require(descendants(settings.window!.contentView!, NSTextField.self).contains { $0.stringValue == "75" },
        "returning from image management preserves the unsaved policy")
settings.close()
model.language = 0
model.openPalette()
eventually("command palette opens") { model.paletteWindow?.window?.isVisible == true }
let palette = model.paletteWindow!.window!
eventually("command search receives focus") {
    descendants(palette.contentView!, NSTextField.self).contains { $0.identifier?.rawValue == "palette-search" && $0.currentEditor() != nil }
}
let paletteField = descendants(palette.contentView!, NSTextField.self).first { $0.identifier?.rawValue == "palette-search" }!
let editor = paletteField.currentEditor() as! NSTextView
editor.insertText("t", replacementRange: NSRange(location: NSNotFound, length: 0))
pump()
editor.insertText("asks", replacementRange: NSRange(location: NSNotFound, length: 0))
eventually("first typed character is retained") { model.paletteQuery == "tasks" }
require(model.paletteFiltered.contains { $0.action == .tasks }, "command search finds background tasks")
model.paletteQuery = ""
pump()
require(model.paletteFiltered.count > 8,
        "the complete command catalog is available")
let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                           windowNumber: palette.windowNumber, context: nil, characters: "\u{f701}",
                           charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125)!
for _ in 0..<9 { require(model.handleShortcutEvent(down), "palette handles arrow navigation") }
require(model.paletteSelection == 9, "keyboard navigation reaches results beyond eight")
let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                              windowNumber: palette.windowNumber, context: nil, characters: "\u{1b}",
                              charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
require(model.handleShortcutEvent(escape), "palette handles Escape")
eventually("command palette closes") { !model.paletteOpen }
model.openPalette()
eventually("palette reopens after Escape") { model.paletteWindow?.window?.isVisible == true }
model.paletteQuery = "tasks"
model.hidePalette()
model.openPalette()
eventually("rapidly reopened palette remains visible") { model.paletteOpen && model.paletteWindow?.window?.isVisible == true && model.paletteQuery.isEmpty }
let newDeviceIndex = model.paletteFiltered.firstIndex { $0.action == .newDevice }!
model.paletteSelection = newDeviceIndex
model.hidePalette()
let returnDuringClose = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                        windowNumber: palette.windowNumber, context: nil, characters: "\r",
                                        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
NSApp.sendEvent(returnDuringClose)
eventually("rapidly reopened palette closes") { !model.paletteOpen }
pump(0.25)
require(model.sheet == nil, "Return cannot run a command while the palette is closing")
model.present(.settings)
eventually("settings can reopen") { model.settingsWindow?.window?.isVisible == true }
require(model.settingsWindow === settings && model.settingsCategory == 2,
        "settings retains the selected category after reopening")
settings.close()

model.openTasks()
eventually("background tasks opens") { model.taskPanel?.window?.isVisible == true }
let taskOwner = model.taskPanel!
for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
    let click = NSEvent.mouseEvent(with: type, location: NSPoint(x: 40, y: 80), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: center.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    app.postEvent(click, atStart: false)
}
eventually("clicking outside closes background tasks") { !model.tasksOpen && model.taskPanel?.window?.isVisible != true }
model.openTasks()
eventually("background tasks reopens") { model.taskPanel?.window?.isVisible == true }
require(model.taskPanel === taskOwner, "background tasks reuses its window")
model.openPalette()
eventually("palette replaces background tasks") {
    !model.tasksOpen && taskOwner.window?.isVisible != true && model.paletteWindow?.window?.isVisible == true
}
model.hidePalette()
eventually("palette closes after replacing tasks") { !model.paletteOpen }

final class Presenter: CenterWindowPresenting {
    let centerWindow: NSWindow?
    init(_ window: NSWindow) { centerWindow = window }
    func showCenterWindow() { centerWindow?.makeKeyAndOrderFront(nil) }
}
let presenter = Presenter(center)
let menuController = CenterMenuController(model: model, presenter: presenter)
menuController.install()
let engineMenu = app.mainMenu!.items.compactMap(\.submenu).first { $0.title == "Engine" }!
menuController.menuNeedsUpdate(engineMenu)
require(menuController.targetDevice(for: center) == nil, "the application center has no implicit engine menu target")
for device in model.devices {
    let submenu = engineMenu.items.first { $0.title == model.engineDisplayName(device) }?.submenu
    require(submenu != nil, "each engine has an explicitly named menu")
    require(submenu!.items.contains { $0.title == "Edit Engine…" }, "engine menus retain settings")
    require(submenu!.items.filter { $0.action != nil }.allSatisfy { ($0.representedObject as? String) == device.id },
            "engine menu commands retain their explicit target")
    let more = DeviceMoreButton(model: model, device: device).makeCoordinator().menu()
    require(more.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil },
            "engine actions retain their menu icons")
    if device.running { require(more.items.contains { $0.tag == 12 && $0.isEnabled }, "a running engine can restart") }
}
let stoppedDevice = model.devices.first { $0.stopped }!
let moreCoordinator = DeviceMoreButton(model: model, device: stoppedDevice).makeCoordinator()
let deleteItem = moreCoordinator.menu().items.first { $0.tag == 13 }!
require((deleteItem.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == .systemRed,
        "the destructive engine action is visibly marked")
let menuAnchor = NSButton()
overview.contentView!.addSubview(menuAnchor)
moreCoordinator.button = menuAnchor
moreCoordinator.performAction(deleteItem)
require(model.deleteTarget?.id == stoppedDevice.id, "the delete action confirms the intended engine")
overview.endSheet(overview.attachedSheet!, returnCode: .alertFirstButtonReturn)
eventually("cancelling deletion clears the pending target") { model.deleteTarget == nil }
menuAnchor.removeFromSuperview()
let editMenu = app.mainMenu!.items.compactMap(\.submenu).first { $0.title == "Edit" }!
require(editMenu.items.first { $0.action == #selector(NSText.selectAll(_:)) }?.target == nil,
        "Select All uses the current responder")
require(app.windowsMenu!.items.first { $0.action == #selector(NSWindow.performClose(_:)) }?.target == nil,
        "Close Window uses the current window")
model.openPalette()
eventually("palette opens before app deactivation") { model.paletteWindow?.window?.isVisible == true }
NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: app)
eventually("app deactivation closes the transient palette") { !model.paletteOpen && model.paletteWindow?.window?.isVisible == false }
model.select(originalID)
eventually("engine selection loads for menu isolation") { model.details?.device.id == originalID }
let menuForm = newEngineSheet()
menuForm.makeKeyAndOrderFront(nil)
menuController.menuNeedsUpdate(engineMenu)
let engineCommand = engineMenu.items.compactMap(\.submenu).flatMap(\.items).first { $0.action != nil }!
require(!menuController.validateMenuItem(engineCommand), "engine menu actions are blocked while a form is open")
model.dismissDevicePanel()
eventually("engine form closes after menu isolation") { model.deviceSheetPanel == nil }
model.showAllDevices()

let tools = DeviceToolsPanelController(model: model, id: originalID, name: "Test", root: false)
tools.present(relativeTo: center)
eventually("engine toolbox opens") { tools.window?.isVisible == true }
let toolboxFrame = tools.window!.frame
require(tools.window is DeviceToolsNativePanel && tools.window?.isExcludedFromWindowsMenu == true,
        "toolbox uses an owner-attached native utility window")
model.appearance = 2
eventually("open toolbox follows dark appearance") { tools.window?.appearance?.name == .darkAqua }
model.appearance = 1
eventually("open toolbox follows light appearance") { tools.window?.appearance?.name == .aqua }
for section in 0..<15 {
    tools.selection.section = section
    pump(0.15)
    require(tools.window?.frame == toolboxFrame, "changing tools keeps the window position and size")
}
tools.selection.section = 3
pump()
let logSearch = descendants(tools.window!.contentView!, NSSearchField.self).first { $0.identifier?.rawValue == "logcat-search" }!
tools.window!.makeFirstResponder(logSearch)
(logSearch.currentEditor() as! NSTextView).insertText("ActivityManager:I", replacementRange: NSRange(location: NSNotFound, length: 0))
pump()
tools.selection.section = 0
pump()
tools.selection.section = 3
pump()
let restoredLogSearch = descendants(tools.window!.contentView!, NSSearchField.self).first { $0.identifier?.rawValue == "logcat-search" }!
require(restoredLogSearch.stringValue == "ActivityManager:I", "Logcat search survives changing sections")
(restoredLogSearch.cell as! NSSearchFieldCell).cancelButtonCell!.performClick(restoredLogSearch)
pump()
require(restoredLogSearch.stringValue.isEmpty, "Logcat search clears through the native control")
require(tools.window?.parent === center, "toolbox stays attached to its owner")
var adjustedToolsFrame = toolboxFrame
adjustedToolsFrame.size.width += 70
adjustedToolsFrame.size.height += 35
tools.window!.setFrame(adjustedToolsFrame, display: true)
let resizedToolsFrame = tools.window!.frame
for section in [8, 4, 0, 3, 7] {
    tools.selection.section = section
    pump(0.1)
    require(tools.window!.frame == resizedToolsFrame, "switching tools preserves a user's window size")
}
tools.present(relativeTo: center, root: true)
require(tools.selection.section == 4 && tools.window!.frame == resizedToolsFrame,
        "reopening Root selects its category without resizing")
tools.present(relativeTo: center, section: 8)
require(tools.selection.section == 8 && tools.window!.frame == resizedToolsFrame,
        "reopening camera settings selects its category without resizing")
let nestedToolsSheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                styleMask: [.titled], backing: .buffered, defer: false)
nestedToolsSheet.isReleasedWhenClosed = false
tools.window!.beginSheet(nestedToolsSheet)
pump()
let nestedEscape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: nestedToolsSheet.windowNumber, context: nil, characters: "\u{1b}",
                                   charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
app.sendEvent(nestedEscape)
require(tools.window?.isVisible == true, "Escape in a child sheet does not close the toolbox")
tools.window!.endSheet(nestedToolsSheet)
nestedToolsSheet.orderOut(nil)
tools.close()

final class CompositionEditor: NSTextView {
    var cancelledComposition = false
    override func cancelOperation(_ sender: Any?) {
        cancelledComposition = true
        unmarkText()
    }
}
let compositionPanel = DeviceToolsNativePanel()
let compositionEditor = CompositionEditor(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
compositionPanel.contentView = compositionEditor
compositionPanel.makeKeyAndOrderFront(nil)
compositionPanel.makeFirstResponder(compositionEditor)
compositionEditor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
require(compositionEditor.hasMarkedText(), "the test has an active input composition")
compositionEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
require(compositionEditor.cancelledComposition && compositionPanel.isVisible,
        "Escape cancels input composition without closing the toolbox")
compositionPanel.makeFirstResponder(nil)
compositionPanel.cancelOperation(nil)
require(!compositionPanel.isVisible, "an unhandled cancel closes the toolbox")

let temporaryOwner = NSWindow(contentRect: center.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
temporaryOwner.isReleasedWhenClosed = false
tools.present(relativeTo: temporaryOwner)
temporaryOwner.close()
pump()
require(tools.window?.isVisible == false, "closing the owner also closes its toolbox")

func requests(_ method: String, device: String) -> Int {
    let data = (try? String(contentsOf: testHome.appendingPathComponent("requests.jsonl"), encoding: .utf8)) ?? ""
    return data.split(separator: "\n").filter { line in
        guard let value = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return false }
        return value["method"] as? String == method && value["device"] as? String == device
    }.count
}
let stoppedID = stoppedDevice.id
let certReads = requests("root.cacert.list", device: stoppedID)
let rootWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                          styleMask: [.titled], backing: .buffered, defer: false)
rootWindow.isReleasedWhenClosed = false
rootWindow.contentView = NSHostingView(rootView: RootDevToolsView(model: model, id: stoppedID, running: false))
rootWindow.orderFrontRegardless()
eventually("stopped Root page loads offline status") { requests("root.status", device: stoppedID) > 0 }
require(requests("root.cacert.list", device: stoppedID) == certReads, "stopped engines do not request live certificates")
let cameraSelection = DeviceToolsSelection(section: 8)
let cameraHost = NSHostingView(rootView: AdvancedToolsView(model: model, id: stoppedID, initialRoot: false, selection: cameraSelection))
rootWindow.contentView = cameraHost
eventually("camera settings load for a stopped engine") { requests("camera.get", device: stoppedID) > 0 }
require(requests("camera.set", device: stoppedID) == 0, "opening camera settings does not write configuration")
pump()
let backPopup = descendants(cameraHost, NSPopUpButton.self).first { $0.accessibilityLabel() == "Back camera" }!
require(backPopup.selectedItem?.representedObject as? String == "none", "camera control shows the saved source")
let cameraReads = requests("camera.get", device: stoppedID)
require(descendants(cameraHost, NSPopUpButton.self).contains { $0.accessibilityLabel() == "Front camera" },
        "front camera has its own accessible label")
backPopup.selectItem(withTitle: "Emulated")
NSApp.sendAction(backPopup.action!, to: backPopup.target, from: backPopup)
pump()
cameraSelection.section = 4
pump()
cameraSelection.section = 8
pump()
let restoredCamera = descendants(cameraHost, NSPopUpButton.self).first { $0.accessibilityLabel() == "Back camera" }!
require(restoredCamera.selectedItem?.representedObject as? String == "emulated", "camera draft survives category changes")
require(requests("camera.get", device: stoppedID) == cameraReads && requests("camera.set", device: stoppedID) == 0,
        "switching categories does not reload or save the camera draft")
let disabledCameraHost = NSHostingView(rootView: DeviceToolPopUp(label: "Back camera", identifier: "disabled-camera",
    options: [("none", "None")], selection: .constant("none")).disabled(true))
rootWindow.contentView = disabledCameraHost
pump()
require(descendants(disabledCameraHost, NSPopUpButton.self).first?.isEnabled == false,
        "camera controls respect their disabled state")
rootWindow.close()

let packed = ActionFlowLayout.arrange([112, 108, 124, 104, 112, 152].map { CGSize(width: $0, height: 28) }, width: 272, spacing: 8)
require(packed.frames.count == 6 && packed.frames.allSatisfy { $0.maxX <= 272 }, "long actions wrap within the available width")
require(packed.size.height >= 3 * 28 + 2 * 8 && zip(packed.frames, packed.frames.dropFirst()).allSatisfy { !$0.0.intersects($0.1) },
        "wrapped actions never overlap")

let recordingsTransport = PlayerTransport()
recordingsTransport.language = 0
let recordingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
recordingsWindow.isReleasedWhenClosed = false
recordingsWindow.contentView = NSHostingView(rootView: PlayerScriptsView(transport: recordingsTransport))
recordingsWindow.makeKeyAndOrderFront(nil)
pump()
let recordingsSearch = descendants(recordingsWindow.contentView!, NSSearchField.self).first { $0.identifier?.rawValue == "recordings-search" }!
recordingsWindow.makeFirstResponder(recordingsSearch)
(recordingsSearch.currentEditor() as! NSTextView).insertText("recording query", replacementRange: NSRange(location: NSNotFound, length: 0))
pump()
recordingsTransport.language = 1
pump()
require(recordingsSearch.stringValue == "recording query", "recordings search survives a language update")
(recordingsSearch.cell as! NSSearchFieldCell).cancelButtonCell!.performClick(recordingsSearch)
pump()
require(recordingsSearch.stringValue.isEmpty, "recordings search clears through the native control")
recordingsWindow.close()

model.language = 1
let status = SystemStatusWindowController(model: model)
status.showWindow(nil)
let sync = SyncPanelWindowController(model: model)
sync.show()
pump(0.5)
require(status.window?.title == "系统状态" && sync.window?.title == "同步器", "utility windows use the selected language")
require(status.window?.isVisible == true && sync.window?.isVisible == true, "utility windows are nonmodal and visible")
require(status.window?.appearance?.name == .aqua && sync.window?.appearance?.name == .aqua, "utility windows use the light appearance")

model.language = 0
model.appearance = 2
eventually("utility windows follow language and dark appearance") {
    status.window?.title == "System Status" && sync.window?.title == "Synchronizer" &&
    status.window?.appearance?.name == .darkAqua && sync.window?.appearance?.name == .darkAqua
}
status.window?.setContentSize(NSSize(width: 600, height: 440))
sync.window?.setContentSize(NSSize(width: 460, height: 400))
pump(0.3)
require(status.window!.contentView!.bounds.width >= 600 && sync.window!.contentView!.bounds.width >= 460,
        "utility windows retain usable content at their minimum sizes")
status.close()
sync.close()

model.language = 0
let deletedID = "00000000-0000-4000-8000-000000000003"
let retainedID = "00000000-0000-4000-8000-000000000002"
model.select(deletedID)
eventually("select the deletion candidate") { model.details?.device.id == deletedID }
model.requestDeletion(deletedID, relativeTo: overview)
let deletionTarget = model.deleteTarget!
require(deletionTarget.name == model.devices.first { $0.id == deletedID }!.name,
        "delete confirmation identifies the selected engine")
model.select(retainedID)
overview.endSheet(overview.attachedSheet!, returnCode: .alertSecondButtonReturn)
eventually("confirmed deletion finishes forwarding") { model.deleteTarget == nil }
eventually("deletion is verified") { !model.busy.contains(deletedID) }
require(!model.devices.contains { $0.id == deletedID } && model.selected != deletedID,
        "verified deletion removes only the target and clears stale selection")
var callbacks = 0
model.operation("device.delete", id: retainedID, then: { callbacks += 1 })
eventually("no-op deletion is verified") { !model.busy.contains(retainedID) }
require(model.devices.contains { $0.id == retainedID } && callbacks == 0 && model.toast?.tone == .negative,
        "a no-op deletion reports failure and preserves the engine")
model.operation("device.delete", id: originalID)
eventually("deleting the original fixture engine finishes") { !model.busy.contains(originalID) }
require(model.devices.map(\.id) == [retainedID], "deleting an engine retains the other engine")
model.operation("device.delete", id: retainedID)
eventually("deleting the final fixture engine finishes") { !model.busy.contains(retainedID) }
require(model.devices.isEmpty && model.selected == nil && model.details == nil && model.apps.isEmpty,
        "deleting the last engine clears selection and stale content")
eventually("the empty library enters onboarding") { model.isEmptyDeviceLibrary }
model.dismissToast()
model.notice = ""
pump(0.3)
center.makeKeyAndOrderFront(nil)
pump()
let greenBeforeToast = greenPixelCount(center.contentView!)
model.showToast("Image installation cancelled")
pump(0.3)
require(greenPixelCount(center.contentView!) > greenBeforeToast + 8,
        "positive feedback is visible in the empty-library window")
model.dismissToast()

center.close()
model.close()
print("V2 native windows passed: engine selection and deletion, panel lifecycle, SDK handoff, settings drafts, menus, searches, toolbox, camera drafts and appearance")
