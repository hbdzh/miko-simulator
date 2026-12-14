// SPDX-License-Identifier: GPL-3.0-only
// Search content hosted by PaletteWindowController. Native window chrome owns
// its shadow and focus; the catalog/filter/keyboard selection remain in the model.

import SwiftUI

struct CommandPaletteView: View {
    @ObservedObject var model: CenterModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// VoiceOver label for a row: title, then the subtitle that explains it.
    private func paletteRowLabel(_ entry: PaletteEntry) -> String {
        entry.subtitle.isEmpty ? entry.title : entry.title + "，" + entry.subtitle
    }

    private func sectionTitle(_ kind: PaletteKind) -> String {
        switch kind {
        case .application: return model.text("应用", "Apps")
        case .device: return model.text("引擎", "Engines")
        default: return model.text("工具与设置", "Tools & Settings")
        }
    }

    var body: some View {
        let entries = model.paletteFiltered
        let selectedID = entries.first { $0.id == model.paletteSelectedID }?.id ?? entries.first?.id
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                PaletteSearchField(text: $model.paletteQuery,
                                   placeholder: model.text("搜索应用、引擎或命令…", "Search apps, engines, or commands…"))
                    .frame(height: 32)
            }
            .padding(.horizontal, 22)
            .frame(height: 68)
            Divider()
            if entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 24)).foregroundStyle(WbColor.textSecondary)
                    Text(model.paletteEmptyText).font(.system(size: 13)).foregroundStyle(WbColor.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                let selected = entry.id == selectedID
                                if index == 0 || entries[index - 1].section != entry.section {
                                    Text(sectionTitle(entry.section)).font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 5)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                Button {
                                    model.activatePaletteEntry(entry.id)
                                } label: { PaletteRow(entry: entry, selected: selected) }
                                .buttonStyle(.plain)
                                .onHover { if $0 { model.paletteSelectedID = entry.id } }
                                .accessibilityLabel(paletteRowLabel(entry))
                                .accessibilityHint(model.text("按 Return 运行", "Press Return to run"))
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .help(entry.title)
                            }
                        }.padding(8)
                    }
                    .onChange(of: selectedID) { _, id in
                        if let id {
                            withAnimation(WbMotion.scroll.animation(reduceMotion: reduceMotion)) { proxy.scrollTo(id) }
                        }
                    }
                }
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(LightweightPanelSurface())
        .tint(WbColor.accent)
        .preferredColorScheme(model.colorScheme)
        .environment(\.locale, Locale(identifier: model.language == 0 ? "en" : "zh-Hans"))
    }
}

private struct PaletteRow: View {
    let entry: PaletteEntry
    let selected: Bool

    private var symbol: String {
        switch entry.action {
        case .openApp, .openDevice: return "arrow.up.forward.app"
        case .startDevice: return WbIcon.play
        case .stopDevice: return WbIcon.stop
        case .restartDevice: return WbIcon.refresh
        case .editDevice: return WbIcon.settings
        case .deleteDevice: return WbIcon.trash
        case .folderSync: return "arrow.triangle.2.circlepath"
        case .advancedTools, .tool: return WbIcon.advancedTools
        case .rootTools: return WbIcon.rootTab
        case .installAPK: return WbIcon.installAPK
        case .sendFile: return "paperplane"
        case .screenshot: return WbIcon.camera
        case .record: return WbIcon.record
        case .newDevice: return WbIcon.plus
        case .setupSDK: return "shippingbox"
        case .settings: return WbIcon.settings
        case .toggleAppearance: return "circle.lefthalf.filled"
        case .tasks: return WbIcon.tasks
        case .openSynchronizer: return "rectangle.on.rectangle"
        case .engineManagement: return "cpu"
        case .systemStatus: return "chart.bar.xaxis"
        case .imageManagement: return "externaldrive"
        case .workflows: return "point.3.connected.trianglepath.dotted"
        case .flowSchedules: return "clock"
        case .flowHistory: return "clock.arrow.circlepath"
        case .compatibility: return "checklist"
        }
    }

    var body: some View {
        HStack(spacing: WbSpace.md) {
            Image(systemName: symbol)
                .font(.system(size: WbIconSize.iconSm, weight: .medium))
                .frame(width: WbIconSize.iconMd)
                .foregroundStyle(selected ? WbColor.accentText : WbColor.textSecondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: WbSpace.xxs) {
                Text(entry.title).lineLimit(1).truncationMode(.middle).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WbColor.textPrimary)
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle).font(.system(size: 11)).foregroundStyle(WbColor.textSecondary).lineLimit(1)
                }
            }
            Spacer(minLength: WbSpace.sm)
            if !entry.keyboard.isEmpty {
                Text(entry.keyboard)
                    .wbFont(WbType.caption)
                    .foregroundStyle(WbColor.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, WbSpace.md)
        .frame(height: 54)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? WbColor.accentContainer : Color.clear, in: RoundedRectangle(cornerRadius: WbRadius.sm, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// A borderless editor with a separate symbol, like Spotlight's search bar.
struct PaletteSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.identifier = NSUserInterfaceItemIdentifier("palette-search")
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20)
        field.delegate = context.coordinator
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        if field.stringValue != text { field.stringValue = text }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteSearchField
        init(_ parent: PaletteSearchField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
    }
}
