import Foundation
import Testing
@testable import GroundControl
@testable import MajorTomCore

/// The linked-folders flow through the model, against the fixture's Studio folder and its fake drive.
@MainActor
@Suite("Ground Control model: linked folders and map")
struct LinksModelTests {
    final class World {
        let world: FixtureWorld
        init() throws { world = try FixtureWorld.create(scale: 0.05) }
        deinit { world.destroy() }
        var env: AppEnvironment { AppEnvironment.fixture(world) }
        func url(_ rel: String) -> URL { world.home.appending(path: rel) }
    }

    @Test func compareBackUpOffloadAndBringBack() async throws {
        let w = try World()
        let model = GroundControlModel(environment: w.env)
        let links = model.links
        let link = try #require(links.selectedLink)
        await links.compareAll()
        let report = try #require(links.reports[link.id])
        #expect(report.pendingCount == 6)   // 2 of Club residency, 3 of Lookbook, the edited Festival set
        #expect(report.offloadCandidates(afterDays: link.offloadAfterDays).map(\.name) == ["2026-03 Starman promo"])
        // The fixture's Archive tour starts on the backup only, so it surfaces in the unified Offloaded list right away.
        #expect(links.offloadedItems.map(\.entry.name) == ["2025 Archive tour"])
        #expect(model.totalOffloadedCount == 1)

        // Nothing can be offloaded that isn't fully on the backup, however it is selected.
        links.checked = ["2026-11 Lookbook shoot", "2026-10 Club residency"]
        links.reviewOffload(link)
        #expect(links.run == nil)

        // Back up: review first, nothing copied until confirmed.
        links.reviewBackUp(link)
        #expect(links.run?.phase == .confirm && links.run?.files == 6)
        #expect(!FS.exists(w.world.driveFolder.appending(path: "Studio Backup/2026-11 Lookbook shoot")))
        await links.confirmRun()
        guard case .finished(let backup) = links.run?.phase else { Issue.record("backup didn't finish"); return }
        #expect(backup.problems.isEmpty && backup.files == 6)
        links.dismissRun()
        #expect(links.reports[link.id]?.pendingCount == 0)

        // Offload the suggested shoot: to the fixture Trash, backup kept, logged and immediately visible in History & Offloaded.
        links.checkOffloadCandidates(link)
        #expect(links.checked == ["2026-03 Starman promo", "2026-06 Festival visuals"])   // both old, both safe now
        links.checked = ["2026-03 Starman promo"]
        links.reviewOffload(link)
        #expect(links.run?.entries == ["2026-03 Starman promo"])
        await links.confirmRun()
        guard case .finished(let offload) = links.run?.phase else { Issue.record("offload didn't finish"); return }
        #expect(offload.problems.isEmpty && offload.files == 4)
        links.dismissRun()
        #expect(!FS.exists(w.url("Studio/2026-03 Starman promo")))
        #expect(FS.exists(w.world.trashFolder.appending(path: "2026-03 Starman promo/raw/DSC_0412.ARW")))
        #expect(FS.exists(w.world.driveFolder.appending(path: "Studio Backup/2026-03 Starman promo/raw/DSC_0412.ARW")))
        #expect(w.world.historyLog.entries().last?.ruleIDs == ["link-offload"])
        #expect(model.history.first?.ruleIDs == ["link-offload"])
        #expect(model.historyRuleTitle(for: "link-offload") == "Linked folder offload")
        #expect(model.totalOffloadedCount == 2)
        let entry = try #require(links.reports[link.id]?.entries.first { $0.name == "2026-03 Starman promo" })
        #expect(entry.state == .offloaded)

        // And back again.
        links.reviewBringBack(link, entry: entry)
        await links.confirmRun()
        links.dismissRun()
        #expect(FS.exists(w.url("Studio/2026-03 Starman promo/raw/DSC_0412.ARW")))
        #expect(links.reports[link.id]?.entries.first { $0.name == "2026-03 Starman promo" }?.state == .backedUp)
        #expect(model.totalOffloadedCount == 1)
    }

    @Test func linksShareExternalDriveValidationAndChecksumSettings() throws {
        let w = try World()
        let model = GroundControlModel(environment: w.env)
        let source = w.url("Music")
        let localBackup = w.url("LocalBackup")
        try FileManager.default.createDirectory(at: localBackup, withIntermediateDirectories: true)
        // Refuses linking to a folder on the internal disk (same probe as Archive offload).
        #expect(model.links.problem(source: source, destination: localBackup)?.contains("external drive") == true)
        // Shares Settings → External checksum cap ("Any size" -> Int64.max).
        #expect(model.links.checksumCapBytes == 1_024_000_000)
        model.setChecksumCapMB(1_000_000)
        #expect(model.links.checksumCapBytes == .max)
    }

