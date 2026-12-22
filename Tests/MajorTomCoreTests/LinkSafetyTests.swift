import Darwin
import Foundation
import Testing
@testable import MajorTomCore

/// Ways a linked folder could lose something on its way to the backup or the Trash.
@Suite("Linked folder safety") struct LinkSafetyTests {
    typealias World = LinksTests.World
    static let tag = "com.example.tag"

    func setTag(_ value: String, on url: URL) {
        let bytes = Array(value.utf8)
        #expect(setxattr(url.path, Self.tag, bytes, bytes.count, 0, XATTR_NOFOLLOW) == 0)
    }

    func tag(of url: URL) -> String? {
        XAttr.read(url.path).first { $0.name == Self.tag }.map { String(decoding: $0.value, as: UTF8.self) }
    }

    // MARK: Folders that can't be read

    @Test func offloadRefusesWhenASubfolderCannotBeRead() throws {
        let w = try World()
        try w.put("Shoot/preview.jpg")
        try w.put("Shoot/Originals/only-copy.arw", remote: false)
        let locked = w.work.appending(path: "Shoot/Originals")
        #expect(chmod(locked.path, 0) == 0)
        defer {
            chmod(locked.path, 0o755)
            chmod(w.trash.appending(path: "Shoot/Originals").path, 0o755)
        }

        let report = w.engine().offload(entries: ["Shoot"], execute: true)
        #expect(report.files == 0)
        #expect(report.problems.first?.error?.contains("Originals") == true)
        #expect(FS.exists(w.work.appending(path: "Shoot/preview.jpg")))
        #expect(!FS.exists(w.trash.appending(path: "Shoot")))
    }

    @Test func offloadRefusesWhatItCannotCopy() throws {
        let w = try World()
        try w.put("Shoot/a.arw")
        #expect(mkfifo(w.work.appending(path: "Shoot/pipe").path, 0o644) == 0)
        let report = w.engine().offload(entries: ["Shoot"], execute: true)
        #expect(report.files == 0 && report.problems.first?.error?.contains("Shoot/pipe") == true)
        #expect(FS.exists(w.work.appending(path: "Shoot/pipe")))
    }

    @Test func aUsersOwnNspartFileIsBackedUpLikeAnyOther() throws {
        let w = try World()
        try w.put("Shoot/a.arw")
        try w.put("Shoot/export.nspart", remote: false)
        #expect(w.engine().offload(entries: ["Shoot"], execute: true).files == 0)
        #expect(w.engine().backUp(execute: true).files == 1)
        #expect(FS.exists(w.backup.appending(path: "Shoot/export.nspart")))
    }

    // MARK: Finder tags, other metadata and empty folders

    @Test func metadataAndEmptyFoldersSurviveBackupOffloadAndBringBack() throws {
        let w = try World()
        try w.put("Shoot/a.arw", remote: false)
        try w.f.dir("Studio/Shoot/Selects")
        setTag("file", on: w.work.appending(path: "Shoot/a.arw"))
        setTag("folder", on: w.work.appending(path: "Shoot"))

        #expect(w.engine().backUp(execute: true).problems.isEmpty)
        #expect(tag(of: w.backup.appending(path: "Shoot/a.arw")) == "file")
        #expect(tag(of: w.backup.appending(path: "Shoot")) == "folder")
        #expect(FS.isDirectory(w.backup.appending(path: "Shoot/Selects")))

        #expect(w.engine().offload(entries: ["Shoot"], execute: true).problems.isEmpty)
        #expect(w.engine().bringBack(entries: ["Shoot"], execute: true).problems.isEmpty)
        #expect(tag(of: w.work.appending(path: "Shoot/a.arw")) == "file")
        #expect(tag(of: w.work.appending(path: "Shoot")) == "folder")
        #expect(FS.isDirectory(w.work.appending(path: "Shoot/Selects")))
    }

    /// Backups made before metadata was copied, or tags changed since: the date and content still match.
    @Test func offloadBringsTheBackupsMetadataUpToDateFirst() throws {
        let w = try World()
        try w.put("Shoot/a.arw")
        setTag("new", on: w.work.appending(path: "Shoot/a.arw"))
        setTag("old", on: w.backup.appending(path: "Shoot/a.arw"))

        #expect(w.engine().offload(entries: ["Shoot"], execute: false).problems.isEmpty)
        #expect(tag(of: w.backup.appending(path: "Shoot/a.arw")) == "old")   // a dry run writes nothing
        #expect(w.engine().offload(entries: ["Shoot"], execute: true).problems.isEmpty)
        #expect(tag(of: w.backup.appending(path: "Shoot/a.arw")) == "new")
    }

    @Test func offloadRefusesWhenTheBackupCannotKeepTheMetadata() throws {
        let w = try World()
        try w.put("Shoot/a.arw")
        setTag("only here", on: w.work.appending(path: "Shoot/a.arw"))
        let copy = w.backup.appending(path: "Shoot/a.arw")
        #expect(chflags(copy.path, UInt32(UF_IMMUTABLE)) == 0)   // locked in Finder
        defer { chflags(copy.path, 0) }

        let report = w.engine().offload(entries: ["Shoot"], execute: true)
        #expect(report.files == 0 && !report.problems.isEmpty)
        #expect(FS.exists(w.work.appending(path: "Shoot/a.arw")))
    }

