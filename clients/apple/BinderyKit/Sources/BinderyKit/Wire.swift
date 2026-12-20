import Foundation

// The wire types of docs/CLIENT-API.md, version 1. Keep them a transcription of that
// document: anything the app wants to remember beyond it belongs in the records.

public struct SessionDTO: Codable, Sendable {
    public struct API: Codable, Sendable { public var version: String }
    public struct Server: Codable, Sendable { public var name: String; public var version: String }
    public struct Account: Codable, Sendable { public var displayName: String? }
    public struct Push: Codable, Sendable { public var providers: [String]? }

    public var api: API
    public var server: Server
    public var account: Account?
    public var device: DeviceDTO
    public var capabilities: [String]?
    /// Present when the server can push news of the shelf (§3.7).
    public var push: Push? = nil
}

struct PushRegistrationDTO: Codable, Sendable {
    var provider: String
    var token: String
    var environment: String
}

public struct DeviceDTO: Codable, Sendable {
    public var id: String
    public var name: String?
}

public struct LibraryDTO: Codable, Sendable {
    public var revision: String
    public var bookCount: Int
}

public struct BookPageDTO: Codable, Sendable {
    public var revision: String
    public var total: Int
    public var page: Int
    public var pageCount: Int
    public var items: [BookDTO]
}

public struct BookDTO: Codable, Sendable {
    public struct Series: Codable, Sendable { public var name: String; public var index: Double? }
    public struct Source: Codable, Sendable { public var url: String; public var plugin: String? }
    public struct Link: Codable, Sendable { public var href: String }
    public struct File: Codable, Sendable {
        public var format: String
        public var contentType: String?
        public var sizeBytes: Int64?
        public var sha256: String?
        public var href: String
    }

    public var id: String
    public var revision: String
    public var title: String
    public var sortTitle: String
    public var authors: [String]?
    public var series: Series?
    public var summary: String?
    public var language: String?
    public var tags: [String]?
    public var chapters: Int?
    public var published: String?
    public var addedAt: String
    public var updatedAt: String
    public var source: Source?
    public var cover: Link?
    public var files: [File]?
}

public struct LocatorDTO: Codable, Sendable, Equatable {
    public var href: String?
    public var spineIndex: Int
    public var progression: Double
    public var totalProgression: Double

    public init(href: String?, spineIndex: Int, progression: Double, totalProgression: Double) {
        self.href = href
        self.spineIndex = spineIndex
        self.progression = progression
        self.totalProgression = totalProgression
    }
}

public struct PositionDTO: Codable, Sendable {
    public var bookId: String
    public var locator: LocatorDTO?
    public var percentage: Double?
    public var readAt: String
    public var device: DeviceDTO
    public var mine: Bool?
}

struct PositionListDTO: Codable, Sendable { var items: [PositionDTO]? }

public struct PositionWriteDTO: Codable, Sendable {
    public var locator: LocatorDTO
    public var readAt: String
}

public struct HighlightDTO: Codable, Sendable {
    public var id: String
    public var bookId: String
    public var text: String?
    public var note: String?
    public var color: String?
    public var before: String?
    public var after: String?
    public var locator: LocatorDTO
    public var chapter: String?
    public var createdAt: String
    public var modifiedAt: String
    public var deleted: Bool?
}

public struct HighlightPageDTO: Codable, Sendable {
    public var items: [HighlightDTO]?
    public var cursor: String
    public var more: Bool?
}

/// One change to send: a whole highlight, or a deletion with nothing but its id and time.
public struct HighlightWriteDTO: Codable, Sendable {
    public var id: String
    public var modifiedAt: String
    public var bookId: String?
    public var text: String?
    public var note: String?
    public var color: String?
    public var before: String?
    public var after: String?
    public var locator: LocatorDTO?
    public var chapter: String?
    public var createdAt: String?
    public var deleted: Bool?
}

struct HighlightBatchDTO: Codable, Sendable { var items: [HighlightWriteDTO] }

public struct HighlightResultDTO: Codable, Sendable {
    public var id: String
    public var status: String
    public var highlight: HighlightDTO?
    public var message: String?
}

struct HighlightResultsDTO: Codable, Sendable { var results: [HighlightResultDTO]? }
