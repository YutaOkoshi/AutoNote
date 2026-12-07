import Foundation
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

/// Muting the microphone from the menu, the shortcut and the CLI, and what shows while it is muted.
@MainActor @Suite struct MicMutePresentationTests {
    private let now = Samples.start
    private let m1 = MeetingID(rawValue: "20261024-1400-a1b2")
    private let combo = KeyCombo(parsing: "ctrl+option+m")

    private func menu(_ state: RecorderState, muted: Bool, loss: [UserNotice] = []) -> MenuBarPresentation {
        let inSession = [.recording, .paused, .grace].contains(state)
        let snapshot = RecorderSnapshot(state: state, meetingID: inSession ? m1 : nil, deadline: state == .grace ? now + 10 : nil,
                                        language: .ja, micMuted: muted)
        return MenuBarPresentation.make(recorder: snapshot, elapsedSeconds: inSession ? 65 : nil, queue: .empty,
                                        readiness: .assumedReady, latestMinutesAvailable: true, rows: [], automationFailures: [],
                                        recordingLoss: loss, now: now, timeZone: Samples.tokyo)
    }

    private func start(_ fakes: FakePorts) async -> (AppModel, Task<Void, Never>) {
        let now = now
        let model = AppModel(ports: fakes.ports, now: { now }, timeZone: Samples.tokyo)
        let task = Task { await model.run() }
        await model.settle()
        return (model, task)
    }

    private func recording(muted: Bool = false) -> RecorderSnapshot {
        RecorderSnapshot(state: .recording, meetingID: m1, startedAt: now, language: .ja, micMuted: muted)
    }

    // MARK: Menu bar

