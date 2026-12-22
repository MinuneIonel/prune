import CryptoKit
import Darwin
import Foundation

public struct LinkError: Error, Sendable, CustomStringConvertible {
    public var description: String
    init(_ description: String) { self.description = description }
}

public struct LinkProgress: Sendable, Equatable {
    public var doneBytes: Int64 = 0
    public var totalBytes: Int64 = 0
    public var doneFiles = 0
    public var totalFiles = 0
    public var current = ""

    public init(doneBytes: Int64 = 0, totalBytes: Int64 = 0, doneFiles: Int = 0, totalFiles: Int = 0, current: String = "") {
        self.doneBytes = doneBytes
        self.totalBytes = totalBytes
        self.doneFiles = doneFiles
        self.totalFiles = totalFiles
        self.current = current
    }
}

public struct LinkOutcome: Sendable, Identifiable, Equatable {
    public var id: String { name }
    /// Top-level item of the link.
    public var name: String
    public var files = 0
    public var bytes: Int64 = 0
    /// Why nothing was done for this item (it wasn't safe, or wasn't needed).
    public var skipped: String?
    public var error: String?

    public var succeeded: Bool { skipped == nil && error == nil }
}

public struct LinkRunReport: Sendable, Equatable {
    public enum Action: String, Sendable { case backUp, offload, bringBack }
    public var action: Action
    /// False for a dry run: `outcomes` then say what would happen.
    public var executed: Bool
    public var outcomes: [LinkOutcome]
    public var cancelled = false

    public var bytes: Int64 { outcomes.filter(\.succeeded).reduce(0) { $0 + $1.bytes } }
    public var files: Int { outcomes.filter(\.succeeded).reduce(0) { $0 + $1.files } }
    public var problems: [LinkOutcome] { outcomes.filter { !$0.succeeded } }
}

/// Acts on a link: copies to the backup, frees local copies that are verified to be on the backup, and brings
/// offloaded things back. Every method is a dry run unless `execute` is true.
///
/// The rules it never breaks: nothing on the backup is ever deleted; a newer file on the backup is never
/// overwritten; a local item only leaves (to the Trash, never deleted) after everything in it could be read, every
/// file has been compared with its copy by size, date and content right before, and the backup has its folders and
/// metadata (Finder tags and other extended attributes) too.
public struct LinkEngine: Sendable {
    static let partialSuffix = ".nspart"
    /// Files up to this size are compared by a hash of everything; bigger ones by size, date and a hash of
    /// their first and last 4 MiB, unless `thorough`. Defaults to `OffloadEngine.defaultChecksumCapMB` (1 GB)
    /// so both offload flows share the same verification policy from Settings.
    public static let defaultChecksumCapBytes: Int64 = Int64(OffloadEngine.defaultChecksumCapMB) * 1_000_000

    public var link: FolderLink
    public var home: URL
    public var probe: any VolumeProbe
    public var remover: any FileRemover
    public var history: HistoryLog?
    /// Files up to this size are hashed in full before offloading; bigger ones use size, date and head/tail 4 MiB.
    public var checksumCapBytes: Int64
    /// Hash every byte of every file on both sides before offloading (overrides `checksumCapBytes`).
    public var thorough: Bool
    public var cancel: CancellationFlag

    public init(link: FolderLink, home: URL, probe: any VolumeProbe = LiveVolumeProbe(), remover: any FileRemover,
                history: HistoryLog? = nil, checksumCapBytes: Int64 = LinkEngine.defaultChecksumCapBytes,
                thorough: Bool = false, cancel: CancellationFlag = CancellationFlag()) {
        self.link = link
        self.home = home.standardizedFileURL
        self.probe = probe
        self.remover = remover
        self.history = history
        self.checksumCapBytes = max(1, checksumCapBytes)
        self.thorough = thorough
        self.cancel = cancel
    }

    private var source: String { link.source.trimmingSuffix("/") }
    private var destination: String { link.destination.trimmingSuffix("/") }

    private func top(_ relativePath: String) -> String {
        relativePath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? relativePath
    }

