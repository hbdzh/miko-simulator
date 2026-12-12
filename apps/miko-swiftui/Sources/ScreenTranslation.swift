// SPDX-License-Identifier: GPL-3.0-only
// Uses the Vision and Translation approach in Avo's ScreenTextEngine and ScreenTranslation.
import AppKit
import SwiftUI
import Translation
import Vision

struct ScreenTranslationBlock {
    let text: String
    let rect: CGRect // Normalized, top left origin.
}

final class ScreenTranslation: ObservableObject {
    @Published var active = false
    @Published var configuration: TranslationSession.Configuration?
    @Published var plates: [ScreenTranslationBlock] = []
    @Published var message = ""
    @Published var target: String = UserDefaults.standard.string(forKey: "screenTranslationTarget") ??
        (Locale.current.language.languageCode?.identifier == "zh" ? "zh-Hans" : "en")
    var capture: (() -> CGImage?)?
    var language = 1
    private var timer: Timer?
    private var working = false
    @Published private(set) var failedTranslation = false
    private var generation = 0
    private var pending: [ScreenTranslationBlock] = []
    private var cache: [String: String] = [:]
    private var dimensions = CGSize(width: 1, height: 1)

    func toggle() {
        active.toggle()
        generation += 1
        if active {
            failedTranslation = false
            message = t("正在识别画面文字…", "Reading screen text…", language)
            scan()
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.scan() }
            }
        } else {
            timer?.invalidate(); timer = nil
            configuration = nil; plates = []; message = ""; working = false
        }
    }

    func setTarget(_ value: String) {
        guard target != value else { return }
        target = value
        UserDefaults.standard.set(value, forKey: "screenTranslationTarget")
        cache.removeAll(); plates = []; generation += 1; working = false; failedTranslation = false; configuration = nil
        if active { message = t("正在识别画面文字…", "Reading screen text…", language); scan() }
    }

    func makeView() -> NSView {
        TranslationHostingView(rootView: ScreenTranslationView(model: self))
    }

    func retry() {
        guard active, failedTranslation else { return }
        generation += 1
        failedTranslation = false
        configuration = nil
        message = t("正在识别画面文字…", "Reading screen text…", language)
        scan()
    }

    private func scan() {
        guard active else { return }
        guard let image = capture?() else {
            if working || failedTranslation {
                generation += 1
                working = false
                failedTranslation = false
                configuration = nil
                pending = []
            }
            plates = []
            message = t("等待引擎画面…", "Waiting for the engine display…", language)
            return
        }
        guard !working, !failedTranslation else { return }
        if plates.isEmpty { message = t("正在识别画面文字…", "Reading screen text…", language) }
        working = true
        let requestGeneration = generation
        let size = CGSize(width: image.width, height: image.height)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            request.minimumTextHeight = Float(min(1, 12 / Double(max(image.height, 1))))
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
                let blocks = (request.results ?? []).compactMap { observation -> ScreenTranslationBlock? in
                    guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.3,
                          candidate.string.rangeOfCharacter(from: .letters) != nil else { return nil }
                    let box = observation.boundingBox
                    return ScreenTranslationBlock(text: candidate.string,
                        rect: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
                }
                DispatchQueue.main.async { self?.recognized(blocks, size: size, generation: requestGeneration) }
            } catch {
                DispatchQueue.main.async { self?.failed(error, generation: requestGeneration) }
            }
        }
    }

    private func recognized(_ blocks: [ScreenTranslationBlock], size: CGSize, generation request: Int) {
        guard active, request == generation else { return }
        dimensions = size
        pending = blocks
        if blocks.isEmpty {
            plates = []; message = t("当前画面没有可翻译的文字", "No text to translate", language); working = false
            return
        }
        if blocks.allSatisfy({ cache[$0.text] != nil }) { display(); working = false; return }
        message = t("正在翻译…", "Translating…", language)
        if var current = configuration, current.target == Locale.Language(identifier: target) {
            current.invalidate(); configuration = current
        } else {
            configuration = TranslationSession.Configuration(target: Locale.Language(identifier: target))
        }
    }

    func job() -> (Int, [ScreenTranslationBlock]) { (generation, pending) }
    func complete(_ translations: [String], blocks: [ScreenTranslationBlock], generation request: Int) {
        guard active, request == generation else { return }
        for (block, translated) in zip(blocks, translations) { cache[block.text] = translated }
        if cache.count > 2000 { cache.removeAll() ; for (block, translated) in zip(blocks, translations) { cache[block.text] = translated } }
        display(); working = false
    }
    func failed(_ error: Error, generation request: Int) {
        guard active, request == generation else { return }
        message = t("翻译不可用：", "Translation unavailable: ", language) + error.localizedDescription
        failedTranslation = true
        plates = []
        working = false
    }
    private func display() {
        plates = pending.compactMap { block in
            guard let text = cache[block.text], !text.isEmpty, text != block.text else { return nil }
            return ScreenTranslationBlock(text: text, rect: block.rect)
        }
        message = ""
    }
    func displayRect(in size: CGSize) -> CGRect {
        let scale = min(size.width / dimensions.width, size.height / dimensions.height)
        let width = dimensions.width * scale, height = dimensions.height * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }
}

