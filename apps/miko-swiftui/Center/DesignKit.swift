// SPDX-License-Identifier: GPL-3.0-only
// Shared visual components for the SwiftUI centre.
//
// This is the product-level layer on top of the D41 design tokens: card frames,
// form rows, status labels, thumbnails and button styles that the device center,
// settings window and sheets compose. It intentionally contains no page layout
// and no strings; callers pass localised text.
import AppKit
import SwiftUI

// MARK: - Actions

/// Shared pill treatment for text actions across the centre and its panels.
struct WbPillButtonStyle: ButtonStyle {
    var prominent = false
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let isMini = controlSize == .mini
        let compact = controlSize == .small || isMini
        let foreground = prominent ? WbColor.accentOnAccent
            : (configuration.role == .destructive ? WbColor.negative : WbColor.textPrimary)
        let accentFill = configuration.role == .destructive ? WbColor.negative : WbColor.accent
        let background = prominent
            ? AnyShapeStyle(accentFill)
            : WbControlChrome.fill(blur: blur.isEnabled, colorScheme: colorScheme, pressed: configuration.isPressed)
        let border = prominent ? Color.clear
            : WbControlChrome.border(blur: blur.isEnabled, colorScheme: colorScheme)
        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, isMini ? 8 : (compact ? 10 : 14))
            .padding(.vertical, isMini ? 3 : (compact ? 4 : 6))
            .background(background, in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.5)
            )
            .opacity(isEnabled ? (configuration.isPressed && (prominent || (!blur.isEnabled && colorScheme == .dark)) ? 0.8 : 1.0) : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous))
    }
}

/// A shared macOS segmented control for mutually exclusive choices.
struct WbSegmentedControl<Value: Hashable>: View {
    struct Option {
        let value: Value
        let title: String
        var symbol: String? = nil
    }

    let label: String
    let selectedLabel: String
    @Binding var selection: Value
    let options: [Option]
    var iconOnly = false
    var segmentHeight: CGFloat = 28
    var fontSize: CGFloat = 12
    var inset: CGFloat = 3
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder var body: some View {
        let shape = RoundedRectangle(cornerRadius: WbRadius.lg, style: .continuous)
        let segments = HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let selected = selection == option.value
                Button { selection = option.value } label: {
                    HStack(spacing: 4) {
                        if let symbol = option.symbol { Image(systemName: symbol) }
                        if !iconOnly { Text(option.title).lineLimit(1) }
                    }
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundStyle(selected ? WbColor.accentOnAccent : WbColor.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: segmentHeight)
                    .background(selected ? WbColor.accent : .clear,
                                in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(option.title)
                .accessibilityLabel(option.title)
                .accessibilityValue(selected ? selectedLabel : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(inset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onMoveCommand { direction in
            guard isEnabled, let index = options.firstIndex(where: { $0.value == selection }) else { return }
            switch direction {
            case .left: selection = options[max(0, index - 1)].value
            case .right: selection = options[min(options.count - 1, index + 1)].value
            default: break
            }
        }
        let trackFill = WbControlChrome.fill(blur: blur.isEnabled, colorScheme: colorScheme)
        let trackBorder = WbControlChrome.border(blur: blur.isEnabled, colorScheme: colorScheme)
        segments
            .background(trackFill, in: shape)
            .overlay {
                if blur.isEnabled || colorScheme == .light {
                    shape.strokeBorder(trackBorder, lineWidth: 0.75).allowsHitTesting(false)
                }
            }
    }
}

// MARK: - Surfaces

/// Shared engine surfaces adapt to window translucency.
struct EngineCardMaterial: ViewModifier {
    var radius: CGFloat = 12
    var selected = false
    var hovered = false
    @ObservedObject private var blur = MikoWindowBlur.shared
    @Environment(\.colorScheme) private var colorScheme

    private var engineFill: Color {
        if !blur.isEnabled { return MikoColor.surfaceEngine.color }
        return colorScheme == .dark ? Color.white.opacity(0.06) : WbColor.textPrimary.opacity(0.065)
    }

    private var engineBorder: Color {
        if blur.isEnabled {
            return colorScheme == .dark ? Color.white.opacity(0.08) : WbColor.textPrimary.opacity(0.085)
        }
        return colorScheme == .dark ? Color.white.opacity(0.05) : WbColor.textPrimary.opacity(0.045)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return content
            .background(selected ? WbColor.accent.opacity(0.09)
                        : Color.white.opacity(hovered ? (colorScheme == .dark ? 0.035 : 0.13) : 0), in: shape)
            .background(engineFill, in: shape)
            .overlay(shape.strokeBorder(selected ? WbColor.accent.opacity(0.8) : engineBorder,
                                        lineWidth: selected ? 1.5 : 0.75).allowsHitTesting(false))
    }
}

struct WbCardMaterial: ViewModifier {
    var radius: CGFloat = 16

    func body(content: Content) -> some View {
        content.modifier(PlayerGlassSurface(cornerRadius: radius))
    }
}

extension View {
    /// Native, borderless menu picker; keeps standard keyboard and accessibility behavior.
    func wbDropdownStyle() -> some View {
        pickerStyle(.menu).buttonStyle(.borderless).controlSize(.regular)
    }
}

extension View {
    /// Card material without an extra layout wrapper, for views that already
    /// manage their own padding.
    func wbCardSurface(radius: CGFloat = 16) -> some View {
        modifier(WbCardMaterial(radius: radius))
    }

    func wbDivider() -> some View {
        overlay(alignment: .bottom) { WbDivider() }
    }
}

struct WbDivider: View {
    @ObservedObject private var blur = MikoWindowBlur.shared

    var body: some View {
        Rectangle().fill(blur.isEnabled ? AnyShapeStyle(Color.primary.opacity(0.12)) : AnyShapeStyle(WbColor.borderSubtle)).frame(height: 1)
    }
}

// MARK: - Headers and labels

/// A card header: title on the left, an optional trailing control on the right.
struct WbCardHeader<Trailing: View>: View {
    var title: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: WbSpace.sm) {
            Text(title)
                .wbFont(WbType.title)
                .foregroundStyle(WbColor.textPrimary)
            Spacer(minLength: WbSpace.sm)
            trailing()
        }
    }
}

extension WbCardHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title, trailing: { EmptyView() })
    }
}

