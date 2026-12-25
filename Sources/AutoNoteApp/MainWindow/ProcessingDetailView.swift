import AutoNoteCore
import SwiftUI

/// While the queue works on the meeting: the progress and the live transcript with the dictionary's replacements
/// applied (`live.json` is stored before replacement, §7.1). Read-only, no following.
struct ProcessingDetailView: View {
    let env: AppEnvironment
    let model: AppModel
    let shell: AppShell
    let row: MeetingRow
    @State private var lines: [LiveLine] = []
    @State private var loadError: String?
    /// The stored live summary, kept read-only after the stop.
    @State private var stored: LiveSummaryState?
    @State private var storedSuggestions: [Suggestion] = []
    @State private var translation = MeetingTranslation.empty

    var body: some View {
        let stage = queueItem?.stage ?? ""
        let id = MeetingID(rawValue: row.id)
        ProcessingDetailLayout(
            title: row.title,
            heading: ProcessingPresentation.heading(stage: stage),
            engineNote: ProcessingPresentation.engineNote(stage: stage, model: model.readiness.model),
            progress: queueItem?.progress,
            progressLabel: row.progressLabel ?? row.state.displayText(progressLabel: nil),
            loadError: loadError,
            lines: lines,
            // The translations made while recording, until the final translation replaces them.
            translations: TranslationPresentation.liveTranslations(lines, translation.live, shown: model.translationShown)
        ) {
            if queueItem?.notBefore != nil {
                FailureBand(env: env, model: model, shell: shell, row: row, item: queueItem)
            }
        } card: {
            StoredLiveSummary(model: model, id: id, stored: stored, storedSuggestions: storedSuggestions,
                              translation: translation.liveSummary)
        } controls: {
            TranslationControls(model: model, id: id, translation: translation)
        }
        .task(id: row.id) { await load() }
        .task(id: TranslationLoadKey(id: row.id, revision: model.translationRevisions[MeetingID(rawValue: row.id)] ?? 0)) {
            translation = .empty
            let loaded = await env.ports.translation.meetingTranslation(MeetingID(rawValue: row.id))
            guard !Task.isCancelled else { return }
            translation = loaded
        }
    }

    private var queueItem: QueueItemDTO? {
        model.queue.items.first { $0.meetingID == row.id && $0.state != JobState.done.rawValue }
    }

    private func load() async {
        let id = MeetingID(rawValue: row.id)
        // Clear the previous row's card first; a slow read for that row must not land after a switch.
        stored = nil
        storedSuggestions = []
        await model.loadQuestions(.meeting(id))
        let summary = try? await env.ports.meetings.liveSummary(id)
        let suggestions = (try? await env.ports.meetings.suggestions(id)) ?? []
        guard !Task.isCancelled else { return }
        stored = summary
        storedSuggestions = suggestions
        do {
            let transcript = try await env.ports.meetings.transcript(id, kind: .live)
            let replacer = Replacer(await Self.dictionary(env).replacements)
            lines = LiveTranscriptView.lines(replacer.apply(transcript?.utterances ?? []))
            loadError = nil
        } catch {
            loadError = CommandRouter.ipcError(error).message
        }
    }

    /// The dictionary in the output folder (or its mirror); the default one when missing or unreadable (ruling X36).
    private static func dictionary(_ env: AppEnvironment) async -> DictionaryFile {
        guard let data = try? await env.output.portable().read(.dictionary) else { return .default }
        return DictionaryFile.parse(String(decoding: data, as: UTF8.self)).dictionary
    }
}

/// The processing screen's arrangement, apart from the model: the band, the progress, the explainer, the stored live
/// summary card, the translation controls and the transcript. `scripts/layout-check.sh` lays it out with made-up
/// content (`LayoutCheck`), so a change here is checked the same way as the screen.
struct ProcessingDetailLayout<Band: View, Card: View, Controls: View>: View {
    let title: String
    let heading: String
    let engineNote: String?
    let progress: Double?
    let progressLabel: String
    let loadError: String?
    let lines: [LiveLine]
    let translations: [String?]
    @ViewBuilder let band: Band
    @ViewBuilder let card: Card
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(spacing: 0) {
            band
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title3.bold())
                HStack {
                    Text(heading).font(.headline)
                    Spacer()
                    if let engineNote {
                        Text(engineNote).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let progress {
                    ProgressView(value: progress)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(progressLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            Text(ProcessingPresentation.explainer)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            card
            controls
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            if let loadError {
                ContentUnavailableView("文字起こしを読めませんでした", systemImage: "doc.questionmark", description: Text(loadError))
                    .frame(maxHeight: .infinity)
            } else if lines.isEmpty {
                ContentUnavailableView("リアルタイムの文字起こしはありません", systemImage: "text.alignleft")
                    .frame(maxHeight: .infinity)
            } else {
                LiveTranscriptView(lines: lines, follows: false, translations: translations)
            }
        }
    }
}
