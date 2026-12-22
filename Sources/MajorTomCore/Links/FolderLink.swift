import Darwin
import Foundation

/// A working folder on this Mac paired with its copy on another drive. Prune compares the two,
/// copies what's missing, and can free the local copy of things that are safely on the other side.
public struct FolderLink: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    /// Absolute path of the working folder.
    public var source: String
    /// Absolute path of the backup folder (usually on an external drive).
    public var destination: String
    /// Backed-up items untouched for this many days are suggested for offloading.
    public var offloadAfterDays: Int

    public init(id: UUID = UUID(), name: String, source: String, destination: String, offloadAfterDays: Int = 60) {
        self.id = id
        self.name = name
        self.source = source
        self.destination = destination
        self.offloadAfterDays = offloadAfterDays
    }

    public var sourceURL: URL { URL(filePath: source, directoryHint: .isDirectory) }
    public var destinationURL: URL { URL(filePath: destination, directoryHint: .isDirectory) }

    /// Checks via `probe` (default `LiveVolumeProbe`) whether the backup drive is genuinely mounted as an external
    /// drive or network share — refusing stale `/Volumes/<Drive>` directories left behind on the internal disk.
    public func destinationCheck(probe: any VolumeProbe = LiveVolumeProbe()) -> DestinationCheck {
        DestinationCheck.checkFolderOrAnchor(destinationURL, probe: probe)
    }

    /// True when the drive holding the backup folder is connected and writable on an external/network volume.
    public func isDestinationConnected(probe: any VolumeProbe = LiveVolumeProbe()) -> Bool {
        destinationCheck(probe: probe).isReady
    }

    public var destinationConnected: Bool { isDestinationConnected() }
}

/// How one file compares with its copy.
public enum FileBackupStatus: String, Codable, Sendable {
    /// Same size and date on both sides.
    case backedUp
    /// Not on the backup at all.
    case missing
    /// On both sides, but the local one is newer or a different size.
    case changed
    /// On both sides, but the backup's copy is the newer one, or it isn't clear which copy belongs to which file
    /// (names that differ only in case). Never overwritten automatically.
    case conflict
    /// Only on the backup (offloaded earlier, or deleted locally).
    case backupOnly
}

public struct FileDiff: Sendable, Hashable {
    /// Path below the link's folders, e.g. `Shoot 12/raw/DSC_0001.ARW`.
    public var relativePath: String
    public var status: FileBackupStatus
    /// Logical size of the local file (of the backup's for `backupOnly`).
    public var bytes: Int64
    public var lastUsed: Date?
    public var modified: Date?
    /// The backup's copy this file was compared with; nil when there is none.
    public var backup: BackupCopy? = nil
}

/// A file on the backup as the comparison saw it.
public struct BackupCopy: Sendable, Hashable {
    /// Its own path below the backup folder: on a case-sensitive drive the spelling can differ from the local one.
    public var relativePath: String
    public var bytes: Int64
    /// Seconds since 1970.
    public var modified: Double
}

public enum EntryState: String, Codable, Sendable {
    case backedUp, partial, notBackedUp, offloaded, conflict
}

/// One top-level item of a linked folder — typically a shoot or a project — summed up.
public struct LinkEntry: Codable, Sendable, Identifiable, Hashable {
    public var id: String { name }
    public var name: String
    public var isDirectory: Bool
    public var kind: FileKind
    public var localBytes: Int64 = 0
    public var localCount = 0
    public var backedUpBytes: Int64 = 0
    public var pendingBytes: Int64 = 0
    public var pendingCount = 0
    public var conflictCount = 0
    public var backupOnlyBytes: Int64 = 0
    public var backupOnlyCount = 0
    /// Newest open or change of anything local in it.
    public var lastUsed: Date?
    /// Newest change of anything local in it.
    public var lastModified: Date?
    /// The state comes from the last comparison, because the backup drive isn't connected now.
    public var remembered = false

    public var state: EntryState {
        if conflictCount > 0 { return .conflict }
        if localCount == 0 { return .offloaded }
        if pendingCount == 0 { return .backedUp }
        return backedUpBytes == 0 ? .notBackedUp : .partial
    }

    public func daysUntouched(now: Date = Date()) -> Int? {
        lastUsed.map { max(0, Int(now.timeIntervalSince($0) / 86400)) }
    }

    /// Fully on the backup and left alone long enough: its local copy can go.
    public func isOffloadCandidate(afterDays: Int, now: Date = Date()) -> Bool {
        state == .backedUp && localBytes > 0 && (daysUntouched(now: now) ?? 0) >= afterDays
    }
}

