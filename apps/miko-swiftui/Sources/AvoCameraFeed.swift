// SPDX-License-Identifier: GPL-3.0-only
// Camera control events and MJPEG framing adapted from Avo's CameraFeed.swift (Apache-2.0).
import AVFoundation
import CoreImage
import Darwin
import Foundation

enum AvoCameraFeed {
    private struct Format: Equatable, Sendable {
        let width: Int
        let height: Int
        let fps: Int
    }

    static func macDevice(_ id: String) -> AVCaptureDevice? {
        id.isEmpty ? AVCaptureDevice.default(for: .video) : AVCaptureDevice(uniqueID: id)
    }

    static func run(_ arguments: [String]) throws {
        guard arguments.count == 5 else { throw POSIXError(.EINVAL) }
        let socketPath = arguments[0]
        let sources = [(arguments[1], arguments[2]), (arguments[3], arguments[4])]
        let sizes = [(640, 480), (1280, 720), (1920, 1080)]
        let prepared: [Task<[Data?], Never>?] = sources.map { kind, file in
            guard kind == "image" || kind == "video" else { return nil }
            return Task.detached {
                let url = URL(fileURLWithPath: file)
                let image: CIImage?
                if kind == "image" {
                    image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
                } else {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    generator.appliesPreferredTrackTransform = true
                    if let (frame, _) = try? await generator.image(at: .zero) {
                        image = CIImage(cgImage: frame)
                    } else {
                        image = nil
                    }
                }
                guard let image else { return [] }
                let context = CIContext()
                return sizes.map { width, height in
                    try? jpeg(image, format: Format(width: width, height: height, fps: 30), context: context)
                }
            }
        }
        // Keep separate feed connections so simultaneous cameras cannot interleave packets.
        let firstFrameOutputs: [FileHandle?] = sources.map { kind, _ in
            guard kind == "image" || kind == "video" else { return nil }
            return try? FileHandle(fileDescriptor: connect(socketPath, command: "camera feed"), closeOnDealloc: true)
        }
        let socket = try connect(socketPath, command: "subscribe")
        guard let input = fdopen(socket, "r") else {
            close(socket)
            throw POSIXError(.EIO)
        }
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        var formats: [Int: Format] = [:]
        var tasks: [Int: Task<Void, Never>] = [:]
        defer {
            tasks.values.forEach { $0.cancel() }
            prepared.forEach { $0?.cancel() }
            firstFrameOutputs.forEach { try? $0?.close() }
            free(buffer)
            fclose(input)
        }
        while getline(&buffer, &capacity, input) >= 0, let buffer {
            let parts = String(cString: buffer).split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3, parts[0] == "camera", let index = Int(parts[1]),
                  sources.indices.contains(index), sources[index].0 != "none" else { continue }
            if parts[2] == "off" {
                formats[index] = nil
                tasks.removeValue(forKey: index)?.cancel()
                continue
            }
            guard parts.count == 6, parts[2] == "on", let width = Int(parts[3]), let height = Int(parts[4]),
                  let fps = Int(parts[5]), (16...8192).contains(width), (16...8192).contains(height),
                  (1...120).contains(fps) else { continue }
            let format = Format(width: width, height: height, fps: fps)
            guard formats[index] != format else { continue }
            formats[index] = format
            let old = tasks.removeValue(forKey: index)
            old?.cancel()
            let (kind, file) = sources[index]
            tasks[index] = Task.detached {
                await old?.value
                do {
                    if let preparation = prepared[index], let output = firstFrameOutputs[index],
                       let size = sizes.firstIndex(where: { $0.0 == width && $0.1 == height }) {
                        let frames = await preparation.value
                        try Task.checkCancellation()
                        if frames.indices.contains(size), let jpeg = frames[size] {
                            var packet = Data(capacity: 16 + jpeg.count)
                            for value in [index, width, height, jpeg.count] {
                                withUnsafeBytes(of: UInt32(value).littleEndian) { packet.append(contentsOf: $0) }
                            }
                            packet.append(jpeg)
                            try? output.write(contentsOf: packet)
                        }
                    }
                    try await stream(socketPath, index: index, format: format, kind: kind, file: file)
                } catch is CancellationError {
                } catch {
                    FileHandle.standardError.write(Data("Avo camera \(index): \(error.localizedDescription)\n".utf8))
                }
            }
        }
    }

