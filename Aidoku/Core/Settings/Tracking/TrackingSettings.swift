//
//  TrackingSettings.swift
//  Aidoku
//
//  Created by skitty on 8/29/26.
//

struct TrackingSettings: Sendable {
    var keys: [any SettingsDefault] {
        [
            updateAfterReading,
            autoSyncFromTracker,
            autoLinkMangaDex,
            syncOnAppOpen,
            importFollows,
            primarySource
        ]
    }

    let updateAfterReading = SettingsKey<Bool>("Tracking.updateAfterReading", default: true)
    let autoSyncFromTracker = SettingsKey<Bool>("Tracking.autoSyncFromTracker", default: false)
    let autoLinkMangaDex = SettingsKey<Bool>("Tracking.autoLinkMangaDex", default: true)
    let syncOnAppOpen = SettingsKey<Bool>("Tracking.syncOnAppOpen", default: true)
    /// Which tracker lists are added to the library: an `ImportFollowsMode` raw value.
    let importFollows = SettingsKey<String>("Tracking.importFollows", default: ImportFollowsMode.off.rawValue)
    /// Preferred source that imported titles are added from. Empty means the MangaDex source.
    let primarySource = SettingsKey<String>("Tracking.primarySource", default: "")
}

enum ImportFollowsMode: String, CaseIterable, Sendable {
    case off
    case planToRead
    case all

    var title: String {
        switch self {
            case .off: "Off"
            case .planToRead: "Plan to Read Only"
            case .all: "All Follows"
        }
    }
}
