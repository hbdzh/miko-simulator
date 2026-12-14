// SPDX-License-Identifier: GPL-3.0-only
// Shared-memory reading and IOSurface layout adapted from Avo's
// FrameBridge.swift and SharedMemory.swift (Apache-2.0).
import AppKit
import CoreImage
import ImageIO
import IOSurface
import MetalKit
import Synchronization
import SwiftUI

enum AvoSharedMemory {
    private typealias ShmOpen = @convention(c) (UnsafePointer<CChar>, Int32) -> Int32
    private static let openReadOnly = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "shm_open")
        .map { unsafeBitCast($0, to: ShmOpen.self) }

    static func open(_ name: String) -> Int32 {
        guard let openReadOnly else { return -1 }
        return name.withCString { openReadOnly($0, O_RDONLY) }
    }
}

// A sparse, orientation-correct RGB sample, kept only in memory.
struct AvoFrameSample: Equatable {
    let pixels: [UInt32]
    var black: Bool { pixels.allSatisfy { ($0 & 0xf0f0f0) == 0 } }

    func differs(from other: Self) -> Bool {
        let changed = zip(pixels, other.pixels).reduce(into: 0) { count, pair in
            let (a, b) = pair
            let delta = abs(Int(a & 255) - Int(b & 255))
                + abs(Int((a >> 8) & 255) - Int((b >> 8) & 255))
                + abs(Int((a >> 16) & 255) - Int((b >> 16) & 255))
            if delta > 150 { count += 1 }
        }
        return changed * 2 > pixels.count
    }
}

final class AvoFrameRing {
    let width: Int
    let height: Int
    let rgba: Bool
    private let map: UnsafeMutableRawPointer
    private let length: Int
    private let stride: Int
    private let offset: Int
    private let bufferSize: Int

    init?(name: String) {
        let fd = AvoSharedMemory.open(name)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 16_384,
              let map = mmap(nil, Int(info.st_size), PROT_READ, MAP_SHARED, fd, 0),
              map != MAP_FAILED else { return nil }
        func field(_ offset: Int) -> Int {
            Int(UInt32(littleEndian: map.load(fromByteOffset: offset, as: UInt32.self)))
        }
        let width = field(12), height = field(16), stride = field(20)
        let format = field(24), offset = field(32), bufferSize = field(36)
        guard field(0) == 0x464f5641, field(4) == 1, field(28) == 3,
              (1...8192).contains(width), (1...8192).contains(height),
              stride >= width * 4, format <= 1, offset >= 16_384,
              bufferSize >= stride * height, offset + 3 * bufferSize <= info.st_size else {
            munmap(map, Int(info.st_size))
            return nil
        }
        self.map = map
        length = Int(info.st_size)
        self.width = width
        self.height = height
        self.stride = stride
        self.offset = offset
        self.bufferSize = bufferSize
        rgba = format == 1
    }

    deinit { munmap(map, length) }

    var sequence: UInt64 {
        let value = UInt64(littleEndian: map.load(fromByteOffset: 48, as: UInt64.self))
        atomicMemoryFence(ordering: .acquiring)
        return value
    }

    func sample(rotation: UInt32) -> AvoFrameSample? {
        let published = sequence
        let slot = Int(UInt32(littleEndian: map.load(fromByteOffset: 40, as: UInt32.self)))
        guard published > 0, slot < 3 else { return nil }
        let source = map.advanced(by: offset + slot * bufferSize)
        var pixels = [UInt32](repeating: 0, count: 256)
        for row in 0..<16 {
            let line = source.advanced(by: (2 * row + 1) * height / 32 * stride)
            for col in 0..<16 {
                let index: Int
                switch rotation {
                case 1: index = (15 - col) * 16 + row
                case 2: index = 255 - row * 16 - col
                case 3: index = col * 16 + 15 - row
                default: index = row * 16 + col
                }
                let pixel = line.loadUnaligned(fromByteOffset: (2 * col + 1) * width / 32 * 4, as: UInt32.self)
                pixels[index] = rgba ? pixel & 0xffffff :
                    ((pixel & 255) << 16) | (pixel & 0xff00) | ((pixel >> 16) & 255)
            }
        }
        atomicMemoryFence(ordering: .acquiring)
        return sequence <= published + 1 ? AvoFrameSample(pixels: pixels) : nil
    }

