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
    private(set) lazy var looks = LookLibrary(renderer: pipeline.looks)
    private(set) lazy var moments = MomentLibrary(overlay: pipeline.overlay)
    /// Registered ⌃⌥<letter> hotkeys for looks and moments ("look:<id>" / "moment:<id>" → letter, hotkey id).
    private var pluginHotKeys: [String: (letter: Character, id: UInt32)] = [:]
    private var mcpServer: MCPServer?
    /// An agent asked for a snapshot: keep the camera running until then.
    private var agentAwakeUntil = Date.distantPast
    private let hotKeys = HotKeys()
    private let quickCallout = QuickCalloutPanel()
    private var lastWindowRefresh = Date.distantPast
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
    @Published var segmentationQuality: SegmentationQuality { didSet { defaults.set(segmentationQuality.rawValue, forKey: "segmentationQuality"); pushSettings() } }
    @Published var maskThreshold: Double { didSet { defaults.set(maskThreshold, forKey: "maskThreshold"); pushSettings() } }
    @Published var maskSmoothing: Double { didSet { defaults.set(maskSmoothing, forKey: "maskSmoothing"); pushSettings() } }
    @Published var maskSoftness: Double { didSet { defaults.set(maskSoftness, forKey: "maskSoftness"); pushSettings() } }
    @Published var maskZones: [MaskZone] {
        didSet {
            if let data = try? JSONEncoder().encode(maskZones) { defaults.set(data, forKey: "maskZones") }
            pushSettings()
        }
    }
    @Published var showNameBanner: Bool { didSet { defaults.set(showNameBanner, forKey: "showNameBanner"); pushSettings() } }
    @Published var bannerTitle: String { didSet { defaults.set(bannerTitle, forKey: "bannerTitle"); pushSettings() } }
    @Published var bannerSubtitle: String { didSet { defaults.set(bannerSubtitle, forKey: "bannerSubtitle"); pushSettings() } }
    @Published var calloutDuration: Double { didSet { defaults.set(calloutDuration, forKey: "calloutDuration"); pipeline.overlay.calloutDuration = calloutDuration } }
    @Published var callouts: [Callout] { didSet { saveCallouts() } }
    @Published var imagePath: String? { didSet { defaults.set(imagePath, forKey: "imagePath"); loadBackgroundImage() } }
    @Published var cameraID: String? { didSet { defaults.set(cameraID, forKey: "cameraID"); pipeline.camera.select(cameraID: cameraID) } }
    /// nil = main display.
    @Published var screenSource: ScreenSource? { didSet { defaults.set(screenSource?.storageKey, forKey: "screenSource"); reconcile() } }
    @Published var lastCustomText: String { didSet { defaults.set(lastCustomText, forKey: "lastCustomText") } }
    @Published var lastCustomStyle: CalloutStyle { didSet { defaults.set(lastCustomStyle.rawValue, forKey: "lastCustomStyle") } }
    /// Serve MCP on 127.0.0.1 so agents can create and switch looks.
    @Published var mcpEnabled: Bool { didSet { defaults.set(mcpEnabled, forKey: "mcpEnabled"); updateMCPServer() } }
    @Published private(set) var mcpToken: String { didSet { defaults.set(mcpToken, forKey: "mcpToken"); updateMCPServer() } }

    // MARK: Runtime state

    @Published private(set) var cameras: [CameraInfo] = []
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var windows: [WindowInfo] = []
    @Published private(set) var sinkConnected = false
    @Published private(set) var clients: Int?
    @Published private(set) var cameraRunning = false
    @Published private(set) var screenError: String?
    @Published private(set) var mcpError: String?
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
        segmentationQuality = SegmentationQuality(rawValue: defaults.string(forKey: "segmentationQuality") ?? "") ?? .balanced
        maskThreshold = defaults.object(forKey: "maskThreshold") as? Double ?? 0.5
        maskSmoothing = defaults.object(forKey: "maskSmoothing") as? Double ?? 0.5
        maskSoftness = defaults.object(forKey: "maskSoftness") as? Double ?? 1.5
        maskZones = defaults.data(forKey: "maskZones").flatMap { try? JSONDecoder().decode([MaskZone].self, from: $0) } ?? []
        showNameBanner = defaults.bool(forKey: "showNameBanner")
        bannerTitle = defaults.string(forKey: "bannerTitle") ?? ""
        bannerSubtitle = defaults.string(forKey: "bannerSubtitle") ?? ""
        calloutDuration = defaults.object(forKey: "calloutDuration") as? Double ?? 5
        imagePath = defaults.string(forKey: "imagePath")
        cameraID = defaults.string(forKey: "cameraID")
        screenSource = defaults.string(forKey: "screenSource").flatMap(ScreenSource.init(storageKey:))
        lastCustomText = defaults.string(forKey: "lastCustomText") ?? ""
        lastCustomStyle = CalloutStyle(rawValue: defaults.string(forKey: "lastCustomStyle") ?? "") ?? .red
        mcpEnabled = defaults.object(forKey: "mcpEnabled") as? Bool ?? true
        let token = defaults.string(forKey: "mcpToken") ?? Self.newToken()
        defaults.set(token, forKey: "mcpToken")
        mcpToken = token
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
        looks.$entries.combineLatest(moments.$entries)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.syncPluginHotKeys(looks: $0, moments: $1) }
            .store(in: &cancellables)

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
        updateMCPServer()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        reconcile()
    }

    // MARK: Actions

    func trigger(_ moment: String) {
        do {
            try moments.trigger(moment)
        } catch {
            log.error("moment \(moment, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
    func toggle(_ callout: Callout) { pipeline.overlay.toggle(callout) }
    func hideCallout() { pipeline.overlay.hideCallout() }
    func showQuickCallout() { quickCallout.show(state: self) }

    func showCustomCallout(text: String, style: CalloutStyle) {
        lastCustomText = text
        lastCustomStyle = style
        pipeline.overlay.show(Callout(text: text, style: style))
    }

    // MARK: Agents (MCP)

    static let mcpPort: UInt16 = 52741
    var mcpURL: String { "http://127.0.0.1:\(Self.mcpPort)/mcp" }
    var mcpSetupCommand: String {
        "claude mcp add --transport http camfx \(mcpURL) --header \"Authorization: Bearer \(mcpToken)\""
    }

    func copyMCPSetupCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mcpSetupCommand, forType: .string)
    }

    /// Invalidates the old token (agents set up with it stop working).
    func regenerateMCPToken() { mcpToken = Self.newToken() }

    /// Keeps the camera running for a while even if no app uses it (for agent snapshots).
    func keepCameraAwake(for seconds: TimeInterval) {
        agentAwakeUntil = max(agentAwakeUntil, Date().addingTimeInterval(seconds))
        reconcile()
    }

    private func updateMCPServer() {
        mcpServer?.stop()
        mcpServer = nil
        mcpError = nil
        guard mcpEnabled else { return }
        let server = MCPServer(port: Self.mcpPort, token: mcpToken, instructions: CamFXTools.instructions,
                               tools: CamFXTools.make(state: self))
        server.onStateChange = { [weak self] error in
            Task { @MainActor in self?.mcpError = error }
        }
        server.start()
        mcpServer = server
    }

    private static func newToken() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Re-reads the list of shareable windows (async; needs Screen Recording permission).
    func refreshWindows() {
        lastWindowRefresh = Date()
        Task {
            let list = await WindowInfo.all()
            if self.windows != list { self.windows = list }
        }
    }

    /// Label for the current screen source, for menus.
    var screenSourceLabel: String {
        switch screenSource {
        case .none: return "Main Display"
        case .display(let id): return displays.first { $0.id == id }?.name ?? "Display"
        case .window(let id, let bundleID):
            return windows.first { $0.id == id }?.label
                ?? windows.first { $0.bundleID == bundleID }.map { "\($0.appName) (any window)" }
                ?? "Window (\(bundleID))"
        }
    }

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
            if previewOpen { return "● Previewing" }
            return agentAwakeUntil > Date() ? "● On for an agent snapshot" : "● Live"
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
            segmentationQuality: segmentationQuality,
            maskThreshold: maskThreshold,
            maskSmoothing: maskSmoothing,
            maskSoftness: maskSoftness,
            maskZones: maskZones,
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
        // ⌃⌥1…9 → callout N, ⌃⌥0 → custom callout, ⌃⌥H hide. Looks and moments add their own letters.
        for (index, keyCode) in HotKeys.digitKeyCodes.enumerated() {
            hotKeys.register(keyCode: keyCode) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, index < self.callouts.count else { return }
                    self.toggle(self.callouts[index])
                }
            }
        }
        hotKeys.register(keyCode: kVK_ANSI_0) { [weak self] in MainActor.assumeIsolated { self?.showQuickCallout() } }
        hotKeys.register(keyCode: kVK_ANSI_H) { [weak self] in MainActor.assumeIsolated { self?.hideCallout() } }
    }

    /// ⌃⌥<letter> for each look (toggles it) and moment (triggers it) whose manifest names a hotkey.
    /// If two want the same letter, looks win, then the first by id.
    private func syncPluginHotKeys(looks lookEntries: [LookLibrary.Entry], moments momentEntries: [MomentLibrary.Entry]) {
        var wanted: [String: Character] = [:]
        var taken: Set<Character> = []
        let candidates = lookEntries.sorted { $0.id < $1.id }.map { ("look:" + $0.id, $0.hotkeyLetter) }
            + momentEntries.sorted { $0.id < $1.id }.map { ("moment:" + $0.id, $0.hotkeyLetter) }
        for (key, letter) in candidates {
            guard let letter, !taken.contains(letter) else { continue }
            taken.insert(letter)
            wanted[key] = letter
        }
        guard wanted != pluginHotKeys.mapValues(\.letter) else { return }
        pluginHotKeys.values.forEach { hotKeys.unregister($0.id) }
        pluginHotKeys = [:]
        for (key, letter) in wanted {
            guard let code = HotKeys.letterKeyCodes[letter] else { continue }
            let id = String(key.split(separator: ":", maxSplits: 1)[1])
            let isLook = key.hasPrefix("look:")
            let registered = hotKeys.register(keyCode: code) { [weak self] in
                MainActor.assumeIsolated { isLook ? self?.looks.toggle(id) : self?.trigger(id) }
            }
            if let registered { pluginHotKeys[key] = (letter, registered) }
        }
    }

    /// Runs every second and whenever relevant settings change.
    func reconcile() {
        sinkConnected = pipeline.sink.connectIfNeeded()
        if sinkConnected { deviceMissingSince = nil } else if deviceMissingSince == nil { deviceMissingSince = Date() }
        clients = pipeline.sink.activeClients()

        // If the extension can't tell us whether anyone is watching, assume yes.
        let inUse = clients.map { $0 > 0 } ?? sinkConnected
        let agentWantsFrames = agentAwakeUntil > Date()
        let shouldRun = cameraAuthorized && enabled && (inUse || previewOpen || agentWantsFrames)
        if shouldRun != cameraRunning {
            log.notice("camera \(shouldRun ? "start" : "stop", privacy: .public) (clients=\(String(describing: self.clients), privacy: .public), preview=\(self.previewOpen, privacy: .public))")
            shouldRun ? pipeline.camera.start() : pipeline.camera.stop()
            cameraRunning = shouldRun
        }

        let wanted: ScreenSource? = (shouldRun && background == .screen)
            ? (screenSource ?? .display(CGMainDisplayID()))
            : nil
        if background == .screen, Date().timeIntervalSince(lastWindowRefresh) > 5 {
            refreshWindows()
        }
        let previous = screenTask
        let screen = pipeline.screen
        screenTask = Task {
            await previous?.value
            await screen.apply(source: wanted)
            let error = screen.lastError
            await MainActor.run { if self.screenError != error { self.screenError = error } }
        }
    }
}
