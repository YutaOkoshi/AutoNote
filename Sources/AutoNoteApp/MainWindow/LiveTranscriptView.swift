import AppKit
import AutoNoteCore
import SwiftUI

/// Transcript lines (§6.3): time, speaker and text; partial results in the secondary colour; markers as separator
/// lines. With `follows`, the view stays on the newest line until the user scrolls up, then offers 「最新へ」.
struct LiveTranscriptView: View {
    let lines: [LiveLine]
    var follows = true
    /// The translation under each line (index-aligned with `lines`; shorter or empty means none).
    var translations: [String?] = []

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var following = true
    /// The scroll view's own width (it does not depend on the rows, so measuring it feeds nothing back).
    @State private var outerWidth: Double = 0
    @State private var legacyScroller = NSScroller.preferredScrollerStyle == .legacy

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    TranscriptLineView(line: line, translation: translations.indices.contains(index) ? translations[index] : nil)
                }
            }
            .padding(12)
            // The layout loop crash: with a legacy scroller, rows that overflowed by one wrapped line brought the scroller
            // in, which narrowed and rewrapped them until they fit, which took it out again, while the bottom anchor
            // moved the offset each time — one layout pass that never settled. The rows now keep the scroller's room.
            .frame(width: rowWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { outerWidth = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
            legacyScroller = NSScroller.preferredScrollerStyle == .legacy
        }
        .scrollPosition($position)
        .defaultScrollAnchor(follows ? .bottom : .top)
        .onScrollGeometryChange(for: ScrollState.self) { g in
            ScrollState(offset: g.contentOffset.y, contentHeight: g.contentSize.height,
                        atBottom: g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 24)
        } action: { old, new in
            guard follows else { return }
            // Growing content moves nothing; only a scroll at the same content height decides (up: stop, back to the
            // bottom: follow again).
            guard abs(old.contentHeight - new.contentHeight) < 0.5, abs(old.offset - new.offset) > 0.5 else { return }
            following = new.atBottom
        }
        .onChange(of: lines) {
            if follows, following { position.scrollTo(edge: .bottom) }
        }
        .overlay(alignment: .bottomTrailing) {
            if follows, !following {
                Button("最新へ", systemImage: "arrow.down.to.line") {
                    following = true
                    withAnimation { position.scrollTo(edge: .bottom) }
                }
                .buttonStyle(.borderedProminent)
                .padding(12)
            }
        }
    }

    private var rowWidth: CGFloat? {
        TranscriptLayout.rowWidth(outerWidth: outerWidth,
                                  scrollerWidth: Double(NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)),
                                  legacyScroller: legacyScroller).map { CGFloat($0) }
    }

    /// The utterances as lines, markers told apart the same way as the live buffer.
    static func lines(_ utterances: [Utterance]) -> [LiveLine] {
        utterances.map { LiveFeed.isMarker($0) ? .marker($0) : .utterance($0) }
    }
}

private struct ScrollState: Equatable {
    var offset: CGFloat
    var contentHeight: CGFloat
    var atBottom: Bool
}

/// One transcript line. With a translation, the original shrinks to caption size in the secondary colour and the
/// translation takes the body size underneath it (time and speaker stay at the start of the line); without one the
/// line is exactly as before.
struct TranscriptLineView: View {
    let line: LiveLine
    var translation: String?

    var body: some View {
        switch line {
        case .utterance(let u):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(u.start.hhmmss)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(u.speaker.displayName)
                    .font(.caption.bold())
                    .frame(width: 36, alignment: .leading)
                if let translation {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(u.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(translation)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(TranslationPresentation.accessibilityLabel(original: u.text, translation: translation))
                } else {
                    Text(u.text)
                        .foregroundStyle(u.isFinal ? .primary : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .marker(let u):
            HStack(spacing: 6) {
                if u.text.hasPrefix("── ブックマーク") {
                    Image(systemName: "bookmark.fill").foregroundStyle(.orange)
                }
                Text(u.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(u.start.hhmmss)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
    }
}
