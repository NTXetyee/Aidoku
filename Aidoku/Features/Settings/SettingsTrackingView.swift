//
//  SettingsTrackingView.swift
//  Aidoku
//
//  Created by Skitty on 9/19/25.
//

import AidokuRunner
import AuthenticationServices
import SwiftUI

struct SettingsTrackingView: View {
    @State private var trackers: [Tracker]
    @State private var trackersNeedingRelogin: Set<String> = []

    @State private var komgaSources: [AidokuRunner.Source] = []
    @State private var kavitaSources: [AidokuRunner.Source] = []
    @State private var suwayomiSources: [AidokuRunner.Source] = []
    @State private var enhancedTrackingStates: [String: Bool] = [:]

    @State private var loadedData = false
    @State private var loadingTrackerId: String?
    @State private var logoutTrackerName: String?
    @State private var showLogoutAlert = false

    @State private var credentialTracker: CredentialTracker?
    @State private var allSources: [AidokuRunner.Source] = []
    @State private var primarySourceKey = AppSettings.tracking.primarySource.get()
    @State private var importFollows = ImportFollowsMode(
        rawValue: AppSettings.tracking.importFollows.get()
    ) ?? .off
    @State private var linkingLibrary = false
    @State private var linkLibraryResult: String?

    private let iconSize: CGFloat = 42
    private let iconCornerRadius: CGFloat = 42 * 0.225

    // empty view controller to support login view presentation
    private static var loginShimController = LoginShimViewController()

    private static var hasLinkableTracker: Bool {
        TrackerManager.trackers.contains { $0.isLoggedIn && !($0 is EnhancedTracker) && !($0 is PageTracker) }
    }

    init() {
        self._trackers = State(initialValue: TrackerManager.trackers.filter { !($0 is EnhancedTracker) })
    }

