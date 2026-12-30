import SwiftUI

/// The disk summary under the list: a usage bar and one line, with the details
/// in a popover.
struct TotalsBar: View {
    let listedBytes: Int64
    let selectedCount: Int
    let selectedBytes: Int64
    let usedBytes: Int64
    let totalBytes: Int64
    let volumePath: String
    let isVolumeRoot: Bool
    let inaccessiblePathCount: Int
    let hasFullDiskAccess: Bool
    let onOpenFullDiskAccess: () -> Void
    let onExplainDifference: () -> Void

    @State private var showDetails = false

    private var usedFraction: Double {
        min(Double(usedBytes) / Double(max(totalBytes, 1)), 1)
    }

    private var freeBytes: Int64 {
        max(totalBytes - usedBytes, 0)
    }

    private var listedSummary: String {
        selectedCount > 0
            ? "\(selectedCount) selected, \(bytes(selectedBytes))"
            : "\(bytes(listedBytes)) listed"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: usedFraction)
                .progressViewStyle(.linear)
                .contentShape(Rectangle())
                .onTapGesture {
                    showDetails.toggle()
                }
            HStack(spacing: 8) {
                detailsButton {
                    Text("\(listedSummary) · \(bytes(usedBytes)) of \(bytes(totalBytes)) used · \(bytes(freeBytes)) free")
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !hasFullDiskAccess {
                    Button("Turn On Full Disk Access…", systemImage: "exclamationmark.triangle", action: onOpenFullDiskAccess)
                        .controlSize(.small)
                        .fixedSize()
                        .help("macOS is hiding folders from Capacity. Turn access on, then quit and reopen.")
                } else if inaccessiblePathCount > 0 {
                    Label("\(inaccessiblePathCount) unreadable", systemImage: "exclamationmark.triangle")
                        .lineLimit(1)
                        .help("Some folders couldn't be read, so sizes are a lower bound")
                }
                detailsButton {
                    Label("Details", systemImage: "info.circle")
                        .lineLimit(1)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .popover(isPresented: $showDetails, arrowEdge: .top) {
            details
        }
    }

    private func detailsButton(@ViewBuilder label: () -> some View) -> some View {
        Button {
            showDetails.toggle()
        } label: {
            label()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show disk usage details")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                row("Listed items", bytes(listedBytes))
                row("Used", "\(bytes(usedBytes)) (\(usedFraction.formatted(.percent.precision(.fractionLength(1)))))")
                row("Free", bytes(freeBytes))
                row("Total", bytes(totalBytes))
            }
            Text(isVolumeRoot ? "Disk usage for \(volumePath)" : "Figures for the containing volume, \(volumePath)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if isVolumeRoot, usedBytes > listedBytes {
                Button("Where's the other \(bytes(usedBytes - listedBytes))?") {
                    showDetails = false
                    onExplainDifference()
                }
                .buttonStyle(.link)
            }
            if inaccessiblePathCount > 0 {
                Text("Some protected or unavailable folders could not be read (\(inaccessiblePathCount)); listed sizes are a lower bound.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
            Text(value)
                .monospacedDigit()
                .gridColumnAlignment(.trailing)
        }
    }

    private func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }
}
