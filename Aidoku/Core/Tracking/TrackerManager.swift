//
//  TrackerManager.swift
//  Aidoku
//
//  Created by Skitty on 6/14/22.
//

import AidokuRunner
import CoreData
import Foundation

/// An interface to interact with title tracking services.
actor TrackerManager {
    /// The shared tracker mangaer instance.
    static let shared = TrackerManager()

    /// An instance of the Komga tracker.
    static let komga = KomgaTracker()
    /// An instance of the Komga tracker.
    static let kavita = KavitaTracker()
    /// An instance of the Suwayomi tracker.
    static let suwayomi = SuwayomiTracker()
    /// An instance of the AniList tracker.
    static let anilist = AniListTracker()
    /// An instance of the MyAnimeList tracker.
    static let myanimelist = MyAnimeListTracker()
    /// An instance of the MangaBaka tracker.
    static let mangabaka = MangaBakaTracker()
    /// An instance of the Shikimori tracker.
    static let shikimori = ShikimoriTracker()
    /// An instance of the Bangumi tracker.
    static let bangumi = BangumiTracker()
    /// An instance of the MangaDex tracker.
    static let mangadex = MangaDexTracker()

    /// An array of the available trackers.
    static let trackers: [Tracker] = [komga, kavita, suwayomi, anilist, mangadex, myanimelist, mangabaka, shikimori, bangumi]

    /// A boolean indicating if there is a tracker that is currently logged in.
    static var hasAvailableTrackers: Bool {
        Self.trackers.filter { !($0 is EnhancedTracker) }.contains { $0.isLoggedIn }
    }

    /// Get the instance of the tracker with the specified id.
    static func getTracker(id: String) -> Tracker? {
        Self.trackers.first { $0.id == id }
    }

    struct TrackingState: Codable {
        var pendingPageUpdates: [PageTrackUpdate] = []
    }
    private var trackingState: TrackingState
    private var pageUpdateTask: Task<(), Never>?
    /// Manga that auto-linking already tried this launch, so a failed lookup isn't repeated on every chapter.
    private var autoLinkAttempted: Set<MangaIdentifier> = []
    /// Manga whose read progress couldn't be sent to a tracker (e.g. while offline).
    private var pendingPushes: Set<MangaIdentifier>
    private var lastAppOpenSync = Date.distantPast
    private var syncTask: Task<Int, Never>?

    init() {
        self.trackingState = UserDefaults.standard.data(forKey: "Tracker.pageTrackingState")
            .flatMap { try? JSONDecoder().decode(TrackingState.self, from: $0) } ?? .init()
        self.pendingPushes = UserDefaults.standard.data(forKey: "Tracker.pendingPushes")
            .flatMap { try? JSONDecoder().decode(Set<MangaIdentifier>.self, from: $0) } ?? []
    }

    /// Send chapter read update to logged in trackers.
    func setCompleted(mangaId: MangaIdentifier, chapter: AidokuRunner.Chapter, skipTracker: Tracker? = nil) async {
        let chapterNum = chapter.chapterNumber
        let volumeNum = chapter.volumeNumber.flatMap { Int(floor($0)) }
        guard chapterNum != nil || volumeNum != nil else { return }

        let key = "Manga.chapterDisplayMode.\(mangaId)"
        let displayMode = ChapterTitleDisplayMode(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .default

        let trackItems: [TrackItem] = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            CoreDataManager.shared.getTracks(mangaId: mangaId, context: context).map { $0.toItem() }
        }

        var failed = false
        defer { setPendingPush(mangaId: mangaId, pending: failed) }

        for item in trackItems {
            guard
                skipTracker?.id != item.trackerId,
                // AniList is only updated by hand from the manga's tracking sheet: an update per chapter
                // floods the AniList activity feed
                item.trackerId != Self.anilist.id,
                let tracker = Self.getTracker(id: item.trackerId),
                !(tracker is PageTracker),
                tracker.isLoggedIn
            else { continue }
            guard let state = try? await tracker.getState(trackId: item.id) else {
                // usually offline: retried when the app is next opened or comes back to the foreground
                failed = true
                continue
            }

            // Check if we need to update based on chapter display mode
            var shouldUpdate = false
            if displayMode == .chapter {
                // Chapter mode: check chapter progress, or volume progress if no chapter
                let hasChapterProgress = chapterNum != nil && (state.lastReadChapter ?? 0) < chapterNum!
                let hasVolumeProgress = volumeNum != nil && (state.lastReadChapter ?? 0) < Float(volumeNum!)
                shouldUpdate = hasChapterProgress || hasVolumeProgress
            } else if displayMode == .volume {
                // Volume mode: check volume progress, or chapter progress if no volume
                let hasChapterProgress = chapterNum != nil && (state.lastReadVolume ?? 0) < Int(floor(chapterNum!))
                let hasVolumeProgress = volumeNum != nil && (state.lastReadVolume ?? 0) < volumeNum!
                shouldUpdate = hasChapterProgress || hasVolumeProgress
            } else {
                // Default mode: check both chapter and volume progress
                let hasChapterProgress = chapterNum != nil && (state.lastReadChapter ?? 0) < chapterNum!
                let hasVolumeProgress = volumeNum != nil && (state.lastReadVolume ?? 0) < volumeNum!
                shouldUpdate = hasChapterProgress || hasVolumeProgress
            }
            guard shouldUpdate else { continue }

            var update = TrackUpdate()

            // update last read chapter and volume based on mode
            if displayMode == .chapter {
                // chapter mode: only update chapter, don't update volume
                if let chapterNum, chapterNum > 0 {
                    let newChapterNumber = Self.applyChapterOffset(
                        to: chapterNum,
                        offset: item.chapterOffset,
                        maxChapters: state.totalChapters
                    )
                    if state.lastReadChapter ?? 0 < newChapterNumber {
                        update.lastReadChapter = newChapterNumber
                    }
                } else if let volumeNum {
                    // no chapter metadata, use volume number as chapter
                    let chapterFromVolume = Self.applyChapterOffset(
                        to: Float(volumeNum),
                        offset: item.chapterOffset,
                        maxChapters: state.totalChapters
                    )
                    if chapterFromVolume > state.lastReadChapter ?? 0 {
                        update.lastReadChapter = chapterFromVolume
                    }
                }
            } else if displayMode == .volume {
                // volume mode: only update volume, don't update chapter
                if let volumeNum, volumeNum > 0 && state.lastReadVolume ?? 0 < volumeNum {
                    update.lastReadVolume = volumeNum
                } else if let chapterNum {
                    // no volume metadata, use chapter number as volume
                    let volumeFromChapter = Int(floor(chapterNum))
                    if volumeFromChapter > state.lastReadVolume ?? 0 {
                        update.lastReadVolume = volumeFromChapter
                    }
                }
            } else {
                // default mode: update both chapter and volume if available
                if let chapterNum, chapterNum > 0 {
                    let newChapterNumber = Self.applyChapterOffset(
                        to: chapterNum,
                        offset: item.chapterOffset,
                        maxChapters: state.totalChapters
                    )
                    if state.lastReadChapter ?? 0 < newChapterNumber {
                        update.lastReadChapter = newChapterNumber
                    }
                }
                if let volumeNum, volumeNum > 0 && state.lastReadVolume ?? 0 < volumeNum {
                    update.lastReadVolume = volumeNum
                }
            }

            // update reading state
            let readLastChapter = if
                chapterNum != nil,
                let totalChapters = state.totalChapters,
                let lastReadChapter = state.lastReadChapter
            {
                totalChapters == Int(floor(lastReadChapter))
            } else if (chapterNum == nil || displayMode == .volume) && update.lastReadVolume != nil {
                update.lastReadVolume == state.totalVolumes
            } else {
                false
            }
            if readLastChapter {
                if state.finishReadDate == nil {
                    update.finishReadDate = Date()
                }
                update.status = .completed
            } else if state.status != .reading && state.status != .rereading {
                // if there's no start date, and the status is planning or null, set it to current date
                if state.startReadDate == nil && state.status == nil || state.status == .planning {
                    update.startReadDate = Date()
                }
                update.status = state.status == .completed ? .rereading : .reading
            }

            do {
                try await tracker.update(trackId: item.id, update: update)
            } catch {
                failed = true
                LogManager.logger.error("Failed to set tracker chapter as completed (\(tracker.id)): \(error)")
            }
        }
    }

    /// Set the page progress for trackers that support it.
    func setProgress(mangaId: MangaIdentifier, chapter: AidokuRunner.Chapter, progress: ChapterReadProgress) async {
        await setProgress(mangaId: mangaId, chapters: [chapter], progress: progress)
    }

    func setProgress(mangaId: MangaIdentifier, chapters: [AidokuRunner.Chapter], progress: ChapterReadProgress) async {
        let trackItems: [TrackItem] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTracks(
                mangaId: mangaId,
                context: context
            ).map { $0.toItem() }
        }

        var newUpdates: [PageTrackUpdate] = []

        for item in trackItems {
            guard let tracker = Self.getTracker(id: item.trackerId) as? PageTracker else {
                continue
            }
            for chapter in chapters {
                newUpdates.append(.init(
                    trackerId: tracker.id,
                    trackId: item.id,
                    chapterId: .init(
                        sourceKey: mangaId.sourceKey,
                        mangaKey: mangaId.mangaKey,
                        chapterKey: chapter.key
                    ),
                    progress: progress
                ))
            }
        }

        queuePageUpdates(newUpdates)
        await processPendingUpdates()
    }

    /// Register a new track item to a manga and save to the data store.
    func register(tracker: Tracker, manga: AidokuRunner.Manga, item: TrackSearchItem) async {
        let mangaId = manga.identifier
        let (highestReadNumber, earliestReadDate) = await CoreDataManager.shared.container.performBackgroundTask { context in
            (
                CoreDataManager.shared.getHighestReadNumber(
                    mangaId: mangaId,
                    context: context
                ),
                CoreDataManager.shared.getEarliestReadDate(
                    mangaId: mangaId,
                    context: context
                )
            )
        }
        do {
            let id = try await tracker.register(
                trackId: item.id,
                highestChapterRead: highestReadNumber,
                earliestReadDate: earliestReadDate
            )
            let trackItem = TrackItem(
                id: id ?? item.id,
                trackerId: tracker.id,
                mangaId: mangaId,
                title: item.title ?? manga.title,
                chapterOffset: 0
            )
            await TrackerManager.shared.saveTrackItem(item: trackItem)

            // Sync progress from tracker if enabled or is enhanced tracker
            if AppSettings.tracking.autoSyncFromTracker.get() || (tracker is EnhancedTracker) || (tracker is PageTracker) {
                await syncProgressFromTracker(tracker: tracker, trackItem: trackItem, manga: manga)
            } else {
                NotificationCenter.default.post(name: .syncTrackItem, object: trackItem)
            }
        } catch {
            LogManager.logger.error("Failed to register tracker \(tracker.id): \(error)")
        }
    }

    /// Saves a TrackItem to the data store.
    private func saveTrackItem(item: TrackItem) async {
        await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            CoreDataManager.shared.createTrack(
                id: item.id,
                trackerId: item.trackerId,
                mangaId: item.mangaId,
                title: item.title,
                chapterOffset: item.chapterOffset,
                context: context
            )
            do {
                try context.save()
            } catch {
                LogManager.logger.error("TrackManager.saveTrackItem(item:): \(error)")
            }
        }
        NotificationCenter.default.post(name: .updateTrackers, object: nil)
        NotificationCenter.default.post(name: .trackItemAdded, object: item)
    }

    /// Removes the TrackItem from the data store.
    func removeTrackItem(item: TrackItem) async {
        await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            self.removeTrackItem(item: item, context: context)
        }
    }

    /// Sets the chapter offset for a track item.
    func setTrackChapterOffset(item: TrackItem, chapterOffset: Int) async {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.setTrackChapterOffset(
                trackerId: item.trackerId,
                mangaId: item.mangaId,
                chapterOffset: chapterOffset,
                context: context
            )
            do {
                try context.save()
            } catch {
                LogManager.logger.error("TrackManager.setTrackChapterOffset(item:chapterOffset:): \(error)")
            }
        }
        NotificationCenter.default.post(name: .updateTrackers, object: nil)
    }

    nonisolated func removeTrackItem(item: TrackItem, context: NSManagedObjectContext) {
        CoreDataManager.shared.removeTrack(
            trackerId: item.trackerId,
            mangaId: item.mangaId,
            context: context
        )
        do {
            try context.save()
        } catch {
            LogManager.logger.error("TrackManager.removeTrackItem(item:): \(error)")
        }
        NotificationCenter.default.post(name: .updateTrackers, object: nil)
    }

    /// Checks if a manga is being tracked
    @MainActor
    func isTracking(mangaId: MangaIdentifier) -> Bool {
        CoreDataManager.shared.hasTrack(mangaId: mangaId)
    }

    /// Checks if there is a tracker that can be added to the given manga.
    func hasAvailableTrackers(mangaId: MangaIdentifier) async -> Bool {
        for tracker in Self.trackers {
            let canRegister = tracker.canRegister(mangaId: mangaId)
            if canRegister {
                return true
            }
        }
        return false
    }

    /// Sync progress from tracker to local history.
    func syncProgressFromTracker(
        tracker: Tracker,
        trackItem: TrackItem,
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter]? = nil
    ) async {
        if tracker is PageTracker {
            await syncPageTrackerHistory(
                tracker: tracker,
                manga: manga,
                chapters: chapters
            )
        } else {
            let chaptersToMark = await getChaptersToSyncProgressFromTracker(
                tracker: tracker,
                trackItem: trackItem,
                manga: manga,
                chapters: chapters
            )
            if !chaptersToMark.isEmpty {
                await HistoryManager.shared.addHistory(
                    mangaId: manga.identifier,
                    chapters: chaptersToMark,
                    skipTracker: tracker
                )
            }
        }
    }

    /// Sync progress with all linked trackers that support page progress.
    func syncPageTrackerHistory(
        tracker: Tracker? = nil,
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter]? = nil
    ) async {
        let chapters = if let chapters {
            chapters
        } else {
            await getChapters(manga: manga)
        }
        guard !chapters.isEmpty else { return }

        // fetch remote history from linked page trackers
        var result: [String: ChapterReadProgress] = [:]

        let trackItems: [TrackItem] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTracks(
                mangaId: manga.identifier,
                context: context
            ).map { $0.toItem() }
        }

        for item in trackItems {
            guard let targetTracker = Self.getTracker(id: item.trackerId) as? PageTracker else { continue }
            if let tracker, targetTracker.id != tracker.id {
                continue // if a specific tracker is provided, only sync that one
            }
            do {
                let batchProgress = try await targetTracker.getProgress(trackId: item.id, chapters: chapters)
                if result.isEmpty {
                    result = batchProgress
                } else {
                    // merge with the existing progress map, keeping newest
                    for (chapterKey, progress) in batchProgress {
                        if let existing = result[chapterKey] {
                            // replace if the new date is higher, otherwise keep existing
                            if let existingDate = existing.date, let newDate = progress.date {
                                if newDate > existingDate {
                                    result[chapterKey] = progress
                                }
                            }
                        } else {
                            result[chapterKey] = progress
                        }
                    }
                }
            } catch {
                LogManager.logger.error("Failed to get tracker progress (\(targetTracker.id)): \(error)")
            }
        }

        guard !result.isEmpty else { return }

        // create local history
        let (completed, progressed) = await CoreDataManager.shared.container.performBackgroundTask { [result] context in
            var completed: [String] = []
            var progressed: [String: Int] = [:]

            var lastRead = Date.distantPast

            for (chapterKey, progress) in result {
                let chapterId = ChapterIdentifier(
                    sourceKey: manga.sourceKey,
                    mangaKey: manga.key,
                    chapterKey: chapterKey
                )
                let existingHistory = CoreDataManager.shared.getHistory(
                    chapterId: chapterId,
                    context: context
                )
                if let existingDate = existingHistory?.dateRead, let newDate = progress.date, newDate <= existingDate {
                    // don't update if the existing history is newer than the tracker history
                    continue
                }
                // mark chapters as read
                if progress.completed {
                    if !(existingHistory?.completed ?? false) {
                        completed.append(chapterKey)
                        let readDate = progress.date ?? Date.now
                        lastRead = readDate > lastRead ? readDate : lastRead
                        CoreDataManager.shared.setCompleted(
                            chapterIds: [chapterId],
                            date: progress.date ?? Date(),
                            context: context
                        )
                    }
                } else if progress.page != 0 {
                    progressed[chapterKey] = progress.page
                    let readDate = progress.date ?? Date.now
                    lastRead = readDate > lastRead ? readDate : lastRead
                    CoreDataManager.shared.setProgress(
                        progress.page,
                        chapterId: chapterId,
                        dateRead: readDate,
                        completed: false,
                        context: context
                    )
                }
            }

            // mark manga as read only if history was updated
            if !completed.isEmpty || !progressed.isEmpty {
                CoreDataManager.shared.setRead(
                    mangaId: manga.identifier,
                    date: lastRead,
                    context: context
                )
            }

            try? context.save()

            return (completed, progressed)
        }

        // post notifications to update ui
        if !completed.isEmpty {
            NotificationCenter.default.post(
                name: .historyAdded,
                object: completed.map {
                    ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: $0)
                }
            )
        }
        for (chapterKey, page) in progressed {
            NotificationCenter.default.post(
                name: .historySet,
                object: (
                    ChapterIdentifier(
                        sourceKey: manga.sourceKey,
                        mangaKey: manga.key,
                        chapterKey: chapterKey
                    ),
                    page
                )
            )
        }
    }

    /// Add all applicable enhanced trackers to a given manga.
    func bindEnhancedTrackers(manga: AidokuRunner.Manga) async {
        for tracker in Self.trackers where tracker is EnhancedTracker {
            if tracker.canRegister(mangaId: manga.identifier) {
                let isTracking = await CoreDataManager.shared.container.performBackgroundTask { context in
                    CoreDataManager.shared.hasTrack(
                        trackerId: tracker.id,
                        mangaId: manga.identifier,
                        context: context
                    )
                }
                guard !isTracking else { continue }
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
        }
        await autoLinkTrackers(manga: manga)
    }

    /// Links a manga on every tracker the user is logged into that it isn't linked to yet.
    ///
    /// Only exact matches are linked. MangaDex is the manga itself on a MangaDex source, otherwise a
    /// search result with exactly the same title. AniList uses the AniList link on that MangaDex entry
    /// when there is one. Other trackers (and AniList without one) take a search result whose title
    /// is exactly the manga's title.
    func autoLinkTrackers(manga: AidokuRunner.Manga, force: Bool = false) async {
        guard AppSettings.tracking.autoLinkTrackers.get() else { return }
        let candidates = Self.trackers.filter { $0.isLoggedIn && !($0 is EnhancedTracker) && !($0 is PageTracker) }
        guard !candidates.isEmpty else { return }
        guard force || !autoLinkAttempted.contains(manga.identifier) else { return }
        autoLinkAttempted.insert(manga.identifier)

        let mangaId = manga.identifier
        let tracks: [TrackItem] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTracks(mangaId: mangaId, context: context).map { $0.toItem() }
        }
        let missing = candidates.filter { tracker in !tracks.contains { $0.trackerId == tracker.id } }
        guard !missing.isEmpty else { return }

        let mangadex = Self.mangadex
        let anilist = Self.anilist
        var match: MangaDexManga?
        if missing.contains(where: { $0.id == mangadex.id || $0.id == anilist.id }) {
            if let linkedId = tracks.first(where: { $0.trackerId == mangadex.id })?.id {
                match = try? await mangadex.api.getManga(id: linkedId)
            } else {
                match = await mangadex.findMatch(for: manga)
            }
        }

        for tracker in missing {
            var item: TrackSearchItem?
            if tracker.id == mangadex.id {
                item = match.map { TrackSearchItem(id: $0.id, title: $0.title, tracked: false) }
            } else {
                if tracker.id == anilist.id, let match, let aniListId = match.aniListId {
                    item = TrackSearchItem(id: String(aniListId), title: match.title, tracked: false)
                }
                if item == nil {
                    item = await exactSearchMatch(on: tracker, for: manga)
                }
            }
            guard let item else {
                LogManager.logger.info("Auto-link: no exact \(tracker.name) match for \(manga.title)")
                continue
            }
            await register(tracker: tracker, manga: manga, item: item)
        }
    }

    /// The first search result on a tracker whose title is exactly the manga's title.
    private func exactSearchMatch(on tracker: Tracker, for manga: AidokuRunner.Manga) async -> TrackSearchItem? {
        let wanted = MangaDexTracker.normalize(manga.title)
        guard !wanted.isEmpty, let results = try? await tracker.search(for: manga, includeNsfw: true) else { return nil }
        return results.first { MangaDexTracker.normalize($0.title ?? "") == wanted }
    }

    /// Runs auto-linking for every manga in the library. Returns how many were checked.
    func autoLinkLibrary() async -> Int {
        let library: [AidokuRunner.Manga] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getLibraryManga(context: context).compactMap { $0.manga?.toNewManga() }
        }
        for manga in library {
            await autoLinkTrackers(manga: manga, force: true)
        }
        return library.count
    }
}

