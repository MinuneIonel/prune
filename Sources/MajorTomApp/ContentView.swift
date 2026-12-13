import GroundControl
import MajorTomCore
import SwiftUI

enum SidebarSelection: Hashable {
    case map
    case all
    case category(RuleCategory)
    case projects
    case offload
    case offloaded
    case history
}

struct ContentView: View {
    @Environment(GroundControlModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openSettings) private var openSettings
    @State private var sidebar: SidebarSelection? = ContentView.initialSidebar()
    @State private var offloadTab: OffloadHubView.Tab = ContentView.initialOffloadTab()

    /// A function, not an inline `switch`: the `@State` macro (Swift 6.4) rejects a switch expression initialiser.
    static func initialSidebar() -> SidebarSelection {
        switch Snapshotter.argument("--sidebar") {
        case "history": return .history
        case "projects": return .projects
        case "files": return .category(.files)
        case "offload", "links": return .offload
        case "offloaded": return .offloaded
        case "map": return .map
        case "clean": return .all
        default: return .map
        }
    }

    static func initialOffloadTab() -> OffloadHubView.Tab {
        Snapshotter.argument("--sidebar") == "offload" ? .archive : .links
    }
    @State private var selectedRuleID: String?

    /// The reclaimable-by-tier gauge belongs to the clean-up screens; the map and external-drive hub have their own headers.
    private var showsCleanHeader: Bool {
        switch sidebar ?? .map {
        case .map, .offload, .offloaded: false
        default: true
        }
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(selection: $sidebar)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            VStack(spacing: 0) {
                if model.environment.isFixture { FixtureBanner() }
                if model.fullDiskAccess == .denied { FullDiskAccessBanner() }
                if showsCleanHeader {
                    DiskGaugeHeader()
                    Divider()
                }
                switch sidebar ?? .map {
                case .map:
                    MapView()
                case .history:
                    HistoryView()
                case .projects:
                    ProjectsView()
                case .offload:
                    OffloadHubView(tab: $offloadTab)
                case .offloaded:
                    OffloadedView()
                case .all:
                    RulesBrowser(category: nil, selectedRuleID: $selectedRuleID)
                case .category(let c):
                    RulesBrowser(category: c, selectedRuleID: $selectedRuleID)
                }
            }
            .toolbar { MainToolbar(sidebar: sidebar ?? .map) }
            .sheet(isPresented: Binding(get: { model.offloadSession != nil },
                                        set: { if !$0 { model.dismissOffload() } })) {
                OffloadSheet().environment(model).interactiveDismissDisabled(model.offloadSession?.isRunning ?? false)
            }
            .sheet(isPresented: Binding(get: { model.restoreSession != nil },
                                        set: { if !$0 { model.dismissRestore() } })) {
                RestoreSheet().environment(model).interactiveDismissDisabled(model.restoreSession?.isRunning ?? false)
            }
            .sheet(isPresented: Binding(get: { model.links.run != nil },
                                        set: { if !$0 { model.links.dismissRun() } })) {
                LinkRunSheet().environment(model).interactiveDismissDisabled(model.links.run?.isRunning ?? false)
            }
        }
        .sheet(isPresented: Binding(get: { model.cleanSession != nil },
                                    set: { if !$0 { model.dismissResult() } })) {
            CleanSheet()
                .environment(model)
        }
        .onChange(of: sidebar) { selectedRuleID = nil }
        .onAppear { if CommandLine.arguments.contains("--open-settings") { openSettings() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refreshFullDiskAccess(); model.refreshDisk(); model.refreshDestination() } }
        }
    }
}

struct MainToolbar: ToolbarContent {
    @Environment(GroundControlModel.self) private var model
    let sidebar: SidebarSelection

    private var showsCleanActions: Bool {
        switch sidebar {
        case .all, .category, .history: true
        case .map, .projects, .offload, .offloaded: false
        }
    }

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            switch sidebar {
            case .map:
                if model.atlas.isScanning {
                    Button { model.atlas.cancelScan() } label: {
                        Label("Stop Mapping", systemImage: "stop.circle")
                    }
                    .help("Stop mapping")
                } else {
                    Button { model.atlas.startScan() } label: {
                        Label("Map Again", systemImage: "arrow.clockwise")
                    }
                    .help("Map this folder again (⌘R)")
                }
            case .projects:
                Button { model.startProjectScan() } label: {
                    Label("Rescan Projects", systemImage: "arrow.clockwise")
                }
                .disabled({ if case .scanning = model.projectScanState { return true }; return false }())
                .help("Rescan projects (⌘R)")
            case .offload, .offloaded:
                Button {
                    Task {
                        await model.refreshAllOffloads()
                        await model.scanOffloadCandidates()
                    }
                } label: {
                    Label("Recheck Drives", systemImage: "arrow.clockwise")
                }
                .disabled(model.links.isComparing)
                .help("Recheck external drives and offload status (⌘R)")
            case .history:
                Button {
                    model.reloadHistory()
                    model.refreshDisk()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Reload clean history (⌘R)")
            case .all, .category:
                if model.isScanning {
                    Button { model.cancelScan() } label: {
                        Label("Stop Scan", systemImage: "stop.circle")
                    }
                    .help("Stop scanning")
                } else {
                    Button { model.startScanAll() } label: {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }
                    .help("Rescan everything (⌘R)")
                }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            let plan = model.plan
            if showsCleanActions {
                Button {
                    Task { await model.quickClean() }
                } label: {
                    Label("Quick Clean", systemImage: "sparkles")
                }
                .help("Select every safe item (\(ByteFormat.string(model.safeReclaimable))) and review (⇧⌘K)")
                .disabled(model.safeReclaimable == 0 || model.isScanning)
            }
            if showsCleanActions || !plan.isEmpty {
                Button {
                    Task { await model.review() }
                } label: {
                    Text(plan.isEmpty ? "Review…" : "Review \(selectionSummary(plan))…")
                }
                .prominentActionButtonStyle()
                .help("Review the selected items before anything is removed (⌘↩)")
                .disabled(plan.isEmpty)
            }
        }
    }

    private func selectionSummary(_ plan: CleanPlan) -> String {
        var parts: [String] = []
        if plan.itemCount > 0 { parts.append(ByteFormat.string(plan.estimatedBytes)) }
        if plan.actionCount > 0 { parts.append("\(plan.actionCount) action\(plan.actionCount == 1 ? "" : "s")") }
        return parts.joined(separator: " + ")
    }
}

struct FixtureBanner: View {
    @Environment(GroundControlModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "testtube.2")
            Text("Fixture mode — cleaning only touches a throwaway folder; commands are simulated.")
            Spacer()
            if let root = model.environment.fixture?.root {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([root]) }
                    .buttonStyle(.link)
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.purple.opacity(0.12))
    }
}

struct FullDiskAccessBanner: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Prune doesn't have Full Disk Access").fontWeight(.semibold)
                Text("The Trash and some app caches can't be measured until you allow it. Add Prune, then come back.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open System Settings") { NSWorkspace.shared.open(FullDiskAccess.settingsURL) }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.10))
    }
}

extension View {
    /// Uses macOS 26's Liquid Glass prominent style when available, falling back to `.borderedProminent` on macOS 15.
    @ViewBuilder
    func prominentActionButtonStyle() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }
}
