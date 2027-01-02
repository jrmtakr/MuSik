import SwiftUI
import UIKit

enum AppTab: Hashable {
    case discovery
    case playlists
    case lookup
    case browser
    case files
    case setting
}

private enum RootModal: Identifiable, Equatable {
    case browser
    case player
    case quickLook(QuickLookTarget)
    case shortcutImport(ShortcutImportItem)
    case wrapped

    var id: String {
        switch self {
        case .browser: return "browser"
        case .player: return "player"
        case .quickLook(let target): return "quickLook-\(target.id.uuidString)"
        case .shortcutImport(let item): return "shortcutImport-\(item.id.uuidString)"
        case .wrapped: return "wrapped"
        }
    }
}

private struct ShortcutImportItem: Identifiable, Equatable {
    let id = UUID()
    let urlString: String
}

struct ContentView: View {
    @Environment(MediaManager.self) private var mediaManager
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserStore.self) private var browserStore
    @Environment(WebMediaDownloader.self) private var downloader
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(PartyQueueService.self) private var partyService
    @Environment(ListeningWrappedService.self) private var wrapped
    @Environment(SystemActionRouter.self) private var actionRouter
    @Binding var showPlayerSheet: Bool
    @Binding var quickLookTarget: QuickLookTarget?

    @State private var selectedTab: AppTab = .discovery
    @State private var lastNonBrowserTab: AppTab = .discovery
    @State private var showBrowserSheet = false
    @State private var shortcutImportURLItem: ShortcutImportItem?
    @State private var showWrappedSheet = false
    @State private var showDecemberPremiere = false

    @State private var activeRootModal: RootModal?
    @State private var presentedRootModal: RootModal?
    @State private var queuedRootModal: RootModal?
    @State private var pendingDecemberPremiere = false
    @State private var isDismissingRootModal = false
    @State private var dismissWatchdogTask: Task<Void, Never>?

    private var currentYear: Int {
        Calendar.current.component(.year, from: .now)
    }

    var body: some View {
        mainTabView
            .actionFeedbackHUD()
            .onChange(of: selectedTab) { _, newTab in
                if newTab == .browser {
                    showBrowserSheet = true
                    selectedTab = lastNonBrowserTab
                } else {
                    lastNonBrowserTab = newTab
                }
            }
            .onAppear {
                wrapped.evaluateDecemberPremiereIfNeeded()
                syncInitialRootModals()
                syncWrappedTriggers()
            }
            .onReceive(NotificationCenter.default.publisher(for: .dismissPresentedSheetsForDeepLink)) { _ in
                dismissAllRootModals()
            }
            .onChange(of: showBrowserSheet) { _, isPresented in
                if isPresented {
                    requestRootModal(.browser)
                } else {
                    dismissRootModalIfActive(.browser)
                }
            }
            .onChange(of: showPlayerSheet) { _, isPresented in
                UIApplication.shared.dismissKeyboard()
                if isPresented {
                    requestRootModal(.player)
                } else {
                    dismissRootModalIfActive(.player)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                        if !showPlayerSheet && quickLookTarget == nil && shortcutImportURLItem == nil && activeRootModal == nil {
                            UIApplication.shared.dismissKeyboard()
                        }
                    }
                }
            }
            .onChange(of: quickLookTarget) { _, target in
                if let target {
                    requestRootModal(.quickLook(target))
                } else if case .quickLook = activeRootModal {
                    beginDismissingActiveModal()
                } else if case .quickLook = queuedRootModal {
                    queuedRootModal = nil
                }
            }
            .onChange(of: shortcutImportURLItem) { _, item in
                if let item {
                    requestRootModal(.shortcutImport(item))
                } else if case .shortcutImport = activeRootModal {
                    beginDismissingActiveModal()
                } else if case .shortcutImport = queuedRootModal {
                    queuedRootModal = nil
                }
            }
            .onChange(of: showWrappedSheet) { _, isPresented in
                if isPresented {
                    requestRootModal(.wrapped)
                } else {
                    dismissRootModalIfActive(.wrapped)
                }
            }
            .onChange(of: wrapped.pendingOpenWrappedSheet) { _, _ in
                syncWrappedTriggers()
            }
            .onChange(of: wrapped.shouldPresentDecemberPremiere) { _, _ in
                syncWrappedTriggers()
            }
            .sheet(item: $activeRootModal, onDismiss: handleRootModalDismissed) { modal in
                rootModalContent(for: modal)
            }
            .fullScreenCover(isPresented: $showDecemberPremiere, onDismiss: {
                if wrapped.shouldPresentDecemberPremiere {
                    wrapped.shouldPresentDecemberPremiere = false
                }
                DispatchQueue.main.async {
                    presentNextQueuedModalIfNeeded()
                }
            }) {
                WrappedStoryView(
                    year: currentYear,
                    isDecemberPremiere: true,
                    isPresented: $showDecemberPremiere
                )
            }
            .modifier(
                ContentSystemEventsModifier(
                    selectedTab: $selectedTab,
                    dismissAllRootModals: dismissAllRootModals,
                    presentPlayerModal: { showPlayerSheet = true },
                    consumePendingSystemActions: consumePendingSystemActions,
                    updateNavigationBarAppearance: updateNavigationBarAppearance
                )
            )
            .modifier(ContentGlobalFeedbackModifier())
    }

    @ViewBuilder
    private func rootModalContent(for modal: RootModal) -> some View {
        switch modal {
        case .browser:
            BrowserTabView(showPlayerSheet: $showPlayerSheet, isModal: true)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
                .applyCustomTextStyle()
        case .player:
            NowPlayingView()
        case .quickLook(let target):
            QuickLookSheetView(target: target)
        case .shortcutImport(let item):
            ImportPlaylistSheetView(initialURL: item.urlString)
        case .wrapped:
            WrappedDashboardSheet(initialStartStory: true)
        }
    }

    private var mainTabView: some View {
        TabView(selection: $selectedTab) {
            DiscoveryView(showPlayerSheet: $showPlayerSheet, selectedTab: $selectedTab)
                .tabItem {
                    Label("Discovery", systemImage: "safari")
                }
                .tag(AppTab.discovery)

            PlaylistsView(showPlayerSheet: $showPlayerSheet, quickLookTarget: $quickLookTarget)
                .tabItem {
                    Label("Playlists", systemImage: "music.note.list")
                }
                .tag(AppTab.playlists)

            LookupTabView(showPlayerSheet: $showPlayerSheet)
                .tabItem {
                    Label("Lookup", systemImage: "magnifyingglass")
                }
                .tag(AppTab.lookup)

            LibraryView(showPlayerSheet: $showPlayerSheet, quickLookTarget: $quickLookTarget)
                .tabItem {
                    Label("Files", systemImage: "folder")
                }
                .tag(AppTab.files)

            SettingsView(showPlayerSheet: $showPlayerSheet)
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                }
                .tag(AppTab.setting)
        }
        .preferredColorScheme(settings.appearanceMode.colorScheme)
        .applyCustomTextStyle()
    }

    // MARK: - Unified Root Modal Coordinator

    private func syncInitialRootModals() {
        if let target = quickLookTarget {
            requestRootModal(.quickLook(target))
        } else if showPlayerSheet {
            requestRootModal(.player)
        } else if let item = shortcutImportURLItem {
            requestRootModal(.shortcutImport(item))
        } else if showBrowserSheet {
            requestRootModal(.browser)
        } else if showWrappedSheet {
            requestRootModal(.wrapped)
        }
    }

    private func syncWrappedTriggers() {
        if wrapped.pendingOpenWrappedSheet {
            wrapped.pendingOpenWrappedSheet = false
            // Mutually exclusive: opening Wrapped via deep link/notification suppresses concurrent Dec 1 premiere.
            if wrapped.shouldPresentDecemberPremiere {
                wrapped.shouldPresentDecemberPremiere = false
            }
            pendingDecemberPremiere = false
            showWrappedSheet = true
            return
        }
        if wrapped.shouldPresentDecemberPremiere && !showDecemberPremiere && !showWrappedSheet {
            if activeRootModal == nil && !isDismissingRootModal {
                showDecemberPremiere = true
            } else {
                pendingDecemberPremiere = true
            }
        }
    }

    private func requestRootModal(_ modal: RootModal) {
        UIApplication.shared.dismissKeyboard()
        if activeRootModal == modal {
            return
        }
        if let current = activeRootModal {
            queuedRootModal = modal
            if !isSameKind(current, modal) {
                clearBackingState(for: current)
            }
            beginDismissingActiveModal()
            return
        }
        if isDismissingRootModal {
            queuedRootModal = modal
            return
        }
        if showDecemberPremiere {
            queuedRootModal = modal
            showDecemberPremiere = false
            return
        }
        activeRootModal = modal
        presentedRootModal = modal
    }

    private func dismissRootModalIfActive(_ modal: RootModal) {
        if queuedRootModal == modal {
            queuedRootModal = nil
        }
        if activeRootModal == modal {
            beginDismissingActiveModal()
        }
    }

    private func dismissAllRootModals() {
        queuedRootModal = nil
        pendingDecemberPremiere = false
        showPlayerSheet = false
        quickLookTarget = nil
        showBrowserSheet = false
        shortcutImportURLItem = nil
        showWrappedSheet = false
        showDecemberPremiere = false
        if activeRootModal != nil {
            beginDismissingActiveModal()
        }
        UIApplication.shared.dismissKeyboard()
    }

    private func beginDismissingActiveModal() {
        guard activeRootModal != nil else { return }
        isDismissingRootModal = true
        activeRootModal = nil
        dismissWatchdogTask?.cancel()
        dismissWatchdogTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            if isDismissingRootModal && activeRootModal == nil {
                isDismissingRootModal = false
                presentedRootModal = nil
                presentNextQueuedModalIfNeeded()
            }
        }
    }

    private func handleRootModalDismissed() {
        dismissWatchdogTask?.cancel()
        dismissWatchdogTask = nil
        isDismissingRootModal = false

        let dismissed = presentedRootModal
        presentedRootModal = nil

        if let dismissed {
            if let queued = queuedRootModal, isSameKind(dismissed, queued) {
                // Keep the newly queued item's backing state intact.
            } else {
                clearBackingState(for: dismissed)
            }
        }
        UIApplication.shared.dismissKeyboard()

        DispatchQueue.main.async {
            presentNextQueuedModalIfNeeded()
        }
    }

    private func presentNextQueuedModalIfNeeded() {
        guard activeRootModal == nil, !isDismissingRootModal, !showDecemberPremiere else { return }
        if let next = queuedRootModal {
            queuedRootModal = nil
            if isBackingStateActive(for: next) {
                activeRootModal = next
                presentedRootModal = next
                return
            }
        }
        if pendingDecemberPremiere {
            pendingDecemberPremiere = false
            if wrapped.shouldPresentDecemberPremiere && !showWrappedSheet {
                showDecemberPremiere = true
            }
        }
    }

    private func isSameKind(_ lhs: RootModal, _ rhs: RootModal) -> Bool {
        switch (lhs, rhs) {
        case (.browser, .browser),
             (.player, .player),
             (.quickLook, .quickLook),
             (.shortcutImport, .shortcutImport),
             (.wrapped, .wrapped):
            return true
        default:
            return false
        }
    }

    private func isBackingStateActive(for modal: RootModal) -> Bool {
        switch modal {
        case .browser: return showBrowserSheet
        case .player: return showPlayerSheet
        case .quickLook(let target): return quickLookTarget?.id == target.id
        case .shortcutImport(let item): return shortcutImportURLItem?.id == item.id
        case .wrapped: return showWrappedSheet
        }
    }

    private func clearBackingState(for modal: RootModal) {
        switch modal {
        case .browser:
            if showBrowserSheet { showBrowserSheet = false }
        case .player:
            if showPlayerSheet { showPlayerSheet = false }
        case .quickLook(let target):
            if quickLookTarget?.id == target.id { quickLookTarget = nil }
        case .shortcutImport(let item):
            if shortcutImportURLItem?.id == item.id { shortcutImportURLItem = nil }
        case .wrapped:
            if showWrappedSheet { showWrappedSheet = false }
        }
    }

    // MARK: - Navigation Bar Appearance

    private func updateNavigationBarAppearance() {
        let titleAttributes: [NSAttributedString.Key: Any]? = settings.useCustomTextColor
            ? [.foregroundColor: UIColor(settings.customTextColor)]
            : nil

        let navAppearance = UINavigationBar.appearance()
        navAppearance.titleTextAttributes = titleAttributes
        navAppearance.largeTitleTextAttributes = titleAttributes

        let standard = UINavigationBarAppearance()
        standard.configureWithDefaultBackground()
        if let titleAttributes {
            standard.titleTextAttributes = titleAttributes
            standard.largeTitleTextAttributes = titleAttributes
        }
        let scrollEdge: UINavigationBarAppearance?
        if let titleAttributes {
            let transparent = UINavigationBarAppearance()
            transparent.configureWithTransparentBackground()
            transparent.titleTextAttributes = titleAttributes
            transparent.largeTitleTextAttributes = titleAttributes
            scrollEdge = transparent
        } else {
            scrollEdge = nil
        }

        navAppearance.standardAppearance = standard
        navAppearance.compactAppearance = standard
        navAppearance.scrollEdgeAppearance = scrollEdge

        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                applyNavigationBarAppearance(
                    in: window.rootViewController,
                    titleAttributes: titleAttributes,
                    standardAppearance: standard,
                    scrollEdgeAppearance: scrollEdge
                )
            }
        }
    }

    private func applyNavigationBarAppearance(
        in controller: UIViewController?,
        titleAttributes: [NSAttributedString.Key: Any]?,
        standardAppearance: UINavigationBarAppearance,
        scrollEdgeAppearance: UINavigationBarAppearance?
    ) {
        guard let controller else { return }
        if let nav = controller as? UINavigationController {
            let bar = nav.navigationBar
            bar.titleTextAttributes = titleAttributes
            bar.largeTitleTextAttributes = titleAttributes
            bar.standardAppearance = standardAppearance
            bar.compactAppearance = standardAppearance
            bar.scrollEdgeAppearance = scrollEdgeAppearance
            bar.setNeedsLayout()
        }
        for child in controller.children {
            applyNavigationBarAppearance(
                in: child,
                titleAttributes: titleAttributes,
                standardAppearance: standardAppearance,
                scrollEdgeAppearance: scrollEdgeAppearance
            )
        }
        if let presented = controller.presentedViewController {
            applyNavigationBarAppearance(
                in: presented,
                titleAttributes: titleAttributes,
                standardAppearance: standardAppearance,
                scrollEdgeAppearance: scrollEdgeAppearance
            )
        }
    }

    private func consumePendingSystemActions() {
        if let quickType = actionRouter.pendingQuickActionType {
            actionRouter.pendingQuickActionType = nil
            actionRouter.executeQuickAction(
                quickType,
                downloader: downloader,
                maxDurationMinutes: settings.maxCacheDurationMinutes
            )
        }
        if let tab = actionRouter.requestedTab {
            actionRouter.requestedTab = nil
            selectedTab = tab
        }
        if actionRouter.shouldPresentPlayerSheet {
            actionRouter.shouldPresentPlayerSheet = false
            showPlayerSheet = true
        }
        if let browserURL = actionRouter.pendingBrowserURLString {
            actionRouter.pendingBrowserURLString = nil
            browserStore.openInActiveTab(urlString: browserURL, title: nil)
            selectedTab = .browser
        }
        if let playlistURL = actionRouter.pendingPlaylistImportURL {
            actionRouter.pendingPlaylistImportURL = nil
            shortcutImportURLItem = ShortcutImportItem(urlString: playlistURL)
        }
        if let downloadURL = actionRouter.pendingDownloadURLString {
            actionRouter.pendingDownloadURLString = nil
            Task {
                await downloader.resolveAndDownload(
                    inputURLString: downloadURL,
                    maxDurationMinutes: settings.maxCacheDurationMinutes
                )
            }
        }
    }
}