    @discardableResult
    private func checkReady() throws -> VolumeStatus {
        guard FS.isDirectory(link.sourceURL) else { throw LinkError("The folder \(link.source) isn't there.") }
        let check = link.destinationCheck(probe: probe)
        guard case .ready(let status) = check else { throw LinkError(check.message) }
        let s = URL(filePath: source).resolvingSymlinksInPath().path, d = URL(filePath: destination).resolvingSymlinksInPath().path
        if s == d || s.hasPrefix(d + "/") || d.hasPrefix(s + "/") {
            throw LinkError("The folder and its backup can't be inside each other.")
        }
        return status
    }

    private func ensureSameDrive(_ expected: VolumeStatus) throws {
        guard case .ready(let now) = link.destinationCheck(probe: probe), now.identity == expected.identity else {
            throw LinkError("The external drive went away during the operation.")
        }
    }

    private func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !LinkScanner.isSkipped(name)
    }

    // MARK: Back up

    /// Copies everything that is missing from the backup or newer locally. `entries` nil = the whole link.
    public func backUp(entries: [String]? = nil, execute: Bool,
                       progress: @Sendable (LinkProgress) -> Void = { _ in }) -> LinkRunReport {
        copy(.backUp, entries: entries, execute: execute, progress: progress)
    }

    /// Copies offloaded items (only on the backup) back into the local folder.
    public func bringBack(entries: [String], execute: Bool,
                          progress: @Sendable (LinkProgress) -> Void = { _ in }) -> LinkRunReport {
        copy(.bringBack, entries: entries, execute: execute, progress: progress)
    }

    private func copy(_ action: LinkRunReport.Action, entries: [String]?, execute: Bool,
                      progress: @Sendable (LinkProgress) -> Void) -> LinkRunReport {
        let drive: VolumeStatus
        do { drive = try checkReady() } catch {
            return LinkRunReport(action: action, executed: execute,
                                 outcomes: [LinkOutcome(name: link.name, error: String(describing: error))])
        }
        let wanted: Set<FileBackupStatus> = action == .backUp ? [.missing, .changed] : [.backupOnly]
        var diffs: [FileDiff] = []
        if let entries {
            for name in entries where validName(name) { diffs += LinkScanner.diff(link, entry: name, probe: probe, cancel: cancel) }
        } else {
            diffs = LinkScanner.diff(link, probe: probe, cancel: cancel)
        }
        let todo = diffs.filter { wanted.contains($0.status) }
        var state = LinkProgress(totalBytes: todo.reduce(0) { $0 + $1.bytes }, totalFiles: todo.count)
        var outcomes: [String: LinkOutcome] = [:]
        var order: [String] = []
        let (from, to) = action == .backUp ? (source, destination) : (destination, source)
        // Bringing back leaves folders that are still here as they are, but not the ones the copying itself creates.
        var alreadyHere: Set<String> = []
        if execute, action == .bringBack {
            for name in Set(todo.map { top($0.relativePath) }) where FS.exists(URL(filePath: to + "/" + name)) {
                alreadyHere.formUnion(LinkScanner.inventory(to, entry: name, cancel: cancel).directories)
            }
        }
        for file in todo {
            if cancel.isCancelled { break }
            let name = top(file.relativePath)
            if outcomes[name] == nil { outcomes[name] = LinkOutcome(name: name); order.append(name) }
            guard outcomes[name]?.error == nil else { continue }
            state.current = file.relativePath
            progress(state)
            if execute {
                do {
                    try ensureSameDrive(drive)
                    let base = state.doneBytes
                    let target = file.backup?.relativePath ?? file.relativePath
                    try LinkIO.copyVerified(from: from + "/" + file.relativePath, to: to + "/" + target,
                                            replacing: action == .backUp ? file.backup : nil, cancel: cancel) { written in
                        var s = state
                        s.doneBytes = base + written
                        progress(s)
                    }
                    try ensureSameDrive(drive)
                } catch {
                    outcomes[name]?.error = "\(file.relativePath): \(error)"
                    continue
                }
            }
            outcomes[name]?.files += 1
            outcomes[name]?.bytes += file.bytes
            state.doneBytes += file.bytes
            state.doneFiles += 1
            progress(state)
        }
        if execute {
            for name in order where outcomes[name]?.error == nil && !cancel.isCancelled {
                do {
                    try ensureSameDrive(drive)
                    let folders = LinkScanner.inventory(from, entry: name, cancel: cancel).directories
                    // The files are safe by now. A drive that can't hold a folder's metadata doesn't undo that;
                    // offloading checks it again and refuses.
                    try mirrorFolders(folders, from: from, to: to, leaving: alreadyHere, strict: false)
                } catch {
                    outcomes[name]?.error = String(describing: error)
                }
            }
        }
        return LinkRunReport(action: action, executed: execute, outcomes: order.compactMap { outcomes[$0] },
                             cancelled: cancel.isCancelled)
    }

    /// Creates the folders missing on the other side (empty ones have no file to bring them along) and gives them
    /// their metadata, except those in `leaving`. `strict` throws when the metadata can't be stored.
    private func mirrorFolders(_ folders: [String], from: String, to: String, leaving: Set<String> = [],
                               strict: Bool) throws {
        let folds = LinkScanner.isCaseInsensitiveVolume(from) || LinkScanner.isCaseInsensitiveVolume(to)
        var names: [String: String] = [:]   // local folder -> its spelling on the other side
        for rel in folders {
            let parent = (rel as NSString).deletingLastPathComponent, name = (rel as NSString).lastPathComponent
            let parentThere = parent.isEmpty ? "" : (names[parent] ?? parent)
            let base = parentThere.isEmpty ? to : to + "/" + parentThere
            let there = LinkScanner.resolvedEntryName(in: base, matching: name, caseInsensitive: folds)
            names[rel] = parentThere.isEmpty ? there : parentThere + "/" + there
            let target = URL(filePath: base + "/" + there, directoryHint: .isDirectory)
            if FS.exists(target) {
                guard FS.isDirectory(target) else { throw LinkError("\(rel): something else has this name on the other side") }
            } else {
                do { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) } catch {
                    throw LinkError("\(rel): couldn't create the folder (\(error.localizedDescription))")
                }
            }
            if leaving.contains(names[rel] ?? rel) { continue }
            do { try LinkIO.copyMetadata(from: from + "/" + rel, to: base + "/" + there) } catch {
                if strict { throw LinkError("\(rel): \(error)") }
            }
        }
    }

    // MARK: Offload

    /// Folders that must never be moved to the Trash as a whole, whatever is linked.
    private var protectedPaths: Set<String> {
        let h = home.path(percentEncoded: false).trimmingSuffix("/")
        var out: Set<String> = [h, "/", "/Users", "/Volumes", "/Applications", "/Library", "/System"]
        for name in ["Library", "Documents", "Desktop", "Downloads", "Movies", "Music", "Pictures", "Public", "Applications"] {
            out.insert(h + "/" + name)
        }
        return out
    }

    /// Frees the local copy of each named top-level item, if and only if every file in it is on the backup:
    /// each one is compared with its copy (size, date, content) right now, the local item is re-walked to make sure
    /// nothing appeared or changed during verification, then the item goes to the Trash.
    public func offload(entries: [String], execute: Bool,
                        progress: @Sendable (LinkProgress) -> Void = { _ in }) -> LinkRunReport {
        let drive: VolumeStatus
        do { drive = try checkReady() } catch {
            return LinkRunReport(action: .offload, executed: execute,
                                 outcomes: [LinkOutcome(name: link.name, error: String(describing: error))])
        }
        var plans: [(name: String, files: [FileDiff], snapshot: LinkScanner.Inventory, outcome: LinkOutcome)] = []
        for name in entries {
            var outcome = LinkOutcome(name: name)
            let path = source + "/" + name
            var files: [FileDiff] = []
            var snapshot = LinkScanner.Inventory()
            if !validName(name) {
                outcome.error = "Not an item of this folder."
            } else if protectedPaths.contains(path)
                        || URL(filePath: path).resolvingSymlinksInPath().deletingLastPathComponent().path
                            != URL(filePath: source).resolvingSymlinksInPath().path {
                outcome.error = "This location is protected and is never moved to the Trash."
            } else {
                let walked = LinkScanner.inventory(source, entry: name, cancel: cancel)
                if let hidden = walked.unreadable.first {
                    outcome.error = "\(hidden) can't be read, so it can't be checked against the backup. Nothing was moved."
                } else if !walked.symlinks.isEmpty {
                    let n = walked.symlinks.count
                    outcome.skipped = "Contains \(n) symbolic link\(n == 1 ? "" : "s") that aren't mirrored to plain folders. Use Archive offload to preserve links."
                } else {
                    snapshot = walked
                    files = LinkScanner.diff(link, entry: name, probe: probe, cancel: cancel).filter { $0.status != .backupOnly }
                    let unsafe = files.filter { $0.status != .backedUp }
                    if files.isEmpty {
                        outcome.skipped = "Nothing local to free."
                    } else if !unsafe.isEmpty {
                        outcome.skipped = "\(unsafe.count) file\(unsafe.count == 1 ? " isn't" : "s aren't") on the backup yet. Back up first."
                        files = []
                    } else if Set(files.map(\.relativePath)) != Set(walked.files.keys) {
                        outcome.error = "Changed while it was being compared; left in place."
                    }
                }
            }
            plans.append((name, files, snapshot, outcome))
        }
        var state = LinkProgress(totalBytes: plans.reduce(0) { $0 + $1.files.reduce(0) { $0 + $1.bytes } },
                                 totalFiles: plans.reduce(0) { $0 + $1.files.count })
        var outcomes: [LinkOutcome] = []
        let fullHashCap: Int64 = thorough ? .max : checksumCapBytes
        for plan in plans {
            var outcome = plan.outcome
            defer { outcomes.append(outcome) }
            guard outcome.succeeded, !plan.files.isEmpty else { continue }
            if cancel.isCancelled { outcome.skipped = "Cancelled."; continue }
            for file in plan.files {
                if cancel.isCancelled { outcome.skipped = "Cancelled."; break }
                state.current = file.relativePath
                progress(state)
                do {
                    try ensureSameDrive(drive)
                    let here = source + "/" + file.relativePath
                    let there = destination + "/" + (file.backup?.relativePath ?? file.relativePath)
                    try LinkIO.verifySame(here, there, checksumCapBytes: fullHashCap)
                    // Tags can change without the file's date changing, and older backups were made without them.
                    if execute { try LinkIO.copyMetadata(from: here, to: there) }
                } catch {
                    outcome.error = "\(file.relativePath): \(error)"
                    break
                }
                state.doneBytes += file.bytes
                state.doneFiles += 1
            }
            guard outcome.succeeded else { continue }
            outcome.files = plan.files.count
            outcome.bytes = plan.files.reduce(0) { $0 + $1.bytes }
            if execute {
                do {
                    try ensureSameDrive(drive)
                    try mirrorFolders(plan.snapshot.directories, from: source, to: destination, strict: true)
                    let again = LinkScanner.inventory(source, entry: plan.name, cancel: cancel)
                    guard Self.sameSnapshot(plan.snapshot, again) else {
                        outcome.error = "Changed while it was being verified; left in place."
                        continue
                    }
                    try remover.trash(URL(filePath: source + "/" + plan.name))
                } catch let error as LinkError {
                    outcome.error = error.description
                } catch {
                    outcome.error = "Couldn't move it to the Trash: \(error.localizedDescription)"
                }
            }
            progress(state)
        }
        let report = LinkRunReport(action: .offload, executed: execute, outcomes: outcomes, cancelled: cancel.isCancelled)
        if execute, report.files > 0 { record(report) }
        return report
    }

    /// Both walks saw everything, and the same things.
    private static func sameSnapshot(_ a: LinkScanner.Inventory, _ b: LinkScanner.Inventory) -> Bool {
        guard a.unreadable.isEmpty, b.unreadable.isEmpty, a.symlinks.isEmpty, b.symlinks.isEmpty,
              Set(a.directories) == Set(b.directories), a.files.count == b.files.count else { return false }
        for (rel, fa) in a.files {
            guard let fb = b.files[rel], fa.size == fb.size, abs(fa.modified - fb.modified) <= 0.000_5 else { return false }
        }
        return true
    }

    private func record(_ report: LinkRunReport) {
        let items = report.outcomes.map {
            HistoryEntry.ItemRecord(ruleID: "link-offload", itemID: $0.name, displayName: "\(link.name) › \($0.name)",
                                    path: source + "/" + $0.name, method: "move to Trash (verified on backup)",
                                    estimatedBytes: $0.bytes, succeeded: $0.succeeded, error: $0.error ?? $0.skipped)
        }
        // The space comes back when the Trash is emptied, so nothing has been reclaimed yet.
        try? history?.append(HistoryEntry(id: UUID(), date: Date(), ruleIDs: ["link-offload"], items: items,
                                          estimatedBytes: report.bytes, reclaimedBytes: 0))
    }
}

