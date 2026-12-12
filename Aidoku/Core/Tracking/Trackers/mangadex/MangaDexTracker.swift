//
//  MangaDexTracker.swift
//  Aidoku
//
//  Syncs reading status, read chapters and ratings to a MangaDex account.
//  Titles read from the MangaDex source are linked automatically; other sources can be linked by search.
//

import AidokuRunner
import Foundation

final class MangaDexTracker: CredentialTracker {
    let id = "mangadex"
    let name = "MangaDex"
    let icon = PlatformImage(named: "mangadex")

    let api = MangaDexApi()

    var isLoggedIn: Bool {
        api.hasCredentials
    }

    let credentialFields = [
        CredentialField(id: "username", title: "Username"),
        CredentialField(id: "password", title: "Password", isSecure: true),
        CredentialField(id: "clientId", title: "Client ID"),
        CredentialField(id: "clientSecret", title: "Client Secret", isSecure: true)
    ]

    let credentialHelp: String? = """
        Create a personal API client at mangadex.org → Settings → API Clients, \
        then enter its client ID and secret with your account's username and password.
        """

    /// Whether a source key belongs to a MangaDex source, where manga keys are MangaDex ids.
    static func isMangaDexSource(_ sourceKey: String) -> Bool {
        sourceKey.lowercased().contains("mangadex")
    }

