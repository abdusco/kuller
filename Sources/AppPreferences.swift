import AppKit
import Combine

enum ShortcutAction: String, CaseIterable, Codable {
    case pick, reject, next, previous, crop, info, submit
    case openImage, preview, copy, selectAll
    case confirmCrop, cancelCrop, nextRatio, previousRatio, freeRatio
    case ratio1, ratio2, ratio3, ratio4, ratio5, ratio6, ratio7, ratio8, ratio9

    static let ratioActions: [ShortcutAction] = [.ratio1, .ratio2, .ratio3, .ratio4, .ratio5, .ratio6, .ratio7, .ratio8, .ratio9]
    private static let ratioKeys: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
    var presetIndex: Int? { Self.ratioActions.firstIndex(of: self) }
    var title: String { Self.meta[self]?.0 ?? "Crop preset \(presetIndex! + 1)" }
    var contexts: Set<String> { Self.meta[self]?.1 ?? ["Crop"] }
    var defaults: [KeyShortcut] {
        Self.meta[self]?.2 ?? { let i = presetIndex!; return [.init(Self.ratioKeys[i], "\(i + 1)", .option)] }()
    }

    private static let meta: [ShortcutAction: (String, Set<String>, [KeyShortcut])] = [
        .pick: ("Pick / move to Picks", ["Culling", "Review"], [.init(35, "P")]),
        .reject: ("Reject / move to Rejects", ["Culling", "Review"], [.init(7, "X")]),
        .next: ("Next image", ["Culling"], [.init(38, "J"), .init(124, "→")]),
        .previous: ("Previous image", ["Culling"], [.init(40, "K"), .init(123, "←")]),
        .crop: ("Start crop", ["Culling"], [.init(8, "C")]),
        .info: ("Image information", ["Culling"], [.init(34, "I")]),
        .submit: ("Finish culling", ["Culling"], [.init(36, "↩", .command)]),
        .openImage: ("Open selected image", ["Review"], [.init(36, "↩"), .init(76, "⌤")]),
        .preview: ("Quick Look", ["Review"], [.init(49, "Space")]),
        .copy: ("Copy selected files", ["Review"], [.init(8, "C", .command)]),
        .selectAll: ("Select all", ["Review"], [.init(0, "A", .command)]),
        .confirmCrop: ("Confirm crop", ["Crop"], [.init(36, "↩"), .init(76, "⌤")]),
        .cancelCrop: ("Cancel crop", ["Crop"], [.init(53, "Esc")]),
        .nextRatio: ("Next crop preset", ["Crop"], [.init(24, "+", .option)]),
        .previousRatio: ("Previous crop preset", ["Crop"], [.init(27, "−", .option)]),
        .freeRatio: ("Free crop", ["Crop"], [.init(29, "0", .option)]),
    ]
}

struct KeyShortcut: Codable, Equatable {
    let keyCode: UInt16
    let key: String
    let modifiers: UInt
    static let modifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let names: [UInt16: String] = [
        36: "↩", 76: "⌤", 53: "Esc", 49: "Space", 123: "←", 124: "→", 125: "↓", 126: "↑", 51: "⌫", 117: "⌦", 48: "Tab",
    ]

    init(_ keyCode: UInt16, _ key: String, _ flags: NSEvent.ModifierFlags = []) {
        self.keyCode = keyCode; self.key = key; modifiers = flags.intersection(Self.modifierMask).rawValue
    }
    init(event: NSEvent) {
        self.init(event.keyCode, Self.names[event.keyCode] ?? event.charactersIgnoringModifiers?.uppercased() ?? "Key \(event.keyCode)", event.modifierFlags)
    }
    var label: String {
        let f = NSEvent.ModifierFlags(rawValue: modifiers)
        return (f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) ? "⇧" : "") + (f.contains(.command) ? "⌘" : "") + key
    }
    func matches(_ e: NSEvent) -> Bool { keyCode == e.keyCode && modifiers == e.modifierFlags.intersection(Self.modifierMask).rawValue }
    func sameKey(as o: KeyShortcut) -> Bool { keyCode == o.keyCode && modifiers == o.modifiers }
}

final class AppPreferences: ObservableObject {
    static let shared = AppPreferences()
    private let defaults: UserDefaults
    @Published var cropPresets: [CropAspectRatio] { didSet { save(cropPresets, key: "cropPresets") } }
    @Published var shortcuts: [String: [KeyShortcut]] { didSet { save(shortcuts, key: "shortcuts") } }

    init(defaults: UserDefaults = AppIdentity.preferences) {
        self.defaults = defaults
        let saved = defaults.data(forKey: "cropPresets").flatMap { try? JSONDecoder().decode([CropAspectRatio].self, from: $0) }
        var presets: [CropAspectRatio] = []
        for p in saved ?? CropAspectRatio.allCases where (p == .original || p == .free || (p.ratio?.isFinite == true && p.ratio! > 0)) && !presets.contains(p) {
            presets.append(p)
        }
        if !presets.contains(.original) { presets.insert(.original, at: 0) }
        if !presets.contains(.free) { presets.append(.free) }
        cropPresets = presets
        shortcuts = defaults.data(forKey: "shortcuts").flatMap { try? JSONDecoder().decode([String: [KeyShortcut]].self, from: $0) } ?? [:]
    }

    var digitPresets: [CropAspectRatio] { Array(cropPresets.filter { $0 != .free }.prefix(9)) }
    func bindings(for action: ShortcutAction) -> [KeyShortcut] { shortcuts[action.rawValue] ?? action.defaults }
    func matches(_ action: ShortcutAction, _ event: NSEvent) -> Bool { bindings(for: action).contains { $0.matches(event) } }
    func hint(_ action: ShortcutAction) -> String { bindings(for: action).map(\.label).joined(separator: " / ") }

    func assign(_ shortcut: KeyShortcut, to action: ShortcutAction, index: Int) -> String? {
        let reserved = [KeyShortcut(43, ",", .command), KeyShortcut(12, "Q", .command), KeyShortcut(13, "W", .command),
                        KeyShortcut(4, "H", .command), KeyShortcut(4, "H", [.command, .option])]
        if reserved.contains(where: { $0.sameKey(as: shortcut) }) || (shortcut.keyCode == 53 && action.contexts != ["Crop"]) {
            return "That shortcut is reserved for macOS window or app commands."
        }
        for other in ShortcutAction.allCases where !other.contexts.isDisjoint(with: action.contexts) {
            for (i, b) in bindings(for: other).enumerated() where !(other == action && i == index) && b.sameKey(as: shortcut) {
                return "Already used by \(other.title). Clear that binding first."
            }
        }
        var list = bindings(for: action)
        if list.indices.contains(index) { list[index] = shortcut } else { list.append(shortcut) }
        shortcuts[action.rawValue] = list
        return nil
    }

    func removeBinding(_ action: ShortcutAction, index: Int) {
        var list = bindings(for: action)
        guard list.indices.contains(index) else { return }
        list.remove(at: index); shortcuts[action.rawValue] = list
    }

    func reset() { cropPresets = CropAspectRatio.allCases; shortcuts = [:] }

    func restoreBindings(for action: ShortcutAction) -> String? {
        for other in ShortcutAction.allCases where other != action && !other.contexts.isDisjoint(with: action.contexts) {
            if action.defaults.contains(where: { c in bindings(for: other).contains { $0.sameKey(as: c) } }) {
                return "A default shortcut is already used by \(other.title). Clear that binding first."
            }
        }
        shortcuts.removeValue(forKey: action.rawValue)
        return nil
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
