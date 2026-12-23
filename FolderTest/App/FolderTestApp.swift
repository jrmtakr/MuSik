import BackgroundTasks
import SwiftUI

@main
struct FolderTestApp: App {
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    init() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: AppModel.refreshTask, using: .main) { task in
            let work = Task { @MainActor in
                AppModel.shared.planRefresh()
                await AppModel.shared.woken(.background)
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    var body: some Scene {
        WindowGroup {
            MainScreen()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(.orange)
                .onOpenURL { model.open($0) }
        }
        .onChange(of: phase, initial: true) { _, new in
            if new == .active { model.opened() }
            if new == .background { model.closed() }
        }
    }
}
