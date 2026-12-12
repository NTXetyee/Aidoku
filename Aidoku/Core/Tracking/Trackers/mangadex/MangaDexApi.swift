//
//  MangaDexApi.swift
//  Aidoku
//
//  MangaDex personal API client (https://api.mangadex.org/docs/02-authentication/personal-clients/).
//  The four login values are kept in the keychain.
//

import Foundation
import Security

actor MangaDexApi {
    static let baseUrl = "https://api.mangadex.org"
    static let authUrl = "https://auth.mangadex.org/realms/mangadex/protocol/openid-connect/token"

    private static let keychainService = "app.aidoku.tracker.mangadex"

    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private var accessToken: String?
    private var refreshToken: String?
    private var expiry = Date.distantPast

    private var aggregateCache: [String: (date: Date, chapters: [MangaDexChapterEntry])] = [:]

    // MARK: Credentials

    nonisolated var hasCredentials: Bool {
        Self.loadCredentials() != nil
    }

    func login(_ credentials: MangaDexCredentials) async throws {
        let response = try await requestToken(form: [
            "grant_type": "password",
            "username": credentials.username,
            "password": credentials.password,
            "client_id": credentials.clientId,
            "client_secret": credentials.clientSecret
        ])
        Self.saveCredentials(credentials)
        loginRejected = false
        apply(response)
    }

    func logout() {
        accessToken = nil
        refreshToken = nil
        expiry = .distantPast
        aggregateCache = [:]
        Self.deleteCredentials()
    }

    private func apply(_ response: MangaDexTokenResponse) {
        accessToken = response.accessToken
        refreshToken = response.refreshToken ?? refreshToken
        expiry = Date().addingTimeInterval(TimeInterval(response.expiresIn ?? 900) - 30)
    }

    private func validToken() async throws -> String {
        if let accessToken, Date() < expiry {
            return accessToken
        }
        guard let credentials = Self.loadCredentials() else {
            throw MangaDexError.notLoggedIn
        }
        if let refreshToken,
           let response = try? await requestToken(form: [
               "grant_type": "refresh_token",
               "refresh_token": refreshToken,
               "client_id": credentials.clientId,
               "client_secret": credentials.clientSecret
           ]) {
            apply(response)
        } else {
            try await login(credentials)
        }
        guard let accessToken else { throw MangaDexError.notLoggedIn }
        return accessToken
    }

    private func requestToken(form: [String: String]) async throws -> MangaDexTokenResponse {
        var request = URLRequest(url: URL(string: Self.authUrl)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncoded()
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw MangaDexError.loginFailed(String(data: data, encoding: .utf8) ?? "")
        }
        return try decoder.decode(MangaDexTokenResponse.self, from: data)
    }

    // MARK: Requests

    private func send(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        body: (any Encodable)? = nil,
        authorized: Bool = true
    ) async throws -> Data {
        var components = URLComponents(string: Self.baseUrl + path)!
        if !query.isEmpty {
            components.queryItems = query
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        if authorized {
            request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try encoder.encode(body)
        }
        var (data, response) = try await URLSession.shared.data(for: request)
        var status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 && authorized {
            // token revoked or expired early: log in again once
            accessToken = nil
            refreshToken = nil
            request.setValue("Bearer \(try await validToken())", forHTTPHeaderField: "Authorization")
            (data, response) = try await URLSession.shared.data(for: request)
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        guard (200..<300).contains(status) else {
            throw MangaDexError.requestFailed(status, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private static let contentRatings = ["safe", "suggestive", "erotica", "pornographic"].map {
        URLQueryItem(name: "contentRating[]", value: $0)
    }

    // MARK: Reads

    func getManga(id: String) async throws -> MangaDexManga {
        let data = try await send(
            "GET", "/manga/\(id)",
            query: [URLQueryItem(name: "includes[]", value: "cover_art")],
            authorized: false
        )
        return try decoder.decode(MangaDexMangaResponse.self, from: data).data
    }

    func search(title: String, includeNsfw: Bool) async throws -> [MangaDexManga] {
        var query = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "limit", value: "20"),
            URLQueryItem(name: "includes[]", value: "cover_art"),
            URLQueryItem(name: "order[relevance]", value: "desc")
        ]
        query += includeNsfw ? Self.contentRatings : Array(Self.contentRatings.prefix(2))
        let data = try await send("GET", "/manga", query: query, authorized: false)
        return try decoder.decode(MangaDexMangaListResponse.self, from: data).data
    }

    /// Every followed title's reading status, keyed by MangaDex id.
    func getAllStatuses() async throws -> [String: String] {
        struct Response: Codable { let statuses: LenientDictionary<String> }
        let data = try await send("GET", "/manga/status")
        return try decoder.decode(Response.self, from: data).statuses.value
    }

    func getStatus(id: String) async throws -> String? {
        let data = try await send("GET", "/manga/\(id)/status")
        return try decoder.decode(MangaDexStatusResponse.self, from: data).status
    }

    func getReadChapters(id: String) async throws -> Set<String> {
        let data = try await send("GET", "/manga/\(id)/read")
        return Set(try decoder.decode(MangaDexReadResponse.self, from: data).data)
    }

    /// Read chapter ids for many titles at once.
    func getReadChapters(ids: [String]) async throws -> [String: Set<String>] {
        struct Response: Codable { let data: LenientDictionary<[String]> }
        var result: [String: Set<String>] = [:]
        var start = 0
        while start < ids.count {
            let chunk = ids[start..<min(start + 100, ids.count)]
            let query = chunk.map { URLQueryItem(name: "ids[]", value: $0) } + [URLQueryItem(name: "grouped", value: "true")]
            let data = try await send("GET", "/manga/read", query: query)
            for (id, chapters) in try decoder.decode(Response.self, from: data).data.value {
                result[id] = Set(chapters)
            }
            start += 100
        }
        return result
    }

    /// Whether the saved login was rejected the last time it was used.
    private(set) var loginRejected = false

    /// Checks the saved login, e.g. after the app was reinstalled or restored.
    func checkLogin() async {
        guard Self.loadCredentials() != nil else { return }
        do {
            _ = try await validToken()
            loginRejected = false
        } catch MangaDexError.loginFailed(_) {
            loginRejected = true
        } catch {
            // offline or MangaDex is down: keep the login as it is
        }
    }

    func getRating(id: String) async throws -> Int? {
        let data = try await send("GET", "/rating", query: [URLQueryItem(name: "manga[]", value: id)])
        return try decoder.decode(MangaDexRatingResponse.self, from: data).ratings.value[id]?.rating
    }

    /// All chapter numbers of a title. Cached for a few minutes, since reading a chapter
    /// triggers several lookups in a row.
    func getChapters(id: String, forceRefresh: Bool = false) async throws -> [MangaDexChapterEntry] {
        if !forceRefresh, let cached = aggregateCache[id], Date().timeIntervalSince(cached.date) < 600 {
            return cached.chapters
        }
        let data = try await send("GET", "/manga/\(id)/aggregate", authorized: false)
        let response = try decoder.decode(MangaDexAggregateResponse.self, from: data)
        var chapters: [MangaDexChapterEntry] = []
        for (volumeKey, volume) in response.volumes.value {
            let volumeNumber = Float(volume.volume).map { Int(floor($0)) } ?? Float(volumeKey).map { Int(floor($0)) }
            for (chapterKey, chapter) in volume.chapters.value {
                chapters.append(.init(
                    number: Float(chapter.chapter) ?? Float(chapterKey),
                    volume: volumeNumber,
                    ids: [chapter.id] + (chapter.others ?? [])
                ))
            }
        }
        aggregateCache[id] = (Date(), chapters)
        return chapters
    }

    // MARK: Writes

    func setStatus(id: String, status: String?) async throws {
        struct Body: Encodable {
            let status: String?
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(status, forKey: .status) // send an explicit null to unfollow
            }
            enum CodingKeys: String, CodingKey { case status }
        }
        _ = try await send("POST", "/manga/\(id)/status", body: Body(status: status))
    }

    func markRead(id: String, chapterIds: [String]) async throws {
        struct Body: Encodable {
            let chapterIdsRead: [String]
            let chapterIdsUnread: [String]
        }
        var start = 0
        while start < chapterIds.count {
            let chunk = Array(chapterIds[start..<min(start + 100, chapterIds.count)])
            _ = try await send("POST", "/manga/\(id)/read", body: Body(chapterIdsRead: chunk, chapterIdsUnread: []))
            start += 100
        }
    }

    func setRating(id: String, rating: Int?) async throws {
        struct Body: Encodable { let rating: Int }
        if let rating, rating > 0 {
            _ = try await send("POST", "/rating/\(id)", body: Body(rating: min(10, rating)))
        } else {
            _ = try await send("DELETE", "/rating/\(id)")
        }
    }
}

// MARK: - Credential storage
// Saved in the app's data (UserDefaults), like the other trackers' tokens, so the login survives
// AltStore deactivating and reactivating the app, which backs up and restores app data but not
// the keychain. A keychain copy is kept as a fallback.
extension MangaDexApi {
    private static let defaultsKey = "Tracker.mangadex.credentials"

    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: "credentials"
        ]
    }

    nonisolated static func loadCredentials() -> MangaDexCredentials? {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let credentials = try? JSONDecoder().decode(MangaDexCredentials.self, from: data) {
            return credentials
        }
        guard let credentials = loadKeychainCredentials() else { return nil }
        UserDefaults.standard.set(try? JSONEncoder().encode(credentials), forKey: defaultsKey)
        return credentials
    }

    private nonisolated static func loadKeychainCredentials() -> MangaDexCredentials? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(MangaDexCredentials.self, from: data)
    }

    nonisolated static func saveCredentials(_ credentials: MangaDexCredentials) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
        SecItemDelete(keychainQuery as CFDictionary)
        var query = keychainQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(query as CFDictionary, nil)
    }

    nonisolated static func deleteCredentials() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        SecItemDelete(keychainQuery as CFDictionary)
    }
}

enum MangaDexError: LocalizedError {
    case notLoggedIn
    case invalidId
    case loginFailed(String)
    case requestFailed(Int, String)

    var errorDescription: String? {
        switch self {
            case .notLoggedIn: "Not logged in to MangaDex"
            case .invalidId: "Invalid MangaDex id"
            case .loginFailed(let body): "MangaDex login failed. Check the username, password, client id and secret. \(body.prefix(200))"
            case .requestFailed(let code, let body): "MangaDex request failed (\(code)): \(body.prefix(200))"
        }
    }
}
