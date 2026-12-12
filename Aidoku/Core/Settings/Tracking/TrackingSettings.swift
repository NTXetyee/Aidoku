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
            mirrorMangaDexLists,
            importMangaDexFollows,
            primarySource
        ]
    }

    let updateAfterReading = SettingsKey<Bool>("Tracking.updateAfterReading", default: true)
    let autoSyncFromTracker = SettingsKey<Bool>("Tracking.autoSyncFromTracker", default: false)
    let autoLinkMangaDex = SettingsKey<Bool>("Tracking.autoLinkMangaDex", default: true)
    let syncOnAppOpen = SettingsKey<Bool>("Tracking.syncOnAppOpen", default: true)
    let mirrorMangaDexLists = SettingsKey<Bool>("Tracking.mirrorMangaDexLists", default: true)
    let importMangaDexFollows = SettingsKey<Bool>("Tracking.importMangaDexFollows", default: false)
    /// Source that titles imported from MangaDex are added from. Empty means the MangaDex source.
    let primarySource = SettingsKey<String>("Tracking.primarySource", default: "")
}