    // Sample the published slot directly. The monitor keeps only a small
    // independent image per device, never a full-size player swapchain.
    func thumbnail(rotation: UInt32) -> CGImage? {
        let published = sequence
        let slot = Int(UInt32(littleEndian: map.load(fromByteOffset: 40, as: UInt32.self)))
        guard published > 0, slot < 3 else { return nil }
        let source = map.advanced(by: offset + slot * bufferSize)
        let step = max(1, (max(width, height) + 319) / 320)
        let w = max(1, width / step), h = max(1, height / step)
        let outWidth = rotation % 2 == 0 ? w : h
        let outHeight = rotation % 2 == 0 ? h : w
        var pixels = Data(count: w * h * 4)
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for row in 0..<h {
                let line = source.advanced(by: row * step * stride)
                for col in 0..<w {
                    let index: Int
                    switch rotation {
                    case 1: index = (w - 1 - col) * h + row
                    case 2: index = (h - 1 - row) * w + w - 1 - col
                    case 3: index = col * h + h - 1 - row
                    default: index = row * w + col
                    }
                    let pixel = line.loadUnaligned(fromByteOffset: col * step * 4, as: UInt32.self)
                    bytes.storeBytes(of: pixel, toByteOffset: index * 4, as: UInt32.self)
                }
            }
        }
        atomicMemoryFence(ordering: .acquiring)
        guard sequence <= published + 1, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        let format = rgba ? CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
            : CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        return CGImage(width: outWidth, height: outHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: outWidth * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    func copyLatest(to surface: IOSurface) -> UInt64? {
        let published = sequence
        let slot = Int(UInt32(littleEndian: map.load(fromByteOffset: 40, as: UInt32.self)))
        guard published > 0, slot < 3 else { return nil }
        let source = map.advanced(by: offset + slot * bufferSize)
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        for row in 0..<height {
            surface.baseAddress.advanced(by: row * surface.bytesPerRow)
                .copyMemory(from: source.advanced(by: row * stride), byteCount: width * 4)
        }
        atomicMemoryFence(ordering: .acquiring)
        return sequence <= published + 1 ? published : nil
    }
}

private final class AvoFrameSwapchain: @unchecked Sendable {
    let ring: AvoFrameRing
    private let surfaces: [IOSurface]
    private let textures: [MTLTexture]
    private let lock = NSLock()
    private let copyQueue = DispatchQueue(label: "ly.miko.player.frame-copy", qos: .userInteractive)
    private var readySlot: Int?
    private var readySequence: UInt64 = 0
    private var presentingSlot: Int?
    private var copying = false
    private var cancelled = false

    init?(ring: AvoFrameRing, device: MTLDevice) {
        let stride = (ring.width * 4 + 63) / 64 * 64
        let properties: [IOSurfacePropertyKey: any Sendable] = [
            .width: ring.width, .height: ring.height, .bytesPerElement: 4,
            .bytesPerRow: stride, .allocSize: stride * ring.height,
            .pixelFormat: ring.rgba ? 0x5247_4241 : 0x4247_5241,
        ]
        var surfaces: [IOSurface] = []
        var textures: [MTLTexture] = []
        for _ in 0..<3 {
            guard let surface = IOSurface(properties: properties) else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: ring.rgba ? .rgba8Unorm : .bgra8Unorm,
                width: ring.width, height: ring.height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else { return nil }
            surfaces.append(surface)
            textures.append(texture)
        }
        self.ring = ring
        self.surfaces = surfaces
        self.textures = textures
    }

    func invalidate() {
        lock.withLock { cancelled = true }
    }