extension TrackerManager {
    static func applyChapterOffset(to chapter: Float, offset: Int, maxChapters: Int?) -> Float {
        var adjusted = chapter + Float(offset)
        adjusted = max(0, adjusted)
        if let maxChapters {
            adjusted = min(adjusted, Float(maxChapters))
        }
        return adjusted
    }
}

extension TrackerManager {
    private func getChapters(manga: AidokuRunner.Manga) async -> [AidokuRunner.Chapter] {
        let inLibrary = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.hasLibraryManga(mangaId: manga.identifier, context: context)
        }
        if inLibrary {
            // load data from db
            return await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getChapters(
                    mangaId: manga.identifier,
                    context: context
                ).map {
                    $0.toNewChapter()
                }
            }
        } else {
            return (try? await SourceManager.shared.source(for: manga.sourceKey)?.getMangaUpdate(
                manga: manga,
                needsDetails: false,
                needsChapters: true
            ).chapters) ?? []
        }
    }

    func getChaptersToSyncProgressFromTracker(
        tracker: Tracker,
        trackItem: TrackItem,
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter]? = nil,
        currentHighestRead: Float? = nil
    ) async -> [AidokuRunner.Chapter] {
        guard
            let state = try? await tracker.getState(trackId: trackItem.id),
            case let trackerLastReadChapter = state.lastReadChapter,
            case let trackerLastReadVolume = state.lastReadVolume,
            (trackerLastReadChapter ?? 0) > 0 || (trackerLastReadVolume ?? 0) > 0
        else {
            return []
        }

        let chapters = if let chapters {
            chapters
        } else {
            await getChapters(manga: manga)
        }
        guard !chapters.isEmpty else { return [] }

        let currentHighestRead = if let currentHighestRead {
            currentHighestRead
        } else {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getHighestReadNumber(
                    mangaId: manga.identifier,
                    context: context
                ) ?? 0
            }
        }

        // Check for display mode
        let key = "Manga.chapterDisplayMode.\(manga.identifier)"
        let displayMode = ChapterTitleDisplayMode(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .default

        var chaptersToMark: [AidokuRunner.Chapter] = []

        // Determine what to sync based on tracker progress and forced mode
        if displayMode == .chapter {
            // Forced chapter mode: sync chapter progress
            if let trackerLastReadChapter {
                let offsetTrackerLastReadChapter = Self.applyChapterOffset(
                    to: trackerLastReadChapter,
                    offset: -trackItem.chapterOffset,
                    maxChapters: state.totalChapters
                )
                if offsetTrackerLastReadChapter > currentHighestRead {
                    chaptersToMark = chapters.filter { ($0.chapterNumber ?? $0.volumeNumber ?? 0) <= offsetTrackerLastReadChapter }
                }
            }
        } else if displayMode == .volume {
            // Forced volume mode: sync volume progress
            if let trackerLastReadVolume, trackerLastReadVolume > 0 && Float(trackerLastReadVolume) > currentHighestRead {
                chaptersToMark = chapters.filter { ($0.volumeNumber ?? $0.chapterNumber ?? 0) <= Float(trackerLastReadVolume) }
            }
        } else {
            // Default mode: sync both chapter and volume progress
            var checkedForChapters = false
            if let trackerLastReadChapter {
                let offsetTrackerLastReadChapter = Self.applyChapterOffset(
                    to: trackerLastReadChapter,
                    offset: -trackItem.chapterOffset,
                    maxChapters: state.totalChapters
                )
                if offsetTrackerLastReadChapter > currentHighestRead {
                    // find all chapters with a chapter number less than or equal to the last tracker chapter
                    chaptersToMark = chapters.filter {
                        // floor the chapter number so partial chapters are marked (e.g. 10.1 and 10.2 will be marked if the tracker is at 10)
                        if let chapter = $0.chapterNumber, floor(chapter) <= offsetTrackerLastReadChapter {
                            true
                        } else {
                            false
                        }
                    }
                    checkedForChapters = true
                }
            }
            // otherwise, if we didn't find any chapters, try using the volume number instead
            // note: ignores the case where we skipped checking chapters due to currentHighestRead <= trackerLastReadChapter (#753)
            let foundNoChapters = checkedForChapters && chaptersToMark.isEmpty
            if let trackerLastReadVolume, trackerLastReadVolume > 0 && (foundNoChapters || trackerLastReadChapter == nil) {
                // find all chapters with a volume number less than or equal to the last tracker volume
                chaptersToMark = chapters.filter {
                    if let volume = $0.volumeNumber, volume <= Float(trackerLastReadVolume) {
                        true
                    } else {
                        false
                    }
                }
            }
        }

        return chaptersToMark
    }
}

