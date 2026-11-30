import Foundation

/// Constants shared between the menu bar app and the camera extension.
enum CamFXShared {
    static let deviceName = "CamFX Camera"
    /// Stable device identifier. Also used as the AVCaptureDevice.uniqueID,
    /// so the app can hide its own virtual camera from the input list.
    static let deviceUID = "C4F3F0C4-CA3F-4A1E-9F00-000000C4F3F0"

    static let sourceStreamName = "CamFX.Video"
    static let sinkStreamName = "CamFX.Sink"

    static let width = 1280
    static let height = 720
    static let fps = 30

    /// Custom CMIO device property exposing how many apps are currently
    /// streaming from the virtual camera (as a string, e.g. "2").
    static let clientsSelectorString = "cfxc"
    static var clientsSelector: UInt32 { fourCC(clientsSelectorString) }

    static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
