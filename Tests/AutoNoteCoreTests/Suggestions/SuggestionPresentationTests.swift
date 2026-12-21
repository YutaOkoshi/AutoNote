import Foundation
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

@Suite struct SuggestionPresentationTests {
    private let id = MeetingID(rawValue: "20261221-1000-aaaa")

    private func suggestion(_ title: String, term: String? = nil, links: [SuggestionLink] = []) -> Suggestion {
        Suggestion(plugin: "glossary", pluginName: "用語集", content: SuggestionContent(title: title, body: "本文", term: term, links: links),
                   receivedAt: Samples.start)
    }

    private func update(_ suggestions: [Suggestion] = [], warnings: [SuggestionWarning] = [], receivers: [String] = ["用語集"],
                        transcript: Bool = true, reply: Bool = true) -> SuggestionUpdate {
        SuggestionUpdate(meetingID: id, suggestions: suggestions, warnings: warnings, receivers: receivers,
                         transcriptStarted: transcript, hasReply: reply)
    }

    /// Without a plugin the screen is what it was before the feature.
    @Test func withoutPluginsThereIsNoSection() {
        #expect(SuggestionPresentation.section(nil) == nil)
        let nothing = SuggestionPresentation.section(update(receivers: []))
        #expect(nothing == nil)
        let pane = LiveSummaryPresentation.pane(state: nil, status: .active, updated: nil, questions: [], suggestions: nothing)
        #expect(pane.sections == [.now, .questions, .todos, .decisions])
        #expect(pane.title == "ライブ要約" && pane.symbol == "sparkles")
        #expect(LiveSummaryPresentation.recordingMode(liveSummaryEnabled: false, hasResult: false, hasSuggestions: false) == .questionsOnly)
    }

    @Test func theSectionSitsUnderTheTopic() throws {
        let section = try #require(SuggestionPresentation.section(update([suggestion("SLA とは", term: "SLA")])))
        let pane = LiveSummaryPresentation.pane(state: nil, status: .active, updated: nil, questions: [], suggestions: section)
        #expect(pane.sections == [.now, .suggestions, .questions, .todos, .decisions])
        #expect(pane.badge(.suggestions) == "(1)" && pane.badgeValue(.suggestions) == "1 件")
        #expect(pane.placeholder(.suggestions) == nil)
        let row = try #require(section.recent.first)
        #expect(row.title == "SLA とは" && row.body == "本文" && row.source == "「SLA」 ・ 用語集")
        #expect(section.receivers == "会議の発話と要約を渡している Plugin: 用語集（Plugin によっては外部へ送ります）")
        #expect(SuggestionPresentation.section(update([suggestion("a")]))?.recent.first?.source == "用語集")
    }

    @Test func whyThereIsNothingYet() throws {
        #expect(SuggestionPresentation.section(update(transcript: false, reply: false))?.placeholder == "リアルタイムの文字起こしが始まるのを待っています")
        let notYet = try #require(SuggestionPresentation.section(update(reply: false)))
        #expect(notYet.placeholder == "（まだありません）" && notYet.badge == nil)
        let none = try #require(SuggestionPresentation.section(update()))
        #expect(none.placeholder == "（なし）" && none.badge == "(0)")
    }

    @Test func warningsShowInTheHeaderToo() throws {
        let warning = SuggestionWarning(name: "関連資料", message: "時間切れ（30 秒）")
        let some = try #require(SuggestionPresentation.section(update([suggestion("a")], warnings: [warning])))
        #expect(some.warnings == ["関連資料: 時間切れ（30 秒）"])
        #expect(some.badge == "(1) ⚠" && some.badgeValue == "1 件、警告あり")
        // Nobody is there to answer: nothing but the warning.
        let broken = try #require(SuggestionPresentation.section(update(warnings: [warning], receivers: [], reply: false)))
        #expect(broken.placeholder == nil && broken.receivers == nil && broken.badge == "⚠")
    }

    @Test func allAreKeptAndTheOlderOnesAreFolded() throws {
        let section = try #require(SuggestionPresentation.section(update((1...12).map { suggestion("\($0)") })))
        #expect(section.recent.map(\.title) == ["1", "2", "3", "4", "5"])
        #expect(section.earlier.count == 7 && section.badge == "(12)")
        #expect(SuggestionPresentation.showEarlier(section.earlier.count) == "以前の提案を表示（7 件）")
    }