// MARK: Tracking State
extension TrackerManager {
    func processPendingUpdates() async {
        guard !trackingState.pendingPageUpdates.isEmpty else { return }

        if let pageUpdateTask {
            await pageUpdateTask.value
            return
        }

        pageUpdateTask = Task {
            var stillPending: [PageTrackUpdate] = []
            var successes = 0

            for var update in trackingState.pendingPageUpdates {
                guard let tracker = TrackerManager.getTracker(id: update.trackerId) as? PageTracker else {
                    continue // tracker no longer exists, remove the update
                }
                do {
                    try await tracker.setProgress(
                        trackId: update.trackId,
                        chapterId: update.chapterId,
                        progress: update.progress
                    )
                    if update.failCount > 0 {
                        successes += 1
                    }
                } catch {
                    LogManager.logger.error("Failed to set tracker progress (\(tracker.id)): \(error)")
                    update.failCount += 1
                    if update.failCount >= 3 {
                        LogManager.logger.warn("Removing failed page update after 3 attempts: \(update)")
                        continue // remove update after three failed attempts (initial + two retries)
                    }
                    stillPending.append(update)
                }
            }

            if successes > 0 {
                LogManager.logger.info("Processed \(successes) previously failed page tracker update\(successes > 1 ? "s" : "")")
            }

            trackingState.pendingPageUpdates = stillPending
            savePageTrackingState()
            pageUpdateTask = nil
        }
    }

