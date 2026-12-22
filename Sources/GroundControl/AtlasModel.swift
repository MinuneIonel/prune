import Foundation
import MajorTomCore
import Observation

/// The space map: one walk of a folder, then zooming around the result.
@MainActor
@Observable
public final class AtlasModel {
    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private var scanner: SpaceMapScanner?
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    public private(set) var map: SpaceMap?
    public private(set) var isScanning = false
    /// True while a folder is being looked through before it goes to the Trash.
    public private(set) var isCheckingTrash = false
    public private(set) var progress: SpaceMapScanner.Progress?
    /// The folder being mapped.
    public private(set) var root: URL
    /// Free/total space of the volume holding `root` (updates when mapping an external drive).
    public private(set) var volumeDisk: DiskStatus
    /// Path of the folder the map is zoomed into; nil = the root.
    public private(set) var focusPath: String?
    public internal(set) var message: String?

    /// Current app settings provider (used so project roots stay up to date).
    @ObservationIgnored public var settingsProvider: (() -> Settings)?
    /// Called after an item is moved to the Trash so the host model can reload History and disk space.
    @ObservationIgnored public var onTrashFinished: (() -> Void)?

    public init(environment: AppEnvironment) {
        self.environment = environment
        self.root = environment.context.home
        self.volumeDisk = DiskStatus.measure(environment.context.home)
    }

    public func clearMessage() { message = nil }

    public var home: URL { environment.context.home }

    public var focus: MapNode? {
        guard let map else { return nil }
        return focusPath.flatMap { map.node(at: $0) } ?? map.root
    }

    /// Root → focus.
    public var breadcrumbs: [MapNode] {
        guard let map, let focus else { return [] }
        var out = [map.root]
        var node = map.root
        while node.path != focus.path,
              let next = node.children.first(where: { focus.path == $0.path || focus.path.hasPrefix($0.path + "/") }) {
            out.append(next)
            node = next
        }
        return out
    }

    public func zoom(to node: MapNode) {
        guard node.isDirectory, !node.children.isEmpty || node.smallBytes > 0 else { return }
        focusPath = node.path
    }

    public func zoomOut() {
        let trail = breadcrumbs
        guard trail.count >= 2 else { return }
        focusPath = trail[trail.count - 2].path
    }