    func requestLatestIfNeeded() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !cancelled, !copying, ring.sequence > readySequence else { return false }
            copying = true
            return true
        }
        guard shouldStart else { return }
        copyQueue.async { [self] in copyFrame() }
    }

    // A draw request budgets one copy. A faster producer must not keep
    // this queue running when the window is throttled or no longer visible.
    private func copyFrame() {
        let slot: Int? = lock.withLock {
            guard !cancelled, ring.sequence > readySequence else {
                copying = false
                return nil
            }
            return (0..<3).first { $0 != presentingSlot && $0 != readySlot }
        }
        guard let slot else { return }
        let copied = ring.copyLatest(to: surfaces[slot])
        lock.withLock {
            copying = false
            if !cancelled, let copied, copied > readySequence {
                readySlot = slot
                readySequence = copied
            }
        }
    }

    /// Acquires the newest copied texture for rendering or screenshot capture.
    /// When `allowSyncFallback` is true (e.g. initial headless frame), copies
    /// synchronously if the background queue has not published a frame yet.
    func acquireReadyTexture(allowSyncFallback: Bool = false) -> (slot: Int, texture: MTLTexture, sequence: UInt64)? {
        let ready = lock.withLock { () -> (Int, MTLTexture, UInt64)? in
            guard !cancelled, let slot = readySlot, readySequence > 0 else { return nil }
            presentingSlot = slot
            return (slot, textures[slot], readySequence)
        }
        if let ready { return ready }
        guard allowSyncFallback, ring.sequence > 0 else { return nil }
        let fallbackSlot: Int? = lock.withLock {
            guard !cancelled else { return nil }
            return (0..<3).first { $0 != presentingSlot && $0 != readySlot }
        }
        guard let fallbackSlot, let copied = ring.copyLatest(to: surfaces[fallbackSlot]) else { return nil }
        return lock.withLock {
            guard !cancelled else { return nil }
            if copied > readySequence {
                readySlot = fallbackSlot
                readySequence = copied
            }
            guard let slot = readySlot else { return nil }
            presentingSlot = slot
            return (slot, textures[slot], readySequence)
        }
    }

    func releasePresentingSlot(_ slot: Int) {
        lock.withLock {
            if presentingSlot == slot { presentingSlot = nil }
        }
    }
}

final class AvoPlayerView: MTKView, MTKViewDelegate {
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var swapchain: AvoFrameSwapchain?
    private var source: String?
    private var inFlight: MTLCommandBuffer?
    private var shown: UInt64 = 0
    private var shownSize = CGSize.zero
    private var rotation: UInt32 = 0
    private var shownRotation: UInt32 = 0
    var frameLimit = 60 {
        didSet { updateCadence() }
    }
    var renderPercent = 100 {
        didSet {
            autoResizeDrawable = renderPercent == 100
            resizeTarget()
        }
    }

    private func resizeTarget() {
        let pixels = convertToBacking(bounds).size
        guard pixels.width > 0, pixels.height > 0 else { return }
        let scale = CGFloat(renderPercent) / 100
        let size = CGSize(width: max(1, (pixels.width * scale).rounded()),
                          height: max(1, (pixels.height * scale).rounded()))
        if drawableSize != size { drawableSize = size }
    }

