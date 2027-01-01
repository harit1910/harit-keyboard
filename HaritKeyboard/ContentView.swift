import SwiftUI
import UIKit

struct ContentView: View {
    // @State + Shared.themeValue (newest of shared/local) so a
    // theme change in the keyboard gear shows here too;
    // @AppStorage read only the shared suite.
    @State private var theme: String = Shared.themeValue
    // Written through Shared.setBool (shared suite + timestamp) so the
    // keyboard extension picks changes up even if the signer rewrote
    // the App Group ID. @AppStorage alone was not reaching it.
    @State private var autoCorrect: Bool = Shared.autoCorrectEnabled
    @State private var haptics: Bool = Shared.hapticsEnabled
    @State private var keySound: Bool = Shared.keySoundEnabled

    @State private var gujaratiEnabled: Bool =
        Shared.isLanguageEnabled(.gujarati)
    @State private var hindiEnabled: Bool =
        Shared.isLanguageEnabled(.hindi)
    @State private var copiedID: UUID?

    @State private var items: [ClipboardItem] = []
    @State private var newClip: String = ""

    var body: some View {
        TabView {
            setupTab
                .tabItem { Label("Setup", systemImage: "keyboard") }
            clipboardTab
                .tabItem { Label("Clipboard", systemImage: "doc.on.clipboard") }
            settingsTab
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .onAppear { items = ClipboardStore.load() }
    }

    // MARK: - Setup

    private var setupTab: some View {
        NavigationStack {
            List {
                Section("Enable the keyboard") {
                    step(1, "Open iPhone Settings → General → Keyboard → Keyboards")
                    step(2, "Tap Add New Keyboard… and choose Harit Keyboard")
                    step(3, "Tap Harit Keyboard in the list and turn ON Allow Full Access (needed for clipboard history)")
                    step(4, "In any app, long-press the globe key and select Harit Keyboard")
                }
                Section("Features") {
                    Label("Number row always visible", systemImage: "number")
                    Label("Spell-check bar — corrections only, no next-word guessing", systemImage: "textformat.abc")
                    Label("Clipboard button shows your last 20 copies", systemImage: "doc.on.clipboard")
                    Label("Emoji panel with Search Emoji, symbols page, long-press for symbols and skin tones", systemImage: "face.smiling")
                }
                Section {
                    Button("Open iPhone Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
            }
            .navigationTitle("Harit Keyboard")
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.headline)
                .frame(width: 26, height: 26)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            Text(text)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Clipboard

    private var clipboardTab: some View {
        NavigationStack {
            List {
                Section("Add a clip") {
                    HStack {
                        TextField("Type or paste text…", text: $newClip)
                        Button("Save") {
                            items = ClipboardStore.add(newClip)
                            newClip = ""
                        }
                        .disabled(newClip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Section("Last \(ClipboardStore.maxItems) copies") {
                    if items.isEmpty {
                        Text("Nothing copied yet. Copy text in any app, then open the keyboard clipboard panel — it will appear here and there.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(items) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.text).lineLimit(2)
                                Text(item.date, style: .relative)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if copiedID == item.id {
                                Label("Copied", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                            if item.pinned {
                                Image(systemName: "pin.fill").foregroundStyle(.orange)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            UIPasteboard.general.string = item.text
                            copiedID = item.id
                            let id = item.id
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 1.5) {
                                if copiedID == id { copiedID = nil }
                            }
                        }
                        .swipeActions(edge: .leading) {
                            Button(item.pinned ? "Unpin" : "Pin") {
                                items = ClipboardStore.togglePin(id: item.id)
                            }
                            .tint(.orange)
                        }
                    }
                    .onDelete { offsets in
                        // Collect ids first: deleting by offset
                        // while items shrinks shifts later
                        // offsets and can index out of bounds.
                        let ids = offsets.map { items[$0].id }
                        for id in ids {
                            items = ClipboardStore.delete(id: id)
                        }
                    }
                }
            }
            .navigationTitle("Clipboard")
            .onAppear { items = ClipboardStore.load() }
        }
    }

    // MARK: - Settings

    private var settingsTab: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Theme", selection: $theme) {
                        // (onChange below stamps the choice so the
                        // keyboard gear theme and this picker agree
                        // on which is newer.)
                        Text("Auto (system)").tag("auto")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .onChange(of: theme) {
                        if $0 != Shared.themeValue {
                            Shared.setTheme($0)
                        }
                    }
                }
                Section("Languages") {
                    Label("English (always on)", systemImage: "checkmark.circle.fill")
                    Toggle("ગુજરાતી (Gujarati)", isOn: $gujaratiEnabled)
                        .onChange(of: gujaratiEnabled) {
                            if $0 != Shared.isLanguageEnabled(.gujarati) {
                                Shared.setBool($0, forKey:
                                    KeyboardLanguage.gujarati.settingsKey)
                            }
                        }
                    Toggle("हिन्दी (Hindi)", isOn: $hindiEnabled)
                        .onChange(of: hindiEnabled) {
                            if $0 != Shared.isLanguageEnabled(.hindi) {
                                Shared.setBool($0, forKey:
                                    KeyboardLanguage.hindi.settingsKey)
                            }
                        }
                    Text("Tap the EN / ગુ / हि key on the keyboard to switch language. Long-press it to pick from a list. Spell check works for English; Gujarati/Hindi use it only if iOS supports checking that language.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Typing") {
                    // Guard: onAppear re-assigning the stored value
                    // must not write it back with a fresh timestamp,
                    // which could override a newer gear toggle.
                    Toggle("Auto spell change after space", isOn: $autoCorrect)
                        .onChange(of: autoCorrect) {
                            if $0 != Shared.autoCorrectEnabled {
                                Shared.setBool($0, forKey: Shared.Key.autoCorrect)
                            }
                        }
                    Toggle("Haptic touch", isOn: $haptics)
                        .onChange(of: haptics) {
                            if $0 != Shared.hapticsEnabled {
                                Shared.setBool($0, forKey: Shared.Key.haptics)
                            }
                        }
                    Toggle("Key click sound", isOn: $keySound)
                        .onChange(of: keySound) {
                            if $0 != Shared.keySoundEnabled {
                                Shared.setBool($0, forKey: Shared.Key.keySound)
                            }
                        }
                }
                Section {
                    Text(Shared.appGroupAvailable
                        ? "Settings are shared with the keyboard. You can also change them inside the keyboard with the gear button."
                        : "This install's signer removed the shared App Group, so app settings cannot reach the keyboard. Change theme, languages, auto-correct and haptics inside the keyboard instead: tap the gear button at the top-right of the keyboard.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                theme = Shared.themeValue
                gujaratiEnabled = Shared.isLanguageEnabled(.gujarati)
                hindiEnabled = Shared.isLanguageEnabled(.hindi)
                autoCorrect = Shared.autoCorrectEnabled
                haptics = Shared.hapticsEnabled
                keySound = Shared.keySoundEnabled
            }
        }
    }
}
