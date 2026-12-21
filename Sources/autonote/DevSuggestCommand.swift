import AutoNoteCore
import Foundation

/// `autonote dev suggest` — every suggestion plugin once over a live transcript, without a recording. Prints one JSON
/// line (`DevSuggest.Line`); what the plugins write to their standard error goes to this command's.
/// Exit codes: 0 every plugin answered, 1 none found or one failed or cannot run, 2 usage.
enum DevSuggestCommand {
    static func run(_ args: [String]) async -> Int32 {
        guard let options = try? DevSuggestArguments.parse(args) else { return DevCommands.usageError(DevSuggestArguments.usage) }
        do {
            return try await execute(options)
        } catch {
            DevCommands.printError("error: \(error)")
            return 1
        }
    }

    private static func execute(_ o: DevSuggestArguments) async throws -> Int32 {
        let input = try DevSuggest.input(o, now: Date())
        if o.printsInput {
            FileHandle.standardOutput.write(try input.json())
            return 0
        }
        let paths = AppPaths.resolve()
        let folder = o.plugins ?? paths.suggestionPluginsDirectory
        let (listing, switchedOff) = try DevSuggest.find(o, paths: paths)
        for id in switchedOff { DevCommands.printError("スイッチを切ってあるため動かしません: \(id)") }
        for plugin in listing.plugins {
            if let keys = SuggestionPresentation.unknownKeys(plugin) { DevCommands.printError("\(plugin.id): \(keys)") }
        }
        if listing.plugins.isEmpty, switchedOff.isEmpty {
            DevCommands.printError("Plugin が見つかりません: \(folder.path)" + (listing.problem.map { "（\($0)）" } ?? ""))
        }
        let line = await DevSuggest.run(listing, input: input, runner: SuggestionPluginRunner(environment: SuggestionPluginRunner.environmentOfTheApp())) {
            FileHandle.standardError.write($0)
        }
        FileHandle.standardOutput.write(try line.encoded() + Data("\n".utf8))
        return line.succeeded ? 0 : 1
    }
}
