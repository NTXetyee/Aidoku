//
//  CredentialLoginView.swift
//  Aidoku
//

import SwiftUI

/// Login form for trackers that sign in with typed credentials (see `CredentialTracker`).
struct CredentialLoginView: View {
    let tracker: CredentialTracker
    let onLogin: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var loggingIn = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(tracker.credentialFields) { field in
                        Group {
                            if field.isSecure {
                                SecureField(field.title, text: binding(field.id))
                            } else {
                                TextField(field.title, text: binding(field.id))
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(contentType(for: field))
                    }
                } footer: {
                    if let help = tracker.credentialHelp {
                        Text(help)
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(tracker.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("CANCEL")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if loggingIn {
                        ProgressView()
                    } else {
                        Button("Log In") { submit() }
                            .disabled(tracker.credentialFields.contains { (values[$0.id] ?? "").isEmpty })
                    }
                }
            }
        }
    }

    private func contentType(for field: CredentialField) -> UITextContentType? {
        switch field.id {
            case "username": .username
            case "password": .password
            default: nil
        }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding { values[key, default: ""] } set: { values[key] = $0 }
    }

    private func submit() {
        loggingIn = true
        errorMessage = nil
        Task {
            do {
                try await tracker.login(values: values)
                loggingIn = false
                onLogin()
            } catch {
                loggingIn = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
