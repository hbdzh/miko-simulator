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
            if locatorType == "template" {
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

struct FlowEditorView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme
    let initialDevices: Set<String>
    var closeActions: FlowEditorCloseActions? = nil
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
    @State private var runTargets: [Device] = []
    @State private var outcomes: [String: (success: Bool, detail: String)] = [:]
    private var dirty: Bool { name != savedName || nodes != savedNodes }
    @State private var message = ""
    @State private var screenshots = false
    @State private var paused = false
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private func t(_ zh: String, _ en: String) -> String { model.text(zh,en) }
    private var running: [Device] { model.devices.filter(\.running) }
    private var displayedTargets: [Device] {
        let activeIDs = Set(running.map(\.id))
        return running + runTargets.filter { !activeIDs.contains($0.id) }
    }
    private func flow() throws -> [String:Any] { ["name":name,"nodes":try nodes.map { try $0.json() }] }
    private var selectedRunning: Set<String> { selected.intersection(Set(running.map(\.id))) }
    private var scriptTarget: String? { running.first { selectedRunning.contains($0.id) }?.id }
    private var incomplete: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || nodes.contains { $0.firstInvalidNode(t) != nil }
    }

    init(model: CenterModel, initialDevices: Set<String>, closeActions: FlowEditorCloseActions? = nil) {
        self.model = model
        self.initialDevices = initialDevices
        self.closeActions = closeActions
        let defaultName = model.text("新建流程", "Workflow")
        _name = State(initialValue: defaultName)
        _savedName = State(initialValue: defaultName)
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceTitlebar { toolbar }
            WbDivider()
            HStack(spacing: 0) {
                canvas.disabled(saving)
                if showRunSidebar {
                    WbDivider().frame(width: 1)
                    runSidebar.frame(width: 272)
                }
            }
        }
        .frame(minWidth: 780, minHeight: 620)
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
        .textFieldStyle(WbTextFieldStyle())
        .tint(WbColor.accent)
        .onAppear { selected = initialDevices.intersection(Set(running.map(\.id))); refresh(); updateCloseAction() }
        .onChange(of: dirty) { _ in updateCloseAction() }
        .onChange(of: saving) { _ in updateCloseAction() }
        .onReceive(timer) { _ in refresh() }
        .onChange(of: running.map(\.id)) { ids in selected.formIntersection(Set(ids)) }
        .onChange(of: scriptTarget, initial: true) { _, _ in loadRecordings() }
        .onReceive(NotificationCenter.default.publisher(for: .playerScriptsChanged)) { _ in loadRecordings() }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(t("自动化流程", "Workflows"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(WbColor.textPrimary)
                .fixedSize()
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
            if dirty {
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
                Button(t("保存为可执行流程…", "Save as Executable Workflow…"), action: exportDraft)
                    .buttonStyle(WbPillButtonStyle()).disabled(saving || validating)
            }
            Menu {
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
                Button(action: run) {
                    Label(t("运行所选引擎", "Run on selected engines") + " (\(selectedRunning.count))", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(WbPillButtonStyle(prominent: true))
                .disabled(selectedRunning.isEmpty || nodes.isEmpty || saving || validating || runTargets.count != outcomes.count)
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
                if statuses[device.id] != nil {
                    Menu {
                        ForEach(["pause", "resume", "step", "stop"], id: \.self) { command in
                            Button(label(command)) { control(device.id, command) }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(t("调试控制", "Debug controls"))
                }
            }
            if let outcome = outcomes[device.id] {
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

    private func label(_ command:String) -> String {
        switch command { case "pause": return t("暂停","Pause"); case "resume": return t("继续","Resume"); case "step": return t("单步","Step"); default:return t("停止","Stop") }
    }
    private func refresh() {
        for device in running {
            model.call("flow.status",["device":device.id]) { result in
                if case .success(let raw) = result, let status = raw as? [String:Any] {
                    statuses[device.id] = "\((status["paused"] as? Bool == true) ? t("已暂停", "Paused") : t("运行中", "Running")) · \(status["node"] as? String ?? "")"
                } else { statuses.removeValue(forKey:device.id) }
            }
        }
    }
    private func control(_ device:String,_ command:String) {
        model.call("flow.control",["device":device,"command":command]) { result in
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
            let startPaused = paused
            let saveScreenshots = screenshots
            validating = true
            message = ""
            model.call("flow.validate", ["flow": payload]) { result in
                validating = false
                if case .failure(let error) = result {
                    message = model.readable(error)
                    return
                }
                runTargets = targets
                outcomes.removeAll()
                for engine in targets {
                    let device = engine.id
                    statuses[device] = t("正在启动…", "Starting…")
                    model.call("flow.run", ["device": device, "flow": payload, "start_paused": startPaused, "screenshots": saveScreenshots],
                               onProgress: { text, _, _ in statuses[device] = text }) { result in
                        switch result {
                        case .success(let data):
                            outcomes[device] = (true, runDetail(data as? [String: Any]))
                        case .failure(let error):
                            let data = (error as? CenterMessageError)?.data
                            outcomes[device] = (false, runDetail(data, fallback: model.readable(error)))
                        }
                        statuses.removeValue(forKey: device)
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
        do {
            let bytes = try Data(contentsOf: url)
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
            validationAttempted = false
            invalidNode = nil
            message = ""
        } catch { message = model.readable(error) }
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
            }.pickerStyle(.segmented)
            if node.locatorType == "ui" {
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
}

final class FlowEditorWindowController: NSWindowController, NSWindowDelegate {
    private weak var model: CenterModel?
    private let closeActions = FlowEditorCloseActions()
    private var appearanceSubscription: AnyCancellable?
    init(model: CenterModel, initialDevices: Set<String>) {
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
        window.installFrostedContent(NSHostingView(rootView: FlowEditorView(model: model, initialDevices: initialDevices, closeActions: closeActions)))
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
        let keepAlive = self
        let closing = window
        let model = self.model
        model?.flowEditorWindows.removeAll { $0 === self }
        model?.syncActivationPolicy(closing: closing)
        DispatchQueue.main.async { _ = keepAlive }
    }
}

extension CenterModel {
    func openFlowEditor(initialDevices: Set<String>) {
        let controller = FlowEditorWindowController(model: self, initialDevices: initialDevices)
        flowEditorWindows.append(controller)
        presentWorkspaceWindow(controller.window)
    }
}
