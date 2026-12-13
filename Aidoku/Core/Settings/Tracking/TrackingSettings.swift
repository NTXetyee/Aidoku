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
            autoLinkTrackers,
            importFollows,
            primarySource
        ]
    }

    let updateAfterReading = SettingsKey<Bool>("Tracking.updateAfterReading", default: true)
    let autoSyncFromTracker = SettingsKey<Bool>("Tracking.autoSyncFromTracker", default: false)
    /// Link titles added to the library on every logged-in tracker (key kept from an earlier version).
    let autoLinkTrackers = SettingsKey<Bool>("Tracking.autoLinkMangaDex", default: true)
    /// Which tracker lists are added to the library: an `ImportFollowsMode` raw value.
    let importFollows = SettingsKey<String>("Tracking.importFollows", default: ImportFollowsMode.off.rawValue)
    /// Source that imported titles are added from. Empty means none is picked, and nothing is imported.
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
            case .all: "Whole List"
        }
    }
}
