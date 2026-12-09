// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Metal
import SwiftUI

struct AndroidWidgetProvider: Codable, Identifiable {
    let provider: String
    let label: String
    let appLabel: String
    let minWidth: Int
    let minHeight: Int
    var id: String { provider }
}

private struct WidgetDisplay: Decodable {
    struct Frame: Decodable { let shm_name: String }
    let boot_id: String
    let window_id: String
    let scanout: Int
    let width: Int
    let height: Int
    let frame: Frame
    var target: [String: Any] { ["boot_id": boot_id, "window_id": window_id, "scanout": scanout] }
}
private struct OpenedWidget: Decodable { let display: WidgetDisplay; let slot: String }

final class AndroidWidgetWindows {
    private struct Saved: Codable { let device: String; let provider: AndroidWidgetProvider; let slot: String; var hidden: Bool? = nil }
    private weak var model: CenterModel?
    private var windows: [String: AndroidWidgetWindow] = [:]
    private var records: [Saved] = []
    private var opening = Set<String>()
    private var suppressed = Set<String>()
    private var loaded = false
    var visibleWindows: [NSWindow] { windows.values.map(\.window).filter { $0.isVisible && !$0.isMiniaturized } }
    init(model: CenterModel) { self.model = model }
    func open(_ provider: AndroidWidgetProvider, device: String) {
        open(Saved(device: device, provider: provider, slot: UUID().uuidString.lowercased()), restoring: false)
    }
    func instances(_ provider: AndroidWidgetProvider, device: String) -> [String] {
        records.filter { $0.device == device && $0.provider.id == provider.id }.map(\.slot)
    }
    func reveal(_ slot: String) {
        guard let index = records.firstIndex(where: { $0.slot == slot }) else { return }
        records[index].hidden = false; save()
        if let widget = windows[slot] { widget.show(background: false) }
        else { open(records[index], restoring: true, foreground: true) }
    }
    private func open(_ record: Saved, restoring: Bool, foreground: Bool = false) {
        guard let model else { return }
        guard windows[record.slot] == nil, opening.insert(record.slot).inserted else { return }
        let owner = NSApp.keyWindow ?? model.centerWindow
        let provider = record.provider, device = record.device
        let width = min(720, max(240, provider.minWidth * 2))
        let height = min(720, max(160, provider.minHeight * 2))
        model.call("widget.open", ["device": device, "provider": provider.provider, "width": width, "height": height, "slot": record.slot]) { [weak self, weak model] result in
            guard let self, let model else { return }
            self.opening.remove(record.slot)
            do {
                let opened = try model.decode(result.get(), as: OpenedWidget.self)
                if self.suppressed.contains(device) {
                    model.call("widget.close", opened.display.target.merging(["slot": opened.slot, "remove": !restoring]) { _, new in new }) { _ in }
                    return
                }
                do {
                    let widget = try AndroidWidgetWindow(model: model, device: device, title: provider.label + " — " + (model.devices.first { $0.id == device }.map(model.engineDisplayName) ?? device), opened: opened)
                    self.windows[opened.slot] = widget
                    if !restoring { self.records.append(record); self.save() }
                    widget.onClose = { [weak self] removed in
                        self?.windows.removeValue(forKey: opened.slot)
                        if removed { self?.records.removeAll { $0.slot == opened.slot }; self?.save() }
                    }
                    widget.onHide = { [weak self] in
                        guard let self, let index = self.records.firstIndex(where: { $0.slot == opened.slot }) else { return }
                        self.records[index].hidden = true; self.save()
                    }
                    if !restoring { widget.window.positionForOpening(relativeTo: owner) }
                    widget.show(background: restoring && !foreground)
                } catch {
                    model.call("widget.close", opened.display.target.merging(["slot": opened.slot, "remove": !restoring]) { _, new in new }) { _ in }
                    throw error
                }
            } catch { model.showError(error) }
        }
    }
    func update(_ devices: [Device]) {
        guard let model, let directory = model.dataDirectory else { return }
        if !loaded {
            loaded = true
            let file = URL(fileURLWithPath: directory).appendingPathComponent("avo-widgets.json")
            if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Saved].self, from: data) { records = saved }
        }
        let available = Set(devices.map(\.id))
        if records.contains(where: { !available.contains($0.device) }) { records.removeAll { !available.contains($0.device) }; save() }
        let running = Set(devices.filter { $0.running && $0.paused != true }.map(\.id))
        for window in Array(windows.values) where !running.contains(window.device) {
            window.preserve = true; window.window.performClose(nil)
        }
        suppressed.formIntersection(running)
        for record in records where record.hidden != true && running.contains(record.device) && !suppressed.contains(record.device) { open(record, restoring: true) }
    }
    private func save() {
        model?.objectWillChange.send()
        guard let directory = model?.dataDirectory, let data = try? JSONEncoder().encode(records) else { return }
        do { try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("avo-widgets.json"), options: .atomic) }
        catch { model?.showError(error) }
    }
    func close(device: String) { suppressed.insert(device); for window in Array(windows.values) where window.device == device { window.preserve = true; window.window.performClose(nil) } }
    func closeAll() { suppressed.formUnion(windows.values.map(\.device)); for window in Array(windows.values) { window.preserve = true; window.window.performClose(nil) } }
}

