// LayoutCheck — the layout loop check (`scripts/layout-check.sh`), run inside the app binary so it lays out the
// app's own views.
//
// With `AUTONOTE_LAYOUT_CHECK=<scenario>` the app does not start: no menu bar item, no services, no data folder,
// no audio. It puts a screen built from the real views with made-up content into a window that is never ordered
// in (nothing shows on the screen), resizes it and changes the content step by step, and exits 0 when every step
// settles. A step that keeps the main thread from returning to the run loop for `AUTONOTE_LAYOUT_CHECK_STALL`
// seconds (default 8) is the layout loop: the watchdog prints the step and exits 1. Results go to standard output,
// one line each.
//
// Scenarios:
// - `processing`: the processing screen (`ProcessingDetailLayout`: stored live summary card above a long transcript)
//   in the main window's split view, swept through window sizes the way a window moves to a smaller display, the
//   card's length crossing its cap, and the scroller style flipping between legacy and overlay.
// - `recording`: the recording screen's arrangements (questions above the transcript, the summary pane beside or
//   above it) with lines arriving and the summary changing while the window is resized (the 2026-11-01 loop).
// - `cap`: the capped scroll view's size for short and long content (prints the heights; no loop expected).
//
// The scroller style comes from the launch arguments (`-AppleShowScrollBars Always` for legacy scrollers,
// `WhenScrolling` for overlay ones); `processing` also flips it during the run.

import AppKit
import AutoNoteCore
import Synchronization
import SwiftUI

@MainActor
enum LayoutCheck {
    static let environmentKey = "AUTONOTE_LAYOUT_CHECK"

    /// What the watchdog prints when the main thread does not come back.
    private nonisolated static let currentStep = Mutex("start")
    private static var watchdog: MainThreadWatchdog?

    static func run(_ scenario: String) -> Never {
        let env = ProcessInfo.processInfo.environment
        let stall = Double(env["AUTONOTE_LAYOUT_CHECK_STALL"] ?? "") ?? 8
        let seed = UInt64(env["AUTONOTE_LAYOUT_CHECK_SEED"] ?? "") ?? 1
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        let w = MainThreadWatchdog(interval: 0.25, thresholds: [stall], onStall: { waited in
            let step = currentStep.withLock { $0 }
            print("FAIL layout loop: the main thread did not return for \(String(format: "%.1f", waited)) s at step: \(step)")
            fflush(stdout)
            exit(1)
        })
        watchdog = w
        w.start()
        print("layout-check \(scenario) scroller=\(NSScroller.preferredScrollerStyle == .legacy ? "legacy" : "overlay") stall=\(stall)s seed=\(seed)")
        let started = Date()
        let steps: Int
        switch scenario {
        case "processing": steps = Processing(seed: seed).run()
        case "recording": steps = Recording(seed: seed).run()
        case "cap": steps = CapCheck().run()
        default:
            print("FAIL unknown scenario \(scenario) (processing, recording, cap)")
            exit(2)
        }
        print("window trail: \(WindowTrail.shared.summary)")
        print("PASS \(scenario): \(steps) steps settled in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        fflush(stdout)
        exit(0)
    }

    static func step(_ text: String) {
        currentStep.withLock { $0 = text }
    }

    /// Lays the window out and lets the run loop turn (the SwiftUI updates, geometry actions and main-queue blocks).
    static func settle(_ window: NSWindow, seconds: Double = 0.02) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        window.layoutIfNeeded()
    }

    /// A window that is never ordered in: it lays out but never shows.
    static func offscreenWindow<V: View>(_ view: V, size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.setContentSize(size)
        return window
    }

    /// The scroll views in the window (the transcript, the card), in window coordinates, tallest first.
    static func scrollViews(_ window: NSWindow) -> [NSRect] {
        var out: [NSRect] = []
        func walk(_ v: NSView) {
            if v is NSScrollView, !v.isHiddenOrHasHiddenAncestor { out.append(v.convert(v.bounds, to: nil)) }
            v.subviews.forEach(walk)
        }
        if let root = window.contentView { walk(root) }
        return out.sorted { $0.height > $1.height }
    }