// MARK: - Status

enum WbStatusTone {
    case running, starting, stopped, error, busy, neutral

    var color: Color {
        switch self {
        case .running: return WbColor.positive
        case .starting: return WbColor.warning
        case .busy: return WbColor.warning
        case .error: return WbColor.negative
        case .stopped, .neutral: return WbColor.textTertiary
        }
    }
}

/// Status is a small dot plus a label, never a saturated pill.
struct WbStatusLabel: View {
    var text: String
    var tone: WbStatusTone

    var body: some View {
        HStack(spacing: WbSpace.xxs + 2) {
            Circle()
                .fill(tone.color)
                .frame(width: 6, height: 6)
            Text(text)
                .wbFont(WbType.label)
                .foregroundStyle(tone == .stopped || tone == .neutral ? WbColor.textSecondary : tone.color)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Cached images

/// One cached image, or a remembered miss so a missing file is not retried
/// from every view body evaluation.
private final class WbCachedImage: NSObject {
    let image: NSImage?
    lazy var coverTint: Color? = {
        guard let image, let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let pixel = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: pixel)?.cgContext else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel.colorAt(x: 0, y: 0).map { Color(nsColor: $0) }
    }()

    init(_ image: NSImage?) {
        self.image = image
    }
}

/// Bounded, thread-safe cache for the images the device views load from disk.
///
/// `WbAppIcon` and `DeviceArt` used to read their files from inside `body`,
/// repeating the IO whenever SwiftUI re-evaluates a row (device events, status
/// ticks, selection changes). `NSCache` is thread-safe and evicts under memory
/// pressure; `countLimit` keeps the cache small even when the SDK lists many
/// installed apps.
enum WbImageCache {
    private static let images: NSCache<NSString, WbCachedImage> = {
        let cache = NSCache<NSString, WbCachedImage>()
        cache.countLimit = 64
        return cache
    }()

    /// An image at an absolute file path, or `nil` when the file is missing or
    /// not a decodable image. Misses are cached too.
    static func image(atPath path: String) -> NSImage? {
        file(atPath: path).image
    }

    @MainActor static func coverTint(atPath path: String?) -> Color? {
        path.flatMap { file(atPath: $0).coverTint }
    }

    private static func file(atPath path: String) -> WbCachedImage {
        cachedImage(for: "file:\(path)") {
            NSImage(contentsOfFile: path)
        }
    }

    private static func cachedImage(for key: String, load: () -> NSImage?) -> WbCachedImage {
        let cacheKey = key as NSString
        if let cached = images.object(forKey: cacheKey) {
            return cached
        }
        let image = WbCachedImage(load())
        images.setObject(image, forKey: cacheKey)
        return image
    }
}

// MARK: - Device thumbnail

/// AppKit-drawn device artwork inside a rounded bezel, matching the card system.
// MARK: - App tile

struct WbAppIcon: View {
    var symbol: String
    var imagePath: String? = nil
    var size: CGFloat = 28

    var body: some View {
        Group {
            if let imagePath, let image = WbImageCache.image(atPath: imagePath) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .fill(WbColor.control)
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.46, weight: .medium))
                        .foregroundStyle(WbColor.textSecondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
    }
}

// MARK: - Buttons

// MARK: - Form rows

/// One settings row: label (+ optional detail) on the left, a control on the right.
struct WbFormRow<Control: View>: View {
    var label: String
    var detail: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: WbSpace.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .wbFont(WbType.body)
                    .foregroundStyle(WbColor.textPrimary)
                if let detail {
                    Text(detail)
                        .wbFont(WbType.caption)
                        .foregroundStyle(WbColor.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: WbSpace.md)
            control()
        }
        .frame(minHeight: 44)
        .padding(.horizontal, WbSpace.lg)
    }
}

extension WbFormRow where Control == EmptyView {
    init(label: String, detail: String? = nil) {
        self.init(label: label, detail: detail, control: { EmptyView() })
    }
}

/// Row divider inset from the card edge, for grouped form rows.
struct WbRowDivider: View {
    var inset: CGFloat = WbSpace.lg
    var body: some View {
        Rectangle()
            .fill(WbColor.borderSubtle)
            .frame(height: 1)
            .padding(.leading, inset)
    }
}

// MARK: - Sidebar

/// The main working windows use one full-height rail and a single content surface.
/// The top of the rail is reserved for the native window buttons.
struct WbWindowHeader<Actions: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(WbColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .fixedSize()
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(WbColor.textSecondary)
                    .lineLimit(1).truncationMode(.middle).help(detail)
            }
            Spacer(minLength: 16)
            actions()
        }
        .padding(.leading, 20)
        .padding(.trailing, 28)
        .frame(height: 50)
        .background {
            WbWindowSurface(ignoreSafeArea: false)
                .gesture(WindowDragGesture())
                .accessibilityHidden(true)
        }
    }
}

