import CoreMediaIO
import CoreText
import CoreVideo
import Foundation
import IOKit.audio
import os.log

private let log = Logger(subsystem: "camfx.extension", category: "provider")

private func hostTimeNanos() -> UInt64 {
    UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * Double(NSEC_PER_SEC))
}

// MARK: - Provider

final class CamFXProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: CamFXDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = CamFXDeviceSource(localizedName: CamFXShared.deviceName)
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            fatalError("Failed to add device: \(error)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let props = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            props.manufacturer = "CamFX"
        }
        return props
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

// MARK: - Device

/// One virtual camera with two streams:
///  - a *source* stream that video apps (Zoom, Meet, ...) read from,
///  - a *sink* stream the CamFX app writes processed frames into.
/// Frames arriving on the sink are forwarded to the source. When nothing
/// arrives (app not running / paused), a placeholder frame is shown.
final class CamFXDeviceSource: NSObject, CMIOExtensionDeviceSource {
    static let clientsProperty = CMIOExtensionProperty(rawValue: "4cc_\(CamFXShared.clientsSelectorString)_glob_0000")

    private(set) var device: CMIOExtensionDevice!
    private var sourceStream: CamFXStreamSource!
    private var sinkStream: CamFXSinkStreamSource!

    private let queue = DispatchQueue(label: "camfx.extension.output", qos: .userInteractive)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var sourceClients = 0
    private var sinkActive = false
    private var lastSinkFrameNanos: UInt64 = 0
    private var placeholder: CVPixelBuffer?
    private var sequence: UInt64 = 0

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(
            localizedName: localizedName,
            deviceID: UUID(uuidString: CamFXShared.deviceUID)!,
            legacyDeviceID: CamFXShared.deviceUID,
            source: self
        )

        var description: CMFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: Int32(CamFXShared.width),
            height: Int32(CamFXShared.height),
            extensions: nil,
            formatDescriptionOut: &description
        )
        let frameDuration = CMTime(value: 1, timescale: Int32(CamFXShared.fps))
        let format = CMIOExtensionStreamFormat(
            formatDescription: description!,
            maxFrameDuration: frameDuration,
            minFrameDuration: frameDuration,
            validFrameDurations: nil
        )

        sourceStream = CamFXStreamSource(
            localizedName: CamFXShared.sourceStreamName,
            streamID: UUID(uuidString: "C4F3F0C4-CA3F-4A1E-9F00-0000000000A1")!,
            format: format,
            device: self
        )
        sinkStream = CamFXSinkStreamSource(
            localizedName: CamFXShared.sinkStreamName,
            streamID: UUID(uuidString: "C4F3F0C4-CA3F-4A1E-9F00-0000000000B1")!,
            format: format,
            device: self
        )
        do {
            try device.addStream(sourceStream.stream)
            try device.addStream(sinkStream.stream)
        } catch {
            fatalError("Failed to add streams: \(error)")
        }
        placeholder = Placeholder.make()
    }

    // MARK: Properties

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel, Self.clientsProperty]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let props = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            props.transportType = kIOAudioDeviceTransportTypeVirtual
        }
        if properties.contains(.deviceModel) {
            props.model = "CamFX Virtual Camera"
        }
        if properties.contains(Self.clientsProperty) {
            let count = lock.withLock { sourceClients }
            props.setPropertyState(
                CMIOExtensionPropertyState(value: "\(count)" as NSString),
                forProperty: Self.clientsProperty
            )
        }
        return props
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: Source stream (apps reading the camera)

    /// Push the new client count to every CMIO client (they cache property values).
    private func publishClientCount(_ count: Int) {
        device.notifyPropertiesChanged([
            Self.clientsProperty: CMIOExtensionPropertyState<AnyObject>(value: "\(count)" as NSString),
        ])
    }

    func startSource() {
        defer { publishClientCount(lock.withLock { sourceClients }) }
        lock.withLock {
            sourceClients += 1
            log.notice("source started, clients=\(self.sourceClients)")
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 1.0 / Double(CamFXShared.fps), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    func stopSource() {
        defer { publishClientCount(lock.withLock { sourceClients }) }
        lock.withLock {
            sourceClients = max(0, sourceClients - 1)
            log.notice("source stopped, clients=\(self.sourceClients)")
            if sourceClients == 0 {
                timer?.cancel()
                timer = nil
            }
        }
    }

    /// Emits the placeholder when the app hasn't sent a frame recently.
    private func tick() {
        let now = hostTimeNanos()
        let stale = lock.withLock { now &- lastSinkFrameNanos > 500_000_000 }
        guard stale, let placeholder else { return }
        send(placeholder, at: now)
    }

    private func send(_ pixelBuffer: CVPixelBuffer, at nanos: UInt64) {
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: Int32(CamFXShared.fps)),
            presentationTimeStamp: CMTime(value: CMTimeValue(nanos), timescale: CMTimeScale(NSEC_PER_SEC)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return }
        sourceStream.stream.send(sampleBuffer, discontinuity: [], hostTimeInNanoseconds: nanos)
    }

    // MARK: Sink stream (CamFX app writing frames)

    func startSink(client: CMIOExtensionClient) {
        lock.withLock { sinkActive = true }
        log.notice("sink started")
        queue.async { self.consume(client) }
    }

    func stopSink() {
        lock.withLock { sinkActive = false }
        log.notice("sink stopped")
    }

    private func consume(_ client: CMIOExtensionClient) {
        guard lock.withLock({ sinkActive }) else { return }
        sinkStream.stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, sequenceNumber, _, _, error in
            guard let self else { return }
            if let sampleBuffer, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                let now = hostTimeNanos()
                let forward = self.lock.withLock { () -> Bool in
                    self.lastSinkFrameNanos = now
                    return self.sourceClients > 0
                }
                if forward {
                    self.send(pixelBuffer, at: now)
                }
                let output = CMIOExtensionScheduledOutput(sequenceNumber: sequenceNumber, hostTimeInNanoseconds: now)
                self.sinkStream.stream.notifyScheduledOutputChanged(output)
                self.queue.async { self.consume(client) }
            } else {
                // Nothing queued yet (or a transient error): back off briefly.
                self.queue.asyncAfter(deadline: .now() + .milliseconds(5)) { self.consume(client) }
            }
        }
    }
}

