import AppKit
import Quartz
import SwiftUI

enum CLIError: Error, CustomStringConvertible {
    case message(String)
    var description: String { switch self { case .message(let t): return t } }
}

struct CLIResult {
    let images: [ImageItem]
    let outputJSON: Bool
}

enum CLI {
    static let version = kullerVersion
    static let usage = """
    Usage: kuller [--help] [--version] [--json] <path> [path ...]

    Cull and pick images from one or more files or folders.
    Folders are scanned recursively for image files
    (jpg, jpeg, png, tiff, tif, gif, bmp, webp).

    Options:
      -h, --help              Show this help message and exit
      --version               Show version information and exit
      --json                  Print a JSON summary of picks, rejects, and status on exit

    Exit codes:
      0                       Culling completed (review screen reached)
      1                       Error (invalid arguments or no images found)
      2                       Exited before reaching the review screen

    Keyboard shortcuts (in app):
      p          Pick the current image and advance
      x          Reject the current image and advance
      j / k      Next / previous image, without deciding
      <- / ->    Same as j / k
      Cmd+Return Submit now (undecided images become rejects)
      Esc/Cmd+W  Exit (confirms if images are still undecided)
      Cmd+Q      Quit immediately

    Review screen:
      p / x      Move the selected images to Picks / Rejects
      Space      Preview the selected images with Quick Look
      Cmd+A      Select all in the focused column
      Cmd+C      Copy the selected images as files
    """

    static func run(arguments: [String]) -> CLIResult? {
        var outputJSON = false
        var paths: [String] = []
        var parsingFlags = true
        for arg in arguments {
            if parsingFlags {
                switch arg {
                case "-h", "--help": print(usage); exit(0)
                case "--version": print("kuller \(version)"); exit(0)
                case "--json": outputJSON = true; continue
                case "--": parsingFlags = false; continue
                default:
                    if arg.hasPrefix("-") { fail("error: unknown option: \(arg)\n\n\(usage)\n") }
                }
            }
            paths.append(arg)
        }
        if paths.isEmpty { fail(usage + "\n\nerror: no paths given\n") }
        do {
            let images = try ImageDiscovery.resolveImages(fromArguments: paths)
            if images.isEmpty { fail("error: no images found\n") }
            return CLIResult(images: images, outputJSON: outputJSON)
        } catch { fail("error: \(error)\n") }
    }

    private static func fail(_ msg: String) -> Never { FileHandle.standardError.write(Data(msg.utf8)); exit(1) }
}

func chooseLaunchImages() -> [ImageItem]? {
    let p = NSOpenPanel()
    p.title = "Choose Images to Cull"; p.prompt = "Cull"
    p.canChooseFiles = true; p.canChooseDirectories = true; p.allowsMultipleSelection = true
    NSApp.activate(ignoringOtherApps: true)
    while p.runModal() == .OK {
        do {
            let imgs = try ImageDiscovery.resolveImages(fromArguments: p.urls.map(\.path))
            if !imgs.isEmpty { return imgs }
            throw CLIError.message("No supported images were found in the selection.")
        } catch {
            let a = NSAlert(); a.messageText = "Couldn’t Open Images"; a.informativeText = String(describing: error); a.runModal()
        }
    }
    return nil
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState?
    var outputJSON = false

    @objc func closeWindow(_ sender: Any?) { NSApp.keyWindow?.performClose(sender) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        guard let appState else { return }
        if outputJSON, let data = appState.jsonSummaryData() {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            fflush(stdout)
        }
        let code = appState.exitCode
        if code != 0 { exit(code) }
    }
}

final class CanvasWindowDelegate: NSObject, NSWindowDelegate {
    let appState: AppState
    let reviewMinSize: NSSize
    init(appState: AppState, reviewMinSize: NSSize) { self.appState = appState; self.reviewMinSize = reviewMinSize }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        ExitConfirmationController.shared.requestExit(appState: appState, parentWindow: sender); return false
    }
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        appState.phase == .review ? NSSize(width: max(size.width, reviewMinSize.width), height: max(size.height, reviewMinSize.height)) : size
    }
}

