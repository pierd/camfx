import Foundation

enum BackgroundMode: String, CaseIterable, Identifiable {
    case none, blur, image, screen
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: "Original"
        case .blur: "Blur"
        case .image: "Image"
        case .screen: "Screen Share"
        }
    }
}

enum PresenterLayout: String, CaseIterable, Identifiable {
    case full, bottomLeft, bottomRight
    var id: String { rawValue }
    var title: String {
        switch self {
        case .full: "Full Frame"
        case .bottomLeft: "Bottom Left (small)"
        case .bottomRight: "Bottom Right (small)"
        }
    }
}

enum SegmentationQuality: String, CaseIterable, Identifiable {
    case fast, balanced, accurate
    var id: String { rawValue }
    var title: String {
        switch self {
        case .fast: "Fast"
        case .balanced: "Balanced"
        case .accurate: "Accurate (heavy)"
        }
    }
}

/// A rectangle of the camera frame that is always treated as background (exclude)
/// or always as person (include). Normalized 0…1, top-left origin, in un-mirrored
/// camera space, so a zone stays on the same part of the scene when mirroring is toggled.
struct MaskZone: Codable, Identifiable, Equatable {
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case exclude, include
        var id: String { rawValue }
        var title: String { self == .exclude ? "Always background" : "Always person" }
    }
    var id = UUID()
    var rect: CGRect
    var mode: Mode = .exclude
}

/// Snapshot of everything the render pipeline needs, passed across threads by value.
struct RenderSettings {
    var background: BackgroundMode = .none
    var layout: PresenterLayout = .full
    var blurRadius: Double = 18
    var mirror = false
    var segmentationQuality: SegmentationQuality = .balanced
    /// Person confidence (0…1) at the middle of the mask's ramp. Higher = stricter.
    var maskThreshold: Double = 0.5
    /// 0 = no temporal smoothing, towards 1 = heavier smoothing (less flicker, more lag).
    var maskSmoothing: Double = 0.5
    /// Gaussian sigma (in output pixels) used to feather the mask edge.
    var maskSoftness: Double = 1.5
    var maskZones: [MaskZone] = []
    var showNameBanner = false
    var bannerTitle = ""
    var bannerSubtitle = ""
}