    @Test func linksCanBeAddedAndRemovedWithoutTouchingFolders() async throws {
        let w = try World()
        let links = GroundControlModel(environment: w.env).links
        let source = w.url("Music"), drive = w.world.driveFolder.appending(path: "Music Backup")
        #expect(links.problem(source: source, destination: source) != nil)
        #expect(links.problem(source: source, destination: source.appending(path: "Stems")) != nil)
        let link = try #require(links.addLink(name: "", source: source, destination: drive))
        #expect(link.name == "Music" && links.links.count == 2)
        #expect(w.world.linkStore.load().count == 2)
        links.removeLink(link)
        #expect(links.links.count == 1 && FS.exists(source.appending(path: "Stems/set-intro.wav")))
    }

    @Test func mapScansZoomsAndRefusesProtectedFolders() async throws {
        let w = try World()
        let atlas = GroundControlModel(environment: w.env).atlas
        await atlas.scanIfNeeded()
        let map = try #require(atlas.map)
        #expect(map.root.bytes(of: .video) > 0 && map.origins.contains { $0.origin == .resolve })
        let studio = try #require(map.root.children.first { $0.name == "Studio" })
        atlas.zoom(to: studio)
        #expect(atlas.focus?.name == "Studio" && atlas.breadcrumbs.count == 2)
        atlas.zoomOut()
        #expect(atlas.focus?.path == map.root.path)
        let movies = try #require(map.root.children.first { $0.name == "Movies" })
        #expect(atlas.trashRefusal(movies) != nil)
        #expect(atlas.trashRefusal(studio) == nil)
        let library = try #require(map.root.children.first { $0.name == "Library" })
        #expect(library.children.allSatisfy { atlas.trashRefusal($0) != nil })
    }

