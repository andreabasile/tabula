import Foundation
import Testing
@testable import TabulaCore

struct TunnelManagerTests {
    let owner = UUID()
    let tunnelScript = PreConnectScript(script: "aws ssm start-session …", waitsForPort: true, timeoutSeconds: 2)

    @Test func skipsScriptWhenPortAlreadyOpen() async throws {
        let launcher = FakeLauncher()
        let manager = TunnelManager(launcher: launcher, probe: FakeProbe(openAfterChecks: 0), pollInterval: .milliseconds(5))
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        #expect(launcher.launched.isEmpty)
    }

    @Test func launchesAndWaitsForThePort() async throws {
        let launcher = FakeLauncher()
        let manager = TunnelManager(launcher: launcher, probe: FakeProbe(openAfterChecks: 4), pollInterval: .milliseconds(5))
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        #expect(launcher.launched == ["aws ssm start-session …"])
        #expect(launcher.processes.first?.isRunning == true)
    }

    @Test func failsWithScriptOutputWhenScriptExitsWithError() async {
        let launcher = FakeLauncher(exitCode: 255, output: "Token has expired")
        let manager = TunnelManager(launcher: launcher, probe: FakeProbe(openAfterChecks: nil), pollInterval: .milliseconds(5))
        await #expect(throws: PreConnectScriptError.scriptFailed(exitCode: 255, output: "Token has expired")) {
            try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        }
    }

    @Test func timesOutAndKillsTheScriptWhenPortNeverOpens() async {
        let launcher = FakeLauncher()
        let manager = TunnelManager(launcher: launcher, probe: FakeProbe(openAfterChecks: nil), pollInterval: .milliseconds(5))
        let quick = PreConnectScript(script: "sleep 100", waitsForPort: true, timeoutSeconds: 1)
        await #expect(throws: PreConnectScriptError.self) {
            try await manager.prepare(quick, host: "127.0.0.1", port: 1, owner: owner)
        }
        #expect(launcher.processes.first?.isRunning == false)
    }

    @Test func sharedTunnelClosesOnlyWhenLastOwnerReleases() async throws {
        let launcher = FakeLauncher()
        let probe = FakeProbe(openAfterChecks: 2)
        let manager = TunnelManager(launcher: launcher, probe: probe, pollInterval: .milliseconds(5))
        let other = UUID()
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: other)
        await manager.release(owner: owner)
        #expect(launcher.processes.first?.isRunning == true)
        await manager.release(owner: other)
        #expect(launcher.processes.first?.isRunning == false)
        #expect(launcher.launched.count == 1)
    }

    @Test func oneShotScriptsRunEveryTimeAndMustSucceed() async throws {
        let launcher = FakeLauncher(exitCode: 0, exitsImmediately: true)
        let manager = TunnelManager(launcher: launcher, probe: FakeProbe(openAfterChecks: 0), pollInterval: .milliseconds(5))
        let oneShot = PreConnectScript(script: "aws sso login --profile x", waitsForPort: false)
        try await manager.prepare(oneShot, host: "h", port: 1, owner: owner)
        try await manager.prepare(oneShot, host: "h", port: 1, owner: owner)
        #expect(launcher.launched.count == 2)
    }

    @Test func emptyScriptDoesNothing() async throws {
        let launcher = FakeLauncher()
        let manager = TunnelManager(launcher: launcher, probe: FakeProbe(openAfterChecks: nil))
        try await manager.prepare(PreConnectScript(script: "  \n"), host: "h", port: 1, owner: owner)
        #expect(launcher.launched.isEmpty)
    }

    @Test func tunnelThatAnsweredAndFellSilentIsRelaunched() async throws {
        let launcher = FakeLauncher()
        let manager = TunnelManager(launcher: launcher, probe: ScriptedProbe([false, true, false, true]), pollInterval: .milliseconds(5))
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        #expect(launcher.launched.count == 2)
        #expect(launcher.processes.first?.isRunning == false)
        #expect(launcher.processes.last?.isRunning == true)
    }

    @Test func tunnelThatNeverAnsweredIsReusedByConcurrentConnections() async throws {
        let launcher = FakeLauncher()
        let manager = TunnelManager(launcher: launcher, probe: FakeProbe(openAfterChecks: 4), pollInterval: .milliseconds(5))
        async let first: Void = manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        async let second: Void = manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: UUID())
        _ = try await (first, second)
        #expect(launcher.launched.count == 1)
    }

    @Test func concurrentReconnectsRelaunchADeadTunnelOnlyOnce() async throws {
        let launcher = FakeLauncher()
        let gate = Gate()
        let probe = ScriptedProbe([{ false }, { true }, { await gate.wait(); return false }, { false }, { true }])
        let manager = TunnelManager(launcher: launcher, probe: probe, pollInterval: .milliseconds(5))
        let (late, early) = (UUID(), UUID())
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        let lateReconnect = Task { try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: late) }
        await probe.waitForCalls(3)
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: early)
        gate.open()
        try await lateReconnect.value
        #expect(launcher.launched.count == 2)
        #expect(launcher.processes.last?.isRunning == true)
        await manager.release(owner: late)
        await manager.release(owner: early)
        #expect(launcher.processes.last?.isRunning == true)
        await manager.release(owner: owner)
        #expect(launcher.processes.last?.isRunning == false)
    }

    @Test func relaunchStopsTheOldGroupEvenAfterTheShellExited() async throws {
        let launcher = FakeLauncher(exitCode: 0, exitsImmediately: true)
        let manager = TunnelManager(launcher: launcher, probe: ScriptedProbe([false, true, false, true]), pollInterval: .milliseconds(5))
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner)
        #expect(launcher.launched.count == 2)
        #expect(launcher.processes.first?.stopRequests == 1)
    }

    @Test func failureOfAReplacedProcessKeepsItsReplacement() async throws {
        let launcher = FakeLauncher()
        let gate = Gate()
        let probe = ScriptedProbe([{ false }, { await gate.wait(); return false }, { false }, { true }])
        let manager = TunnelManager(launcher: launcher, probe: probe, pollInterval: .milliseconds(5))
        let other = UUID()
        let starting = Task { try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: owner) }
        await probe.waitForCalls(2)
        launcher.processes.first?.exit(1)
        try await manager.prepare(tunnelScript, host: "127.0.0.1", port: 15432, owner: other)
        gate.open()
        await #expect(throws: PreConnectScriptError.self) { try await starting.value }
        await manager.release(owner: owner)
        await manager.release(owner: other)
        #expect(launcher.processes.last?.isRunning == false)
    }

    @Test func realShellRunsScripts() async throws {
        let process = try SystemScriptLauncher().launch("echo tunnel-ok; exit 3")
        for _ in 0..<100 where process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        #expect(process.exitCode == 3)
        try await Task.sleep(for: .milliseconds(50))
        #expect(process.output.contains("tunnel-ok"))
    }
}

