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
            Button("Custom Callout…") { state.showQuickCallout() }
                .keyboardShortcut("0", modifiers: [.control, .option])
            Button("Hide Callout") { state.hideCallout() }
                .keyboardShortcut("h", modifiers: [.control, .option])
        }
        Menu("Effects") {
            Button("🎆 Fireworks") { state.trigger(.fireworks) }
                .keyboardShortcut("f", modifiers: [.control, .option])
            Button("🎉 Confetti") { state.trigger(.confetti) }
                .keyboardShortcut("c", modifiers: [.control, .option])
        }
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
                    Text("From anywhere: ⌃⌥1…9 toggles a callout, ⌃⌥0 types a custom one, ⌃⌥H hides it. ⌃⌥F fireworks, ⌃⌥C confetti.")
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
        .overlay(alignment: .bottomLeading) {
            Text(state.statusText).font(.caption).padding(6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6)).padding(8)
        }
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Callouts").font(.headline)
            FlowButtons(items: state.callouts.map { ($0.id.uuidString, $0.text) }) { id in
                if let c = state.callouts.first(where: { $0.id.uuidString == id }) { state.toggle(c) }
            }
            HStack {
                Button("🎆 Fireworks") { state.trigger(.fireworks) }
                Button("🎉 Confetti") { state.trigger(.confetti) }
                Spacer()
                Button("Custom…") { state.showQuickCallout() }
                Button("Hide Callout") { state.hideCallout() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
