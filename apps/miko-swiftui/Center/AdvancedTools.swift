// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import AVFoundation
import Combine
import MapKit
import SwiftUI
import UniformTypeIdentifiers

struct AdvancedToolsView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var blur = MikoWindowBlur.shared
    let id: String
    @StateObject private var selection: DeviceToolsSelection
    private let onClose: () -> Void
    @State private var working = false
    @State private var reads: Set<String> = []
    @State private var messages: [Int: String] = [:]
    private var message: String {
        get { messages[selection.section] ?? "" }
        nonmutating set { messages[selection.section] = newValue }
    }
    @State private var level = ""
    @State private var charger = "none"
    @State private var batteryLoaded = false
    @State private var lat = ""
    @State private var lon = ""
    @State private var gpsAltitude = "0"
    @State private var gpsAccuracy = "10"
    @State private var gpsSpeed = "0"
    @State private var gpsBearing = "0"
    @State private var wifi = false
    @State private var mobile = false
    @State private var savedConnectivity: Connectivity?
    private struct Connectivity: Equatable {
        let wifi: Bool
        let mobile: Bool
        let profile: String
    }
    private var connectivity: Connectivity { Connectivity(wifi: wifi, mobile: mobile, profile: profile) }
    @State private var profile = "full"
    @State private var packetLoss = "0"
    @State private var packetLossStatus = ""
    @State private var savedLoss = "0"
    @State private var savedDNS = "normal"
    @State private var savedDNSDelay = "3000"
    private var connectivityDraft: Bool { savedConnectivity.map { $0 != connectivity } ?? false }
    private var networkDraft: Bool { connectivityDraft || shapingDraft }
    private var draftNotice: String? {
        if cameraDirty { return t("摄像头有未应用的更改", "Unapplied camera changes") }
        if shapingDraft || (connectivityDraft && selection.section != 2) {
            return t("网络有未应用的更改", "Unapplied network changes")
        }
        return nil
    }
    private var shapingDraft: Bool {
        packetLoss != savedLoss || dnsMode != savedDNS || (dnsMode == "slow" && dnsDelay != savedDNSDelay)
    }
    @State private var dnsMode = "normal"
    @State private var dnsDelay = "3000"
    @State private var androidID = ""
    @State private var imei = ""
    @State private var proxyHost = ""
    @State private var proxyPort = ""
    @State private var sensor = "acceleration"
    @State private var values = ""
    @State private var log = ""
    @State private var filter = ""
    @State private var logLevel = ""
    @State private var followLog = false
    @State private var logLoading = false
    @StateObject private var logStream = LogStream()
    @State private var composingSMS = false
    @State private var phoneNumber = ""
    @State private var smsText = ""
    @State private var signal = 4
    @State private var clipboard = ""
    @State private var fingerprintID = 1
    @State private var fingerprintReady = false
    @State private var fingerprintNeedsRestart = false
    @State private var showTaps = false
    @State private var pointer = false
    @State private var layoutBounds = false
    @State private var animation = 1.0
    @State private var developerLoaded = false
    @State private var developerError: String?
    @State private var testSIMEnabled = false
    @State private var gpsMode = 0
    @State private var headlessRecordSeconds = 10
    @State private var inspectUI = false
    @StateObject private var rootDraft = RootPropertyDraft()
    @State private var toolSearch = ""
    @State private var cameraEdits = DeviceCameraEdits()
    private var cameraDirty: Bool { cameraEdits.hasChanges }
    private var cameraLoaded: Bool { cameraEdits.saved != nil }
    @State private var pending: PendingAction?
    @State private var simulatedCall = false
    @State private var showingMap = false
    @State private var mapPosition: CLLocationCoordinate2D?
    private enum GPSField: Hashable { case latitude, longitude }
    @FocusState private var gpsFocus: GPSField?
    @State private var routePath = ""
    @State private var routeSpeed = "1"
    @State private var routeLoop = false
    @State private var routePlayback = RoutePlaybackState()
    @State private var routeStatus: GPSRouteStatus?
    private var routeRunning: Bool { routePlayback.isRunning || routeStatus?.active == true }
    private var routePaused: Bool { routeStatus.map { $0.state == .paused } ?? routePlayback.isPaused }
    private var monitorsRoute: Bool { running && selection.section == 1 && !model.usesCenterFixture }
    private struct GPSRouteStatus: Decodable {
        enum Phase: String, Decodable { case idle, playing, paused, finished, stopped }
        let state: Phase
        let progress: Double?
        var active: Bool { state == .playing || state == .paused }
    }
    struct PendingAction: Identifiable { let id = UUID(); let title: String; let detail: String; let method: String; let params: [String:Any] }
    init(model: CenterModel, id: String, initialRoot: Bool, initialSection: Int? = nil,
         selection: DeviceToolsSelection? = nil, onClose: @escaping () -> Void = {}) {
        self.model = model; self.id = id; self.onClose = onClose
        _selection = StateObject(wrappedValue: selection ?? DeviceToolsSelection(section: initialSection ?? (initialRoot ? 4 : 0)))
    }
    private func t(_ zh:String,_ en:String) -> String { model.text(zh,en) }
    private var running: Bool { model.devices.first(where:{$0.id == id})?.running == true }
    private func call(_ method:String,_ params:[String:Any] = [:], complete: ((Any) -> Void)? = nil) {
        guard !working else { return }
        let section = selection.section
        let reading = method.hasSuffix(".get")
        working = true; message = reading ? "" : t("处理中…", "Working…")
        var args = params; args["device"] = id
        model.call(method,args) { result in
            working = false
            switch result {
            case .success(let value): messages[section] = reading ? "" : t("操作完成。", "Completed."); complete?(value)
            case .failure(let error): messages[section] = OperationMessages.error(error.localizedDescription,language:model.language)
            }
        }
    }
    private func choose(_ types:[String], done:(URL)->Void) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = types.compactMap { UTType(filenameExtension:$0) }
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }; done(url)
    }
    private func readState(_ method: String, complete: @escaping (Any) -> Void) {
        guard !reads.contains(method) else { return }
        reads.insert(method)
        let section = selection.section
        model.call(method, ["device": id]) { result in
            reads.remove(method)
            switch result {
            case .success(let value): complete(value)
            case .failure(let error): messages[section] = OperationMessages.error(error.localizedDescription, language: model.language)
            }
        }
    }
    private func loadInitialState() {
        if selection.section == 8, !cameraLoaded,
           model.devices.contains(where: { $0.id == id && ($0.stopped || $0.running) }) {
            loadCamera()
        }
        guard running else { return }
        if selection.section == 0, !batteryLoaded { loadBattery() }
        if selection.section == 2, savedConnectivity == nil { loadNetwork() }
        if selection.section == 9, !developerLoaded { loadDeveloper() }
    }
    private func loadBattery() { readState("battery.get", complete: showBattery) }
    private func showBattery(_ value: Any) {
        guard let d = value as? [String:Any], let n = d["level"] as? Int, let c = d["charger"] as? String else { message = t("电池状态格式无效。", "Invalid battery response."); return }
        level = String(n); charger = c; batteryLoaded = true
    }
    private func loadNetwork() { readState("network.get", complete: showNetwork) }
    private func showNetwork(_ value: Any) {
        guard let d = value as? [String: Any], let w = d["wifi"] as? Bool,
              let m = d["mobile"] as? Bool, let speed = d["profile"] as? String else {
            message = t("网络状态格式无效。", "Invalid network response.")
            return
        }
        wifi = w; mobile = m; profile = speed
        savedConnectivity = connectivity
    }
    private func refreshRoute() {
        guard reads.insert("gps.route_status").inserted else { return }
        model.call("gps.route_status", ["device": id]) { result in
            reads.remove("gps.route_status")
            if running, case .success(let value) = result { showRoute(value) }
        }
    }
    private func showRoute(_ value: Any) {
        if let status = try? model.decode(value, as: GPSRouteStatus.self) { routeStatus = status }
    }
    private func readPacketLoss() {
        packetLossStatus = ""
        call("network.shaping.get") { value in showPacketLoss(value) }
    }
    private func showPacketLoss(_ value: Any, updateLoss: Bool = true, updateDNS: Bool = true) {
        guard let result = value as? [String: Any], let interfaces = result["interfaces"] as? [[String: Any]] else {
            packetLossStatus = ""
            message = t("丢包状态格式无效。", "Invalid packet loss response.")
            return
        }
        if updateLoss, let loss = result["loss_pct"] as? Double {
            packetLoss = String(format: "%g", loss)
            savedLoss = packetLoss
        }
        if updateDNS {
            if let dns = result["dns"] as? String { dnsMode = dns; savedDNS = dns }
            if let delay = result["dns_delay_ms"] as? Int { dnsDelay = String(delay); savedDNSDelay = dnsDelay }
        }
        packetLossStatus = interfaces.isEmpty
            ? t("没有活动的默认网络接口。", "No active default network interfaces.")
            : interfaces.compactMap { item in
                guard let name = item["name"] as? String, let loss = item["loss_pct"] as? Double else { return nil }
                return "\(name): \(String(format: "%g", loss))%"
            }.joined(separator: " · ")
    }
    var body: some View {
        WbWorkspace {
            WorkspaceTitlebar {
                WbWindowHeader(title: t("工具箱", "Toolbox")) {
                    HStack(spacing: 10) {
                        Text(t("目标引擎", "Target Engine")).font(.system(size: 12)).foregroundStyle(.secondary)
                        Picker(t("目标引擎", "Target Engine"), selection: Binding(
                            get: { id }, set: { next in
                                guard next != id else { return }
                                confirmToolDrafts(switching: true) { switchEngine(to: next) }
                            }
                        )) {
                            ForEach(model.devices) { device in Text(model.engineDisplayName(device)).tag(device.id) }
                        }.labelsHidden().frame(maxWidth: 220).fixedSize(horizontal: true, vertical: false).truncationMode(.middle).help(model.devices.first { $0.id == id }.map(model.engineDisplayName) ?? id).disabled(working)
                        let device = model.devices.first(where: { $0.id == id })
                        let color: Color = if device?.status.state == "crashed" { WbColor.negative }
                            else if device?.paused == true { WbColor.warning }
                            else if running { WbColor.positive }
                            else if device?.stopped == false { WbColor.accent }
                            else { WbColor.textTertiary }
                        HStack(spacing: 5) {
                            Circle().fill(color).frame(width: 7, height: 7)
                            Text(device?.statusText(language: model.language) ?? t("状态未知", "Unknown"))
                        }.font(.system(size: 11)).foregroundStyle(color)
                        if model.isStartingDevice(id) {
                            ProgressView().controlSize(.small)
                            Button(t("取消启动", "Cancel start")) { model.stop(id) }
                                .disabled(!model.canCancelStart(id))
                        } else if device?.stopped == true {
                            Button(t("启动此引擎", "Start this engine")) {
                                model.start(id, batchCompletion: { result in
                                    if case .failure(let error) = result { message = model.readable(error) }
                                })
                            }
                                .buttonStyle(WbPillButtonStyle(prominent: true))
                                .disabled(model.busy.contains(id))
                        }
                    }
                }
            }
        } navigation: {
            NativeSearchField(text: $toolSearch, placeholder: t("筛选工具", "Filter tools"), identifier: "device-tool-filter")
                .frame(height: 30).padding(.bottom, 8)
            navigation
        } detail: {
            VStack(spacing: 0) {
                Group {
                    if !visibleNavigationItems.contains(where: { $0.section == selection.section }) { Spacer() }
                    else if selection.section == 14, let device = model.devices.first(where: { $0.id == id }) {
                        FolderSyncView(model: model, device: device)
                    } else { toolPage }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if !message.isEmpty || draftNotice != nil {
                    Divider()
                    HStack(alignment: .center, spacing: 10) {
                        if !message.isEmpty {
                            ViewThatFits(in: .vertical) {
                                Text(message).fixedSize(horizontal: false, vertical: true)
                                ScrollView { Text(message).frame(maxWidth: .infinity, alignment: .leading) }
                            }.font(.callout).textSelection(.enabled).frame(maxHeight: 82).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if let draftNotice {
                            Text(draftNotice).font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, 20).frame(minHeight: 28)
                }
            }
        }
        .tint(WbColor.accent)
        .preferredColorScheme(model.colorScheme)
        .controlSize(.regular)
        .textFieldStyle(WbTextFieldStyle())
        .environment(\.locale,Locale(identifier:model.language == 0 ? "en" : "zh-Hans"))
        .onAppear { loadInitialState(); updateCloseAction() }
        .onChange(of: toolSearch) {
            let matches = visibleNavigationItems.compactMap(\.section)
            if !matches.contains(selection.section), let first = matches.first { selection.section = first }
        }
        .onChange(of: sensor) { values = "" }
        .onChange(of: working) { _ in updateCloseAction() }
        .onChange(of: rootDraft.dirty) { _ in updateCloseAction() }
        .onChange(of: cameraDirty) { _ in updateCloseAction() }
        .onChange(of: networkDraft) { _ in updateCloseAction() }
        .onChange(of: selection.section) { section in
            if section != 3 { stopLogStream() }
            loadInitialState()
        }
        .onChange(of:running) { value in
            if !value {
                stopLogStream()
                routePlayback.stop(routePlayback.token)
                routeStatus = nil
                savedConnectivity = nil
                simulatedCall = false
                testSIMEnabled = false
                developerLoaded = false
                fingerprintReady = false
                fingerprintNeedsRestart = false
            }
            loadInitialState()
        }
        .task(id: monitorsRoute) {
            guard monitorsRoute else { return }
            while !Task.isCancelled {
                refreshRoute()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .onChange(of: cameraEdits.draft) { _ in if cameraDirty { message = "" } }
        .onChange(of:logStream.active) { active in if !active { followLog = false } }
        .onDisappear { stopLogStream(); selection.requestClose = nil }
        .alert(item:$pending) { action in
            Alert(title:Text(action.title), message:Text(action.detail), primaryButton:.destructive(Text(t("继续", "Continue"))) {
                call(action.method, action.params) { _ in model.refresh() }
            }, secondaryButton:.cancel(Text(t("取消", "Cancel"))))
        }
    }

    // MARK: - Shell (visual layer only)

    private var toolTitles: [String] {
        PaletteTool.allCases.map { $0.title(t) }
    }

    private var toolDescriptions: [String] {
        [t("模拟引擎电量与充电状态。", "Simulate charge and charging state."),
         model.usesCenterFixture ? t("设置位置或回放路线。", "Set a location or play a route.") : t("设置引擎的 GPS 位置。", "Set the engine’s GPS location."),
         t("控制网络连接、代理和 DNS。", "Control connectivity, proxy and DNS."),
         t("查看并筛选引擎日志。", "View and filter engine logs."),
         t("管理 Root、证书和系统属性。", "Manage root, certificates and system properties."),
         t("模拟来电、短信与蜂窝信号。", "Simulate calls, SMS messages and cellular signal."),
         t("在 Mac 和引擎间传递文字。", "Transfer text between your Mac and engine."),
         t("测试已注册和未注册的指纹。", "Test enrolled and unrecognized fingerprints."),
         t("配置前后置摄像头来源。", "Choose sources for the front and back cameras."),
         t("检查触摸反馈、布局与动画。", "Inspect touch feedback, layouts and animations."),
         t("控制引擎的 Mac 实时麦克风和音频输入。", "Control Mac microphone and audio input for the engine."),
         t("将引擎画面和声音录制为 MP4。", "Save the engine screen and sound as an MP4."),
         t("模拟引擎传感器读数。", "Simulate engine sensor readings."),
         t("读取和修改此引擎的标识。", "Read and change this engine's identifiers."),
         t("查看共享目录与文件夹同步。", "View the shared folder and folder sync.")]
    }

    private func updateCloseAction() {
        selection.requestClose = working || cameraDirty || networkDraft || rootDraft.dirty ? { close in confirmToolDrafts(then: close) } : nil
        selection.window?.isDocumentEdited = cameraDirty || networkDraft || rootDraft.dirty
    }

    private func confirmToolDrafts(switching: Bool = false, then proceed: @escaping () -> Void) {
        guard !working else { message = t("正在完成当前操作，请稍候。", "Finishing the current operation. Please wait."); return }
        if rootDraft.dirty {
            let alert = NSAlert()
            let name = model.devices.first { $0.id == id }.map(model.engineDisplayName) ?? id
            alert.messageText = t("保存“\(name)”的引擎标识？", "Save build identity for “\(name)”?")
            alert.informativeText = t("保存后下次冷启动生效。", "Changes apply at the next cold start.")
            alert.addButton(withTitle: t("继续编辑", "Keep Editing"))
            alert.addButton(withTitle: t("保存", "Save"))
            alert.addButton(withTitle: t("放弃", "Discard"))
            let decide: (NSApplication.ModalResponse) -> Void = { response in
                if response == .alertSecondButtonReturn {
                    let values = rootDraft.fields.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
                    call("device.props.set", ["props": values]) { _ in
                        rootDraft.editing = false
                        confirmToolDrafts(switching: switching, then: proceed)
                    }
                } else if response == .alertThirdButtonReturn {
                    rootDraft.editing = false
                    confirmToolDrafts(switching: switching, then: proceed)
                }
            }
            if let window = selection.window { alert.beginSheetModal(for: window, completionHandler: decide) }
            else { decide(alert.runOwnedModal()) }
            return
        }
        confirmCameraDraft(switching: switching) {
            guard networkDraft else { proceed(); return }
            let alert = NSAlert()
            alert.messageText = t("放弃未应用的网络更改？", "Discard unapplied network changes?")
            alert.addButton(withTitle: t("继续编辑", "Keep Editing"))
            alert.addButton(withTitle: t("放弃更改", "Discard Changes")).keyEquivalent = ""
            let decide: (NSApplication.ModalResponse) -> Void = { response in
                if response == .alertSecondButtonReturn { proceed() }
            }
            if let window = selection.window {
                DispatchQueue.main.async {
                    guard window.attachedSheet == nil else { return }
                    alert.beginSheetModal(for: window, completionHandler: decide)
                }
            } else { decide(alert.runOwnedModal()) }
        }
    }

    private func confirmCameraDraft(switching: Bool = false, then proceed: @escaping () -> Void) {
        guard !working else { return }
        guard cameraDirty else { proceed(); return }
        let alert = NSAlert()
        alert.messageText = t("应用摄像头修改？", "Apply Camera Changes?")
        alert.informativeText = t("放弃后，尚未应用的摄像头修改会丢失。", "Discarding removes the unapplied camera changes.")
        alert.addButton(withTitle: switching ? t("应用并切换", "Apply and Switch") : t("应用并关闭", "Apply and Close"))
            .isEnabled = !mixedCameraDefaults || model.usesCenterFixture
        alert.addButton(withTitle: t("放弃", "Discard")).keyEquivalent = ""
        alert.addButton(withTitle: t("继续编辑", "Keep Editing")).keyEquivalent = "\u{1b}"
        func decide(_ response: NSApplication.ModalResponse) {
            if response == .alertFirstButtonReturn { applyCamera(then: proceed) }
            if response == .alertSecondButtonReturn { proceed() }
        }
        if let window = selection.window {
            guard window.attachedSheet == nil else { return }
            alert.beginSheetModal(for: window, completionHandler: decide)
        } else { decide(alert.runOwnedModal()) }
    }

    private func switchEngine(to next: String) {
        guard let device = model.devices.first(where: { $0.id == next }) else { return }
        let owner = NSApp.keyWindow?.parent ?? model.centerWindow
        let section = selection.section
        onClose()
        DispatchQueue.main.async { model.openAdvanced(next, name: device.name, section: section, relativeTo: owner) }
    }

    private var visibleNavigationItems: [DeviceToolNavigationItem] {
        let items: [DeviceToolNavigationItem] = [
            .init(section: nil, title: t("环境模拟", "Environment")),
            .init(section: 0, title: toolTitles[0], symbol: WbIcon.battery),
            .init(section: 1, title: toolTitles[1], symbol: WbIcon.location),
            .init(section: 2, title: toolTitles[2], symbol: WbIcon.network),
            .init(section: 5, title: toolTitles[5], symbol: "phone"),
            .init(section: nil, title: t("输入与外设", "Input & Peripherals")),
            .init(section: 6, title: toolTitles[6], symbol: "doc.on.clipboard"),
            .init(section: 12, title: toolTitles[12], symbol: "sensor"),
            .init(section: 7, title: toolTitles[7], symbol: "touchid"),
            .init(section: 8, title: toolTitles[8], symbol: "camera"),
            .init(section: 10, title: toolTitles[10], symbol: "mic"),
            .init(section: nil, title: t("文件与媒体", "Files & Media")),
            .init(section: 14, title: toolTitles[14], symbol: "folder"),
            .init(section: 11, title: toolTitles[11], symbol: "video"),
            .init(section: nil, title: t("开发与调试", "Development")),
            .init(section: 3, title: toolTitles[3], symbol: WbIcon.logcat),
            .init(section: 4, title: toolTitles[4], symbol: WbIcon.rootTab),
            .init(section: 13, title: toolTitles[13], symbol: "person.text.rectangle"),
            .init(section: 9, title: toolTitles[9], symbol: "hammer")
        ]
        let query = toolSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        var sectionMatches = false
        return query.isEmpty ? items : items.filter { item in
            if let section = item.section, let tool = PaletteTool(rawValue: section) {
                return sectionMatches || item.title.localizedCaseInsensitiveContains(query)
                    || tool.searchTerms.localizedCaseInsensitiveContains(query)
            }
            sectionMatches = item.title.localizedCaseInsensitiveContains(query)
            return sectionMatches
        }
    }
    private var navigation: some View {
        let visibleItems = visibleNavigationItems
        return Group {
            if visibleItems.isEmpty {
                VStack(spacing: 8) {
                    Text(t("没有匹配的工具", "No matching tools")).font(.caption).foregroundStyle(.secondary)
                    Button(t("清除筛选", "Clear Filter")) { toolSearch = "" }
                        .buttonStyle(.link)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 14)
            } else {
                CompactDeviceToolsSidebar(items: visibleItems, selection: $selection.section, label: t("工具箱分类", "Toolbox categories"))
            }
        }
    }

    private var toolPage: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(toolTitles[selection.section]).font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(WbColor.textPrimary)
                    Text(toolDescriptions[selection.section]).font(.system(size: 12))
                        .foregroundStyle(WbColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                if !running && selection.section != 4 && selection.section != 8 && selection.section != 10 && selection.section != 7 {
                    Label(t("启动引擎后可调整此项设置。", "Start the engine to adjust these settings."), systemImage: WbIcon.info)
                        .font(.system(size: 12)).foregroundStyle(WbColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if selection.section == 5 {
                    Picker(t("模拟类型", "Simulation"), selection: $composingSMS) {
                        Text(t("电话", "Call")).tag(false)
                        Text(t("短信", "SMS")).tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                }
                selectedTool
                    .disabled(working || (!running && selection.section != 4 && selection.section != 8 && selection.section != 10 && selection.section != 7))
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .toggleStyle(.switch)
        .labeledContentStyle(DeviceToolFieldStyle())
        .id(selection.section)
        .accessibilityIdentifier("device-tools-page")
    }

    @ViewBuilder
    private var selectedTool: some View {
        switch selection.section {
        case 0:
            DeviceToolPageGroup { battery } footer: { batteryActions }
        case 1: gps
        case 2, 12, 13: networkAndSensors
        case 3:
            DeviceToolPageGroup { logs }
        case 4: RootDevToolsView(model: model, id: id, running: running, embedded: true, draft: rootDraft)
        case 10: MicrophoneToolsView(model: model, id: id)
        case 11:
            DeviceToolPageGroup {
                LabeledContent(t("引擎音频", "Engine audio")) {
                    Toggle(t("MP4 包含引擎音频", "Include engine audio in MP4"), isOn: Binding(get: { model.recordAudio }, set: { model.setRecordAudio($0) })).disabled(model.recording.contains(id))
                }
                LabeledContent(t("无窗口后台录制（静音）", "Headless recording (silent)")) {
                    HStack(spacing: 8) {
                        Picker("", selection: $headlessRecordSeconds) {
                            Text(t("5 秒", "5s")).tag(5)
                            Text(t("10 秒", "10s")).tag(10)
                            Text(t("30 秒", "30s")).tag(30)
                            Text(t("60 秒", "60s")).tag(60)
                        }
                        .labelsHidden()
                        .wbDropdownStyle()
                        .frame(width: 96)
                        Button(t("后台录制 MP4…", "Record headless MP4…")) {
                            model.recordHeadless(device: id, seconds: headlessRecordSeconds)
                        }
                        .buttonStyle(WbPillButtonStyle())
                        .disabled(!running || model.busy.contains(id) || model.recording.contains(id))
                    }
                }
            } footer: {
                DeviceToolActions {
                    Button(model.recording.contains(id) ? t("停止录屏", "Stop recording") : t("开始录屏", "Start recording")) {
                        model.toggleRecording(device: id)
                    }.buttonStyle(WbPillButtonStyle(prominent: true))
                }
            }
        case 5: phoneTools
        case 6:
            DeviceToolPageGroup { clipboardTools }
        case 7:
            DeviceToolPageGroup { fingerprintTools }
        case 8:
            DeviceToolPageGroup { cameraTools }
                footer: {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(t("来源配置在下次启动引擎时生效。前后均选择系统默认即可恢复两侧摄像头。",
                               "Sources apply the next time the engine starts. Choose Engine default on both sides to restore the system cameras."))
                            .font(.caption).foregroundStyle(.secondary)
                        DisclosureGroup(t("兼容性与系统校验", "Compatibility and System Verification")) {
                            Text(cameraCompatibility).font(.caption).foregroundStyle(.secondary)
                        }
                        cameraActions
                    }
                }
        default:
            DeviceToolPageGroup { developerTools } footer: { developerActions }
        }
    }

    private func refreshLog() {
        guard !logLoading else { return }
        logLoading = true
        let filters = LogFilter.arguments(filter,level:logLevel)
        var args:[String:Any] = ["device":id, "lines":500]
        if !filters.isEmpty { args["filter"] = filters }
        model.call("logcat.dump",args) { result in
            logLoading = false
            switch result {
            case .success(let value):
                if let text = value as? String { log = text }
                else if let data = value as? [String:Any], let text = data["text"] as? String { log = text }
                else if let data = value as? [String:Any], let lines = data["lines"] as? [String] { log = lines.joined(separator:"\n") }
                else { log = String(describing:value) }
            case .failure(let error):
                message = OperationMessages.error(error.localizedDescription,language:model.language)
            }
        }
    }
    private func stopLogStream() {
        if logStream.active { log = logStream.text }
        followLog = false
        logStream.stop()
    }
    private func toolField(_ title: String, placeholder: String, text: Binding<String>, width: CGFloat = 220, alignment: TextAlignment = .leading) -> some View {
        LabeledContent(title) {
            TextField("", text: text, prompt: Text(placeholder))
                .frame(width: width).multilineTextAlignment(alignment).accessibilityLabel(title)
        }
    }

    private func sensorTitle(_ value: String) -> String {
        switch value {
        case "acceleration": return t("加速度", "Acceleration")
        case "gyroscope": return t("陀螺仪", "Gyroscope")
        case "magnetic_field": return t("磁场", "Magnetic field")
        case "temperature": return t("温度", "Temperature")
        case "proximity": return t("距离", "Proximity")
        case "light": return t("环境光", "Ambient light")
        case "pressure": return t("气压", "Pressure")
        case "humidity": return t("相对湿度", "Relative humidity")
        default: return value
        }
    }
    // Units match the public AOSP emulator SensorType comments in miko-proto.
    private var sensorHint: String {
        let units = ["acceleration": "m/s²", "gyroscope": "rad/s", "magnetic_field": "µT",
                     "temperature": "°C", "proximity": "cm", "light": "lx", "pressure": "hPa", "humidity": "%"]
        let unit = units[sensor] ?? ""
        return ["acceleration", "gyroscope", "magnetic_field"].contains(sensor)
            ? t("按 X、Y、Z 顺序输入三个数值，用逗号分隔。单位：\(unit)。", "Enter X, Y, Z separated by commas. Unit: \(unit).")
            : t("输入一个数值。单位：\(unit)。", "Enter one value. Unit: \(unit).")
    }

    private var batteryCharge: Int? {
        guard let charge = Int(level), (0...100).contains(charge) else { return nil }
        return charge
    }

    private var battery: some View {
        Group {
            LabeledContent(t("电量（0–100）", "Charge (0–100)")) {
                TextField("", text: $level).frame(width: 110)
                    .accessibilityLabel(t("电量（0–100）", "Charge (0–100)"))
                    .accessibilityIdentifier("battery-charge")
            }
            if batteryLoaded && batteryCharge == nil {
                Text(t("电量必须为 0–100 的整数。", "Charge must be an integer from 0 to 100."))
                    .font(.caption).foregroundStyle(.red)
            }
            Divider()
            LabeledContent(t("充电方式", "Charger")) {
                Picker("", selection: $charger) {
                    Text(t("未连接", "None")).tag("none"); Text("AC").tag("ac")
                    Text("USB").tag("usb"); Text(t("无线", "Wireless")).tag("wireless")
                }.wbDropdownStyle().labelsHidden().frame(width: 180).accessibilityLabel(t("充电方式", "Charger"))
            }
        }
    }
    private var batteryActions: some View {
        DeviceToolActions {
            Button(t("读取状态", "Read status"), action: loadBattery).disabled(reads.contains("battery.get"))
            Button(t("恢复默认", "Restore defaults")) {
                call("battery.reset", complete: showBattery)
            }.disabled(!batteryLoaded || reads.contains("battery.get"))
            Button(t("应用", "Apply")) {
                guard let n = batteryCharge else { return }
                call("battery.set", ["level": n, "charger": charger], complete: showBattery)
            }.buttonStyle(WbPillButtonStyle(prominent: true)).disabled(!batteryLoaded || batteryCharge == nil || reads.contains("battery.get"))
        }
    }

    private var gps: some View {
        Group {
            Picker(t("定位方式", "GPS task"), selection: $gpsMode) {
                Text(t("设置位置", "Set location")).tag(0)
                Text(t("路线回放", "Route playback")).tag(1)
            }.pickerStyle(.segmented).labelsHidden()
            if gpsMode == 1 {
                routeTools
            } else {
                DeviceToolPageGroup {
                    HStack(spacing: WbSpace.md) {
                        Button(t("地图选点…", "Pick on map…"), systemImage: "map", action: openMap)
                            .buttonStyle(WbPillButtonStyle()).disabled(reads.contains("gps.get"))
                        Button(t("地图服务设置…", "Map Service Settings…")) {
                            model.settingsCategory = 5
                            model.present(.settings)
                        }.buttonStyle(.link)
                    }
                    HStack(alignment: .top, spacing: WbSpace.lg) {
                        coordinateField(.latitude)
                        coordinateField(.longitude)
                    }
                    DisclosureGroup(t("位置参数", "Location parameters")) {
                        VStack(alignment: .leading, spacing: 8) {
                            toolField(t("海拔（米）", "Altitude (m)"), placeholder: "0", text: $gpsAltitude, width: 180, alignment: .trailing)
                            toolField(t("精度（米）", "Accuracy (m)"), placeholder: "10", text: $gpsAccuracy, width: 180, alignment: .trailing)
                            toolField(t("速度（米/秒）", "Speed (m/s)"), placeholder: "0", text: $gpsSpeed, width: 180, alignment: .trailing)
                            toolField(t("方向（°）", "Bearing (°)"), placeholder: "0 … 359", text: $gpsBearing, width: 180, alignment: .trailing)
                        }.padding(.top, 8)
                    }
                } footer: {
                    DeviceToolActions {
                        Button(model.usesCenterFixture ? t("读取当前位置", "Read current location") : t("读取已设置的位置", "Read set location")) {
                            call("gps.get") { value in
                                guard let data = value as? [String: Any] else { return }
                                lat = (data["latitude"] as? Double).map { String($0) } ?? ""
                                lon = (data["longitude"] as? Double).map { String($0) } ?? ""
                                gpsAltitude = (data["altitude"] as? Double).map { String($0) } ?? "0"
                                gpsAccuracy = (data["accuracy"] as? Double).map { String($0) } ?? "10"
                                gpsSpeed = (data["speed"] as? Double).map { String($0) } ?? "0"
                                gpsBearing = (data["bearing"] as? Double).map { String($0) } ?? "0"
                                if lat.isEmpty { message = t("当前没有设置位置覆盖。", "No location override is set.") }
                            }
                        }
                        if !model.usesCenterFixture {
                            Button(t("清除位置覆盖", "Clear location override")) {
                                call("gps.reset") { _ in
                                    lat = ""; lon = ""
                                    gpsAltitude = "0"; gpsAccuracy = "10"; gpsSpeed = "0"; gpsBearing = "0"
                                    message = t("已清除位置覆盖。", "Cleared the location override.")
                                }
                            }
                        }
                        Button(t("设置位置", "Set location"), action: submitCoordinates)
                            .buttonStyle(WbPillButtonStyle(prominent: true))
                            .disabled(lat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || lon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .sheet(isPresented: $showingMap) {
            GPSMapSheet(model: model, initialPosition: mapPosition, tileURL: model.tileURL) { latitude, longitude in
                lat = String(format: "%.4f", latitude)
                lon = String(format: "%.4f", longitude)
                guard let parameters = gpsParameters(latitude: latitude, longitude: longitude) else { return }
                call("gps.set", parameters) { _ in
                    message = t("已设置位置：纬度 \(lat)，经度 \(lon)。", "Location set: latitude \(lat), longitude \(lon).")
                }
            }
            .environment(\.locale, Locale(identifier:model.language == 0 ? "en" : "zh-Hans"))
        }
    }

    private func coordinate(_ value: String, limit: Double) -> Double? {
        guard let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              (-limit...limit).contains(number) else { return nil }
        return number
    }

    private func coordinateField(_ field: GPSField) -> some View {
        let isLatitude = field == .latitude
        let title = isLatitude ? t("纬度（°）", "Latitude (°)") : t("经度（°）", "Longitude (°)")
        let limit = isLatitude ? 90.0 : 180.0
        let range = isLatitude ? "−90 … 90" : "−180 … 180"
        let value = isLatitude ? lat : lon
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(title, text: isLatitude ? $lat : $lon, prompt: Text(range))
                .labelsHidden().focused($gpsFocus, equals: field)
                .accessibilityLabel(title)
                .onSubmit(submitCoordinates)
            if coordinate(value, limit: limit) == nil, !lat.isEmpty || !lon.isEmpty {
                let hint = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? t("请输入坐标", "Enter a coordinate")
                    : t("允许范围：\(range)", "Allowed range: \(range)")
                Text(hint).font(.caption).foregroundStyle(WbColor.negative)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(width: 156, alignment: .leading)
    }

    private func submitCoordinates() {
        guard let latitude = coordinate(lat, limit: 90) else { gpsFocus = .latitude; return }
        guard let longitude = coordinate(lon, limit: 180) else { gpsFocus = .longitude; return }
        guard let parameters = gpsParameters(latitude: latitude, longitude: longitude) else { return }
        call("gps.set", parameters)
    }

    private func openMap() {
        if let latitude = coordinate(lat, limit: 90), let longitude = coordinate(lon, limit: 180) {
            mapPosition = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            showingMap = true
            return
        }
        reads.insert("gps.get")
        model.call("gps.get", ["device": id]) { result in
            reads.remove("gps.get")
            mapPosition = nil
            switch result {
            case .success(let value):
                if let data = value as? [String: Any],
                   let latitude = data["latitude"] as? Double, let longitude = data["longitude"] as? Double {
                    mapPosition = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
                }
            case .failure(let error): message = model.readable(error)
            }
            if selection.section == 1, gpsMode == 0 { showingMap = true }
        }
    }

    private func gpsParameters(latitude: Double, longitude: Double) -> [String: Any]? {
        guard let altitude = Double(gpsAltitude), altitude.isFinite,
              let accuracy = Double(gpsAccuracy), accuracy.isFinite, accuracy >= 1,
              let speed = Double(gpsSpeed), speed.isFinite, speed >= 0,
              let bearing = Double(gpsBearing), bearing.isFinite, (0..<360).contains(bearing) else {
            message = t("请输入有效的海拔、不小于 1 米的精度、非负速度和 0 到 360 度之间的方向。",
                        "Enter a valid altitude, accuracy of at least 1 metre, nonnegative speed and bearing from 0 to under 360 degrees.")
            return nil
        }
        return ["latitude": latitude, "longitude": longitude, "altitude": altitude,
                "accuracy": accuracy, "speed": speed, "bearing": bearing]
    }

    private var routeTools: some View {
        DeviceToolPageGroup(t("路线回放", "Route playback")) {
            HStack {
                Button(t("选择 GPX / KML", "Choose GPX / KML")) { choose(["gpx", "kml"]) { routePath = $0.path } }
                    .buttonStyle(WbPillButtonStyle())
                Text(routePath.isEmpty ? t("未选择文件", "No file selected") : URL(fileURLWithPath: routePath).lastPathComponent)
                    .lineLimit(1)
            }
            .disabled(routeRunning)
            Group {
                toolField(t("速度倍率", "Speed"), placeholder: "1", text: $routeSpeed, width: 110, alignment: .trailing)
                Toggle(t("循环", "Loop"), isOn: $routeLoop)
            }
            .disabled(routeRunning)
            if let routeStatus, routeStatus.state != .idle, let progress = routeStatus.progress {
                ProgressView(value: progress) {
                    HStack {
                        Text(routePhaseTitle(routeStatus.state))
                        Spacer()
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                    }
                }
            }
            DeviceToolActions {
                if routeRunning {
                    Button(routePaused ? t("继续", "Resume") : t("暂停", "Pause")) {
                        let paused = !routePaused
                        let token = routePlayback.token
                        call("gps.route_control", ["paused": paused]) { value in
                            showRoute(value)
                            routePlayback.setPaused(paused, token: token)
                        }
                    }
                    Button(t("停止", "Stop")) {
                        let token = routePlayback.token
                        call("gps.route_stop") { value in
                            showRoute(value)
                            routePlayback.stop(token)
                        }
                    }
                } else {
                    Button(t("播放", "Play"), action: playRoute)
                        .buttonStyle(WbPillButtonStyle(prominent: true)).disabled(routePath.isEmpty)
                }
            }
        }.disabled(!running || working)
    }

    private func routePhaseTitle(_ phase: GPSRouteStatus.Phase) -> String {
        switch phase {
        case .idle: return ""
        case .playing: return t("播放中", "Playing")
        case .paused: return t("已暂停", "Paused")
        case .finished: return t("已完成", "Finished")
        case .stopped: return t("已停止", "Stopped")
        }
    }

    private func playRoute() {
        guard let speed = OperationMessages.routeSpeed(routeSpeed) else {
            message = t("请输入大于 0 且不超过 64 的速度倍率。", "Enter a speed greater than 0 and no greater than 64.")
            return
        }
        let token = routePlayback.start()
        routeStatus = nil
        message = ""
        model.call("gps.route", ["device": id, "path": routePath, "speed": speed, "loop": routeLoop]) { result in
            guard token == routePlayback.token else { return }
            routePlayback.complete(token)
            switch result {
            case .success(let value):
                showRoute(value)
                message = t("路线播放结束。", "Route playback ended.")
            case .failure(let error):
                message = OperationMessages.error(error.localizedDescription, language: model.language)
            }
        }
    }

    private var networkAndSensors: some View {
        Group {
            if selection.section == 2 {
            DeviceToolPageGroup {
                Group {
                    Toggle("Wi-Fi", isOn: $wifi)
                    Toggle(t("移动数据", "Mobile data"), isOn: $mobile)
                    LabeledContent(t("网络速度", "Network speed")) {
                        Picker("", selection: $profile) {
                            ForEach(["full", "nr", "lte", "hspa", "umts", "edge", "gprs"], id: \.self) { value in
                                Text(value == "full" ? t("不限速", "Unrestricted") : value == "nr" ? "5G" : value.uppercased()).tag(value)
                            }
                        }.wbDropdownStyle().labelsHidden().frame(width: 180).accessibilityLabel(t("网络速度", "Network speed"))
                    }
                }.disabled(!running || working || savedConnectivity == nil || reads.contains("network.get"))
                if connectivityDraft {
                    Text(t("有未应用的网络更改", "Unapplied network changes")).font(.caption).foregroundStyle(.secondary)
                }
                DeviceToolActions {
                    Button(t("读取网络状态", "Read network status"), action: loadNetwork)
                        .disabled(reads.contains("network.get") || connectivityDraft)
                    Button(t("应用网络连接", "Apply Connectivity")) {
                        guard let saved = savedConnectivity else { return }
                        let requested = connectivity
                        var params: [String: Any] = [:]
                        if saved.wifi != requested.wifi { params["wifi"] = requested.wifi }
                        if saved.mobile != requested.mobile { params["mobile"] = requested.mobile }
                        if saved.profile != requested.profile { params["profile"] = requested.profile }
                        call("network.set", params) { value in
                            showNetwork(value)
                            if savedConnectivity != requested {
                                message = t("引擎尚未达到所选网络状态，请稍后重新读取。", "The engine has not reached the selected network state. Read it again shortly.")
                            }
                        }
                    }.buttonStyle(WbPillButtonStyle(prominent: true)).disabled(!connectivityDraft)
                }
                .disabled(!running || working)
            } header: { Text(t("网络连接", "Connectivity")).id("device-tool-2") }
            Divider()
            DeviceToolPageGroup(t("引擎 HTTP 代理", "Engine HTTP proxy")) {
                Group {
                    toolField(t("代理主机", "Proxy host"), placeholder: "127.0.0.1", text: $proxyHost)
                    toolField(t("端口", "Port"), placeholder: "1–65535", text: $proxyPort, width: 110, alignment: .trailing)
                }
                DeviceToolActions {
                    Button(t("读取代理", "Read proxy")) { call("network.proxy.get") { value in
                        if let d = value as? [String:Any] { proxyHost = d["host"] as? String ?? ""; proxyPort = (d["port"] as? Int).map { String($0) } ?? "" }
                    } }
                    Button(t("设置代理", "Set proxy")) {
                        guard !proxyHost.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, let port = Int(proxyPort), (1...65535).contains(port) else { message = t("请输入有效的代理主机和端口。", "Enter a valid proxy host and port."); return }
                        call("network.proxy.set",["host":proxyHost,"port":port])
                    }
                    Button(t("清除代理", "Clear proxy")) { call("network.proxy.clear") { _ in proxyHost = ""; proxyPort = "" } }
                }
                .disabled(!running || working)
            }
            Divider()
            networkFaults
            }
            if selection.section == 13 {
            DeviceToolPageGroup(t("设备属性", "Device Properties")) {
                if !model.usesCenterFixture {
                    Text(t("系统值与各应用读取的值可能不同。修改需要完整 Root，会重启 Android 并关闭正在运行的应用；之后新安装的应用会生成自己的 ID。", "The system ID may differ from app IDs. Changing it requires full Root and restarts Android, closing running apps; apps installed later receive their own IDs."))
                        .font(.caption).foregroundStyle(WbColor.textSecondary)
                }
                Group {
                    toolField("Android ID", placeholder: "0123456789abcdef", text: $androidID)
                    LabeledContent("IMEI", value: imei.isEmpty ? "—" : imei)
                    if model.usesCenterFixture {
                        Text(t("修改 Android ID 需要 Root，并会重启 Android 框架；IMEI 为只读。", "Changing Android ID requires root and restarts the Android framework. IMEI is read-only."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                DeviceToolActions {
                    Button(t("读取标识", "Read identifiers")) {
                        call("identity.get") { value in
                            if let result = value as? [String: Any] {
                                androidID = result["android_id"] as? String ?? ""
                                imei = result["imei"] as? String ?? ""
                            }
                        }
                    }
                    Button(t("设置 Android ID", "Set Android ID")) {
                        call("identity.set", ["android_id": androidID]) { value in
                            if let result = value as? [String: Any] { androidID = result["android_id"] as? String ?? androidID }
                        }
                    }.disabled(androidID.isEmpty)
                }.disabled(!running || working)
            }
            }
            if selection.section == 12 {
            DeviceToolPageGroup(t("传感器", "Sensors")) {
                if !model.usesCenterFixture {
                    DeviceToolActions {
                        Button(t("摇一摇", "Shake")) { call("sensor.shake") }
                    }
                    Text(t("设置后，引擎的传感器保持当前或指定的数值；点击恢复或停止引擎后重新使用系统读数。", "While set, this engine's sensors keep their current or specified values. Restore or stop the engine to resume system readings."))
                        .font(.caption).foregroundStyle(WbColor.textSecondary)
                }
                Group {
                    LabeledContent(t("传感器", "Sensor")) {
                        Picker("", selection: $sensor) {
                            ForEach(["acceleration","gyroscope","magnetic_field","temperature","proximity","light","pressure","humidity"], id: \.self) { value in Text(sensorTitle(value)).tag(value) }
                        }.wbDropdownStyle().labelsHidden().frame(width: 180).accessibilityLabel(t("传感器", "Sensor"))
                    }
                    Text(sensorHint).font(.caption).foregroundStyle(WbColor.textSecondary)
                    toolField(t("传感器数值", "Sensor values"), placeholder: ["acceleration", "gyroscope", "magnetic_field"].contains(sensor) ? "0, 0, 0" : "0", text: $values)
                    DeviceToolActions {
                        Button(t("读取", "Read")) { call("sensor.get",["sensor":sensor]) { value in if let d = value as? [String:Any], let v = d["values"] as? [Double] { values = v.map { String($0) }.joined(separator:", ") } } }
                        Button(t("设置", "Set")) {
                            let numbers = values.split(separator:",").compactMap { Double($0.trimmingCharacters(in:.whitespaces)) }
                            let expected = ["acceleration","gyroscope","magnetic_field"].contains(sensor) ? 3 : 1
                            guard numbers.count == expected, numbers.allSatisfy({ $0.isFinite }), values.split(separator:",").count == expected else { message = t("传感器数值数量或格式不正确。", "Invalid sensor values or count."); return }
                            call("sensor.set",["sensor":sensor,"values":numbers])
                        }
                        if !model.usesCenterFixture {
                            Button(t("恢复传感器", "Restore sensors")) { call("sensor.reset") }
                        }
                    }
                }.disabled(!running || working)
            }
            }
        }
    }
    private var networkFaults: some View {
        DeviceToolPageGroup(t("网络故障模拟", "Network faults")) {
            Text(t("模拟 Avo 虚拟网卡的出站丢包和 DNS 异常。需要 Android Root 与 netem，设置会在启动后恢复。", "Simulates outgoing loss and DNS faults on the Avo virtual network. Requires Android root and netem. Settings are restored after boot."))
                .font(.caption).foregroundStyle(.secondary)
            DeviceToolActions {
                Button(t("读取故障模拟状态", "Read shaping status")) { readPacketLoss() }
                    .disabled(shapingDraft)
            }
            if !packetLossStatus.isEmpty { Text(packetLossStatus).font(.caption).foregroundStyle(.secondary) }
            toolField(t("丢包率（%）", "Packet loss (%)"), placeholder: "0–100", text: $packetLoss, width: 110, alignment: .trailing)
            DeviceToolActions {
                Button(t("清除丢包", "Clear loss")) {
                    packetLossStatus = ""
                    call("network.shaping.set", ["loss_pct": 0]) { value in showPacketLoss(value, updateDNS: false) }
                }
                Button(t("应用丢包", "Apply loss")) {
                    guard let loss = PacketLoss.parse(packetLoss) else {
                        message = t("请输入 0–100 的丢包率。", "Enter a packet loss percentage from 0 to 100."); return
                    }
                    packetLossStatus = ""
                    call("network.shaping.set", ["loss_pct": loss]) { value in showPacketLoss(value, updateDNS: false) }
                }
            }
            Divider()
            LabeledContent("DNS") {
                Picker("DNS", selection: $dnsMode) {
                    Text(t("正常", "Normal")).tag("normal")
                    Text(t("延迟", "Slow")).tag("slow")
                    Text(t("失败", "Fail")).tag("fail")
                }.wbDropdownStyle().labelsHidden().frame(width: 180)
            }
            if dnsMode == "slow" {
                toolField(t("DNS 延迟（毫秒）", "DNS delay (ms)"), placeholder: "1–30000", text: $dnsDelay, width: 110, alignment: .trailing)
            }
            DeviceToolActions {
                Button(t("应用 DNS", "Apply DNS")) {
                    var params: [String: Any] = ["dns": dnsMode]
                    if dnsMode == "slow" {
                        guard let delay = Int(dnsDelay), (1...30000).contains(delay) else {
                            message = t("请输入 1–30000 毫秒的 DNS 延迟。", "Enter a DNS delay between 1 and 30000 ms."); return
                        }
                        params["dns_delay_ms"] = delay
                    }
                    call("network.shaping.set", params) { value in showPacketLoss(value, updateLoss: false) }
                }
            }
        }
    }

    private var logs: some View {
        Group {
            LabeledContent(t("过滤条件", "Filter")) {
                NativeSearchField(text: $filter,
                                  placeholder: t("例如 ActivityManager:I", "e.g. ActivityManager:I"),
                                  identifier: "logcat-search")
                    .frame(width: 220, height: 30)
            }
            .disabled(followLog)
            LabeledContent(t("级别", "Level")) {
                Picker("", selection: $logLevel) {
                    Text(t("全部", "All")).tag("")
                    ForEach(["V", "D", "I", "W", "E", "F"], id: \.self) { Text($0).tag($0) }
                }.wbDropdownStyle().labelsHidden().frame(width: 180).disabled(followLog)
                    .accessibilityLabel(t("级别", "Level"))
            }
            Toggle(t("实时跟随", "Follow live"), isOn: $followLog)
                .onChange(of: followLog) { enabled in
                    if enabled {
                        logStream.start(executable: model.centerExecutable, device: id, filters: LogFilter.arguments(filter, level: logLevel))
                        if !logStream.active { followLog = false }
                    } else { stopLogStream() }
                }
            DeviceToolActions {
                if logLoading { ProgressView().controlSize(.small) }
                Button(t("刷新", "Refresh"), action: refreshLog).disabled(logLoading || followLog)
                Button(t("清除引擎日志…", "Clear engine log…")) {
                    pending = PendingAction(title: t("清除日志？", "Clear log?"), detail: t("引擎上的日志会被清除。", "The engine log will be cleared."), method: "logcat.clear", params: [:])
                }
            }
            if let streamError = logStream.error {
                Text(model.language == 0 ? "Log stream ended or lost messages. Restart it to try again." : streamError)
                    .font(.caption).foregroundStyle(WbColor.textSecondary)
            }
            ScrollViewReader { reader in
                ScrollView {
                    let displayed = followLog ? logStream.text : log
                    if displayed.isEmpty {
                        Label(t("点击刷新读取引擎日志。", "Refresh to load engine logs."), systemImage:WbIcon.logcat)
                            .font(.body).foregroundStyle(WbColor.textSecondary)
                            .frame(maxWidth:.infinity, minHeight:180)
                    } else {
                        Text(displayed).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(WbSpace.md)
                    }
                    Color.clear.frame(height:1).id("log-end")
                }.onChange(of:logStream.revision) { _ in if followLog { reader.scrollTo("log-end",anchor:.bottom) } }
            }.frame(height:220)
                .background(WbColor.sunken, in:RoundedRectangle(cornerRadius: WbRadius.md))
        }
    }
    @ViewBuilder private var phoneTools: some View {
        if composingSMS {
            DeviceToolPageGroup(t("测试 SIM", "Test SIM")) {
                if !model.usesCenterFixture && !testSIMEnabled {
                    Text(t("先启用测试 SIM，再模拟接收短信。", "Enable the test SIM before simulating an incoming message."))
                        .font(.caption).foregroundStyle(WbColor.textSecondary)
                }
                LabeledContent(t("信号", "Signal")) {
                    Stepper(t("\(signal) 格", "\(signal) bars"), value: $signal, in: 0...4).fixedSize()
                }
                DeviceToolActions {
                    Button(testSIMEnabled ? t("更新信号", "Update signal") : t("启用测试 SIM", "Enable test SIM")) {
                        call("phone.gsm", ["signal": signal]) { _ in testSIMEnabled = true }
                    }.buttonStyle(WbPillButtonStyle(prominent: true))
                }.disabled(!running || working)
            }
            Divider()
            DeviceToolPageGroup(t("模拟接收短信", "Simulate an incoming SMS")) {
                toolField(t("电话号码", "Phone number"), placeholder: "+15551234", text: $phoneNumber)
                toolField(t("短信内容", "SMS text"), placeholder: t("输入短信", "Enter a message"), text: $smsText)
                Text(t("已用 \(smsText.utf16.count) / 70 个 UTF-16 码元，部分表情占 2 个。",
                       "\(smsText.utf16.count) / 70 UTF-16 units used. Some emoji use two."))
                    .font(.caption).foregroundStyle(.secondary)
                DeviceToolActions {
                    Button(t("模拟接收", "Simulate receipt")) {
                        call("phone.sms", ["from": phoneNumber, "text": smsText]) { _ in
                            message = t("已提交给 Android；请查看引擎短信应用。", "Submitted to Android; check the engine's messaging app.")
                        }
                    }.disabled((!testSIMEnabled && !model.usesCenterFixture) || phoneNumber.isEmpty || smsText.isEmpty || smsText.utf16.count > 70)
                }.disabled(!running || working)
            }
        } else {
            DeviceToolPageGroup {
                if !model.usesCenterFixture {
                    Text(t("此来电由 Android 模拟，不连接真实电话网络。", "Android simulates the call without connecting to a phone network."))
                        .font(.caption).foregroundStyle(WbColor.textSecondary)
                }
                toolField(t("电话号码", "Phone number"), placeholder: "+15551234", text: $phoneNumber)
                DeviceToolActions {
                    ForEach([("来电", "Incoming", "incoming"), ("接听", "Accept", "accept"), ("挂断", "End", "end")], id: \.2) { zh, en, action in
                        Button(t(zh, en)) {
                            call("phone.call", ["number": phoneNumber, "action": action]) { _ in simulatedCall = action != "end" }
                        }.disabled(action == "incoming" ? phoneNumber.isEmpty : !simulatedCall)
                    }
                }
                .disabled(!running || working)
                if !simulatedCall {
                    Text(t("输入号码并模拟来电后，即可接听或挂断。", "Enter a number and simulate a call to enable Accept and End."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var clipboardTools: some View {
        Group {
            HStack {
                Text(t("引擎剪贴板内容", "Engine clipboard contents")).font(.subheadline.weight(.semibold))
                Spacer()
                Button(t("读取引擎剪贴板", "Read engine clipboard")) {
                    call("clipboard.get") { value in clipboard = (value as? [String: Any])?["text"] as? String ?? "" }
                }.buttonStyle(WbPillButtonStyle())
            }
            TextEditor(text: $clipboard)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 180, maxHeight: 300)
                .background(blur.isEnabled ? AnyShapeStyle(Color.primary.opacity(0.06)) : AnyShapeStyle(WbColor.raised),
                            in: RoundedRectangle(cornerRadius: WbRadius.sm))
                .overlay(RoundedRectangle(cornerRadius: WbRadius.sm).stroke(blur.isEnabled ? Color.primary.opacity(0.14) : WbColor.borderSubtle))
                .accessibilityLabel(t("引擎剪贴板内容", "Engine clipboard contents"))
            DeviceToolActions {
                Button(t("写入引擎剪贴板", "Write engine clipboard")) { call("clipboard.set", ["text": clipboard]) }
                    .buttonStyle(WbPillButtonStyle(prominent: true))
            }
        }
    }

    private var fingerprintTools: some View {
        Group {
            Text(t("准备指纹", "Prepare fingerprint")).font(.subheadline.weight(.semibold))
            DeviceToolActions {
                Button(t("启用虚拟指纹", "Enable virtual fingerprint")) {
                    call("fingerprint.enable") { value in
                        fingerprintNeedsRestart = (value as? [String: Any])?["restart_required"] as? Bool == true
                        fingerprintReady = !fingerprintNeedsRestart
                        message = ""
                    }
                }.disabled(!running || working || fingerprintNeedsRestart)
                if fingerprintNeedsRestart {
                    Button(t("重启引擎", "Restart engine")) { model.restart(id) }
                        .buttonStyle(WbPillButtonStyle(prominent: true)).disabled(!running || model.busy.contains(id))
                }
                if fingerprintReady || model.usesCenterFixture {
                    Button(t("打开 Android 设置", "Open Android Settings")) {
                        model.launch(AndroidApp(package: "com.android.settings", name: t("设置", "Settings"), icon: nil), device: id)
                    }.disabled(!running || working)
                }
            }
            if fingerprintNeedsRestart {
                Text(t("重启后再次检查虚拟指纹，然后打开 Android 设置录入。", "After restarting, check the virtual sensor again, then open Android Settings to enroll."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(t("在 Android 设置中打开指纹录入，选择编号后点击「录入指纹」。认证时可使用相同编号或未知指纹。每次点击模拟一次触碰，无需手动抬起。",
                   "Open fingerprint enrollment in Android Settings, choose a number, then click Enroll Finger. Test authentication with the same number or an unknown finger. Each click simulates one touch; no manual lift is needed."))
                .font(.caption).foregroundStyle(WbColor.textSecondary)
            Divider()
            Text(t("录入与测试", "Enrollment & testing")).font(.subheadline.weight(.semibold))
            Group {
                Picker(t("指纹编号", "Finger number"), selection: $fingerprintID) {
                    ForEach(1...10, id: \.self) { number in
                        Text(String(number)).tag(number)
                    }
                }
                DeviceToolActions {
                    Button(t("录入指纹", "Enroll Finger")) { call("fingerprint.touch", ["finger": fingerprintID, "enroll": true]) }
                    Button(t("触碰指纹", "Touch Finger")) { call("fingerprint.touch", ["finger": fingerprintID]) }
                    Button(t("未知指纹", "Unknown finger")) { call("fingerprint.touch", ["finger": 0]) }
                }.disabled(!running || working)
            }.disabled(!fingerprintReady && !model.usesCenterFixture)
        }
    }

    private var cameraTools: some View {
        Group {
            if cameraLoaded {
                Group {
                    LabeledContent(t("后置摄像头", "Back camera")) {
                        DeviceToolPopUp(label: t("后置摄像头", "Back camera"), identifier: "camera-back",
                                        options: cameraBackOptions, selection: $cameraEdits.draft.back).frame(width: 180)
                    }
                    if cameraEdits.draft.back == "mac" {
                        LabeledContent(t("Mac 摄像头", "Mac camera")) {
                            macCameraPicker($cameraEdits.draft.backDevice)
                        }
                    } else if ["image", "video"].contains(cameraEdits.draft.back) {
                        LabeledContent(t("后置文件", "Back file")) {
                            Text(cameraEdits.draft.backFile.isEmpty ? t("未选择", "Not selected") : URL(fileURLWithPath: cameraEdits.draft.backFile).lastPathComponent).lineLimit(1)
                            Button(t("选择…", "Choose…")) { choose(cameraEdits.draft.back == "image" ? ["png", "jpg", "jpeg"] : ["mp4", "mov"]) { cameraEdits.draft.backFile = $0.path } }
                        }
                    }
                    Divider()
                    LabeledContent(t("前置摄像头", "Front camera")) {
                        DeviceToolPopUp(label: t("前置摄像头", "Front camera"), identifier: "camera-front",
                                        options: cameraFrontOptions, selection: $cameraEdits.draft.front).frame(width: 180)
                    }
                    if cameraEdits.draft.front == "mac" {
                        LabeledContent(t("Mac 摄像头", "Mac camera")) {
                            macCameraPicker($cameraEdits.draft.frontDevice)
                        }
                    } else if ["image", "video"].contains(cameraEdits.draft.front) {
                        LabeledContent(t("前置文件", "Front file")) {
                            Text(cameraEdits.draft.frontFile.isEmpty ? t("未选择", "Not selected") : URL(fileURLWithPath: cameraEdits.draft.frontFile).lastPathComponent).lineLimit(1)
                            Button(t("选择…", "Choose…")) { choose(cameraEdits.draft.front == "image" ? ["png", "jpg", "jpeg"] : ["mp4", "mov"]) { cameraEdits.draft.frontFile = $0.path } }
                        }
                    }
                }
                if mixedCameraDefaults && !model.usesCenterFixture {
                    Text(t("系统默认须用于前后两个摄像头。要自定义来源，请为两侧选择来源或禁用。",
                           "Use engine defaults for both cameras, or choose a custom source or None for each."))
                        .font(.caption).foregroundStyle(WbColor.textSecondary)
                } else if cameraDirty {
                    Text(t("有未保存的更改", "Unsaved changes")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("camera-unsaved")
                }

            } else {
                Label(t("尚未读取摄像头配置。", "Camera settings have not been loaded."), systemImage: WbIcon.info)
                    .foregroundStyle(.secondary)
                Button(t("重新读取", "Retry"), action: loadCamera)
            }
        }
    }
    private var cameraActions: some View {
        Group {
            if cameraLoaded {
                DeviceToolActions {
                    Button(t("重新读取", "Reload"), action: loadCamera).disabled(cameraDirty)
                    Button(t("还原更改", "Revert changes")) {
                        cameraEdits.revert(); message = ""
                    }.disabled(!cameraDirty)
                    Button(t("应用", "Apply")) { applyCamera() }.buttonStyle(WbPillButtonStyle(prominent: true))
                        .disabled(!cameraDirty || reads.contains("camera.get") || (mixedCameraDefaults && !model.usesCenterFixture))
                        .accessibilityIdentifier("camera-apply")
                }
            }
        }
    }

    private var developerTools: some View {
        Group {
            if !developerLoaded {
                if reads.contains("dev.get") {
                    ProgressView(t("正在读取开发者选项…", "Reading developer options…")).controlSize(.small)
                } else if let developerError {
                    Label(developerError, systemImage: WbIcon.warning).foregroundStyle(WbColor.negative)
                    Button(t("重新读取", "Retry"), action: loadDeveloper)
                }
            } else {
                Toggle(t("显示触摸", "Show taps"),isOn:$showTaps).disabled(!developerLoaded)
                Toggle(t("指针位置", "Pointer location"),isOn:$pointer).disabled(!developerLoaded)
                Toggle(t("布局边界", "Layout bounds"),isOn:$layoutBounds).disabled(!developerLoaded)
                LabeledContent(t("动画倍率", "Animation scale")) {
                    Picker("", selection: $animation) { ForEach([0.0,0.5,1.0,1.5,2.0,5.0,10.0], id: \.self) { Text(String($0)).tag($0) } }.wbDropdownStyle()
                        .labelsHidden().frame(width: 180).disabled(!developerLoaded)
                        .accessibilityLabel(t("动画倍率", "Animation scale"))
                }
                LabeledContent(t("界面控件树", "UI hierarchy")) {
                    Button(t("检查当前控件树…", "Inspect UI tree…")) { inspectUI = true }
                        .buttonStyle(WbPillButtonStyle())
                        .disabled(!running)
                        .sheet(isPresented: $inspectUI) {
                            AndroidUIInspectorSheet(model: model, deviceID: id)
                        }
                }
            }
        }
    }
    private var developerActions: some View {
        Group {
            if developerLoaded {
                DeviceToolActions {
                    Button(t("应用开发者选项", "Apply developer options")) {
                        call("dev.set", ["show_taps": showTaps, "pointer_location": pointer,
                                         "layout_bounds": layoutBounds, "animation_scale": animation])
                    }.buttonStyle(WbPillButtonStyle(prominent: true))
                }
            }
        }
    }

    private var cameraBackOptions: [(String, String)] {
        let options = [("default", t("跟随引擎默认值", "Engine default")),
                       ("image", t("图片文件", "Image file")), ("video", t("视频文件", "Video file")),
                       ("none", t("禁用", "None"))]
        if !model.usesCenterFixture {
            return [options[0], ("mac", t("Mac 实时摄像头", "Live Mac camera"))] + options.dropFirst()
        }
        return [options[0], ("emulated", t("模拟", "Emulated")), ("virtualscene", t("虚拟场景", "Virtual scene")),
                ("webcam0", t("Mac 摄像头 1", "Mac camera 1")), ("webcam1", t("Mac 摄像头 2", "Mac camera 2"))]
            + options.dropFirst()
    }
    private var cameraFrontOptions: [(String, String)] {
        cameraBackOptions.filter { $0.0 != "virtualscene" }
    }
    private var mixedCameraDefaults: Bool {
        (cameraEdits.draft.back == "default") != (cameraEdits.draft.front == "default")
    }
    private func macCameraPicker(_ selection: Binding<String>) -> some View {
        let cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
        var options = [("", t("Mac 默认摄像头", "Mac default camera"))]
        options += cameras.map { ($0.uniqueID, $0.localizedName) }
        if !selection.wrappedValue.isEmpty && !cameras.contains(where: { $0.uniqueID == selection.wrappedValue }) {
            options.append((selection.wrappedValue, t("摄像头未连接", "Camera disconnected")))
        }
        return Picker(t("Mac 摄像头", "Mac camera"), selection: selection) {
            ForEach(options, id: \.0) { id, title in Text(title).tag(id) }
        }.wbDropdownStyle().labelsHidden().frame(width: 180)
            .accessibilityLabel(t("Mac 摄像头", "Mac camera"))
    }
    private func loadCamera() {
        readState("camera.get") { value in
            guard let data = value as? [String: Any], let back = data["back"] as? String, let front = data["front"] as? String else {
                message = t("摄像头配置格式无效。", "Invalid camera response.")
                return
            }
            let decoded = DeviceCameraDraft.decode(back: back, front: front)
            guard cameraBackOptions.contains(where: { $0.0 == decoded.back }), cameraFrontOptions.contains(where: { $0.0 == decoded.front }) else {
                cameraEdits = DeviceCameraEdits()
                message = t("当前摄像头来源暂不受支持，配置未修改。", "The current camera source is unsupported. Its configuration was not changed.")
                return
            }
            cameraEdits.load(decoded)
        }
    }
    private var cameraCompatibility: String {
        t("部分 Android 16 镜像首次使用自定义来源需要下载组件、关闭系统分区校验并重启。其他镜像需要支持外部 V4L2 摄像头。恢复默认摄像头后，系统校验需单独恢复。",
          "Some Android 16 images download a component, disable system partition verification and restart on first use of custom sources. Other images need external V4L2 camera support. Restoring default cameras leaves system verification to be restored separately.")
    }
    private func applyCamera(then proceed: @escaping () -> Void = {}) {
        guard cameraDirty, !working, !mixedCameraDefaults || model.usesCenterFixture else { return }
        let submitted = cameraEdits.draft
        if !model.usesCenterFixture, model.devices.first(where: { $0.id == id })?.image.api == 36,
           [submitted.back, submitted.front].contains(where: { $0 != "default" && $0 != "none" }) {
            let alert = NSAlert()
            alert.messageText = t("应用自定义摄像头来源？", "Apply Custom Camera Sources?")
            alert.informativeText = cameraCompatibility
            alert.addButton(withTitle: t("应用", "Apply"))
            alert.addButton(withTitle: t("继续编辑", "Keep Editing"))
            guard alert.runOwnedModal() == .alertFirstButtonReturn else { return }
        }
        let macIDs = [(submitted.back, submitted.backDevice), (submitted.front, submitted.frontDevice)]
            .filter { $0.0 == "mac" }.map { $0.1 }
        if !macIDs.isEmpty {
            guard macIDs.allSatisfy({ AvoCameraFeed.macDevice($0) != nil }) else {
                message = t("找不到所选的 Mac 摄像头。", "The selected Mac camera could not be found.")
                return
            }
            working = true
            Task { @MainActor in
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                working = false
                guard allowed else {
                    message = t("请在 macOS 系统设置的「隐私与安全性 → 摄像头」中允许 miko 使用摄像头。",
                                "Allow miko to access the camera in macOS System Settings under Privacy & Security → Camera.")
                    return
                }
                saveCamera(submitted, then: proceed)
            }
        } else {
            saveCamera(submitted, then: proceed)
        }
    }
    private func saveCamera(_ submitted: DeviceCameraDraft, then proceed: @escaping () -> Void) {
        var params = ["back": submitted.back, "front": submitted.front, "back_file": submitted.backFile, "front_file": submitted.frontFile]
        if submitted.back == "mac" { params["back_device"] = submitted.backDevice }
        if submitted.front == "mac" { params["front_device"] = submitted.frontDevice }
        call("camera.set", params) { value in
            let data = value as? [String: Any]
            let stored = DeviceCameraDraft.decode(back: data?["back"] as? String ?? submitted.back,
                                                  front: data?["front"] as? String ?? submitted.front)
            cameraEdits.acknowledge(stored, submitted: submitted)
            message = t("摄像头已保存，下次启动引擎时生效。", "Camera sources saved; they apply the next time the engine starts.")
            if !cameraDirty { proceed() }
        }
    }
    private func loadDeveloper() {
        guard reads.insert("dev.get").inserted else { return }
        developerError = nil
        model.call("dev.get", ["device": id]) { result in
            reads.remove("dev.get")
            switch result {
            case .failure(let error): developerError = model.readable(error)
            case .success(let value):
                guard running else { return }
                guard let d = value as? [String: Any], let taps = d["show_taps"] as? Bool,
                      let point = d["pointer_location"] as? Bool, let bounds = d["layout_bounds"] as? Bool,
                      let scale = d["animation_scale"] as? Double,
                      [0.0, 0.5, 1.0, 1.5, 2.0, 5.0, 10.0].contains(scale) else {
                    developerError = t("开发者选项读取失败。", "Could not read developer options.")
                    return
                }
                showTaps = taps; pointer = point; layoutBounds = bounds; animation = scale; developerLoaded = true
            }
        }
    }
}

/// The GPS map sheet: shows the OSM map around the fix and turns a click on
/// the map into a latitude/longitude (crates/miko-ui/src/widgets/gps.rs:
/// map_click, 245-259), confirmed before it is sent to the device.
struct GPSMapSheet: View {
    @ObservedObject var model: CenterModel
    let initialPosition: CLLocationCoordinate2D?
    let tileURL: String
    let onApply: (Double, Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pick: MapPick?
    @State private var resetPin = 0

    struct MapPick: Identifiable {
        let id = UUID()
        let latitude: Double
        let longitude: Double
    }

    private func t(_ chinese: String, _ english: String) -> String { model.text(chinese, english) }

    var body: some View {
        VStack(alignment: .leading, spacing: WbSpace.md) {
            HStack {
                Text(t("在地图上选择位置", "Pick a location on the map")).wbFont(WbType.title)
                Spacer()
                Button(t("关闭", "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(WbPillButtonStyle())
            }
            Text(t("点击地图选择新的定位点，确认后会发送到引擎。滚轮可以缩放。",
                   "Click the map to choose a new fix; it is sent to the engine after you confirm. Scroll to zoom."))
                .wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary)
            LocationMapView(initialPosition: initialPosition, tileURL: tileURL, resetPin: resetPin) { lat, lon in
                pick = MapPick(latitude: lat, longitude: lon)
            }
            .frame(width: 620, height: 380)
            .clipShape(RoundedRectangle(cornerRadius: WbRadius.md))
            HStack(spacing: WbSpace.sm) {
                if tileURL.isEmpty { Text("© OpenStreetMap contributors").wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary) }
                Spacer()
                if let initialPosition {
                    let latitude = String(format: "%.4f", initialPosition.latitude)
                    let longitude = String(format: "%.4f", initialPosition.longitude)
                    Text(t("纬度 \(latitude) · 经度 \(longitude)", "Latitude \(latitude) · longitude \(longitude)"))
                        .wbFont(WbType.code).foregroundStyle(WbColor.textSecondary)
                } else {
                    Text(t("尚未选择位置", "No location selected"))
                        .wbFont(WbType.caption).foregroundStyle(WbColor.textSecondary)
                }
            }
        }
        .padding(WbSpace.lg)
        .frame(width: 660)
        .tint(WbColor.accent)
        .alert(item: $pick) { pick in
            Alert(
                title: Text(t("设置此位置？", "Set this location?")),
                message: Text(t("纬度 \(String(format: "%.4f", pick.latitude)) · 经度 \(String(format: "%.4f", pick.longitude))\n引擎的位置将立即更改。",
                                "Latitude \(String(format: "%.4f", pick.latitude)) · longitude \(String(format: "%.4f", pick.longitude))\nThe engine's location changes immediately.")),
                primaryButton: .default(Text(t("设置", "Set"))) {
                    onApply(pick.latitude, pick.longitude)
                    dismiss()
                },
                secondaryButton: .cancel(Text(t("取消", "Cancel"))) {
                    resetPin += 1
                })
        }
    }
}

/// The OSM map view. Tiles never mirror and the attribution stays visible
/// (D14); clicks are converted to coordinates by MapKit.
struct LocationMapView: NSViewRepresentable {
    let initialPosition: CLLocationCoordinate2D?
    let tileURL: String
    let resetPin: Int
    var onPick: ((Double, Double) -> Void)?

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onPick: ((Double, Double) -> Void)?
        var pin: MKPointAnnotation?
        var lastResetPin = 0

        func showPin(_ coordinate: CLLocationCoordinate2D?, on map: MKMapView) {
            if let coordinate {
                if let pin { pin.coordinate = coordinate }
                else {
                    let annotation = MKPointAnnotation()
                    annotation.coordinate = coordinate
                    map.addAnnotation(annotation)
                    pin = annotation
                }
            } else if let pin {
                map.removeAnnotation(pin)
                self.pin = nil
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let tiles = overlay as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay:tiles) }
            return MKOverlayRenderer(overlay:overlay)
        }

        @objc func clicked(_ gesture: NSClickGestureRecognizer) {
            guard let map = gesture.view as? MKMapView else { return }
            let coordinate = map.convert(gesture.location(in: map), toCoordinateFrom: map)
            showPin(coordinate, on: map)
            onPick?(coordinate.latitude, coordinate.longitude)
        }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.onPick = onPick
        return coordinator
    }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        let template = tileURL.isEmpty ? "https://tile.openstreetmap.org/{z}/{x}/{y}.png" : tileURL
        let overlay = MKTileOverlay(urlTemplate:template)
        overlay.canReplaceMapContent = true
        map.addOverlay(overlay,level:.aboveLabels)
        if let initialPosition {
            map.setRegion(MKCoordinateRegion(center: initialPosition, latitudinalMeters: 10_000, longitudinalMeters: 10_000), animated: false)
        } else {
            map.setVisibleMapRect(.world, animated: false)
        }
        context.coordinator.showPin(initialPosition, on: map)
        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
        map.addGestureRecognizer(click)
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onPick = onPick
        if coordinator.lastResetPin != resetPin {
            coordinator.lastResetPin = resetPin
            coordinator.showPin(initialPosition, on: map)
        }
    }
}
