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
        VStack(spacing: 0) {
            if queueItem?.notBefore != nil {
                FailureBand(env: env, model: model, shell: shell, row: row, item: queueItem)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(row.title).font(.title3.bold())
                HStack {
                    Text(ProcessingPresentation.heading(stage: stage)).font(.headline)
                    Spacer()
                    if let note = ProcessingPresentation.engineNote(stage: stage, model: model.readiness.model) {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let progress = queueItem?.progress {
                    ProgressView(value: progress)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(row.progressLabel ?? row.state.displayText(progressLabel: nil))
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
            StoredLiveSummary(model: model, id: MeetingID(rawValue: row.id), stored: stored,
                              storedSuggestions: storedSuggestions,
                              translation: translation.liveSummary)
            TranslationControls(model: model, id: MeetingID(rawValue: row.id), translation: translation)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            if let loadError {
                ContentUnavailableView("文字起こしを読めませんでした", systemImage: "doc.questionmark", description: Text(loadError))
                    .frame(maxHeight: .infinity)
            } else if lines.isEmpty {
                ContentUnavailableView("リアルタイムの文字起こしはありません", systemImage: "text.alignleft")
                    .frame(maxHeight: .infinity)
            } else {
                // The translations made while recording, until the final translation replaces them.
                LiveTranscriptView(lines: lines, follows: false,
                                   translations: TranslationPresentation.liveTranslations(
                                       lines, translation.live, shown: model.translationShown))
            }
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