    private func savePageTrackingState() {
        let data = try? JSONEncoder().encode(trackingState)
        if let data {
            UserDefaults.standard.set(data, forKey: "Tracker.pageTrackingState")
        }
    }

    private func queuePageUpdates(_ updates: [PageTrackUpdate]) {
        // merge new updates into existing failed updates, preserving the latest ones
        for update in updates {
            // remove any old update, assuming it's not as recent as the new one
            let existingUpdateIndex = trackingState.pendingPageUpdates.firstIndex(where: {
                $0.trackerId == update.trackerId && $0.trackId == update.trackId && $0.chapterId == update.chapterId
            })
            if let existingUpdateIndex {
                trackingState.pendingPageUpdates.remove(at: existingUpdateIndex)
            }
            // add new update
            trackingState.pendingPageUpdates.append(update)
        }
        savePageTrackingState()
    }
}

// MARK: - Offline queue and sync on app open
extension TrackerManager {
    private func setPendingPush(mangaId: MangaIdentifier, pending: Bool) {
        let changed = pending ? pendingPushes.insert(mangaId).inserted : pendingPushes.remove(mangaId) != nil
        if changed {
            UserDefaults.standard.set(try? JSONEncoder().encode(pendingPushes), forKey: "Tracker.pendingPushes")
        }
    }

