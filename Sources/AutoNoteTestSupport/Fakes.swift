import Foundation
import AutoNoteCore

public struct FakeError: Error, Equatable {
    public var message: String
    public init(message: String) { self.message = message }
}

public actor CallLog {
    public private(set) var entries: [String] = []
    public init() {}
    public func append(_ entry: String) { entries.append(entry) }
}

/// `start` hands the scripted chunks to `onBuffer`; `emit` delivers more while started.
public actor FakeAudioSource: AudioSource {
    public nonisolated let track: Track
    /// When given, every chunk handed on is also counted there as one callback (`manifest.audio_health`).
    public nonisolated let health: SourceHealth?
    private let chunks: [AudioChunk]
    private let startError: (any Error)?
    private var onBuffer: (@Sendable (AudioChunk) -> Void)?
    public private(set) var isStarted = false
    public private(set) var stopCount = 0

    public init(track: Track, chunks: [AudioChunk] = [], startError: (any Error)? = nil, health: SourceHealth? = nil) {
        self.track = track; self.chunks = chunks; self.startError = startError; self.health = health
    }

    public func start(onBuffer: @Sendable @escaping (AudioChunk) -> Void) async throws {
        if let startError { throw startError }
        self.onBuffer = onBuffer
        isStarted = true
        for chunk in chunks { deliver(chunk) }
    }

    /// Calls the `onBuffer` given to `start` synchronously; ignored when not started.
    public func emit(_ chunk: AudioChunk) { deliver(chunk) }

    private func deliver(_ chunk: AudioChunk) {
        guard let onBuffer else { return }
        health?.recordCallback(start: chunk.start.seconds, duration: Double(chunk.samples.count) / AudioChunk.sampleRate,
                               nonZero: chunk.samples.contains { $0 != 0 })
        onBuffer(chunk)
    }

    public func stop() async {
        stopCount += 1
        isStarted = false
        onBuffer = nil
    }
}

/// Streams its script from `start` (or throws `startError` when set); `finish` closes the stream.
public actor FakeLiveTranscriber: LiveTranscriber {
    private let script: [Utterance]
    private let startError: FakeError?
    private let endsAfterScript: Bool
    private let finishScript: [Utterance]
    private var continuation: AsyncStream<Utterance>.Continuation?
    public private(set) var fedChunks: [AudioChunk] = []
    public private(set) var startedWith: (Language, [String])?

    /// `endsAfterScript` ends the stream right after the script, before `finish()` (a track that dies mid-meeting).
    /// `finishScript` is yielded by `finish()` just before the stream ends (results drained on stop).
    public init(script: [Utterance], startError: FakeError? = nil, endsAfterScript: Bool = false,
                finishScript: [Utterance] = []) {
        self.script = script; self.startError = startError; self.endsAfterScript = endsAfterScript
        self.finishScript = finishScript
    }

    public func start(language: Language, hints: [String]) async throws -> AsyncStream<Utterance> {
        startedWith = (language, hints)
        if let startError { throw startError }
        let (stream, continuation) = AsyncStream<Utterance>.makeStream()
        self.continuation = continuation
        for utterance in script { continuation.yield(utterance) }
        if endsAfterScript { continuation.finish() }
        return stream
    }

    public func feed(_ chunk: AudioChunk) async { fedChunks.append(chunk) }

    public func finish() async {
        for utterance in finishScript { continuation?.yield(utterance) }
        continuation?.finish()
        continuation = nil
    }
}

/// Results are keyed by the file's `lastPathComponent`.
public actor FakeBatchTranscriber: BatchTranscriber {
    private let results: [String: [Utterance]]
    private let failure: FakeError?
    public private(set) var calls: [URL] = []

    public init(results: [String: [Utterance]], failure: FakeError? = nil) {
        self.results = results; self.failure = failure
    }

    public func transcribe(file: URL, language: Language, hints: [String], progress: @Sendable @escaping (Double) -> Void) async throws -> [Utterance] {
        calls.append(file)
        progress(0)
        if let failure { throw failure }
        guard let utterances = results[file.lastPathComponent] else {
            throw FakeError(message: "no scripted result for \(file.lastPathComponent)")
        }
        progress(1)
        return utterances
    }
}

public actor FakeSummarizer: Summarizer {
    private let result: Result<MinutesOutput, FakeError>
    public private(set) var inputs: [SummaryInput] = []

    public init(result: Result<MinutesOutput, FakeError>) { self.result = result }

    public func summarize(_ input: SummaryInput) async throws -> MinutesOutput {
        inputs.append(input)
        return try result.get()
    }
}

public struct FakeQueueStage: QueueStage {
    public let name: String
    private let log: CallLog
    private let failure: FakeError?

    public init(name: String, log: CallLog, failure: FakeError?) {
        self.name = name; self.log = log; self.failure = failure
    }

    public func run(_ job: inout Job, context: StageContext) async throws {
        await log.append(name)
        if let failure { throw failure }
    }
}
