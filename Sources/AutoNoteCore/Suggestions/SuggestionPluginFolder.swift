import Foundation

/// One item of the plugins folder that is, or was meant to be, a suggestion plugin.
public struct SuggestionPlugin: Equatable, Sendable, Identifiable {
    /// The item's name in the folder (`glossary`, `lookup.py`); what `Settings.disabledSuggestionPlugins` holds.
    public var id: String
    /// The name shown.
    public var name: String
    public var executable: URL
    /// The shortest time from the start of one run to the start of the next, in seconds.
    public var interval: Double
    /// How long one run may take, in seconds.
    public var timeout: Double
    /// Why it cannot run (a person's sentence); nil when it can.
    public var problem: String?
    /// Keys of `plugin.json` that mean nothing (a typo leaves the default in place, so the settings list them).
    public var unknownKeys: [String] = []

    public static let defaultInterval: Double = 20
    public static let defaultTimeout: Double = 30
    public static let timeoutRange: ClosedRange<Double> = 1...86_400

    public init(id: String, name: String, executable: URL, interval: Double = defaultInterval,
                timeout: Double = defaultTimeout, problem: String? = nil) {
        self.id = id; self.name = name; self.executable = executable
        self.interval = interval; self.timeout = timeout; self.problem = problem
    }

    /// The folder of the file that really runs (a symbolic link is followed).
    public var workingDirectory: URL { executable.resolvingSymlinksInPath().deletingLastPathComponent() }
}

/// What the plugins folder holds.
public struct SuggestionPluginListing: Equatable, Sendable {
    public var plugins: [SuggestionPlugin]
    /// The names of the items not taken for a plugin (a README, data), so a misplaced one can be noticed.
    public var others: [String]
    /// Why nothing in the folder runs; nil when the folder itself is fine or missing.
    public var problem: String?

    public init(plugins: [SuggestionPlugin] = [], others: [String] = [], problem: String? = nil) {
        self.plugins = plugins; self.others = others; self.problem = problem
    }

    public var runnable: [SuggestionPlugin] { problem == nil ? plugins.filter { $0.problem == nil } : [] }
}

/// Finds the plugins in `<data>/plugins/suggestions`: every executable file, and every folder with an executable
/// `suggest` inside. Reads names, permissions, first bytes and `plugin.json`; never runs anything.
public struct SuggestionPluginFolder: Sendable {
    public static let entryPoint = "suggest"
    public static let configFile = "plugin.json"

    public let url: URL

    public init(url: URL) { self.url = url }

    /// In name order; empty when the folder does not exist.
    public func load() -> SuggestionPluginListing {
        guard FileManager.default.fileExists(atPath: url.path) else { return SuggestionPluginListing() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return SuggestionPluginListing(problem: "中を読めません")
        }
        var listing = SuggestionPluginListing(problem: OwnerOnlyWritable.problem(url))
        for name in names.sorted() where !name.hasPrefix(".") {
            let item = url.appending(path: name)
            if let plugin = Self.isFolder(item) ? Self.folderPlugin(item, name) : Self.filePlugin(item, name) {
                listing.plugins.append(plugin)
            } else {
                listing.others.append(name)
            }
        }
        let uses = Dictionary(grouping: listing.plugins, by: \.name).mapValues(\.count)
        for i in listing.plugins.indices where uses[listing.plugins[i].name, default: 0] > 1 {
            listing.plugins[i].name += "（\(listing.plugins[i].id)）"
        }
        return listing
    }

    private static func filePlugin(_ file: URL, _ name: String) -> SuggestionPlugin? {
        let runs = FileManager.default.isExecutableFile(atPath: file.path)
        guard runs || Head(file) == .script else { return nil }
        let stem = file.deletingPathExtension().lastPathComponent
        return SuggestionPlugin(id: name, name: stem.isEmpty ? name : stem, executable: file, problem: problem(ofProgram: file, name))
    }

