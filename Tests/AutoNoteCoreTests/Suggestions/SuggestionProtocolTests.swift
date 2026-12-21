import Foundation
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

@Suite struct SuggestionProtocolTests {
    @Test func theInputHasEveryKeyOfVersion1() throws {
        let old = u(30, .me, "古い", end: 32), new = u(12.4, .other, "SLA は 99.9% です")
        let input = suggestionInput([old, new], seen: [old],
                                    summary: LiveSummaryOutput(now: "保守契約", decisions: ["契約は 1 年"],
                                                               todos: [LiveSummaryTodo(text: "見積もり", owner: nil, side: .me)]),
                                    previous: [SuggestionContent(title: "前の提案", links: [.init(url: URL(string: "https://example.com/a")!)])])
        let line = String(decoding: try input.json(), as: UTF8.self)
        #expect(line == #"{"meeting":{"id":"20261221-1000-a1b2","language":"ja","started_at":"2026-12-21T01:00:00.000Z"},"previous_suggestions":[{"body":null,"id":null,"links":[{"title":null,"url":"https://example.com/a"}],"term":null,"title":"前の提案"}],"protocol_version":1,"summary":{"decisions":["契約は 1 年"],"todos":[{"owner":null,"side":"me","text":"見積もり"}],"topic":"保守契約"},"utterances":[{"end":null,"is_new":true,"speaker":"other","start":12.4,"text":"SLA は 99.9% です"},{"end":32,"is_new":false,"speaker":"me","start":30,"text":"古い"}]}"# + "\n")
    }

    @Test func aSummaryWithoutATopicHasNull() throws {
        let input = suggestionInput(summary: LiveSummaryOutput(now: "", decisions: [], todos: []))
        #expect(String(decoding: try input.json(), as: UTF8.self).contains(#""summary":{"decisions":[],"todos":[],"topic":null}"#))
    }

    @Test func withoutASummaryItIsNull() throws {
        let object = try #require(try JSONSerialization.jsonObject(with: suggestionInput().json()) as? [String: Any])
        #expect(object["summary"] is NSNull)
        #expect((object["utterances"] as? [Any])?.isEmpty == true)
    }

    private func parse(_ s: String) throws(SuggestionFailure) -> SuggestionReply { try SuggestionReply.parse(Data(s.utf8)) }