    /// Resends the latest read chapter of every manga whose tracker update failed earlier.
    func flushPendingPushes() async {
        for mangaId in pendingPushes {
            let highest = await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getHighestReadNumber(mangaId: mangaId, context: context)
            }
            guard let highest, highest > 0 else {
                setPendingPush(mangaId: mangaId, pending: false)
                continue
            }
            // setCompleted clears the entry on success and keeps it if it fails again
            await setCompleted(mangaId: mangaId, chapter: AidokuRunner.Chapter(key: "", chapterNumber: highest))
        }
        await processPendingUpdates()
    }

    /// Sends tracker updates that couldn't be sent earlier (e.g. while offline). Runs when the app opens.
    func flushOnAppOpen() async {
        guard syncTask == nil, Date().timeIntervalSince(lastAppOpenSync) > 120 else { return }
        lastAppOpenSync = Date()
        if Self.mangadex.isLoggedIn {
            await Self.mangadex.api.checkLogin()
        }
        await flushPendingPushes()
    }

    /// Brings the library up to date with the trackers: sends anything still unsent, adds followed
    /// titles (if turned on), then marks chapters read that were read elsewhere. Runs with every
    /// library refresh, or joins the sync already running. Returns how many titles were added.
    @discardableResult
    func syncFromTrackers() async -> Int {
        if let syncTask {
            return await syncTask.value
        }
        let task = Task { () -> Int in
            // keep going for a while if the app is put in the background mid-sync
            let background = await BackgroundActivity.begin(name: "Tracker sync")
            defer { Task { await background.end() } }

            if Self.mangadex.isLoggedIn {
                await Self.mangadex.api.checkLogin()
            }
            await flushPendingPushes()
            let added = await importFollowsIfEnabled()
            await pullAniListProgress()
            await pullMangaDexReadChapters()
            await pullOtherTrackersProgress()
            return added
        }
        syncTask = task
        let added = await task.value
        syncTask = nil
        return added
    }

    private func allTrackItems(trackerId: String) async -> [TrackItem] {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTracks(context: context)
                .filter { $0.trackerId == trackerId }
                .map { $0.toItem() }
        }
    }

    /// Marks chapters read locally up to each title's progress on the trackers without a bulk
    /// progress request (one request per linked title).
    private func pullOtherTrackersProgress() async {
        let trackers = Self.trackers.filter {
            $0.isLoggedIn && !($0 is EnhancedTracker) && !($0 is PageTracker)
                && $0.id != Self.anilist.id && $0.id != Self.mangadex.id
        }
        for tracker in trackers {
            for item in await allTrackItems(trackerId: tracker.id) {
                let mangaId = item.mangaId
                let manga = await CoreDataManager.shared.container.performBackgroundTask { context in
                    CoreDataManager.shared.hasLibraryManga(mangaId: mangaId, context: context)
                        ? CoreDataManager.shared.getManga(mangaId: mangaId, context: context)?.toNewManga()
                        : nil
                }
                guard let manga else { continue }
                await syncProgressFromTracker(tracker: tracker, trackItem: item, manga: manga)
            }
        }
    }

    /// Marks chapters read locally up to each title's AniList progress (one request for the whole list).
    private func pullAniListProgress() async {
        let anilist = Self.anilist
        guard anilist.isLoggedIn else { return }
        let items = await allTrackItems(trackerId: anilist.id)
        guard !items.isEmpty, let progress = try? await anilist.api.getMangaProgress() else { return }

        for item in items {
            guard let mediaId = Int(item.id), let remote = progress[mediaId], remote > 0 else { continue }
            let mangaId = item.mangaId
            let displayMode = ChapterTitleDisplayMode(
                rawValue: UserDefaults.standard.integer(forKey: "Manga.chapterDisplayMode.\(mangaId)")
            ) ?? .default
            guard displayMode != .volume else { continue }
            let target = Float(remote - item.chapterOffset)

            let chapters: [AidokuRunner.Chapter] = await CoreDataManager.shared.container.performBackgroundTask { context in
                let highest = CoreDataManager.shared.getHighestReadNumber(mangaId: mangaId, context: context) ?? 0
                guard target > highest else { return [] }
                return CoreDataManager.shared.getChapters(mangaId: mangaId, context: context)
                    .map { $0.toNewChapter() }
                    .filter {
                        guard let number = $0.chapterNumber else { return false }
                        return number > highest && floor(number) <= target
                    }
            }
            if !chapters.isEmpty {
                await HistoryManager.shared.addHistory(mangaId: mangaId, chapters: chapters, skipTracker: anilist)
            }
        }
    }

    /// Marks chapters read locally that were read on MangaDex, for titles from a MangaDex source
    /// (where chapter keys are MangaDex chapter ids).
    private func pullMangaDexReadChapters() async {
        let mangadex = Self.mangadex
        guard mangadex.isLoggedIn else { return }
        let items = await allTrackItems(trackerId: mangadex.id)
            .filter { MangaDexTracker.isMangaDexSource($0.mangaId.sourceKey) }
        guard !items.isEmpty, let read = try? await mangadex.api.getReadChapters(ids: items.map(\.id)) else { return }

        for item in items {
            guard let readIds = read[item.id], !readIds.isEmpty else { continue }
            let mangaId = item.mangaId
            let chapters: [AidokuRunner.Chapter] = await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getChapters(mangaId: mangaId, context: context).compactMap { object in
                    let key = object.id
                    guard readIds.contains(key) else { return nil }
                    let history = CoreDataManager.shared.getHistory(
                        chapterId: .init(sourceKey: mangaId.sourceKey, mangaKey: mangaId.mangaKey, chapterKey: key),
                        context: context
                    )
                    return history?.completed == true ? nil : object.toNewChapter()
                }
            }
            if !chapters.isEmpty {
                await HistoryManager.shared.addHistory(mangaId: mangaId, chapters: chapters, skipTracker: mangadex)
            }
        }
    }
}

