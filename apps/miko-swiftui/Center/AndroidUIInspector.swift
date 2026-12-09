// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

struct InspectedUINode: Identifiable {
    let id = UUID()
    let depth: Int
    let text: String
    let resourceID: String
    let contentDesc: String
    let className: String
    let packageName: String
    let boundsText: String
    let normalizedX: Double?
    let normalizedY: Double?
    let clickable: Bool
    let visible: Bool

    var shortClass: String {
        className.split(separator: ".").last.map(String.init) ?? className
    }

    var normalizedCoordinateText: String? {
        guard let normalizedX, let normalizedY else { return nil }
        return String(format: "%.3f, %.3f", normalizedX, normalizedY)
    }

    var isInteresting: Bool {
        !text.isEmpty || !resourceID.isEmpty || !contentDesc.isEmpty || clickable
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty
            || text.localizedCaseInsensitiveContains(query)
            || resourceID.localizedCaseInsensitiveContains(query)
            || contentDesc.localizedCaseInsensitiveContains(query)
            || className.localizedCaseInsensitiveContains(query)
    }
}

private enum UIHierarchyParser {
    static func parse(_ value: Any) -> (screen: CGSize, nodes: [InspectedUINode]) {
        guard let payload = value as? [String: Any] else { return (.zero, []) }
        let screenMap = payload["screen"] as? [String: Any] ?? [:]
        let screen = CGSize(
            width: CGFloat((screenMap["width"] as? NSNumber)?.doubleValue ?? 0),
            height: CGFloat((screenMap["height"] as? NSNumber)?.doubleValue ?? 0)
        )
        let format = payload["format"] as? String ?? ""
        if format == "json", let tree = payload["tree"] as? [String: Any] {
            var nodes: [InspectedUINode] = []
            walkJSON(tree, depth: 0, screen: screen, out: &nodes)
            return (screen, nodes)
        }
        if format == "xml", let xml = payload["xml"] as? String, let data = xml.data(using: .utf8) {
            let parser = XMLParser(data: data)
            let collector = XMLNodeCollector(screen: screen)
            parser.delegate = collector
            parser.parse()
            return (screen, collector.nodes)
        }
        return (screen, [])
    }

    private static func walkJSON(_ raw: [String: Any], depth: Int, screen: CGSize, out: inout [InspectedUINode]) {
        let bounds = raw["bounds"] as? String ?? ""
        let center = normalizedCenter(bounds: bounds, screen: screen)
        out.append(InspectedUINode(
            depth: depth,
            text: raw["text"] as? String ?? "",
            resourceID: raw["resource-id"] as? String ?? "",
            contentDesc: raw["content-desc"] as? String ?? "",
            className: raw["class"] as? String ?? "",
            packageName: raw["package"] as? String ?? "",
            boundsText: bounds,
            normalizedX: center?.x,
            normalizedY: center?.y,
            clickable: raw["clickable"] as? Bool ?? false,
            visible: raw["visible"] as? Bool ?? true
        ))
        for child in raw["children"] as? [[String: Any]] ?? [] {
            walkJSON(child, depth: depth + 1, screen: screen, out: &out)
        }
    }

    static func normalizedCenter(bounds: String, screen: CGSize) -> (x: Double, y: Double)? {
        guard screen.width > 0, screen.height > 0 else { return nil }
        let nums = bounds
            .split { $0 == "[" || $0 == "]" || $0 == "," || $0 == " " }
            .compactMap(Double.init)
        guard nums.count == 4 else { return nil }
        let cx = ((nums[0] + nums[2]) / 2.0) / Double(screen.width)
        let cy = ((nums[1] + nums[3]) / 2.0) / Double(screen.height)
        return (min(1, max(0, cx)), min(1, max(0, cy)))
    }

    private final class XMLNodeCollector: NSObject, XMLParserDelegate {
        private let screen: CGSize
        private var depth = 0
        var nodes: [InspectedUINode] = []

        init(screen: CGSize) {
            self.screen = screen
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            guard elementName == "node" else { return }
            let bounds = attributeDict["bounds"] ?? ""
            let center = UIHierarchyParser.normalizedCenter(bounds: bounds, screen: screen)
            nodes.append(InspectedUINode(
                depth: depth,
                text: attributeDict["text"] ?? "",
                resourceID: attributeDict["resource-id"] ?? "",
                contentDesc: attributeDict["content-desc"] ?? "",
                className: attributeDict["class"] ?? "",
                packageName: attributeDict["package"] ?? "",
                boundsText: bounds,
                normalizedX: center?.x,
                normalizedY: center?.y,
                clickable: attributeDict["clickable"] == "true",
                visible: true
            ))
            depth += 1
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "node" { depth = max(0, depth - 1) }
        }
    }
}