    /// The transcript (the tallest scroll view) lies inside the window and keeps a usable height.
    static func expectTranscriptFits(_ window: NSWindow, minHeight: Double) {
        let bounds = window.contentView?.bounds ?? .zero
        // The sidebar's list is a scroll view too: leave it out by its width.
        guard let transcript = scrollViews(window).first(where: { abs($0.width - Measured.sidebar) > 1 }) else {
            print("FAIL no scroll view at step: \(currentStep.withLock { $0 })"); fflush(stdout); exit(1)
        }
        if ProcessInfo.processInfo.environment["AUTONOTE_LAYOUT_CHECK_VERBOSE"] == "1" {
            let all = scrollViews(window).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }
            print("scroll views at \(currentStep.withLock { $0 }): \(all.joined(separator: " | "))")
        }
        guard transcript.maxX <= bounds.maxX + 2, transcript.height >= minHeight else {
            print("FAIL transcript \(Int(transcript.width))x\(Int(transcript.height)) at x \(Int(transcript.minX)) does not fit "
                  + "the \(Int(bounds.width))x\(Int(bounds.height)) window at step: \(currentStep.withLock { $0 })")
            fflush(stdout)
            exit(1)
        }
    }

    /// Flips the app's own scroller style setting and tells the views, as plugging or unplugging a mouse does.
    static func setScrollerStyle(legacy: Bool) {
        UserDefaults.standard.set(legacy ? "Always" : "WhenScrolling", forKey: "AppleShowScrollBars")
        NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    }

    // MARK: - Made-up content

    /// A small deterministic generator, so a failing seed can be run again.
    struct Generator {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
        mutating func int(_ range: ClosedRange<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

    static let words = ["今日は", "先週の", "続きから", "進めます", "資料の", "三ページ目を", "見てください", "数字は", "まだ", "仮の",
                        "ものです", "来週までに", "確認して", "共有します", "そこは", "大丈夫です", "ありがとうございます",
                        "the", "schedule", "draft", "review", "次の", "議題に", "移ります", "はい"]

    static func sentence(_ g: inout Generator, words count: Int) -> String {
        (0..<count).map { _ in words[g.int(0...(words.count - 1))] }.joined()
    }

    static func lines(_ g: inout Generator, count: Int) -> [LiveLine] {
        (0..<count).map { i in
            let u = Utterance(start: TimelineTime(seconds: Double(i) * 3.3), speaker: i % 3 == 0 ? .me : .other,
                              text: sentence(&g, words: g.int(2...40)), isFinal: true)
            return .utterance(u)
        }
    }

    static func summary(_ g: inout Generator, decisions: Int, todos: Int) -> LiveSummaryState {
        LiveSummaryState(now: sentence(&g, words: 8),
                         decisions: (0..<decisions).map { _ in sentence(&g, words: g.int(3...14)) },
                         todos: (0..<todos).map { _ in LiveSummaryTodo(text: sentence(&g, words: g.int(3...10)), owner: nil) },
                         consumedThrough: 0, updatedAt: nil)
    }

    static func questions(_ g: inout Generator, count: Int) -> [LiveQuestion] {
        (0..<count).map { i in LiveQuestion(id: "q\(i)", text: sentence(&g, words: g.int(3...12)), asked: i % 4 == 0) }
    }

    /// The main window's frame around a detail: the split view with a list, the detail column's minimum size.
    struct MainFrame<Detail: View>: View {
        @ViewBuilder let detail: Detail

        var body: some View {
            NavigationSplitView {
                List(0..<12, id: \.self) { i in Text("会議 \(i + 1)") }
                    .onGeometryChange(for: Double.self) { $0.size.width } action: { Measured.sidebar = $0 }
                    .navigationSplitViewColumnWidth(min: 260, ideal: 300)
            } detail: {
                VStack(spacing: 0) {
                    Text("状態の帯").frame(maxWidth: .infinity).padding(6)
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .onGeometryChange(for: Double.self) { $0.size.width } action: { Measured.detail = $0 }
            }
            .frame(minWidth: 820, minHeight: 520)
            // The app's window log rides along, so the check also shows it writes without touching the layout.
            .background { WindowLogAttachment().frame(width: 0, height: 0) }
        }
    }

    /// The columns' widths, measured from outside the views under check (plain statics: writing them updates nothing).
    @MainActor enum Measured {
        static var sidebar: Double = 0
        static var detail: Double = 0
    }

    /// The sidebar and the detail column fit in the window: a column that keeps a width the window no longer has is
    /// a width fed back into its own minimum (the transcript's row width did that, and the main thread then went
    /// round the layout without end after a display was unplugged).
    static func expectColumnsFit(_ window: NSWindow) {
        let width = window.contentRect(forFrameRect: window.frame).width
        let used = Measured.sidebar + Measured.detail
        guard used <= width + 2 else {
            print("FAIL columns wider than the window at step: \(currentStep.withLock { $0 }) "
                  + "(sidebar \(Measured.sidebar) + detail \(Measured.detail) > window \(width))")
            fflush(stdout)
            exit(1)
        }
    }

    /// The window sizes to go through: a large display, then the sizes of smaller ones, then a fine sweep of widths
    /// and heights (fractional ones too, as a scaled display gives).
    static func sizes(_ g: inout Generator) -> [CGSize] {
        var out: [CGSize] = [CGSize(width: 1800, height: 1100), CGSize(width: 1512, height: 945), CGSize(width: 1280, height: 760),
                             CGSize(width: 1800, height: 1100), CGSize(width: 900, height: 572), CGSize(width: 1440, height: 870)]
        for w in stride(from: 1700.0, through: 820, by: -37) { out.append(CGSize(width: w, height: 900)) }
        for h in stride(from: 1000.0, through: 520, by: -23) { out.append(CGSize(width: 1100, height: h)) }
        for _ in 0..<60 {
            out.append(CGSize(width: Double(g.int(820...1800)) + Double(g.int(0...3)) / 4,
                              height: Double(g.int(520...1100)) + Double(g.int(0...1)) / 2))
        }
        return out
    }

    // MARK: - processing

    @Observable
    final class ProcessingContent {
        var card: LiveSummaryPaneContent?
        var lines: [LiveLine] = []
        init() {}
    }

    @MainActor struct Processing {
        let seed: UInt64

        func run() -> Int {
            var g = Generator(seed: seed)
            let content = ProcessingContent()
            content.lines = LayoutCheck.lines(&g, count: 900)
            content.card = LiveSummaryPresentation.stored(state: LayoutCheck.summary(&g, decisions: 6, todos: 4),
                                                          questions: LayoutCheck.questions(&g, count: 3))
            let view = MainFrame {
                ProcessingView(content: content)
            }
            LayoutCheck.step("processing: first layout")
            let window = LayoutCheck.offscreenWindow(view, size: CGSize(width: 1800, height: 1100))
            LayoutCheck.settle(window, seconds: 0.2)
            var steps = 0
            let sizes = LayoutCheck.sizes(&g)
            for (i, size) in sizes.enumerated() {
                // The card's length: none, under the cap, around it, far over it.
                if i % 3 == 0 {
                    let decisions = g.int(0...14)
                    content.card = decisions == 0 && i % 2 == 0 ? nil : LiveSummaryPresentation.stored(
                        state: LayoutCheck.summary(&g, decisions: decisions, todos: g.int(0...6)),
                        questions: LayoutCheck.questions(&g, count: g.int(0...4)))
                }
                if i % 7 == 3 { LayoutCheck.setScrollerStyle(legacy: i % 2 == 1) }
                LayoutCheck.step("processing \(i + 1)/\(sizes.count): \(Int(size.width))x\(Int(size.height)), "
                                 + "scroller \(NSScroller.preferredScrollerStyle == .legacy ? "legacy" : "overlay")")
                window.setContentSize(size)
                LayoutCheck.settle(window)
                LayoutCheck.expectColumnsFit(window)
                LayoutCheck.expectTranscriptFits(window, minHeight: 40)
                steps += 1
            }
            window.close()
            return steps
        }
    }

    struct ProcessingView: View {
        let content: ProcessingContent

        var body: some View {
            ProcessingDetailLayout(title: "週次の打ち合わせ", heading: "議事録を生成しています",
                                   engineNote: nil, progress: nil, progressLabel: "議事録を生成中", loadError: nil,
                                   lines: content.lines, translations: []) {
                EmptyView()
            } card: {
                if let card = content.card { StoredLiveSummaryCard(content: card) }
            } controls: {
                HStack {
                    Text("翻訳").font(.caption)
                    Spacer()
                }
            }
        }
    }

    // MARK: - recording

    @Observable
    final class RecordingContent {
        var lines: [LiveLine] = []
        var pane: LiveSummaryPaneContent
        var questions: LiveSummaryPaneContent
        var mode = 0
        init(pane: LiveSummaryPaneContent, questions: LiveSummaryPaneContent) {
            self.pane = pane
            self.questions = questions
        }
    }

    @MainActor struct Recording {
        let seed: UInt64

        func run() -> Int {
            var g = Generator(seed: seed)
            let content = RecordingContent(
                pane: LiveSummaryPresentation.pane(state: LayoutCheck.summary(&g, decisions: 3, todos: 2), status: .active,
                                                   updated: "10 秒前", questions: LayoutCheck.questions(&g, count: 2)),
                questions: LiveSummaryPresentation.questionsOnly(LayoutCheck.questions(&g, count: 3)))
            let view = MainFrame { RecordingView(content: content) }
            LayoutCheck.step("recording: first layout")
            let window = LayoutCheck.offscreenWindow(view, size: CGSize(width: 900, height: 572))
            LayoutCheck.settle(window, seconds: 0.2)
            var steps = 0
            var partial = 0
            let sizes = LayoutCheck.sizes(&g)
            let total = 600
            for i in 0..<total {
                // A partial result replaced every step, finalised after a few words, as the live feed does.
                partial += g.int(1...4)
                var lines = content.lines
                let text = LayoutCheck.sentence(&g, words: min(partial, 30))
                let u = Utterance(start: TimelineTime(seconds: Double(lines.count) * 2), speaker: .other, text: text,
                                  isFinal: partial >= 12)
                if let last = lines.last, case .utterance(let l) = last, !l.isFinal { lines.removeLast() }
                lines.append(.utterance(u))
                if partial >= 12 { partial = 0 }
                content.lines = lines
                if i % 5 == 0 {
                    content.pane = LiveSummaryPresentation.pane(
                        state: LayoutCheck.summary(&g, decisions: g.int(0...14), todos: g.int(0...8)), status: .active,
                        updated: "\(g.int(1...59)) 秒前", questions: LayoutCheck.questions(&g, count: g.int(0...4)))
                    content.questions = LiveSummaryPresentation.questionsOnly(LayoutCheck.questions(&g, count: g.int(1...8)))
                }
                if i % 100 == 0 { content.mode = (i / 100) % 3 }
                let size = i % 4 == 0 ? sizes[(i / 4) % sizes.count] : window.contentRect(forFrameRect: window.frame).size
                LayoutCheck.step("recording \(i + 1)/\(total): mode \(content.mode), \(content.lines.count) lines, "
                                 + "\(Int(size.width))x\(Int(size.height))")
                window.setContentSize(size)
                LayoutCheck.settle(window, seconds: 0.01)
                if i % 4 == 0 { LayoutCheck.expectColumnsFit(window) }
                steps += 1
            }
            window.close()
            return steps
        }
    }

    /// The recording screen's three arrangements (`RecordingDetailView.columns`) around the real panes.
    struct RecordingView: View {
        let content: RecordingContent

        var body: some View {
            switch content.mode {
            case 0:
                VStack(spacing: 0) {
                    CappedScrollView(maxHeight: LiveSummaryLayout.stackedMaxHeight) {
                        QuestionsPanel(title: LiveSummarySection.questions.title, content: content.questions) { _ in }
                            .padding(12)
                    }
                    Divider()
                    transcript
                }
            case 1:
                HStack(spacing: 0) {
                    transcript
                    Divider()
                    LiveSummaryPane(content: content.pane).frame(width: 380)
                }
            default:
                VStack(spacing: 0) {
                    LiveSummaryPane(content: content.pane).frame(maxHeight: LiveSummaryLayout.stackedMaxHeight)
                    Divider()
                    transcript
                }
            }
        }

        private var transcript: some View {
            VStack(spacing: 0) {
                PaneHeader(symbol: "bubble.left.and.text.bubble.right", title: LiveSummaryPresentation.transcriptTitle) {
                    Text("聞き取り中").font(.caption)
                }
                Divider()
                LiveTranscriptView(lines: content.lines)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - cap

    /// The capped scroll view's height for content under and over the cap, measured from outside.
    @MainActor struct CapCheck {
        final class Heights { var value: [String: Double] = [:] }

        func run() -> Int {
            var g = Generator(seed: 7)
            let heights = Heights()
            let short = LiveSummaryPresentation.questionsOnly(LayoutCheck.questions(&g, count: 1))
            let long = LiveSummaryPresentation.questionsOnly(LayoutCheck.questions(&g, count: 30))
            let view = VStack(spacing: 0) {
                CappedScrollView(maxHeight: LiveSummaryLayout.stackedMaxHeight) {
                    QuestionsPanel(title: "short", content: short) { _ in }
                }
                .onGeometryChange(for: Double.self) { $0.size.height } action: { heights.value["short"] = $0 }
                CappedScrollView(maxHeight: LiveSummaryLayout.stackedMaxHeight) {
                    QuestionsPanel(title: "long", content: long) { _ in }
                }
                .onGeometryChange(for: Double.self) { $0.size.height } action: { heights.value["long"] = $0 }
                Color.clear.frame(maxHeight: .infinity)
            }
            LayoutCheck.step("cap")
            let window = LayoutCheck.offscreenWindow(view, size: CGSize(width: 600, height: 900))
            LayoutCheck.settle(window, seconds: 0.3)
            let s = heights.value["short", default: -1], l = heights.value["long", default: -1]
            print("cap short=\(String(format: "%.1f", s)) long=\(String(format: "%.1f", l)) cap=\(LiveSummaryLayout.stackedMaxHeight)")
            if !(s > 20 && s < LiveSummaryLayout.stackedMaxHeight - 1) || abs(l - LiveSummaryLayout.stackedMaxHeight) > 0.5 {
                print("FAIL cap: the short content should take its own height and the long one the cap")
                exit(1)
            }
            window.close()
            return 1
        }
    }
}
