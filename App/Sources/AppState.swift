import AVFoundation
import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import SwiftUI
import os.log

private let log = Logger(subsystem: "camfx.app", category: "state")

final class PreviewModel: ObservableObject {
    @Published var image: CGImage?
}

/// Central app state: user settings (persisted), device lists, and the
/// reconcile loop deciding when the physical camera / screen capture run.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    let pipeline = Pipeline()
    let extensionManager = ExtensionManager()
    let preview = PreviewModel()
    private let hotKeys = HotKeys()
    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var screenTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    // MARK: Persisted settings

    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: "enabled"); reconcile() } }
    @Published var background: BackgroundMode { didSet { defaults.set(background.rawValue, forKey: "background"); pushSettings(); reconcile() } }
    @Published var layout: PresenterLayout { didSet { defaults.set(layout.rawValue, forKey: "layout"); pushSettings() } }
    @Published var blurRadius: Double { didSet { defaults.set(blurRadius, forKey: "blurRadius"); pushSettings() } }
    @Published var mirror: Bool { didSet { defaults.set(mirror, forKey: "mirror"); pushSettings() } }
    @Published var showNameBanner: Bool { didSet { defaults.set(showNameBanner, forKey: "showNameBanner"); pushSettings() } }
    @Published var bannerTitle: String { didSet { defaults.set(bannerTitle, forKey: "bannerTitle"); pushSettings() } }
    @Published var bannerSubtitle: String { didSet { defaults.set(bannerSubtitle, forKey: "bannerSubtitle"); pushSettings() } }
    @Published var calloutDuration: Double { didSet { defaults.set(calloutDuration, forKey: "calloutDuration"); pipeline.overlay.calloutDuration = calloutDuration } }
    @Published var callouts: [Callout] { didSet { saveCallouts() } }
    @Published var imagePath: String? { didSet { defaults.set(imagePath, forKey: "imagePath"); loadBackgroundImage() } }
    @Published var cameraID: String? { didSet { defaults.set(cameraID, forKey: "cameraID"); pipeline.camera.select(cameraID: cameraID) } }
    @Published var displayID: CGDirectDisplayID? { didSet { defaults.set(displayID.map { Int($0) }, forKey: "displayID"); reconcile() } }

    // MARK: Runtime state

    @Published private(set) var cameras: [CameraInfo] = []
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var sinkConnected = false
    @Published private(set) var clients: Int?
    @Published private(set) var cameraRunning = false
    @Published private(set) var screenError: String?
    private var deviceMissingSince: Date? = Date()
    @Published private(set) var cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @Published var previewOpen = false {
        didSet {
            pipeline.previewHandler = previewOpen ? { [weak preview] in preview?.image = $0 } : nil
            reconcile()
        }
    }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                log.error("launch at login: \(error.localizedDescription)")
            }
        }
    }

    private init() {
        enabled = defaults.object(forKey: "enabled") as? Bool ?? true
        background = BackgroundMode(rawValue: defaults.string(forKey: "background") ?? "") ?? .none
        layout = PresenterLayout(rawValue: defaults.string(forKey: "layout") ?? "") ?? .full
        blurRadius = defaults.object(forKey: "blurRadius") as? Double ?? 18
        mirror = defaults.bool(forKey: "mirror")
        showNameBanner = defaults.bool(forKey: "showNameBanner")
        bannerTitle = defaults.string(forKey: "bannerTitle") ?? ""
        bannerSubtitle = defaults.string(forKey: "bannerSubtitle") ?? ""
        calloutDuration = defaults.object(forKey: "calloutDuration") as? Double ?? 5
        imagePath = defaults.string(forKey: "imagePath")
        cameraID = defaults.string(forKey: "cameraID")
        displayID = (defaults.object(forKey: "displayID") as? Int).map { CGDirectDisplayID($0) }
        if let data = defaults.data(forKey: "callouts"), let saved = try? JSONDecoder().decode([Callout].self, from: data) {
            callouts = saved
        } else {
            callouts = Callout.defaults
        }
    }

    func start() {
        extensionManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // A running process doesn't see the camera device that a replaced extension
        // re-creates, so relaunch ourselves if we can't find it after an update.
        extensionManager.onReplaced = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                MainActor.assumeIsolated {
                    guard let self, !self.pipeline.sink.connectIfNeeded() else { return }
                    log.notice("virtual camera missing after extension update, relaunching")
                    self.relaunch()
                }
            }
        }
        pipeline.sink.onDevicesChanged = { [weak self] in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        pushSettings()
        pipeline.overlay.calloutDuration = calloutDuration
        pipeline.camera.select(cameraID: cameraID)
        loadBackgroundImage()
        refreshDevices()
        registerHotKeys()

        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }

        AVCaptureDevice.requestAccess(for: .video) { granted in
            Task { @MainActor in
                self.cameraAuthorized = granted
                self.refreshDevices()
                self.reconcile()
            }
        }

        extensionManager.activate()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        reconcile()
    }

    // MARK: Actions

    func trigger(_ effect: EffectKind) { pipeline.overlay.trigger(effect) }
    func toggle(_ callout: Callout) { pipeline.overlay.toggle(callout) }
    func hideCallout() { pipeline.overlay.hideCallout() }

    func chooseImage() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a background image"
        if panel.runModal() == .OK, let url = panel.url {
            imagePath = url.path
            background = .image
        }
    }

    func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func refreshDevices() {
        cameras = CameraCapture.availableCameras()
        displays = DisplayInfo.all()
    }

    var statusText: String {
        switch extensionManager.status {
        case .needsApproval: return "⚠️ Allow CamFX in System Settings → General → Login Items & Extensions"
        case .failed(let message): return "⚠️ Extension: \(message)"
        case .rebootRequired: return "⚠️ Restart your Mac to finish installing"
        case .removed: return "Virtual camera removed"
        default: break
        }
        if !cameraAuthorized { return "⚠️ Camera access denied (System Settings → Privacy)" }
        if !sinkConnected {
            if let since = deviceMissingSince, Date().timeIntervalSince(since) > 8, extensionManager.status == .active {
                return "⚠️ Camera extension isn't running — run make force-install or restart your Mac"
            }
            return "Virtual camera not available yet…"
        }
        if !enabled { return "Paused" }
        if background == .screen, screenError != nil { return "⚠️ Screen Recording permission needed" }
        if cameraRunning {
            if let clients, clients > 0 { return "● Live — used by \(clients) app\(clients == 1 ? "" : "s")" }
            return previewOpen ? "● Previewing" : "● Live"
        }
        return "Idle — waiting for an app to use “\(CamFXShared.deviceName)”"
    }

    // MARK: Internals

    private func pushSettings() {
        pipeline.settings = RenderSettings(
            background: background,
            layout: layout,
            blurRadius: blurRadius,
            mirror: mirror,
            showNameBanner: showNameBanner,
            bannerTitle: bannerTitle,
            bannerSubtitle: bannerSubtitle
        )
    }

    private func loadBackgroundImage() {
        let url = imagePath.map { URL(fileURLWithPath: $0) }
        let compositor = pipeline.compositor
        DispatchQueue.global(qos: .userInitiated).async {
            if !compositor.setBackgroundImage(url: url) {
                log.error("could not load background image")
            }
        }
    }

    private func saveCallouts() {
        if let data = try? JSONEncoder().encode(callouts) {
            defaults.set(data, forKey: "callouts")
        }
    }

    private func registerHotKeys() {
        // ⌃⌥1…9 → callout N, ⌃⌥0 → hide callout, ⌃⌥F fireworks, ⌃⌥C confetti
        for (index, keyCode) in HotKeys.digitKeyCodes.enumerated() {
            hotKeys.register(keyCode: keyCode) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, index < self.callouts.count else { return }
                    self.toggle(self.callouts[index])
                }
            }
        }
        hotKeys.register(keyCode: kVK_ANSI_0) { [weak self] in MainActor.assumeIsolated { self?.hideCallout() } }
        hotKeys.register(keyCode: kVK_ANSI_F) { [weak self] in MainActor.assumeIsolated { self?.trigger(.fireworks) } }
        hotKeys.register(keyCode: kVK_ANSI_C) { [weak self] in MainActor.assumeIsolated { self?.trigger(.confetti) } }
    }

    /// Runs every second and whenever relevant settings change.
    func reconcile() {
        sinkConnected = pipeline.sink.connectIfNeeded()
        if sinkConnected { deviceMissingSince = nil } else if deviceMissingSince == nil { deviceMissingSince = Date() }
        clients = pipeline.sink.activeClients()

        // If the extension can't tell us whether anyone is watching, assume yes.
        let inUse = clients.map { $0 > 0 } ?? sinkConnected
        let shouldRun = cameraAuthorized && enabled && (inUse || previewOpen)
        if shouldRun != cameraRunning {
            log.notice("camera \(shouldRun ? "start" : "stop", privacy: .public) (clients=\(String(describing: self.clients), privacy: .public), preview=\(self.previewOpen, privacy: .public))")
            shouldRun ? pipeline.camera.start() : pipeline.camera.stop()
            cameraRunning = shouldRun
        }

        let wantedDisplay: CGDirectDisplayID? = (shouldRun && background == .screen)
            ? (displayID ?? displays.first?.id ?? CGMainDisplayID())
            : nil
        let previous = screenTask
        let screen = pipeline.screen
        screenTask = Task {
            await previous?.value
            await screen.apply(displayID: wantedDisplay)
            let error = screen.lastError
            await MainActor.run { if self.screenError != error { self.screenError = error } }
        }
    }
}
