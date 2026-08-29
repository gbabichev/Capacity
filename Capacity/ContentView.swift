import SwiftUI
import AppKit
import Combine

struct FolderUsage: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let bytes: Int64
    let isDirectory: Bool
}

private struct ScanVolume: Identifiable {
    let url: URL
    let name: String
    let icon: String

    var id: URL { url }
}

struct DiskScanResult: Sendable {
    let usages: [FolderUsage]
    let inaccessiblePathCount: Int
}

private struct TopLevelScanResult: Sendable {
    let usage: FolderUsage?
    let inaccessiblePathCount: Int
}

private actor ScanWorkQueue {
    private let urls: [URL]
    private var nextIndex = 0

    init(urls: [URL]) {
        self.urls = urls
    }

    func next() -> URL? {
        guard nextIndex < urls.count else { return nil }
        defer { nextIndex += 1 }
        return urls[nextIndex]
    }
}

@MainActor
final class DiskUsageViewModel: ObservableObject {
    private struct ScanSnapshot {
        let folderUsage: [FolderUsage]
        let usedCapacityBytes: Int64?
        let totalCapacityBytes: Int64?
        let volumeRoot: URL?
        let isVolumeRoot: Bool
        let inaccessiblePathCount: Int
    }

    @Published var folderUsage: [FolderUsage] = []
    @Published var isScanning = false
    @Published var statusText = "Pick a folder to see where the space goes."
    @Published var scannedRoot: URL?
    @Published var usedCapacityBytes: Int64?
    @Published var totalCapacityBytes: Int64?
    @Published var volumeRoot: URL?
    @Published var isVolumeRoot = false
    @Published var inaccessiblePathCount = 0
    @Published var canGoBack = false
    @Published var selectionTotalBytes: Int64 = 0

    private var scanTask: Task<Void, Never>?
    private var scanDisplayTask: Task<Void, Never>?
    private var scanGeneration = 0
    private let scanner = DiskScanner()
    private var history: [URL] = []
    private var scanCache: [URL: ScanSnapshot] = [:]
    private var scanCacheOrder: [URL] = []
    private let maxCachedSnapshots = 24

    func scan(
        root: URL,
        appendHistory: Bool = false,
        preserveHistory: Bool = false,
        forceRefresh: Bool = false
    ) {
        scanTask?.cancel()
        scanTask = nil
        scanDisplayTask?.cancel()
        scanDisplayTask = nil
        scanGeneration += 1
        let generation = scanGeneration

        let root = root.standardizedFileURL

        let previousRoot = scannedRoot
        if appendHistory, let previousRoot, previousRoot != root {
            history.append(previousRoot)
        } else if !preserveHistory {
            history.removeAll()
        }

        scannedRoot = root
        canGoBack = !history.isEmpty

        if !forceRefresh, let cachedSnapshot = scanCache[root] {
            markCachedSnapshotAsRecentlyUsed(root)
            apply(cachedSnapshot, status: "Loaded from memory.")
            return
        }

        isScanning = true
        statusText = "Scanning \(root.path)..."

        // Keep the current report visible briefly so fast scans replace it
        // without flashing the empty-state view.
        scanDisplayTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.scanGeneration == generation, self.isScanning else { return }
            self.clearDisplayedReport()
        }

