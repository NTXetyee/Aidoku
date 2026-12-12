//
//  MangaDexModels.swift
//  Aidoku
//

import Foundation

struct MangaDexCredentials: Codable, Sendable {
    var username: String
    var password: String
    var clientId: String
    var clientSecret: String
}

struct MangaDexTokenResponse: Codable {
    let accessToken: String
    let refreshToken: String?
    let expiresIn: Int?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
    }
}

struct MangaDexStatusResponse: Codable {
    let status: String?
}

struct MangaDexReadResponse: Codable {
    let data: [String]
}

/// MangaDex sends `[]` in place of an empty object, so dictionaries are decoded leniently.
struct LenientDictionary<Value: Codable & Sendable>: Codable, Sendable {
    var value: [String: Value]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = (try? container.decode([String: Value].self)) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

struct MangaDexRatingResponse: Codable {
    struct Rating: Codable, Sendable {
        let rating: Int
    }
    let ratings: LenientDictionary<Rating>
}

struct MangaDexAggregateResponse: Codable {
    struct Volume: Codable, Sendable {
        let volume: String
        let chapters: LenientDictionary<Chapter>
    }
    struct Chapter: Codable, Sendable {
        let chapter: String
        let id: String
        let others: [String]?
    }
    let volumes: LenientDictionary<Volume>
}

/// A chapter number on MangaDex, with every chapter id (all groups and languages) that shares it.
struct MangaDexChapterEntry: Sendable {
    let number: Float?
    let volume: Int?
    let ids: [String]
}

struct MangaDexMangaResponse: Codable {
    let data: MangaDexManga
}

struct MangaDexMangaListResponse: Codable {
    let data: [MangaDexManga]
}

struct MangaDexManga: Codable, Sendable {
    let id: String
    let attributes: Attributes
    let relationships: [Relationship]?

    struct Attributes: Codable, Sendable {
        let title: LenientDictionary<String>
        let altTitles: [LenientDictionary<String>]?
        let description: LenientDictionary<String>?
        let links: LenientDictionary<String>?
        let status: String?
        let lastChapter: String?
        let lastVolume: String?
        let publicationDemographic: String?
        let originalLanguage: String?
    }

    struct Relationship: Codable, Sendable {
        let id: String
        let type: String
        let attributes: RelationshipAttributes?
    }

    struct RelationshipAttributes: Codable, Sendable {
        let fileName: String?
    }

    var title: String {
        let titles = attributes.title.value
        return titles["en"] ?? titles.values.first ?? id
    }

    var allTitles: [String] {
        [title] + (attributes.altTitles ?? []).flatMap { $0.value.values }
    }

    var aniListId: Int? {
        attributes.links?.value["al"].flatMap { Int($0) }
    }

    var coverUrl: String? {
        guard let fileName = relationships?.first(where: { $0.type == "cover_art" })?.attributes?.fileName else {
            return nil
        }
        return "https://uploads.mangadex.org/covers/\(id)/\(fileName).256.jpg"
    }
}