struct PreConnectScriptStorageTests {
    @Test func oldFilesWithoutScriptStillDecode() throws {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"x","tag":"local","group":"","safeMode":"silent","kind":{"postgres":{"_0":{"host":"h","port":5432,"user":"u","database":"d","sslMode":"PREFERRED","passwordStorage":"keychain"}}}}]"#
        let connections = try JSONDecoder().decode([ConnectionConfig].self, from: Data(json.utf8))
        #expect(connections.first?.preConnectScript == nil)
    }

    @Test func scriptIsSavedWithTheConnection() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tabula-\(UUID().uuidString)/c.json")
        let store = ConnectionStore(fileURL: url, secrets: InMemorySecrets())
        let connection = ConnectionConfig(name: "prod", kind: .postgres(PostgresSettings(port: 15432)), preConnectScript: PreConnectScript(script: "bash ~/tunnel.sh"))
        try store.save(connection, password: nil)
        #expect(try store.load().first?.preConnectScript?.script == "bash ~/tunnel.sh")
    }

    @Test func tablePlusStartupScriptIsImported() throws {
        let json = #"[{"Name":"g","connections":[{"ConnectionName":"p","Driver":"PostgreSQL","DatabaseHost":"127.0.0.1","DatabasePort":15432,"StartupBashScript":"bash tunnel.sh"}],"groups":[]}]"#
        let imported = try TablePlusImporter.parse(json: Data(json.utf8))
        #expect(imported.connections.first?.connection.preConnectScript == PreConnectScript(script: "bash tunnel.sh"))
        #expect(imported.connections.first?.warnings.contains { $0.contains("bash tunnel.sh") } == true)
    }
}

// MARK: - Test doubles

final class FakeProbe: PortProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var checks = 0
    private let openAfterChecks: Int?

    /// nil: never opens.
    init(openAfterChecks: Int?) {
        self.openAfterChecks = openAfterChecks
    }

    func isOpen(host: String, port: Int) async -> Bool {
        lock.withLock {
            defer { checks += 1 }
            guard let openAfterChecks else { return false }
            return checks >= openAfterChecks
        }
    }
}

