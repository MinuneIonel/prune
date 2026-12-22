import Foundation
import Testing

/// `scripts/install.sh`, only ever as a dry run into a temp folder.
@Suite("Install script") struct InstallScriptTests {
    static let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "scripts/install.sh")

    func dryRun(into dest: URL) throws -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(filePath: "/bin/zsh")
        p.arguments = [Self.script.path, "--dry-run", "--no-build", "--dest", dest.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test func installsWhenPruneIsNotRunning() throws {
        let f = try Fixture()
        let r = try dryRun(into: f.root.appending(path: "Apps"))
        #expect(r.code == 0, "\(r.output)")
    }

    @Test func refusesWhileThatCopyIsRunning() throws {
        let f = try Fixture()
        let macOS = try f.dir("Apps/Prune.app/Contents/MacOS", in: f.root)
        let exe = macOS.appending(path: "Prune")
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: exe)
        let app = Process()
        app.executableURL = exe
        app.arguments = ["30"]
        try app.run()
        defer { app.terminate() }
        let r = try dryRun(into: f.root.appending(path: "Apps"))
        #expect(r.code == 1 && r.output.contains("quit it first"), "\(r.output)")
    }
}