    /// nil for a folder with nothing named `suggest` or `suggest.*`, nor `plugin.json`.
    private static func folderPlugin(_ folder: URL, _ name: String) -> SuggestionPlugin? {
        let file = folder.appending(path: entryPoint), config = folder.appending(path: configFile)
        let hasProgram = FileManager.default.fileExists(atPath: file.path) && !isFolder(file)
        let hasConfig = FileManager.default.fileExists(atPath: config.path)
        let misnamed = hasProgram ? nil : (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.sorted()
            .first { $0.hasPrefix(entryPoint + ".") && !isFolder(folder.appending(path: $0)) }
        guard hasProgram || hasConfig || misnamed != nil else { return nil }
        var plugin = SuggestionPlugin(id: name, name: name, executable: file)
        // Read first: a problem is shown under the name the file gives.
        let configProblem = hasConfig ? apply(config, to: &plugin) ?? OwnerOnlyWritable.problem(config) : nil
        plugin.problem = OwnerOnlyWritable.problem(folder)
            ?? (hasProgram ? problem(ofProgram: file, "\(name)/\(entryPoint)")
                : misnamed.map { "実行するファイルの名前を、\($0) から \(entryPoint) に変えてください" }
                    ?? "フォルダの中に、実行するファイル \(entryPoint) がありません")
            ?? configProblem
        return plugin
    }

    private static func problem(ofProgram file: URL, _ path: String) -> String? {
        guard FileManager.default.isExecutableFile(atPath: file.path) else {
            return "実行できる権限がありません（chmod +x \(OwnerOnlyWritable.quoted(file)) で直せます）"
        }
        // A shell runs any other text as its own commands, whatever language it is written in.
        guard Head(file) != .other else { return "1 行目に #!/usr/bin/env python3 のような指定がありません（\(path)）" }
        let real = file.resolvingSymlinksInPath()
        return OwnerOnlyWritable.problem(real.deletingLastPathComponent()) ?? OwnerOnlyWritable.problem(real)
    }

    /// Returns why `plugin.json` cannot be used; what could be read before that is applied (the name, for the message).
    private static func apply(_ config: URL, to plugin: inout SuggestionPlugin) -> String? {
        guard let data = try? Data(contentsOf: config), let root = try? JSONSerialization.jsonObject(with: data),
              let object = root as? [String: Any] else { return "\(configFile) を読めません（JSON のオブジェクトにしてください）" }
        plugin.unknownKeys = object.keys.filter { !["name", "interval_sec", "timeout_sec"].contains($0) }.sorted()
        if let raw = object["name"], !(raw is NSNull) {
            guard let name = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                return "\(configFile) の name は空でない文字列にしてください"
            }
            plugin.name = name
        }
        if let raw = object["interval_sec"], !(raw is NSNull) {
            guard let n = number(raw), n >= 0 else { return "\(configFile) の interval_sec は 0 以上の数にしてください" }
            plugin.interval = n
        }
        if let raw = object["timeout_sec"], !(raw is NSNull) {
            guard let n = number(raw), SuggestionPlugin.timeoutRange.contains(n) else {
                return "\(configFile) の timeout_sec は 1〜86400 の数にしてください"
            }
            plugin.timeout = n
        }
        return nil
    }

    private static func number(_ raw: Any) -> Double? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// What a file starts with.
    private enum Head {
        case script, machO, other

        private static let machOMagics: Set<[UInt8]> = [
            [0xCF, 0xFA, 0xED, 0xFE], [0xCE, 0xFA, 0xED, 0xFE], [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF],
        ]

        init(_ file: URL) {
            let handle = try? FileHandle(forReadingFrom: file)
            defer { try? handle?.close() }
            let head = [UInt8]((try? handle?.read(upToCount: 4)) ?? Data())
            self = head.starts(with: "#!".utf8) ? .script : Self.machOMagics.contains(head) ? .machO : .other
        }
    }
}

/// Whether a file or folder belongs to this user and nobody else can write to it, which AutoNote asks of everything
/// that decides what it runs. A symbolic link is judged by what it points to.
enum OwnerOnlyWritable {
    static func check(_ url: URL) -> Bool { problem(url) == nil }

    /// The path as it is typed in a shell, from any folder.
    static func quoted(_ url: URL) -> String { "'" + url.path.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

    /// A person's sentence; nil when it is fine.
    static func problem(_ url: URL) -> String? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return "\(url.path) の権限を読めません" }
        if st.st_uid != getuid() { return "自分の所有ではないため動かしません（自分でコピーし直すと直せます: \(url.path)）" }
        guard st.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            return "自分以外が書き換えられるため動かしません（chmod go-w \(quoted(url)) で直せます）"
        }
        return nil
    }
}
