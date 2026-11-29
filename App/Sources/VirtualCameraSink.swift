import CoreMediaIO
import CoreVideo
import os.log

private let log = Logger(subsystem: "camfx.app", category: "sink")

/// Talks to the CamFX camera extension through the CoreMediaIO C API:
/// finds the virtual device, opens its *sink* stream and enqueues frames into it.
final class VirtualCameraSink {
    private let lock = NSLock()
    private var deviceID: CMIOObjectID = 0
    private var streamID: CMIOStreamID = 0
    private var queue: CMSimpleQueue?

    var isConnected: Bool { lock.withLock { queue != nil } }

    /// Call periodically. Connects to the sink stream if the device exists, and
    /// notices when the device disappears (e.g. extension was replaced).
    @discardableResult
    func connectIfNeeded() -> Bool {
        let found = findDevice()
        lock.lock()
        defer { lock.unlock() }

        if queue != nil {
            if found == deviceID { return true }
            log.info("virtual camera device changed or disappeared, reconnecting")
            disconnectLocked()
        }
        guard let found else { return false }

        let streams = streamIDs(of: found)
        guard let sink = streams.first(where: { direction(of: $0) == 1 }) ?? (streams.count > 1 ? streams[1] : nil) else {
            return false
        }

        var unmanagedQueue: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &unmanagedQueue)
        guard status == noErr, let unmanagedQueue else {
            log.error("CMIOStreamCopyBufferQueue failed: \(status)")
            return false
        }
        let startStatus = CMIODeviceStartStream(found, sink)
        guard startStatus == noErr else {
            log.error("CMIODeviceStartStream failed: \(startStatus)")
            return false
        }
        deviceID = found
        streamID = sink
        queue = unmanagedQueue.takeUnretainedValue()
        log.info("connected to CamFX sink stream")
        return true
    }

    private func disconnectLocked() {
        if queue != nil {
            CMIODeviceStopStream(deviceID, streamID)
        }
        queue = nil
        deviceID = 0
        streamID = 0
    }

    func send(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let queue, CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }

        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: Int32(CamFXShared.fps)),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                 formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sampleBuffer)
        guard let sampleBuffer else { return }
        CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(sampleBuffer).toOpaque())
    }

    /// Number of apps currently streaming from the virtual camera.
    /// nil if unknown (not connected, or the property can't be read).
    func activeClients() -> Int? {
        let device = lock.withLock { deviceID }
        guard device != 0 else { return nil }
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(CamFXShared.clientsSelector),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(device, &address) else { return nil }
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size == UInt32(MemoryLayout<Unmanaged<CFString>?>.size) else { return nil }
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(device, &address, 0, nil, size, &used, &value) == noErr,
              let string = value?.takeRetainedValue() else { return nil }
        return Int(string as String)
    }

    // MARK: CMIO helpers

    private func findDevice() -> CMIOObjectID? {
        for device in objectIDs(of: CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)) {
            if stringProperty(device, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) == CamFXShared.deviceUID {
                return device
            }
        }
        return nil
    }

    private func streamIDs(of device: CMIOObjectID) -> [CMIOStreamID] {
        objectIDs(of: device, selector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams))
    }

    private func direction(of stream: CMIOStreamID) -> UInt32? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var value: UInt32 = 0
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(stream, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value)
        return status == noErr ? value : nil
    }

    private func objectIDs(of object: CMIOObjectID, selector: CMIOObjectPropertySelector) -> [CMIOObjectID] {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }

    private func stringProperty(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
