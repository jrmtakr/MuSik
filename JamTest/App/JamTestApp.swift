import SwiftUI

@main
struct JamTestApp: App {
    @StateObject private var room = JamRoom.shared

    var body: some Scene {
        WindowGroup {
            HomeScreen()
                .environmentObject(room)
                .preferredColorScheme(.dark)
                .tint(.green)
                .onOpenURL { room.open($0) }
        }
    }
}
