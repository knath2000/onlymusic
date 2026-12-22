import SwiftUI

@main
struct OnlymusicApp: App {
    init() {
        // The audio session must be configured before playback starts so WebKit can
        // keep media audio alive when the app is backgrounded (docs/ARCHITECTURE.md §7).
        PlaybackAudioSession.configure()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