    override func layout() {
        super.layout()
        if renderPercent != 100 { resizeTarget() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if renderPercent != 100 { resizeTarget() }
    }
    private var recorder: AvoScreenRecorder? {
        didSet { updateCadence() }
    }
    private var recordingNeedsFrame = false
    private var windowObservers: [NSObjectProtocol] = []
    // CADisplayLink retains its target. Keep the player weak so a closed
    // window does not keep its surfaces, recorder or callbacks alive.
    private final class DisplayTarget: NSObject {
        weak var player: AvoPlayerView?
        @objc func tick(_ sender: CADisplayLink) {
            guard let player else { sender.invalidate(); return }
            player.draw()
        }
    }
    private var displayClock: CADisplayLink?
    private weak var clockScreen: NSScreen?
    var backgroundOverride: BackgroundFrameMode? { didSet { updateCadence() } }
    var backgroundMode: BackgroundFrameMode = .saved {
        didSet { if oldValue != backgroundMode { updateCadence() } }
    }
    var sharpnessOverride: Int? {
        didSet {
            sharpness = sharpnessOverride.map { Float($0) } ?? UserDefaults.standard.float(forKey: "avoSharpness")
            shownRotation = .max
        }
    }
    private var sharpness = UserDefaults.standard.float(forKey: "avoSharpness")
    private var preferencesObserver: NSObjectProtocol?
    var onFirstFrame: (() -> Void)?
    var onFramePresented: ((Int, Int, Int) -> Void)?
    var onDisplaySize: ((NSSize) -> Void)?

    init(renderingWith device: MTLDevice) throws {
        guard let queue = device.makeCommandQueue() else {
            throw CocoaError(.featureUnsupported)
        }
        self.queue = queue
        let library = try device.makeLibrary(source: Self.shaders, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "avo_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "avo_fragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        super.init(frame: .zero, device: device)
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColorMake(0, 0, 0, 1)
        isPaused = true
        enableSetNeedsDisplay = false
        delegate = self
        preferencesObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.backgroundMode = .saved
            guard self.sharpnessOverride == nil else { return }
            let value = UserDefaults.standard.float(forKey: "avoSharpness")
            if value != self.sharpness { self.sharpness = value; self.shownRotation = .max }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
        if let window {
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in self?.updateCadence()
                })
            }
        }
        updateCadence()
    }

    private func updateCadence() {
        // MTKView's default timer can remain on the primary monitor's rate.
        // A screen link also keeps recording when the window is occluded.
        let saving = (backgroundOverride ?? backgroundMode) == .saveResources
        let visible = window?.occlusionState.contains(.visible) == true
        let pause = recorder == nil && (window?.isMiniaturized == true || (saving && !visible))
        guard let window, let screen = window.screen ?? NSScreen.main, !pause else {
            displayClock?.invalidate()
            displayClock = nil
            clockScreen = nil
            releaseDrawables()
            return
        }
        let requested = recorder != nil ? 60 : (saving && !window.isKeyWindow ? 5 : frameLimit)
        let rate = Float(min(requested, max(1, screen.maximumFramesPerSecond)))
        if clockScreen !== screen || displayClock == nil {
            displayClock?.invalidate()
            let target = DisplayTarget()
            target.player = self
            let link = screen.displayLink(target: target, selector: #selector(DisplayTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            displayClock = link
            clockScreen = screen
            shownRotation = .max
        }
        if displayClock?.preferredFrameRateRange.preferred != rate {
            displayClock?.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        }
    }

    private var previousSample: AvoFrameSample?
    private var unchangedSince: TimeInterval?
    private var firstUnansweredInput: TimeInterval?
    private var warningIssued = false
    func noteInput() {
        if firstUnansweredInput == nil { firstUnansweredInput = ProcessInfo.processInfo.systemUptime }
    }

    enum Warning { case black, unresponsive }

    func checkPicture() -> Warning? {
        let now = ProcessInfo.processInfo.systemUptime
        guard window?.occlusionState.contains(.visible) == true, !isHiddenOrHasHiddenAncestor,
              let sample = swapchain?.ring.sample(rotation: rotation) else {
            previousSample = nil
            firstUnansweredInput = nil
            return nil
        }
        if sample != previousSample {
            previousSample = sample
            firstUnansweredInput = nil
            unchangedSince = now
            warningIssued = false
            return nil
        }
        guard !warningIssued, let since = unchangedSince else { return nil }
        if sample.black && now - since >= 10 {
            warningIssued = true
            return .black
        }
        if let input = firstUnansweredInput, now - input >= 15 {
            warningIssued = true
            return .unresponsive
        }
        return nil
    }

    deinit {
        displayClock?.invalidate()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        swapchain?.invalidate()
        if let preferencesObserver { NotificationCenter.default.removeObserver(preferencesObserver) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("AvoPlayerView is created in code") }

    func useFrame(named name: String?, rotation: UInt32) {
        let rotated = self.rotation != rotation
        self.rotation = rotation
        if name == source {
            if rotated, let ring = swapchain?.ring { onDisplaySize?(logicalSize(ring)) }
            return
        }
        previousSample = nil
        firstUnansweredInput = nil
        guard let name else {
            finishRecording()
            swapchain?.invalidate()
            swapchain = nil
            source = nil
            shown = 0
            return
        }
        guard let ring = AvoFrameRing(name: name), let device,
              let next = AvoFrameSwapchain(ring: ring, device: device) else { return }
        swapchain?.invalidate()
        swapchain = next
        source = name
        shown = 0
        next.requestLatestIfNeeded()
        onDisplaySize?(logicalSize(ring))
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func startRecording(url: URL, audio: AvoAudioTap?, fragmented: Bool = true,
                        completion: @escaping (Result<AvoScreenRecorder.Saved, Error>) -> Void) throws {
        guard let device, let ring = swapchain?.ring, ring.sequence > 0 else { throw CocoaError(.fileReadUnknown) }
        recorder = try AvoScreenRecorder(url: url, size: logicalSize(ring), device: device, tap: audio, fragmented: fragmented) { [weak self] writer, result in
            if let self, self.recorder === writer {
                self.recorder = nil
                self.recordingNeedsFrame = false
            }
            completion(result)
        }
        recordingNeedsFrame = true
        draw(in: self)
    }

    func finishRecording() { recorder?.finish() }

    func screenshot() -> CGImage? {
        guard let swapchain, let device, shown > 0,
              let acquired = swapchain.acquireReadyTexture(allowSyncFallback: true) else { return nil }
        defer { swapchain.releasePresentingSlot(acquired.slot) }
        guard let commands = queue.makeCommandBuffer() else { return nil }
        let size = logicalSize(swapchain.ring)
        let width = Int(size.width), height = Int(size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let target = device.makeTexture(descriptor: descriptor) else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].storeAction = .store
        guard render(acquired.texture, into: pass, size: size, commands: commands) else { return nil }
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }
        let rowBytes = width * 4
        var pixels = Data(count: rowBytes * height)
        pixels.withUnsafeMutableBytes { bytes in
            if let base = bytes.baseAddress {
                target.getBytes(base, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func translationFrame() -> CGImage? { screenshot() }

    func draw(in view: MTKView) {
        if let inFlight, inFlight.status != .completed, inFlight.status != .error { return }
        let visible = !isHiddenOrHasHiddenAncestor && window?.isMiniaturized == false
        guard let swapchain, swapchain.ring.sequence > 0, visible || recorder != nil else { return }
        swapchain.requestLatestIfNeeded()
        guard let acquired = swapchain.acquireReadyTexture(allowSyncFallback: recordingNeedsFrame) else { return }
        let sequence = acquired.sequence
        let texture = acquired.texture
        guard sequence != shown || drawableSize != shownSize || rotation != shownRotation || recordingNeedsFrame else {
            swapchain.releasePresentingSlot(acquired.slot)
            return
        }
        guard let commands = queue.makeCommandBuffer() else {
            swapchain.releasePresentingSlot(acquired.slot)
            return
        }
        var presented = false
        if visible, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
           render(texture, into: pass, size: drawableSize, commands: commands) {
            commands.present(drawable)
            presented = true
        } else if recorder == nil {
            swapchain.releasePresentingSlot(acquired.slot)
            return
        }
        if let recorder, let target = recorder.target() {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = clearColor
            let size = CGSize(width: target.texture.width, height: target.texture.height)
            if render(texture, into: pass, size: size, commands: commands) {
                recordingNeedsFrame = false
                recorder.append(target, after: commands)
            } else {
                recorder.drop()
            }
        }
        commands.addCompletedHandler { [weak swapchain] _ in
            swapchain?.releasePresentingSlot(acquired.slot)
        }
        commands.commit()
        inFlight = commands
        let first = shown == 0
        if presented && sequence != shown {
            onFramePresented?(texture.width, texture.height, Int(rotation))
        }
        shown = sequence
        shownSize = drawableSize
        shownRotation = rotation
        if first { onFirstFrame?() }
    }

    private func render(_ texture: MTLTexture, into pass: MTLRenderPassDescriptor,
                        size: CGSize, commands: MTLCommandBuffer) -> Bool {
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
        let rect = contentRect(in: size)
        encoder.setViewport(MTLViewport(originX: rect.minX, originY: rect.minY,
                                        width: rect.width, height: rect.height, znear: 0, zfar: 1))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        var turns = rotation
        encoder.setFragmentBytes(&turns, length: MemoryLayout<UInt32>.size, index: 0)
        var amount = max(0, min(sharpness, 100)) / 100
        encoder.setFragmentBytes(&amount, length: MemoryLayout<Float>.size, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return true
    }

    private func contentRect(in size: CGSize) -> CGRect {
        guard let ring = swapchain?.ring else { return .zero }
        let logical = logicalSize(ring)
        let scale = min(size.width / logical.width, size.height / logical.height)
        let width = logical.width * scale, height = logical.height * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                      width: width, height: height)
    }

    private func logicalSize(_ ring: AvoFrameRing) -> NSSize {
        rotation % 2 == 0 ? NSSize(width: ring.width, height: ring.height)
            : NSSize(width: ring.height, height: ring.width)
    }

    private static let shaders = """
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float4 position [[position]]; float2 uv; };
        vertex Vertex avo_vertex(uint i [[vertex_id]]) {
            float2 uv = float2(i & 1, i >> 1);
            return { float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1), uv };
        }
        fragment half4 avo_fragment(Vertex v [[stage_in]], texture2d<half> frame [[texture(0)]],
                                    constant uint &rotation [[buffer(0)]], constant float &sharpness [[buffer(1)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 uv = v.uv;
            if (rotation == 1) uv = float2(1 - v.uv.y, v.uv.x);
            else if (rotation == 2) uv = 1 - v.uv;
            else if (rotation == 3) uv = float2(v.uv.y, 1 - v.uv.x);
            float3 center = float3(frame.sample(s, uv).rgb);
            if (sharpness > 0) {
                float2 pixel = 1.0 / float2(frame.get_width(), frame.get_height());
                float3 neighbors = float3(frame.sample(s, uv + float2(pixel.x, 0)).rgb)
                    + float3(frame.sample(s, uv - float2(pixel.x, 0)).rgb)
                    + float3(frame.sample(s, uv + float2(0, pixel.y)).rgb)
                    + float3(frame.sample(s, uv - float2(0, pixel.y)).rgb);
                center = clamp(center + sharpness * 0.6 * (center - neighbors * 0.25), 0.0, 1.0);
            }
            return half4(half3(center), 1);
        }
        """
}

struct AvoSharpnessMenu: View {
    let language: Int
    @AppStorage("avoSharpness") private var sharpness = 0
    var body: some View {
        Picker(t("画面锐化", "Sharpness", language), selection: $sharpness) {
            Text(t("关闭", "Off", language)).tag(0)
            Text(t("轻度", "Low", language)).tag(25)
            Text(t("中度", "Medium", language)).tag(50)
            Text(t("强", "High", language)).tag(100)
        }
    }
}

enum AvoHeadlessRecording {
    static func run(_ args: [String]) throws {
        guard args.count == 4, let rotation = UInt32(args[1]), let seconds = UInt32(args[2]),
              seconds > 0, let device = MTLCreateSystemDefaultDevice() else {
            throw CocoaError(.featureUnsupported)
        }
        let view = try AvoPlayerView(renderingWith: device)
        view.isHidden = true
        view.useFrame(named: args[0], rotation: rotation)

        var outcome: Result<AvoScreenRecorder.Saved, Error>?
        try view.startRecording(url: URL(fileURLWithPath: args[3]), audio: nil, fragmented: false) { result in
            outcome = result
            CFRunLoopStop(CFRunLoopGetMain())
        }
        let draw = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            view.draw(in: view)
        }
        let finish = Timer.scheduledTimer(withTimeInterval: Double(seconds), repeats: false) { _ in
            draw.invalidate()
            view.finishRecording()
        }
        CFRunLoopRun()
        draw.invalidate()
        finish.invalidate()
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        _ = try outcome.get()
    }
}