private final class WidgetInput: NSView {
    var onPoint: (([Int]?) -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(point) ? self : nil }
    private func point(_ event: NSEvent) -> [Int] {
        let point = convert(event.locationInWindow, from: nil)
        let x = min(1, max(0, point.x / max(1, bounds.width)))
        let y = min(1, max(0, 1 - point.y / max(1, bounds.height)))
        return [Int((x * 32767).rounded()), Int((y * 32767).rounded())]
    }
    private var cursor = CGPoint(x: 0.5, y: 0.5)
    private let marker = CAShapeLayer()
    func configureKeyboard(_ model: CenterModel) {
        wantsLayer = true
        marker.path = CGPath(ellipseIn: CGRect(x: -6, y: -6, width: 12, height: 12), transform: nil)
        marker.fillColor = NSColor.black.withAlphaComponent(0.6).cgColor
        marker.strokeColor = NSColor.white.cgColor
        marker.lineWidth = 2; marker.zPosition = 10; marker.isHidden = true
        layer?.addSublayer(marker)
        let moves: [(String, CGFloat, CGFloat)] = [
            (model.text("向左移动", "Move Left"), -1, 0), (model.text("向右移动", "Move Right"), 1, 0),
            (model.text("向上移动", "Move Up"), 0, -1), (model.text("向下移动", "Move Down"), 0, 1)
        ]
        setAccessibilityCustomActions(moves.map { name, dx, dy in
            NSAccessibilityCustomAction(name: name, handler: { [weak self] in self?.move(dx, dy); return true })
        })
    }
    private func move(_ x: CGFloat, _ y: CGFloat) {
        cursor.x = min(1, max(0, cursor.x + x * 0.05))
        cursor.y = min(1, max(0, cursor.y + y * 0.05))
        marker.position = CGPoint(x: bounds.width * cursor.x, y: bounds.height * (1 - cursor.y))
        marker.isHidden = false
        setAccessibilityValue("X \(Int(cursor.x * 100))%, Y \(Int(cursor.y * 100))%")
        NSAccessibility.post(element: self, notification: .valueChanged)
    }
    override var acceptsFirstResponder: Bool { true }
    override func accessibilityPerformPress() -> Bool {
        onPoint?([Int(cursor.x * 32767), Int(cursor.y * 32767)]); onPoint?(nil); return true
    }
    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode) { _ = accessibilityPerformPress() }
        else {
            switch event.keyCode {
            case 123: move(-1, 0)
            case 124: move(1, 0)
            case 125: move(0, 1)
            case 126: move(0, -1)
            default: super.keyDown(with: event)
            }
        }
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); marker.isHidden = true; onPoint?(point(event)) }
    override func mouseDragged(with event: NSEvent) { onPoint?(point(event)) }
    override func mouseUp(with event: NSEvent) { onPoint?(nil) }
}