private struct ContentSystemEventsModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings
    @Environment(GroupPlaylistService.self) private var groupService
    @Environment(PartyQueueService.self) private var partyService
    @Environment(PlaylistTimeMachineService.self) private var timeMachine
    @Environment(SystemActionRouter.self) private var actionRouter

    @Binding var selectedTab: AppTab
    let dismissAllRootModals: () -> Void
    let presentPlayerModal: () -> Void
    let consumePendingSystemActions: () -> Void
    let updateNavigationBarAppearance: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                updateNavigationBarAppearance()
                if groupService.pendingOpenGroupID != nil
                    || partyService.pendingOpenPartyID != nil
                    || timeMachine.pendingOpenGlobalSheet {
                    dismissAllRootModals()
                    selectedTab = .playlists
                }
                consumePendingSystemActions()
            }
            .onChange(of: groupService.pendingOpenGroupID) { _, newID in
                if newID != nil {
                    dismissAllRootModals()
                    selectedTab = .playlists
                }
            }
            .onChange(of: partyService.pendingOpenPartyID) { _, newID in
                if newID != nil {
                    dismissAllRootModals()
                    selectedTab = .playlists
                }
            }
            .onChange(of: timeMachine.pendingOpenGlobalSheet) { _, openSheet in
                if openSheet {
                    dismissAllRootModals()
                    selectedTab = .playlists
                }
            }
            .onChange(of: actionRouter.requestedTab) { _, _ in consumePendingSystemActions() }
            .onChange(of: actionRouter.pendingQuickActionType) { _, _ in consumePendingSystemActions() }
            .onChange(of: actionRouter.pendingDownloadURLString) { _, _ in consumePendingSystemActions() }
            .onChange(of: actionRouter.pendingPlaylistImportURL) { _, _ in consumePendingSystemActions() }
            .onChange(of: actionRouter.pendingBrowserURLString) { _, _ in consumePendingSystemActions() }
            .onChange(of: actionRouter.shouldPresentPlayerSheet) { _, shouldShow in
                if shouldShow {
                    actionRouter.shouldPresentPlayerSheet = false
                    UIApplication.shared.dismissKeyboard()
                    presentPlayerModal()
                }
            }
            .onChange(of: selectedTab) { _, _ in
                UIApplication.shared.dismissKeyboard()
            }
            .onChange(of: settings.useCustomTextColor) { _, _ in updateNavigationBarAppearance() }
            .onChange(of: settings.customTextHex) { _, _ in updateNavigationBarAppearance() }
    }
}

private struct ContentGlobalFeedbackModifier: ViewModifier {
    @Environment(MediaManager.self) private var mediaManager

    func body(content: Content) -> some View {
        content
            .alert(
                "Notice",
                isPresented: Binding(
                    get: { mediaManager.errorMessage != nil },
                    set: { if !$0 { mediaManager.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    mediaManager.errorMessage = nil
                }
            } message: {
                Text(mediaManager.errorMessage ?? "")
            }
            .task(id: mediaManager.statusMessageNonce) {
                guard mediaManager.statusMessage != nil else { return }
                try? await Task.sleep(for: .seconds(1.8))
                if !Task.isCancelled {
                    withAnimation(.easeOut(duration: 0.22)) {
                        mediaManager.statusMessage = nil
                    }
                }
            }
    }
}