struct WbTextTab: View {
    let title: String
    let selected: Bool
    var width: CGFloat? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? WbColor.textPrimary : WbColor.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 4)
                .frame(height: 35)
                .overlay(alignment: .bottom) {
                    if selected { Capsule().fill(WbColor.accent).frame(height: 2.5) }
                }
                .frame(width: width)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct WbWorkspace<Header: View, Navigation: View, Detail: View>: View {
    @ViewBuilder var header: () -> Header
    @ViewBuilder var navigation: () -> Navigation
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        VStack(spacing: 0) {
            header()
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    navigation()
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 14)
                .frame(width: 184)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                detail()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .wbWindowSurface(ignoreSafeArea: false)
        .ignoresSafeArea(.container, edges: .top)
    }
}

struct WbNavigationButton: View {
    @ObservedObject private var blur = MikoWindowBlur.shared
    let title: String
    let icon: String
    var selected = false
    let action: () -> Void

    var body: some View {
        let fill: AnyShapeStyle = if selected {
            blur.isEnabled ? AnyShapeStyle(Color.primary.opacity(0.09)) : AnyShapeStyle(WbColor.raised)
        } else {
            AnyShapeStyle(.clear)
        }
        Button(action: action) {
            Label {
                Text(title).lineLimit(1).minimumScaleFactor(0.9)
            } icon: {
                Image(systemName: icon).frame(width: 20)
            }
            .font(.system(size: 13, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? WbColor.accentText : WbColor.textPrimary)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .background(fill,
                        in: RoundedRectangle(cornerRadius: WbRadius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }
}

// MARK: - Progress

struct WbProgressLine: View {
    var text: String
    var value: Double?

    var body: some View {
        HStack(alignment: .center, spacing: WbSpace.sm) {
            Text(text)
                .wbFont(WbType.caption)
                .monospacedDigit()
                .foregroundStyle(WbColor.textSecondary)
                .lineLimit(1)
            if let value {
                AvoSlimProgressBar(value: min(max(value, 0), 1))
                    .frame(minWidth: 120)
            }
        }
    }
}