    func login(values: [String: String]) async throws {
        func value(_ key: String) -> String {
            (values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let credentials = MangaDexCredentials(
            username: value("username"),
            password: values["password"] ?? "",
            clientId: value("clientId"),
            clientSecret: value("clientSecret")
        )
        try await api.login(credentials)
    }

    func logout() async throws {
        await api.logout()
    }

    func getTrackerInfo() -> TrackerInfo {
        .init(supportedStatuses: TrackStatus.defaultStatuses, scoreType: .tenPoint)
    }

    func register(trackId: String, highestChapterRead: Float?, earliestReadDate: Date?) async throws -> String? {
        let status = try await api.getStatus(id: trackId)
        if status == nil {
            try await api.setStatus(id: trackId, status: highestChapterRead != nil ? "reading" : "plan_to_read")
        }
        if let highestChapterRead, highestChapterRead > 0 {
            try await markRead(id: trackId, upToChapter: highestChapterRead)
        }
        return nil
    }

    func update(trackId: String, update: TrackUpdate) async throws {
        if let status = update.status, let value = Self.mangaDexStatus(status) {
            try await api.setStatus(id: trackId, status: value)
        }
        if let score = update.score, score > 0 {
            try await api.setRating(id: trackId, rating: score)
        }
        if let chapter = update.lastReadChapter, chapter > 0 {
            try await markRead(id: trackId, upToChapter: chapter)
        } else if let volume = update.lastReadVolume, volume > 0 {
            try await markRead(id: trackId, upToVolume: volume)
        }
    }

    func getState(trackId: String) async throws -> TrackState {
        async let status = api.getStatus(id: trackId)
        async let read = api.getReadChapters(id: trackId)
        async let rating = api.getRating(id: trackId)
        async let manga = try? api.getManga(id: trackId)

        let readIds = try await read
        var chapters = try await api.getChapters(id: trackId)
        if !readIds.isSubset(of: Set(chapters.flatMap(\.ids))) {
            chapters = try await api.getChapters(id: trackId, forceRefresh: true)
        }
        let readChapters = chapters.filter { !readIds.isDisjoint(with: $0.ids) }

        let details = await manga
        let statusValue = try await status
        let ratingValue = try await rating
        let finished = details?.attributes.status == "completed"

        return TrackState(
            score: ratingValue,
            status: statusValue.flatMap(Self.trackStatus),
            lastReadChapter: readChapters.compactMap(\.number).max(),
            lastReadVolume: readChapters.compactMap(\.volume).max(),
            totalChapters: finished ? details?.attributes.lastChapter.flatMap(Float.init).map { Int(floor($0)) } : nil,
            totalVolumes: finished ? details?.attributes.lastVolume.flatMap(Float.init).map { Int(floor($0)) } : nil
        )
    }

    func getUrl(trackId: String) -> URL? {
        URL(string: "https://mangadex.org/title/\(trackId)")
    }

    func search(for manga: AidokuRunner.Manga, includeNsfw: Bool) async throws -> [TrackSearchItem] {
        if Self.isMangaDexSource(manga.sourceKey), let item = try? await api.getManga(id: manga.key) {
            return [searchItem(item, tracked: true)]
        }
        return try await search(title: manga.title, includeNsfw: includeNsfw)
    }

    func search(title: String, includeNsfw: Bool) async throws -> [TrackSearchItem] {
        // accept a pasted mangadex.org/title/<id> link
        if let url = URL(string: title), url.host?.hasSuffix("mangadex.org") == true {
            let parts = url.pathComponents
            if let index = parts.firstIndex(of: "title"), index + 1 < parts.count,
               let item = try? await api.getManga(id: parts[index + 1]) {
                return [searchItem(item, tracked: false)]
            }
        }
        return try await api.search(title: title, includeNsfw: includeNsfw).map { searchItem($0, tracked: false) }
    }

    /// Finds the MangaDex id for a manga: its own key on a MangaDex source, otherwise a search
    /// result whose title matches exactly.
    func findMatch(for manga: AidokuRunner.Manga) async -> MangaDexManga? {
        if Self.isMangaDexSource(manga.sourceKey) {
            return try? await api.getManga(id: manga.key)
        }
        guard let results = try? await api.search(title: manga.title, includeNsfw: true) else { return nil }
        let wanted = Self.normalize(manga.title)
        return results.first { $0.allTitles.contains { Self.normalize($0) == wanted } }
    }
}

extension MangaDexTracker {
    private func markRead(id: String, upToChapter chapter: Float) async throws {
        var chapters = try await api.getChapters(id: id)
        if !chapters.contains(where: { ($0.number ?? 0) >= chapter }) {
            // a chapter newer than the cached list was just read
            chapters = try await api.getChapters(id: id, forceRefresh: true)
        }
        try await markRead(id: id, chapters: chapters.filter { ($0.number ?? .infinity) <= chapter })
    }

    private func markRead(id: String, upToVolume volume: Int) async throws {
        let chapters = try await api.getChapters(id: id)
        try await markRead(id: id, chapters: chapters.filter { ($0.volume ?? .max) <= volume })
    }

    private func markRead(id: String, chapters: [MangaDexChapterEntry]) async throws {
        let read = try await api.getReadChapters(id: id)
        let missing = chapters.filter { read.isDisjoint(with: $0.ids) }.compactMap(\.ids.first)
        if !missing.isEmpty {
            try await api.markRead(id: id, chapterIds: missing)
        }
    }

    private func searchItem(_ manga: MangaDexManga, tracked: Bool) -> TrackSearchItem {
        let publishing: PublishingStatus = switch manga.attributes.status {
            case "ongoing": .ongoing
            case "completed": .completed
            case "hiatus": .hiatus
            case "cancelled": .cancelled
            default: .unknown
        }
        let type: MediaType = switch manga.attributes.originalLanguage {
            case "ko": .manhwa
            case "zh", "zh-hk": .manhua
            case "ja": .manga
            default: .unknown
        }
        let description = manga.attributes.description?.value
        return TrackSearchItem(
            id: manga.id,
            title: manga.title,
            coverUrl: manga.coverUrl,
            description: description?["en"] ?? description?.values.first,
            status: publishing,
            type: type,
            tracked: tracked
        )
    }

    static func normalize(_ title: String) -> String {
        title.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func mangaDexStatus(_ status: TrackStatus) -> String? {
        switch status {
            case .reading: "reading"
            case .planning: "plan_to_read"
            case .completed: "completed"
            case .paused: "on_hold"
            case .dropped: "dropped"
            case .rereading: "re_reading"
            default: nil
        }
    }

    static func trackStatus(_ value: String) -> TrackStatus? {
        switch value {
            case "reading": .reading
            case "plan_to_read": .planning
            case "completed": .completed
            case "on_hold": .paused
            case "dropped": .dropped
            case "re_reading": .rereading
            default: nil
        }
    }
}
