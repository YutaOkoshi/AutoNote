import Foundation

/// The contract between AutoNote and a suggestion plugin (docs/guide/suggestion-plugins.md). Adding a key keeps the
/// version; removing one or changing what it means raises it.
public enum SuggestionProtocol {
    public static let version = 1
}

/// What a plugin gets on its standard input.
public struct SuggestionInput: Equatable, Sendable {
    public struct Meeting: Equatable, Sendable {
        public var id: MeetingID
        public var startedAt: Date
        public var language: Language

        public init(id: MeetingID, startedAt: Date, language: Language) {
            self.id = id; self.startedAt = startedAt; self.language = language
        }
    }

    public var meeting: Meeting
    /// Every confirmed utterance of the meeting so far, oldest first.
    public var utterances: [Utterance]
    /// The ones the plugin has already seen in a run that succeeded (`is_new` is false for them).
    public var seen: Set<Utterance>
    /// The newest live summary; nil while there is none.
    public var summary: LiveSummaryOutput?
    /// This plugin's suggestions on the screen, newest first.
    public var previous: [SuggestionContent]

    public init(meeting: Meeting, utterances: [Utterance], seen: Set<Utterance> = [], summary: LiveSummaryOutput? = nil,
                previous: [SuggestionContent] = []) {
        self.meeting = meeting; self.utterances = utterances; self.seen = seen
        self.summary = summary; self.previous = previous
    }

    /// One line of JSON and a line break.
    public func json() throws -> Data {
        var data = try AutoNoteJSON.compactEncoder().encode(Payload(self))
        data.append(0x0A)
        return data
    }

    // The wire shape, apart from the app's own types: renaming one of those must not change what plugins read.
    // Optional values are written as null, so a plugin can read every key without checking that it is there.
    private struct Payload: Encodable {
        let input: SuggestionInput

        init(_ input: SuggestionInput) { self.input = input }

        enum Key: String, CodingKey { case protocolVersion, meeting, utterances, summary, previousSuggestions }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(SuggestionProtocol.version, forKey: .protocolVersion)
            try c.encode(WireMeeting(id: input.meeting.id.rawValue, startedAt: input.meeting.startedAt,
                                     language: input.meeting.language.rawValue), forKey: .meeting)
            let ordered = input.utterances.enumerated()
                .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
            try c.encode(ordered.map { WireUtterance($0, isNew: !input.seen.contains($0)) }, forKey: .utterances)
            try c.encode(input.summary.map(WireSummary.init), forKey: .summary)
            try c.encode(input.previous.map(WireSuggestion.init), forKey: .previousSuggestions)
        }
    }

    private struct WireMeeting: Encodable { let id: String, startedAt: Date, language: String }

    private struct WireUtterance: Encodable {
        let start: Double, end: Double?, speaker: String, text: String, isNew: Bool

        init(_ u: Utterance, isNew: Bool) {
            start = u.start.seconds; end = u.end?.seconds; speaker = u.speaker.rawValue; text = u.text; self.isNew = isNew
        }

        enum Key: String, CodingKey { case start, end, speaker, text, isNew }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(start, forKey: .start)
            try c.encode(end, forKey: .end)
            try c.encode(speaker, forKey: .speaker)
            try c.encode(text, forKey: .text)
            try c.encode(isNew, forKey: .isNew)
        }
    }

    private struct WireSummary: Encodable {
        let topic: String?, decisions: [String], todos: [WireTodo]

        init(_ s: LiveSummaryOutput) { topic = s.now.isEmpty ? nil : s.now; decisions = s.decisions; todos = s.todos.map(WireTodo.init) }

        enum Key: String, CodingKey { case topic, decisions, todos }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(topic, forKey: .topic)
            try c.encode(decisions, forKey: .decisions)
            try c.encode(todos, forKey: .todos)
        }
    }

    private struct WireTodo: Encodable {
        let text: String, owner: String?, side: String

        init(_ t: LiveSummaryTodo) { text = t.text; owner = t.owner; side = t.side == .me ? "me" : t.side.rawValue }

        enum Key: String, CodingKey { case text, owner, side }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(text, forKey: .text)
            try c.encode(owner, forKey: .owner)
            try c.encode(side, forKey: .side)
        }
    }

    private struct WireSuggestion: Encodable {
        let content: SuggestionContent

        init(_ content: SuggestionContent) { self.content = content }

        enum Key: String, CodingKey { case id, title, body, term, links }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(content.id, forKey: .id)
            try c.encode(content.title, forKey: .title)
            try c.encode(content.body, forKey: .body)
            try c.encode(content.term, forKey: .term)
            try c.encode(content.links.map(WireLink.init), forKey: .links)
        }
    }

    private struct WireLink: Encodable {
        let title: String?, url: URL

        init(_ l: SuggestionLink) { title = l.title; url = l.url }

        enum Key: String, CodingKey { case title, url }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(title, forKey: .title)
            try c.encode(url, forKey: .url)
        }
    }
}

