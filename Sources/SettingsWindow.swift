import AppKit
import SwiftUI

final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 580),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "kuller Settings"; w.minSize = NSSize(width: 600, height: 460)
        w.isReleasedWhenClosed = false; w.contentView = NSHostingView(rootView: SettingsView()); w.center()
        super.init(window: w)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc func openSettings(_ sender: Any?) {
        showWindow(sender); window?.makeKeyAndOrderFront(sender); NSApp.activate(ignoringOtherApps: true)
    }
}

struct SettingsView: View {
    @ObservedObject private var prefs = AppPreferences.shared
    @State private var width = ""
    @State private var height = ""
    @State private var message: String?
    @State private var recording: Recording?
    @State private var selectedAction: ShortcutAction? = .pick
    @State private var selectedBinding: Recording?
    @State private var selectedPreset: CropAspectRatio? = .original
    @State private var selectedTab = 0
    @State private var monitor: Any?

    private struct Recording: Equatable { let action: ShortcutAction; let index: Int }

    var body: some View {
        VStack(spacing: 12) {
            TabView(selection: $selectedTab) {
                presetsTab.tabItem { Label("Crop Presets", systemImage: "aspectratio") }.tag(0)
                shortcutsTab.tabItem { Label("Shortcuts", systemImage: "keyboard") }.tag(1)
            }
            if let message { Label(message, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red) }
            HStack {
                Text("Changes are saved automatically.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Restore Defaults") {
                    recording = nil; selectedBinding = nil; selectedPreset = .original; message = nil; prefs.reset()
                }
            }
        }
        .padding(18)
        .onAppear {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                guard NSApp.keyWindow === SettingsWindowController.shared.window, let recording else { return e }
                if e.keyCode == 53 { self.recording = nil; return nil }
                message = prefs.assign(KeyShortcut(event: e), to: recording.action, index: recording.index)
                self.recording = nil
                return nil
            }
        }
        .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil; recording = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { n in
            if (n.object as? NSWindow) === SettingsWindowController.shared.window { recording = nil }
        }
        .onChange(of: selectedTab) { _, _ in recording = nil; message = nil }
        .onChange(of: selectedAction) { _, a in if recording?.action != a { recording = nil } }
    }

    private var presetsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Presets appear in this order in the crop menu and when cycling ratios. The first nine, excluding Free, have direct shortcuts.")
                .font(.callout).foregroundStyle(.secondary)
            List(selection: $selectedPreset) {
                ForEach(prefs.cropPresets, id: \.self) { p in
                    HStack {
                        Text(p.label).font(.system(size: 13, weight: .medium))
                        Spacer()
                        if let i = prefs.digitPresets.firstIndex(of: p) {
                            Text(prefs.hint(ShortcutAction.ratioActions[i]))
                                .font(.system(size: 11, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }.tag(p)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 8) {
                Button { guard let p = selectedPreset else { return }; prefs.cropPresets.removeAll { $0 == p }; selectedPreset = .original }
                    label: { Image(systemName: "minus") }
                    .disabled(selectedPreset == nil || selectedPreset == .original || selectedPreset == .free).help("Remove selected preset")
                Divider().frame(height: 16)
                TextField("Width", text: $width).frame(width: 78).onSubmit { addRatio() }
                Text(":").foregroundStyle(.secondary)
                TextField("Height", text: $height).frame(width: 78).onSubmit { addRatio() }
                Button { addRatio() } label: { Image(systemName: "plus") }.help("Add ratio")
                Spacer()
                Button { movePreset(-1) } label: { Image(systemName: "arrow.up") }
                    .disabled(selectedPresetIndex == nil || selectedPresetIndex == 0).help("Move selected preset up")
                Button { movePreset(1) } label: { Image(systemName: "arrow.down") }
                    .disabled(selectedPresetIndex == nil || selectedPresetIndex == prefs.cropPresets.count - 1).help("Move selected preset down")
            }
            .buttonStyle(.borderless).padding(8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            Text("Original and Free are always available. Remove and add a ratio to replace it.").font(.caption).foregroundStyle(.secondary)
        }.padding(.top, 10)
    }

    private var shortcutsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Select an action, then use + or − below to add or remove a shortcut. Click a keycap to rebind; Escape cancels recording.")
                .font(.callout).foregroundStyle(.secondary)
            List(selection: $selectedAction) {
                ForEach(ShortcutAction.allCases, id: \.self) { action in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(actionTitle(action)).font(.system(size: 13))
                            Text(action.contexts.sorted().joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        ForEach(Array(prefs.bindings(for: action).enumerated()), id: \.offset) { i, b in
                            keycap(action, index: i, label: b.label)
                        }
                        if recording?.action == action, recording?.index == prefs.bindings(for: action).count {
                            Text("Press keys…").font(.system(size: 11, weight: .medium)).foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }.padding(.vertical, 3).tag(action)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 10) {
                Button {
                    guard let a = selectedAction else { return }
                    recording = Recording(action: a, index: prefs.bindings(for: a).count); message = nil
                } label: { Image(systemName: "plus") }
                    .disabled(selectedAction == nil).accessibilityLabel("Add Shortcut").help("Add shortcut to selected action")
                Button {
                    guard let a = selectedAction else { return }
                    let idx = selectedBinding?.action == a ? selectedBinding!.index : prefs.bindings(for: a).count - 1
                    prefs.removeBinding(a, index: idx); recording = nil; selectedBinding = nil
                } label: { Image(systemName: "minus") }
                    .disabled(selectedAction == nil || prefs.bindings(for: selectedAction ?? .pick).isEmpty)
                    .accessibilityLabel("Remove Shortcut").help("Remove selected shortcut, or the last shortcut in the selected row")
                Divider().frame(height: 16)
                if let selectedAction { Text(actionTitle(selectedAction)).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button {
                    guard let a = selectedAction else { return }
                    recording = nil; selectedBinding = nil; message = prefs.restoreBindings(for: a)
                } label: { Image(systemName: "arrow.counterclockwise") }
                    .disabled(selectedAction == nil).help("Restore selected action's defaults")
            }
            .buttonStyle(.borderless).padding(8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            Text("⌘, Settings · ⌘Q Quit · ⌘W Close · Esc Exit remain standard app commands outside cropping.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.top, 10)
    }

    private func keycap(_ action: ShortcutAction, index: Int, label: String) -> some View {
        let target = Recording(action: action, index: index)
        let rec = recording == target
        let sel = selectedBinding == target && selectedAction == action
        return Button { selectedAction = action; selectedBinding = target; recording = target; message = nil } label: {
            Text(rec ? "Press keys…" : label).font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(rec ? Color.accentColor : .primary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(rec ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(rec || sel ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: rec || sel ? 1.25 : 0.5))
        }.buttonStyle(.plain)
    }

    private func actionTitle(_ action: ShortcutAction) -> String {
        guard let i = action.presetIndex else { return action.title }
        return "Crop preset \(i + 1) (\(prefs.digitPresets.indices.contains(i) ? prefs.digitPresets[i].label : "not assigned"))"
    }

    private var selectedPresetIndex: Int? { selectedPreset.flatMap { prefs.cropPresets.firstIndex(of: $0) } }
    private func movePreset(_ d: Int) {
        guard let i = selectedPresetIndex, prefs.cropPresets.indices.contains(i + d) else { return }
        prefs.cropPresets.swapAt(i, i + d)
    }

    private func addRatio() {
        guard let w = Double(width), let h = Double(height), w.isFinite, h.isFinite, w > 0, h > 0, (w / h).isFinite, w / h > 0 else {
            message = "Enter positive numbers for both width and height."; return
        }
        let preset = CropAspectRatio.custom(width: w, height: h)
        guard !prefs.cropPresets.contains(preset) else { message = "That ratio is already in the list."; return }
        prefs.cropPresets.append(preset); width = ""; height = ""; message = nil
    }
}