/// File copying and comparing for links.
enum LinkIO {
    static let chunk = 4 << 20

    private static func open(_ path: String, _ flags: Int32, noCache: Bool = false) throws -> Int32 {
        let fd = Darwin.open(path, flags, 0o644)
        guard fd >= 0 else { throw LinkError("can't open (\(String(cString: strerror(errno))))") }
        if noCache { _ = fcntl(fd, F_NOCACHE, 1) }
        return fd
    }

    private static func readFully(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer, at offset: Int64? = nil) throws -> Int {
        var total = 0
        while total < buffer.count {
            let n: Int
            if let offset {
                n = pread(fd, buffer.baseAddress! + total, buffer.count - total, offset + Int64(total))
            } else {
                n = read(fd, buffer.baseAddress! + total, buffer.count - total)
            }
            if n < 0 { if errno == EINTR { continue }; throw LinkError("read failed (\(String(cString: strerror(errno))))") }
            if n == 0 { break }
            total += n
        }
        return total
    }

    /// SHA-256 of the whole file, or of its first and last 4 MiB plus its length.
    static func fingerprint(_ path: String, full: Bool, noCache: Bool = false) throws -> String {
        let fd = try open(path, O_RDONLY | O_NOFOLLOW, noCache: noCache)
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw LinkError("can't stat") }
        let size = Int64(st.st_size)
        var hasher = SHA256()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        if full || size <= Int64(chunk) * 2 {
            while true {
                let n = try readFully(fd, buffer)
                if n == 0 { break }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
            }
        } else {
            for offset in [0, size - Int64(chunk)] {
                let n = try readFully(fd, buffer, at: offset)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
            }
            withUnsafeBytes(of: size) { hasher.update(bufferPointer: $0) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func facts(_ path: String) throws -> (size: Int64, modified: Double, st: stat) {
        var st = stat()
        guard lstat(path, &st) == 0 else { throw LinkError("isn't there any more") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw LinkError("isn't a regular file") }
        return (Int64(st.st_size), Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9, st)
    }

    /// Throws unless `a` and `b` are the same size, the same date and have the same content.
    static func verifySame(_ a: String, _ b: String, checksumCapBytes: Int64) throws {
        let fa = try facts(a)
        let fb: (size: Int64, modified: Double, st: stat)
        do { fb = try facts(b) } catch { throw LinkError("the backup copy \(error)") }
        guard fa.size == fb.size else { throw LinkError("the backup copy is a different size") }
        guard abs(fa.modified - fb.modified) <= LinkScanner.dateTolerance else {
            throw LinkError("the backup copy has a different date")
        }
        let full = fa.size <= checksumCapBytes
        guard try fingerprint(a, full: full) == fingerprint(b, full: full, noCache: true) else {
            throw LinkError("the backup copy's content differs")
        }
    }

    /// Set by macOS as files are opened and downloaded: copied where possible, but not worth keeping a folder on the
    /// Mac for (`com.apple.macl` can't be written at all).
    static let incidentalMetadata: Set<String> = ["com.apple.macl", "com.apple.lastuseddate#PS", "com.apple.quarantine"]

    /// Gives `to` every extended attribute of `from` (Finder tags, comments, resource forks, …) and reads them back.
    /// Attributes only `to` has stay, and so do its date and permissions. Throws when one that matters couldn't be
    /// read or stored.
    static func copyMetadata(from: String, to: String) throws {
        let wanted: [String: Data]
        do { wanted = try XAttr.readAll(from) } catch { throw LinkError(String(describing: error)) }
        guard !wanted.isEmpty else { return }
        var have = (try? XAttr.readAll(to)) ?? [:]
        let stale = wanted.filter { have[$0.key] != $0.value }
        guard !stale.isEmpty else { return }
        var st = stat()
        guard lstat(to, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { throw LinkError("the copy isn't there any more") }
        // A read-only file (camera cards have them) takes no attributes, and writing some of them changes the date.
        let readOnly = st.st_mode & S_IWUSR == 0
        if readOnly { chmod(to, (st.st_mode & 0o7777) | S_IWUSR) }
        XAttr.write(stale.map { (name: $0.key, value: $0.value) }, to: to)
        if readOnly { chmod(to, st.st_mode & 0o7777) }
        var times = [st.st_atimespec, st.st_mtimespec]
        guard utimensat(AT_FDCWD, to, &times, AT_SYMLINK_NOFOLLOW) == 0 else { throw LinkError("couldn't keep the copy's date") }
        have = (try? XAttr.readAll(to)) ?? [:]
        if let lost = stale.keys.sorted().first(where: { !incidentalMetadata.contains($0) && have[$0] != wanted[$0] }) {
            throw LinkError("the backup can't keep its Finder tags or other metadata (\(lost)). Use Archive offload to preserve them.")
        }
    }

    /// Copies `from` to `to` through a temporary file next to the target, reads the copy back from the drive and
    /// compares it with what was read from the original, gives it the original's date and metadata, then renames it
    /// into place. `replacing` is the copy the comparison saw at `to`: only that one is ever replaced, not
    /// something that appeared or changed since.
    static func copyVerified(from: String, to: String, replacing: BackupCopy?, cancel: CancellationFlag,
                             written: (Int64) -> Void) throws {
        let before = try facts(from)
        let target = URL(filePath: to)
        try checkTarget(to, replacing: replacing)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = target.deletingLastPathComponent().path(percentEncoded: false)
            + "." + target.lastPathComponent + LinkEngine.partialSuffix
        var finished = false
        defer { if !finished { unlink(temp) } }

        let input = try open(from, O_RDONLY | O_NOFOLLOW)
        defer { close(input) }
        let output = try open(temp, O_WRONLY | O_CREAT | O_TRUNC)
        var outputOpen = true
        defer { if outputOpen { close(output) } }
        var hasher = SHA256()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var total = Int64(0)
        while true {
            if cancel.isCancelled { throw LinkError("cancelled") }
            let n = try readFully(input, buffer)
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
            var off = 0
            while off < n {
                let w = write(output, buffer.baseAddress! + off, n - off)
                if w < 0 { if errno == EINTR { continue }; throw LinkError("write failed (\(String(cString: strerror(errno))))") }
                off += w
            }
            total += Int64(n)
            written(total)
        }
        guard fsync(output) == 0 else { throw LinkError("couldn't flush to the drive") }
        // Same date as the original, so the two sides compare equal from now on.
        var times = [before.st.st_atimespec, before.st.st_mtimespec]
        guard futimens(output, &times) == 0 else { throw LinkError("couldn't set the copy's date") }
        _ = fchmod(output, before.st.st_mode & 0o777)
        close(output)
        outputOpen = false

        let sourceHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == before.size, try facts(from).modified == before.modified else {
            throw LinkError("changed while it was being copied")
        }
        guard try fingerprint(temp, full: true, noCache: true) == sourceHash else {
            throw LinkError("the copy read back differently from the original")
        }
        // Best effort: the copy is good without it, and offloading checks the metadata itself.
        try? copyMetadata(from: from, to: temp)
        // The copy can take hours, so look at the target again right before it's replaced.
        try checkTarget(to, replacing: replacing)
        if FS.exists(target) {
            guard rename(temp, to) == 0 else { throw LinkError("couldn't put the copy in place (\(String(cString: strerror(errno))))") }
        } else {
            do { try OffloadEngine.renameExclusive(URL(filePath: temp), target) } catch {
                throw LinkError("couldn't put the copy in place (\(error))")
            }
        }
        finished = true
    }

    /// Throws unless `path` is free or still holds exactly the copy that was compared.
    private static func checkTarget(_ path: String, replacing: BackupCopy?) throws {
        guard FS.exists(URL(filePath: path)) else { return }
        guard let replacing else { throw LinkError("something is already there") }
        let now = try facts(path)
        guard now.size == replacing.bytes, now.modified == replacing.modified else {
            throw LinkError("the backup copy changed since the comparison; compare again")
        }
    }
}
