import AppKit
import SwiftUI

/// Small floating panel (⌃⌥0): pick a saved callout, or type a one-off one and pick its colour.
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
        panel.title = "Callouts"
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
            if !state.callouts.isEmpty {
                savedCallouts
                Divider()
            }

            TextField("Custom callout text", text: $text)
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
            Text("Click a saved callout (or ⌘1…9) · type text + Enter for a custom one · Esc cancels · ⌃⌥H hides")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .padding(.top, 8)
        .frame(width: 440)
        .onAppear { focused = true }
    }

    private var savedCallouts: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(Array(state.callouts.enumerated()), id: \.element.id) { index, callout in
                Button {
                    state.toggle(callout)
                    close()
                } label: {
                    HStack(spacing: 6) {
                        if index < 9 {
                            Text("\(index + 1)")
                                .font(.caption.monospacedDigit().bold())
                                .opacity(0.7)
                        }
                        Text(callout.text)
                            .font(.system(size: 12, weight: .heavy))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(Color(cgColor: callout.style.textColor))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color(cgColor: callout.style.color)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(index < 9 ? "⌃⌥\(index + 1) from anywhere, ⌘\(index + 1) here" : callout.text)
                .modifier(DigitShortcut(index: index))
            }
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func showCallout() {
        guard !trimmed.isEmpty else { return }
        state.showCustomCallout(text: trimmed, style: style)
        close()
    }
}

/// ⌘1…9 inside the panel for the first nine saved callouts.
private struct DigitShortcut: ViewModifier {
    let index: Int
    func body(content: Content) -> some View {
        if index < 9 {
            content.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
        } else {
            content
        }
    }
}
