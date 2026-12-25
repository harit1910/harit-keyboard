import SwiftUI
import UIKit

struct ContentView: View {
    @AppStorage(Shared.Key.theme, store: UserDefaults(suiteName: Shared.appGroup))
    private var theme: String = "auto"
    @AppStorage(Shared.Key.autoCorrect, store: UserDefaults(suiteName: Shared.appGroup))
    private var autoCorrect: Bool = true
    @AppStorage(Shared.Key.haptics, store: UserDefaults(suiteName: Shared.appGroup))
    private var haptics: Bool = true
    @AppStorage(Shared.Key.keySound, store: UserDefaults(suiteName: Shared.appGroup))
    private var keySound: Bool = false

    @AppStorage("settings.language.gu.enabled", store: UserDefaults(suiteName: Shared.appGroup))
    private var gujaratiEnabled: Bool = true
    @AppStorage("settings.language.hi.enabled", store: UserDefaults(suiteName: Shared.appGroup))
    private var hindiEnabled: Bool = true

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
                    Label("Emoji panel, symbols page, long-press for symbols", systemImage: "face.smiling")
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
                        .disabled(newClip.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Section("Last \(ClipboardStore.maxItems) copies") {
                    if items.isEmpty {
                        Text("Nothing copied yet. Copy text in any app, then open the keyboard — it will appear here and in the keyboard's clipboard panel.")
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
                            if item.pinned {
                                Image(systemName: "pin.fill").foregroundStyle(.orange)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            UIPasteboard.general.string = item.text
                        }
                        .swipeActions(edge: .leading) {
                            Button(item.pinned ? "Unpin" : "Pin") {
                                items = ClipboardStore.togglePin(id: item.id)
                            }
                            .tint(.orange)
                        }
                    }
                    .onDelete { offsets in
                        for offset in offsets {
                            items = ClipboardStore.delete(id: items[offset].id)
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
                        Text("Auto (system)").tag("auto")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                }
                Section("Languages") {
                    Label("English (always on)", systemImage: "checkmark.circle.fill")
                    Toggle("ગુજરાતી (Gujarati)", isOn: $gujaratiEnabled)
                    Toggle("हिन्दी (Hindi)", isOn: $hindiEnabled)
                    Text("Tap the EN / ગુ / हि key on the keyboard to switch language. Long-press it to pick from a list. Spell check works for English; Gujarati/Hindi use it only if iOS supports checking that language.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Typing") {
                    Toggle("Auto-correct on space", isOn: $autoCorrect)
                    Toggle("Haptic feedback", isOn: $haptics)
                    Toggle("Key click sound", isOn: $keySound)
                }
                Section {
                    Text("Settings are shared with the keyboard through the App Group. If a change does not apply, close and reopen the keyboard.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }
}
