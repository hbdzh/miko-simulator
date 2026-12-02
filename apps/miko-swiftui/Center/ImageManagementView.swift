// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

struct ManagedImageDevice: Decodable {
    let id: String
    let name: String
}

struct ManagedSystemImage: Decodable, Identifiable {
    let api: Int
    let tag: String
    let abi: String
    let package: String
    let source: String
    let root: String
    let size_bytes: UInt64?
    let used_by: [ManagedImageDevice]
    let can_delete: Bool
    var id: String { "\(source):\(root):\(package)" }
}

struct CuttlefishOffer: Decodable, Identifiable {
    let build: String
    let version: String
    let api: Int
    let size_bytes: Int64
    var id: String { build }
}

final class ImageDownloadState: ObservableObject {
    @Published var offer: CuttlefishOffer?
    @Published private(set) var checkingOffer = false
    @Published private(set) var downloading = false
    @Published private(set) var downloadJob: String?
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var downloadMessage = ""
    @Published private(set) var error = ""
    @Published private(set) var cancelling = false
    @Published private(set) var cancelError: String?

    func checkOffer(model: CenterModel) {
        guard !checkingOffer, !downloading else { return }
        checkingOffer = true
        error = ""
        model.call("image.offer") { [self, weak model] result in
            checkingOffer = false
            guard let model else { return }
            do { offer = try model.decode(result.get(), as: CuttlefishOffer.self) }
            catch { self.error = model.text("无法获取官方镜像：", "Unable to find the official image: ") + model.readable(error) }
        }
    }

    func download(_ candidate: CuttlefishOffer, model: CenterModel) {
        guard !downloading else { return }
        downloading = true
        downloadJob = nil
        downloadProgress = nil
        error = ""
        downloadMessage = model.text("正在准备下载…", "Preparing download…")
        model.call("image.install", ["build": candidate.build], onProgress: { [weak model] message, job, progress in
            if let job, self.downloadJob != job {
                self.downloadJob = job
                model?.refreshJobs()
            }
            self.downloadProgress = progress
            if let model, message.hasPrefix("Unpacking ") {
                self.downloadMessage = model.text("正在解压系统镜像…", "Unpacking the system image…")
            } else {
                self.downloadMessage = OperationMessages.progress(message, language: model?.language ?? 0)
            }
        }) { [self, weak model] result in
            downloading = false
            downloadJob = nil
            cancelling = false
            cancelError = nil
            downloadMessage = ""
            guard let model else { return }
            model.refreshJobs()
            switch result {
            case .success: model.imageInventoryDidChange()
            case .failure(let failure):
                error = model.text("镜像安装未完成：", "Image installation did not finish: ") + model.readable(failure)
            }
        }
    }

    func cancel(model: CenterModel) {
        guard let job = downloadJob, !cancelling else { return }
        cancelling = true
        cancelError = nil
        model.call("jobs.cancel", ["job": job]) { [self, weak model] result in
            guard downloadJob == job else { return }
            if case .failure(let failure) = result {
                cancelling = false
                cancelError = model?.readable(failure) ?? failure.localizedDescription
            }
        }
    }
}

/// Management uses physical SDK copies, rather than the deduplicated image picker.
struct ImageManagementView: View {
    @ObservedObject var model: CenterModel
    @ObservedObject private var download: ImageDownloadState
    @State private var images: [ManagedSystemImage] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var removing = false
    @State private var installing = false
    @State private var inventoryError = ""
    @State private var removalError = ""
    @State private var target: ManagedSystemImage?

    init(model: CenterModel) {
        self.model = model
        self.download = model.imageDownload
    }

    private func load() {
        guard !loading else { return }
        loading = true; inventoryError = ""
        let revision = model.imageInventoryRevision
        model.call("image.inventory") { result in
            loading = false; loaded = true
            do { images = try model.decode(result.get(), as: [ManagedSystemImage].self) }
            catch { self.inventoryError = model.text("无法读取系统镜像：", "Unable to load system images: ") + model.readable(error) }
            if revision != model.imageInventoryRevision { load() }
        }
    }

