import Foundation

/// Constants shared between the main app and the keyboard extension.
enum Shared {
    static let appGroup = "group.com.harit.keyboard"

    /// Sideload signers (SideStore/AltStore with a free Apple ID) often
    /// REWRITE bundle IDs and App Group IDs (appending the team ID), so
    /// the hardcoded group may not exist on the installed app. Writing to
    /// a suite the process is not entitled to silently goes nowhere the
    /// other process can see — that is why app Settings toggles did not
    /// reach the keyboard. So: probe candidate group IDs derived from the
    /// (possibly rewritten) bundle ID and use the first one iOS actually
    /// gives us a container for.
    // Computed once per process: bundle ID and entitlements
    // cannot change while running, and probing containerURL on
    // every access put file-system work on keyboard open, every
    // emoji tap, and every panel build.
    static let resolvedAppGroup: String? = {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.harit.keyboard"
        let base = bundleID.hasSuffix(".extension")
            ? String(bundleID.dropLast(".extension".count)) : bundleID
        var candidates = [appGroup, "group." + base]
        // Signer may append the team ID to the group instead of the bundle.
        candidates.append(appGroup + "." + (base.split(separator: ".").last.map(String.init) ?? ""))
        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate).inserted {
            if FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: candidate) != nil {
                return candidate
            }
        }
        return nil
    }()

    static var appGroupAvailable: Bool { resolvedAppGroup != nil }

    /// App Group defaults when the entitlement survives signing;
    /// falls back to the process's own defaults so nothing crashes
    /// if a sideload signer strips the App Group.
    static let defaults: UserDefaults = {
        if let group = resolvedAppGroup,
           let suite = UserDefaults(suiteName: group) {
            return suite
        }
        return .standard
    }()

    // MARK: Settings (fresh read, newest write wins)
    //
    // Every setting is written to BOTH the shared suite and this
    // process's standard defaults, with a timestamp. Reading picks the
    // newest of the two. If the App Group works, app and keyboard see
    // each other's changes. If the signer broke the App Group, the
    // keyboard's own in-keyboard settings (gear button) still work,
    // because the extension reads its local copy.

    static func setBool(_ value: Bool, forKey key: String) {
        let now = Date().timeIntervalSince1970
        for store in [defaults, UserDefaults.standard] {
            store.set(value, forKey: key)
            store.set(now, forKey: key + ".changedAt")
            store.synchronize()
        }
    }

    static func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        var best: (value: Bool, at: Double)?
        for store in [defaults, UserDefaults.standard] {
            guard let value = store.object(forKey: key) as? Bool else { continue }
            let at = store.double(forKey: key + ".changedAt")
            if best == nil || at >= best!.at { best = (value, at) }
        }
        return best?.value ?? defaultValue
    }

    /// Theme written to both stores with a timestamp, like the
    /// bool settings, so the in-keyboard gear theme survives a
    /// stripped App Group. The main-app picker writes only the
    /// shared suite (no timestamp); a timestamped gear choice
    /// newer than that wins, otherwise the suite value is used.
    static var themeValue: String {
        var best: (value: String, at: Double)?
        for store in [defaults, UserDefaults.standard] {
            guard let value = store.string(forKey: Key.theme) else { continue }
            let at = store.double(forKey: Key.theme + ".changedAt")
            if best == nil || at >= best!.at { best = (value, at) }
        }
        return best?.value ?? "auto"
    }
    static func setTheme(_ value: String) {
        let now = Date().timeIntervalSince1970
        for store in [defaults, UserDefaults.standard] {
            store.set(value, forKey: Key.theme)
            store.set(now, forKey: Key.theme + ".changedAt")
            store.synchronize()
        }
    }

    static var autoCorrectEnabled: Bool { bool(forKey: Key.autoCorrect, default: false) }
    static var hapticsEnabled: Bool { bool(forKey: Key.haptics, default: false) }
    static var keySoundEnabled: Bool { bool(forKey: Key.keySound, default: false) }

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
        // Haptics and auto-correct are OFF by default (user request).
        // Sideloadly strips the App Group, so main-app toggles may never
        // reach the keyboard; the keyboard must start OFF on its own and
        // only turn ON from the in-keyboard gear settings.
        defaults.register(defaults: [
            Key.theme: "auto",
            Key.autoCorrect: false,
            Key.haptics: false,
            Key.keySound: false
        ])
        UserDefaults.standard.register(defaults: [
            Key.autoCorrect: false,
            Key.haptics: false,
            Key.keySound: false
        ])
        // One-time migration for existing installs: older builds
        // defaulted these ON, so force them OFF once. The flag is
        // per-process (app and extension have separate standard
        // defaults), so whichever process runs second would
        // otherwise override a gear toggle the user already set,
        // with a fresh timestamp winning the newest-wins read.
        // Only force OFF a key that has never been explicitly set.
        let migrationKey = "settings.defaultsOffMigration.v1"
        if !UserDefaults.standard.bool(forKey: migrationKey) {
            for key in [Key.autoCorrect, Key.haptics] {
                let everSet = [defaults, UserDefaults.standard].contains {
                    $0.double(forKey: key + ".changedAt") != 0
                }
                if !everSet { setBool(false, forKey: key) }
            }
            UserDefaults.standard.set(true, forKey: migrationKey)
        }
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
        // Cap stored length: a huge copy in defaults bloats every
        // load/save and the panel rebuild.
        let text = String(rawText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(20000))
        guard !text.isEmpty else { return load() }
        var items = load()
        let wasPinned = items.first(where: { $0.text == text })?.pinned ?? false
        items.removeAll { $0.text == text }
        items.insert(ClipboardItem(text: text, pinned: wasPinned), at: 0)
        while items.count > maxItems {
            if let idx = items.lastIndex(where: { !$0.pinned }) {
                items.remove(at: idx)
            } else {
                // All pinned: pinned means keep, even past 20.
                break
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
        // Newest-wins across shared + local, like the bool
        // settings, so the in-keyboard gear toggle works even
        // when the signer strips the App Group. Values written
        // by older @AppStorage toggles have no timestamp (0)
        // and still count.
        return bool(forKey: language.settingsKey, default: true)
    }
    static var enabledLanguages: [KeyboardLanguage] {
        KeyboardLanguage.allCases.filter { isLanguageEnabled($0) }
    }
}
