import SwiftUI

// MARK: - Menu bar menu

struct MenuContent: View {
    @ObservedObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(state.statusText)
        Divider()

        Toggle("Enabled", isOn: $state.enabled)

        Picker("Background", selection: $state.background) {
            ForEach(BackgroundMode.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)

        if state.background == .image {
            Button("Choose Background Image…") { state.chooseImage() }
        }
        if state.background == .screen, state.screenError != nil {
            Button("Open Screen Recording Settings…") { state.openScreenRecordingSettings() }
        }
        if state.background == .screen {
            ScreenSourcePicker(state: state, title: "Share: \(state.screenSourceLabel)")
                .pickerStyle(.menu)
        }
        if state.background != .none {
            Picker("Presenter", selection: $state.layout) {
                ForEach(PresenterLayout.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
        }

        Picker("Camera", selection: $state.cameraID) {
            Text("System Default").tag(String?.none)
            ForEach(state.cameras) { Text($0.name).tag(Optional($0.id)) }
        }
        .pickerStyle(.menu)

        Divider()

        Menu("Callouts") {
            ForEach(Array(state.callouts.enumerated()), id: \.element.id) { index, callout in
                Button(callout.text) { state.toggle(callout) }
                    .keyboardShortcut(index < 9 ? KeyEquivalent(Character("\(index + 1)")) : nil, modifiers: [.control, .option])
            }
            Divider()
            Button("Callout Picker…") { state.showQuickCallout() }
                .keyboardShortcut("0", modifiers: [.control, .option])
            Button("Hide Callout") { state.hideCallout() }
                .keyboardShortcut("h", modifiers: [.control, .option])
        }
        LooksMenu(looks: state.looks)
        MomentsMenu(state: state, moments: state.moments)
        Toggle("Show Name Banner", isOn: $state.showNameBanner)

        Divider()

        Button("Settings & Preview…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
        .keyboardShortcut(",")
        Toggle("Launch at Login", isOn: $state.launchAtLogin)
        Menu("Virtual Camera") {
            Button("Install / Update") { state.extensionManager.activate() }
            Button("Uninstall") { state.extensionManager.deactivate() }
            Divider()
            Button("Restart CamFX") { state.relaunch() }
        }

        Divider()
        Button("Quit CamFX") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

private extension View {
    @ViewBuilder
    func keyboardShortcut(_ key: KeyEquivalent?, modifiers: EventModifiers) -> some View {
        if let key { keyboardShortcut(key, modifiers: modifiers) } else { self }
    }
}

// MARK: - Looks

struct LooksMenu: View {
    @ObservedObject var looks: LookLibrary

    var body: some View {
        Menu("Looks") {
            ForEach(looks.entries) { entry in
                Toggle(entry.name, isOn: Binding(get: { looks.isEnabled(entry.id) }, set: { looks.setEnabled(entry.id, $0) }))
                    .keyboardShortcut(entry.hotkeyLetter.map { KeyEquivalent(Character($0.lowercased())) }, modifiers: [.control, .option])
            }
            Divider()
            Button("Open Looks Folder") { looks.openFolder() }
        }
    }
}

struct MomentsMenu: View {
    let state: AppState
    @ObservedObject var moments: MomentLibrary

    var body: some View {
        Menu("Moments") {
            ForEach(moments.entries) { entry in
                Button(entry.name) { state.trigger(entry.id) }
                    .keyboardShortcut(entry.hotkeyLetter.map { KeyEquivalent(Character($0.lowercased())) }, modifiers: [.control, .option])
            }
            Divider()
            Button("Stop All") { moments.stop() }
            Button("Open Moments Folder") { moments.openFolder() }
        }
    }
}

struct MomentsSection: View {
    let state: AppState
    @ObservedObject var moments: MomentLibrary

    var body: some View {
        Section {
            if moments.entries.isEmpty {
                Text("No moments found.").foregroundStyle(.secondary)
            }
            ForEach(moments.entries) { entry in
                DisclosureGroup {
                    if let text = moments.text(entry.id) {
                        TextField("Text", text: Binding(get: { text }, set: { moments.setText(entry.id, $0) }), axis: .vertical)
                            .lineLimit(1...3)
                    }
                    ForEach(entry.manifest?.allParams ?? [], id: \.id) { param in
                        LabeledSlider(title: param.title,
                                      value: Binding(get: { moments.value(entry.id, param) },
                                                     set: { moments.setValue(entry.id, param.id, $0) }),
                                      range: param.lower...param.upper,
                                      help: param.help ?? "")
                    }
                    Button("Reset \(entry.name)") { moments.resetValues(entry.id) }.buttonStyle(.link)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.name)
                                if let letter = entry.hotkeyLetter {
                                    Text("⌃⌥" + String(letter)).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            if let description = entry.manifest?.description {
                                Text(description).font(.caption).foregroundStyle(.secondary)
                            }
                            if let error = entry.error {
                                Text(error).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled).lineLimit(6)
                            }
                        }
                        Spacer()
                        Button { state.trigger(entry.id) } label: { Image(systemName: "play.fill") }
                            .buttonStyle(.borderless).help("Play")
                    }
                }
            }
        } header: {
            Text("Moments")
        } footer: {
            HStack(alignment: .firstTextBaseline) {
                Text("Moments are short animations written in JavaScript. Add or edit them in the Moments folder: changes reload live.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Open Folder") { moments.openFolder() }.controlSize(.small)
            }
        }
    }
}

struct LooksSection: View {
    @ObservedObject var looks: LookLibrary

    var body: some View {
        Section {
            if looks.entries.isEmpty {
                Text("No looks found.").foregroundStyle(.secondary)
            }
            ForEach(looks.entries) { entry in
                let on = looks.isEnabled(entry.id)
                Toggle(isOn: Binding(get: { on }, set: { looks.setEnabled(entry.id, $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.name)
                            if let letter = entry.hotkeyLetter {
                                Text("⌃⌥" + String(letter)).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        if let description = entry.manifest?.description {
                            Text(description).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let error = entry.error {
                    Text(error)
                        .font(.caption.monospaced()).foregroundStyle(.red)
                        .textSelection(.enabled).lineLimit(8)
                }
                if on, let text = looks.text(entry.id) {
                    TextField("Text", text: Binding(get: { text }, set: { looks.setText(entry.id, $0) }), axis: .vertical)
                        .lineLimit(1...3)
                        .padding(.leading, 12)
                }
                if on, let params = entry.manifest?.allParams, !params.isEmpty {
                    ForEach(params, id: \.id) { param in
                        LabeledSlider(title: param.title,
                                      value: Binding(get: { looks.value(entry.id, param) },
                                                     set: { looks.setValue(entry.id, param.id, $0) }),
                                      range: param.lower...param.upper,
                                      help: param.help ?? "")
                            .padding(.leading, 12)
                    }
                    Button("Reset \(entry.name)") { looks.resetValues(entry.id) }
                        .buttonStyle(.link).padding(.leading, 12)
                }
            }
        } header: {
            Text("Looks")
        } footer: {
            HStack(alignment: .firstTextBaseline) {
                Text("Looks are Metal shaders. Add or edit them in the Looks folder: changes reload live.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Open Folder") { looks.openFolder() }.controlSize(.small)
            }
        }
    }
}

// MARK: - Screen share source

/// Main display, other displays, or a single app window.
struct ScreenSourcePicker: View {
    @ObservedObject var state: AppState
    let title: String

    var body: some View {
        Picker(title, selection: $state.screenSource) {
            Text("Main Display").tag(ScreenSource?.none)
            if state.displays.count > 1 {
                Section("Displays") {
                    ForEach(state.displays) { Text($0.name).tag(Optional(ScreenSource.display($0.id))) }
                }
            }
            Section("Windows") {
                ForEach(state.windows) { w in
                    Text(w.label).tag(Optional(ScreenSource.window(w.id, bundleID: w.bundleID)))
                }
                // Keep a selected window that's currently not listed (closed/minimized) selectable.
                if case .window(let id, _) = state.screenSource, !state.windows.contains(where: { $0.id == id }) {
                    Text(state.screenSourceLabel).tag(state.screenSource)
                }
            }
        }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var preview: PreviewModel
    @ObservedObject var looks: LookLibrary
    @State private var editingZones = false
    @State private var newZoneMode: MaskZone.Mode = .exclude

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 12) {
                previewPane
                quickActions
                Spacer()
            }
            .padding(16)
            .frame(width: 520)

            Divider()

            Form {
                Section("Background") {
                    Picker("Mode", selection: $state.background) {
                        ForEach(BackgroundMode.allCases) { Text($0.title).tag($0) }
                    }
                    if state.background == .blur {
                        Slider(value: $state.blurRadius, in: 4...40) { Text("Blur") }
                    }
                    if state.background == .image {
                        HStack {
                            Text(state.imagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No image")
                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Choose…") { state.chooseImage() }
                        }
                    }
                    if state.background == .screen {
                        HStack {
                            ScreenSourcePicker(state: state, title: "Share")
                            Button { state.refreshWindows() } label: { Image(systemName: "arrow.clockwise") }
                                .buttonStyle(.borderless).help("Refresh window list")
                        }
                        if state.screenError != nil {
                            Button("Open Screen Recording Settings…") { state.openScreenRecordingSettings() }
                        }
                    }
                    if state.background != .none {
                        Picker("Presenter", selection: $state.layout) {
                            ForEach(PresenterLayout.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    Toggle("Mirror output", isOn: $state.mirror)
                }

                LooksSection(looks: looks)
                MomentsSection(state: state, moments: state.moments)

                if state.background != .none || looks.needsMask {
                    personDetectionSection
                }

                agentsSection

                Section("Name banner") {
                    Toggle("Show", isOn: $state.showNameBanner)
                    TextField("Title", text: $state.bannerTitle, prompt: Text("Your Name"))
                    TextField("Subtitle", text: $state.bannerSubtitle, prompt: Text("Role · Company"))
                }

                Section {
                    ForEach($state.callouts) { $callout in
                        HStack {
                            let index = state.callouts.firstIndex(of: callout) ?? 0
                            Text(index < 9 ? "⌃⌥\(index + 1)" : "")
                                .font(.caption.monospaced()).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
                            TextField("Text", text: $callout.text)
                            Picker("", selection: $callout.style) {
                                ForEach(CalloutStyle.allCases) { Text($0.title).tag($0) }
                            }
                            .labelsHidden().frame(width: 90)
                            Button { state.toggle(callout) } label: { Image(systemName: "play.fill") }
                                .buttonStyle(.borderless).help("Show / hide")
                            Button { state.callouts.removeAll { $0.id == callout.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help("Remove")
                        }
                    }
                    HStack {
                        Button("Add Callout") { state.callouts.append(Callout(text: "NEW CALLOUT")) }
                        Spacer()
                        Stepper("Shown for \(Int(state.calloutDuration)) s", value: $state.calloutDuration, in: 1...30)
                    }
                } header: {
                    Text("Callouts")
                } footer: {
                    Text("From anywhere: ⌃⌥1…9 toggles a callout, ⌃⌥0 types a custom one, ⌃⌥H hides it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(width: 460)
        }
        .frame(height: 620)
        .onAppear { state.previewOpen = true }
        .onDisappear { state.previewOpen = false }
    }

    private var previewPane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(.black)
            if let image = preview.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                Text(state.cameraAuthorized ? "Starting camera…" : "Camera access is needed")
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .overlay {
            if editingZones && (state.background != .none || looks.needsMask) {
                ZoneEditor(zones: $state.maskZones, mirror: state.mirror, newMode: newZoneMode)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .overlay(alignment: .bottomLeading) {
            Text(state.statusText).font(.caption).padding(6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6)).padding(8)
        }
    }

    private var agentsSection: some View {
        Section {
            Toggle("Let AI agents create and control looks", isOn: $state.mcpEnabled)
            if state.mcpEnabled {
                LabeledContent("Endpoint") {
                    Text(state.mcpURL).font(.caption.monospaced()).textSelection(.enabled)
                }
                if let error = state.mcpError {
                    Text("Server error: \(error)").font(.caption).foregroundStyle(.red)
                }
                HStack {
                    Button("Copy Claude Code Setup Command") { state.copyMCPSetupCommand() }
                    Spacer()
                    Button("New Token") { state.regenerateMCPToken() }
                        .help("Agents set up with the old token stop working.")
                }
            }
        } header: {
            Text("Agents (MCP)")
        } footer: {
            Text("Only this Mac can connect (127.0.0.1), and only with the token in the setup command. Agents can take snapshots of your camera output; the camera switches on briefly if nothing else is using it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var personDetectionSection: some View {
        Section {
            Picker("Quality", selection: $state.segmentationQuality) {
                ForEach(SegmentationQuality.allCases) { Text($0.title).tag($0) }
            }
            LabeledSlider(title: "Threshold", value: $state.maskThreshold, range: 0.15...0.85,
                          help: "Higher removes more low-confidence areas (fewer false positives), but can eat into hair and edges.")
            LabeledSlider(title: "Smoothing", value: $state.maskSmoothing, range: 0...0.9,
                          help: "Averages the mask over frames to reduce flicker. Too high makes edges trail when you move.")
            LabeledSlider(title: "Edge softness", value: $state.maskSoftness, range: 0...6,
                          help: "Feathering of the person outline.")
            Toggle("Edit zones on preview", isOn: $editingZones)
            if editingZones {
                Picker("Draw", selection: $newZoneMode) {
                    ForEach(MaskZone.Mode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            ForEach(Array(state.maskZones.enumerated()), id: \.element.id) { index, zone in
                HStack {
                    Circle().fill(zone.mode == .exclude ? Color.red : Color.green).frame(width: 8, height: 8)
                    Text("Zone \(index + 1)")
                    Spacer()
                    Picker("", selection: Binding(
                        get: { zone.mode },
                        set: { mode in
                            if let i = state.maskZones.firstIndex(where: { $0.id == zone.id }) { state.maskZones[i].mode = mode }
                        })) {
                        ForEach(MaskZone.Mode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().frame(width: 150)
                    Button { state.maskZones.removeAll { $0.id == zone.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove zone")
                }
            }
        } header: {
            Text("Person detection")
        } footer: {
            Text(editingZones
                 ? "Drag on the preview to draw a zone. Zones are relative to the full camera frame and stick to the scene when mirroring."
                 : "Zones force parts of the frame to always count as background (or always as you).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Callouts").font(.headline)
            FlowButtons(items: state.callouts.map { ($0.id.uuidString, $0.text) }) { id in
                if let c = state.callouts.first(where: { $0.id.uuidString == id }) { state.toggle(c) }
            }
            HStack {
                Spacer()
                Button("Custom…") { state.showQuickCallout() }
                Button("Hide Callout") { state.hideCallout() }
            }
            Text("Moments").font(.headline).padding(.top, 4)
            QuickMoments(state: state, moments: state.moments)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A play button for each moment, under the preview.
private struct QuickMoments: View {
    let state: AppState
    @ObservedObject var moments: MomentLibrary

    var body: some View {
        FlowButtons(items: moments.entries.map { ($0.id, $0.name) }) { state.trigger($0) }
    }
}

/// Slider with its current value shown, and an explanatory tooltip.
private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let help: String

    var body: some View {
        Slider(value: $value, in: range) {
            HStack(spacing: 4) {
                Text(title)
                Text(value, format: .number.precision(.fractionLength(2)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .help(help)
    }
}

/// Draws mask zones over the preview and lets you drag out new ones.
/// Zones are stored un-mirrored; the preview shows the (possibly mirrored) output.
private struct ZoneEditor: View {
    @Binding var zones: [MaskZone]
    let mirror: Bool
    let newMode: MaskZone.Mode
    @State private var draft: CGRect?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.001) // hit-testable surface
                ForEach(zones) { zone in
                    zoneShape(displayRect(zone.rect), mode: zone.mode, size: size)
                }
                if let draft {
                    zoneShape(draft, mode: newMode, size: size)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { g in
                        draft = normalized(from: g.startLocation, to: g.location, in: size)
                    }
                    .onEnded { g in
                        let r = normalized(from: g.startLocation, to: g.location, in: size)
                        draft = nil
                        guard r.width > 0.02, r.height > 0.02 else { return }
                        zones.append(MaskZone(rect: displayRect(r), mode: newMode))
                    }
            )
        }
    }

    /// Mirroring is its own inverse, so this converts both ways between stored and display space.
    private func displayRect(_ r: CGRect) -> CGRect {
        mirror ? CGRect(x: 1 - r.maxX, y: r.minY, width: r.width, height: r.height) : r
    }

    private func normalized(from a: CGPoint, to b: CGPoint, in size: CGSize) -> CGRect {
        func clamp(_ v: CGFloat) -> CGFloat { min(max(v, 0), 1) }
        let x0 = clamp(min(a.x, b.x) / size.width), x1 = clamp(max(a.x, b.x) / size.width)
        let y0 = clamp(min(a.y, b.y) / size.height), y1 = clamp(max(a.y, b.y) / size.height)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    private func zoneShape(_ r: CGRect, mode: MaskZone.Mode, size: CGSize) -> some View {
        let color: Color = mode == .exclude ? .red : .green
        return Rectangle()
            .fill(color.opacity(0.25))
            .overlay(Rectangle().strokeBorder(color, lineWidth: 2))
            .frame(width: r.width * size.width, height: r.height * size.height)
            .offset(x: r.minX * size.width, y: r.minY * size.height)
            .allowsHitTesting(false)
    }
}

/// Simple wrapping row of buttons.
private struct FlowButtons: View {
    let items: [(id: String, title: String)]
    let action: (String) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(items, id: \.id) { item in
                Button { action(item.id) } label: {
                    Text(item.title).lineLimit(1).frame(maxWidth: .infinity)
                }
            }
        }
    }
}
