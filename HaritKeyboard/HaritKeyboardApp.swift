import SwiftUI

@main
struct HaritKeyboardApp: App {
    init() {
        Shared.registerDefaults()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
