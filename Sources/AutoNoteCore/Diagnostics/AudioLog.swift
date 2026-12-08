import Foundation
import Synchronization
import os

/// A text log on disk with a size limit: when `maxBytes` is reached the file becomes `<name>.1` (replacing the last
/// one) and a new file starts, so the two together never hold more than twice `maxBytes`.
///
/// Lines are written on a serial queue in the order they were handed over; the time stamp is the caller's, taken
/// before the hand-over, so a slow disk never shifts the times nor holds up an audio control path.
public final class DiagnosticsLogFile: Sendable {
    public static let defaultMaxBytes = 2 * 1024 * 1024

    public let url: URL
    public let maxBytes: Int
    public var rotatedURL: URL { url.appendingPathExtension("1") }

    private struct State {
        var handle: FileHandle?
        var size = 0
        var formatter: ISO8601DateFormatter?
    }

    private let queue = DispatchQueue(label: "com.yutaokoshi.autonote.diagnostics.log", qos: .utility)
    private let state = Mutex(State())

    public init(url: URL, maxBytes: Int = DiagnosticsLogFile.defaultMaxBytes) {
        self.url = url
        self.maxBytes = max(1024, maxBytes)
    }

    public func append(_ line: String, at date: Date = Date()) {
        queue.async { self.write(line, at: date) }
    }

    /// Returns once every line handed over so far is in the file.
    public func flush() {
        queue.sync { state.withLock { try? $0.handle?.synchronize() } }
    }

    /// The files that exist now, oldest first.
    public func files() -> [URL] {
        flush()
        return [rotatedURL, url].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func write(_ line: String, at date: Date) {
        state.withLock { s in
            let formatter = s.formatter ?? Self.makeFormatter()
            s.formatter = formatter
            // One line per entry, whatever the message holds.
            let flat = line.replacingOccurrences(of: "\n", with: " ⏎ ")
            let data = Data("\(formatter.string(from: date)) \(flat)\n".utf8)
            if s.handle != nil, s.size + data.count > maxBytes { rotate(&s) }
            if s.handle == nil { open(&s) }
            guard let handle = s.handle else { return }
            do {
                try handle.write(contentsOf: data)
                s.size += data.count
            } catch {
                // A full disk or a folder that went away: drop the handle and try to open again at the next line.
                try? handle.close()
                s.handle = nil
            }
        }
    }

    private func open(_ s: inout State) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        s.size = Int((try? handle.seekToEnd()) ?? 0)
        s.handle = handle
        // A file an earlier run left full. Should the move fail (then the file is still there and still full), it is
        // emptied instead: the log goes on, and nothing here calls itself.
        guard s.size >= maxBytes else { return }
        rotate(&s)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let fresh = try? FileHandle(forWritingTo: url) else { return }
        try? fresh.truncate(atOffset: 0)
        s.size = 0
        s.handle = fresh
    }

    private func rotate(_ s: inout State) {
        try? s.handle?.close()
        s.handle = nil
        s.size = 0
        let fm = FileManager.default
        try? fm.removeItem(at: rotatedURL)
        try? fm.moveItem(at: url, to: rotatedURL)
    }

    private static func makeFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }
}

/// Mirrors `OSLogPrivacy` for `AudioLog`'s messages, so call sites read like `Logger`'s.
public enum AudioLogPrivacy: Sendable {
    case `public`
    /// Written as `<private>`, in the unified log and in the file alike.
    case `private`
}

public struct AudioLogMessage: ExpressibleByStringInterpolation, Sendable {
    public var text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }

    public struct StringInterpolation: StringInterpolationProtocol {
        var text = ""

        public init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity + interpolationCount * 8) }
        public mutating func appendLiteral(_ literal: String) { text += literal }
        public mutating func appendInterpolation<T>(_ value: T, privacy: AudioLogPrivacy = .public) {
            switch privacy {
            case .public: text += String(describing: value)
            case .private: text += "<private>"
            }
        }
    }
}

/// The logger of the recording path (audio sources, devices, permissions): every line goes to the unified log, as
/// before, and to the diagnostics file when one is installed (`install`), so a problem on a Mac nobody can reach is
/// read from one file its owner sends.
///
/// What must never be written here: audio, transcript text, names of people. Device names go to the file only
/// (`fileOnly`), never to the unified log. In the file, Bluetooth addresses are masked in every line.
public struct AudioLog: Sendable {
    public static let subsystem = "com.yutaokoshi.autonote"

    private static let sink = Mutex<DiagnosticsLogFile?>(nil)

    public let category: String
    private let os: Logger

    public init(category: String) {
        self.category = category
        os = Logger(subsystem: Self.subsystem, category: category)
    }

    /// The file every `AudioLog` writes to from now on; nil stops the file (the unified log goes on).
    public static func install(_ file: DiagnosticsLogFile?) { sink.withLock { $0 = file } }
    public static var file: DiagnosticsLogFile? { sink.withLock { $0 } }

    public func debug(_ message: AudioLogMessage) { os.debug("\(message.text, privacy: .public)"); write("D", message.text) }
    public func info(_ message: AudioLogMessage) { os.info("\(message.text, privacy: .public)"); write("I", message.text) }
    public func notice(_ message: AudioLogMessage) { os.notice("\(message.text, privacy: .public)"); write("N", message.text) }
    public func error(_ message: AudioLogMessage) { os.error("\(message.text, privacy: .public)"); write("E", message.text) }

    /// For lines that hold a device name: the file gets them, the unified log does not.
    public func fileOnly(_ text: String) { write("N", text) }

    /// A Bluetooth device's UID holds its address; no line of the file keeps one (`AudioStateSnapshot.maskAddresses`).
    private func write(_ level: String, _ text: String) {
        Self.file?.append("\(level) [\(category)] \(AudioStateSnapshot.maskAddresses(text))")
    }
}
