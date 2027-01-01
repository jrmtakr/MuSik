import CoreSpotlight
import Network
import Photos
import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

extension Notification.Name {
    static let dismissPresentedSheetsForDeepLink = Notification.Name("musejrm.dismissPresentedSheetsForDeepLink")
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        let isBackgroundLaunch = (application.applicationState == .background)
        if !isBackgroundLaunch {
            MainThreadHangWatchdog.shared.start()
        }
        SpeechModelBackgroundDownloader.shared.reconnect()
        SystemActionRouter.registerHomeQuickActions()
        PlaylistImportManager.shared.registerBackgroundTasks()
        // Lets Siri recognise playlist and song names in "JRM".
        MusicPlayerShortcuts.updateAppShortcutParameters()
        BackgroundWorkCoordinator.shared.registerBackgroundTasks()
        BackgroundWorkCoordinator.shared.startObserving()
        TrendingArtistsService.shared.registerBackgroundRefresh()
        LyricsBackgroundPreprocessor.shared.register()
        if !isBackgroundLaunch {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                MediaManager.shared.runAutoStorageCleanupIfNeeded()
            }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == PlaylistImportManager.backgroundSessionIdentifier {
            PlaylistImportManager.shared.handleBackgroundSessionEvents(completionHandler: completionHandler)
        } else if identifier == WebMediaDownloader.hlsBackgroundSessionIdentifier {
            WebMediaDownloader.shared.handleBackgroundHLSEvents(completionHandler: completionHandler)
        } else if identifier == SpeechModelBackgroundDownloader.sessionIdentifier {
            SpeechModelBackgroundDownloader.shared.backgroundEventsCompletionHandler = completionHandler
            SpeechModelBackgroundDownloader.shared.reconnect()
        } else {
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.notification.request.content.userInfo["wrappedDeepLink"] != nil {
            Task { @MainActor in
                ListeningWrappedService.shared.pendingOpenWrappedSheet = true
            }
        }
        completionHandler()
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let shortcutItem = options.shortcutItem,
           let type = HomeQuickActionType(rawValue: shortcutItem.type) {
            Task { @MainActor in
                SystemActionRouter.shared.pendingQuickActionType = type
            }
        }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = QuickActionSceneDelegate.self
        return config
    }
}

final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        if let type = HomeQuickActionType(rawValue: shortcutItem.type) {
            Task { @MainActor in
                SystemActionRouter.shared.pendingQuickActionType = type
            }
            completionHandler(true)
        } else {
            completionHandler(false)
        }
    }
}

