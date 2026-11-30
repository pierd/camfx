import AppKit
import SwiftUI

/// Small floating panel (⌃⌥0) to type a one-off callout and pick its colour.
@MainActor
final class QuickCalloutPanel {
    private var panel: NSPanel?
    private var previousApp: NSRunningApplication?

    func show(state: AppState) {
        if let panel, panel.isVisible {
            close()
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front

        let panel = self.panel ?? makePanel()
        self.panel = panel
        // Fresh view each time so the text field gets focus and state resets.
        panel.contentView = NSHostingView(rootView: QuickCalloutView(state: state) { [weak self] in self?.close() })
        panel.setContentSize(panel.contentView!.fittingSize)
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.orderOut(nil)
        // Give focus back to whatever you were doing (e.g. the call).
        previousApp?.activate()
        previousApp = nil
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 160),
                            styleMask: [.titled, .closable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = "Custom Callout"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }
}

private struct QuickCalloutView: View {
    @ObservedObject var state: AppState
    let close: () -> Void
    @State private var text: String
    @State private var style: CalloutStyle
    @FocusState private var focused: Bool

    init(state: AppState, close: @escaping () -> Void) {
        self.state = state
        self.close = close
        _text = State(initialValue: state.lastCustomText)
        _style = State(initialValue: state.lastCustomStyle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Callout text", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 22, weight: .bold))
                .focused($focused)
                .onSubmit(showCallout)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(cgColor: style.color).opacity(0.15)))

            HStack(spacing: 8) {
                ForEach(CalloutStyle.allCases) { s in
                    Circle()
                        .fill(Color(cgColor: s.color))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(Color.primary, lineWidth: s == style ? 2.5 : 0).padding(-3))
                        .onTapGesture { style = s }
                        .help(s.title)
                }
                Spacer()
            }
            .padding(.horizontal, 4)

            HStack {
                Button("Hide Current") {
                    state.hideCallout()
                    close()
                }
                Button("Save to List") {
                    guard !trimmed.isEmpty else { return }
                    state.callouts.append(Callout(text: trimmed, style: style))
                    showCallout()
                }
                .disabled(trimmed.isEmpty)
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Show", action: showCallout)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
            Text("Enter shows it · Esc cancels · tip: ⌃⌥H hides the current callout")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .padding(.top, 8)
        .frame(width: 440)
        .onAppear { focused = true }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func showCallout() {
        guard !trimmed.isEmpty else { return }
        state.showCustomCallout(text: trimmed, style: style)
        close()
    }
}
