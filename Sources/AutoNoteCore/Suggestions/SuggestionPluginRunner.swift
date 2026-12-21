import Foundation

/// What one run of a plugin gave, with what it wrote.
public struct SuggestionRun: Equatable, Sendable {
    public var result: Result<SuggestionReply, SuggestionFailure>
    public var stdout: Data
    public var stderr: Data

    public init(result: Result<SuggestionReply, SuggestionFailure>, stdout: Data = Data(), stderr: Data = Data()) {
        self.result = result; self.stdout = stdout; self.stderr = stderr
    }
}

/// Runs a suggestion plugin once: the input JSON on its standard input, the reply from its standard output. It runs
/// under a login shell like the automations (so `node` or `python3` from Homebrew is found), in its own process
/// group, at a lower priority than the live transcription, with its folder as the working directory.
public struct SuggestionPluginRunner: Sendable {
    /// Both streams together. A real reply is a few KB; past this a plugin is taken to be stuck in a loop.
    public static let defaultOutputLimit = 10 * 1_048_576
    /// The longest part of the plugin's own words in a message.
    static let saidLimit = 200

    private let shell: [String]
    private let killGrace: Duration
    private let outputLimit: Int

    public init(shell: [String] = AutomationRunner.defaultShell,
                killGrace: Duration = .seconds(AutomationRunner.defaultKillGraceSeconds),
                outputLimit: Int = defaultOutputLimit) {
        self.shell = shell; self.killGrace = killGrace; self.outputLimit = outputLimit
    }

    /// `CapturedProcess` reads descriptors 8 and 9; the shell's own output goes nowhere.
    private static let command = #"cd "$1" 2>&9 && exec /usr/bin/nice -n 10 "$0" >&8 2>&9 8>&- 9>&-"#

    /// Cancelling the calling task kills the plugin.
    public func run(_ plugin: SuggestionPlugin, input: SuggestionInput) async -> SuggestionRun {
        let output: CapturedProcess.Output
        do {
            output = try await CapturedProcess.run(
                arguments: shell + [Self.command, plugin.executable.path, plugin.workingDirectory.path],
                environment: ProcessInfo.processInfo.environment, stdin: try input.json(),
                timeout: .seconds(plugin.timeout), killGrace: killGrace, outputLimit: outputLimit)
        } catch {
            return SuggestionRun(result: .failure(.notStarted("\(error)")))
        }
        return SuggestionRun(result: result(output, timeout: plugin.timeout), stdout: output.stdout, stderr: output.stderr)
    }

    private func result(_ output: CapturedProcess.Output, timeout: Double) -> Result<SuggestionReply, SuggestionFailure> {
        switch output.ending {
        case .cancelled: return .failure(.cancelled)
        case .timedOut: return .failure(.timedOut(seconds: timeout))
        case .overLimit: return .failure(.tooMuchOutput(limit: outputLimit))
        case .killed: return .failure(.killed(said: Self.said(output.stderr)))
        case .exited(let code) where code != 0: return .failure(.exited(code, said: Self.said(output.stderr)))
        case .exited: break
        }
        do throws(SuggestionFailure) {
            return .success(try SuggestionReply.parse(output.stdout))
        } catch {
            return .failure(error)
        }
    }

    /// The last line of the standard error that is not blank, cut to `saidLimit`.
    static func said(_ stderr: Data) -> String {
        let line = String(decoding: stderr.suffix(4096), as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty } ?? ""
        return line.count > saidLimit ? String(line.prefix(saidLimit)) + "…" : line
    }
}