    /// The item sits where pause / resume are, in every state that records.
    @Test func theMenuOffersMuteNextToPauseWhileRecording() {
        let stop = MenuItem.stop(shortcut: KeyCombo(parsing: "ctrl+option+r"))
        #expect(Array(menu(.recording, muted: false).items.prefix(4))
                == [stop, .pause(shortcut: KeyCombo(parsing: "ctrl+option+p")), .muteMicrophone(shortcut: combo), .bookmark])
        #expect(Array(menu(.paused, muted: false).items.prefix(5))
                == [.status("一時停止中"), stop, .resume, .muteMicrophone(shortcut: combo), .bookmark])
        #expect(menu(.grace, muted: false).items.contains(.muteMicrophone(shortcut: combo)))
        for state in [RecorderState.idle, .countdown] {
            let items = menu(state, muted: false).items
            #expect(!items.contains(.muteMicrophone(shortcut: combo)) && !items.contains(.unmuteMicrophone(shortcut: combo)))
        }
    }

    /// Muted: the menu says so in its first line, offers the way back, and the icon changes; the time stays.
    @Test func aMutedMicrophoneShowsInTheMenuAndOnTheIcon() {
        let p = menu(.recording, muted: true)
        #expect(p.symbol == "mic.slash" && p.title == "1:05")
        #expect(p.items.first == .status("マイクをミュート中（自分の声は録音されません）"))
        #expect(p.items.contains(.unmuteMicrophone(shortcut: combo)) && !p.items.contains(.muteMicrophone(shortcut: combo)))
        #expect(menu(.recording, muted: false).symbol == "record.circle")
        #expect(!menu(.recording, muted: false).items.contains(.status(MenuBarPresentation.micMutedLine)))
        // Paused and muted: both are said; the icon stays the pause, since nothing at all is recorded then.
        let paused = menu(.paused, muted: true)
        #expect(paused.symbol == "pause.circle")
        #expect(Array(paused.items.prefix(2)) == [.status("一時停止中"), .status(MenuBarPresentation.micMutedLine)])
        #expect(menu(.grace, muted: true).symbol == "mic.slash")
        // A track that is not recorded at all is the louder news on the icon; the mute still has its line.
        let loss = menu(.recording, muted: true, loss: [.recordingLoss(.system, reason: .notArriving)])
        #expect(loss.symbol == MenuBarPresentation.lossSymbol && loss.items.contains(.status(MenuBarPresentation.micMutedLine)))
        // The flag means nothing outside a recording.
        #expect(menu(.idle, muted: true).symbol == "waveform")
    }

    @Test func aShortcutThatDoesNotParseLeavesTheItemWithoutAHint() {
        let snapshot = RecorderSnapshot(state: .recording, meetingID: m1, language: .ja)
        let p = MenuBarPresentation.make(recorder: snapshot, elapsedSeconds: 1, queue: .empty, readiness: .assumedReady,
                                         latestMinutesAvailable: true, rows: [], automationFailures: [],
                                         shortcuts: Shortcuts(toggleMicMute: "hyper+m"), now: now, timeZone: Samples.tokyo)
        #expect(p.items.contains(.muteMicrophone(shortcut: nil)))
    }

    // MARK: Shortcut and settings

    @Test func theShortcutDefaultsToControlOptionMAndOlderSettingsGetIt() throws {
        #expect(Shortcuts().toggleMicMute == "ctrl+option+m")
        let b = ShortcutBindings(Shortcuts())
        #expect(b.combo(for: .toggleMicMute)?.display == "⌃⌥M" && b.duplicates().isEmpty)
        #expect(ShortcutAction.allCases == [.bookmark, .toggleRecording, .togglePause, .toggleMicMute])
        let old = try AutoNoteJSON.decoder().decode(Shortcuts.self, from: Data(#"{"bookmark":"cmd+b","toggle_pause":"cmd+p"}"#.utf8))
        #expect(old.toggleMicMute == "ctrl+option+m" && old.bookmark == "cmd+b")
        var s = Shortcuts()
        s[keyPath: ShortcutAction.toggleMicMute.keyPath] = "cmd+shift+m"
        let data = try AutoNoteJSON.encoder().encode(s)
        #expect(String(decoding: data, as: UTF8.self).contains("\"toggle_mic_mute\""))
        #expect(try AutoNoteJSON.decoder().decode(Shortcuts.self, from: data).toggleMicMute == "cmd+shift+m")
    }

    // MARK: Model

    @Test func theToggleMutesAndUnmutesWhileRecordingAndDoesNothingOtherwise() async {
        let fakes = FakePorts(recorder: FakeRecorderPort(recording()))
        let (model, task) = await start(fakes)
        defer { task.cancel() }
        await model.perform(.toggleMicrophoneMute, from: .hotkey)
        await model.settle()
        #expect(model.recorder.micMuted && model.recorder.state == .recording)
        await model.perform(.toggleMicrophoneMute, from: .hotkey)
        await model.settle()
        #expect(!model.recorder.micMuted)
        await model.perform(.setMicrophoneMuted(true), from: .menu)
        await model.settle()
        // Paused: the mute can still be taken back (and set).
        await model.perform(.pause)
        await model.settle()
        await model.perform(.toggleMicrophoneMute, from: .hotkey)
        await model.settle()
        #expect(await fakes.recorder.calls == ["mute", "unmute", "mute", "pause", "unmute"] && model.lastError == nil)
        #expect(await fakes.recorder.origins == [.hotkey, .hotkey, .menu, .window, .hotkey])
        // Not recording: the shortcut does nothing and shows no error.
        await fakes.recorder.send(.idle(language: .ja))
        await model.settle()
        await model.perform(.toggleMicrophoneMute, from: .hotkey)
        #expect(await fakes.recorder.calls.count == 5 && model.lastError == nil)
    }

    /// 「音を拾えていません」 is about an input that should be heard; a muted microphone is quiet on purpose.
    @Test func aMutedMicrophoneIsNotReportedAsPickingUpNothing() async {
        let fakes = FakePorts()
        var tracker = InputLevelTracker()
        let silent = [TrackLevel(track: .mic, peakDBFS: -.infinity), TrackLevel(track: .system, peakDBFS: -.infinity)]
        for _ in 0..<InputLevelTracker.quietTicks { _ = tracker.observe(silent, recording: true) }
        #expect(tracker.observe(silent, recording: true).quiet)                 // what the model would say unmuted
        let (model, task) = await start(fakes)
        defer { task.cancel() }
        await fakes.recorder.setLevels(silent)
        await fakes.recorder.send(recording(muted: true))
        await model.settle()
        // Every snapshot is one tick of the meter.
        for i in 0..<(InputLevelTracker.quietTicks + 2) {
            var s = recording(muted: true)
            s.banner = "tick \(i)"
            await fakes.recorder.send(s)
            await model.settle()
        }
        #expect(model.inputLevel == InputLevel(bars: 0, quiet: false))
        for i in 0..<(InputLevelTracker.quietTicks + 2) {
            var s = recording(muted: false)
            s.banner = "tick \(i)"
            await fakes.recorder.send(s)
            await model.settle()
        }
        #expect(model.inputLevel == InputLevel(bars: 0, quiet: true))
    }

    // MARK: Rules, router and CLI

    @Test(arguments: [RecorderState.recording, .paused, .grace])
    func muteIsAllowedWheneverARecordingIsUnderWay(state: RecorderState) throws {
        try RecorderCommandRules.check(.muteMicrophone, state: state)
    }

    @Test(arguments: [RecorderState.idle, .countdown])
    func muteIsRefusedWithoutARecording(state: RecorderState) {
        #expect(throws: AppCommandError.notRecording) { try RecorderCommandRules.check(.muteMicrophone, state: state) }
    }

    @Test func theRouterMutesUnmutesAndReportsItInTheStatus() async {
        let fakes = FakePorts()
        let router = CommandRouter(ports: fakes.ports, now: { Samples.start })
        func run(_ cmd: IPCCommand) async -> IPCResponse { await router.handle(IPCRequest(cmd: cmd, id: 1)) }
        let refused = await run(.mute)
        #expect(!refused.ok && refused.error?.code == .notRecording)
        #expect(await run(.status).result?.status?.recorder.micMuted == nil)    // idle: not said
        await fakes.recorder.send(recording())
        #expect(await run(.status).result?.status?.recorder.micMuted == false)
        #expect(await run(.mute).ok)
        #expect(await run(.status).result?.status?.recorder.micMuted == true)
        #expect(await run(.mute).ok)                                            // already muted: not an error
        #expect(await run(.unmute).ok)
        #expect(await run(.status).result?.status?.recorder.micMuted == false)
        #expect(await fakes.recorder.calls == ["mute", "mute", "mute", "unmute"])   // the fake also keeps the refused one
        #expect(await fakes.recorder.origins == [.cli, .cli, .cli, .cli])
    }

    @Test func theCLIParsesAndAnswersMuteAndUnmute() throws {
        let cwd = URL(filePath: "/Users/x/work")
        #expect(try CLIParser.parse(["mute"], cwd: cwd) == .invocation(CLIInvocation(command: .mute)))
        #expect(try CLIParser.parse(["unmute", "--json"], cwd: cwd) == .invocation(CLIInvocation(command: .unmute, json: true)))
        #expect(throws: CLIUsageError("mute に余分な引数があります: mic")) { try CLIParser.parse(["mute", "mic"], cwd: cwd) }
        let ok = IPCResponse.success(1, IPCResult())
        #expect(CLIRenderer.render(ok, for: CLIInvocation(command: .mute)).stdout == "マイクをミュートしました（相手の音声は録音を続けます）\n")
        #expect(CLIRenderer.render(ok, for: CLIInvocation(command: .unmute)).stdout == "マイクのミュートを解除しました\n")
        #expect(CLIRenderer.usage.contains("autonote mute | unmute"))
        let e = IPCResponse.failure(1, CommandRouter.ipcError(AppCommandError.notRecording))
        #expect(CLIRenderer.render(e, for: CLIInvocation(command: .mute)) == CLIOutput(stderr: "エラー: 録音中ではありません\n", exitCode: 1))
    }

    @Test func theStatusTextSaysTheMicrophoneIsMuted() {
        func text(_ r: RecorderStatusDTO) -> String {
            CLIRenderer.render(.success(1, IPCResult(status: StatusResult(recorder: r))), for: CLIInvocation(command: .status)).stdout
        }
        #expect(text(RecorderStatusDTO(state: "recording", elapsedSeconds: 65, micMuted: true)).hasPrefix("録音器: 録音中 00:01:05、マイクをミュート中\n"))
        #expect(text(RecorderStatusDTO(state: "recording", elapsedSeconds: 65, micMuted: false)).hasPrefix("録音器: 録音中 00:01:05\n"))
        #expect(text(RecorderStatusDTO(state: "paused", elapsedSeconds: 65, device: "Jabra", micMuted: true)).hasPrefix("録音器: 一時停止中 00:01:05（Jabra）、マイクをミュート中\n"))
        let json = CLIRenderer.render(.success(1, IPCResult(status: StatusResult(recorder: RecorderStatusDTO(state: "recording", micMuted: true)))),
                                      for: CLIInvocation(command: .status, json: true)).stdout
        #expect(json.contains(#""mic_muted":true"#))
        let idle = CLIRenderer.render(.success(1, IPCResult(status: StatusResult())), for: CLIInvocation(command: .status, json: true)).stdout
        #expect(!idle.contains("mic_muted"))
    }

    @Test func aSnapshotFromBeforeTheFieldDecodesAsUnmuted() throws {
        let s = RecorderSnapshot(state: .recording, meetingID: m1, language: .ja, micMuted: true)
        let data = try AutoNoteJSON.compactEncoder().encode(s)
        #expect(String(decoding: data, as: UTF8.self).contains(#""mic_muted":true"#))
        #expect(try AutoNoteJSON.decoder().decode(RecorderSnapshot.self, from: data) == s)
        let old = Data(#"{"state":"recording","meeting_id":"20261024-1400-a1b2","is_manual":true,"language":"ja"}"#.utf8)
        let decoded = try AutoNoteJSON.decoder().decode(RecorderSnapshot.self, from: old)
        #expect(decoded == RecorderSnapshot(state: .recording, meetingID: m1, isManual: true, language: .ja))
    }
}
