//
//  CredentialTracker.swift
//  Aidoku
//

import Foundation

/// A tracker that logs in with values typed into a form, for services without a usable OAuth flow.
protocol CredentialTracker: Tracker {
    /// The fields shown on the login form.
    var credentialFields: [CredentialField] { get }
    /// Text shown under the form, e.g. where to get the values.
    var credentialHelp: String? { get }
    /// Log in with the values entered, keyed by field id. Throws with a readable message on failure.
    func login(values: [String: String]) async throws
}

struct CredentialField: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    var isSecure = false
}
