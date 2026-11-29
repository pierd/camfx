import AppKit
import ScreenCaptureKit
import os.log

private let log = Logger(subsystem: "camfx.app", category: "screen")

struct DisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String

    static func all() -> [DisplayInfo] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return DisplayInfo(id: CGDirectDisplayID(number.uint32Value), name: screen.localizedName)
        }
    }
}

/// Captures a display with ScreenCaptureKit and keeps the latest frame around.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private var currentDisplay: CGDirectDisplayID?
    private let queue = DispatchQueue(label: "camfx.screen", qos: .userInteractive)
    private let lock = NSLock()
    private var _latest: CVPixelBuffer?

    var latest: CVPixelBuffer? { lock.withLock { _latest } }

    /// Start capturing `displayID` (nil = stop). Calls must be serialized by the caller.
    func apply(displayID: CGDirectDisplayID?) async {
        if displayID == currentDisplay, (displayID == nil) == (stream == nil) { return }
        await stop()
        guard let displayID else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else { return }
            // Don't capture our own windows (e.g. the preview), avoids a hall-of-mirrors.
            let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

            let config = SCStreamConfiguration()
            let scale = min(1.0, 1920.0 / Double(display.width))
            config.width = Int(Double(display.width) * scale) * 2 / 2
            config.height = Int(Double(display.height) * scale) * 2 / 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.queueDepth = 5

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            self.stream = stream
            self.currentDisplay = display.displayID
            log.info("screen capture started on display \(display.displayID)")
        } catch {
            log.error("screen capture failed: \(error.localizedDescription)")
        }
    }

    private func stop() async {
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        currentDisplay = nil
        lock.withLock { _latest = nil }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixelBuffer = sampleBuffer.imageBuffer else { return }
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            let rawStatus = attachments.first?[.status] as? Int,
            SCFrameStatus(rawValue: rawStatus) == .complete
        else { return }
        lock.withLock { _latest = pixelBuffer }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log.error("screen stream stopped: \(error.localizedDescription)")
        self.stream = nil
        currentDisplay = nil
    }
}