/// Answers in order, then `fallback`; an answer can suspend to interleave concurrent callers.
final class ScriptedProbe: PortProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [@Sendable () async -> Bool]
    private var calls = 0
    private let fallback: Bool

    init(_ answers: [@Sendable () async -> Bool], then fallback: Bool = true) {
        self.answers = answers
        self.fallback = fallback
    }

    convenience init(_ answers: [Bool], then fallback: Bool = true) {
        self.init(answers.map { answer in { answer } }, then: fallback)
    }

    func isOpen(host: String, port: Int) async -> Bool {
        let next = lock.withLock {
            calls += 1
            return answers.isEmpty ? nil : answers.removeFirst()
        }
        guard let next else { return fallback }
        return await next()
    }

    func waitForCalls(_ count: Int) async {
        while lock.withLock({ calls < count }) { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    func open() { lock.withLock { isOpen = true } }
    func wait() async {
        while !lock.withLock({ isOpen }) { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

final class FakeProcess: RunningScript, @unchecked Sendable {
    private let lock = NSLock()
    private var running: Bool
    private var code: Int32?
    private var stops = 0
    let output: String

    init(exitCode: Int32?, output: String, exitsImmediately: Bool) {
        self.code = exitCode
        self.output = output
        self.running = !(exitsImmediately || exitCode != nil)
    }

    var isRunning: Bool { lock.withLock { running } }
    var exitCode: Int32? { lock.withLock { running ? nil : (code ?? 15) } }
    var stopRequests: Int { lock.withLock { stops } }
    func requestStop() { lock.withLock { running = false; stops += 1 } }
    func finishStop(by deadline: ContinuousClock.Instant) {}
    func exit(_ exitCode: Int32) { lock.withLock { running = false; code = exitCode } }
}

final class FakeLauncher: ScriptLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [String] = []
    private var started: [FakeProcess] = []
    private let exitCode: Int32?
    private let output: String
    private let exitsImmediately: Bool

    init(exitCode: Int32? = nil, output: String = "", exitsImmediately: Bool = false) {
        self.exitCode = exitCode
        self.output = output
        self.exitsImmediately = exitsImmediately
    }

    var launched: [String] { lock.withLock { scripts } }
    var processes: [FakeProcess] { lock.withLock { started } }

    func launch(_ script: String) throws -> RunningScript {
        let process = FakeProcess(exitCode: exitCode, output: output, exitsImmediately: exitsImmediately)
        lock.withLock {
            scripts.append(script)
            started.append(process)
        }
        return process
    }
}

/// A Python one-liner bound to `port` that runs `onEachClient` with `c`, the accepted socket.
func pythonListener(port: Int, onEachClient: String) -> String {
    "import socket; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', \(port))); s.listen(50); [(lambda c: (\(onEachClient)))(s.accept()[0]) for _ in iter(int, 1)]"
}

let answersN = "c.recv(8), c.sendall(b'N'), c.close()"

struct TunnelIntegrationTests {
    /// A real "tunnel": zsh starts a listener two levels deep, like aws → session-manager-plugin.
    @Test func opensWaitsAndTearsDownARealListener() async throws {
        let port = Int.random(in: 40000...49000)
        let manager = TunnelManager(launcher: SystemScriptLauncher(), probe: PostgresProbe())
        let listener = pythonListener(port: port, onEachClient: answersN)
        let script = PreConnectScript(script: "sleep 0.5; /bin/zsh -c \"python3 -c \\\"\(listener)\\\"\"", waitsForPort: true, timeoutSeconds: 10)
        let owner = UUID()

        #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port) == false)
        try await manager.prepare(script, host: "127.0.0.1", port: port, owner: owner)
        #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port))

        await manager.release(owner: owner)
        try await Task.sleep(for: .milliseconds(500))
        #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port) == false)
    }
}

struct PostgresProbeTests {
    func withListener(onEachClient: String?, _ body: (Int) async throws -> Void) async throws {
        let port = Int.random(in: 30000...39000)
        let mute = "import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', \(port))); s.listen(50); time.sleep(60)"
        let code = onEachClient.map { pythonListener(port: port, onEachClient: $0) } ?? mute
        let process = try ShellProcess(script: "python3 -c \"\(code)\"")
        defer { process.terminate() }
        try await Task.sleep(for: .milliseconds(500))
        try await body(port)
    }

    @Test func listenerThatAnswersTheSSLRequestIsOpen() async throws {
        try await withListener(onEachClient: answersN) { port in
            #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port))
        }
    }

    /// The hung session-manager-plugin: it accepts connections but never forwards a byte.
    @Test func listenerThatNeverAnswersIsClosed() async throws {
        try await withListener(onEachClient: nil) { port in
            let started = ContinuousClock.now
            #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port) == false)
            #expect(ContinuousClock.now - started < .seconds(7))
        }
    }

    @Test func listenerThatHangsUpIsClosed() async throws {
        try await withListener(onEachClient: "c.close()") { port in
            #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port) == false)
        }
    }
}

struct TunnelProcessGroupTests {
    /// The bug seen live: zsh exits, its children are re-parented to launchd and keep the
    /// tunnel open. Signalling the process group must still reach them.
    @Test func releaseKillsChildrenEvenAfterTheShellExited() async throws {
        let port = Int.random(in: 50000...59000)
        let manager = TunnelManager(launcher: SystemScriptLauncher(), probe: PostgresProbe())
        let listener = pythonListener(port: port, onEachClient: answersN)
        let script = PreConnectScript(script: "python3 -c \"\(listener)\" & sleep 0.3; exit 0", waitsForPort: true, timeoutSeconds: 10)
        let owner = UUID()
        try await manager.prepare(script, host: "127.0.0.1", port: port, owner: owner)
        #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port))
        try await Task.sleep(for: .milliseconds(400))
        await manager.release(owner: owner)
        try await Task.sleep(for: .milliseconds(500))
        #expect(await PostgresProbe().isOpen(host: "127.0.0.1", port: port) == false)
    }
}

struct ShellProcessTests {
    /// Quitting cannot wait for a deferred kill: a script that ignores SIGTERM is killed before terminate() returns.
    @Test func terminateKillsScriptsThatIgnoreSIGTERM() async throws {
        let process = try ShellProcess(script: "trap '' TERM; sleep 30")
        try await Task.sleep(for: .milliseconds(300))
        process.terminate()
        for _ in 0..<50 where kill(-process.processGroup, 0) == 0 {
            _ = process.exitCode
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(kill(-process.processGroup, 0) != 0)
    }
}

struct TunnelShutdownTests {
    /// At quit the app waits 2 s: tunnels that ignore SIGTERM must share one grace period, not get one each.
    @Test func releaseAllStopsStubbornTunnelsTogether() async throws {
        let launcher = RecordingLauncher()
        let manager = TunnelManager(launcher: launcher, probe: OpensAfterLaunchProbe(), pollInterval: .milliseconds(10))
        let script = PreConnectScript(script: "trap '' TERM; sleep 30", waitsForPort: true, timeoutSeconds: 5)
        try await manager.prepare(script, host: "127.0.0.1", port: 1, owner: UUID())
        try await manager.prepare(script, host: "127.0.0.1", port: 2, owner: UUID())
        try await Task.sleep(for: .milliseconds(300))
        let started = ContinuousClock.now
        await manager.releaseAll()
        #expect(ContinuousClock.now - started < .milliseconds(1700))
        for process in launcher.processes {
            for _ in 0..<50 where kill(-process.processGroup, 0) == 0 {
                _ = process.exitCode
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(kill(-process.processGroup, 0) != 0)
        }
    }
}

/// Closed on the first check of each port, open from the second: every prepare launches its script.
final class OpensAfterLaunchProbe: PortProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var checked: Set<Int> = []

    func isOpen(host: String, port: Int) async -> Bool {
        lock.withLock { !checked.insert(port).inserted }
    }
}

final class RecordingLauncher: ScriptLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var started: [ShellProcess] = []
    var processes: [ShellProcess] { lock.withLock { started } }

    func launch(_ script: String) throws -> RunningScript {
        let process = try ShellProcess(script: script)
        lock.withLock { started.append(process) }
        return process
    }
}

struct TunnelRegistryTests {
    func makeRegistry(alive: [Int32: [String]], killed: KillLog) -> TunnelRegistry {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tabula-\(UUID().uuidString)/tunnels.json")
        return TunnelRegistry(fileURL: url, system: .init(
            groupCommands: { alive[$0] ?? [] },
            killGroup: { killed.append($0) }
        ))
    }

    @Test func reapsOnlyGroupsStillRunningOurScript() {
        let killed = KillLog()
        let registry = makeRegistry(alive: [
            100: ["bash ~/scripts/db-tunnel.sh test", "session-manager-plugin …"],
            200: ["/usr/bin/some-other-program"],
        ], killed: killed)
        registry.record(processGroup: 100, script: "bash ~/scripts/db-tunnel.sh test")
        registry.record(processGroup: 200, script: "bash ~/scripts/db-tunnel.sh prod")
        registry.record(processGroup: 300, script: "bash gone.sh")
        let reaped = registry.reapOrphans()
        #expect(killed.groups == [100])
        #expect(reaped.map(\.processGroup) == [100])
        #expect(registry.reapOrphans().isEmpty)
    }

    @Test func forgottenGroupsAreNotReaped() {
        let killed = KillLog()
        let registry = makeRegistry(alive: [100: ["bash tunnel.sh"]], killed: killed)
        registry.record(processGroup: 100, script: "bash tunnel.sh")
        registry.forget(processGroup: 100)
        registry.reapOrphans()
        #expect(killed.groups.isEmpty)
    }
}

final class KillLog: @unchecked Sendable {
    private let lock = NSLock()
    private var killed: [Int32] = []
    func append(_ group: Int32) { lock.withLock { killed.append(group) } }
    var groups: [Int32] { lock.withLock { killed } }
}