func installMainMenu(appName: String = "kuller") {
    let main = NSMenu()
    func submenu(_ title: String, _ build: (NSMenu) -> Void) {
        let item = NSMenuItem(); let m = NSMenu(title: title); build(m); item.submenu = m; main.addItem(item)
    }
    submenu(appName) { m in
        let s = m.addItem(withTitle: "Settings…", action: #selector(SettingsWindowController.openSettings(_:)), keyEquivalent: ",")
        s.target = SettingsWindowController.shared
        m.addItem(.separator())
        m.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let ho = m.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        ho.keyEquivalentModifierMask = [.command, .option]
        m.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }
    submenu("Edit") { m in
        m.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        m.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    }
    submenu("Window") { m in
        let c = m.addItem(withTitle: "Close Window", action: #selector(AppDelegate.closeWindow(_:)), keyEquivalent: "w")
        c.target = NSApp.delegate
    }
    NSApp.mainMenu = main
}

final class KeyMonitor {
    private var monitor: Any?
    private let handler: (NSEvent) -> Bool
    private let keyUpHandler: ((NSEvent) -> Bool)?

    init(handler: @escaping (NSEvent) -> Bool, keyUpHandler: ((NSEvent) -> Bool)? = nil) {
        self.handler = handler; self.keyUpHandler = keyUpHandler
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] e in
            guard let self else { return e }
            if NSApp.keyWindow === SettingsWindowController.shared.window
                || (e.modifierFlags.contains(.command) && e.charactersIgnoringModifiers == ",") { return e }
            if NSApp.modalWindow != nil || ExitConfirmationController.shared.isPresenting { return e }
            if e.type == .keyUp { return self.keyUpHandler?(e) == true ? nil : e }
            return self.handler(e) ? nil : e
        }
    }

    func stop() { if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil } }
    deinit { stop() }
}

func handleGlobalShortcuts(_ event: NSEvent, appState: AppState) -> Bool {
    if ExitConfirmationController.shared.isPresenting { return true }
    let mods = event.modifierFlags, ch = event.charactersIgnoringModifiers?.lowercased()
    if mods.contains(.command), ch == "q" { NSApp.terminate(nil); return true }
    if (mods.contains(.command) && ch == "w") || event.keyCode == 53 {
        let win = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible)
        ExitConfirmationController.shared.requestExit(appState: appState, parentWindow: win)
        return true
    }
    return false
}

final class ExitConfirmationController {
    static let shared = ExitConfirmationController()
    private(set) var isPresenting = false
    private init() {}

    func requestExit(appState: AppState, parentWindow: NSWindow?) {
        guard !isPresenting else { return }
        guard let alert = confirmationAlert(for: appState) else { NSApp.terminate(nil); return }
        guard let parentWindow else { return }
        isPresenting = true
        alert.beginSheetModal(for: parentWindow) { [weak self] r in
            self?.isPresenting = false
            if r == .alertFirstButtonReturn { NSApp.terminate(nil) }
        }
    }

    private func confirmationAlert(for appState: AppState) -> NSAlert? {
        let a = NSAlert(); a.alertStyle = .warning
        switch appState.phase {
        case .culling:
            let pending = appState.items.count - appState.decisions.count
            guard !appState.decisions.isEmpty, pending > 0 else { return nil }
            a.messageText = "Quit with \(pending) image\(pending == 1 ? "" : "s") left to review?"
            a.informativeText = "Images you haven't picked or rejected yet will be left undecided."
        case .review:
            let p = appState.picks.count, r = appState.rejects.count
            a.messageText = "Quit and discard this sort?"
            a.informativeText = "\(p) pick\(p == 1 ? "" : "s"), \(r) reject\(r == 1 ? "" : "s")."
        }
        a.addButton(withTitle: "Quit"); a.addButton(withTitle: "Cancel")
        a.buttons.last?.keyEquivalent = "\u{1b}"
        return a
    }
}

final class HoverTrackingHostingView<Content: View>: NSHostingView<Content> {
    var onHoverChange: (Bool) -> Void = { _ in }
    var onMagnify: (CGFloat) -> Void = { _ in }
    var onResetSize: () -> Void = {}
    var allowsImagePanning: () -> Bool = { false }
    var onPan: (CGSize) -> Void = { _ in }
    var allowsWindowInteraction: () -> Bool = { true }
    private var lastPan: CGPoint?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }

    override func mouseEntered(with e: NSEvent) { onHoverChange(true) }
    override func mouseExited(with e: NSEvent) { onHoverChange(false) }

    override func mouseDown(with e: NSEvent) {
        guard allowsWindowInteraction() else { super.mouseDown(with: e); return }
        if e.clickCount == 2 { lastPan = nil; onResetSize(); return }
        if allowsImagePanning() { lastPan = e.locationInWindow; return }
        window?.performDrag(with: e)
    }

    override func mouseDragged(with e: NSEvent) {
        guard allowsWindowInteraction(), let prev = lastPan else { super.mouseDragged(with: e); return }
        let loc = e.locationInWindow
        onPan(CGSize(width: loc.x - prev.x, height: prev.y - loc.y))
        lastPan = loc
    }

    override func mouseUp(with e: NSEvent) {
        if lastPan != nil { lastPan = nil; return }
        super.mouseUp(with: e)
    }

    override func magnify(with e: NSEvent) {
        guard allowsWindowInteraction() else { super.magnify(with: e); return }
        onMagnify(e.magnification)
    }

    override func scrollWheel(with e: NSEvent) {
        guard allowsWindowInteraction(), allowsImagePanning() else { super.scrollWheel(with: e); return }
        onPan(CGSize(width: e.scrollingDeltaX, height: e.scrollingDeltaY))
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = QuickLookController.shared; panel.delegate = QuickLookController.shared
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }
}
