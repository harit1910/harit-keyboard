import Foundation

/// Constants shared between the main app and the keyboard extension.
enum Shared {
    static let appGroup = "group.com.harit.keyboard"

    /// App Group defaults when the entitlement survives signing;
    /// falls back to the process's own defaults so nothing crashes
    /// if a sideload signer strips the App Group.
    static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroup) ?? .standard
    }

    enum Key {
        static let clipboardItems = "clipboard.items.v1"
        static let recentEmojis = "keyboard.recentEmojis"
        static let lastPasteboardChangeCount = "clipboard.lastChangeCount"
        static let theme = "settings.theme"               // auto | light | dark
        static let autoCorrect = "settings.autoCorrect"
        static let haptics = "settings.haptics"
        static let keySound = "settings.keySound"
    }

    static func registerDefaults() {
        defaults.register(defaults: [
            Key.theme: "auto",
            Key.autoCorrect: true,
            Key.haptics: true,
            Key.keySound: false
        ])
    }
}

struct ClipboardItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var text: String
    var date: Date = Date()
    var pinned: Bool = false
}

/// Last-20 clipboard history, stored in the App Group container.
enum ClipboardStore {
    static let maxItems = 20

    static func load() -> [ClipboardItem] {
        guard let data = Shared.defaults.data(forKey: Shared.Key.clipboardItems),
              let items = try? JSONDecoder().decode([ClipboardItem].self, from: data)
        else { return [] }
        return items
    }

    static func save(_ items: [ClipboardItem]) {
        if let data = try? JSONEncoder().encode(items) {
            Shared.defaults.set(data, forKey: Shared.Key.clipboardItems)
        }
    }

    /// Adds text to the front. Duplicates move to the front instead of
    /// repeating. Pinned items are kept when trimming to the last 20.
    @discardableResult
    static func add(_ rawText: String) -> [ClipboardItem] {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return load() }
        var items = load()
        let wasPinned = items.first(where: { $0.text == text })?.pinned ?? false
        items.removeAll { $0.text == text }
        items.insert(ClipboardItem(text: text, pinned: wasPinned), at: 0)
        while items.count > maxItems {
            if let idx = items.lastIndex(where: { !$0.pinned }) {
                items.remove(at: idx)
            } else {
                items.removeLast()
            }
        }
        save(items)
        return items
    }

    static func delete(id: UUID) -> [ClipboardItem] {
        var items = load()
        items.removeAll { $0.id == id }
        save(items)
        return items
    }

    static func togglePin(id: UUID) -> [ClipboardItem] {
        var items = load()
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].pinned.toggle()
        }
        // Pinned first, then newest first.
        items.sort {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.date > $1.date
        }
        save(items)
        return items
    }
}

enum KeyboardLanguage: String, CaseIterable {
    case english = "en"
    case gujarati = "gu"
    case hindi = "hi"

    var shortLabel: String {
        switch self {
        case .english: return "EN"
        case .gujarati: return "ગુ"
        case .hindi: return "हि"
        }
    }
    var displayName: String {
        switch self {
        case .english: return "English"
        case .gujarati: return "ગુજરાતી (Gujarati)"
        case .hindi: return "हिन्दी (Hindi)"
        }
    }
    /// UITextChecker language identifier, if iOS supports it.
    var checkerLanguage: String? {
        switch self {
        case .english: return "en_US"
        case .gujarati: return "gu_IN"
        case .hindi: return "hi_IN"
        }
    }
    var settingsKey: String { "settings.language.\(rawValue).enabled" }
}

extension Shared {
    static var selectedLanguage: KeyboardLanguage {
        get {
            KeyboardLanguage(rawValue: defaults.string(forKey: "settings.language.selected") ?? "en") ?? .english
        }
        set { defaults.set(newValue.rawValue, forKey: "settings.language.selected") }
    }
    static func isLanguageEnabled(_ language: KeyboardLanguage) -> Bool {
        if language == .english { return true }
        return defaults.object(forKey: language.settingsKey) as? Bool ?? true
    }
    static var enabledLanguages: [KeyboardLanguage] {
        KeyboardLanguage.allCases.filter { isLanguageEnabled($0) }
    }
}
