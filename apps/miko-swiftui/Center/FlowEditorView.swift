// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

private struct FlowDraftNode: Identifiable, Equatable, Codable {
    private(set) var id = UUID()
    var type = "wait"
    var x = "0.5", y = "0.5", endX = "0.7", endY = "0.5", duration = "300"
    var value = "", locatorType = "ui", resourceID = "", template = "", threshold = "0.9"
    var colorHex: String?
    var tolerance: String?
    private var rgb: [Int]? {
        var hex = colorHex ?? ""
        if hex.first == "#" { hex.removeFirst() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit), let n = Int(hex, radix: 16) else { return nil }
        return [n >> 16, (n >> 8) & 255, n & 255]
    }
    var present = true, timeout = "10000", interval = "500", attempts = "3"
    var thenNodes: [FlowDraftNode] = [], elseNodes: [FlowDraftNode] = []

    func validationMessage(_ t: (String, String) -> String) -> String? {
        func between(_ value: String, _ lower: Int, _ upper: Int) -> Bool {
            Int(value).map { (lower...upper).contains($0) } ?? false
        }
        func unit(_ value: String) -> Bool { Double(value).map { (0...1).contains($0) } ?? false }
        if ["tap", "swipe"].contains(type), !unit(x) || !unit(y) || (type == "swipe" && (!unit(endX) || !unit(endY))) {
            return t("坐标需要填写 0–1 之间的数值。", "Enter coordinates between 0 and 1.")
        }
        if ["wait", "swipe"].contains(type), !between(duration, type == "wait" ? 0 : 1, 86_400_000) {
            return t("请填写有效的时长，最长 24 小时。", "Enter a valid duration of up to 24 hours.")
        }
        if ["tap_element", "wait_element", "branch"].contains(type) {
            if locatorType == "ocr" {
                if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return t("请填写要识别的整行文字。", "Enter a full line of text.")
                }
            } else if locatorType == "color" {
                if !unit(x) || !unit(y) || rgb == nil || !between(tolerance ?? "10", 0, 255) {
                    return t("请输入 0–1 坐标、六位十六进制颜色和 0–255 容差。", "Use 0–1 coordinates, a six-digit hex color and a tolerance of 0–255.")
                }
            } else if locatorType == "template" {
                if template.isEmpty || !unit(threshold) {
                    return t("请选择参考图并填写 0–1 之间的匹配阈值。", "Choose a reference image and enter a threshold between 0 and 1.")
                }
            } else if value.isEmpty && resourceID.isEmpty {
                return t("请输入文本或 Resource ID。", "Enter text or a Resource ID.")
            }
        }
        if ["wait_element", "retry"].contains(type),
           !between(timeout, 1, 86_400_000) || !between(interval, 1, 86_400_000) {
            return t("请填写有效的超时和间隔，最长 24 小时。", "Enter a valid timeout and interval of up to 24 hours.")
        }
        if type == "retry", !between(attempts, 1, 1_000) {
            return t("请填写有效的重试次数。", "Enter a valid retry count.")
        }
        if type == "key", value.isEmpty { return t("请输入按键名称。", "Enter a key name.") }
        if type == "script", UUID(uuidString: value) == nil { return t("请选择脚本或填写有效的 UUID。", "Choose a recording or enter a valid UUID.") }
        return nil
    }

    func firstInvalidNode(_ text: (String, String) -> String) -> UUID? {
        if validationMessage(text) != nil { return id }
        if type == "branch" || type == "retry" {
            if let invalid = thenNodes.compactMap({ $0.firstInvalidNode(text) }).first { return invalid }
            if type == "branch" { return elseNodes.compactMap { $0.firstInvalidNode(text) }.first }
        }
        return nil
    }

    func number(_ value: String) throws -> Double {
        guard let result = Double(value), result.isFinite else { throw FlowDraftError.invalidNumber }
        return result
    }
    func integer(_ value: String) throws -> Int {
        guard let result = Int(value), result >= 0 else { throw FlowDraftError.invalidNumber }
        return result
    }
    func locator() throws -> [String: Any] {
        if locatorType == "ocr" { return ["type":"ocr", "text":value] }
        if locatorType == "color" {
            guard let rgb else { throw FlowDraftError.invalidNumber }
            return ["type":"color", "point":["x":try number(x), "y":try number(y)],
                    "rgb":rgb, "tolerance":try integer(tolerance ?? "10")]
        }
        if locatorType == "template" { return ["type":"template", "path":template, "threshold":try number(threshold)] }
        return ["type":"ui", "text":value.isEmpty ? NSNull() : value as Any,
                "resource_id":resourceID.isEmpty ? NSNull() : resourceID as Any]
    }
    func json() throws -> [String: Any] {
        func point(_ x: String, _ y: String) throws -> [String: Double] { ["x":try number(x), "y":try number(y)] }
        switch type {
        case "tap": return ["type":"action", "action":["type":"tap", "point":try point(x,y)]]
        case "tap_element": return ["type":"action", "action":["type":"tap_element", "locator":try locator()]]
        case "swipe": return ["type":"action", "action":["type":"swipe", "from":try point(x,y), "to":try point(endX,endY), "duration_ms":try integer(duration)]]
        case "text": return ["type":"action", "action":["type":"text", "text":value]]
        case "key": return ["type":"action", "action":["type":"key", "key":value]]
        case "script": return ["type":"action", "action":["type":"script", "id":value]]
        case "wait_element": return ["type":"wait_element", "locator":try locator(), "present":present, "timeout_ms":try integer(timeout), "interval_ms":try integer(interval)]
        case "branch": return ["type":"branch", "locator":try locator(), "then_nodes":try thenNodes.map { try $0.json() }, "else_nodes":try elseNodes.map { try $0.json() }]
        case "retry": return ["type":"retry", "nodes":try thenNodes.map { try $0.json() }, "max_attempts":try integer(attempts), "timeout_ms":try integer(timeout), "interval_ms":try integer(interval)]
        default: return ["type":"wait", "ms":try integer(duration)]
        }
    }
    init(type: String = "wait") { self.type = type }
    init(json: [String: Any]) throws {
        let outer = json["type"] as? String ?? ""
        let action = json["action"] as? [String: Any] ?? [:]
        type = outer == "action" ? (action["type"] as? String ?? "") : outer
        guard ["tap","tap_element","swipe","text","key","script","wait","wait_element","branch","retry"].contains(type) else { throw FlowDraftError.invalidFile }
        func str(_ value: Any?, _ fallback: String) -> String { value.map { "\($0)" } ?? fallback }
        let from = (action["point"] ?? action["from"]) as? [String: Any] ?? [:]
        let to = action["to"] as? [String: Any] ?? [:]
        x = str(from["x"], x); y = str(from["y"], y); endX = str(to["x"], endX); endY = str(to["y"], endY)
        duration = str(action["duration_ms"] ?? json["ms"], duration)
        value = str(action["text"] ?? action["key"] ?? action["id"], value)
        let loc = (action["locator"] ?? json["locator"]) as? [String: Any] ?? [:]
        locatorType = loc["type"] as? String ?? "ui"
        if locatorType == "color" {
            guard let point = loc["point"] as? [String: Any], let channels = loc["rgb"] as? [Int],
                  channels.count == 3, channels.allSatisfy({ (0...255).contains($0) }) else { throw FlowDraftError.invalidFile }
            x = str(point["x"], ""); y = str(point["y"], "")
            colorHex = channels.map { String(format: "%02X", $0) }.joined()
            tolerance = str(loc["tolerance"], "")
        }
        if let text = loc["text"] as? String { value = text }
        resourceID = loc["resource_id"] as? String ?? ""
        template = loc["path"] as? String ?? ""; threshold = str(loc["threshold"],threshold)
        present = json["present"] as? Bool ?? true
        timeout = str(json["timeout_ms"],timeout); interval = str(json["interval_ms"],interval); attempts = str(json["max_attempts"],attempts)
        thenNodes = try ((json["then_nodes"] ?? json["nodes"]) as? [[String:Any]] ?? []).map { try FlowDraftNode(json: $0) }
        elseNodes = try (json["else_nodes"] as? [[String:Any]] ?? []).map { try FlowDraftNode(json: $0) }
    }
}
private enum FlowDraftError: LocalizedError {
    case invalidNumber, invalidFile
    var errorDescription: String? { self == .invalidNumber ? "Invalid numeric value" : "Invalid workflow file" }
}