    var body: some View {
        List {
            Section {
                SettingView(setting: .init(
                    key: AppSettings.tracking.updateAfterReading.key,
                    title: NSLocalizedString("UPDATE_AFTER_READING"),
                    value: .toggle(.init())
                ))
            } footer: {
                Text(NSLocalizedString("UPDATE_AFTER_READING_INFO"))
            }

            Section {
                SettingView(setting: .init(
                    key: AppSettings.tracking.autoSyncFromTracker.key,
                    title: NSLocalizedString("AUTO_SYNC_HISTORY"),
                    value: .toggle(.init())
                ))
            } footer: {
                Text(NSLocalizedString("AUTO_SYNC_HISTORY_INFO"))
            }

            Section {
                SettingView(setting: .init(
                    key: AppSettings.tracking.autoLinkTrackers.key,
                    title: "Link New Titles to Trackers",
                    value: .toggle(.init())
                ))
                Button {
                    linkingLibrary = true
                    Task {
                        let count = await TrackerManager.shared.autoLinkLibrary()
                        linkingLibrary = false
                        linkLibraryResult = "Checked \(count) titles. Titles with no exact match can still be linked by hand."
                    }
                } label: {
                    HStack {
                        Text("Link Whole Library Now")
                        Spacer()
                        if linkingLibrary {
                            ProgressView().progressViewStyle(.circular)
                        }
                    }
                }
                .disabled(linkingLibrary || !Self.hasLinkableTracker)
            } footer: {
                Text(linkLibraryResult ?? """
                    When you add a manga to your library, it's linked on every tracker you're logged into, \
                    but only where the tracker has a title with exactly the same name. Anything else can be \
                    linked by hand from the manga's tracking button. Link Whole Library Now does the same \
                    for everything already in your library.
                    """)
            }

            Section {
                Picker("Add to Library", selection: Binding(
                    get: { importFollows },
                    set: { mode in
                        importFollows = mode
                        UserDefaults.standard.set(mode.rawValue, forKey: AppSettings.tracking.importFollows.key)
                    }
                )) {
                    ForEach(ImportFollowsMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Picker("Find Titles On", selection: Binding(
                    get: { primarySourceKey },
                    set: { key in
                        primarySourceKey = key
                        UserDefaults.standard.set(key, forKey: AppSettings.tracking.primarySource.key)
                        // titles not found on the previous source get another try
                        for tracker in [TrackerManager.anilist.id, TrackerManager.mangadex.id] {
                            UserDefaults.standard.removeObject(forKey: TrackerManager.importSkippedKey(tracker))
                        }
                    }
                )) {
                    Text("MangaDex").tag("")
                    ForEach(allSources.filter { !MangaDexTracker.isMangaDexSource($0.key) }) { source in
                        Text(source.name).tag(source.key)
                    }
                }
            } header: {
                Text("Your Tracker Lists")
            } footer: {
                Text("""
                    Add to Library puts titles from your AniList and MangaDex lists into your library: \
                    only the ones marked Plan to Read, or everything on your lists. \
                    Each one is searched for on the source picked in Find Titles On and added from there \
                    when the source has exactly the same title. Titles it doesn't have are tried again \
                    a week later. Added titles are linked only to the list they came from, and a title \
                    you remove from your library isn't added back. This runs whenever the library refreshes.
                    """)
            }

            Section(NSLocalizedString("TRACKERS")) {
                ForEach(trackers.indices, id: \.self) { index in
                    let tracker = trackers[index]
                    let needsRelogin = trackersNeedingRelogin.contains(tracker.id)
                    Button {
                        if tracker.isLoggedIn && !needsRelogin {
                            logoutTrackerName = tracker.name
                            showLogoutAlert = true
                        } else {
                            Task {
                                await login(to: tracker)
                            }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            if let icon = tracker.icon {
                                Image(uiImage: icon)
                                    .resizable()
                                    .frame(width: iconSize, height: iconSize)
                                    .clipShape(RoundedRectangle(cornerRadius: iconCornerRadius))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: iconCornerRadius)
                                            .strokeBorder(Color(UIColor.quaternarySystemFill), lineWidth: 1)
                                    )
                            }
                            Text(tracker.name)
                                .foregroundStyle(.primary)
                                .tint(.primary)

                            Spacer()

                            if loadingTrackerId == tracker.id {
                                ProgressView()
                                    .progressViewStyle(.circular)
                            } else if needsRelogin {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.yellow)
                            } else if tracker.isLoggedIn {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .contextMenu {
                        if tracker.isLoggedIn {
                            Button {
                                Task {
                                    await login(to: tracker)
                                }
                            } label: {
                                Label(NSLocalizedString("REFRESH_LOGIN"), systemImage: "arrow.clockwise")
                            }
                        }
                    }
                }
            }

            if !komgaSources.isEmpty || !kavitaSources.isEmpty || !suwayomiSources.isEmpty {
                Section {
                    let items: [(tracker: Tracker, sources: [AidokuRunner.Source])] = [
                        (TrackerManager.komga, komgaSources),
                        (TrackerManager.kavita, kavitaSources),
                        (TrackerManager.suwayomi, suwayomiSources)
                    ]
                    ForEach(items, id: \.tracker.id) { tracker, sources in
                        if !sources.isEmpty {
                            NavigationLink(destination: enhancedTrackerPage(name: tracker.name, sources: sources)) {
                                HStack(spacing: 12) {
                                    if let icon = tracker.icon {
                                        Image(uiImage: icon)
                                            .resizable()
                                            .frame(width: iconSize, height: iconSize)
                                            .clipShape(RoundedRectangle(cornerRadius: iconCornerRadius))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: iconCornerRadius)
                                                    .strokeBorder(Color(UIColor.quaternarySystemFill), lineWidth: 1)
                                            )
                                    }
                                    Text(tracker.name)
                                        .foregroundStyle(.primary)
                                        .tint(.primary)

                                    Spacer()
                                }
                            }
                        }
                    }
                } header: {
                    Text(NSLocalizedString("ENHANCED_TRACKERS"))
                } footer: {
                    Text(NSLocalizedString("ENHANCED_TRACKERS_INFO"))
                        .padding(.bottom, 8) // fix tab bar being too close to text on ios 26
                }
            }
        }
        .navigationTitle(NSLocalizedString("TRACKING"))
        .alert(String(format: NSLocalizedString("LOGOUT_FROM_%@"), logoutTrackerName ?? ""), isPresented: $showLogoutAlert) {
            Button(NSLocalizedString("CANCEL"), role: .cancel) {}
            Button(NSLocalizedString("LOGOUT"), role: .destructive) {
                if let name = logoutTrackerName, let tracker = trackers.first(where: { $0.name == name }) {
                    Task {
                        // Call tracker logout to clear authentication data
                        do {
                            try await tracker.logout()

                            if let index = trackers.firstIndex(where: { $0.id == tracker.id }) {
                                trackers[index] = tracker
                            }
                        } catch {
                            LogManager.logger.error("Unable to log out from \(tracker.name) tracker: \(error)")
                        }
                        NotificationCenter.default.post(name: .updateTrackers, object: nil)
                        // Remove all tracked items for this tracker
                        await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
                            CoreDataManager.shared.removeTracks(trackerId: tracker.id, context: context)
                            try? context.save()
                        }
                    }
                }
            }
        } message: {
            Text(NSLocalizedString("TRACKER_LOGOUT_INFO"))
        }
        .sheet(isPresented: Binding(
            get: { credentialTracker != nil },
            set: { if !$0 { credentialTracker = nil } }
        )) {
            if let tracker = credentialTracker {
                CredentialLoginView(tracker: tracker) {
                    credentialTracker = nil
                    trackersNeedingRelogin.remove(tracker.id)
                    if let index = trackers.firstIndex(where: { $0.id == tracker.id }) {
                        trackers[index] = tracker
                    }
                    NotificationCenter.default.post(name: .updateTrackers, object: nil)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .updateSourceList)) { _ in
            Task {
                await loadEnhancedTrackerSources()
            }
        }
        .task {
            guard !loadedData else { return }

            if TrackerManager.mangadex.isLoggedIn {
                await TrackerManager.mangadex.api.checkLogin()
                if await TrackerManager.mangadex.api.loginRejected {
                    trackersNeedingRelogin.insert(TrackerManager.mangadex.id)
                }
            }
            for tracker in trackers {
                guard let oauthTracker = tracker as? OAuthTracker else { continue }
                await oauthTracker.oauthClient.loadTokens()
                let needsRelogin = await oauthTracker.oauthClient.tokens?.askedForRefresh == true
                if needsRelogin {
                    trackersNeedingRelogin.insert(tracker.id)
                }
            }

            await loadEnhancedTrackerSources()

            loadedData = true
        }
    }