public struct LinkReport: Codable, Sendable {
    public var linkID: UUID
    public var scannedAt: Date
    public var sourceExists: Bool
    public var destinationConnected: Bool
    /// When the two sides were last actually compared (differs from `scannedAt` while the drive is away).
    public var comparedAt: Date?
    /// Biggest local first, then offloaded ones.
    public var entries: [LinkEntry]

    public var localBytes: Int64 { entries.reduce(0) { $0 + $1.localBytes } }
    public var backedUpBytes: Int64 { entries.reduce(0) { $0 + $1.backedUpBytes } }
    public var pendingBytes: Int64 { entries.reduce(0) { $0 + $1.pendingBytes } }
    public var pendingCount: Int { entries.reduce(0) { $0 + $1.pendingCount } }
    public var backupOnlyBytes: Int64 { entries.reduce(0) { $0 + $1.backupOnlyBytes } }
    public var conflictCount: Int { entries.reduce(0) { $0 + $1.conflictCount } }

    public func offloadCandidates(afterDays: Int, now: Date = Date()) -> [LinkEntry] {
        entries.filter { !$0.remembered && $0.isOffloadCandidate(afterDays: afterDays, now: now) }
    }
}

/// Links and the last comparison of each, as JSON next to the settings.
public final class LinkStore: Sendable {
    public let directory: URL

