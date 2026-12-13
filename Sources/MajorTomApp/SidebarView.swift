import GroundControl
import MajorTomCore
import SwiftUI

struct SidebarView: View {
    @Environment(GroundControlModel.self) private var model
    @Binding var selection: SidebarSelection?

    var body: some View {
        List(selection: $selection) {
            Section("Space") {
                Label {
                    HStack {
                        Text("Map")
                        Spacer()
                        if model.atlas.isScanning {
                            ProgressView().controlSize(.mini)
                        } else if let map = model.atlas.map {
                            Text(ByteFormat.string(map.root.size)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "circle.hexagongrid")
                }
                .tag(SidebarSelection.map)
            }
            Section("External Drives") {
                Label {
                    HStack {
                        Text("Offload")
                        Spacer()
                        if model.isScanningOffloadCandidates || model.links.isComparing {
                            ProgressView().controlSize(.mini)
                        } else if model.links.pendingBytes > 0 {
                            Text(ByteFormat.string(model.links.pendingBytes)).monospacedDigit().foregroundStyle(.orange)
                                .help("Not on the backup drive yet")
                        } else if model.totalOffloadableBytes > 0 {
                            Text(ByteFormat.string(model.totalOffloadableBytes))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .help("Ready to offload to an external drive")
                        }
                    }
                } icon: {
                    let anyReady = model.destinationCheck.isReady || model.links.links.contains { model.links.isDestinationConnected($0) }
                    Image(systemName: anyReady ? "externaldrive" : "externaldrive.badge.xmark")
                }
                .help("Back up linked folders or archive stale projects, Xcode archives and cold files to an external drive")
                .tag(SidebarSelection.offload)
                Label("Offloaded", systemImage: "shippingbox.and.arrow.backward")
                    .badge(model.totalOffloadedCount == 0 ? nil : Text("\(model.totalOffloadedCount)"))
                    .tag(SidebarSelection.offloaded)
            }
            Section("Clean Up") {
                row("Everything", systemImage: "square.stack.3d.up", bytes: model.reclaimable(category: nil))
                    .tag(SidebarSelection.all)
                ForEach(model.categories, id: \.self) { category in
                    row(category.title, systemImage: category.symbol, bytes: model.reclaimable(category: category),
                        scanning: model.rules(in: category).contains { model.scanningRuleIDs.contains($0.id) })
                        .tag(SidebarSelection.category(category))
                }
            }
            Section("Hibernation") {
                Label {
                    HStack {
                        Text("Projects")
                        Spacer()
                        if model.isScanningProjects && !model.projectsSized {
                            ProgressView().controlSize(.mini)
                        } else if !model.staleProjects.isEmpty {
                            Text(ByteFormat.string(model.staleStrippable))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .help("\(model.staleProjects.count) stale projects could free this by hibernating")
                        }
                    }
                } icon: {
                    Image(systemName: "moon.zzz")
                }
                .tag(SidebarSelection.projects)
            }
            Section("Log") {
                Label("History", systemImage: "clock.arrow.circlepath")
                    .badge(model.history.isEmpty ? nil : Text("\(model.history.count)"))
                    .tag(SidebarSelection.history)
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ title: String, systemImage: String, bytes: Int64, scanning: Bool = false) -> some View {
        Label {
            HStack {
                Text(title)
                Spacer()
                if scanning {
                    ProgressView().controlSize(.mini)
                } else if model.hasScanned {
                    Text(bytes > 0 ? ByteFormat.string(bytes) : "—")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: systemImage)
        }
    }
}

extension RuleCategory {
    var symbol: String {
        switch self {
        case .media: "camera.aperture"
        case .xcode: "hammer"
        case .android: "smartphone"
        case .javascript: "curlybraces"
        case .packageManagers: "shippingbox"
        case .ides: "chevron.left.forwardslash.chevron.right"
        case .containers: "cube"
        case .system: "gearshape"
        case .projects: "folder"
        case .files: "doc"
        }
    }
}

extension Tier {
    var color: Color {
        switch self {
        case .safe: .green
        case .costsTime: .orange
        case .review: .red
        }
    }

    var title: String {
        switch self {
        case .safe: "Safe"
        case .costsTime: "Costs time"
        case .review: "Review"
        }
    }

    var explanation: String {
        switch self {
        case .safe: "Comes back by itself; nothing for you to do."
        case .costsTime: "Works again after a re-download or rebuild you'll notice."
        case .review: "Your data, or not automatically recoverable."
        }
    }
}

struct TierBadge: View {
    let tier: Tier

    var body: some View {
        Text(tier.title)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .foregroundStyle(tier.color)
            .background(tier.color.opacity(0.14), in: Capsule())
            .help(tier.explanation)
    }
}