/// Why a plugin gave nothing this time.
public enum SuggestionFailure: Error, Equatable, Sendable {
    /// The shell could not be started.
    case notStarted(String)
    case timedOut(seconds: Double)
    /// `said` is the last line the plugin wrote to its standard error; empty when it wrote none.
    case exited(Int32, said: String)
    /// Ended by a signal AutoNote did not send.
    case killed(said: String)
    case tooMuchOutput(limit: Int)
    /// The standard output is not the reply `SuggestionReply.parse` reads; the reason never quotes it.
    case unreadable(String)
    case unsupportedVersion(String)
    /// The app is quitting.
    case cancelled

    /// For the logs: never what the plugin wrote (it can hold the meeting's words).
    public var kind: String {
        switch self {
        case .notStarted: "not started"
        case .timedOut: "timed out"
        case .exited(let code, _): "exit \(code)"
        case .killed: "ended by a signal"
        case .tooMuchOutput: "too much output"
        case .unreadable(let why): "unreadable reply (\(why))"
        case .unsupportedVersion: "unsupported protocol version"
        case .cancelled: "cancelled"
        }
    }

    /// For the screen.
    public var message: String {
        func with(_ said: String, _ head: String) -> String { said.isEmpty ? head : "\(head): \(said)" }
        switch self {
        case .notStarted(let why): return "起動できませんでした: \(why)"
        case .timedOut(let seconds): return "時間切れ（\(Self.number(seconds)) 秒）"
        case .exited(let code, let said): return with(said, "失敗しました（終了コード \(code)）")
        case .killed(let said): return with(said, "途中で終了しました")
        case .tooMuchOutput(let limit): return "出力が大きすぎます（\(limit / 1_048_576) MB まで）"
        case .unreadable(let why): return "返事を読めません: \(why)"
        case .unsupportedVersion(let v):
            return "protocol_version \(v) には対応していません（この AutoNote が読めるのは \(SuggestionProtocol.version)）"
        case .cancelled: return "中断しました"
        }
    }

    static func number(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(d) }
}

/// What a plugin wrote to its standard output.
public struct SuggestionReply: Equatable, Sendable {
    public var suggestions: [SuggestionContent]
    /// One line per item or link that could not be read and was left out.
    public var skipped: [String]

    public init(suggestions: [SuggestionContent] = [], skipped: [String] = []) {
        self.suggestions = suggestions; self.skipped = skipped
    }

    /// Nothing but blanks means no suggestions. An item that cannot be read is left out and reported in `skipped`;
    /// the others are kept.
    public static func parse(_ data: Data) throws(SuggestionFailure) -> SuggestionReply {
        guard data.contains(where: { !" \t\r\n".utf8.contains($0) }) else { return SuggestionReply() }
        guard let root = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
            throw .unreadable("JSON ではありません")
        }
        guard let object = root as? [String: Any] else { throw .unreadable("最上位がオブジェクトではありません") }
        if let version = object["protocol_version"], !(version is NSNull) {
            guard let n = version as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue == Double(SuggestionProtocol.version) else { throw .unsupportedVersion("\(version)") }
        }
        guard let list = object["suggestions"] as? [Any] else { throw .unreadable("suggestions の配列がありません") }
        var reply = SuggestionReply()
        for (i, element) in list.enumerated() {
            do throws(Unreadable) {
                reply.suggestions.append(try content(element, at: "suggestions[\(i)]", skipped: &reply.skipped))
            } catch {
                reply.skipped.append("suggestions[\(i)]: \(error.why)")
            }
        }
        return reply
    }

    private struct Unreadable: Error { let why: String }

    private static func content(_ element: Any, at path: String, skipped: inout [String]) throws(Unreadable) -> SuggestionContent {
        guard let item = element as? [String: Any] else { throw Unreadable(why: "オブジェクトではありません") }
        guard let title = try text(item, "title") else { throw Unreadable(why: "title がありません") }
        var out = SuggestionContent(id: try text(item, "id"), title: title, body: try text(item, "body"), term: try text(item, "term"))
        if let raw = item["links"], !(raw is NSNull) {
            guard let links = raw as? [Any] else { throw Unreadable(why: "links が配列ではありません") }
            for (i, element) in links.enumerated() {
                do throws(Unreadable) {
                    out.links.append(try link(element))
                } catch {
                    skipped.append("\(path).links[\(i)]: \(error.why)")
                }
            }
        }
        return out
    }

    private static func link(_ element: Any) throws(Unreadable) -> SuggestionLink {
        guard let item = element as? [String: Any] else { throw Unreadable(why: "オブジェクトではありません") }
        guard let raw = try text(item, "url") else { throw Unreadable(why: "url がありません") }
        guard let url = URL(string: raw), url.scheme?.isEmpty == false else {
            throw Unreadable(why: "url が https:// のような形ではありません")
        }
        return SuggestionLink(title: try text(item, "title"), url: url)
    }

    /// The trimmed string under `key`; nil when it is missing, null or blank.
    private static func text(_ item: [String: Any], _ key: String) throws(Unreadable) -> String? {
        guard let raw = item[key], !(raw is NSNull) else { return nil }
        guard let s = raw as? String else { throw Unreadable(why: "\(key) が文字列ではありません") }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