    private static func stream(_ socketPath: String, index: Int, format: Format, kind: String, file: String) async throws {
        try Task.checkCancellation()
        let context = CIContext()
        let url = URL(fileURLWithPath: file)
        let output = FileHandle(fileDescriptor: try connect(socketPath, command: "camera feed"), closeOnDealloc: true)
        defer { try? output.close() }
        func send(_ jpeg: Data) throws {
            try Task.checkCancellation()
            guard jpeg.count <= 16 << 20 else { throw POSIXError(.EFBIG) }
            var packet = Data(capacity: 16 + jpeg.count)
            for value in [index, format.width, format.height, jpeg.count] {
                withUnsafeBytes(of: UInt32(value).littleEndian) { packet.append(contentsOf: $0) }
            }
            packet.append(jpeg)
            try output.write(contentsOf: packet)
        }
        if kind == "mac" {
            guard let device = macDevice(file) else { throw CocoaError(.fileNoSuchFile) }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                throw CocoaError(.fileReadNoPermission)
            }
            try Task.checkCancellation()
            let (frames, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let capture = try MacCapture(device: device, format: format, output: continuation)
            capture.start()
            defer { capture.stop() }
            for await frame in frames { try send(frame) }
            return
        }
        if kind == "image" {
            guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let frame = try jpeg(image, format: format, context: context)
            while true {
                try send(frame)
                try await Task.sleep(for: .seconds(1))
            }
        }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let period = 1.0 / Double(format.fps)
        let tolerance = CMTime(seconds: period / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            try Task.checkCancellation()
            let tick = ProcessInfo.processInfo.systemUptime
            let time = (tick - start).truncatingRemainder(dividingBy: duration)
            let (frame, _) = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
            try send(jpeg(CIImage(cgImage: frame), format: format, context: context))
            let remaining = tick + period - ProcessInfo.processInfo.systemUptime
            if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
        }
    }

    private static func jpeg(_ image: CIImage, format: Format, context: CIContext) throws -> Data {
        let size = CGSize(width: format.width, height: format.height)
        let scale = max(size.width / image.extent.width, size.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centered = scaled.transformed(by: CGAffineTransform(
            translationX: size.width / 2 - scaled.extent.midX,
            y: size.height / 2 - scaled.extent.midY
        ))
        guard let jpeg = context.jpegRepresentation(
            of: centered.cropped(to: CGRect(origin: .zero, size: size)),
            colorSpace: CGColorSpaceCreateDeviceRGB(), options: [:]
        ) else { throw CocoaError(.fileWriteUnknown) }
        return jpeg
    }

    private final class MacCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "miko.camera.capture")
        private let context = CIContext()
        private let format: Format
        private let output: AsyncStream<Data>.Continuation
        private var due = CMTime.invalid

        init(device: AVCaptureDevice, format: Format, output: AsyncStream<Data>.Continuation) throws {
            self.format = format
            self.output = output
            super.init()
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            let presets: [(AVCaptureSession.Preset, Int, Int)] = [
                (.vga640x480, 640, 480), (.hd1280x720, 1280, 720), (.hd1920x1080, 1920, 1080)
            ]
            if let preset = presets.first(where: {
                $0.1 >= format.width && $0.2 >= format.height && session.canSetSessionPreset($0.0)
            })?.0 {
                session.sessionPreset = preset
            }
            let input = try AVCaptureDeviceInput(device: device)
            let video = AVCaptureVideoDataOutput()
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            video.alwaysDiscardsLateVideoFrames = true
            guard session.canAddInput(input) else { throw POSIXError(.EBUSY) }
            session.addInput(input)
            guard session.canAddOutput(video) else { throw POSIXError(.EIO) }
            session.addOutput(video)
            video.setSampleBufferDelegate(self, queue: queue)
        }

        func start() { queue.async { self.session.startRunning() } }

        func stop() {
            output.finish()
            queue.sync { session.stopRunning() }
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard !due.isValid || time >= due, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            due = time + CMTime(seconds: 0.8 / Double(format.fps), preferredTimescale: 600)
            if let frame = try? jpeg(CIImage(cvPixelBuffer: pixels), format: format, context: context) {
                self.output.yield(frame)
            }
        }
    }

    private static func connect(_ path: String, command: String) throws -> Int32 {
        var address = sockaddr_un()
        let pathBytes = path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) }) }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        do {
            var noSignal: Int32 = 1
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
            var deadline = timeval(tv_sec: 3, tv_usec: 0)
            for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
                setsockopt(socket, SOL_SOCKET, option, &deadline, socklen_t(MemoryLayout.size(ofValue: deadline)))
            }
            let length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, length) }
            }
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            try FileHandle(fileDescriptor: socket, closeOnDealloc: false).write(contentsOf: Data("\(command)\n".utf8))
            for expected in "ok\n".utf8 {
                var byte: UInt8 = 0
                guard Darwin.read(socket, &byte, 1) == 1, byte == expected else { throw POSIXError(.EPROTO) }
            }
            deadline = timeval()
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &deadline, socklen_t(MemoryLayout.size(ofValue: deadline)))
            return socket
        } catch {
            close(socket)
            throw error
        }
    }
}
