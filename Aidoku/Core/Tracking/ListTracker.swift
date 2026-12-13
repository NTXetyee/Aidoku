//
//  ListTracker.swift
//  Aidoku
//
//  A tracker that can list every manga on the user's list in a few requests, so the library
//  can be filled from it and read progress pulled from it without one request per title.
//

import Foundation

/// One title on the user's list on a tracker.
struct TrackerListEntry: Sendable {
    /// The id the title is linked by in Aidoku (stored as the track item's id).
    let trackId: String
    /// The title's names, main title first.
    let titles: [String]
    /// Whether the title is on the user's Plan to Read list.
    let planning: Bool
    /// Chapters read, as recorded on the tracker.
    let chaptersRead: Int?
}

protocol ListTracker: Tracker {
    /// Every manga on the user's list.
    func getListEntries() async throws -> [TrackerListEntry]
}

extension AniListTracker: ListTracker {
    func getListEntries() async throws -> [TrackerListEntry] {
        try await api.getListEntries()
    }
}

extension MyAnimeListTracker: ListTracker {
    func getListEntries() async throws -> [TrackerListEntry] {
        try await api.getListEntries()
    }
}

extension ShikimoriTracker: ListTracker {
    func getListEntries() async throws -> [TrackerListEntry] {
        try await api.getListEntries()
    }
}

extension BangumiTracker: ListTracker {
    func getListEntries() async throws -> [TrackerListEntry] {
        try await api.getListEntries()
    }
}

extension MangaBakaTracker: ListTracker {
    func getListEntries() async throws -> [TrackerListEntry] {
        try await api.getListEntries()
    }
}