// MARK: - Streams

final class CamFXStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private unowned let deviceSource: CamFXDeviceSource

    init(localizedName: String, streamID: UUID, format: CMIOExtensionStreamFormat, device: CamFXDeviceSource) {
        self.format = format
        self.deviceSource = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }

    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { props.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { props.frameDuration = CMTime(value: 1, timescale: Int32(CamFXShared.fps)) }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws { deviceSource.startSource() }
    func stopStream() throws { deviceSource.stopSource() }
}

final class CamFXSinkStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private unowned let deviceSource: CamFXDeviceSource
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, format: CMIOExtensionStreamFormat, device: CamFXDeviceSource) {
        self.format = format
        self.deviceSource = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
         .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { props.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { props.frameDuration = CMTime(value: 1, timescale: Int32(CamFXShared.fps)) }
        if properties.contains(.streamSinkBufferQueueSize) { props.sinkBufferQueueSize = 1 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { props.sinkBuffersRequiredForStartup = 1 }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    func startStream() throws {
        guard let client else { return }
        deviceSource.startSink(client: client)
    }

    func stopStream() throws { deviceSource.stopSink() }
}

// MARK: - Placeholder frame

enum Placeholder {
    static func make() -> CVPixelBuffer? {
        let w = CamFXShared.width, h = CamFXShared.height
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return pb }

        let colors = [CGColor(red: 0.10, green: 0.11, blue: 0.17, alpha: 1), CGColor(red: 0.20, green: 0.22, blue: 0.36, alpha: 1)] as CFArray
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: w, y: h), options: [])

        drawCentered(ctx, "CamFX", size: 96, y: CGFloat(h) / 2 + 10, alpha: 1)
        drawCentered(ctx, "Open the CamFX app (or un-pause it) to start the camera", size: 28, y: CGFloat(h) / 2 - 60, alpha: 0.7)
        return pb
    }

    private static func drawCentered(_ ctx: CGContext, _ text: String, size: CGFloat, y: CGFloat, alpha: CGFloat) {
        let font = CTFontCreateUIFontForLanguage(.system, size, nil)!
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: alpha),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: (CGFloat(ctx.width) - CGFloat(width)) / 2, y: y)
        CTLineDraw(line, ctx)
    }
}