@main
struct MusicPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG
    // First, so the test library is there before the services below load it.
    private let testData: Void = LaunchTestData.applyIfAsked()
    #endif
    @State private var mediaManager = MediaManager.shared
    @State private var wifiServer = WiFiTransferServer()
    @State private var sleepTimer = SleepTimerManager.shared
    @State private var settings = AppSettings()
    @State private var browserStore = BrowserStore()
    @State private var playlistImportManager = PlaylistImportManager.shared
    @State private var downloader = WebMediaDownloader.shared
    @State private var groupService = GroupPlaylistService.shared
    @State private var partyService = PartyQueueService.shared
    @State private var timeMachine = PlaylistTimeMachineService.shared
    @State private var wrappedService = ListeningWrappedService.shared
    @State private var trendingService = TrendingArtistsService.shared
    @State private var actionRouter = SystemActionRouter.shared
    @State private var syncedLyricsService = SyncedLyricsService.shared
    @State private var tiktokMediaService = TikTokMediaService.shared
    @State private var wholeSongAIService = WholeSongAIService.shared

    @State private var showPlayerSheet = false
    @State private var quickLookTarget: QuickLookTarget?
    @State private var modelRestorePromptAnswered = false

    var body: some Scene {
        WindowGroup {
            ContentView(showPlayerSheet: $showPlayerSheet, quickLookTarget: $quickLookTarget)
                // After a reinstall: a copy of the models was saved outside the app, so offer it instead of a download.
                .alert("Saved Models Found", isPresented: Binding(
                    get: { ModelKeeper.shared.waitingForRestore && !modelRestorePromptAnswered },
                    set: { if !$0 { modelRestorePromptAnswered = true } }
                )) {
                    Button("Restore") {
                        FolderPicker.present { url in
                            guard let url else { return }
                            Task {
                                if await ModelKeeper.shared.restore(from: url) {
                                    await WhisperTranscriptionEngine.shared.downloadNow()
                                }
                            }
                        }
                    }
                    Button("Download Instead") {
                        Task { await WhisperTranscriptionEngine.shared.downloadNow() }
                    }
                } message: {
                    Text("You saved a copy of the lyrics models. Tap Restore, then in the picker open \(ModelKeeper.shared.savedLocation ?? "On My iPhone › Downloads › \(ModelKeeper.copyFolderName)") and tap Open. It takes seconds instead of a new download.")
                }
                .environment(mediaManager)
                .environment(wifiServer)
                .environment(sleepTimer)
                .environment(settings)
                .environment(browserStore)
                .environment(downloader)
                .environment(playlistImportManager)
                .environment(groupService)
                .environment(partyService)
                .environment(timeMachine)
                .environment(wrappedService)
                .environment(trendingService)
                .environment(actionRouter)
                .environment(syncedLyricsService)
                .environment(tiktokMediaService)
                .environment(wholeSongAIService)
                .task {
                    LocalMediaCacheProxy.shared.start()
                    SystemActionRouter.registerHomeQuickActions()
                    wifiServer.onFileReceived = { tempURL, fileName, folderPath in
                        mediaManager.importTemporaryFile(from: tempURL, preferredFileName: fileName, inFolder: folderPath)
                    }
                    wifiServer.onLibraryChanged = {
                        mediaManager.loadLocalFiles()
                    }
                    await requestAllStartupPermissionsIfNeeded()
                    await trendingService.refreshIfDue()
                    Task.detached(priority: .utility) {
                        SyncedLyricsService.sweepOrphanedTempAudioFiles()
                        await WhisperTranscriptionEngine.shared.warmUpInBackground()
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        MainThreadHangWatchdog.shared.start()
                        BackgroundWorkCoordinator.shared.noteScenePhase(isBackground: false)
                        _ = groupService.drainPendingSyncTokens()
                        partyService.appBecameActive()
                        // Songs the lyrics model couldn't listen to in the background are listened to now.
                        SyncedLyricsService.shared.resumeModelListenIfWaiting()
                        if let current = mediaManager.currentItem {
                            WholeSongAIService.shared.resumeDeferredIfPlaying(current)
                        }
                        Task {
                            await trendingService.refreshIfDue()
                            trendingService.scheduleDailyMidnightRefresh()
                        }
                    } else if phase == .background {
                        BackgroundWorkCoordinator.shared.noteScenePhase(isBackground: true)
                        partyService.appDidEnterBackground()
                        wrappedService.flushDiskSave()
                        timeMachine.flushDiskSave()
                        DiscoverQueueService.shared.flushPlayedHistoryToDisk()
                        trendingService.scheduleDailyMidnightRefresh()
                        LyricsBackgroundPreprocessor.shared.scheduleIfNeeded()
                    } else if phase == .inactive {
                        wrappedService.flushDiskSave()
                        timeMachine.flushDiskSave()
                        DiscoverQueueService.shared.flushPlayedHistoryToDisk()
                        trendingService.scheduleDailyMidnightRefresh()
                    }
                }
                .onOpenURL { url in
                    if url.isFileURL, url.pathExtension.lowercased() == "musegroup" {
                        showPlayerSheet = false
                        quickLookTarget = nil
                        NotificationCenter.default.post(name: .dismissPresentedSheetsForDeepLink, object: nil)
                        if let imported = groupService.importSyncFile(at: url) {
                            mediaManager.statusMessage = "Updated \"\(imported.name)\""
                            actionRouter.requestedTab = .playlists
                        } else if let err = groupService.lastSyncError {
                            mediaManager.errorMessage = err
                        }
                        return
                    }
                    let scheme = url.scheme?.lowercased() ?? ""
                    let host = url.host?.lowercased() ?? ""
                    if (scheme == "musejrm" || scheme == "musicplayer") && host == "group" {
                        showPlayerSheet = false
                        quickLookTarget = nil
                        NotificationCenter.default.post(name: .dismissPresentedSheetsForDeepLink, object: nil)
                    }
                    if actionRouter.handleDeepLink(
                        url,
                        downloader: downloader,
                        groupService: groupService,
                        maxDurationMinutes: settings.maxCacheDurationMinutes
                    ) {
                        return
                    }
                    switch mediaManager.importAnyFile(from: url) {
                    case .media(let item):
                        SongIdentificationService.shared.prioritize(item)
                        let refreshed = mediaManager.items.first(where: { $0.relativePath == item.relativePath }) ?? item
                        if mediaManager.play(refreshed) {
                            showPlayerSheet = true
                        }
                    case .document(let file):
                        quickLookTarget = QuickLookTarget(title: file.name, fileURL: file.fileURL)
                    case .folder:
                        break
                    case nil:
                        break
                    }
                }
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    var nextTab: AppTab = .playlists
                    SpotlightIndexer.handleSpotlightActivity(
                        activity,
                        showPlayerSheet: &showPlayerSheet,
                        quickLookTarget: &quickLookTarget,
                        requestedTab: &nextTab
                    )
                    actionRouter.requestedTab = nextTab
                }
        }
    }

    @MainActor
    private func requestAllStartupPermissionsIfNeeded() async {
        // 1. Notifications (Wrapped Dec 1 reminder & background import completion)
        await wrappedService.requestPermissionAndScheduleDecemberDrop()

        // 2. Speech Recognition (on-device audio lyrics & track identification)
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in
                    cont.resume()
                }
            }
        }

        // 3. Photo Library (video import & custom cover art selection)
        let photoStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if photoStatus == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }

        // 4. Local Network (Wi-Fi transfer & nearby MuseJRM Jam discovery) on first launch
        let localNetKey = "musicplayer.didRequestLocalNetworkStartup"
        if !UserDefaults.standard.bool(forKey: localNetKey) {
            UserDefaults.standard.set(true, forKey: localNetKey)
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: "_musejrm-jam._tcp", domain: nil), using: params)
            browser.start(queue: .global(qos: .utility))
            try? await Task.sleep(for: .milliseconds(1200))
            browser.cancel()
        }
    }
}