// MARK: - Import follows
extension TrackerManager {
    /// Adds titles from the user's AniList and MangaDex lists to the library, as chosen in settings
    /// (only Plan to Read, every list, or off). Returns how many titles were added.
    ///
    /// Each title is looked up on the preferred source and linked only to the tracker it came from;
    /// nothing is written to any tracker. A title is imported once, so removing it from the library
    /// sticks. Titles not found are retried after a week.
    @discardableResult
    func importFollowsIfEnabled() async -> Int {
        // the old on/off "Add MangaDex Follows" setting imported every follow
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "Tracking.importMangaDexFollows") != nil {
            if defaults.bool(forKey: "Tracking.importMangaDexFollows") {
                defaults.set(ImportFollowsMode.all.rawValue, forKey: AppSettings.tracking.importFollows.key)
            }
            defaults.removeObject(forKey: "Tracking.importMangaDexFollows")
            defaults.removeObject(forKey: "Tracker.mangadexImportSkipped")
        }
        let mode = ImportFollowsMode(rawValue: AppSettings.tracking.importFollows.get()) ?? .off
        guard mode != .off else { return 0 }
        let planningOnly = mode == .planToRead
        var added = 0

        let anilist = Self.anilist
        if anilist.isLoggedIn, let entries = try? await anilist.api.getListEntries(planningOnly: planningOnly) {
            let titles = Dictionary(entries.map { (String($0.id), $0.titles) }, uniquingKeysWith: { first, _ in first })
            added += await importFollows(from: anilist, ids: entries.map { String($0.id) }) { titles[$0] }
        }

