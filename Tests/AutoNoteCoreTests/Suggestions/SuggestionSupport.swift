import Foundation
@testable import AutoNoteCore
import AutoNoteTestSupport

let suggestionMeeting = MeetingID(rawValue: "20261221-1000-a1b2")

/// A throwaway plugins folder.
struct PluginsFixture {
    let root: URL
    let folder: URL

    init() throws {
        root = try TemporaryDirectory.make()
        folder = root.appending(path: "plugins")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    @discardableResult func write(_ path: String, _ text: String, mode: Int = 0o755) throws -> URL {
        let url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try chmod(url, mode)
        return url
    }

    func chmod(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func listing() -> SuggestionPluginListing { SuggestionPluginFolder(url: folder).load() }
    func load() -> [SuggestionPlugin] { listing().plugins }

    /// `-f`: this Mac's own shell startup files stay out of the tests.
    func runner(shell: [String] = ["/bin/zsh", "-fc"], killGrace: Duration = .seconds(5),
                outputLimit: Int = SuggestionPluginRunner.defaultOutputLimit) -> SuggestionPluginRunner {
        SuggestionPluginRunner(shell: shell, killGrace: killGrace, outputLimit: outputLimit)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

func suggestionInput(_ utterances: [Utterance] = [], seen: Set<Utterance> = [], summary: LiveSummaryOutput? = nil,
                     previous: [SuggestionContent] = []) -> SuggestionInput {
    SuggestionInput(meeting: .init(id: suggestionMeeting, startedAt: Date(timeIntervalSince1970: 1_797_814_800), language: .ja),
                    utterances: utterances, seen: seen, summary: summary, previous: previous)
}
