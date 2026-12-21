import AppKit
import AutoNoteCore
import SwiftUI

/// The body of 「提案」: what went wrong, the newest suggestions, and the earlier ones behind a button.
struct SuggestionList: View {
    let content: SuggestionSectionContent
    @State private var showsEarlier = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(content.warnings.enumerated()), id: \.offset) { _, line in
                Label(line, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            ForEach(content.recent) { SuggestionRowView(row: $0) }
            if !content.earlier.isEmpty {
                if showsEarlier {
                    ForEach(content.earlier) { SuggestionRowView(row: $0) }
                }
                Button(showsEarlier ? SuggestionPresentation.hideEarlier
                                    : SuggestionPresentation.showEarlier(content.earlier.count)) { showsEarlier.toggle() }
                    .buttonStyle(.borderless)
            }
        }
    }
}

/// Who gets the meeting's words. Under the section, open or closed.
struct SuggestionReceivers: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SuggestionRowView: View {
    let row: SuggestionRow

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: row.title).bold()
            if let body = row.body { Text(verbatim: body) }
            ForEach(row.links) { link in
                Button { follow(link) } label: {
                    Label { Text(verbatim: link.label) } icon: { Image(systemName: link.action == .open ? "link" : "folder") }
                }
                .buttonStyle(.link)
                .help(link.action == .open ? link.url.absoluteString : SuggestionPresentation.revealHelp)
                if let destination = link.destination {
                    Text(verbatim: destination).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(verbatim: row.source).font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
    }

    private func follow(_ link: SuggestionLinkRow) {
        switch link.action {
        case .open: NSWorkspace.shared.open(link.url)
        case .revealInFinder: NSWorkspace.shared.activateFileViewerSelecting([link.url])
        }
    }
}