        let mangadex = Self.mangadex
        if mangadex.isLoggedIn, let statuses = try? await mangadex.api.getAllStatuses() {
            let ids = statuses.filter { !planningOnly || $0.value == "plan_to_read" }.map(\.key)
            added += await importFollows(from: mangadex, ids: ids) { id in
                try? await mangadex.api.getManga(id: id).allTitles
            }
        }
        return added
    }

    static func importSeenKey(_ trackerId: String) -> String { "Tracker.importSeen.\(trackerId)" }
    static func importSkippedKey(_ trackerId: String) -> String { "Tracker.importSkipped.\(trackerId)" }

    private func importFollows(
        from tracker: Tracker,
        ids: [String],
        titles: (String) async -> [String]?
    ) async -> Int {
        let sources = await SourceManager.shared.getLoadedSources()
        let mangaDexSource = sources.first { MangaDexTracker.isMangaDexSource($0.key) }
        let preferredKey = AppSettings.tracking.primarySource.get()
        let preferred = preferredKey.isEmpty ? mangaDexSource : sources.first { $0.key == preferredKey }
        guard preferred != nil || mangaDexSource != nil else { return 0 }
        let fromMangaDex = tracker.id == Self.mangadex.id

        let seenKey = Self.importSeenKey(tracker.id)
        let skippedKey = Self.importSkippedKey(tracker.id)
        var seen = Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? [])
        var skipped = UserDefaults.standard.dictionary(forKey: skippedKey) as? [String: Date] ?? [:]
        let linked = Set(await allTrackItems(trackerId: tracker.id).map(\.id))
        seen.formUnion(linked)

        let pending = ids.filter { id in
            !seen.contains(id) && (skipped[id].map { Date().timeIntervalSince($0) > 7 * 24 * 3600 } ?? true)
        }
        var added = 0
        for id in pending {
            guard let names = await titles(id), !names.isEmpty else { continue } // network error: try next sync

            var manga: AidokuRunner.Manga?
            if let preferred {
                if fromMangaDex && MangaDexTracker.isMangaDexSource(preferred.key) {
                    manga = AidokuRunner.Manga(sourceKey: preferred.key, key: id, title: names[0])
                } else {
                    manga = await findOnSource(preferred, titles: names)
                }
            }
            // a MangaDex follow can always come from the MangaDex source itself
            if manga == nil, fromMangaDex, let mangaDexSource {
                manga = AidokuRunner.Manga(sourceKey: mangaDexSource.key, key: id, title: names[0])
            }
            guard let manga else {
                skipped[id] = Date()
                UserDefaults.standard.set(skipped, forKey: skippedKey)
                continue
            }

            let mangaId = manga.identifier
            let (inLibrary, tracked) = await CoreDataManager.shared.container.performBackgroundTask { context in
                (
                    CoreDataManager.shared.hasLibraryManga(mangaId: mangaId, context: context),
                    CoreDataManager.shared.getTracks(mangaId: mangaId, context: context)
                        .contains { $0.trackerId == tracker.id }
                )
            }
            if !inLibrary {
                // link the known id below, instead of auto-linking guessing by title
                autoLinkAttempted.insert(mangaId)
                await MangaManager.shared.addToLibrary(manga: manga, fetchMangaDetails: true)
                added += 1
            }
            if !tracked {
                await register(tracker: tracker, manga: manga, item: TrackSearchItem(id: id, title: names[0], tracked: true))
            }

            seen.insert(id)
            skipped.removeValue(forKey: id)
            UserDefaults.standard.set(Array(seen), forKey: seenKey)
            UserDefaults.standard.set(skipped, forKey: skippedKey)
        }
        UserDefaults.standard.set(Array(seen), forKey: seenKey)
        return added
    }

    /// The first search result on a source whose title exactly matches one of the given titles.
    private func findOnSource(_ source: AidokuRunner.Source, titles: [String]) async -> AidokuRunner.Manga? {
        let wanted = Set(titles.map(MangaDexTracker.normalize).filter { !$0.isEmpty })
        // search with the first few titles (main, English, romanized)
        for query in titles.prefix(4) {
            guard let result = try? await source.getSearchMangaList(query: query, page: 1, filters: []) else { continue }
            if let match = result.entries.first(where: { wanted.contains(MangaDexTracker.normalize($0.title)) }) {
                return match
            }
        }
        return nil
    }
}