    func enhancedTrackerPage(name: String, sources: [AidokuRunner.Source]) -> some View {
        List {
            Section {
                ForEach(sources) { source in
                    HStack(spacing: 12) {
                        SourceIconView(sourceId: source.key, imageUrl: source.imageUrl)

                        Text(source.name)
                            .foregroundStyle(.primary)
                            .tint(.primary)

                        Spacer()

                        Toggle(isOn: stateBinding(sourceKey: source.id)) {
                            EmptyView()
                        }
                    }
                }
            } footer: {
                Text(NSLocalizedString("ENHANCED_TRACKERS_TOGGLE_INFO"))
            }
        }
        .navigationTitle(name)
    }
}

extension SettingsTrackingView {
    func loadEnhancedTrackerSources() async {
        var komgaSources: [AidokuRunner.Source] = []
        var kavitaSources: [AidokuRunner.Source] = []
        var suwayomiSources: [AidokuRunner.Source] = []
        let allSources = await SourceManager.shared.getLoadedSources()
        self.allSources = allSources.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        for source in allSources {
            if source.key.hasPrefix(KomgaSourceRunner.sourceKeyPrefix) {
                komgaSources.append(source)
            } else if source.key.hasPrefix(KavitaSourceRunner.sourceKeyPrefix) {
                kavitaSources.append(source)
            } else if source.key.hasPrefix(SuwayomiSourceRunner.sourceKeyPrefix) {
                suwayomiSources.append(source)
            }
        }
        var enhancedTrackingStates: [String: Bool] = [:]
        for source in (komgaSources + kavitaSources + suwayomiSources) {
            let trackingDisabled = UserDefaults.standard.bool(forKey: "\(source.key).disableTracking")
            enhancedTrackingStates[source.key] = !trackingDisabled
        }
        komgaSources.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        kavitaSources.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        suwayomiSources.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        self.komgaSources = komgaSources
        self.kavitaSources = kavitaSources
        self.suwayomiSources = suwayomiSources
        self.enhancedTrackingStates = enhancedTrackingStates
    }

