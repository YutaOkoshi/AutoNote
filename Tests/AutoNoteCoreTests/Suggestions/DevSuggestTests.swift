import Foundation
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

@Suite struct DevSuggestTests {
    @Test func theArguments() throws {
        let a = try DevSuggestArguments.parse(["l.json", "--summary", "s.json", "--dictionary", "d.md", "--plugins", "p", "--print-input"])
        #expect(a == DevSuggestArguments(live: URL(filePath: "l.json"), summary: URL(filePath: "s.json"),
                                         dictionary: URL(filePath: "d.md"), plugins: URL(filePath: "p"), printsInput: true))
        #expect(try DevSuggestArguments.parse(["l.json"]) == DevSuggestArguments(live: URL(filePath: "l.json")))
    }

    @Test(arguments: [[], ["a", "b"], ["a", "--plugins"], ["a", "--claude"]])
    func badArguments(_ args: [String]) {
        #expect(throws: DevSuggestArguments.ParseError.self) { try DevSuggestArguments.parse(args) }
    }

    private func file(_ fx: PluginsFixture, _ name: String, _ data: Data) throws -> URL {
        let url = fx.root.appending(path: name)
        try data.write(to: url)
        return url
    }

    @Test func theInputComesFromTheFiles() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let live = try file(fx, "live.json", AutoNoteJSON.encoder().encode(
            Transcript(utterances: [u(1, .other, "えすえるえー")], engine: "x", language: .en)))
        let summary = try file(fx, "s.json", AutoNoteJSON.encoder().encode(
            LiveSummaryState(now: "契約", decisions: [], todos: [], consumedThrough: 1, updatedAt: nil)))
        let input = try DevSuggest.input(DevSuggestArguments(live: live, summary: summary), now: Samples.start)
        #expect(input.meeting == .init(id: MeetingID(rawValue: "dev-suggest"), startedAt: Samples.start, language: .en))
        #expect(input.utterances.map(\.text) == ["えすえるえー"] && input.seen.isEmpty && input.previous.isEmpty)
        #expect(input.summary?.now == "契約")
        #expect(try DevSuggest.input(DevSuggestArguments(live: live), now: Samples.start).summary == nil)
    }

    @Test func theLineTellsAboutEveryItem() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("a.sh", "#!/bin/sh\necho checking >&2\necho '{\"suggestions\":[{\"title\":\"a\"},{}]}'\n")
        try fx.write("b.sh", "#!/bin/sh\nexit 3\n")
        try fx.write("c.sh", "#!/bin/sh\n", mode: 0o644)
        try fx.write("README.md", "x", mode: 0o644)
        var errors = Data()
        let line = await DevSuggest.run(fx.listing(), input: suggestionInput(), runner: fx.runner()) { errors += $0 }
        #expect(!line.succeeded)
        #expect(String(decoding: errors, as: UTF8.self) == "checking\n")
        #expect(String(decoding: try line.encoded(), as: UTF8.self) == #"{"ignored":["README.md"],"plugins":[{"error":null,"name":"a","ok":true,"plugin":"a.sh","skipped":["suggestions[1]: title がありません"],"suggestions":[{"links":[],"title":"a"}]},{"error":"失敗しました（終了コード 3）","name":"b","ok":false,"plugin":"b.sh","skipped":[],"suggestions":[]},{"error":"実行できる権限がありません（chmod +x '"# + fx.folder.path + #"/c.sh' で直せます）","name":"c","ok":false,"plugin":"c.sh","skipped":[],"suggestions":[]}]}"#)
    }

    /// A switched-off plugin may send the meeting out; a try of another one must not hand it a transcript.
    @Test func whatIsSwitchedOffIsLeftOutOfTheAppsFolderOnly() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let paths = AppPaths(root: fx.root.appending(path: "data"))
        func put(_ folder: URL) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["on.sh", "off.sh"] { try fx.chmod(try fx.write(name, "#!/bin/sh\n"), 0o755) }
            for name in ["on.sh", "off.sh"] {
                try FileManager.default.copyItem(at: fx.folder.appending(path: name), to: folder.appending(path: name))
            }
        }
        try put(paths.suggestionPluginsDirectory)
        let live = fx.root.appending(path: "live.json")
        #expect(try DevSuggest.find(DevSuggestArguments(live: live), paths: paths).listing.plugins.map(\.id) == ["off.sh", "on.sh"])

        try Data(#"{"disabled_suggestion_plugins": ["off.sh"]}"#.utf8).write(to: paths.settingsFile)
        let found = try DevSuggest.find(DevSuggestArguments(live: live), paths: paths)
        #expect(found.listing.plugins.map(\.id) == ["on.sh"] && found.switchedOff == ["off.sh"])
        let named = try DevSuggest.find(DevSuggestArguments(live: live, plugins: paths.suggestionPluginsDirectory), paths: paths)
        #expect(named.listing.plugins.count == 2 && named.switchedOff.isEmpty)

        // The switches cannot be read: nothing runs, and the file stays where it is.
        try Data("{".utf8).write(to: paths.settingsFile)
        #expect(throws: (any Error).self) { try DevSuggest.find(DevSuggestArguments(live: live), paths: paths) }
        #expect(FileManager.default.fileExists(atPath: paths.settingsFile.path))
    }

    /// From inside, `plugin.json` would not count and the try would not be what a meeting does.
    @Test func aPluginItselfIsNotTheFolderToName() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("p/suggest", "#!/bin/sh\n")
        try fx.write("q/plugin.json", "{}", mode: 0o644)
        try fx.write("one.sh", "#!/bin/sh\n")
        func find(_ path: String) throws -> Int {
            try DevSuggest.find(DevSuggestArguments(live: fx.root, plugins: fx.root.appending(path: path)), paths: AppPaths(root: fx.root))
                .listing.plugins.count
        }
        for path in ["plugins/p", "plugins/q", "plugins/one.sh"] {
            #expect(throws: DevSuggest.Problem.self) { try find(path) }
        }
        #expect(try find("plugins") == 3 && find("missing") == 0)
    }

    /// The defaults say "all on"; they must not stand in for switches that are lost.
    @Test func lostSwitchesAreNotAllOn() async throws {
        let root = try TemporaryDirectory.make()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root.appending(path: "data"))
        #expect(SuggestionSwitches.off(paths) == [])   // nothing was ever saved
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        #expect(SuggestionSwitches.off(paths) == [])
        try Data(#"{"disabled_suggestion_plugins": ["a"]}"#.utf8).write(to: paths.settingsFile)
        #expect(SuggestionSwitches.off(paths) == ["a"])
        try Data("{".utf8).write(to: paths.settingsFile)
        #expect(SuggestionSwitches.off(paths) == nil)

        let store = SettingsStore(paths: paths)
        #expect(try await store.load() == Settings())   // the broken file is moved aside
        #expect(!FileManager.default.fileExists(atPath: paths.settingsFile.path))
        #expect(SuggestionSwitches.off(paths) == nil)
        _ = try await store.update { $0.disabledSuggestionPlugins = ["b"] }
        #expect(SuggestionSwitches.off(paths) == ["b"])
    }

    @Test func findingNothingIsNotASuccess() async {
        let line = await DevSuggest.run(SuggestionPluginListing(), input: suggestionInput(), runner: SuggestionPluginRunner()) { _ in }
        #expect(!line.succeeded)
    }
}