    public func startScan(root newRoot: URL? = nil) {
        guard !isScanning else { return }
        if let newRoot { root = newRoot.standardizedFileURL; focusPath = nil }
        volumeDisk = DiskStatus.measure(root)
        let scanner = SpaceMapScanner(root: root, home: environment.context.home,
                                      keepBytes: environment.isFixture ? 50_000 : 1_000_000)
        self.scanner = scanner
        isScanning = true
        message = nil
        progress = scanner.progress
        scanTask = Task {
            let ticker = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(150))
                    self.progress = scanner.progress
                }
            }
            let result = await Task.detached(priority: .userInitiated) { scanner.scan() }.value
            ticker.cancel()
            if let result {
                self.map = result
                if let focusPath = self.focusPath, result.node(at: focusPath) == nil { self.focusPath = nil }
            } else if !scanner.cancel.isCancelled {
                self.message = "That folder can't be read."
            }
            self.volumeDisk = DiskStatus.measure(self.root)
            self.isScanning = false
            self.progress = nil
            self.scanner = nil
        }
    }

    public func scanIfNeeded() async {
        if map == nil, !isScanning { startScan() }
        await scanTask?.value
    }

    public func cancelScan() {
        scanner?.cancel.cancel()
    }

    /// Why a node can't be moved to the Trash from the map, or nil when nothing about the item itself forbids it.
    /// Cheap enough for menus; `moveToTrash` also looks at what a folder holds.
    public func trashRefusal(_ node: MapNode) -> String? {
        let homeURL = environment.context.home.standardizedFileURL
        let home = homeURL.path(percentEncoded: false).trimmingCharacters(in: ["/"])
        let path = node.path.trimmingCharacters(in: ["/"])
        if !path.hasPrefix(home + "/") {
            return "Only things in your home folder can be moved to the Trash from here."
        }
        let rel = String(path.dropFirst(home.count + 1))
        if rel == "Library" || rel.hasPrefix("Library/") {
            return "Library items are handled under Clean Up, where each one explains what removing it costs."
        }
        if node.origin == .applePhotos || node.name.lowercased().hasSuffix(".photoslibrary") {
            return "Photo libraries are managed by Photos."
        }
        if UserFilesPolicy.isManagedLibrary(name: node.name) {
            return "App-managed libraries (Photos, Music, Final Cut, Capture One, …) stay."
        }
        if !node.isDirectory, UserFilesPolicy.isCatalogFile(name: node.name) {
            return "This is an app's catalog: every edit it holds would go with it, so it stays."
        }
        if rel == "Movies/TV" || rel.hasPrefix("Movies/TV/") || rel == "Music/Music" || rel.hasPrefix("Music/Music/") {
            return "App-managed media folders stay."
        }
        if node.name == ".git" {
            return "Git metadata stays — removing it would break repository history."
        }
        let settings = settingsProvider?() ?? environment.context.settings
        let validator = PathValidator(
            home: homeURL,
            allowedSystemRoots: environment.context.allowedSystemRoots,
            projectRoots: settings.expandedProjectRoots(home: homeURL)
        )
        let url = URL(filePath: node.path)
        do {
            try validator.validate(url, bases: [homeURL])
            try validator.validateUserFile(url, bases: [homeURL])
        } catch let err {
            return Self.refusalMessage(for: err)
        }
        if node.isDirectory, UserFilesPolicy.isProjectDirectory(node.path) {
            return "Project folders and git repositories stay — use Projects to hibernate or offload them safely."
        }
        return nil
    }

    private static func refusalMessage(for error: PathValidationError) -> String {
        switch error {
        case .outsideAllowedRoots, .outsideRuleBase:
            return "Only things in your home folder can be moved to the Trash from here."
        case .protectedLocation, .volumeRoot:
            return "This folder is part of macOS's layout and stays."
        case .projectRoot:
            return "Project roots and git repositories stay — use Projects to hibernate or offload them safely."
        case .insideProject:
            return "Files inside a project or git repository stay — use Projects to manage them."
        case .managedLibrary:
            return "App-managed libraries (Photos, Music, Final Cut, Capture One, …) stay."
        case .insidePackage:
            return "Items inside an app bundle, library, or package can't be trashed individually."
        case .symlinkEscape:
            return "This path goes through a symbolic link outside your home folder and stays."
        case .missing:
            return "This item is no longer on disk."
        case .notAbsolute, .relativeComponents:
            return "This path can't be verified safely."
        }
    }

    private static func refusalMessage(for found: UserFilesPolicy.ProtectedContent, in node: MapNode) -> String {
        let inside = found.path.hasPrefix(node.path + "/") ? String(found.path.dropFirst(node.path.count + 1)) : node.name
        return switch found.kind {
        case .project: "“\(node.name)” holds a project or git repository (\(inside)), so it stays. Use Projects for that part."
        case .library: "“\(node.name)” holds an app-managed library (\(inside)), so it stays."
        case .catalog: "“\(node.name)” holds an app's catalog (\(inside)), so it stays."
        case .unreadable: "“\(node.name)” holds something that can't be read (\(inside)), so there's no telling what would go with it. It stays."
        }
    }

    /// Moves one item to the Trash (the fixture's own Trash folder in fixture mode), logs it, then maps again.
    /// A folder is walked first: it stays when anything protected is inside.
    public func moveToTrash(_ node: MapNode) async {
        if let reason = trashRefusal(node) {
            message = reason
            return
        }
        guard !isScanning, !isCheckingTrash else { return }
        if node.isDirectory, !UserFilesPolicy.isPackage(name: node.name, path: node.path) {
            isCheckingTrash = true
            defer { isCheckingTrash = false }
            message = "Checking what's inside “\(node.name)”…"
            let settings = settingsProvider?() ?? environment.context.settings
            let roots = Set(settings.expandedProjectRoots(home: environment.context.home).map {
                "/" + $0.standardizedFileURL.path(percentEncoded: false).trimmingCharacters(in: ["/"])
            })
            let path = node.path
            let found = await Task.detached(priority: .userInitiated) {
                UserFilesPolicy.protectedContent(below: path, projectRoots: roots)
            }.value
            message = nil
            if let found {
                message = Self.refusalMessage(for: found, in: node)
                return
            }
            // The walk took a moment: a map may have started, or the item changed.
            guard !isScanning else { return }
            if let reason = trashRefusal(node) {
                message = reason
                return
            }
        }
        do {
            try environment.remover.trash(URL(filePath: node.path))
            let item = HistoryEntry.ItemRecord(
                ruleID: "space-map",
                itemID: node.path,
                displayName: node.name,
                path: node.path,
                method: "move to Trash",
                estimatedBytes: node.size,
                succeeded: true,
                error: nil
            )
            let entry = HistoryEntry(
                id: UUID(),
                date: Date(),
                ruleIDs: ["space-map"],
                items: [item],
                estimatedBytes: node.size,
                reclaimedBytes: 0
            )
            try? environment.history.append(entry)
            onTrashFinished?()
            startScan()
        } catch {
            message = "Couldn't move “\(node.name)” to the Trash: \(error.localizedDescription)"
        }
    }
}