    public init(directory: URL = AppSupport.directory().appending(path: "links", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    private var listURL: URL { directory.appending(path: "links.json") }
    private func reportURL(_ id: UUID) -> URL { directory.appending(path: "report-\(id.uuidString).json") }

    public func load() -> [FolderLink] {
        guard let data = try? Data(contentsOf: listURL) else { return [] }
        return (try? JSONDecoder().decode([FolderLink].self, from: data)) ?? []
    }

    public func save(_ links: [FolderLink]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(links).write(to: listURL, options: .atomic)
    }

    public func lastReport(_ id: UUID) -> LinkReport? {
        guard let data = try? Data(contentsOf: reportURL(id)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(LinkReport.self, from: data)
    }

    public func remember(_ report: LinkReport) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try? enc.encode(report).write(to: reportURL(report.linkID), options: .atomic)
    }

    public func forget(_ id: UUID) {
        try? FileManager.default.removeItem(at: reportURL(id))
    }
}

/// Compares the two sides of a link. Read-only.
public enum LinkScanner {
    /// Dates on exFAT/FAT drives are kept to two seconds.
    static let dateTolerance: TimeInterval = 2

    struct FileFact {
        var size: Int64
        var modified: Double
        var used: Double
    }

    static func isSkipped(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || (name.hasPrefix(".") && name.hasSuffix(LinkEngine.partialSuffix))
            || [".localized", ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100"].contains(name)
    }

    /// What a walk found, and what it couldn't look at.
    struct Inventory {
        /// Keyed by relative path.
        var files: [String: FileFact] = [:]
        /// Parents before children, starting with the walked item itself.
        var directories: [String] = []
        /// Not followed or mirrored.
        var symlinks: [String] = []
        /// Folders and items that couldn't be read: the rest says nothing about what is in them.
        var unreadable: [String] = []
    }

    /// Everything below `root` (optionally only below its top-level item `entry`).
    static func inventory(_ root: String, entry: String? = nil, cancel: CancellationFlag) -> Inventory {
        var out = Inventory()
        func visit(_ path: String, _ rel: String) {
            if cancel.isCancelled { return }
            var st = stat()
            guard lstat(path, &st) == 0 else {
                out.unreadable.append(rel)
                return
            }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                if !rel.isEmpty { out.directories.append(rel) }
                guard let names = DiskSizer.readDirectory(path) else {
                    out.unreadable.append(rel)
                    return
                }
                for name in names where !isSkipped(name) {
                    visit(path + "/" + name, rel.isEmpty ? name : rel + "/" + name)
                }
            case S_IFREG:
                guard !rel.isEmpty else { return }
                let m = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
                let a = Double(st.st_atimespec.tv_sec) + Double(st.st_atimespec.tv_nsec) / 1e9
                out.files[rel] = FileFact(size: Int64(st.st_size), modified: m, used: max(m, a))
            case S_IFLNK:
                if !rel.isEmpty { out.symlinks.append(rel) }
            default:
                // A pipe, socket or device: nothing that could be copied or compared.
                out.unreadable.append(rel)
            }
        }
        if let entry {
            visit(root + "/" + entry, entry)
        } else {
            visit(root, "")
        }
        return out
    }

    static func walk(_ root: String, entry: String? = nil, cancel: CancellationFlag) -> [String: FileFact] {
        inventory(root, entry: entry, cancel: cancel).files
    }

    /// True when the volume holding `path` (or its nearest existing ancestor) is case-insensitive
    /// (standard macOS APFS, exFAT, FAT32, SMB shares).
    static func isCaseInsensitiveVolume(_ path: String) -> Bool {
        var cur = path
        while !cur.isEmpty && !FS.exists(URL(filePath: cur)) {
            let parent = (cur as NSString).deletingLastPathComponent
            if parent == cur { break }
            cur = parent
        }
        guard !cur.isEmpty else { return false }
        return pathconf(cur, _PC_CASE_SENSITIVE) == 0
    }

    static func resolvedEntryName(in root: String, matching entry: String, caseInsensitive: Bool) -> String {
        if FS.exists(URL(filePath: root + "/" + entry)) { return entry }
        guard caseInsensitive else { return entry }
        return DiskSizer.listDirectory(root).first { $0.caseInsensitiveCompare(entry) == .orderedSame } ?? entry
    }

    /// File-by-file comparison, sorted by path. `entry` limits it to one top-level item.
    /// When `caseInsensitive` is nil, case sensitivity is detected from the source and destination volumes so
    /// mixed-case names across APFS/exFAT/SMB (e.g. `Shoot1` vs `shoot1`) match instead of looping forever.
    public static func diff(_ link: FolderLink, entry: String? = nil,
                            probe: any VolumeProbe = LiveVolumeProbe(),
                            caseInsensitive: Bool? = nil,
                            cancel: CancellationFlag = CancellationFlag()) -> [FileDiff] {
        let srcRoot = link.source.trimmingSuffix("/")
        let dstRoot = link.destination.trimmingSuffix("/")
        let connected = link.isDestinationConnected(probe: probe)
        let foldCase = caseInsensitive ?? (connected && (isCaseInsensitiveVolume(srcRoot) || isCaseInsensitiveVolume(dstRoot)))
        let localEntry = entry.map { resolvedEntryName(in: srcRoot, matching: $0, caseInsensitive: foldCase) }
        let remoteEntry = entry.map { resolvedEntryName(in: dstRoot, matching: $0, caseInsensitive: foldCase) }
        let local = walk(srcRoot, entry: localEntry, cancel: cancel)
        let remote = connected ? walk(dstRoot, entry: remoteEntry, cancel: cancel) : [:]
        return compare(local: local, remote: remote, foldCase: foldCase,
                       destinationFolds: caseInsensitive ?? isCaseInsensitiveVolume(dstRoot))
    }

    /// Pairs up the two sides. With `foldCase`, names that differ only in case belong together, but only while that
    /// is unambiguous: an exact match always wins, and with several candidates nothing is assumed (`conflict`).
    static func compare(local: [String: FileFact], remote: [String: FileFact], foldCase: Bool,
                        destinationFolds: Bool) -> [FileDiff] {
        var remoteByKey: [String: [String]] = [:]
        var localCount: [String: Int] = [:]
        if foldCase {
            for rel in remote.keys { remoteByKey[rel.lowercased(), default: []].append(rel) }
            for rel in local.keys { localCount[rel.lowercased(), default: 0] += 1 }
        }
        /// The backup's path for a local file, or `ambiguous` when more than one pairing is possible.
        func partner(of rel: String) -> (path: String?, ambiguous: Bool) {
            if remote[rel] != nil { return (rel, false) }
            guard foldCase else { return (nil, false) }
            let key = rel.lowercased()
            let candidates = remoteByKey[key] ?? []
            // Two local files, one name on the drive: writing either could replace the other.
            if localCount[key, default: 0] > 1 { return (nil, destinationFolds) }
            return candidates.count > 1 ? (nil, true) : (candidates.first, false)
        }

        var matched: Set<String> = []
        var out: [FileDiff] = []
        out.reserveCapacity(local.count)
        for (rel, l) in local {
            let status: FileBackupStatus
            var backup: BackupCopy?
            let (path, ambiguous) = partner(of: rel)
            if let path, let r = remote[path] {
                matched.insert(path)
                backup = BackupCopy(relativePath: path, bytes: r.size, modified: r.modified)
                let sameDate = abs(l.modified - r.modified) <= dateTolerance
                if l.size == r.size && sameDate {
                    status = .backedUp
                } else if r.modified > l.modified + dateTolerance || (l.size != r.size && r.modified > l.modified) {
                    status = .conflict
                } else {
                    status = .changed
                }
            } else {
                status = ambiguous ? .conflict : .missing
            }
            out.append(FileDiff(relativePath: rel, status: status, bytes: l.size,
                                lastUsed: Date(timeIntervalSince1970: l.used),
                                modified: Date(timeIntervalSince1970: l.modified), backup: backup))
        }
        for (rel, r) in remote where !matched.contains(rel) {
            out.append(FileDiff(relativePath: rel, status: .backupOnly, bytes: r.size, lastUsed: nil,
                                modified: Date(timeIntervalSince1970: r.modified)))
        }
        return out.sorted { $0.relativePath < $1.relativePath }
    }

    /// Sums the comparison up per top-level item. With the backup drive away, states are carried over from
    /// `previous` for items that haven't changed locally since, and marked `remembered`.
    public static func report(_ link: FolderLink, previous: LinkReport? = nil,
                              probe: any VolumeProbe = LiveVolumeProbe(),
                              caseInsensitive: Bool? = nil,
                              cancel: CancellationFlag = CancellationFlag()) -> LinkReport {
        let connected = link.isDestinationConnected(probe: probe)
        let sourceExists = FS.isDirectory(link.sourceURL)
        var byName: [String: LinkEntry] = [:]
        var kindBytes: [String: [Int64]] = [:]
        let source = link.source.trimmingSuffix("/")
        for file in diff(link, probe: probe, caseInsensitive: caseInsensitive, cancel: cancel) {
            let top = file.relativePath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? file.relativePath
            let isDirectory = file.relativePath.contains("/")
            var e = byName[top] ?? LinkEntry(name: top, isDirectory: isDirectory, kind: .other)
            if isDirectory { e.isDirectory = true }
            switch file.status {
            case .backupOnly:
                e.backupOnlyBytes += file.bytes
                e.backupOnlyCount += 1
            case .backedUp, .missing, .changed, .conflict:
                e.localBytes += file.bytes
                e.localCount += 1
                if let d = file.lastUsed { e.lastUsed = max(e.lastUsed ?? d, d) }
                if let d = file.modified { e.lastModified = max(e.lastModified ?? d, d) }
                let name = String(file.relativePath.split(separator: "/").last ?? "")
                kindBytes[top, default: Array(repeating: 0, count: FileKind.allCases.count)][FileClassifier.kind(ofFile: name).rawValue] += file.bytes
                switch file.status {
                case .backedUp: e.backedUpBytes += file.bytes
                case .conflict: e.conflictCount += 1
                default:
                    e.pendingBytes += file.bytes
                    e.pendingCount += 1
                }
            }
            byName[top] = e
        }
        var entries: [LinkEntry] = byName.values.map { entry in
            var e = entry
            if let kb = kindBytes[e.name], let top = kb.indices.max(by: { kb[$0] < kb[$1] }), kb[top] > 0 {
                e.kind = FileKind(rawValue: top) ?? .other
            }
            return e
        }
        var comparedAt: Date? = connected ? Date() : nil
        if !connected, let previous, let then = previous.comparedAt {
            comparedAt = then
            let old = Dictionary(uniqueKeysWithValues: previous.entries.map { ($0.name, $0) })
            entries = entries.map { entry in
                var e = entry
                guard let was = old[e.name], was.state == .backedUp, was.localBytes == e.localBytes,
                      was.localCount == e.localCount, (e.lastModified ?? .distantPast) <= then else { return e }
                e.backedUpBytes = e.localBytes
                e.pendingBytes = 0
                e.pendingCount = 0
                e.remembered = true
                return e
            }
            // Things that were only on the backup are still worth showing while the drive is away.
            for was in previous.entries where was.localCount == 0 && byName[was.name] == nil
                && !FS.exists(URL(filePath: source + "/" + was.name)) {
                var e = was
                e.remembered = true
                entries.append(e)
            }
        }
        entries.sort { a, b in
            a.localBytes != b.localBytes ? a.localBytes > b.localBytes : a.backupOnlyBytes > b.backupOnlyBytes
        }
        return LinkReport(linkID: link.id, scannedAt: Date(), sourceExists: sourceExists,
                          destinationConnected: connected, comparedAt: comparedAt, entries: entries)
    }
}