/// The sample in `examples/suggestion-plugins`, run the way the app runs it.
@Suite struct GlossarySampleTests {
    private let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "examples/suggestion-plugins")

    private func suggest(_ input: SuggestionInput) async throws -> SuggestionRun {
        // A copy: the checkout may be writable by a group, which would (rightly) keep it from running.
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let copy = fx.folder.appending(path: "glossary")
        try FileManager.default.copyItem(at: folder.appending(path: "glossary"), to: copy)
        try fx.chmod(copy, 0o755)
        try fx.chmod(copy.appending(path: "suggest"), 0o755)
        try fx.chmod(copy.appending(path: "plugin.json"), 0o644)
        let plugin = try #require(fx.load().first)
        #expect(plugin.name == "用語集" && plugin.problem == nil && plugin.unknownKeys.isEmpty)
        return await SuggestionPluginRunner().run(plugin, input: input)
    }

    @Test func itExplainsTheWordsThatCameUp() async throws {
        let old = u(1, .me, "RTO の話"), new = u(2, .other, "slaは 99.9% です。SLACK も使います")
        let run = try await suggest(suggestionInput([old, new], seen: [old],
                                                    summary: LiveSummaryOutput(now: "相見積の取り方", decisions: [], todos: [])))
        let reply = try run.result.get()
        #expect(reply.skipped.isEmpty)
        #expect(reply.suggestions.map(\.title) == ["SLA とは", "相見積もり とは"])
        #expect(reply.suggestions.first?.links.first?.url.absoluteString == "https://example.com/glossary#sla")
    }

    @Test func otherWordsGiveNothing() async throws {
        let run = try await suggest(suggestionInput([u(1, .me, "SLACK で送ります")]))
        #expect(run.result == .success(SuggestionReply()))
    }

    /// The file people try it with is what AutoNote really sends.
    @Test func theSampleInputHasTheRealKeys() throws {
        func keys(_ data: Data) throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]) }
        let sample = try keys(Data(contentsOf: folder.appending(path: "glossary/sample-input.json")))
        let real = try keys(suggestionInput([u(1, .me, "x", end: 2)], summary: LiveSummaryOutput(
            now: "x", decisions: ["x"], todos: [LiveSummaryTodo(text: "x", owner: nil, side: .me)])).json())
        func names(_ any: Any?) -> Set<String> { Set((any as? [String: Any])?.keys.map { $0 } ?? []) }
        func first(_ any: Any?) -> Any? { (any as? [Any])?.first }
        #expect(names(sample) == names(real))
        #expect(names(sample["meeting"]) == names(real["meeting"]))
        #expect(names(first(sample["utterances"])) == names(first(real["utterances"])))
        #expect(names(sample["summary"]) == names(real["summary"]))
        #expect(names(first((sample["summary"] as? [String: Any])?["todos"])) == names(first((real["summary"] as? [String: Any])?["todos"])))
    }
}
