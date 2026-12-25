import Foundation
import Synchronization

/// What the main window last showed and where it was, as short lines for the log (category `MainWindow`) and for
/// the main-thread watchdog's report: the detail (which screen, the meeting ID, never its title), the window's size
/// and screen, the screens and the scroller style. No names of meetings, people or displays.
public final class WindowTrail: Sendable {
    public static let shared = WindowTrail()

    public struct Screen: Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var scale: Double
        public init(width: Double, height: Double, scale: Double) {
            self.width = width; self.height = height; self.scale = scale
        }
    }

    private struct State {
        var detail = "none"
        var window = "not open"
    }

    private let state = Mutex(State())

    public init() {}

    /// Records the detail line and returns it.
    @discardableResult public func setDetail(_ line: String) -> String {
        state.withLock { $0.detail = line }
        return line
    }

    /// Records the window line and returns it.
    @discardableResult public func setWindow(_ line: String) -> String {
        state.withLock { $0.window = line }
        return line
    }

    /// The last detail and window, for a report written from another thread.
    public var summary: String {
        state.withLock { "detail: \($0.detail); window: \($0.window)" }
    }

    // MARK: - Lines

    /// `processing 20261225-1015-7a4f`, `recording`, `empty`… The meeting is named by its ID only.
    public static func detail(_ kind: String, meeting: String? = nil) -> String {
        meeting.map { "\(kind) \($0)" } ?? kind
    }

    /// `1200x800 on screen 1 of 2 (1512x982 @2x)`; `off screen` when the window has no screen.
    public static func window(width: Double, height: Double, screenIndex: Int?, screens: Int, screen: Screen?) -> String {
        let size = "\(points(width))x\(points(height))"
        guard let screenIndex, let screen else { return "\(size) off screen" }
        return "\(size) on screen \(screenIndex + 1) of \(screens) (\(describe(screen)))"
    }

    /// `2 screens: 1512x982 @2x, 2560x1440 @1x`.
    public static func screens(_ screens: [Screen]) -> String {
        "\(screens.count) screen\(screens.count == 1 ? "" : "s"): " + screens.map(describe).joined(separator: ", ")
    }

    public static func describe(_ s: Screen) -> String {
        "\(points(s.width))x\(points(s.height)) @\(scale(s.scale))x"
    }

    /// Whole points without a fraction, otherwise one decimal (a scaled display gives fractions).
    static func points(_ v: Double) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
    }

    public static func scale(_ v: Double) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.2g", v)
    }
}