    private func remove(_ image: ManagedSystemImage) {
        guard image.can_delete, !removing else { return }
        removing = true; removalError = ""
        model.call("image.remove", ["image": image.package, "source": image.source, "root": image.root]) { result in
            removing = false
            switch result {
            case .success: load()
            case .failure(let failure):
                removalError = model.text("无法删除镜像，请刷新后重试：", "Unable to remove the image. Refresh and try again: ") + model.readable(failure)
                load()
            }
        }
    }

    private func sourceLabel(_ image: ManagedSystemImage) -> String {
        if image.source == "managed" { return model.text("Cuttlefish · miko 管理", "Cuttlefish · managed by miko") }
        return image.source == "external" ? model.text("外部镜像 · 只读", "External image · read-only") : model.text("miko SDK", "miko SDK")
    }

    private func imageRow(_ image: ManagedSystemImage) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 16, weight: .medium)).foregroundStyle(WbColor.accentText)
                .frame(width: 38, height: 38)
                .background(WbColor.accentContainer.opacity(0.8), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("\(Device.apiLabel(image.api)) · \(Device.imageTagLabel(image.tag)) · \(image.abi)")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(WbColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(sourceLabel(image))
                    if let bytes = image.size_bytes {
                        Text("·")
                        Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))
                    }
                }
                .font(.system(size: 11)).foregroundStyle(WbColor.textSecondary)
                Text(image.root).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(WbColor.textSecondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(image.root)
                if !image.used_by.isEmpty {
                    Text(model.text("使用此版本的引擎：", "Engines using this image version: ") + image.used_by.map(\.name).joined(separator: "、"))
                        .font(.system(size: 11)).foregroundStyle(WbColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if image.source != "external" && !image.can_delete {
                    Text(model.text("此位置当前不可删除", "This location cannot currently be modified"))
                        .font(.system(size: 11)).foregroundStyle(WbColor.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if image.source != "external" {
                Button(model.text("删除…", "Remove…")) { target = image }
                    .buttonStyle(WbPillButtonStyle()).controlSize(.small)
                    .disabled(!image.can_delete || loading || removing)
                    .help(image.used_by.isEmpty ? model.text("删除系统镜像", "Remove system image") : model.text("引擎正在使用此镜像", "Engines use this image"))
                    .accessibilityLabel(model.text("删除镜像：", "Remove image: ") + "\(Device.apiLabel(image.api)) · \(Device.imageTagLabel(image.tag)) · \(image.abi)")
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wbDivider()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.text("系统镜像", "System images")).font(.windowHeading)
                    Text(model.text("查看已安装的镜像及使用它们的引擎。", "View installed images and the engines that use them."))
                        .font(.system(size: 12)).foregroundStyle(WbColor.textSecondary)
                }
                Spacer(minLength: 12)
                if model.usesCenterFixture {
                    Button(model.text("安装镜像…", "Install image…")) { installing = true }
                        .buttonStyle(.borderedProminent).controlSize(.regular).tint(WbColor.accent).disabled(loading || removing)
                } else {
                    Button(model.text("导入镜像…", "Import image…")) { model.chooseAvoImage { added in if added { load() } } }
                        .disabled(loading || removing || download.downloading || download.checkingOffer)
                    Button(model.text("下载最新镜像…", "Download latest…"), action: { download.checkOffer(model: model) })
                        .buttonStyle(.borderedProminent).controlSize(.regular).tint(WbColor.accent)
                        .disabled(loading || removing || download.downloading || download.checkingOffer)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            if download.checkingOffer || download.downloading {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(download.checkingOffer ? model.text("正在检查官方镜像…", "Checking official images…") : download.downloadMessage)
                        Spacer()
                        if download.downloadJob != nil {
                            Button(download.cancelling ? model.text("正在取消…", "Cancelling…") : model.text("取消下载", "Cancel download")) {
                                download.cancel(model: model)
                            }.disabled(download.cancelling)
                        }
                    }.font(.caption)
                    if let progress = download.downloadProgress, download.downloading { ProgressView(value: progress) }
                    else { ProgressView().controlSize(.small) }
                    if let error = download.cancelError {
                        Label(error, systemImage: WbIcon.warning).font(.caption)
                            .foregroundStyle(WbColor.negative).textSelection(.enabled)
                    }
                }.padding(.horizontal, 24).padding(.vertical, 10)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if loading && !loaded {
                        ProgressView(model.text("正在读取镜像…", "Loading images…")).controlSize(.small)
                            .frame(maxWidth: .infinity, minHeight: 180)
                    } else if images.isEmpty && inventoryError.isEmpty && download.error.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "square.3.layers.3d").font(.system(size: 24)).foregroundStyle(WbColor.textSecondary)
                            Text(model.text("没有已安装的系统镜像", "No system images installed"))
                                .font(.system(size: 13, weight: .medium))
                        }.frame(maxWidth: .infinity, minHeight: 180)
                    } else {
                        ForEach(images) { image in imageRow(image) }
                    }
                    ForEach([inventoryError, removalError, download.error].filter { !$0.isEmpty }, id: \.self) { error in
                        Text(error).font(.system(size: 11)).foregroundStyle(WbColor.negative).textSelection(.enabled)
                    }
                }.padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Text(model.text("外部 SDK 中的镜像由其所属工具管理。", "Images in external SDKs are managed by their owning tools."))
                    .font(.system(size: 11)).foregroundStyle(WbColor.textSecondary)
                Spacer()
                Button(model.text("刷新", "Refresh")) { removalError = ""; load() }.disabled(loading || removing)
                Button(download.downloading || download.checkingOffer ? model.text("后台继续", "Continue in Background") : model.text("完成", "Done")) {
                    model.finishImageManagement()
                }.keyboardShortcut(.cancelAction).disabled(removing)
            }
            .buttonStyle(WbPillButtonStyle()).controlSize(.regular)
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .onAppear(perform: load)
        .onChange(of: model.imageInventoryRevision) { _ in load() }
        .interactiveDismissDisabled(removing)
        .sheet(isPresented: $installing, onDismiss: load) {
            NewDeviceView(model: model, initialImageInstall: true, standaloneImageInstall: true)
                .environment(\.locale, Locale(identifier: model.language == 0 ? "en" : "zh-Hans"))
        }
        .alert(model.text("下载官方系统镜像？", "Download the official system image?"),
               isPresented: Binding(get: { download.offer != nil }, set: { if !$0 { download.offer = nil } }), presenting: download.offer) { candidate in
            Button(model.text("取消", "Cancel"), role: .cancel) { download.offer = nil }
            Button(model.text("下载", "Download")) { download.offer = nil; download.download(candidate, model: model) }
        } message: { candidate in
            Text(model.text("从 Google 下载 Android ", "Download Android ") + "\(candidate.version) · API \(candidate.api) · \(candidate.build)\n" + ByteCountFormatter.string(fromByteCount: candidate.size_bytes, countStyle: .file) + model.text("\n解压还需要额外磁盘空间。", "\nAdditional disk space is needed to unpack it."))
        }
        .alert(model.text("删除系统镜像？", "Remove system image?"),
               isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
               presenting: target) { image in
            Button(model.text("取消", "Cancel"), role: .cancel) { target = nil }
            Button(model.text("删除镜像", "Remove image"), role: .destructive) { target = nil; remove(image) }
        } message: { image in
            Text(model.text("将永久删除此 miko 管理的镜像：", "Permanently remove this miko-managed image: ")
                 + "\n\(Device.apiLabel(image.api)) · \(Device.imageTagLabel(image.tag)) · \(image.abi)\n\(image.root)\n\n"
                 + model.text("miko 只检查自身引擎的使用情况。", "miko only checks usage by its own engines."))
        }
    }
}
