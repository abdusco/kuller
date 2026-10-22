import AppKit

/// Thin wrapper around a local NSEvent key monitor, scoped to this
/// process's own events (no accessibility permission needed). SwiftUI's
/// `.onKeyPress`/`.keyboardShortcut` modifiers are workable but flaky for
/// letter keys without modifiers plus separate Cmd-combos in the same view,
/// so views install/remove one of these in onAppear/onDisappear instead.
final class KeyMonitor {
    private var monitor: Any?
    private let handler: (NSEvent) -> Bool
    private let keyUpHandler: ((NSEvent) -> Bool)?

    /// `handler` returns true if it consumed the event (stops propagation).
    /// `keyUpHandler` is only used for keys whose press/hold state matters
    /// (currently Space in the crop view); key-up events are otherwise left
    /// alone so they can't re-trigger a shortcut.
    init(handler: @escaping (NSEvent) -> Bool,
         keyUpHandler: ((NSEvent) -> Bool)? = nil) {
        self.handler = handler
        self.keyUpHandler = keyUpHandler
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self = self else { return event }
            // Settings owns its input, including shortcut recording. Also
            // leave the Settings menu command available during cropping.
            if NSApp.keyWindow === SettingsWindowController.shared.window
                || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == ",") {
                return event
            }
            // Let AppKit deliver keys to modal UI, especially Escape to the
            // exit-confirmation sheet's Cancel button. Otherwise the local
            // shortcut handler could interpret that key as another exit.
            if NSApp.modalWindow != nil || ExitConfirmationController.shared.isPresenting {
                return event
            }
            if event.type == .keyUp {
                if self.keyUpHandler?(event) == true {
                    return nil
                }
                return event
            }
            if self.handler(event) {
                return nil
            }
            return event
        }
    }

    func stop() {
        if let monitor = monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        stop()
    }
}