    func handleEnhancedTrackingStateChange(sourceKey: String, enabled: Bool) {
        UserDefaults.standard.set(!enabled, forKey: "\(sourceKey).disableTracking")
        Task {
            let tracker: EnhancedTracker
            if sourceKey.hasPrefix(KomgaSourceRunner.sourceKeyPrefix) {
                tracker = TrackerManager.komga
            } else if sourceKey.hasPrefix(KavitaSourceRunner.sourceKeyPrefix) {
                tracker = TrackerManager.kavita
            } else {
                return
            }
            if enabled {
                // enable tracking for all items in library
                let libraryManga = await CoreDataManager.shared.container.performBackgroundTask { context in
                    let manga = CoreDataManager.shared.getLibraryManga(sourceKey: sourceKey, context: context)
                    return manga.compactMap { $0.manga?.toNewManga() }
                }
                for manga in libraryManga {
                    guard tracker.canRegister(mangaId: manga.identifier) else {
                        continue
                    }
                    do {
                        let items = try await tracker.search(for: manga, includeNsfw: true)
                        guard let item = items.first else {
                            LogManager.logger.error("Unable to find track item from tracker \(tracker.id)")
                            return
                        }
                        await TrackerManager.shared.register(tracker: tracker, manga: manga, item: item)
                    } catch {
                        LogManager.logger.error("Unable to find track item from tracker \(tracker.id): \(error)")
                    }
                }
            } else {
                // remove existing linked trackers on all items
                do {
                    try await tracker.removeTrackItems(sourceKey: sourceKey)
                } catch {
                    LogManager.logger.error("Unable to remove tracker items from source: \(error)")
                }
            }
        }
    }

    func login(to tracker: Tracker) async {
        if let tracker = tracker as? CredentialTracker {
            credentialTracker = tracker
            return
        }
        if let tracker = tracker as? OAuthTracker {
            guard let url = await tracker.getAuthenticationUrl() else { return }
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "aidoku") { callbackURL, error in
                if let error {
                    LogManager.logger.error("Tracker authentication error: \(error.localizedDescription)")
                }
                if let callbackURL {
                    Task { @MainActor in
                        let loadingIndicator = UIActivityIndicatorView(style: .medium)
                        loadingIndicator.startAnimating()

                        loadingTrackerId = tracker.id
                        await tracker.handleAuthenticationCallback(url: callbackURL)
                        loadingTrackerId = nil

                        if let index = trackers.firstIndex(where: { $0.id == tracker.id }) {
                            trackers[index] = tracker
                        }

                        if tracker.isLoggedIn {
                            await tracker.oauthClient.loadTokens()
                            trackersNeedingRelogin.remove(tracker.id)
                        }

                        NotificationCenter.default.post(name: .updateTrackers, object: nil)
                    }
                }
            }
            session.presentationContextProvider = Self.loginShimController
            session.start()
        }
    }
}

extension SettingsTrackingView {
    func stateBinding(sourceKey: String) -> Binding<Bool> {
        Binding {
            enhancedTrackingStates[sourceKey, default: true]
        } set: {
            enhancedTrackingStates[sourceKey] = $0
            handleEnhancedTrackingStateChange(sourceKey: sourceKey, enabled: $0)
        }
    }
}
