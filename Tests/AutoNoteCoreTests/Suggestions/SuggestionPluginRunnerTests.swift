import Darwin
import Foundation
import Testing
@testable import AutoNoteCore
import AutoNoteTestSupport

@Suite struct SuggestionPluginRunnerTests {
    /// Longer than `testPatience`: a run only ends in time when it was stopped.
    private let outlivesPatience = 300

    private func run(_ script: String, _ fx: PluginsFixture, runner: SuggestionPluginRunner? = nil, timeout: Double = 100,
                     input: SuggestionInput = suggestionInput()) async throws -> SuggestionRun {
        try fx.write("p/suggest", "#!/bin/sh\n" + script)
        var plugin = try #require(fx.load().first)
        plugin.timeout = timeout
        return await (runner ?? fx.runner()).run(plugin, input: input)
    }

    @Test func theReplyOnStandardOutputIsRead() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run(#"echo '{"suggestions":[{"title":"a"}]}'; echo note >&2"#, fx)
        #expect(run.result == .success(SuggestionReply(suggestions: [SuggestionContent(title: "a")])))
    }

    @Test func theInputArrivesAndTheFolderIsTheWorkingDirectory() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let input = suggestionInput([u(1, .me, "日本語 'quoted' $HOME")])
        _ = try await run("cat > got.json; pwd > pwd.txt; ps -o nice= -p $$ > nice.txt", fx, input: input)
        let folder = fx.folder.appending(path: "p")
        #expect(try Data(contentsOf: folder.appending(path: "got.json")) == input.json())
        let pwd = try String(contentsOf: folder.appending(path: "pwd.txt"), encoding: .utf8)
        #expect(pwd.trimmingCharacters(in: .newlines).hasSuffix("/plugins/p"))
        let nice = try String(contentsOf: folder.appending(path: "nice.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(nice == "\(min(20, getpriority(PRIO_PROCESS, 0) + 10))")
    }

    /// `.zprofile` and friends may print; that is not the plugin's reply.
    @Test func whatTheShellPrintsBeforeThePluginIsDropped() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let shell = fx.root.appending(path: "shell")
        try Data("#!/bin/sh\necho welcome; echo warning >&2\nset -o noclobber\nshift; exec /bin/zsh -f -o noclobber -c \"$@\"\n".utf8).write(to: shell)
        try fx.chmod(shell, 0o755)
        let ok = try await run(#"echo '{"suggestions":[]}'"#, fx, runner: fx.runner(shell: [shell.path, "-c"]))
        #expect(ok.result == .success(SuggestionReply()))
        let bad = try await run("exit 4", fx, runner: fx.runner(shell: [shell.path, "-c"]))
        #expect(bad.result == .failure(.exited(4)) && bad.failureMessage == "失敗しました（終了コード 4）")
    }

    @Test func aFailureCarriesTheLastLineAndKeepsTheOutput() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("echo partial; echo first >&2; echo 'API の鍵がありません' >&2; echo >&2; exit 3", fx)
        #expect(run.result == .failure(.exited(3)))
        #expect(run.failureMessage == "失敗しました（終了コード 3）: API の鍵がありません")
        #expect(String(decoding: run.stdout, as: UTF8.self) == "partial\n")
        #expect(String(decoding: run.stderr, as: UTF8.self) == "first\nAPI の鍵がありません\n\n")
    }