        scanTask = Task {
            let scanResult = await scanner.computeUsage(at: root)
            let volumeInfo = await scanner.volumeUsage(for: root)
            guard !Task.isCancelled else { return }

            scanDisplayTask?.cancel()
            scanDisplayTask = nil

            let snapshot = ScanSnapshot(
                folderUsage: scanResult.usages
                .filter { $0.bytes > 0 }
                .sorted { $0.bytes > $1.bytes },
                usedCapacityBytes: volumeInfo?.used,
                totalCapacityBytes: volumeInfo?.total,
                volumeRoot: volumeInfo?.volume,
                isVolumeRoot: volumeInfo?.isVolumeRoot ?? false,
                inaccessiblePathCount: scanResult.inaccessiblePathCount
            )
            cache(snapshot, for: root)
            let status: String
            if snapshot.folderUsage.isEmpty {
                status = "Nothing to show here."
            } else if snapshot.inaccessiblePathCount > 0 {
                status = "Scan complete; some protected items were skipped."
            } else {
                status = "Scan complete."
            }
            apply(snapshot, status: status)
        }
    }

    func cancelScan() {
        guard isScanning else { return }
        scanGeneration += 1
        scanTask?.cancel()
        scanTask = nil
        scanDisplayTask?.cancel()
        scanDisplayTask = nil
        clearDisplayedReport()
        isScanning = false
        statusText = "Scan cancelled."
    }

    func goBack() {
        guard let previous = history.popLast() else { return }
        scan(root: previous, appendHistory: false, preserveHistory: true)
    }

    private func clearDisplayedReport() {
        folderUsage = []
        usedCapacityBytes = nil
        totalCapacityBytes = nil
        volumeRoot = nil
        isVolumeRoot = false
        inaccessiblePathCount = 0
        selectionTotalBytes = 0
    }

    private func apply(_ snapshot: ScanSnapshot, status: String) {
        folderUsage = snapshot.folderUsage
        usedCapacityBytes = snapshot.usedCapacityBytes
        totalCapacityBytes = snapshot.totalCapacityBytes
        volumeRoot = snapshot.volumeRoot
        isVolumeRoot = snapshot.isVolumeRoot
        inaccessiblePathCount = snapshot.inaccessiblePathCount
        selectionTotalBytes = snapshot.folderUsage.reduce(into: Int64(0)) { $0 += $1.bytes }
        isScanning = false
        statusText = status
        canGoBack = !history.isEmpty
    }

    private func cache(_ snapshot: ScanSnapshot, for root: URL) {
        scanCache[root] = snapshot
        markCachedSnapshotAsRecentlyUsed(root)

        while scanCacheOrder.count > maxCachedSnapshots {
            let leastRecentlyUsed = scanCacheOrder.removeFirst()
            scanCache.removeValue(forKey: leastRecentlyUsed)
        }
    }

    private func markCachedSnapshotAsRecentlyUsed(_ root: URL) {
        scanCacheOrder.removeAll { $0 == root }
        scanCacheOrder.append(root)
    }
}