struct AndroidUIInspectorSheet: View {
    @ObservedObject var model: CenterModel
    let deviceID: String
    var onSelect: ((InspectedUINode) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var error = ""
    @State private var screen = CGSize.zero
    @State private var nodes: [InspectedUINode] = []
    @State private var query = ""
    @State private var onlyInteractiveOrLabeled = true
    @State private var copiedFeedback = ""

    private func t(_ zh: String, _ en: String) -> String { model.text(zh, en) }

    private var bootID: String? {
        model.devices.first(where: { $0.id == deviceID && $0.running })?.boot_id
    }

    private var filteredNodes: [InspectedUINode] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return nodes.filter { node in
            guard !onlyInteractiveOrLabeled || !trimmed.isEmpty || node.isInteresting else { return false }
            return node.matches(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("Android 控件树检查器", "Android UI Inspector"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WbColor.textPrimary)
                    Text(screen.width > 0
                         ? t("分辨率 \(Int(screen.width))×\(Int(screen.height)) · 共 \(nodes.count) 个控件",
                             "Screen \(Int(screen.width))×\(Int(screen.height)) · \(nodes.count) nodes")
                         : t("抓取当前前台窗口的无障碍控件层级，用于查看 ID、文本与归一化坐标。",
                             "Inspect the foreground accessibility hierarchy for IDs, text, and normalized coordinates."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(WbColor.textSecondary)
                }
                Spacer()
                Button {
                    load()
                } label: {
                    Label(t("重新抓取", "Refresh"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(WbPillButtonStyle(prominent: true))
                .disabled(loading || bootID == nil)
            }

            HStack(spacing: 10) {
                NativeSearchField(
                    text: $query,
                    placeholder: t("搜索文本、Resource ID、描述或类名", "Search text, Resource ID, description or class"),
                    identifier: "android-ui-inspector-search"
                )
                    .frame(maxWidth: .infinity)
                Toggle(t("仅显示含标识/可点击控件", "Labeled or clickable only"), isOn: $onlyInteractiveOrLabeled)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
            }

            if !error.isEmpty {
                Label(error, systemImage: WbIcon.warning)
                    .font(.caption)
                    .foregroundStyle(WbColor.negative)
            } else if loading && nodes.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(t("正在读取当前界面控件树…", "Reading active window UI tree…"))
                        .font(.caption)
                        .foregroundStyle(WbColor.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredNodes.isEmpty {
                VStack(spacing: 6) {
                    Text(nodes.isEmpty ? t("暂无控件数据", "No UI nodes") : t("没有匹配的控件", "No matching UI nodes"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WbColor.textPrimary)
                    Text(t("确认目标引擎已开机并在前台显示应用，然后点击「重新抓取」。",
                           "Ensure the target engine is running and displaying an app, then click Refresh."))
                        .font(.caption)
                        .foregroundStyle(WbColor.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredNodes) { node in
                            nodeRow(node)
                        }
                    }
                    .padding(2)
                }
            }

            HStack {
                if !copiedFeedback.isEmpty {
                    Text(copiedFeedback)
                        .font(.caption)
                        .foregroundStyle(WbColor.positive)
                }
                Spacer()
                Button(t("关闭", "Close")) { dismiss() }
                    .buttonStyle(WbPillButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 560)
        .tint(WbColor.accent)
        .onAppear(perform: load)
    }

    private func nodeRow(_ node: InspectedUINode) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(node.shortClass)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WbColor.textPrimary)
                    if node.clickable {
                        Text(t("可点击", "Clickable"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(WbColor.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(WbColor.accent.opacity(0.14), in: Capsule())
                    }
                    if let coord = node.normalizedCoordinateText {
                        Text("(\(coord))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(WbColor.textSecondary)
                    }
                }
                if !node.text.isEmpty {
                    Text(t("文本：\(node.text)", "Text: \(node.text)"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(WbColor.textPrimary)
                        .lineLimit(2)
                }
                if !node.resourceID.isEmpty {
                    Text("ID: \(node.resourceID)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(WbColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !node.contentDesc.isEmpty {
                    Text(t("描述：\(node.contentDesc)", "Desc: \(node.contentDesc)"))
                        .font(.system(size: 11))
                        .foregroundStyle(WbColor.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Menu(t("复制", "Copy")) {
                if !node.resourceID.isEmpty {
                    Button(t("复制 Resource ID", "Copy Resource ID")) {
                        copyValue(node.resourceID, label: "Resource ID")
                    }
                }
                if !node.text.isEmpty {
                    Button(t("复制文本", "Copy Text")) {
                        copyValue(node.text, label: t("文本", "Text"))
                    }
                }
                if !node.contentDesc.isEmpty {
                    Button(t("复制内容描述", "Copy Content Desc")) {
                        copyValue(node.contentDesc, label: t("描述", "Desc"))
                    }
                }
                if let coord = node.normalizedCoordinateText {
                    Button(t("复制归一化坐标 (\(coord))", "Copy Normalized (\(coord))")) {
                        copyValue(coord, label: t("坐标", "Coordinates"))
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            if let onSelect {
                Button(t("填入节点", "Apply")) {
                    onSelect(node)
                    dismiss()
                }
                .buttonStyle(WbPillButtonStyle(prominent: true))
                .controlSize(.small)
            }
        }
        .padding(.leading, onlyInteractiveOrLabeled ? 10 : CGFloat(10 + min(node.depth, 6) * 12))
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .modifier(WbCardMaterial(radius: 10))
    }

    private func copyValue(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedFeedback = t("已复制 \(label)", "Copied \(label)")
    }

    private func load() {
        guard let bootID else {
            error = t("目标引擎未运行，请先启动引擎。", "Target engine is not running. Start the engine first.")
            return
        }
        loading = true
        error = ""
        model.call("avo.ui_dump", ["boot_id": bootID]) { result in
            loading = false
            switch result {
            case .success(let value):
                let parsed = UIHierarchyParser.parse(value)
                screen = parsed.screen
                nodes = parsed.nodes
                if nodes.isEmpty {
                    error = t("当前界面未返回可用控件节点。", "No UI hierarchy nodes were returned.")
                }
            case .failure(let failure):
                error = model.readable(failure)
            }
        }
    }
}
