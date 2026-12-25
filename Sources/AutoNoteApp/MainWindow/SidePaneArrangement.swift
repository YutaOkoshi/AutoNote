import AutoNoteCore
import SwiftUI

/// The recording screen's transcript with a side pane: side by side when the space is wide enough
/// (`LiveSummaryLayout.arrangement`), the pane above the transcript otherwise.
///
/// The width comes from the space offered (`GeometryReader`), not from measuring the result into `@State`: the
/// side pane's fixed width depends on that width, and a width measured from the laid-out columns would include
/// it (see `LiveTranscriptView`). Laid out off screen by `scripts/layout-check.sh` (`recording`).
struct SidePaneArrangement<Transcript: View, Pane: View>: View {
    @ViewBuilder let transcript: () -> Transcript
    @ViewBuilder let pane: () -> Pane

    var body: some View {
        GeometryReader { proxy in
            switch LiveSummaryLayout.arrangement(width: Double(proxy.size.width)) {
            case .sideBySide(let paneWidth):
                HStack(spacing: 0) {
                    transcript()
                    Divider()
                    pane().frame(width: paneWidth)
                }
            case .stacked:
                VStack(spacing: 0) {
                    pane().frame(maxHeight: LiveSummaryLayout.stackedMaxHeight)
                    Divider()
                    transcript()
                }
            }
        }
    }
}