struct ContentView: View {
    @StateObject private var viewModel = DiskUsageViewModel()
    @AppStorage("showFullDiskAccessPrompt") private var showFullDiskAccessPrompt = true
    @State private var showUnaccountedHelp = false
    @State private var copyToastMessage: String?
    @State private var copyToastToken = UUID()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                list
                totals
            }
            .padding(16)
            .frame(minWidth: 700, minHeight: 520)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                statusBar
            }
            .sheet(isPresented: $showFullDiskAccessPrompt) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Allow Full Disk Access")
                        .font(.title2.weight(.semibold))
                    Text("""
                    For the best results please grant Full Disk Access to this app in System Settings > Privacy & Security > Full Disk Access, then relaunch.
                    """)
                    .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Open Settings") {
                            openFullDiskAccessSettings()
                            showFullDiskAccessPrompt = false
                        }
                        Button("Got it") {
                            showFullDiskAccessPrompt = false
                        }
                    }
                    .padding(.top, 8)
                }
                .padding(24)
                .frame(width: 420)
            }
            .sheet(isPresented: $showUnaccountedHelp) {
                UnaccountedHelpView()
                    .frame(width: 420)
            }
            .navigationTitle(currentNavigationTitle)
            .navigationSubtitle(currentNavigationSubtitle)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        viewModel.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .help("Back")
                    .disabled(viewModel.canGoBack == false)
                }

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            viewModel.scan(root: FileManager.default.homeDirectoryForCurrentUser)
                        } label: {
                            Label("Home", systemImage: "house")
                        }

                        Divider()

                        ForEach(mountedScanVolumes) { volume in
                            Button {
                                viewModel.scan(root: volume.url)
                            } label: {
                                Label(volume.name, systemImage: volume.icon)
                            }
                        }

                        Divider()

                        Button {
                            pickFolder()
                        } label: {
                            Label("Pick a Folder…", systemImage: "folder")
                        }
                    } label: {
                        Label("Scan", systemImage: "magnifyingglass")
                    }
                    .disabled(viewModel.isScanning)
                }

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            copyCurrentFolderPath()
                        } label: {
                            Label("Copy Path to Clipboard", systemImage: "doc.on.doc")
                        }
                    } label: {
                        Label("Open in Finder", systemImage: "folder")
                    } primaryAction: {
                        openCurrentFolderInFinder()
                    }
                    .disabled(viewModel.scannedRoot == nil)
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        refreshCurrentFolder()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh current folder")
                    .disabled(viewModel.scannedRoot == nil || viewModel.isScanning)

                    if viewModel.isScanning {
                        Button {
                            viewModel.cancelScan()
                        } label: {
                            Image(systemName: "stop.fill")
                        }
                        .help("Stop scan")
                    }
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let copyToastMessage {
                Text(copyToastMessage)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(Color.secondary.opacity(0.15))
                    )
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    .padding(.trailing, 16)
                    .padding(.bottom, 44)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: copyToastMessage != nil)
    }

    private var currentNavigationTitle: String {
        guard let root = viewModel.scannedRoot else {
            return "Capacity"
        }

        let name = root.lastPathComponent
        return name.isEmpty ? root.path : name
    }

    private var currentNavigationSubtitle: String {
        viewModel.scannedRoot?.path ?? "Choose a folder to begin"
    }

    private var mountedScanVolumes: [ScanVolume] {
        let resourceKeys: [URLResourceKey] = [.volumeNameKey]
        var urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: resourceKeys,
            options: []
        ) ?? []

        let root = URL(fileURLWithPath: "/").standardizedFileURL
        urls.append(root)
        var seen = Set<URL>()
        var volumes: [ScanVolume] = []

        for candidate in urls {
            let url = candidate.standardizedFileURL
            let path = url.path
            guard path == "/" || path.hasPrefix("/Volumes/") else { continue }
            guard seen.insert(url).inserted else { continue }

            if path == "/" {
                volumes.append(ScanVolume(url: url, name: "/", icon: "internaldrive"))
            } else {
                let values = try? url.resourceValues(forKeys: Set(resourceKeys))
                let volumeName = values?.volumeName ?? url.lastPathComponent
                volumes.append(ScanVolume(url: url, name: volumeName, icon: "externaldrive"))
            }
        }

        return volumes.sorted { lhs, rhs in
            if lhs.url.path == "/" { return true }
            if rhs.url.path == "/" { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if viewModel.isScanning {
                ProgressView()
                    .controlSize(.small)
            }

            Text(viewModel.statusText)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer()
        }
        .font(.caption)
        .foregroundColor(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var list: some View {
        Group {
            if viewModel.folderUsage.isEmpty {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(style: .init(lineWidth: 1, dash: [6, 8]))
                    .overlay(
                        VStack(spacing: 8) {
                            if viewModel.isScanning {
                                ProgressView()
                                Text("Scanning folders…")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else {
                                VStack(spacing: 6) {
                                    Image(systemName: "hand.wave")
                                        .font(.system(size: 28, weight: .regular))
                                        .foregroundColor(.secondary)
                                    Text("Pick a folder or run a scan to see disk usage.")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    )
                    .frame(maxWidth: .infinity, minHeight: 260)
            } else {
                List {
                    ForEach(Array(viewModel.folderUsage.enumerated()), id: \.element.id) { index, usage in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(usage.url.lastPathComponent.isEmpty ? usage.url.path : usage.url.lastPathComponent)
                                    .font(.headline)
                                Text(usage.url.path)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(bytesString(usage.bytes))
                                .font(.headline.monospacedDigit())
                                .frame(minWidth: 110, alignment: .trailing)
                            if usage.isDirectory {
                                Image(systemName: "chevron.right")
                                    .foregroundColor(.secondary)
                            } else {
                                Image(systemName: "chevron.right")
                                    .opacity(0)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .listRowBackground(
                            index.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.035)
                        )
                        .onTapGesture {
                            guard !viewModel.isScanning, usage.isDirectory else { return }
                            viewModel.scan(root: usage.url, appendHistory: true)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }
    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"

        if panel.runModal() == .OK, let url = panel.urls.first {
            viewModel.scan(root: url)
        }
    }

    private func openCurrentFolderInFinder() {
        guard let root = viewModel.scannedRoot else { return }
        // Open through Finder directly so directories with document-like suffixes
        // (for example, .UTM or .app) are not handed to a document association.
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    private func copyCurrentFolderPath() {
        guard let root = viewModel.scannedRoot else { return }

        NSPasteboard.general.clearContents()
        let didCopy = NSPasteboard.general.setString(root.path, forType: .string)
        showCopyToast(didCopy ? "Path copied to clipboard" : "Unable to copy path")
    }

    private func showCopyToast(_ message: String) {
        let token = UUID()
        copyToastToken = token
        withAnimation {
            copyToastMessage = message
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            guard copyToastToken == token else { return }
            withAnimation {
                copyToastMessage = nil
            }
        }
    }

    private func refreshCurrentFolder() {
        guard let root = viewModel.scannedRoot else { return }
        viewModel.scan(root: root, preserveHistory: true, forceRefresh: true)
    }
    
    private func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
    
    private var totals: some View {
        Group {
            if let used = viewModel.usedCapacityBytes, let total = viewModel.totalCapacityBytes {
                let percent = Double(used) / Double(max(total, 1))
                let listedBytes = viewModel.selectionTotalBytes
                let filesystemDifference = max(used - listedBytes, 0)
                let filesystemFree = max(total - used, 0)
                VStack(alignment: .leading, spacing: 4) {
                    
                    HStack {
                        Text("Total allocated in listed items:")
                            .font(.subheadline)
                        Spacer()
                        Text(bytesString(viewModel.selectionTotalBytes))
                            .font(.headline.monospacedDigit())
                    }
                    
                    Divider()
                    
                    let displayPath = viewModel.volumeRoot?.path ?? viewModel.scannedRoot?.path ?? "/"
                    Text(viewModel.isVolumeRoot ? "Disk usage for \(displayPath)" : "Containing volume: \(displayPath)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack {
                        Text("\(bytesString(used)) filesystem use / \(bytesString(total)) total")
                        Spacer()
                        Text("\(percentString(percent)) used")
                            .monospacedDigit()
                    }
                    Text("\(bytesString(filesystemFree)) free to the filesystem")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    ProgressView(value: percent)
                        .progressViewStyle(.linear)
                    if viewModel.isVolumeRoot, filesystemDifference > 0 {
                        Button {
                            showUnaccountedHelp = true
                        } label: {
                            Text("Difference from listed items: \(bytesString(filesystemDifference))")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .underline()
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }
                    if viewModel.inaccessiblePathCount > 0 {
                        Text("Some protected or unavailable folders could not be read (\(viewModel.inaccessiblePathCount)); listed sizes are a lower bound.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
                .padding(.top, 8)
            }
        }
    }
}

private func bytesString(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}

private func percentString(_ value: Double) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .percent
    formatter.maximumFractionDigits = 1
    formatter.minimumFractionDigits = 1
    return formatter.string(from: NSNumber(value: value)) ?? ""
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
                    .foregroundColor(.primary)
                Spacer()
                if copied {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                } else {
                    Image(systemName: "doc.on.doc")
                        .foregroundColor(.secondary)
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
    }
}

private struct UnaccountedHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                .help("Close")
            }

            Text("Why can this differ from listed items?")
                .font(.title3.weight(.semibold))
            Text("""
            The listed total is the sum of each file's allocated bytes. The filesystem number is the volume's allocation counter, so these values are not expected to add exactly. The difference can include protected data, APFS metadata and reserved space, reclaimable system data, or local snapshots. Mounted volumes are excluded from a volume scan so they are not counted twice.
            """)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("Capacity uses decimal GB. Terminal tools such as du -h may show binary GiB; 364 GiB is about 391 GB.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("List local snapshots:")
                    .font(.headline)
                CopyableCommand("tmutil listlocalsnapshots /")
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Delete a snapshot (replace <id> with the one you want to remove):")
                    .font(.headline)
                CopyableCommand("tmutil deletelocalsnapshots <id>")
                Text("Example: sudo tmutil deletelocalsnapshots 2024-11-23-120000")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                Text("Delete ALL snapshots")
                    .font(.headline)
                CopyableCommand("tmutil deletelocalsnapshots /")
            }

            Text("Be cautious when deleting snapshots; keep any you might need for recovery.")
                .font(.footnote)
                .foregroundColor(.secondary)

            Spacer()
        }
        .padding(24)
    }
}

actor DiskScanner {
    private let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey,
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .fileAllocatedSizeKey,
        .totalFileAllocatedSizeKey,
        .isReadableKey,
        .isHiddenKey,
        .volumeUUIDStringKey
    ]

    func computeUsage(at root: URL) async -> DiskScanResult {
        let fm = FileManager.default
        let rootVolumeUUID = try? root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        guard let children = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            Self.debugLog("Failed to list children of \(root.path)")
            return DiskScanResult(usages: [], inaccessiblePathCount: 1)
        }

        let resourceKeys = self.resourceKeys
        let workerCount = min(4, max(children.count, 1))
        let workQueue = ScanWorkQueue(urls: children)
        let workerResults = await withTaskGroup(of: [TopLevelScanResult].self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    let fileManager = FileManager()
                    var results: [TopLevelScanResult] = []

                    while !Task.isCancelled {
                        guard let child = await workQueue.next() else { break }
                        if let result = autoreleasepool(invoking: {
                            Self.scanTopLevelChild(
                                child,
                                root: root,
                                rootVolumeUUID: rootVolumeUUID,
                                fileManager: fileManager,
                                resourceKeys: resourceKeys
                            )
                        }) {
                            results.append(result)
                        }
                    }

                    return results
                }
            }

            var results: [TopLevelScanResult] = []
            for await workerResult in group {
                results.append(contentsOf: workerResult)
            }
            return results
        }

        var usages: [FolderUsage] = []
        var inaccessiblePathCount = 0
        for result in workerResults {
            inaccessiblePathCount += result.inaccessiblePathCount
            if let usage = result.usage {
                usages.append(usage)
            }
        }
        return DiskScanResult(usages: usages, inaccessiblePathCount: inaccessiblePathCount)
    }

    nonisolated private static func scanTopLevelChild(
        _ child: URL,
        root: URL,
        rootVolumeUUID: String?,
        fileManager: FileManager,
        resourceKeys: Set<URLResourceKey>
    ) -> TopLevelScanResult? {
        if Self.isSyntheticRootEntry(child, root: root) {
            Self.debugLog("Skipping synthetic root entry: \(child.path)")
            return nil
        }
        guard let values = try? child.resourceValues(forKeys: resourceKeys) else {
            Self.debugLog("Could not read resource values for \(child.path)")
            return TopLevelScanResult(usage: nil, inaccessiblePathCount: 1)
        }
        if values.isSymbolicLink == true {
            return nil
        }
        if values.isDirectory == true, values.isReadable == false {
            Self.debugLog("Could not read directory \(child.path)")
            return TopLevelScanResult(usage: nil, inaccessiblePathCount: 1)
        }

        let sizeResult = Self.folderSize(
            at: child,
            rootVolumeUUID: rootVolumeUUID,
            scanRoot: root,
            fileManager: fileManager,
            resourceKeys: resourceKeys
        )
        if sizeResult.bytes == 0 {
            Self.debugLog("Zero-sized or inaccessible: \(child.path)")
        }

        let usage: FolderUsage?
        if sizeResult.bytes > 0 {
            usage = FolderUsage(
                url: child,
                bytes: sizeResult.bytes,
                isDirectory: values.isDirectory == true
            )
        } else {
            usage = nil
        }
        return TopLevelScanResult(
            usage: usage,
            inaccessiblePathCount: sizeResult.inaccessiblePathCount
        )
    }

    func volumeUsage(for root: URL) async -> (used: Int64, total: Int64, volume: URL, isVolumeRoot: Bool)? {
        let path = root.path
        guard
            let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
            let total = (attrs[.systemSize] as? NSNumber)?.int64Value,
            let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value
        else {
            Self.debugLog("Failed to read filesystem attributes for \(path)")
            return nil
        }
        let volURL = (try? root.resourceValues(forKeys: [.volumeURLKey]).volume) ?? root
        let used = max(total - free, 0)
        let isVolumeRoot = root.standardizedFileURL == volURL.standardizedFileURL
        return (used, total, volURL, isVolumeRoot)
    }

    private struct FolderSizeResult: Sendable {
        let bytes: Int64
        let inaccessiblePathCount: Int
    }

    nonisolated private static func folderSize(
        at url: URL,
        rootVolumeUUID: String?,
        scanRoot: URL,
        fileManager: FileManager,
        resourceKeys: Set<URLResourceKey>
    ) -> FolderSizeResult {
        guard let values = try? url.resourceValues(forKeys: resourceKeys) else {
            Self.debugLog("Could not read resource values for \(url.path)")
            return FolderSizeResult(bytes: 0, inaccessiblePathCount: 1)
        }
        if values.isSymbolicLink == true { return FolderSizeResult(bytes: 0, inaccessiblePathCount: 0) }
        if values.isDirectory == true, values.isReadable == false {
            Self.debugLog("Could not read directory \(url.path)")
            return FolderSizeResult(bytes: 0, inaccessiblePathCount: 1)
        }
        if values.isRegularFile == true {
            return FolderSizeResult(
                bytes: Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0),
                inaccessiblePathCount: 0
            )
        }
        guard values.isDirectory == true else {
            return FolderSizeResult(bytes: 0, inaccessiblePathCount: 0)
        }

        return Self.scanDirectory(
            at: url,
            rootVolumeUUID: rootVolumeUUID,
            scanRoot: scanRoot,
            fileManager: fileManager,
            resourceKeys: resourceKeys
        )
    }

    nonisolated private static func scanDirectory(
        at url: URL,
        rootVolumeUUID: String?,
        scanRoot: URL,
        fileManager: FileManager,
        resourceKeys: Set<URLResourceKey>
    ) -> FolderSizeResult {
        var size: Int64 = 0
        var inaccessiblePathCount = 0
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            Self.debugLog("Could not enumerate \(url.path)")
            return FolderSizeResult(bytes: 0, inaccessiblePathCount: 1)
        }

        for case let fileURL as URL in enumerator {
            var stopScanning = false
            autoreleasepool {
                if Task.isCancelled {
                    stopScanning = true
                    return
                }
                if Self.isNestedDataVolumeAlias(fileURL, scanRoot: scanRoot) {
                    enumerator.skipDescendants()
                    return
                }
                guard let v = try? fileURL.resourceValues(forKeys: resourceKeys) else {
                    Self.debugLog("Resource value failure for \(fileURL.path)")
                    inaccessiblePathCount += 1
                    return
                }
                if v.isSymbolicLink == true {
                    // The URL enumerator does not descend through symbolic links.
                    // Calling skipDescendants here can also skip sibling container
                    // data on macOS, so ignore the link without altering traversal.
                    return
                }
                if v.isDirectory == true, v.isReadable == false {
                    Self.debugLog("Could not read directory \(fileURL.path)")
                    inaccessiblePathCount += 1
                    enumerator.skipDescendants()
                    return
                }
                if !Self.isOnSameVolume(v.volumeUUIDString, as: rootVolumeUUID) {
                    enumerator.skipDescendants()
                    return
                }
                if v.isDirectory == true, v.isHidden == true, !fileURL.lastPathComponent.hasPrefix(".") {
                    let hiddenResult = Self.scanDirectory(
                        at: fileURL,
                        rootVolumeUUID: rootVolumeUUID,
                        scanRoot: scanRoot,
                        fileManager: fileManager,
                        resourceKeys: resourceKeys
                    )
                    size += hiddenResult.bytes
                    inaccessiblePathCount += hiddenResult.inaccessiblePathCount
                    enumerator.skipDescendants()
                    return
                }
                if v.isRegularFile == true {
                    size += Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
                }
            }
            if stopScanning {
                return FolderSizeResult(bytes: size, inaccessiblePathCount: inaccessiblePathCount)
            }
        }
        return FolderSizeResult(bytes: size, inaccessiblePathCount: inaccessiblePathCount)
    }

    nonisolated private static func isSyntheticRootEntry(_ url: URL, root: URL) -> Bool {
        guard root.standardizedFileURL.path == "/" else { return false }
        // Foundation can return `/.nofollow/` with a trailing slash even though
        // it is presented as a root child. Split the path while omitting empty
        // components so the synthetic entry is recognized in either form.
        let components = url.standardizedFileURL.path.split(
            separator: "/",
            omittingEmptySubsequences: true
        )
        return components.count == 1 && [".nofollow", ".resolve", ".vol"].contains(String(components[0]))
    }

    nonisolated private static func isOnSameVolume(_ volumeUUID: String?, as rootVolumeUUID: String?) -> Bool {
        // The system and data mounts have different paths (/ and
        // /System/Volumes/Data) but share the same APFS volume UUID.
        guard let volumeUUID, let rootVolumeUUID else { return true }
        return volumeUUID == rootVolumeUUID
    }

    nonisolated private static func isNestedDataVolumeAlias(_ url: URL, scanRoot: URL) -> Bool {
        let dataVolumePath = "/System/Volumes/Data"
        let candidatePath = url.standardizedFileURL.path
        let scanRootPath = scanRoot.standardizedFileURL.path
        guard candidatePath == dataVolumePath else { return false }
        return scanRootPath != dataVolumePath && !scanRootPath.hasPrefix(dataVolumePath + "/")
    }
    
    nonisolated private static func debugLog(_ message: String) {
        #if DEBUG
        print("[DiskScanner] \(message)")
        #endif
    }
}
