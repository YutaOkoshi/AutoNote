import Foundation

/// A link under a suggestion.
public struct SuggestionLinkRow: Equatable, Sendable, Identifiable {
    /// What a click does. A file is only shown in the Finder: opening it could start a program, and the suggestion may
    /// come from outside this Mac.
    public enum Action: Equatable, Sendable { case open, revealInFinder }

    public var id: Int
    public var label: String
    public var url: URL
    /// The address, for a link that is not a web page and has a title of its own.
    public var destination: String?
    public var action: Action

    init(_ link: SuggestionLink, id: Int) {
        self.id = id
        label = link.label
        url = link.url
        let scheme = link.url.scheme?.lowercased() ?? ""
        destination = ["https", "http"].contains(scheme) || link.title == nil ? nil : link.url.absoluteString
        action = scheme == "file" ? .revealInFinder : .open
    }
}

/// One suggestion as shown.
public struct SuggestionRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var body: String?
    public var links: [SuggestionLinkRow]
    /// 「「SLA」 ・ 用語集」: the word it came from and the plugin's name.
    public var source: String

    init(_ s: Suggestion) {
        id = s.id
        title = s.title
        body = s.body
        links = s.links.enumerated().map { SuggestionLinkRow($1, id: $0) }
        source = [s.term.map { "「\($0)」" }, s.pluginName].compactMap(\.self).joined(separator: " ・ ")
    }
}

/// The section 「提案」.
public struct SuggestionSectionContent: Equatable, Sendable {
    /// 「用語集: 時間切れ（30 秒）」.
    public var warnings: [String]
    /// The newest `SuggestionPresentation.openCount`, newest first.
    public var recent: [SuggestionRow]
    /// The ones before them, folded.
    public var earlier: [SuggestionRow]
    public var placeholder: String?
    /// Who gets the meeting's words; shown while the section is closed too.
    public var receivers: String?
    /// Whether a plugin has answered (it decides whether 「(0)」 shows).
    var hasReply: Bool

    public var count: Int { recent.count + earlier.count }

    var badge: String? {
        let parts = (count > 0 || hasReply ? ["(\(count))"] : []) + (warnings.isEmpty ? [] : ["⚠"])
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    var badgeValue: String { warnings.isEmpty ? "\(count) 件" : "\(count) 件、警告あり" }
}

/// The copy and the assembly of 「提案」 on the recording screen and the post-stop card, and of its settings.
public enum SuggestionPresentation {
    /// How many of the newest show without a click.
    public static let openCount = 5
    public static let waiting = "リアルタイムの文字起こしが始まるのを待っています"
    public static let hideEarlier = "以前の提案を隠す"
    public static let revealHelp = "Finder で表示します"

    public static func showEarlier(_ n: Int) -> String { "以前の提案を表示（\(n) 件）" }

    /// nil when there is nothing to do with suggestions: no plugin switched on, no trouble and no suggestion, so the
    /// screen stays as it is without the feature.
    public static func section(_ u: SuggestionUpdate?) -> SuggestionSectionContent? {
        guard let u, !(u.suggestions.isEmpty && u.warnings.isEmpty && u.receivers.isEmpty) else { return nil }
        var c = content(u.suggestions)
        c.warnings = u.warnings.map { "\($0.name): \($0.message)" }
        c.hasReply = u.hasReply
        // With nobody to answer, only the warnings say anything true.
        if u.suggestions.isEmpty, !u.receivers.isEmpty {
            c.placeholder = !u.transcriptStarted ? waiting : u.hasReply ? LiveSummaryPresentation.emptyItem : LiveSummaryPresentation.notYet
        }
        if !u.receivers.isEmpty {
            c.receivers = "会議の発話と要約を渡している Plugin: \(u.receivers.joined(separator: "、"))（Plugin によっては外部へ送ります）"
        }
        return c
    }

    /// After the stop: the suggestions only.
    public static func stored(_ suggestions: [Suggestion]) -> SuggestionSectionContent? {
        suggestions.isEmpty ? nil : content(suggestions)
    }

    private static func content(_ suggestions: [Suggestion]) -> SuggestionSectionContent {
        let rows = suggestions.map(SuggestionRow.init)
        return SuggestionSectionContent(warnings: [], recent: Array(rows.prefix(openCount)), earlier: Array(rows.dropFirst(openCount)),
                                        hasReply: false)
    }

    // MARK: - Settings

    public static let settingsTitle = "提案の Plugin"
    public static let settingsNote = "ここのフォルダに置いたスクリプトに、録音中の発話と要約を渡し、返ってきた提案を録音画面に出します。AutoNote は中身を調べません。会議の内容が外部へ送られるかどうかは、置いたスクリプトによります。"
    public static let noPlugins = "Plugin はありません"
    public static let openFolder = "フォルダを開く"
    public static let showLog = "ログを表示"

    /// 「20 秒ごと ・ 時間切れ 30 秒」.
    public static func timing(_ p: SuggestionPlugin) -> String {
        "\(SuggestionFailure.number(p.interval)) 秒ごと ・ 時間切れ \(SuggestionFailure.number(p.timeout)) 秒"
    }

    public static func unknownKeys(_ p: SuggestionPlugin) -> String? {
        p.unknownKeys.isEmpty ? nil : "\(SuggestionPluginFolder.configFile) に、使われないキーがあります: \(p.unknownKeys.joined(separator: "、"))"
    }

    public static func others(_ names: [String]) -> String? {
        names.isEmpty ? nil : "Plugin とみなさなかった項目: \(names.joined(separator: "、"))"
    }
}