    @Test func aLongLastLineIsCut() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("printf 'x%.0s' $(seq 1 500) >&2; exit 1", fx)
        #expect(run.failureMessage == "失敗しました（終了コード 1）: " + String(repeating: "x", count: 200) + "…")
    }

    /// Whatever went wrong, the plugin's own last words are the best hint there is.
    @Test func theLastLineComesWithEveryFailure() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let slow = try await run("echo 'API を待っています' >&2; exec sleep \(outlivesPatience)", fx, timeout: 1)
        #expect(slow.failureMessage == "時間切れ（1 秒）: API を待っています")
        let bad = try await run("echo 'debug' >&2; echo hello", fx)
        #expect(bad.failureMessage == "返事を読めません: JSON ではありません: debug")
        #expect(try await run("echo note >&2", fx).failureMessage == nil)
    }

    /// What `autonote dev suggest` uses: a command only the terminal knows must not be found.
    @Test func theAppsEnvironmentHasNothingOfTheTerminal() async throws {
        let terminal = ["PATH": "/opt/mine:/usr/bin", "HOME": "/h", "USER": "u", "LOGNAME": "u", "TMPDIR": "/t", "SHELL": "/bin/zsh",
                        "API_KEY": "x", "LANG": "ja_JP.UTF-8"]
        #expect(SuggestionPluginRunner.environmentOfTheApp(terminal) == [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/h", "USER": "u", "LOGNAME": "u", "TMPDIR": "/t", "SHELL": "/bin/zsh"])
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("p/suggest", "#!/bin/sh\nenv > env.txt\n")
        let runner = SuggestionPluginRunner(shell: ["/bin/zsh", "-fc"], environment: ["PATH": "/usr/bin:/bin", "ONLY": "this"])
        _ = await runner.run(try #require(fx.load().first), input: suggestionInput())
        let env = try String(contentsOf: fx.folder.appending(path: "p/env.txt"), encoding: .utf8).split(separator: "\n")
        #expect(env.contains("ONLY=this") && env.contains("PATH=/usr/bin:/bin"))
    }

    @Test func notJSONIsAFailure() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        #expect(try await run("echo hello", fx).result == .failure(.unreadable("JSON ではありません")))
    }

    @Test func aPluginThatIgnoresItsInputIsFine() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let long = (0..<20_000).map { u(Double($0), .other, "とても長い会議の発話 \($0)") }
        #expect(try await run(#"echo '{"suggestions":[]}'"#, fx, input: suggestionInput(long)).result == .success(SuggestionReply()))
    }

    @Test func theTimeLimitStopsTheWholeGroup() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("sleep \(outlivesPatience) & echo $! > child.txt; wait", fx, timeout: 1)
        #expect(run.result == .failure(.timedOut(seconds: 1)))
        let text = try String(contentsOf: fx.folder.appending(path: "p/child.txt"), encoding: .utf8)
        let child = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        try await waitUntil { kill(child, 0) == -1 && errno == ESRCH }
    }

    @Test func aPluginThatIgnoresSIGTERMIsKilled() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("trap '' TERM; while :; do sleep 1; done", fx, runner: fx.runner(killGrace: .milliseconds(200)), timeout: 1)
        #expect(run.result == .failure(.timedOut(seconds: 1)))
    }

    @Test func endlessOutputIsStopped() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("while :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; done", fx,
                                   runner: fx.runner(killGrace: .milliseconds(200), outputLimit: 100_000))
        #expect(run.result == .failure(.tooMuchOutput(limit: 100_000)))
    }

    /// Written and gone before the first look at the size.
    @Test func tooMuchOutputAtOnceIsAFailureToo() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("head -c 5000 /dev/zero", fx, runner: fx.runner(outputLimit: 1000))
        #expect(run.result == .failure(.tooMuchOutput(limit: 1000)))
    }

    /// Fast enough to fill a disk between two looks at a file; nothing of it may reach the disk.
    @Test func aFastEndlessWriterIsKilledAtTheLimit() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("trap '' TERM; cat /dev/zero", fx, runner: fx.runner(killGrace: .seconds(outlivesPatience)))
        #expect(run.result == .failure(.tooMuchOutput(limit: SuggestionPluginRunner.defaultOutputLimit)))
        #expect(run.stdout.count == SuggestionPluginRunner.defaultOutputLimit + 1)
    }

    /// A child left in the background neither goes on writing nor holds up the reply.
    @Test func whatThePluginLeavesRunningIsKilled() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run(#"sleep \#(outlivesPatience) & echo $! > child.txt; echo '{"suggestions":[]}'"#, fx)
        #expect(run.result == .success(SuggestionReply()))
        let text = try String(contentsOf: fx.folder.appending(path: "p/child.txt"), encoding: .utf8)
        let child = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        try await waitUntil { kill(child, 0) == -1 && errno == ESRCH }
    }

    /// One that made a group of its own holds the pipes open; the reply is still read.
    @Test func aProcessThatLeftTheGroupDoesNotHoldUpTheReply() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run(#"/usr/bin/perl -e 'setpgrp(0,0); sleep 5' & sleep 0.3; echo '{"suggestions":[]}'"#, fx, timeout: 4)
        #expect(run.result == .success(SuggestionReply()))
    }

    @Test func aPluginThatClosesItsOutputEarlyIsWaitedFor() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run(#"echo '{"suggestions":[]}'; exec >&- 2>&-; sleep 0.3; exit 5"#, fx)
        #expect(run.result == .failure(.exited(5)))
    }

    @Test func aLinkRunsInTheFolderItPointsTo() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let work = fx.root.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let real = work.appending(path: "tool.sh")
        try Data("#!/bin/sh\necho \"{\\\"suggestions\\\":[{\\\"title\\\":\\\"$(basename \"$PWD\")\\\"}]}\"\n".utf8).write(to: real)
        try fx.chmod(real, 0o755)
        try FileManager.default.createSymbolicLink(at: fx.folder.appending(path: "linked.sh"), withDestinationURL: real)
        let run = await fx.runner().run(try #require(fx.load().first), input: suggestionInput())
        #expect(run.result == .success(SuggestionReply(suggestions: [SuggestionContent(title: "work")])))
    }

    @Test func cancellingKillsThePluginAtOnce() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        try fx.write("p/suggest", "#!/bin/sh\ntrap '' TERM\necho $$ > pid.txt\nwhile :; do sleep 1; done\n")
        let plugin = try #require(fx.load().first)
        let runner = fx.runner()
        let pidFile = fx.folder.appending(path: "p/pid.txt")
        let task = Task { await runner.run(plugin, input: suggestionInput()) }
        try await waitUntil { (try? String(contentsOf: pidFile, encoding: .utf8))?.hasSuffix("\n") == true }
        task.cancel()
        #expect(await task.value.result == .failure(.cancelled))
    }

    @Test func aShellThatCannotStartIsReported() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run("exit 0", fx, runner: fx.runner(shell: ["/nonexistent/shell", "-c"]))
        guard case .failure(.notStarted) = run.result else { Issue.record("\(run)"); return }
    }

    /// Automations use the same login shell.
    @Test func aRealLoginShellRunsAPlugin() async throws {
        let fx = try PluginsFixture()
        defer { fx.remove() }
        let run = try await run(#"echo '{"suggestions":[]}'"#, fx, runner: fx.runner(shell: AutomationRunner.defaultShell))
        #expect(run.result == .success(SuggestionReply()))
    }
}
