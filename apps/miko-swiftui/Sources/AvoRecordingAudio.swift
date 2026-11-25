// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Avo's Apache-2.0 CaptureAudio.swift and RecordingAudio.swift.
import AVFoundation
import Synchronization

struct AvoAudioTap: Decodable {
    let epoch: UInt64
    let shm_name: String
}

private final class AvoAudioReader {
    struct Block {
        let hostTime: UInt64
        let rate: Int
        let channels: Int
        let runStart: Bool
        let samples: [Int16]
    }

    private static let header = 4096
    private static let slotHeader = 32
    private let base: UnsafeMutableRawPointer
    private let length: Int
    private let slots: Int
    private let slotSize: Int
    private var next: UInt64

    init?(tap: AvoAudioTap) {
        let fd = AvoSharedMemory.open(tap.shm_name)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= Self.header,
              let map = mmap(nil, Int(info.st_size), PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return nil }
        func word(_ offset: Int) -> Int { Int(map.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian) }
        let count = word(8), size = word(12)
        guard word(0) == 0x414f5641, word(4) == 1,
              count > 0, size > Self.slotHeader, size % 8 == 0,
              word(16) == size - Self.slotHeader, count <= (Int(info.st_size) - Self.header) / size,
              map.loadUnaligned(fromByteOffset: 24, as: UInt64.self).littleEndian == tap.epoch else {
            munmap(map, Int(info.st_size))
            return nil
        }
        base = map
        length = Int(info.st_size)
        slots = count
        slotSize = size
        next = Self.sequence(at: map.advanced(by: 32)) + 1
    }

    deinit { munmap(base, length) }

    private static func sequence(at pointer: UnsafeRawPointer) -> UInt64 {
        let value = pointer.load(as: UInt64.self).littleEndian
        atomicMemoryFence(ordering: .acquiring)
        return value
    }

    func read() -> [Block] {
        let newest = Self.sequence(at: base.advanced(by: 32))
        guard newest >= next else { return [] }
        if newest - next >= UInt64(slots) { next = newest - UInt64(slots) + 1 }
        var blocks: [Block] = []
        while next <= newest {
            let sequence = next
            next += 1
            let slot = base.advanced(by: Self.header + Int(sequence % UInt64(slots)) * slotSize)
            guard Self.sequence(at: slot) == sequence else { continue }
            let hostTime = slot.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian
            let rate = Int(slot.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian)
            let channels = Int(slot.loadUnaligned(fromByteOffset: 20, as: UInt16.self).littleEndian)
            let format = slot.loadUnaligned(fromByteOffset: 22, as: UInt16.self).littleEndian
            let frames = Int(slot.loadUnaligned(fromByteOffset: 24, as: UInt32.self).littleEndian)
            let flags = slot.loadUnaligned(fromByteOffset: 28, as: UInt32.self).littleEndian
            guard format == 1, (8_000...48_000).contains(rate), (1...2).contains(channels),
                  frames > 0, frames * channels * 2 <= slotSize - Self.slotHeader else { continue }
            let pcm = slot.advanced(by: Self.slotHeader).assumingMemoryBound(to: Int16.self)
            let samples = Array(UnsafeBufferPointer(start: pcm, count: frames * channels))
            atomicMemoryFence(ordering: .acquiring)
            guard Self.sequence(at: slot) == sequence else { continue }
            blocks.append(Block(hostTime: hostTime, rate: rate, channels: channels,
                                runStart: flags & 1 != 0, samples: samples))
        }
        return blocks
    }
}

/// One queue, shared with the video writer. The Avo timestamps are mach host ticks.
final class AvoRecordingAudio {
    private static let rate: CMTimeScale = 48_000
    static let lag: TimeInterval = 0.25
    let input: AVAssetWriterInput
    private let reader: AvoAudioReader
    private let format: CMAudioFormatDescription
    private var pending: [CMSampleBuffer] = []
    private var written: Int64 = 0
    private(set) var received = false

    init?(tap: AvoAudioTap) {
        guard let reader = AvoAudioReader(tap: tap) else { return nil }
        var pcm = AudioStreamBasicDescription(mSampleRate: Double(Self.rate), mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                              mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &pcm, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &format) == noErr, let format else { return nil }
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.rate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ], sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        self.reader = reader
        self.format = format
    }

    func append(from origin: CMTime, through horizon: CMTime, final: Bool = false) throws {
        let first = written
        let limit = position(horizon, from: origin)
        var samples: [Int16] = []
        func silence(to frame: Int64) {
            guard frame > written else { return }
            samples.append(contentsOf: repeatElement(0, count: Int(frame - written) * 2))
            written = frame
        }
        for block in reader.read() {
            let stamp = CMClockMakeHostTimeFromSystemUnits(block.hostTime)
            let start = position(stamp, from: origin)
            // The Core Audio period timestamps can jitter around adjacent blocks.
            let frame = !block.runStart && abs(start - written) <= 1_440 ? written : start
            let pcm = Self.stereo(block)
            if final && frame >= limit { break }
            silence(to: frame)
            let skip = min(Int(written - frame), pcm.count / 2)
            let available = pcm.count / 2 - skip
            let count = final ? min(available, max(0, Int(limit - written))) : available
            if count > 0 {
                let data = pcm[skip * 2..<(skip + count) * 2]
                received = received || data.contains { $0 != 0 }
                samples.append(contentsOf: data)
                written += Int64(count)
            }
        }
        silence(to: limit)
        if let buffer = makeBuffer(samples, at: origin + CMTime(value: first, timescale: Self.rate)) {
            pending.append(buffer)
        }
        if pending.count > 50 { pending.removeFirst(pending.count - 50) }
        try flush()
    }

    func flush() throws {
        while let buffer = pending.first, input.isReadyForMoreMediaData {
            guard input.append(buffer) else { throw CocoaError(.fileWriteUnknown) }
            pending.removeFirst()
        }
    }

    private func position(_ time: CMTime, from origin: CMTime) -> Int64 {
        CMTimeConvertScale(time - origin, timescale: Self.rate, method: .roundHalfAwayFromZero).value
    }

    private static func stereo(_ block: AvoAudioReader.Block) -> [Int16] {
        let channels = block.channels
        if block.rate == rate && channels == 2 { return block.samples }
        let frames = block.samples.count / channels
        let count = Int((Double(frames) * Double(rate) / Double(block.rate)).rounded())
        let step = Double(block.rate) / Double(rate)
        var result = [Int16](repeating: 0, count: count * 2)
        for frame in 0..<count {
            let index = Double(frame) * step
            let left = min(Int(index), frames - 1), right = min(left + 1, frames - 1)
            for channel in 0..<2 {
                let offset = min(channel, channels - 1)
                let a = Double(block.samples[left * channels + offset])
                let b = Double(block.samples[right * channels + offset])
                result[frame * 2 + channel] = Int16((a + (b - a) * (index - Double(left))).rounded())
            }
        }
        return result
    }

    private func makeBuffer(_ samples: [Int16], at time: CMTime) -> CMSampleBuffer? {
        guard !samples.isEmpty else { return nil }
        let length = samples.count * MemoryLayout<Int16>.stride
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              samples.withUnsafeBytes({ bytes in
                  guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                  return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                                                       offsetIntoDestination: 0, dataLength: length)
              }) == noErr else { return nil }
        var buffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block,
              formatDescription: format, sampleCount: samples.count / 2, presentationTimeStamp: time,
              packetDescriptions: nil, sampleBufferOut: &buffer) == noErr else { return nil }
        return buffer
    }
}