private struct FlowDraftFile: Codable {
    let mikoFlowDraft: Int
    let name: String
    let draftNodes: [FlowDraftNode]

    init(name: String, nodes: [FlowDraftNode]) {
        mikoFlowDraft = 1
        self.name = name
        draftNodes = nodes
    }
}

enum FlowPage { case library, editor, schedules, history }

private struct FlowHistory: View {
    let directory: URL?
    let language: Int
    private struct Entry: Identifiable {
        let id: URL
        let date: Date
        let name: String
        let detail: String
        let failed: Bool
        let screenshot: URL?
    }
    @State private var entries: [Entry] = []
    @State private var loading = true
    @State private var error = ""
    @State private var reload = 0

    private static func read(_ root: URL) throws -> [Entry] {
        let files = FileManager.default
        guard files.fileExists(atPath: root.path) else { return [] }
        let dirs = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return dirs.compactMap { dir -> Entry? in
            let file = dir.appendingPathComponent("report.json")
            guard let data = try? Data(contentsOf: file),
                  let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = report["name"] as? String else { return nil }
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let failure = report["error"] as? String
            let shot = dir.appendingPathComponent("failure.png")
            let detail = [report["device"] as? String, report["failed_node"] as? String, failure, (report["elapsed_ms"] as? Int).map { "\($0) ms" }]
                .compactMap { $0 }.joined(separator: " · ")
            return Entry(id: dir, date: date, name: name, detail: detail, failed: failure != nil || report["failed_node"] is String,
                         screenshot: files.fileExists(atPath: shot.path) ? shot : nil)
        }.sorted { $0.date > $1.date }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(t("本机执行记录", "Local run history", language)).font(.headline)
                Spacer()
                Button(t("刷新", "Refresh", language)) { reload += 1 }.disabled(loading)
            }
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if entries.isEmpty {
                Text(error.isEmpty ? t("流程结束后，执行报告会显示在这里。", "Completed workflow reports appear here.", language) : error)
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(entries) { entry in
                    HStack(spacing: 12) {
                        Label(entry.failed ? t("失败", "Failed", language) : t("成功", "Succeeded", language),
                              systemImage: entry.failed ? "exclamationmark.circle" : "checkmark.circle")
                            .foregroundStyle(entry.failed ? WbColor.negative : WbColor.positive)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.name).fontWeight(.medium).lineLimit(1)
                            Text(entry.date.formatted() + " · " + entry.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        if let shot = entry.screenshot {
                            Button(t("失败截图", "Screenshot", language)) { NSWorkspace.shared.open(shot) }
                        }
                        Button(t("查看报告", "Show Report", language)) {
                            NSWorkspace.shared.activateFileViewerSelecting([entry.id.appendingPathComponent("report.json")])
                        }
                    }.padding(.vertical, 6).buttonStyle(.borderless)
                }.scrollContentBackground(.hidden)
            }
        }.padding(20)
        .task(id: reload) {
            guard let directory else { loading = false; return }
            loading = true
            do { entries = try await Task.detached(priority: .utility) { try Self.read(directory) }.value }
            catch { self.error = error.localizedDescription }
            loading = false
        }
    }
}

