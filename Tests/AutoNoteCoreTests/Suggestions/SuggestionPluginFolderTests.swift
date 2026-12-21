import Foundation
import Testing
@testable import AutoNoteCore

@Suite struct SuggestionPluginFolderTests {
    private let script = "#!/bin/sh\n"

    @Test func aMissingFolderHasNoPlugins() {
        #expect(SuggestionPluginFolder(url: URL(filePath: "/nonexistent-\(UUID().uuidString)")).load() == SuggestionPluginListing())
    }

    @Test func anExecutableFileIsAPluginWithTheDefaults() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let file = try fx.write("lookup.py", script)
        let plugins = fx.load()
        #expect(plugins.map(\.id) == ["lookup.py"])
        #expect(plugins.first?.name == "lookup")
        #expect(plugins.first?.executable.path == file.path)
        #expect(plugins.first?.interval == 20 && plugins.first?.timeout == 30)
        #expect(plugins.first?.problem == nil)
    }

    @Test func aFolderRunsItsSuggestFileAndTakesItsConfig() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let file = try fx.write("glossary/suggest", script)
        try fx.write("glossary/plugin.json", #"{"name": "用語集", "interval_sec": 0.5, "timeout_sec": 5, "author": "x"}"#, mode: 0o644)
        let plugin = try #require(fx.load().first)
        #expect(plugin.id == "glossary" && plugin.name == "用語集")
        #expect(plugin.executable.path == file.path)
        #expect(plugin.interval == 0.5 && plugin.timeout == 5)
        #expect(plugin.unknownKeys == ["author"])
        #expect(plugin.problem == nil)
    }

    @Test func dataAndHiddenItemsAreNotPlugins() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("README.md", "# x", mode: 0o644)
        try fx.write(".hidden", script)
        try fx.write(".git/suggest", script)
        try fx.write("__pycache__/x.pyc", "x", mode: 0o644)
        try fx.write("notes/run.sh", script)
        try FileManager.default.createSymbolicLink(at: fx.folder.appending(path: "gone"), withDestinationURL: fx.root.appending(path: "nowhere"))
        #expect(fx.listing() == SuggestionPluginListing(others: ["README.md", "__pycache__", "gone", "notes"]))
    }

    /// `/bin/sh` would run it as its own commands.
    @Test func anExecutableTextWithoutAnInterpreterIsAProblem() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("a.py", "import json\n")
        try fx.write("b/suggest", "import json\n")
        #expect(fx.load().map(\.problem) == ["1 行目に #!/usr/bin/env python3 のような指定がありません（a.py）",
                                             "1 行目に #!/usr/bin/env python3 のような指定がありません（b/suggest）"])
    }

    @Test func aCompiledProgramIsAPlugin() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: fx.folder.appending(path: "tool"))
        #expect(fx.load().map(\.id) == ["tool"])
        #expect(fx.load().first?.problem == nil)
    }

    @Test func aFolderWhoseProgramHasAnExtensionSaysWhatToRename() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("folder/suggest.py", script)
        #expect(fx.load().first?.problem == "実行するファイルの名前を、suggest.py から suggest に変えてください")
    }

    @Test func somebodyElsesFileDoesNotRun() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try FileManager.default.createSymbolicLink(at: fx.folder.appending(path: "true"), withDestinationURL: URL(filePath: "/usr/bin/true"))
        #expect(fx.load().first?.problem?.hasPrefix("自分の所有ではないため動かしません") == true)
    }

    @Test func pluginsWithTheSameNameAreToldApart() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("glossary.py", script)
        try fx.write("glossary/suggest", script)
        try fx.write("other.py", script)
        #expect(fx.load().map(\.name) == ["glossary（glossary）", "glossary（glossary.py）", "other"])
    }

    @Test func aScriptWithoutTheExecutableBitSaysHowToFixIt() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("lookup.py", script, mode: 0o644)
        try fx.write("folder/suggest", script, mode: 0o644)
        let problems = Dictionary(uniqueKeysWithValues: fx.load().map { ($0.id, $0.problem) })
        #expect(problems["lookup.py"] == "実行できる権限がありません（chmod +x '\(fx.folder.path)/lookup.py' で直せます）")
        #expect(problems["folder"] == "実行できる権限がありません（chmod +x '\(fx.folder.path)/folder/suggest' で直せます）")
    }

    @Test func aFolderWithoutSuggestIsAProblem() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("folder/run.sh", script)
        try fx.write("folder/plugin.json", "{}", mode: 0o644)
        #expect(fx.load().first?.problem == "フォルダの中に、実行するファイル suggest がありません")
    }

    @Test(arguments: [
        ("[]", "plugin.json を読めません（JSON のオブジェクトにしてください）"),
        ("{", "plugin.json を読めません（JSON のオブジェクトにしてください）"),
        (#"{"name": " "}"#, "plugin.json の name は空でない文字列にしてください"),
        (#"{"interval_sec": -1}"#, "plugin.json の interval_sec は 0 以上の数にしてください"),
        (#"{"interval_sec": true}"#, "plugin.json の interval_sec は 0 以上の数にしてください"),
        (#"{"timeout_sec": 0}"#, "plugin.json の timeout_sec は 1〜86400 の数にしてください"),
        (#"{"timeout_sec": "5"}"#, "plugin.json の timeout_sec は 1〜86400 の数にしてください"),
    ])
    func aBadConfigIsAProblem(_ json: String, _ problem: String) throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("folder/suggest", script)
        try fx.write("folder/plugin.json", json, mode: 0o644)
        #expect(fx.load().first?.problem == problem)
    }

    @Test func whatOthersCanWriteToDoesNotRun() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("file.sh", script, mode: 0o775)
        try fx.write("inner/suggest", script, mode: 0o757)
        try fx.write("config/suggest", script)
        try fx.write("config/plugin.json", "{}", mode: 0o666)
        try fx.write("folder/suggest", script)
        try fx.chmod(fx.folder.appending(path: "folder"), 0o775)
        try fx.write("fine/suggest", script)
        let problems = Dictionary(uniqueKeysWithValues: fx.load().map { ($0.id, $0.problem) })
        #expect(problems["file.sh"] == "自分以外が書き換えられるため動かしません（chmod go-w '\(fx.folder.path)/file.sh' で直せます）")
        #expect(problems["inner"]??.contains("/inner/suggest'") == true)
        #expect(problems["config"]??.contains("/config/plugin.json'") == true)
        #expect(problems["folder"]??.contains("/folder'") == true)
        #expect(problems["fine"] == .some(nil))
    }

    @Test func aPluginsFolderOthersCanWriteToRunsNothing() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("a.sh", script)
        try fx.chmod(fx.folder, 0o777)
        #expect(fx.listing().problem?.contains("chmod go-w '\(fx.folder.path)'") == true)
        #expect(fx.listing().plugins.count == 1 && fx.listing().runnable.isEmpty)
    }

    @Test func aSymbolicLinkIsFollowed() throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let elsewhere = fx.root.appending(path: "work")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let real = elsewhere.appending(path: "suggest")
        try Data(script.utf8).write(to: real)
        try fx.chmod(real, 0o755)
        try FileManager.default.createSymbolicLink(at: fx.folder.appending(path: "linked"), withDestinationURL: elsewhere)
        #expect(fx.load().map(\.id) == ["linked"])
        #expect(fx.load().first?.problem == nil)
        try fx.chmod(real, 0o777)
        #expect(fx.load().first?.problem != nil)
        try fx.chmod(real, 0o755)
        try FileManager.default.createSymbolicLink(at: fx.folder.appending(path: "file"), withDestinationURL: real)
        try fx.chmod(elsewhere, 0o777)   // the folder of the file a link points to counts too
        #expect(fx.load().map { $0.problem == nil } == [false, false])
    }
}
