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

struct WindowInfo: Identifiable, Hashable {
    let id: CGWindowID
    let title: String
    let appName: String
    let bundleID: String

    var label: String {
        let t = title.count > 50 ? String(title.prefix(50)) + "…" : title
        return t.isEmpty ? appName : "\(appName) — \(t)"
    }

    /// Shareable app windows, largest first per app. Needs Screen Recording permission.
    static func all() async -> [WindowInfo] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return [] }
        let ownBundle = Bundle.main.bundleIdentifier
        return content.windows
            .filter { w in
                guard let app = w.owningApplication else { return false }
                return w.windowLayer == 0 && w.frame.width >= 200 && w.frame.height >= 150
                    && app.bundleIdentifier != ownBundle && !app.applicationName.isEmpty
            }
            .sorted { ($0.owningApplication!.applicationName, -$0.frame.width * $0.frame.height)
                    < ($1.owningApplication!.applicationName, -$1.frame.width * $1.frame.height) }
            .map { WindowInfo(id: $0.windowID, title: $0.title ?? "", appName: $0.owningApplication!.applicationName,
                              bundleID: $0.owningApplication!.bundleIdentifier) }
    }
}

/// What to put behind you when the background is "Screen Share".
enum ScreenSource: Hashable {
    case display(CGDirectDisplayID)
    /// Window ID plus owning app, so we can fall back to another window of the same app
    /// when the original is gone (window IDs don't survive app restarts).
    case window(CGWindowID, bundleID: String)

    var storageKey: String {
        switch self {
        case .display(let id): "d:\(id)"
        case .window(let id, let bundleID): "w:\(id):\(bundleID)"
        }
    }

    init?(storageKey: String) {
        let parts = storageKey.split(separator: ":", maxSplits: 2).map(String.init)
        switch (parts.first, parts.count) {
        case ("d", 2): guard let id = UInt32(parts[1]) else { return nil }; self = .display(id)
        case ("w", 3): guard let id = UInt32(parts[1]) else { return nil }; self = .window(id, bundleID: parts[2])
        default: return nil
        }
    }
}

/// Captures a display or a single window with ScreenCaptureKit and keeps the latest frame around.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private var currentSource: ScreenSource?
    private let queue = DispatchQueue(label: "camfx.screen", qos: .userInteractive)
    private let lock = NSLock()
    private var _latest: CVPixelBuffer?

    private var _lastError: String?
    private var failedSource: ScreenSource?
    private var retryAfter = Date.distantPast

    var latest: CVPixelBuffer? { lock.withLock { _latest } }
    /// Last start failure (usually missing Screen Recording permission), nil when capturing fine.
    var lastError: String? { lock.withLock { _lastError } }

    /// Start capturing `source` (nil = stop). Calls must be serialized by the caller.
    func apply(source: ScreenSource?) async {
        if source == currentSource, (source == nil) == (stream == nil) { return }
        // Don't hammer ScreenCaptureKit after a failure (e.g. permission denied).
        if let source, source == failedSource, Date() < retryAfter { return }
        await stop()
        guard let source else {
            lock.withLock { _lastError = nil }
            failedSource = nil
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let filter: SCContentFilter
            let size: CGSize
            var scale: CGFloat = 1

            switch source {
            case .window(let windowID, let bundleID):
                let window = content.windows.first { $0.windowID == windowID }
                    ?? content.windows
                        .filter { $0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0 && $0.isOnScreen }
                        .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                guard let window else { throw CaptureError.windowGone }
                filter = SCContentFilter(desktopIndependentWindow: window)
                scale = CGFloat(filter.pointPixelScale)
                size = window.frame.size
                log.notice("capturing window \(window.windowID, privacy: .public) of \(bundleID, privacy: .public)")

            case .display(let displayID):
                guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                    throw CaptureError.displayGone
                }
                // Don't capture our own windows (e.g. the preview), avoids a hall-of-mirrors.
                let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                size = CGSize(width: display.width, height: display.height)
                log.notice("capturing display \(display.displayID, privacy: .public)")
            }

            let config = SCStreamConfiguration()
            let pixels = CGSize(width: size.width * scale, height: size.height * scale)
            let fit = min(1.0, 1920.0 / max(pixels.width, pixels.height * 16 / 9))
            config.width = max(2, Int(pixels.width * fit) / 2 * 2)
            config.height = max(2, Int(pixels.height * fit) / 2 * 2)
            config.scalesToFit = true
            config.preservesAspectRatio = true
            config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.queueDepth = 5

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            self.stream = stream
            self.currentSource = source
            failedSource = nil
            lock.withLock { _lastError = nil }
        } catch {
            failedSource = source
            retryAfter = Date().addingTimeInterval(10)
            lock.withLock { _lastError = error.localizedDescription }
            log.error("screen capture failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    enum CaptureError: LocalizedError {
        case windowGone, displayGone
        var errorDescription: String? {
            switch self {
            case .windowGone: "The shared window is no longer available"
            case .displayGone: "No display available"
            }
        }
    }

    private func stop() async {
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        currentSource = nil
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
        // e.g. the shared window was closed; the next reconcile restarts capture.
        log.error("screen stream stopped: \(error.localizedDescription, privacy: .public)")
        self.stream = nil
        currentSource = nil
    }
}