    @Test func aFullReply() throws {
        let reply = try parse(#"{"protocol_version":1,"suggestions":[{"id":"sla","title":" SLA とは ","body":"一行目\n二行目","term":"SLA","links":[{"title":"用語集","url":"https://example.com/g#sla"},{"url":"obsidian://open?vault=x"}],"score":0.3}],"more":1}"#)
        #expect(reply.skipped.isEmpty)
        #expect(reply.suggestions == [SuggestionContent(id: "sla", title: "SLA とは", body: "一行目\n二行目", term: "SLA", links: [
            SuggestionLink(title: "用語集", url: URL(string: "https://example.com/g#sla")!),
            SuggestionLink(url: URL(string: "obsidian://open?vault=x")!)])])
    }

    @Test(arguments: ["", " \n\t", #"{"suggestions":[]}"#, #"{"protocol_version":null,"suggestions":[]}"#])
    func nothingToSuggest(_ text: String) throws {
        #expect(try parse(text) == SuggestionReply())
    }

    @Test(arguments: [
        ("hello", SuggestionFailure.unreadable("JSON ではありません")),
        ("[]", .unreadable("最上位がオブジェクトではありません")),
        ("{}", .unreadable("suggestions の配列がありません")),
        (#"{"protocol_version":2,"suggestions":[]}"#, .unsupportedVersion("2")),
        (#"{"protocol_version":"1","suggestions":[]}"#, .unreadable("protocol_version が数ではありません")),
        (#"{"protocol_version":true,"suggestions":[]}"#, .unreadable("protocol_version が数ではありません")),
    ])
    func anUnreadableReplyFails(_ text: String, _ failure: SuggestionFailure) {
        #expect(throws: failure) { try parse(text) }
    }

    @Test func aBadItemIsLeftOutAndReported() throws {
        let reply = try parse(#"{"suggestions":[{"body":"x"},{"title":"良い","links":[{"url":"example.com"},{"title":"y"}]},"z",{"title":5},{"title":"t","links":"l"}]}"#)
        #expect(reply.suggestions == [SuggestionContent(title: "良い")])
        #expect(reply.skipped == [
            "suggestions[0]: title がありません",
            "suggestions[1].links[0]: url が https:// のような形ではありません",
            "suggestions[1].links[1]: url がありません",
            "suggestions[2]: オブジェクトではありません",
            "suggestions[3]: title が文字列ではありません",
            "suggestions[4]: links が配列ではありません"])
    }

    @Test func theLogsNeverGetThePluginsWords() {
        #expect(SuggestionFailure.unreadable("JSON ではありません").kind == "unreadable reply (JSON ではありません)")
        #expect(SuggestionFailure.exited(3).kind == "exit 3")
        #expect(SuggestionFailure.exited(3).message == "失敗しました（終了コード 3）")
        #expect(SuggestionFailure.timedOut(seconds: 30).message == "時間切れ（30 秒）")
        #expect(SuggestionFailure.timedOut(seconds: 1.5).message == "時間切れ（1.5 秒）")
        #expect(SuggestionFailure.number(1e19) == "1e+19")   // past what an Int holds; the settings show an interval this way
    }
}

@Suite struct SuggestionListTests {
    private func s(_ title: String, id: String? = nil, body: String? = nil, plugin: String = "p", at: Double = 0) -> Suggestion {
        Suggestion(plugin: plugin, pluginName: plugin, content: SuggestionContent(id: id, title: title, body: body),
                   receivedAt: Date(timeIntervalSince1970: at))
    }

    @Test func newOnesGoOnTopInTheirOrder() {
        var list = SuggestionList()
        let changed1 = list.add([s("a"), s("b")])
        #expect(changed1)
        let changed2 = list.add([s("c"), s("d")])
        #expect(changed2)
        #expect(list.items.map(\.title) == ["c", "d", "a", "b"])
    }

    @Test func theSameOneAgainChangesNothing() {
        var list = SuggestionList()
        list.add([s("a", id: "1"), s("b")])
        let before = list
        let changed3 = list.add([s("b", at: 9), s("a", id: "1", at: 9)])
        #expect(!changed3)
        let changed4 = list.add([])
        #expect(!changed4)
        #expect(list == before)
    }

    @Test func theSameIDWithOtherContentReplacesAndMovesUp() {
        var list = SuggestionList()
        list.add([s("b"), s("a", id: "1")])
        let changed5 = list.add([s("a2", id: "1")])
        #expect(changed5)
        #expect(list.items.map(\.title) == ["a2", "b"])
    }

    @Test func idsBelongToTheirPlugin() {
        var list = SuggestionList()
        list.add([s("a", id: "1", plugin: "p"), s("b", id: "1", plugin: "q")])
        #expect(list.items.count == 2)
    }

    @Test func withinOneReplyTheLastOfAnIDWins() {
        var list = SuggestionList()
        list.add([s("a", id: "1"), s("b"), s("a2", id: "1")])
        #expect(list.items.map(\.title) == ["a2", "b"])
    }

    @Test func theStoreRoundTripsAndAMissingFileIsEmpty() throws {
        let paths = AppPaths(root: try TemporaryDirectory.make())
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = SuggestionStore(paths: paths)
        try writeManifest(paths)
        #expect(try store.load(suggestionMeeting) == SuggestionList())
        var list = SuggestionList()
        list.add([Suggestion(plugin: "p", pluginName: "P", content: SuggestionContent(id: "1", title: "a", body: "b", term: "c", links: [
            SuggestionLink(title: "l", url: URL(string: "https://example.com")!)]), receivedAt: Date(timeIntervalSince1970: 5))])
        try store.save(list, for: suggestionMeeting)
        #expect(try store.load(suggestionMeeting) == list)
    }

    @Test func aFailedRunsOutputIsKeptUntilTheNext() throws {
        let paths = AppPaths(root: try TemporaryDirectory.make())
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try writeManifest(paths)
        for text in ["first", "second"] {
            try SuggestionStore(paths: paths).keepFailedOutput(
                SuggestionRun(result: .failure(.timedOut(seconds: 1)), stdout: Data(text.utf8), stderr: Data("why".utf8)),
                plugin: "p.py", for: suggestionMeeting)
        }
        let folder = paths.transcriptsDirectory(suggestionMeeting).appending(path: "suggestion-failures/p.py")
        #expect(try String(contentsOf: folder.appending(path: "stdout.txt"), encoding: .utf8) == "second")
        #expect(try String(contentsOf: folder.appending(path: "stderr.txt"), encoding: .utf8) == "why")
    }

    @Test func nothingIsWrittenForADeletedMeeting() throws {
        let paths = AppPaths(root: try TemporaryDirectory.make())
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = SuggestionStore(paths: paths)
        try store.save(SuggestionList(items: [s("a")]), for: suggestionMeeting)
        try store.keepFailedOutput(SuggestionRun(result: .failure(.cancelled)), plugin: "p", for: suggestionMeeting)
        #expect(!FileManager.default.fileExists(atPath: paths.transcriptsDirectory(suggestionMeeting).path))
    }

    private func writeManifest(_ paths: AppPaths) throws {
        try FileManager.default.createDirectory(at: paths.meetingDirectory(suggestionMeeting), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: paths.manifestFile(suggestionMeeting))
    }
}