private final class TranslationHostingView: NSHostingView<ScreenTranslationView> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard rootView.model.active, rootView.model.failedTranslation else { return nil }
        let local = convert(point, from: superview)
        let top = isFlipped ? local.y : bounds.height - local.y
        let width = min(bounds.width, 360)
        guard (6...54).contains(top), abs(local.x - bounds.midX) <= width / 2 else { return nil }
        return super.hitTest(point)
    }
}

struct ScreenTranslationMenu: View {
    @ObservedObject var model: ScreenTranslation
    let language: Int

    var body: some View {
        Button(model.active ? t("关闭屏幕翻译", "Turn Off Screen Translation", language)
                            : t("开启屏幕翻译", "Turn On Screen Translation", language)) { model.toggle() }
        if model.active && model.failedTranslation {
            Button(t("重试屏幕翻译", "Retry Screen Translation", language)) { model.retry() }
        }
        TranslationTargetPicker(model: model, language: language)
    }
}

struct TranslationTargetPicker: View {
    @ObservedObject var model: ScreenTranslation
    let language: Int

    var body: some View {
        Picker(t("翻译为", "Translate Into", language), selection: Binding(
            get: { model.target }, set: { model.setTarget($0) }
        )) {
            Text(t("简体中文", "Simplified Chinese", language)).tag("zh-Hans")
            Text(t("英语", "English", language)).tag("en")
            Text(t("日语", "Japanese", language)).tag("ja")
            Text(t("韩语", "Korean", language)).tag("ko")
        }
    }
}

private struct ScreenTranslationView: View {
    @ObservedObject var model: ScreenTranslation
    var body: some View {
        GeometryReader { geometry in
            if model.active {
                let area = model.displayRect(in: geometry.size)
                ForEach(Array(model.plates.enumerated()), id: \.offset) { _, block in
                    let rect = block.rect
                    Text(block.text)
                        .font(.system(size: max(9, min(24, rect.height * area.height * 0.8))))
                        .foregroundStyle(WbColor.textPrimary)
                        .lineLimit(2).minimumScaleFactor(0.6)
                        .padding(.horizontal, 2).padding(.vertical, 1)
                        .frame(minWidth: max(1, rect.width * area.width), minHeight: max(1, rect.height * area.height), alignment: .leading)
                        .background(WbColor.raised, in: RoundedRectangle(cornerRadius: 3))
                        .position(x: area.minX + (rect.minX + rect.width / 2) * area.width,
                                  y: area.minY + (rect.minY + rect.height / 2) * area.height)
                }
                if !model.message.isEmpty {
                    HStack(spacing: 8) {
                        Text(model.message).font(.caption).foregroundStyle(WbColor.textPrimary)
                            .lineLimit(2).help(model.message)
                        if model.failedTranslation {
                            Button(t("重试", "Retry", model.language), action: model.retry)
                                .buttonStyle(WbPillButtonStyle()).controlSize(.small)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: min(360, max(1, geometry.size.width - 12)), maxHeight: 48)
                    .background(WbColor.raised, in: RoundedRectangle(cornerRadius: 8))
                    .position(x: geometry.size.width / 2, y: 30)
                }
            }
        }
        .translationTask(model.configuration) { session in
            let (generation, blocks) = await MainActor.run { model.job() }
            do {
                let requests = blocks.enumerated().map { TranslationSession.Request(sourceText: $1.text, clientIdentifier: String($0)) }
                let responses = try await session.translations(from: requests)
                var translated = blocks.map(\.text)
                for response in responses {
                    if let index = response.clientIdentifier.flatMap(Int.init), translated.indices.contains(index) {
                        translated[index] = response.targetText
                    }
                }
                await MainActor.run { model.complete(translated, blocks: blocks, generation: generation) }
            } catch { await MainActor.run { model.failed(error, generation: generation) } }
        }
    }
}
