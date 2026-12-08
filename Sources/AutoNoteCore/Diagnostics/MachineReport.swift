import Foundation

/// What machine and what software a log came from: the model, macOS, this app, Zoom when it is installed, and the
/// audio drivers other software added. Nothing that names the person: no serial number, no user or host name.
public enum MachineReport {
    /// One line for the log (the start of the app and of every recording).
    public static func summary(zoom: String? = zoomVersion()) -> String {
        "machine: \(sysctl("hw.model") ?? "?") (\(sysctl("machdep.cpu.brand_string") ?? "?"), \(memoryGB()) GB), "
            + "macOS \(ProcessInfo.processInfo.operatingSystemVersionString), AutoNote \(AutoNoteVersion.current), "
            + "Zoom \(zoom ?? "not found")"
    }

    /// For the diagnostics bundle: the summary, and what is installed where audio drivers live.
    public static func lines(fileManager: FileManager = .default) -> [String] {
        var out = [summary(), "architecture: \(architecture())", "uptime: \(Int(ProcessInfo.processInfo.systemUptime / 60)) min"]
        for folder in driverFolders {
            let names = (try? fileManager.contentsOfDirectory(atPath: folder))?.filter { !$0.hasPrefix(".") }.sorted() ?? []
            out.append("\(folder): " + (names.isEmpty ? "(empty or absent)" : names.joined(separator: ", ")))
        }
        return out
    }

    /// Virtual audio devices install here; so do the pieces of conferencing and management software that touch audio.
    static let driverFolders = ["/Library/Audio/Plug-Ins/HAL", "/Library/Extensions", "/Library/SystemExtensions",
                                "/Library/LaunchDaemons", "/Library/LaunchAgents"]

    /// `7.2.5 (90525)` from the app's `Info.plist`, or nil when Zoom is not in either Applications folder.
    public static func zoomVersion(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let candidates = [URL(filePath: "/Applications/zoom.us.app"), home.appending(path: "Applications/zoom.us.app")]
        for app in candidates {
            if let version = bundleVersion(infoPlist: app.appending(path: "Contents/Info.plist")) { return version }
        }
        return nil
    }

    static func bundleVersion(infoPlist: URL) -> String? {
        guard let data = try? Data(contentsOf: infoPlist),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let short = plist["CFBundleShortVersionString"] as? String else { return nil }
        // Zoom's short version already holds its build (`7.2.5 (90525)`); others get the build appended.
        guard !short.contains("("), let build = plist["CFBundleVersion"] as? String, build != short else { return short }
        return "\(short) (\(build))"
    }

    private static func memoryGB() -> Int { Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded()) }

    private static func architecture() -> String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    private static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}