private final class AndroidWidgetWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let device: String
    var onClose: ((Bool) -> Void)?
    var preserve = false
    private var removing = false
    var onHide: (() -> Void)?
    private weak var model: CenterModel?
    private let opened: OpenedWidget
    private let video: AvoPlayerView
    private var timer: Timer?
    private var queue: [[String: Any]] = []
    private var sending = false

    init(model: CenterModel, device: String, title: String, opened: OpenedWidget) throws {
        guard let metal = MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
        video = try AvoPlayerView(renderingWith: metal)
        self.model = model; self.device = device; self.opened = opened
        let display = opened.display
        let size = NSSize(width: max(160, display.width / 2), height: max(100, display.height / 2))
        window = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.useContentTitlebar()
        window.title = title; window.delegate = self; window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = UserDefaults.standard.bool(forKey: "widget.pinned." + opened.slot) ? .floating : .normal;
        window.center()
        window.setFrameAutosaveName("miko.widget." + opened.slot)
        window.contentAspectRatio = NSSize(width: display.width, height: display.height)
        let input = WidgetInput(frame: NSRect(origin: .zero, size: size))
        window.contentView = input
        input.setAccessibilityElement(true)
        input.setAccessibilityRole(.button)
        input.setAccessibilityLabel(title)
        input.setAccessibilityHelp(model.text("方向键移动触点，空格或回车点按。", "Move with the arrow keys and press Space or Return to tap."))
        let menu = NSMenu()
        let pin = menu.addItem(withTitle: model.text("始终置顶", "Always on Top"), action: #selector(togglePin(_:)), keyEquivalent: "")
        pin.target = self; pin.state = window.level == .floating ? .on : .off
        menu.addItem(withTitle: model.text("移除小组件…", "Remove Widget…"), action: #selector(removeWidget), keyEquivalent: "").target = self
        input.menu = menu
        window.initialFirstResponder = input
        video.frame = input.bounds; video.autoresizingMask = [.width, .height]; input.addSubview(video)
        input.configureKeyboard(model)
        input.onPoint = { [weak self] point in
            self?.enqueue(point.map { ["position": $0] } ?? ["points": []])
        }
        video.useFrame(named: display.frame.shm_name, rotation: 0)
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.window.isVisible else { return }
            self.model?.call("avo.status", ["device": self.device, "hold_active": true]) { _ in }
        }
    }
    func show(background: Bool) {
        if background { window.orderBack(nil) }
        else { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    }
    @objc private func togglePin(_ sender: NSMenuItem) {
        let pinned = window.level != .floating
        window.level = pinned ? .floating : .normal
        sender.state = pinned ? .on : .off
        UserDefaults.standard.set(pinned, forKey: "widget.pinned." + opened.slot)
    }
    @objc private func removeWidget() {
        guard let model else { return }
        let alert = NSAlert()
        alert.messageText = model.text("移除“\(window.title)”？", "Remove “\(window.title)”?")
        alert.addButton(withTitle: model.text("取消", "Cancel"))
        alert.addButton(withTitle: model.text("移除", "Remove")).keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            model.call("widget.close", self.opened.display.target.merging(["slot": self.opened.slot, "remove": true]) { _, new in new }) { result in
                switch result {
                case .success: self.removing = true; self.window.performClose(nil)
                case .failure(let error): model.showError(error)
                }
            }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !preserve && !removing { onHide?() }
        return true
    }
    private func enqueue(_ value: [String: Any]) { queue.append(value); sendNext() }
    private func sendNext() {
        guard !sending, !queue.isEmpty, let model else { return }
        sending = true
        let input = queue.removeFirst()
        model.call("avo.app_window_input", opened.display.target.merging(input) { _, new in new }) { [weak self] _ in
            self?.sending = false; self?.sendNext()
        }
    }
    func windowWillClose(_ notification: Notification) {
        timer?.invalidate(); timer = nil
        if !removing { model?.call("widget.close", opened.display.target.merging(["slot": opened.slot, "remove": false]) { _, new in new }) { _ in } }
        onClose?(removing)
    }
}

struct AndroidWidgetLibrary: View {
    @ObservedObject var model: CenterModel
    @Environment(\.dismiss) private var dismiss
    @State private var device = ""
    @State private var creatingEngine = false
    @State private var providers: [AndroidWidgetProvider] = []
    @State private var loading = false
    @State private var error = ""
    private var engine: Device? { model.devices.first { $0.id == device } }
    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(t("Android 小组件", "Android Widgets")).font(.system(size: 18, weight: .semibold))
                Spacer()
                Picker(t("引擎", "Engine"), selection: $device) {
                    if model.devices.isEmpty { Text(t("没有引擎", "No engines")).tag("") }
                    ForEach(model.devices) { entry in Text(model.engineDisplayName(entry)).tag(entry.id) }
                }.frame(width: 230)
            }.padding(20)
            Divider()
            if loading {
                ProgressView(t("正在读取小组件…", "Loading widgets…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !error.isEmpty {
                VStack {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                    if engine?.running == true { Button(t("重试", "Retry")) { load() } }
                    else if let engine { startButton(engine) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let engine, !engine.running {
                VStack(spacing: 10) {
                    Text(t("引擎尚未运行", "Engine Is Stopped")).font(.headline)
                    startButton(engine)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if engine == nil {
                VStack(spacing: 10) {
                    if model.isEmptyDeviceLibrary {
                        Text(t("创建引擎后即可读取小组件", "Create an engine to load widgets")).font(.headline)
                        Button(t("新建引擎…", "New Engine…")) { creatingEngine = true }
                            .buttonStyle(WbPillButtonStyle(prominent: true))
                    } else if !model.deviceListLoading, model.deviceListError != nil || model.connectionNeedsRetry {
                        Text(t("无法读取引擎列表", "Could Not Load Engines")).font(.headline)
                        Button(t("重新读取引擎", "Retry Loading Engines"), action: model.retryDeviceList)
                    } else {
                        ProgressView(t("正在读取引擎…", "Loading engines…"))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if providers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "square.grid.2x2").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text(t("没有可用的小组件", "No widgets available")).font(.headline)
                    Text(t("所选引擎中的应用没有提供小组件。", "Apps on the selected engine do not provide widgets."))
                        .font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(providers) { widget in
                    HStack {
                        VStack(alignment: .leading) { Text(widget.label); Text(widget.appLabel).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        let slots = model.androidWidgets.instances(widget, device: device)
                        if slots.isEmpty { Button(t("打开", "Open")) { model.androidWidgets.open(widget, device: device) } }
                        else {
                            Menu(t("打开", "Open")) {
                                ForEach(Array(slots.enumerated()), id: \.element) { index, slot in
                                    Button(t("实例 \(index + 1)", "Instance \(index + 1)")) { model.androidWidgets.reveal(slot) }
                                }
                                Button(t("新建实例", "New Instance")) { model.androidWidgets.open(widget, device: device) }
                            }
                        }
                    }
                }.scrollContentBackground(.hidden)
            }
            Divider()
            HStack { Spacer(); Button(t("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction) }.padding(16)
        }
        .frame(width: 600, height: 480)
        .wbWindowSurface()
        .tint(WbColor.accent)
        .sheet(isPresented: $creatingEngine) { NewDeviceView(model: model, startAtDeviceSetup: true) }
        .onAppear { selectEngineIfNeeded(); load() }
        .onChange(of: model.devices.map(\.id)) { _ in selectEngineIfNeeded() }
        .onChange(of: device) { _ in load() }
        .onChange(of: engine?.running) { _ in load() }
    }
    private func selectEngineIfNeeded() {
        if engine == nil {
            device = model.devices.first(where: \.running)?.id ?? model.devices.first?.id ?? ""
        }
    }

    private func startButton(_ engine: Device) -> some View {
        Button(t("启动 \(model.engineDisplayName(engine)) 并读取小组件", "Start \(model.engineDisplayName(engine)) and Read Widgets")) {
            let id = engine.id
            loading = true; error = ""
            model.start(id, batchCompletion: { result in
                loading = false
                guard id == device else { load(); return }
                switch result {
                case .success: load(started: true)
                case .failure(let failure): error = model.readable(failure)
                }
            })
        }.buttonStyle(WbPillButtonStyle(prominent: true)).disabled(model.busy.contains(engine.id))
    }
    private func load(started: Bool = false) {
        guard !loading else { return }
        providers = []; error = ""
        guard !device.isEmpty, started || engine?.running == true else { return }
        let selected = device
        loading = true
        model.call("widget.list", ["device": selected]) { result in
            loading = false
            guard selected == device else { load(); return }
            do { providers = try model.decode(result.get(), as: [AndroidWidgetProvider].self) }
            catch { self.error = model.readable(error) }
        }
    }
}