    /// Camera cards often hold read-only files.
    @Test func readOnlyFilesKeepTheirMetadataToo() throws {
        let w = try World()
        try w.put("New/a.arw", remote: false)
        try w.put("Old/b.arw")
        for url in [w.work.appending(path: "New/a.arw"), w.work.appending(path: "Old/b.arw")] { setTag("x", on: url) }
        for url in [w.work.appending(path: "New/a.arw"), w.backup.appending(path: "Old/b.arw")] {
            #expect(chmod(url.path, 0o444) == 0)
        }
        #expect(w.engine().backUp(execute: true).problems.isEmpty)
        #expect(tag(of: w.backup.appending(path: "New/a.arw")) == "x")
        #expect(w.engine().offload(entries: ["New", "Old"], execute: true).problems.isEmpty)
        #expect(tag(of: w.backup.appending(path: "Old/b.arw")) == "x")
        let mode = try FileManager.default.attributesOfItem(atPath: w.backup.appending(path: "Old/b.arw").path)[.posixPermissions]
        #expect(mode as? Int == 0o444)
    }

    /// Writing a resource fork onto the backup must not make its copy look newer than the original.
    @Test func updatingMetadataKeepsTheBackupsDate() throws {
        let w = try World()
        try w.put("Shoot/a.arw")
        let fork = [UInt8](repeating: 7, count: 300)
        #expect(setxattr(w.work.appending(path: "Shoot/a.arw").path, "com.apple.ResourceFork", fork, fork.count, 0, 0) == 0)
        try FileTimes.set(w.work.appending(path: "Shoot/a.arw"), modified: Date(timeIntervalSinceNow: -100 * 86400))
        let copy = w.backup.appending(path: "Shoot/a.arw")
        let before = try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date
        #expect(w.engine().offload(entries: ["Shoot"], execute: true).problems.isEmpty)
        #expect(XAttr.read(copy.path).contains { $0.name == "com.apple.ResourceFork" })
        #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate] as? Date == before)
    }

    // MARK: Never over something newer

    @Test func backUpLeavesACopyThatChangedAfterTheComparison() throws {
        let w = try World()
        try w.put("Edit/grade.drp", daysAgo: 50)
        try Data(repeating: 0x62, count: 7000).write(to: w.work.appending(path: "Edit/grade.drp"))
        let copy = w.backup.appending(path: "Edit/grade.drp")

        // Another Mac saves to the share between the comparison and the copy.
        let report = w.engine().backUp(execute: true) { p in
            if p.current == "Edit/grade.drp", p.doneBytes == 0 {
                try? Data(repeating: 0x63, count: 10).write(to: copy)
            }
        }
        #expect(report.problems.count == 1)
        #expect(try Data(contentsOf: copy) == Data(repeating: 0x63, count: 10))
    }

    @Test func backUpLeavesAFileThatAppearedAfterTheComparison() throws {
        let w = try World()
        try w.put("Edit/grade.drp", remote: false)
        try w.f.dir("Studio Backup/Edit", in: w.f.root.appending(path: "Drive"))
        let copy = w.backup.appending(path: "Edit/grade.drp")
        let report = w.engine().backUp(execute: true) { p in
            if p.doneBytes == 0 { try? Data(repeating: 0x63, count: 10).write(to: copy) }
        }
        #expect(report.problems.count == 1)
        #expect(try Data(contentsOf: copy) == Data(repeating: 0x63, count: 10))
    }

    @Test func bringBackLeavesAFileThatAppearedMeanwhile() throws {
        let w = try World()
        try w.put("Shoot/a.arw", bytes: 9_000_000, local: false)
        let local = w.work.appending(path: "Shoot/a.arw")
        // Appears while the copy is under way, after the first check.
        let report = w.engine().bringBack(entries: ["Shoot"], execute: true) { p in
            if p.doneBytes > 0, p.doneFiles == 0 { try? Data(repeating: 0x63, count: 10).write(to: local) }
        }
        #expect(report.problems.count == 1)
        #expect(try Data(contentsOf: local).count == 10)
    }
}

/// Pairing names that differ only in case, for drives this Mac's own (case-insensitive) disk can't stand in for.
@Suite("Linked folder name matching") struct LinkMatchingTests {
    func fact(_ day: Double, size: Int64 = 10) -> LinkScanner.FileFact {
        .init(size: size, modified: day * 86400, used: day * 86400)
    }

    @Test func theExactSpellingWinsOverAnOlderLookAlike() throws {
        // The NAS has an old A.mov and an a.mov newer than ours.
        let diffs = LinkScanner.compare(local: ["a.mov": fact(5)], remote: ["A.mov": fact(1), "a.mov": fact(9)],
                                        foldCase: true, destinationFolds: false)
        #expect(diffs.first { $0.relativePath == "a.mov" }?.status == .conflict)
        #expect(diffs.first { $0.relativePath == "A.mov" }?.status == .backupOnly)
    }

    @Test func severalLookAlikesAreAConflict() {
        let diffs = LinkScanner.compare(local: ["Clip.mov": fact(5)], remote: ["CLIP.mov": fact(1), "clip.mov": fact(9)],
                                        foldCase: true, destinationFolds: false)
        #expect(diffs.first { $0.relativePath == "Clip.mov" }?.status == .conflict)
    }

    @Test func twoLocalFilesNeverShareOneNameOnTheDrive() {
        let diffs = LinkScanner.compare(local: ["A.mov": fact(5), "a.mov": fact(5)], remote: [:],
                                        foldCase: true, destinationFolds: true)
        #expect(diffs.allSatisfy { $0.status == .conflict })
    }

    @Test func aDifferentlySpelledCopyKeepsItsOwnPath() {
        let diffs = LinkScanner.compare(local: ["Shoot/A.mov": fact(5)], remote: ["shoot/a.mov": fact(5)],
                                        foldCase: true, destinationFolds: false)
        #expect(diffs.count == 1 && diffs.first?.status == .backedUp)
        #expect(diffs.first?.backup?.relativePath == "shoot/a.mov")
    }
}
