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

/// Snapshot of everything the render pipeline needs, passed across threads by value.
struct RenderSettings {
    var background: BackgroundMode = .none
    var layout: PresenterLayout = .full
    var blurRadius: Double = 18
    var mirror = false
    var showNameBanner = false
    var bannerTitle = ""
    var bannerSubtitle = ""
}