struct FlowEditorView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme
    let initialDevices: Set<String>
    var closeActions: FlowEditorCloseActions? = nil
    @State private var page: FlowPage
    private struct ManagedFlow: Decodable, Identifiable { let id: UUID; let name: String }
    @State private var managed: [ManagedFlow] = []
    @State private var managedID: UUID?
    @State private var removing: ManagedFlow?
    @State private var recent: [URL] = []
    @State private var savedName: String
    @State private var savedNodes: [FlowDraftNode] = []
    @State private var fileURL: URL?
    @State private var saving = false
    @State private var fileIsDraft = false
    @State private var validating = false
    @State private var showRunSidebar = true
    @State private var validationAttempted = false
    @State private var invalidNode: UUID?
    @State private var validationScrollRequest = 0
    @State private var name: String
    @State private var recordings: Result<[PlayerScriptSummary], Error>?
    @State private var recordingRequest = 0
    @State private var nodes: [FlowDraftNode] = []
    @State private var selected = Set<String>()
    @State private var statuses: [String:String] = [:]
    @State private var runIDs: [String:String] = [:]
    @State private var reservations: [String:Date] = [:]
    @State private var editingReservation: String?
    @State private var revisedDate = Date()
    @State private var runTargets: [Device] = []
    @State private var submitted = Set<String>()
    @State private var checking = Set<String>()
    @State private var outcomes: [String: (success: Bool, detail: String)] = [:]
    private var dirty: Bool { name != savedName || nodes != savedNodes }
    @State private var message = ""
    @State private var screenshots = false
    @State private var paused = false
    @State private var failureScreenshot = false
    @State private var scheduled = false
    @State private var startDate = Date().addingTimeInterval(300)
    @State private var breakpoints = Set<UUID>()
    private var breakpointNumbers: [Int] {
        nodes.enumerated().compactMap { breakpoints.contains($0.element.id) ? $0.offset + 1 : nil }
    }
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private func t(_ zh: String, _ en: String) -> String { model.text(zh,en) }
    private var running: [Device] { model.devices.filter(\.running) }
    private var displayedTargets: [Device] {
        let activeIDs = Set(running.map(\.id))
        return running + runTargets.filter { !activeIDs.contains($0.id) }
    }
    private func flow() throws -> [String:Any] { ["name":name,"nodes":try nodes.map { try $0.json() }] }
    private var selectedRunning: Set<String> { selected.intersection(Set(running.map(\.id))) }
    private var runBlocked: String? {
        if nodes.isEmpty { return t("请先添加流程节点。", "Add a workflow node first.") }
        if selectedRunning.isEmpty { return t("请选择运行中的引擎。", "Select a running engine.") }
        if !selectedRunning.isDisjoint(with: submitted.union(runIDs.keys)) {
            return t("所选引擎有运行或预约中的流程，请取消勾选忙碌的引擎。", "Deselect engines with active or scheduled workflows.")
        }
        return nil
    }
    private var scriptTarget: String? { running.first { selectedRunning.contains($0.id) }?.id }
    private var incomplete: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || nodes.contains { $0.firstInvalidNode(t) != nil }
    }

    init(model: CenterModel, initialDevices: Set<String>, page: FlowPage = .editor, closeActions: FlowEditorCloseActions? = nil) {
        self.model = model
        self.initialDevices = initialDevices
        _page = State(initialValue: page)
        self.closeActions = closeActions
        let defaultName = model.text("新建流程", "Workflow")
        _name = State(initialValue: defaultName)
        _savedName = State(initialValue: defaultName)
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceTitlebar {
                HStack(spacing: 16) {
                    Text(t("自动化", "Automation")).font(.headline)
                    Spacer()
                    Picker(t("自动化", "Automation"), selection: $page) {
                        Text(t("我的流程", "My Workflows")).tag(FlowPage.library)
                        Text(dirty ? t("编辑器 · 未保存", "Editor · Unsaved") : t("编辑器", "Editor")).tag(FlowPage.editor)
                        Text(t("定时任务", "Schedules") + (reservations.isEmpty ? "" : " (\(reservations.count))")).tag(FlowPage.schedules)
                        Text(t("执行记录", "History")).tag(FlowPage.history)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }.padding(.horizontal, 18).frame(height: 52)
            }
            WbDivider()
            switch page {
            case .library: library
            case .schedules: schedules
            case .history: FlowHistory(directory: model.flowLogsURL, language: model.language).id(model.flowLogsURL)
            case .editor:
                toolbar
                WbDivider()
                HStack(spacing: 0) {
                    canvas.disabled(saving)
                    if showRunSidebar {
                        WbDivider().frame(width: 1)
                        runSidebar.frame(width: 272)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
        .textFieldStyle(WbTextFieldStyle())
        .tint(WbColor.accent)
        .onAppear {
            selected = initialDevices.intersection(Set(running.map(\.id)))
            closeActions?.navigate = { destination in page = destination }
            refresh()
            updateCloseAction()
        }
        .onChange(of: model.libraryRevision) { _, _ in if page == .library { reloadLibrary() } }
        .onChange(of: page, initial: true) { _, value in
            if value == .library { reloadLibrary(); recent = model.titlebarDefaults.stringArray(forKey: recentKey)?.map { URL(fileURLWithPath: $0) } ?? [] }
            if value == .schedules { refresh() }
        }
        .onChange(of: dirty) { _ in updateCloseAction() }
        .onChange(of: saving) { _ in updateCloseAction() }
        .onReceive(timer) { _ in refresh() }
        .onChange(of: running.map(\.boot_id)) { _ in
            let ids = Set(running.map(\.id))
            selected.formIntersection(ids)
            for id in Array(statuses.keys) where !ids.contains(id) {
                statuses[id] = nil
                reservations[id] = nil
                runIDs[id] = nil
                if editingReservation == id { editingReservation = nil }
            }
            refresh()
        }
        .onChange(of: scriptTarget, initial: true) { _, _ in loadRecordings() }
        .onReceive(NotificationCenter.default.publisher(for: .playerScriptsChanged)) { _ in loadRecordings() }
    }

    private var recentKey: String { "miko.flow.recent." + (model.dataDirectory ?? "") }

    private func remember(_ url: URL) {
        let existing = model.titlebarDefaults.stringArray(forKey: recentKey) ?? []
        model.titlebarDefaults.set(Array(([url.path] + existing.filter { $0 != url.path }).prefix(30)), forKey: recentKey)
    }

    private func reloadLibrary() {
        guard !model.usesCenterFixture else { return }
        model.call("flow.list") { result in
            do {
                let data = try result.get() as? [String: Any]
                managed = try model.decode(data?["flows"] ?? [], as: [ManagedFlow].self)
            } catch { message = model.readable(error) }
        }
    }

    private func saveToLibrary(then proceed: @escaping () -> Void = {}) {
        do {
            var params: [String: Any] = ["flow": try flow()]
            if let managedID { params["id"] = managedID.uuidString }
            saving = true
            model.call("flow.save", params) { result in
                saving = false
                do {
                    guard let data = try result.get() as? [String: Any], let raw = data["id"] as? String,
                          let id = UUID(uuidString: raw) else { throw FlowDraftError.invalidFile }
                    managedID = id
                    fileURL = nil
                    fileIsDraft = false
                    savedName = name
                    savedNodes = nodes
                    message = t("已保存到流程库，MCP 可调用。", "Saved to the workflow library for MCP.")
                    proceed()
                } catch { message = model.readable(error) }
            }
        } catch { message = model.readable(error) }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(t("我的流程", "My Workflows")).font(.headline)
                Spacer()
                Button(t("打开文件…", "Open File…")) { confirmDraft(then: open) }
                Button(t("新建流程", "New Workflow")) {
                    confirmDraft {
                        name = t("新建流程", "Workflow")
                        savedName = name
                        nodes = []; savedNodes = []; fileURL = nil; managedID = nil; fileIsDraft = false
                        resetEditor()
                    }
                }.buttonStyle(WbPillButtonStyle(prominent: true))
            }
            if dirty {
                Button(t("继续编辑", "Continue Editing") + " · " + name) { page = .editor }
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
            if recent.isEmpty && managed.isEmpty {
                ContentUnavailableView(t("暂无最近流程", "No Recent Workflows"), systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text(t("点击上方「新建流程」，或打开已有的 JSON 文件。", "Create a workflow above or open an existing JSON file.")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !managed.isEmpty {
                        Section(t("流程库 · MCP 可调用", "Workflow Library · MCP")) {
                            ForEach(managed) { item in
                                HStack {
                                    Text(item.name).fontWeight(.medium)
                                    Spacer()
                                    Button(t("编辑与运行", "Edit & Run")) {
                                        confirmDraft {
                                            saving = true
                                            model.call("flow.get", ["id": item.id.uuidString]) { result in
                                                saving = false
                                                do {
                                                    guard let data = try result.get() as? [String: Any], let flow = data["flow"] else { throw FlowDraftError.invalidFile }
                                                    try loadDocument(JSONSerialization.data(withJSONObject: flow), url: nil, id: item.id)
                                                } catch { message = model.readable(error) }
                                            }
                                        }
                                    }
                                    Button(t("删除…", "Delete…"), role: .destructive) { removing = item }
                                }.buttonStyle(.borderless).padding(.vertical, 6)
                            }
                        }
                    }
                    if !recent.isEmpty {
                        Section(t("最近文件", "Recent Files")) {
                            ForEach(recent, id: \.self) { url in
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(url.deletingPathExtension().lastPathComponent).fontWeight(.medium)
                                        Text(url.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer()
                                    Button(t("编辑与运行", "Edit & Run")) { confirmDraft { load(url) } }
                                    Menu {
                                        Button(t("在访达中显示", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                        Button(t("从最近列表移除", "Remove from Recents")) {
                                            recent.removeAll { $0 == url }
                                            model.titlebarDefaults.set(recent.map(\.path), forKey: recentKey)
                                        }
                                    } label: { Image(systemName: "ellipsis.circle") }.menuIndicator(.hidden).fixedSize()
                                }.padding(.vertical, 6).buttonStyle(.borderless)
                            }
                        }
                    }
                }.scrollContentBackground(.hidden)
            }
        }.padding(20).disabled(saving)
        .alert(item: $removing) { item in
            Alert(title: Text(t("从流程库删除？", "Delete from library?")), message: Text(item.name),
                  primaryButton: .destructive(Text(t("删除", "Delete"))) {
                      model.call("flow.delete", ["id": item.id.uuidString]) { result in
                          if case .failure(let error) = result { message = model.readable(error); return }
                          if managedID == item.id { managedID = nil }
                          reloadLibrary()
                      }
                  }, secondaryButton: .cancel(Text(t("取消", "Cancel"))))
        }
    }

    private var schedules: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(t("定时任务", "Schedules")).font(.headline)
                Spacer()
                Button(nodes.isEmpty ? t("选择流程", "Choose Workflow") : t("设置预约", "Set Schedule")) {
                    guard !nodes.isEmpty else { page = .library; return }
                    scheduled = true
                    if startDate <= Date() { startDate = Date().addingTimeInterval(300) }
                    showRunSidebar = true
                    page = .editor
                }
            }
            Text(t("可预约未来 24 小时内运行一次。请保持引擎和后台服务运行。", "Schedule one run in the next 24 hours. Keep the engine and daemon running."))
                .foregroundStyle(.secondary)
            if !message.isEmpty { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
            if reservations.isEmpty {
                ContentUnavailableView(t("暂无等待执行的预约", "No Pending Schedules"), systemImage: "calendar.badge.clock",
                    description: Text(t("在编辑器中选择引擎，勾选「定时运行一次」并设置时间。", "Select an engine in the editor, enable Schedule once and choose a time.")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(running.filter { reservations[$0.id] != nil }) { device in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(model.engineDisplayName(device)).fontWeight(.medium)
                            Spacer()
                            Button(t("立即执行", "Run Now")) { control(device.id, "start_now") }
                            Button(t("改期", "Reschedule")) {
                                revisedDate = reservations[device.id] ?? Date()
                                editingReservation = device.id
                            }
                            Button(t("取消预约", "Cancel Schedule"), role: .destructive) { control(device.id, "stop") }
                        }.buttonStyle(.borderless)
                        Text(statuses[device.id] ?? "").foregroundStyle(.secondary)
                        reservationEditor(device)
                    }.padding(.vertical, 8)
                }.scrollContentBackground(.hidden)
            }
        }.padding(20)
    }

    private func resetEditor() {
        page = .editor
        validationAttempted = false
        invalidNode = nil
        message = ""
        breakpoints.removeAll()
        paused = false
        scheduled = false
        screenshots = false
        failureScreenshot = false
        startDate = Date().addingTimeInterval(300)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            TextField(t("流程名称", "Workflow name"), text: $name)
                .textFieldStyle(WbTextFieldStyle()).frame(minWidth: 120, idealWidth: 170, maxWidth: 210).disabled(saving)
                .accessibilityLabel(t("流程名称", "Workflow name"))
            if fileIsDraft {
                Text(t("草稿", "Draft"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WbColor.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
            }
            if dirty && !fileIsDraft {
                Text(t("未保存", "Unsaved"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WbColor.warning)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(WbColor.warning.opacity(0.14), in: Capsule())
            }
            Spacer(minLength: 8)
            Button(t("打开", "Open")) { confirmDraft(then: open) }.buttonStyle(WbPillButtonStyle()).disabled(saving)
            Button(t("保存", "Save")) { save() }
                .buttonStyle(WbPillButtonStyle()).keyboardShortcut("s").disabled(saving)
            if fileIsDraft, !incomplete, !nodes.isEmpty {
                Button(t("导出流程…", "Export…"), action: exportDraft)
                    .buttonStyle(WbPillButtonStyle()).disabled(saving || validating)
                    .help(t("保存为可执行流程…", "Save as Executable Workflow…"))
            }
            Menu {
                Button(t("保存到流程库（MCP）", "Save to Library (MCP)")) { saveToLibrary() }
                    .disabled(incomplete || nodes.isEmpty)
                Button(t("另存为…", "Save As…")) { save(asCopy: true) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button(t("保存草稿…", "Save Draft…")) { save(asCopy: !fileIsDraft, draft: true) }
            } label: {
                Text(t("文件操作", "File Actions"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WbColor.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        WbControlChrome.fill(blur: blur.isEnabled, colorScheme: colorScheme),
                        in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
                            .strokeBorder(WbControlChrome.border(blur: blur.isEnabled, colorScheme: colorScheme), lineWidth: 0.5)
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .tint(WbColor.textPrimary)
            .fixedSize()
            .disabled(saving)
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { showRunSidebar.toggle() }
            } label: {
                Label(t("运行与调试", "Run & Debug"), systemImage: "sidebar.right").labelStyle(.iconOnly)
            }.buttonStyle(WbPillButtonStyle()).help(showRunSidebar ? t("收起运行栏", "Hide run sidebar") : t("显示运行栏", "Show run sidebar"))
        }
        .padding(.horizontal, 20).frame(height: 52)
    }

    private var canvas: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(t("流程节点", "Workflow nodes") + " (\(nodes.count))")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WbColor.textPrimary)
                Spacer()
                if !nodes.isEmpty {
                    Button { nodes.append(FlowDraftNode()) } label: {
                        Label(t("添加节点", "Add node"), systemImage: "plus")
                    }.buttonStyle(WbPillButtonStyle(prominent: true))
                }
            }
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if validationAttempted && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Label(t("请输入流程名称。", "Enter a workflow name."), systemImage: WbIcon.warning)
                    .font(.caption).foregroundStyle(WbColor.negative)
            }
            if nodes.isEmpty {
                emptyCanvasCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        FlowNodesEditor(model: model, nodes: $nodes,
                                        device: scriptTarget, recordings: recordings, reloadRecordings: loadRecordings,
                                        validate: validationAttempted, showsAdd: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(2)
                    }
                    .onChange(of: validationScrollRequest) { _ in
                        if let invalidNode { proxy.scrollTo(invalidNode, anchor: .center) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var emptyCanvasCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(WbColor.accentText)
                .frame(width: 58, height: 58)
                .background(
                    blur.isEnabled ? AnyShapeStyle(WbColor.accent.opacity(0.16)) : AnyShapeStyle(WbColor.accentContainer),
                    in: RoundedRectangle(cornerRadius: WbRadius.xl, style: .continuous)
                )
            VStack(spacing: 5) {
                Text(t("开始编排自动化流程", "Build your automation workflow"))
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(WbColor.textPrimary)
                Text(t("按顺序组合点击、输入、等待或控件识别节点，并一键在多台引擎上调试运行。",
                       "Chain taps, text input, waits, and UI checks in order, then run across selected engines."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(WbColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            Button {
                nodes.append(FlowDraftNode())
            } label: {
                Label(t("添加第一个节点", "Add First Node"), systemImage: "plus")
            }
            .buttonStyle(WbPillButtonStyle(prominent: true))
            .padding(.top, 2)
            HStack(spacing: 6) {
                Text(t("快速插入：", "Quick start:"))
                    .font(.system(size: 11))
                    .foregroundStyle(WbColor.textTertiary)
                quickNodeButton("tap", t("点击坐标", "Tap"))
                quickNodeButton("swipe", t("滑动", "Swipe"))
                quickNodeButton("text", t("输入文本", "Text"))
                quickNodeButton("tap_element", t("识别元素", "UI Element"))
                quickNodeButton("script", t("录制脚本", "Recording"))
            }
            .padding(.top, 2)
        }
        .padding(28)
        .frame(maxWidth: 460)
        .modifier(WbCardMaterial(radius: 16))
    }

    private func quickNodeButton(_ type: String, _ title: String) -> some View {
        Button(title) {
            nodes.append(FlowDraftNode(type: type))
        }
        .buttonStyle(WbPillButtonStyle())
        .controlSize(.small)
    }

    private var runOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(t("失败时保存截图", "Screenshot on failure"), isOn: $failureScreenshot)
            Menu {
                ForEach(nodes) { node in
                    let number = (nodes.firstIndex { $0.id == node.id } ?? 0) + 1
                    Toggle(t("节点", "Node") + " \(number)", isOn: Binding(
                        get: { breakpoints.contains(node.id) },
                        set: { enabled in
                            if enabled { breakpoints.insert(node.id) } else { breakpoints.remove(node.id) }
                        }
                    ))
                }
                Divider()
                Button(t("清除断点", "Clear breakpoints")) { breakpoints.removeAll() }
            } label: {
                let indices = breakpointNumbers.map(String.init).joined(separator: ", ")
                Text(indices.isEmpty ? t("设置断点", "Set Breakpoints") : t("断点", "Breakpoints") + " · " + indices)
            }.disabled(nodes.isEmpty)
            Toggle(t("定时运行一次", "Schedule once"), isOn: $scheduled)
                .onChange(of: scheduled) { _, enabled in
                    if enabled && startDate <= Date() { startDate = Date().addingTimeInterval(300) }
                }
            if scheduled {
                DatePicker(t("开始时间", "Start time"), selection: $startDate, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                Text(t("未来 24 小时内执行。请保持引擎和后台服务运行，重启后任务失效。",
                       "Within 24 hours. Keep the engine and daemon running. A restart invalidates the task."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.toggleStyle(.checkbox).font(.callout)
    }

    private var runSidebar: some View {
        let boxFill: AnyShapeStyle = blur.isEnabled
            ? AnyShapeStyle(Color.primary.opacity(0.05))
            : AnyShapeStyle(Color.primary.opacity(0.035))
        let boxBorder = blur.isEnabled ? Color.primary.opacity(0.12) : WbColor.borderSubtle
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(t("运行与调试", "Run and debug"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WbColor.textPrimary)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(t("目标引擎", "Target engines"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WbColor.textSecondary)
                        VStack(alignment: .leading, spacing: 0) {
                            if running.isEmpty && runTargets.isEmpty {
                                VStack(spacing: 8) {
                                    Text(t("暂无运行中的引擎", "No running engines"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(WbColor.textSecondary)
                                    Button(t("打开引擎管理…", "Open Engines…")) {
                                        model.showAllDevices()
                                    }
                                    .buttonStyle(WbPillButtonStyle())
                                    .controlSize(.small)
                                }
                                .padding(.vertical, 14)
                                .frame(maxWidth: .infinity)
                            } else {
                                ForEach(Array(displayedTargets.enumerated()), id: \.element.id) { index, device in
                                    if index > 0 { WbDivider() }
                                    deviceRow(device)
                                }
                            }
                        }
                        .background(boxFill, in: RoundedRectangle(cornerRadius: WbRadius.lg, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: WbRadius.lg, style: .continuous)
                                .strokeBorder(boxBorder, lineWidth: 0.75)
                                .allowsHitTesting(false)
                        )
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(t("调试选项", "Debug options"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WbColor.textSecondary)
                        VStack(spacing: 0) {
                            HStack {
                                Text(t("启动后暂停（单步调试）", "Start paused for stepping"))
                                Spacer(minLength: 8)
                                Toggle(t("启动后暂停（单步调试）", "Start paused for stepping"), isOn: $paused)
                                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            }.padding(.horizontal, 12).frame(minHeight: 40)
                            WbDivider()
                            HStack {
                                Text(t("为每个节点保存截图", "Save screenshot per node"))
                                Spacer(minLength: 8)
                                Toggle(t("为每个节点保存截图", "Save screenshot per node"), isOn: $screenshots)
                                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            }.padding(.horizontal, 12).frame(minHeight: 40)
                        }
                        .font(.system(size: 12))
                        .background(boxFill, in: RoundedRectangle(cornerRadius: WbRadius.lg, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: WbRadius.lg, style: .continuous)
                                .strokeBorder(boxBorder, lineWidth: 0.75)
                                .allowsHitTesting(false)
                        )
                    }
                    runOptions
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            WbDivider()
            VStack(alignment: .leading, spacing: 8) {
                if !outcomes.isEmpty {
                    let successes = outcomes.values.filter(\.success).count
                    Text(t("成功 \(successes) 台，失败 \(outcomes.count - successes) 台",
                           "\(successes) succeeded, \(outcomes.count - successes) failed"))
                        .font(.caption)
                }
                if let runBlocked {
                    Text(runBlocked).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Button(action: run) {
                    Label((scheduled ? t("预约运行", "Schedule") : t("运行所选引擎", "Run on selected engines")) + " (\(selectedRunning.count))", systemImage: scheduled ? "clock" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(WbPillButtonStyle(prominent: true))
                .disabled(runBlocked != nil || saving || validating)
            }.padding(16)
        }
        .frame(maxHeight: .infinity)
        .background(blur.isEnabled ? Color.clear : WbColor.chrome)
    }

    private func deviceRow(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Toggle(model.engineDisplayName(device), isOn: Binding(
                    get: { selected.contains(device.id) },
                    set: { if $0 { selected.insert(device.id) } else { selected.remove(device.id) } }
                )).toggleStyle(.checkbox).lineLimit(1).disabled(!running.contains { $0.id == device.id })
                Spacer(minLength: 0)
                if runIDs[device.id] != nil {
                    Menu {
                        if let date = reservations[device.id] {
                            Button(t("立即执行", "Run now")) { control(device.id, "start_now") }
                            Button(t("更改时间…", "Reschedule…")) {
                                revisedDate = date
                                editingReservation = device.id
                            }
                            Button(t("取消预约", "Cancel schedule")) { control(device.id, "stop") }
                        } else {
                            ForEach(["pause", "resume", "step", "stop"], id: \.self) { command in
                                Button(label(command)) { control(device.id, command) }
                            }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(t("调试控制", "Debug controls"))
                }
            }
            reservationEditor(device)
            if let outcome = outcomes[device.id], statuses[device.id] == nil {
                DisclosureGroup(outcome.success ? t("成功", "Succeeded") : t("失败", "Failed")) {
                    Text(outcome.detail).textSelection(.enabled)
                }.font(.caption)
            } else if let status = statuses[device.id] {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func reservationEditor(_ device: Device) -> some View {
            if editingReservation == device.id, reservations[device.id] != nil {
                DatePicker(t("新时间", "New time"), selection: $revisedDate, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                HStack {
                    Button(t("取消", "Cancel")) { editingReservation = nil }
                    Button(t("确认改期", "Reschedule")) {
                        control(device.id, "reschedule", at: revisedDate)
                        editingReservation = nil
                    }.disabled(!(1...86400).contains(revisedDate.timeIntervalSinceNow))
                }
            }
    }

    private func label(_ command:String) -> String {
        switch command { case "pause": return t("暂停","Pause"); case "resume": return t("继续","Resume"); case "step": return t("单步","Step"); default:return t("停止","Stop") }
    }
    private func refresh() {
        for device in running {
            guard checking.insert(device.id).inserted else { continue }
            model.call("flow.status",["device":device.id]) { result in
                checking.remove(device.id)
                guard running.contains(where: { $0.id == device.id && $0.boot_id == device.boot_id }) else { return }
                if case .success(let raw) = result, let status = raw as? [String:Any] {
                    let run = status["run_id"] as? String
                    if runIDs[device.id] != run, editingReservation == device.id { editingReservation = nil }
                    runIDs[device.id] = run
                    if let time = status["start_at"] as? Double {
                        let date = Date(timeIntervalSince1970: time)
                        reservations[device.id] = date
                        let name = status["name"] as? String ?? ""
                        statuses[device.id] = name + " · " + t("预约", "Scheduled") + " " + date.formatted(date: .abbreviated, time: .shortened)
                        return
                    }
                    reservations[device.id] = nil
                    statuses[device.id] = "\((status["paused"] as? Bool == true) ? t("已暂停", "Paused") : t("运行中", "Running")) · \(status["node"] as? String ?? "")"
                } else {
                    statuses[device.id] = nil
                    reservations[device.id] = nil
                    runIDs[device.id] = nil
                    if editingReservation == device.id { editingReservation = nil }
                }
            }
        }
    }
    private func control(_ device:String,_ command:String, at date: Date? = nil) {
        guard let run = runIDs[device] else { return }
        var params: [String: Any] = ["device":device,"command":command,"run_id":run]
        if let date { params["start_at"] = Int(date.timeIntervalSince1970) }
        model.call("flow.control",params) { result in
            if case .failure(let error) = result { message = error.localizedDescription }
            refresh()
        }
    }
    private func run() {
        validationAttempted = true
        message = ""
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        invalidNode = nodes.compactMap { $0.firstInvalidNode(t) }.first
        if invalidNode != nil { validationScrollRequest += 1; return }
        do {
            let payload = try flow()
            let targets = running.filter { selectedRunning.contains($0.id) }
            var options: [String: Any] = ["flow": payload, "start_paused": paused, "screenshots": screenshots,
                                          "failure_screenshot": failureScreenshot, "breakpoints": breakpointNumbers]
            if scheduled {
                guard (1...86400).contains(startDate.timeIntervalSinceNow) else {
                    message = t("请选择未来 24 小时内的时间。", "Choose a time within the next 24 hours.")
                    return
                }
                options["start_at"] = Int(startDate.timeIntervalSince1970)
            }
            validating = true
            message = ""
            model.call("flow.validate", ["flow": payload]) { result in
                validating = false
                if case .failure(let error) = result {
                    message = model.readable(error)
                    return
                }
                runTargets = runTargets.filter { submitted.contains($0.id) } + targets
                outcomes.removeAll()
                submitted.formUnion(targets.map(\.id))
                for engine in targets {
                    let device = engine.id
                    statuses[device] = t("正在启动…", "Starting…")
                    var request = options
                    request["device"] = device
                    model.call("flow.run", request,
                               onProgress: { text, _, _ in statuses[device] = text }) { result in
                        switch result {
                        case .success(let data):
                            outcomes[device] = (true, runDetail(data as? [String: Any]))
                        case .failure(let error):
                            let data = (error as? CenterMessageError)?.data
                            outcomes[device] = (false, runDetail(data, fallback: model.readable(error)))
                        }
                        submitted.remove(device)
                        statuses.removeValue(forKey: device)
                        runIDs[device] = nil
                        reservations[device] = nil
                    }
                }
            }
        } catch { message = model.readable(error) }
    }
    private func runDetail(_ data: [String: Any]?, fallback: String? = nil) -> String {
        let report = data?["report"] as? [String: Any]
        let failedNode = report?["failed_node"] as? String
        let elapsed = (report?["elapsed_ms"] as? Int).map { t("耗时 \($0) 毫秒", "Elapsed: \($0) ms") }
        let rows = [failedNode.map { t("失败节点：\($0)", "Failed node: \($0)") },
                    report?["error"] as? String ?? fallback, elapsed, data?["log_dir"] as? String].compactMap { $0 }
        return rows.isEmpty ? t("流程已结束。", "Workflow finished.") : rows.joined(separator: "\n")
    }

    private func open() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]
        guard panel.runOwnedModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    private func load(_ url: URL) {
        do { try loadDocument(Data(contentsOf: url), url: url, id: nil) }
        catch { message = model.readable(error) }
    }

    private func loadDocument(_ bytes: Data, url: URL?, id: UUID?) throws {
        let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        guard let value, let title = value["name"] as? String else { throw FlowDraftError.invalidFile }
        let imported: [FlowDraftNode]
        let draft = value["mikoFlowDraft"] != nil
        if draft {
            let document = try JSONDecoder().decode(FlowDraftFile.self, from: bytes)
            guard document.mikoFlowDraft == 1 else { throw FlowDraftError.invalidFile }
            imported = document.draftNodes
        } else {
            guard let rows = value["nodes"] as? [[String: Any]] else { throw FlowDraftError.invalidFile }
            imported = try rows.map { try FlowDraftNode(json: $0) }
        }
        name = title; nodes = imported; savedName = title; savedNodes = imported; fileURL = url
        fileIsDraft = draft
        managedID = id
        if let url { remember(url) }
        resetEditor()
    }
    private func updateCloseAction() {
        closeActions?.request = { close in confirmDraft(then: close) }
        closeActions?.window?.isDocumentEdited = dirty
    }

    private func confirmDraft(then proceed: @escaping () -> Void) {
        guard !saving else { return }
        guard dirty else { proceed(); return }
        let alert = NSAlert()
        alert.messageText = t("保存流程修改？", "Save workflow changes?")
        alert.informativeText = t("放弃后，未保存的修改会丢失。", "Discarding removes your unsaved changes.")
        alert.addButton(withTitle: t("保存", "Save"))
        alert.addButton(withTitle: t("放弃", "Discard")).keyEquivalent = ""
        alert.addButton(withTitle: t("继续编辑", "Keep Editing")).keyEquivalent = "\u{1b}"
        func decide(_ response: NSApplication.ModalResponse) {
            if response == .alertFirstButtonReturn { save(then: proceed) }
            if response == .alertSecondButtonReturn { proceed() }
        }
        if let window = closeActions?.window {
            guard window.attachedSheet == nil else { return }
            alert.beginSheetModal(for: window, completionHandler: decide)
        } else { decide(alert.runOwnedModal()) }
    }

    private func loadRecordings() {
        recordingRequest += 1
        let request = recordingRequest
        recordings = nil
        guard scriptTarget != nil else { return }
        // Avo stores recordings in a shared library, independently of player windows.
        model.call("script.list") { result in
            guard request == recordingRequest else { return }
            recordings = Result { try model.decode(result.get(), as: [PlayerScriptSummary].self) }
        }
    }

    private func exportDraft() {
        guard !saving, !validating, !incomplete, !nodes.isEmpty else { return }
        do {
            let payload = try flow()
            saving = true
            model.call("flow.validate", ["flow": payload]) { result in
                saving = false
                switch result {
                case .success: save(asCopy: true, executable: true)
                case .failure(let error): message = model.readable(error)
                }
            }
        } catch { message = model.readable(error) }
    }

    private func save(asCopy: Bool = false, draft: Bool = false, executable: Bool = false,
                      then proceed: @escaping () -> Void = {}) {
        guard !saving else { return }
        let saveDraft = draft || incomplete || (fileIsDraft && !asCopy)
        if managedID != nil && !asCopy && !saveDraft { saveToLibrary(then: proceed); return }
        let chooseNewFile = asCopy || fileURL == nil || (saveDraft && !fileIsDraft)
        saving = true
        defer { saving = false }
        do {
            let url: URL
            if !chooseNewFile, let fileURL {
                url = fileURL
            } else {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                if let original = fileURL {
                    panel.directoryURL = original.deletingLastPathComponent()
                }
                let base = fileURL?.deletingPathExtension().lastPathComponent ?? t("流程", "workflow")
                let suffix = saveDraft ? "-draft" : executable ? "-workflow" : asCopy && fileURL != nil ? "-copy" : ""
                panel.nameFieldStringValue = base + suffix + ".json"
                guard panel.runOwnedModal() == .OK, let chosen = panel.url else { return }
                if let original = fileURL, chosen.resolvingSymlinksInPath() == original.resolvingSymlinksInPath() {
                    message = t("请选择另一个文件名，以保留原文件。", "Choose a different filename to keep the original.")
                    return
                }
                url = chosen
            }
            let bytes: Data
            if saveDraft {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                bytes = try encoder.encode(FlowDraftFile(name: name, nodes: nodes))
            } else {
                bytes = try JSONSerialization.data(withJSONObject: flow(), options: [.prettyPrinted, .sortedKeys])
            }
            try bytes.write(to: url, options: .atomic)
            fileURL = url
            managedID = nil
            remember(url)
            fileIsDraft = saveDraft
            savedName = name
            savedNodes = nodes
            message = saveDraft ? t("草稿已保存", "Draft saved") : t("已保存", "Saved")
            proceed()
        } catch { message = model.readable(error) }
    }

}

private struct FlowNodesEditor: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme
    @Binding var nodes: [FlowDraftNode]
    let device: String?
    let recordings: Result<[PlayerScriptSummary], Error>?
    let reloadRecordings: () -> Void
    let validate: Bool
    var showsAdd = true
    private func t(_ zh:String,_ en:String)->String { model.text(zh,en) }
    var body: some View {
        VStack(alignment:.leading, spacing:8) {
            ForEach($nodes) { $node in
                let index = nodes.firstIndex(where: { $0.id == node.id }) ?? 0
                HStack(alignment: .top, spacing: 10) {
                    VStack(spacing: 0) {
                        Text("\(index + 1)")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(
                                blur.isEnabled ? AnyShapeStyle(WbColor.accent.opacity(0.16)) : AnyShapeStyle(WbColor.accentContainer),
                                in: Circle()
                            )
                            .foregroundStyle(WbColor.accentText)
                        if node.id != nodes.last?.id {
                            Rectangle().fill(Color.secondary.opacity(0.25)).frame(width: 1)
                                .frame(maxHeight: .infinity)
                        }
                    }.frame(width: 24)
                    FlowNodeEditor(model: model, node: $node, device: device, recordings: recordings,
                                   reloadRecordings: reloadRecordings, validate: validate,
                                   canMoveUp: index > 0, canMoveDown: index + 1 < nodes.count,
                                   remove: { nodes.removeAll { $0.id == node.id } }, move: { delta in
                        guard let current = nodes.firstIndex(where: { $0.id == node.id }),
                              nodes.indices.contains(current + delta) else { return }
                        nodes.swapAt(current, current + delta)
                    })
                }
                .fixedSize(horizontal: false, vertical: true)
                .id(node.id)
            }
            if showsAdd {
                Button { nodes.append(FlowDraftNode()) } label: { Label(t("添加节点","Add node"),systemImage:"plus") }
            }
        }
    }
}

private struct FlowNodeEditor: View {
    @ObservedObject var model: CenterModel
    @Binding var node: FlowDraftNode
    let device: String?
    let recordings: Result<[PlayerScriptSummary], Error>?
    let reloadRecordings: () -> Void
    let validate: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let remove: () -> Void
    let move: (Int) -> Void
    @State private var capture = false
    @State private var inspectUI = false
    @State private var checking = false
    @State private var matchResult = ""
    private func t(_ zh:String,_ en:String)->String { model.text(zh,en) }
    private var types: [(String,String)] { [
        ("wait",t("固定等待","Wait")),("tap",t("点击坐标","Tap point")),("tap_element",t("点击元素","Tap element")),
        ("swipe",t("滑动","Swipe")),("text",t("输入文本","Text")),("key",t("按键","Key")),
        ("script",t("调用录制脚本","Run recording")),("wait_element",t("等待元素","Wait for element")),
        ("branch",t("条件分支","Branch")),("retry",t("有限重试","Retry"))] }
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Picker(t("节点类型","Node type"),selection:$node.type) { ForEach(types,id:\.0) { type in Text(type.1).tag(type.0) } }.wbDropdownStyle().labelsHidden().frame(minWidth: 100, idealWidth: 160, maxWidth: 180)
                Spacer()
                Menu {
                    Button(t("上移", "Move Up"), systemImage: "arrow.up") { move(-1) }.disabled(!canMoveUp)
                    Button(t("下移", "Move Down"), systemImage: "arrow.down") { move(1) }.disabled(!canMoveDown)
                    Divider()
                    Button(t("删除节点", "Delete Node"), systemImage: "trash", role: .destructive, action: remove)
                } label: {
                    Label(t("节点操作", "Node actions"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            if ["tap","swipe"].contains(node.type) {
                HStack {
                    field("X", $node.x); field("Y", $node.y)
                    if node.type == "tap", let device {
                        Button(t("拾取坐标…", "Pick UI…")) { inspectUI = true }
                            .buttonStyle(WbPillButtonStyle())
                            .controlSize(.small)
                            .disabled(!model.devices.contains(where: { $0.id == device && $0.running }))
                    }
                }
                if node.type == "swipe" {
                    HStack { field(t("终点 X", "End X"), $node.endX); field(t("终点 Y", "End Y"), $node.endY) }
                }
                Text(t("坐标为 0–1 的屏幕比例。","Coordinates are normalized to 0–1.")).font(.caption).foregroundStyle(.secondary)
            }
            if ["wait","swipe"].contains(node.type) { field(t("时长（毫秒）","Duration (ms)"),$node.duration) }
            if ["text","key","script"].contains(node.type) {
                TextField(node.type == "script" ? t("录制脚本 UUID","Recording UUID") : node.type == "key" ? t("按键名称，例如 Enter","Key name, e.g. Enter") : t("输入文本","Text"),text:$node.value)
                if node.type == "script" { recordingPicker }
            }
            if ["tap_element","wait_element","branch"].contains(node.type) { locator }
            if node.type == "wait_element" {
                Toggle(t("等待出现（关闭则等待消失）","Wait for appearance (off: disappearance)"),isOn:$node.present)
            }
            if ["wait_element","retry"].contains(node.type) {
                field(t("超时（毫秒）", "Timeout (ms)"), $node.timeout)
                field(t("间隔（毫秒）", "Interval (ms)"), $node.interval)
                if node.type == "retry" { field(t("最大次数", "Max attempts"), $node.attempts) }
            }
            if validate, let issue = node.validationMessage(t) {
                Label(issue, systemImage: WbIcon.warning).font(.caption).foregroundStyle(WbColor.negative)
            }
            if ["branch","retry"].contains(node.type) {
                Text(node.type == "branch" ? t("存在时执行","When present") : t("重试内容","Retry body")).font(.caption.bold())
                AnyView(FlowNodesEditor(model: model, nodes: $node.thenNodes, device: device, recordings: recordings,
                                        reloadRecordings: reloadRecordings, validate: validate)).padding(.leading,16)
                if node.type == "branch" {
                    Text(t("不存在时执行","When absent")).font(.caption.bold())
                    AnyView(FlowNodesEditor(model: model, nodes: $node.elseNodes, device: device, recordings: recordings,
                                            reloadRecordings: reloadRecordings, validate: validate)).padding(.leading,16)
                }
            }
        }
        .padding(12)
        .modifier(WbCardMaterial(radius: 12))
        .sheet(isPresented:$capture) { FlowTemplateCapture(model:model,device:device,path:$node.template) }
        .sheet(isPresented:$inspectUI) {
            if let device {
                AndroidUIInspectorSheet(model: model, deviceID: device) { picked in
                    if node.type == "tap" {
                        if let x = picked.normalizedX, let y = picked.normalizedY {
                            node.x = String(format: "%.3f", x)
                            node.y = String(format: "%.3f", y)
                        }
                    } else {
                        if !picked.resourceID.isEmpty { node.resourceID = picked.resourceID }
                        if !picked.text.isEmpty { node.value = picked.text }
                        else if !picked.contentDesc.isEmpty && node.resourceID.isEmpty { node.value = picked.contentDesc }
                    }
                }
            }
        }
    }
    @ViewBuilder private var recordingPicker: some View {
        if device == nil {
            Text(t("选择目标引擎后可从录制库选取脚本。", "Select a target engine to pick a recording."))
                .font(.caption).foregroundStyle(.secondary)
        } else if let device {
            HStack(spacing: 8) {
                Button(t("打开操作录制库…", "Open Operation Recordings…")) {
                    model.openGame(device, onOpen: { player in
                        player.chrome.scripts.present(transport: player.transport, perform: player.chrome.scriptAction)
                    })
                }.buttonStyle(WbPillButtonStyle()).controlSize(.small)
                Button(t("刷新录制列表", "Refresh Recordings"), action: reloadRecordings)
                    .buttonStyle(WbPillButtonStyle()).controlSize(.small)
            }
            switch recordings {
            case nil:
                ProgressView(t("正在读取录制脚本…", "Loading recordings…")).controlSize(.small)
            case .failure(let error)?:
                Label(model.readable(error), systemImage: WbIcon.warning)
                    .font(.caption).foregroundStyle(WbColor.negative)
                Button(t("重新读取脚本", "Retry Loading Recordings"), action: reloadRecordings)
            case .success(let scripts)?:
                if scripts.isEmpty {
                    Text(t("录制库中还没有脚本。", "No saved recordings yet."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker(t("选择录制脚本", "Choose Recording"), selection: $node.value) {
                        Text(t("选择脚本", "Choose a recording")).tag("")
                        if !node.value.isEmpty, !scripts.contains(where: { $0.id == node.value }) {
                            Text(node.value).tag(node.value)
                        }
                        ForEach(scripts) { script in Text(script.name).tag(script.id) }
                    }.wbDropdownStyle()
                }
            }
        }
    }

    private func field(_ title:String,_ value:Binding<String>) -> some View {
        HStack { Text(title).font(.caption); TextField(title,text:value).frame(minWidth:60,maxWidth:110) }
    }
    private var locator: some View {
        VStack(alignment:.leading) {
            Picker(t("识别方式","Recognition"),selection:$node.locatorType) {
                Text(t("Android 控件树","Android UI tree")).tag("ui")
                Text(t("图像模板","Image template")).tag("template")
                Text(t("指定点颜色","Pixel color")).tag("color")
                Text("OCR").tag("ocr")
            }.pickerStyle(.segmented)
            if node.locatorType == "ocr" {
                TextField(t("完整的一行文字", "Exact line of text"), text: $node.value)
                Text(t("在本机识别简体中文和英文。多处匹配时停止点击。", "Recognizes Simplified Chinese and English locally. Ambiguous matches stop the tap."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if node.locatorType == "color" {
                HStack { field("X", $node.x); field("Y", $node.y) }
                HStack {
                    field("RGB", Binding(get: { node.colorHex ?? "" }, set: { node.colorHex = $0 }))
                    field(t("容差", "Tolerance"), Binding(get: { node.tolerance ?? "10" }, set: { node.tolerance = $0 }))
                }
                Text(t("坐标范围 0–1，颜色示例 FF8800。容差分别应用于红、绿、蓝三个通道。",
                       "Use 0–1 coordinates and a color such as FF8800. Tolerance applies to each RGB channel."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if node.locatorType == "ui" {
                HStack {
                    TextField(t("文本（可选）","Text (optional)"),text:$node.value)
                    TextField(t("Resource ID（可选）","Resource ID (optional)"),text:$node.resourceID)
                    if let device {
                        Button(t("拾取控件…", "Inspect UI…")) { inspectUI = true }
                            .buttonStyle(WbPillButtonStyle())
                            .controlSize(.small)
                            .disabled(!model.devices.contains(where: { $0.id == device && $0.running }))
                    }
                }
            } else {
                HStack {
                    TextField(t("参考 PNG 路径","Reference PNG path"),text:$node.template)
                    Button(t("选取…","Choose…")) {
                        let panel=NSOpenPanel(); panel.allowedContentTypes=[.png]
                        if panel.runOwnedModal() == .OK, let url=panel.url { node.template=url.path }
                    }.buttonStyle(WbPillButtonStyle()).controlSize(.small)
                    Button(t("截取…","Capture…")) { capture=true }.buttonStyle(WbPillButtonStyle()).controlSize(.small).disabled(device == nil)
                }
                field(t("匹配阈值 0–1","Threshold 0–1"),$node.threshold)
            }
            if let device {
                HStack {
                    Button(t("检查匹配", "Check Match")) { checkMatch(device) }
                        .buttonStyle(WbPillButtonStyle()).controlSize(.small)
                        .disabled(checking || node.validationMessage(t) != nil)
                    if checking { ProgressView().controlSize(.small) }
                    Text(device + " · " + (matchResult.isEmpty ? t("仅检查，不点击", "No input sent") : matchResult))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: node) { matchResult = "" }
        .onChange(of: device) { matchResult = "" }
    }

    private func checkMatch(_ target: String) {
        let draft = node
        guard let locator = try? draft.locator() else { return }
        checking = true
        matchResult = ""
        model.call("flow.find", ["device": target, "locator": locator]) { result in
            checking = false
            guard node == draft, device == target else { return }
            switch result {
            case .success(let value):
                if let point = (value as? [String: Any])?["point"] as? [String: Double],
                   let x = point["x"], let y = point["y"] {
                    matchResult = t("已匹配", "Matched") + String(format: " (%.3f, %.3f)", x, y)
                } else { matchResult = t("未匹配", "No match") }
            case .failure(let error): matchResult = model.readable(error)
            }
        }
    }
}

private struct FlowTemplateCapture: View {
    @ObservedObject var model: CenterModel
    let device: String?
    @Binding var path: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: NSImage?
    @State private var origin: CGPoint?
    @State private var current: CGPoint?
    @State private var selectionSize: CGSize = .zero
    @State private var error = ""
    private func t(_ zh:String,_ en:String)->String { model.text(zh,en) }
    var body: some View {
        VStack(spacing:12) {
            Text(t("拖动选择参考区域", "Drag to select a reference region")).font(.headline)
            if let image {
                GeometryReader { geometry in
                    let size = fitted(image.size,geometry.size)
                    ZStack(alignment:.topLeading) {
                        Image(nsImage:image).resizable().frame(width:size.width,height:size.height)
                        if let origin, let current {
                            Path { $0.addRect(rect(origin,current)) }.stroke(WbColor.accent,lineWidth:2)
                        }
                    }
                    .frame(width:size.width,height:size.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:0).onChanged { event in
                        selectionSize = size; origin = clamped(event.startLocation,size); current = clamped(event.location,size)
                    })
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            } else { ProgressView() }
            Text(error).foregroundStyle(WbColor.negative).font(.caption)
            HStack { Button(t("取消","Cancel")) { dismiss() }.keyboardShortcut(.cancelAction); Spacer(); Button(t("保存区域…","Save region…"),action:save).disabled(origin == nil || current == nil) }
        }.padding(20).frame(width:700,height:650).onAppear(perform:load)
    }
    private func fitted(_ image:CGSize,_ box:CGSize)->CGSize {
        let scale=min(box.width/image.width,box.height/image.height); return CGSize(width:image.width*scale,height:image.height*scale)
    }
    private func clamped(_ p:CGPoint,_ size:CGSize)->CGPoint { CGPoint(x:min(max(0,p.x),size.width),y:min(max(0,p.y),size.height)) }
    private func rect(_ a:CGPoint,_ b:CGPoint)->CGRect { CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y)) }
    private func load() {
        guard let device else { return }
        let url=URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("miko-flow-\(UUID().uuidString).png")
        model.call("media.screenshot",["device":device,"path":url.path]) { result in
            defer { try? FileManager.default.removeItem(at:url) }
            switch result { case .success: image=NSImage(contentsOf:url); if image == nil { error=t("无法读取截图","Could not read screenshot") }
            case .failure(let e): error=e.localizedDescription }
        }
    }
    private func save() {
        guard let image, let origin, let current, let cg=image.cgImage(forProposedRect:nil,context:nil,hints:nil) else { return }
        // The image fits the GeometryReader without letterboxing inside its gesture area.
        let shown=selectionSize, selection=rect(origin,current)
        guard shown.width > 0, shown.height > 0 else { return }
        let crop=CGRect(x:selection.minX/shown.width*CGFloat(cg.width), y:selection.minY/shown.height*CGFloat(cg.height),width:selection.width/shown.width*CGFloat(cg.width),height:selection.height/shown.height*CGFloat(cg.height)).integral
        guard crop.width > 0, crop.height > 0, let part=cg.cropping(to:crop), let data=NSBitmapImageRep(cgImage:part).representation(using:.png,properties:[:]) else { error=t("请选择有效区域","Select a valid region"); return }
        let panel=NSSavePanel(); panel.allowedContentTypes=[.png]; panel.nameFieldStringValue="template.png"
        guard panel.runOwnedModal() == .OK, let url=panel.url else { return }
        do { try data.write(to:url,options:.atomic); path=url.path; dismiss() } catch { self.error=error.localizedDescription }
    }
}

final class FlowEditorCloseActions {
    weak var window: NSWindow?
    var request: ((@escaping () -> Void) -> Void)?
    var navigate: ((FlowPage) -> Void)?
}

final class FlowEditorWindowController: NSWindowController, NSWindowDelegate {
    private weak var model: CenterModel?
    private let closeActions = FlowEditorCloseActions()
    private var appearanceSubscription: AnyCancellable?
    func show(_ page: FlowPage) { closeActions.navigate?(page) }
    init(model: CenterModel, initialDevices: Set<String>, page: FlowPage) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = model.text("自动化流程", "Automation Workflows")
        window.isReleasedWhenClosed = false
        window.appearance = model.windowAppearance
        window.configureWorkspaceHeader(identifier: "miko.workflows")
        window.contentMinSize = NSSize(width: 780, height: 620)
        super.init(window: window)
        window.delegate = self
        closeActions.window = window
        window.installFrostedContent(NSHostingView(rootView: FlowEditorView(model: model, initialDevices: initialDevices, page: page, closeActions: closeActions)))
        appearanceSubscription = model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                guard let self, let model = self.model else { return }
                self.window?.appearance = model.windowAppearance
                self.window?.title = model.text("自动化流程", "Automation Workflows")
            }
        }
    }
    required init?(coder: NSCoder) { nil }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let request = closeActions.request else { return true }
        request { [weak sender] in DispatchQueue.main.async { sender?.close() } }
        return false
    }
    func windowWillClose(_ notification: Notification) {
        closeActions.request = nil
        closeActions.navigate = nil
        let keepAlive = self
        let closing = window
        let model = self.model
        model?.flowEditorWindows.removeAll { $0 === self }
        model?.syncActivationPolicy(closing: closing)
        DispatchQueue.main.async { _ = keepAlive }
    }
}

extension CenterModel {
    func openFlowEditor(initialDevices: Set<String> = [], page: FlowPage = .library) {
        if initialDevices.isEmpty, let existing = flowEditorWindows.last {
            existing.show(page)
            presentWorkspaceWindow(existing.window)
            return
        }
        let controller = FlowEditorWindowController(model: self, initialDevices: initialDevices, page: initialDevices.isEmpty ? page : .editor)
        flowEditorWindows.append(controller)
        presentWorkspaceWindow(controller.window)
    }
}
