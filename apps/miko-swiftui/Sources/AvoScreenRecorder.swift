// SPDX-License-Identifier: GPL-3.0-only
// The Metal pixel-buffer handoff follows Avo's Apache-2.0 ScreenRecorder.swift.
import AVFoundation
import Metal

final class AvoScreenRecorder: @unchecked Sendable {
    struct Target: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let wrapped: CVMetalTexture
        let texture: MTLTexture
    }

    struct Saved {
        let audio: Bool
        let audioReceived: Bool
    }

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AvoRecordingAudio?
    private let pool: CVPixelBufferPool
    private let cache: CVMetalTextureCache
    private let queue = DispatchQueue(label: "miko.screen-recorder", qos: .userInitiated)
    private let frames = DispatchGroup()
    private let capacity = DispatchSemaphore(value: 3)
    private let completion: (AvoScreenRecorder, Result<Saved, Error>) -> Void
    // Main thread owns intake. The writer and the timeline belong to queue.
    private var stopping = false
    private var origin: CMTime?
    private var last: (CVPixelBuffer, CMTime)?
    private var timer: DispatchSourceTimer?
    private var problem: Error?

    init(url: URL, size: CGSize, device: MTLDevice, tap: AvoAudioTap?, fragmented: Bool,
         completion: @escaping (AvoScreenRecorder, Result<Saved, Error>) -> Void) throws {
        let scale = min(1, 4096 / max(size.width, size.height), 2304 / min(size.width, size.height))
        let width = Int(size.width * scale) & ~1
        let height = Int(size.height * scale) & ~1
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        if fragmented { writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600) }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: min(max(width * height * 6, 4_000_000), 50_000_000),
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        let audio = tap.flatMap(AvoRecordingAudio.init)
        if let audio, writer.canAdd(audio.input) {
            writer.add(audio.input)
            self.audio = audio
        } else {
            self.audio = nil
        }

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        var cache: CVMetalTextureCache?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
              let pool, CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { throw CocoaError(.fileWriteUnknown) }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.pool = pool
        self.cache = cache
        self.completion = completion
    }

    func target() -> Target? {
        guard !stopping, capacity.wait(timeout: .now()) == .success else { return nil }
        var buffer: CVPixelBuffer?
        var wrapped: CVMetalTexture?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm,
                  CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &wrapped) == kCVReturnSuccess,
              let wrapped, let texture = CVMetalTextureGetTexture(wrapped) else {
            capacity.signal()
            return nil
        }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        frames.enter()
        return Target(buffer: buffer, wrapped: wrapped, texture: texture)
    }

    func append(_ target: Target, after commands: MTLCommandBuffer) {
        let time = Self.now
        commands.addCompletedHandler { [self] commands in
            let rendered = commands.status == .completed
            queue.async { [self] in
                defer { drop() }
                guard rendered, problem == nil else { return }
                guard writer.status == .writing else { fail(writer.error); return }
                guard input.isReadyForMoreMediaData, last.map({ $0.1 < time }) ?? true else { return }
                if origin == nil {
                    writer.startSession(atSourceTime: time)
                    origin = time
                    startTimer()
                }
                if adaptor.append(target.buffer, withPresentationTime: time) {
                    last = (target.buffer, time)
                } else {
                    fail(writer.error)
                }
            }
        }
    }

    func drop() {
        capacity.signal()
        frames.leave()
    }

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        guard let origin, problem == nil else { return }
        guard writer.status == .writing else { fail(writer.error); return }
        let now = Self.now
        do {
            try audio?.append(from: origin, through: now - CMTime(seconds: AvoRecordingAudio.lag, preferredTimescale: 1000))
        } catch { fail(writer.error ?? error); return }
        let repeatTime = now - CMTime(value: 1, timescale: 10)
        guard let (buffer, time) = last, repeatTime - time >= CMTime(value: 1, timescale: 1),
              frames.wait(timeout: .now()) == .success, input.isReadyForMoreMediaData else { return }
        if adaptor.append(buffer, withPresentationTime: repeatTime) { last = (buffer, repeatTime) }
        else { fail(writer.error) }
    }

    private func fail(_ error: Error?) {
        problem = error ?? CocoaError(.fileWriteUnknown)
        DispatchQueue.main.async { self.finish() }
    }

    func finish() {
        guard !stopping else { return }
        stopping = true
        let end = Self.now
        frames.notify(queue: queue) { [self] in
            timer?.cancel()
            timer = nil
            if audio != nil && last != nil && problem == nil {
                queue.asyncAfter(deadline: .now() + AvoRecordingAudio.lag) { self.complete(at: end) }
            } else {
                complete(at: end)
            }
        }
    }

    private func complete(at end: CMTime) {
        guard let origin, let (_, lastTime) = last else {
            writer.cancelWriting()
            report(.failure(problem ?? CocoaError(.fileWriteUnknown)))
            return
        }
        guard writer.status == .writing else {
            report(.failure(problem ?? writer.error ?? CocoaError(.fileWriteUnknown)))
            return
        }
        let end = CMTimeMaximum(end, lastTime + CMTime(value: 1, timescale: 60))
        do {
            try audio?.append(from: origin, through: end, final: true)
        } catch { problem = writer.error ?? error }
        writer.endSession(atSourceTime: end)
        input.markAsFinished()
        audio?.input.markAsFinished()
        writer.finishWriting { [self] in
            if writer.status == .completed, problem == nil {
                report(.success(Saved(audio: audio != nil, audioReceived: audio?.received == true)))
            } else {
                report(.failure(problem ?? writer.error ?? CocoaError(.fileWriteUnknown)))
            }
        }
    }

    private func report(_ result: Result<Saved, Error>) {
        DispatchQueue.main.async { self.completion(self, result) }
    }
}
