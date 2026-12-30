import SwiftUI

/// What can be found out about disk space that the scan doesn't list.
nonisolated struct SpaceBreakdown: Sendable {
    struct Volume: Sendable, Identifiable {
        let name: String
        let bytes: Int64
        var id: String { name }
    }

    /// Volumes that share the disk's free space but aren't part of the scan.
    var otherVolumes: [Volume] = []
    var snapshotCount = 0
    var hasFullDiskAccess = true

    /// Without this, macOS hides many folders, including other apps' data.
    static var hasFullDiskAccess: Bool {
        // This folder can only be listed with Full Disk Access.
        (try? FileManager.default.contentsOfDirectory(
            atPath: NSHomeDirectory() + "/Library/Safari"
        )) != nil
    }

    static func measure(volume: URL) async -> SpaceBreakdown {
        await Task.detached(priority: .userInitiated) {
            SpaceBreakdown(
                otherVolumes: otherVolumes(sharingDiskWith: volume),
                snapshotCount: output(of: "/usr/bin/tmutil", ["listlocalsnapshots", volume.path])
                    .split(separator: UInt8(ascii: "\n"))
                    .filter { String(decoding: $0, as: UTF8.self).hasPrefix("com.apple.TimeMachine.") }
                    .count,
                hasFullDiskAccess: hasFullDiskAccess
            )
        }.value
    }

    private static func otherVolumes(sharingDiskWith volume: URL) -> [Volume] {
        let data = output(of: "/usr/sbin/diskutil", ["apfs", "list", "-plist"])
        guard
            let uuid = try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
            let plist = unsafe try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let containers = plist["Containers"] as? [[String: Any]]
        else { return [] }

        for container in containers {
            let volumes = container["Volumes"] as? [[String: Any]] ?? []
            guard volumes.contains(where: { $0["APFSVolumeUUID"] as? String == uuid }) else { continue }
            return volumes.compactMap { entry in
                let roles = entry["Roles"] as? [String] ?? []
                // The system and data volumes make up "/", which is what was scanned.
                if entry["APFSVolumeUUID"] as? String == uuid || (volume.path == "/" && roles.contains("System")) {
                    return nil
                }
                guard let name = entry["Name"] as? String,
                      let bytes = (entry["CapacityInUse"] as? NSNumber)?.int64Value else { return nil }
                return Volume(name: name, bytes: bytes)
            }
            .sorted { $0.bytes > $1.bytes }
        }
        return []
    }

    private static func output(of tool: String, _ arguments: [String]) -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return Data() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }
}

struct SpaceBreakdownView: View {
    let volume: URL
    let usedBytes: Int64
    let listedBytes: Int64
    let inaccessiblePathCount: Int
    let onOpenFullDiskAccess: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var breakdown: SpaceBreakdown?

    private var difference: Int64 {
        max(usedBytes - listedBytes, 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Used space that isn't listed: \(bytes(difference))")
                .font(.title3.weight(.semibold))

            if let breakdown {
                details(breakdown)
            } else {
                ProgressView("Checking the disk…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }

            HStack {
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
        .task {
            breakdown = await SpaceBreakdown.measure(volume: volume)
        }
    }

    @ViewBuilder
    private func details(_ breakdown: SpaceBreakdown) -> some View {
        let otherBytes = breakdown.otherVolumes.reduce(0) { $0 + $1.bytes }

        if !breakdown.hasFullDiskAccess {
            note("Capacity doesn't have Full Disk Access, so macOS is hiding folders from it, including other apps' data. This can be a large part of the space below. Turn it on, then quit and reopen Capacity.")
            Button("Open Full Disk Access Settings", action: onOpenFullDiskAccess)
            Divider()
        }

        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
            ForEach(breakdown.otherVolumes) { volume in
                row("\(volume.name) volume", volume.bytes)
            }
            row("Not found in the scan", max(difference - otherBytes, 0))
        }

        if !breakdown.otherVolumes.isEmpty {
            note("Separate volumes share this disk's space. macOS manages the system ones, such as VM for swap files.")
        }
        note("What the scan didn't find can be in folders only macOS may read\(inaccessiblePathCount > 0 ? " (\(inaccessiblePathCount) couldn't be read)" : ""), or be space macOS holds without a file you can see.")

        if breakdown.snapshotCount > 0 {
            Divider()
            note("There are \(breakdown.snapshotCount) Time Machine local snapshots, which can hold deleted files. Keep any you might need for recovery.")
            CopyableCommand("tmutil listlocalsnapshots \(volume.path)")
            CopyableCommand("tmutil deletelocalsnapshots <date>")
        }

        if volume.path == "/" {
            Divider()
            note("To look inside protected folders, run this in Terminal. It asks for your password and only reads. Terminal needs Full Disk Access.")
            CopyableCommand("sudo du -xhd1 /System/Volumes/Data")
        }
    }

    private func row(_ title: String, _ count: Int64) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
            Text(bytes(count))
                .monospacedDigit()
                .gridColumnAlignment(.trailing)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }
}

private struct CopyableCommand: View {
    let command: String
    @State private var copied = false

    init(_ command: String) {
        self.command = command
    }

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copied = false
            }
        } label: {
            HStack(spacing: 8) {
                Text(command)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc")
                    .foregroundStyle(copied ? .green : .secondary)
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
        .help("Copy")
    }
}
