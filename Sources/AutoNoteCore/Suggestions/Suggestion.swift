import Foundation

/// A place a suggestion points to.
public struct SuggestionLink: Codable, Equatable, Hashable, Sendable {
    /// nil shows the address itself.
    public var title: String?
    public var url: URL

    public init(title: String? = nil, url: URL) { self.title = title; self.url = url }

    public var label: String { title ?? url.absoluteString }
}

/// What a plugin wrote about one suggestion, before AutoNote knows whose it is.
public struct SuggestionContent: Equatable, Hashable, Sendable {
    /// The plugin's own id; nil when it gave none.
    public var id: String?
    public var title: String
    public var body: String?
    /// The word or topic it came from.
    public var term: String?
    public var links: [SuggestionLink]

    public init(id: String? = nil, title: String, body: String? = nil, term: String? = nil, links: [SuggestionLink] = []) {
        self.id = id; self.title = title; self.body = body; self.term = term; self.links = links
    }
}

/// One suggestion on the screen, and in `suggestions.json`.
public struct Suggestion: Codable, Equatable, Sendable, Identifiable {
    /// The plugin's item name in the plugins folder.
    public var plugin: String
    /// The plugin's name as shown.
    public var pluginName: String
    /// The id the plugin gave (`SuggestionContent.id`).
    public var key: String?
    public var title: String
    public var body: String?
    public var term: String?
    public var links: [SuggestionLink]
    public var receivedAt: Date

    public init(plugin: String, pluginName: String, content: SuggestionContent, receivedAt: Date) {
        self.plugin = plugin; self.pluginName = pluginName; self.key = content.id; self.title = content.title
        self.body = content.body; self.term = content.term; self.links = content.links; self.receivedAt = receivedAt
    }

    public var content: SuggestionContent {
        SuggestionContent(id: key, title: title, body: body, term: term, links: links)
    }

    /// The same suggestion has the same id: the plugin and its own id, or, without one, everything it says.
    public var id: String {
        let parts = key.map { ["id", $0] }
            ?? ["content", title, body ?? "", term ?? ""] + links.flatMap { [$0.title ?? "", $0.url.absoluteString] }
        return ([plugin] + parts).joined(separator: "\u{1F}")
    }
}

/// A meeting's suggestions, newest first; saved as `transcripts/<id>/suggestions.json`.
public struct SuggestionList: Codable, Equatable, Sendable {
    public private(set) var items: [Suggestion]

    public init(items: [Suggestion] = []) { self.items = items }

    /// Puts `new` on top, in its own order. One already listed with the same content changes nothing; one with the
    /// same id and other content replaces the old one and moves to the top. Returns whether the list changed.
    @discardableResult public mutating func add(_ new: [Suggestion]) -> Bool {
        var fresh: [Suggestion] = []
        for s in new {
            if let i = fresh.firstIndex(where: { $0.id == s.id }) {
                fresh[i] = s
            } else if let old = items.first(where: { $0.id == s.id }) {
                if old.content != s.content { fresh.append(s) }
            } else {
                fresh.append(s)
            }
        }
        guard !fresh.isEmpty else { return false }
        let replaced = Set(fresh.map(\.id))
        items = fresh + items.filter { !replaced.contains($0.id) }
        return true
    }
}

/// The files the suggestions leave in `transcripts/<id>/`. Nothing is written for a meeting whose manifest is gone: a
/// plugin that ends after the person deleted the meeting must not bring its folder back.
public struct SuggestionStore: Sendable {
    private let paths: AppPaths

    public init(paths: AppPaths) { self.paths = paths }

    /// Empty when the file does not exist; throws when it cannot be read or decoded.
    public func load(_ id: MeetingID) throws -> SuggestionList {
        let url = paths.suggestionsFile(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return SuggestionList() }
        return try AutoNoteJSON.decoder().decode(SuggestionList.self, from: Data(contentsOf: url))
    }

    public func save(_ list: SuggestionList, for id: MeetingID) throws {
        guard exists(id) else { return }
        try FileManager.default.createDirectory(at: paths.transcriptsDirectory(id), withIntermediateDirectories: true)
        try AutoNoteJSON.encoder().encode(list).write(to: paths.suggestionsFile(id), options: .atomic)
    }

    /// Replaces what the plugin's failed run before this one left.
    public func keepFailedOutput(_ run: SuggestionRun, plugin: String, for id: MeetingID) throws {
        guard exists(id) else { return }
        let folder = paths.suggestionFailureDirectory(id, plugin: plugin)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try run.stdout.write(to: folder.appending(path: "stdout.txt"), options: .atomic)
        try run.stderr.write(to: folder.appending(path: "stderr.txt"), options: .atomic)
    }

    private func exists(_ id: MeetingID) -> Bool { FileManager.default.fileExists(atPath: paths.manifestFile(id).path) }
}
