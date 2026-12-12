//
//  BackgroundActivity.swift
//  Aidoku
//

import UIKit

/// Asks iOS for extra time to finish work after the app moves to the background.
@MainActor
final class BackgroundActivity {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    static func begin(name: String) -> BackgroundActivity {
        let activity = BackgroundActivity()
        activity.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak activity] in
            // out of time: iOS suspends the app, and the work resumes when it's opened again
            activity?.end()
        }
        return activity
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