    @Test func mapRefusesProjectsManagedLibrariesAndSymlinkEscapesAndLogsTrashToHistory() async throws {
        let w = try World()
        let model = GroundControlModel(environment: w.env)
        let atlas = model.atlas

        // Create a Capture One catalog, a git repo, a symlink escape, and a plain removable folder.
        let catalog = w.url("Pictures/Catalog.cocatalog")
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: catalog.appending(path: "Catalog.cocatalogdb"))
        let repo = w.url("ScratchRepo")
        try FileManager.default.createDirectory(at: repo.appending(path: ".git"), withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: repo.appending(path: "README.md"))
        let outside = w.world.root.appending(path: "OutsideDir")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: outside.appending(path: "secret.dat"))
        try FileManager.default.createSymbolicLink(atPath: w.url("EscapeLink").path, withDestinationPath: outside.path)
        let disposable = w.url("ScratchDump")
        try FileManager.default.createDirectory(at: disposable, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: disposable.appending(path: "old.bin"))

        await atlas.scanIfNeeded()
        let map = try #require(atlas.map)

        // Configured project root (~WebstormProjects) and any .git repo are refused.
        let webstorm = try #require(map.root.children.first { $0.name == "WebstormProjects" })
        #expect(atlas.trashRefusal(webstorm) != nil)
        let repoNode = try #require(map.root.children.first { $0.name == "ScratchRepo" })
        #expect(atlas.trashRefusal(repoNode) != nil)
        // Managed Capture One catalog is refused.
        let catalogNode = MapNode(name: "Catalog.cocatalog", path: catalog.path, size: 100_000, isDirectory: true,
                                  kind: .photo, origin: nil, lastUsed: nil, children: [], smallBytes: 0,
                                  smallCount: 0, kindBytes: Array(repeating: 0, count: FileKind.allCases.count))
        #expect(atlas.trashRefusal(catalogNode) != nil)
        // Path through a symlink escaping home is refused.
        let escapedNode = MapNode(name: "secret.dat", path: w.url("EscapeLink/secret.dat").path, size: 100_000,
                                  isDirectory: false, kind: .other, origin: nil, lastUsed: nil, children: [],
                                  smallBytes: 0, smallCount: 0, kindBytes: [])
        #expect(atlas.trashRefusal(escapedNode) != nil)

        // Plain user folder can be trashed and is appended to history.jsonl as "space-map".
        let dumpNode = try #require(map.root.children.first { $0.name == "ScratchDump" })
        #expect(atlas.trashRefusal(dumpNode) == nil)
        await atlas.moveToTrash(dumpNode)
        #expect(!FS.exists(disposable))
        #expect(FS.exists(w.world.trashFolder.appending(path: "ScratchDump/old.bin")))
        #expect(model.history.first?.ruleIDs == ["space-map"])
        #expect(model.historyRuleTitle(for: "space-map") == "Space map")
    }

    @Test func mapRefusesFoldersThatHoldSomethingProtected() async throws {
        let w = try World()
        let atlas = GroundControlModel(environment: w.env).atlas
        let fm = FileManager.default
        for (folder, inside) in [("HasRepo", "client/site/.git/HEAD"), ("HasLibrary", "old/Family.photoslibrary/database/Photos.sqlite"),
                                 ("HasCatalog", "2024/Weddings.lrcat")] {
            let file = w.url(folder + "/" + inside)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: 100_000).write(to: file)
        }
        let locked = w.url("HasLocked/private")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: w.url("HasLocked/a.bin"))
        #expect(chmod(locked.path, 0) == 0)
        defer { chmod(locked.path, 0o755) }

        await atlas.scanIfNeeded()
        let map = try #require(atlas.map)
        for name in ["HasRepo", "HasLibrary", "HasCatalog", "HasLocked"] {
            let node = try #require(map.root.children.first { $0.name == name })
            atlas.clearMessage()
            await atlas.moveToTrash(node)
            #expect(FS.exists(w.url(name)), "\(name) was moved to the Trash")
            #expect(atlas.message != nil)
        }
    }

    @Test func mapRefusesAFolderAroundAConfiguredProjectRoot() async throws {
        let w = try World()
        let model = GroundControlModel(environment: w.env)
        // No project files in it: only the setting says this folder is one.
        let file = w.url("Work/clients/brief.pdf")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: file)
        var settings = model.atlas.settingsProvider?() ?? Settings()
        settings.projectRoots = ["~/Work/clients"]
        model.atlas.settingsProvider = { [settings] in settings }
        await model.atlas.scanIfNeeded()
        let work = try #require(model.atlas.map?.root.children.first { $0.name == "Work" })
        await model.atlas.moveToTrash(work)
        #expect(FS.exists(file))
        #expect(model.atlas.message?.contains("clients") == true)
    }

    @Test func mapRefusesACatalogFileItself() async throws {
        let w = try World()
        let atlas = GroundControlModel(environment: w.env).atlas
        let file = w.url("Loose/Weddings.lrcat")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: file)
        let node = MapNode(name: "Weddings.lrcat", path: file.path, size: 100_000, isDirectory: false, kind: .photo,
                           origin: nil, lastUsed: nil, children: [], smallBytes: 0, smallCount: 0, kindBytes: [])
        #expect(atlas.trashRefusal(node) != nil)
    }

    @Test func linksSupportPerEntryDiffPerEntryBackupAndPersistedThoroughToggle() async throws {
        let w = try World()
        let model = GroundControlModel(environment: w.env)
        let links = model.links
        let link = try #require(links.selectedLink)
        await links.compareAll()

        let lookbook = try #require(links.reports[link.id]?.entries.first { $0.name == "2026-11 Lookbook shoot" })
        let diffs = await links.diff(for: link, entry: lookbook)
        #expect(diffs.count == 3 && diffs.allSatisfy { $0.status == .missing })

        // Back up just one shoot, leaving Club residency untouched.
        links.reviewBackUp(link, entry: lookbook)
        #expect(links.run?.entries == ["2026-11 Lookbook shoot"] && links.run?.files == 3)
        await links.confirmRun()
        links.dismissRun()
        #expect(links.reports[link.id]?.entries.first { $0.name == "2026-11 Lookbook shoot" }?.state == .backedUp)
        #expect(links.reports[link.id]?.entries.first { $0.name == "2026-10 Club residency" }?.state == .partial)

        // Toggling thoroughVerification persists into Settings.offloadChecksumCapMB.
        #expect(!links.thoroughVerification)
        links.thoroughVerification = true
        #expect(model.settings.offloadChecksumCapMB == 1_000_000)
        #expect(w.world.settingsStore.load().offloadChecksumCapMB == 1_000_000)
        links.thoroughVerification = false
        #expect(model.settings.offloadChecksumCapMB == OffloadEngine.defaultChecksumCapMB)
    }
}