    @Test func linksThatAreNotWebPagesShowWhereTheyGo() throws {
        func link(_ url: String, _ title: String? = "t") throws -> SuggestionLinkRow {
            SuggestionLinkRow(SuggestionLink(title: title, url: try #require(URL(string: url))), id: 0)
        }
        #expect(try link("https://example.com").destination == nil)
        #expect(try link("HTTP://example.com").destination == nil)
        #expect(try link("obsidian://open?vault=x").destination == "obsidian://open?vault=x")
        #expect(try link("obsidian://open?vault=x", nil).destination == nil)   // the label is the address already
        #expect(try link("obsidian://open?vault=x", nil).label == "obsidian://open?vault=x")
        #expect(try link("obsidian://open").action == .open)
        #expect(try link("file:///Applications/Calculator.app").action == .revealInFinder)
        #expect(try link("FILE:///Applications/Calculator.app").action == .revealInFinder)
    }

    @Test func withSummariesOffTheyShareTheSidePaneWithTheQuestions() throws {
        #expect(LiveSummaryPresentation.recordingMode(liveSummaryEnabled: false, hasResult: false, hasSuggestions: true) == .suggestionsPane)
        #expect(LiveSummaryPresentation.recordingMode(liveSummaryEnabled: true, hasResult: false, hasSuggestions: true) == .sidePane)
        let section = try #require(SuggestionPresentation.section(update()))
        let pane = LiveSummaryPresentation.suggestionsPane(section, questions: [])
        #expect(pane.sections == [.suggestions, .questions])
        #expect(pane.title == "提案" && pane.symbol == "lightbulb" && pane.canAddQuestion)
    }

    @Test func theCardAfterTheStopHasTheSuggestionsOnly() throws {
        #expect(SuggestionPresentation.stored([]) == nil)
        let stored = try #require(SuggestionPresentation.stored([suggestion("a")]))
        #expect(stored.warnings.isEmpty && stored.receivers == nil && stored.badge == "(1)")
        let alone = try #require(LiveSummaryPresentation.stored(state: nil, questions: [], suggestions: stored))
        #expect(alone.sections == [.suggestions] && alone.title == "提案")
        let state = LiveSummaryState(now: "x", decisions: [], todos: [], consumedThrough: 0, updatedAt: nil)
        let both = try #require(LiveSummaryPresentation.stored(state: state, questions: [], suggestions: stored))
        #expect(both.sections == [.now, .suggestions, .todos, .decisions] && both.title == "ライブ要約")
    }

    @Test func settingsLines() {
        var p = SuggestionPlugin(id: "a", name: "A", executable: URL(filePath: "/a"), interval: 0.5, timeout: 30)
        #expect(SuggestionPresentation.timing(p) == "0.5 秒ごと ・ 時間切れ 30 秒")
        #expect(SuggestionPresentation.unknownKeys(p) == nil)
        p.unknownKeys = ["timeout_secs"]
        #expect(SuggestionPresentation.unknownKeys(p) == "plugin.json に、使われないキーがあります: timeout_secs")
        #expect(SuggestionPresentation.others([]) == nil)
        #expect(SuggestionPresentation.others(["README.md", "x"]) == "Plugin とみなさなかった項目: README.md、x")
    }

    @Test @MainActor func theModelKeepsTheNewestUpdatePerMeeting() async throws {
        let fakes = FakePorts()
        let model = AppModel(ports: fakes.ports)
        let task = Task { await model.run() }
        defer { task.cancel() }
        await model.settle()
        #expect(model.suggestions(for: id) == nil)
        await fakes.suggestions.send(update([suggestion("a")]))
        await model.settle()
        #expect(model.suggestions(for: id)?.suggestions.map(\.title) == ["a"])
    }

    @Test func theSwitchesAreKeptInTheSettings() throws {
        var s = Settings()
        #expect(s.disabledSuggestionPlugins.isEmpty)
        s.disabledSuggestionPlugins = ["glossary"]
        let data = try AutoNoteJSON.encoder().encode(s)
        #expect(String(decoding: data, as: UTF8.self).contains("\"disabled_suggestion_plugins\""))
        #expect(try AutoNoteJSON.decoder().decode(Settings.self, from: data).disabledSuggestionPlugins == ["glossary"])
        #expect(try AutoNoteJSON.decoder().decode(Settings.self, from: Data("{}".utf8)).disabledSuggestionPlugins.isEmpty)
    }
}
