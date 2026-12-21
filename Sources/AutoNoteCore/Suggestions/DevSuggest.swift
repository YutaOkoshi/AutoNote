import Foundation

/// Arguments of `autonote dev suggest` (parsed in Core so tests can reach them; `autonote` is an executable target).
public struct DevSuggestArguments: Equatable, Sendable {
    public static let usage = "usage: autonote dev suggest <live.json> [--summary <live-summary.json>] [--dictionary <dictionary.md>] [--plugins <dir>] [--print-input]"

    public enum ParseError: Error, Equatable {
        case invalid(String)
    }

    public var live: URL
    public var summary: URL?
    public var dictionary: URL?
    /// nil: the folder the app uses.
    public var plugins: URL?
    public var printsInput: Bool

    public init(live: URL, summary: URL? = nil, dictionary: URL? = nil, plugins: URL? = nil, printsInput: Bool = false) {
        self.live = live; self.summary = summary; self.dictionary = dictionary; self.plugins = plugins; self.printsInput = printsInput
    }

    public static func parse(_ args: [String]) throws -> DevSuggestArguments {
        var live: URL?
        var values: [String: URL] = [:]
        var printsInput = false
        var rest = args[...]
        while let arg = rest.popFirst() {
            switch arg {
            case "--print-input": printsInput = true
            case "--summary", "--dictionary", "--plugins":
                guard let value = rest.popFirst() else { throw ParseError.invalid("\(arg) needs a value") }
                values[arg] = URL(filePath: value)
            default:
                guard !arg.hasPrefix("--") else { throw ParseError.invalid("unknown argument \(arg)") }
                guard live == nil else { throw ParseError.invalid("only one <live.json> is allowed") }
                live = URL(filePath: arg)
            }
        }
        guard let live else { throw ParseError.invalid("<live.json> is required") }
        return DevSuggestArguments(live: live, summary: values["--summary"], dictionary: values["--dictionary"],
                                   plugins: values["--plugins"], printsInput: printsInput)
    }
}

/// `autonote dev suggest`: runs every plugin once the way the app does, on a transcript from a file. It writes nothing
/// to the data folder.
public enum DevSuggest {
    struct Problem: Error, CustomStringConvertible { let description: String }

    /// The one JSON line printed.
    public struct Line: Encodable, Equatable, Sendable {
        public struct Plugin: Encodable, Equatable, Sendable {
            public var plugin: String
            public var name: String
            public var ok: Bool
            public var error: String?
            public var skipped: [String]
            public var suggestions: [Item]

            private enum CodingKeys: String, CodingKey { case plugin, name, ok, error, skipped, suggestions }

            public func encode(to encoder: any Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(plugin, forKey: .plugin)
                try c.encode(name, forKey: .name)
                try c.encode(ok, forKey: .ok)
                try c.encode(error, forKey: .error)
                try c.encode(skipped, forKey: .skipped)
                try c.encode(suggestions, forKey: .suggestions)
            }
        }

        /// A suggestion with the keys of the reply; what it does not have is left out.
        public struct Item: Encodable, Equatable, Sendable {
            public var id: String?
            public var title: String
            public var body: String?
            public var term: String?
            public var links: [SuggestionLink]

            init(_ c: SuggestionContent) { id = c.id; title = c.title; body = c.body; term = c.term; links = c.links }
        }

        public var plugins: [Plugin]
        public var ignored: [String]

        public var succeeded: Bool { !plugins.isEmpty && plugins.allSatisfy(\.ok) }

        public func encoded() throws -> Data { try AutoNoteJSON.compactEncoder().encode(self) }
    }

    public static func input(_ o: DevSuggestArguments, now: Date) throws -> SuggestionInput {
        let decoder = AutoNoteJSON.decoder()
        let transcript = try decoder.decode(Transcript.self, from: Data(contentsOf: o.live))
        let summary = try o.summary.map { try decoder.decode(LiveSummaryState.self, from: Data(contentsOf: $0)).output }
        var utterances = transcript.utterances
        if let file = o.dictionary {
            let dictionary = DictionaryFile.parse(String(decoding: try Data(contentsOf: file), as: UTF8.self)).dictionary
            utterances = Replacer(dictionary.replacements).apply(utterances)
        }
        return SuggestionInput(meeting: .init(id: MeetingID(rawValue: "dev-suggest"), startedAt: now, language: transcript.language),
                               utterances: utterances, summary: summary)
    }

    /// The plugins to run: those in the folder that was named, or those in the app's folder that are switched on.
    /// Throws when it is not known what is switched off, and when a plugin itself was named: run from inside, its
    /// `plugin.json` would not count.
    public static func find(_ o: DevSuggestArguments, paths: AppPaths) throws -> (listing: SuggestionPluginListing, switchedOff: [String]) {
        if let named = o.plugins {
            var isFolder: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: named.path, isDirectory: &isFolder)
            let isPlugin = [SuggestionPluginFolder.entryPoint, SuggestionPluginFolder.configFile]
                .contains { FileManager.default.fileExists(atPath: named.appending(path: $0).path) }
            guard !exists || (isFolder.boolValue && !isPlugin) else {
                throw Problem(description: "--plugins には、Plugin そのものではなく、Plugin を入れたフォルダを渡してください: \(named.path)")
            }
            return (SuggestionPluginFolder(url: named).load(), [])
        }
        var listing = SuggestionPluginFolder(url: paths.suggestionPluginsDirectory).load()
        guard let off = SuggestionSwitches.off(paths) else {
            throw Problem(description: "\(SuggestionSwitches.name): \(SuggestionSwitches.unreadable)")
        }
        let switchedOff = listing.plugins.map(\.id).filter(off.contains)
        listing.plugins.removeAll { off.contains($0.id) }
        return (listing, switchedOff)
    }

    /// One plugin after the other. `onErrors` gets what each plugin wrote to its standard error.
    public static func run(_ listing: SuggestionPluginListing, input: SuggestionInput, runner: SuggestionPluginRunner,
                           onErrors: (Data) -> Void) async -> Line {
        var line = Line(plugins: [], ignored: listing.others)
        for plugin in listing.plugins {
            var out = Line.Plugin(plugin: plugin.id, name: plugin.name, ok: false, error: listing.problem ?? plugin.problem,
                                  skipped: [], suggestions: [])
            if out.error == nil {
                let run = await runner.run(plugin, input: input)
                onErrors(run.stderr)
                switch run.result {
                case .success(let reply):
                    out.ok = true
                    out.skipped = reply.skipped
                    out.suggestions = reply.suggestions.map(Line.Item.init)
                case .failure: out.error = run.failureMessage
                }
            }
            line.plugins.append(out)
        }
        return line
    }
}
