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

private struct TopLevelScanResult: Sendable {
    let name: String
    let node: DirectoryNode?
    let bytes: Int64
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
    /// True when the displayed folder has changed on disk since it was scanned.
    @Published var hasChanges = false

    private var scanTask: Task<Void, Never>?
    private var scanDisplayTask: Task<Void, Never>?
    private var scanGeneration = 0
    private let scanner = DiskScanner()
    private let index = ScanIndex()
    private var watchers: [String: FolderWatcher] = [:]
    private var history: [URL] = []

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
        if appendHistory {
            if let previousRoot, previousRoot != root {
                history.append(previousRoot)
            }
        } else if !preserveHistory {
            history.removeAll()
        }

        scannedRoot = root
        canGoBack = !history.isEmpty
        isScanning = false
        hasChanges = false

        scanTask = Task {
            if !forceRefresh, let report = await index.report(for: root) {
                let volumeInfo = await scanner.volumeUsage(for: root)
                let changed = await index.hasChanges(under: root)
                guard !Task.isCancelled else { return }
                let time = report.scannedAt.formatted(date: .omitted, time: .shortened)
                apply(report, volumeInfo: volumeInfo, status: "Showing results scanned at \(time).")
                hasChanges = changed
                return
            }
            guard !Task.isCancelled else { return }

            isScanning = true
            statusText = "Scanning \(root.path)..."

            // Keep the current report visible briefly so fast scans replace it
            // without flashing the empty-state view.
            scanDisplayTask = Task {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                guard self.scanGeneration == generation, self.isScanning else { return }
                self.clearDisplayedReport()
            }

            // Start watching first so changes made during the scan are noticed.
            let key = ScanIndex.key(for: root.path)
            watch(key)
            let changeMarker = await index.changeMarker()
            let node = await scanner.computeUsage(at: root)
            guard !Task.isCancelled else { return }
            await index.store(node, for: key, changeMarker: changeMarker)
            let report = await index.report(for: root) ?? FolderReport(
                usages: [],
                inaccessiblePathCount: node.inaccessiblePathCount,
                scannedAt: node.scannedAt
            )
            let volumeInfo = await scanner.volumeUsage(for: root)
            let changed = await index.hasChanges(under: root)
            guard !Task.isCancelled else { return }

            scanDisplayTask?.cancel()
            scanDisplayTask = nil

            let status: String
            if report.usages.isEmpty {
                status = "Nothing to show here."
            } else if report.inaccessiblePathCount > 0 {
                status = "Scan complete; some protected items were skipped."
            } else {
                status = "Scan complete."
            }
            apply(report, volumeInfo: volumeInfo, status: status)
            hasChanges = changed
        }
    }

    private func watch(_ key: String) {
        guard watchers[key] == nil else { return }
        watchers[key] = FolderWatcher(path: key) { [weak self] paths in
            Task { @MainActor in
                await self?.filesChanged(paths)
            }
        }
    }

    private func filesChanged(_ paths: [String]) async {
        await index.markChanged(paths)
        guard !isScanning, !hasChanges, let root = scannedRoot else { return }
        let changed = await index.hasChanges(under: root)
        guard changed, !isScanning, scannedRoot == root else { return }
        hasChanges = true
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

    private func apply(
        _ report: FolderReport,
        volumeInfo: (used: Int64, total: Int64, volume: URL, isVolumeRoot: Bool)?,
        status: String
    ) {
        folderUsage = report.usages
        usedCapacityBytes = volumeInfo?.used
        totalCapacityBytes = volumeInfo?.total
        volumeRoot = volumeInfo?.volume
        isVolumeRoot = volumeInfo?.isVolumeRoot ?? false
        inaccessiblePathCount = report.inaccessiblePathCount
        selectionTotalBytes = report.usages.reduce(into: Int64(0)) { $0 += $1.bytes }
        isScanning = false
        statusText = status
        canGoBack = !history.isEmpty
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
                    .help("Rescan current folder")
                    .keyboardShortcut("r")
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

            if viewModel.hasChanges, !viewModel.isScanning {
                Label("Files have changed since the scan", systemImage: "exclamationmark.arrow.circlepath")
                    .lineLimit(1)
                Button("Rescan") {
                    refreshCurrentFolder()
                }
                .controlSize(.small)
            }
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

    func computeUsage(at root: URL) async -> DirectoryNode {
        let fm = FileManager.default
        let rootNode = DirectoryNode()
        let rootVolumeUUID = try? root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        guard let children = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            Self.debugLog("Failed to list children of \(root.path)")
            rootNode.inaccessiblePathCount = 1
            return rootNode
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

        for result in workerResults {
            rootNode.bytes += result.bytes
            rootNode.inaccessiblePathCount += result.inaccessiblePathCount
            if let node = result.node {
                rootNode.children[result.name] = node
            }
        }
        return rootNode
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
        let name = child.lastPathComponent
        func unreadable(_ node: DirectoryNode?) -> TopLevelScanResult {
            node?.inaccessiblePathCount = 1
            return TopLevelScanResult(name: name, node: node, bytes: 0, inaccessiblePathCount: 1)
        }
        guard let values = try? child.resourceValues(forKeys: resourceKeys) else {
            Self.debugLog("Could not read resource values for \(child.path)")
            return unreadable(nil)
        }
        if values.isSymbolicLink == true {
            return nil
        }
        if values.isRegularFile == true {
            return TopLevelScanResult(
                name: name,
                node: nil,
                bytes: Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0),
                inaccessiblePathCount: 0
            )
        }
        guard values.isDirectory == true else { return nil }
        if values.isReadable == false {
            Self.debugLog("Could not read directory \(child.path)")
            return unreadable(DirectoryNode())
        }

        let node = Self.scanDirectory(
            at: child,
            rootVolumeUUID: rootVolumeUUID,
            scanRoot: root,
            fileManager: fileManager,
            resourceKeys: resourceKeys
        )
        if node.bytes == 0 {
            Self.debugLog("Zero-sized or inaccessible: \(child.path)")
        }
        return TopLevelScanResult(
            name: name,
            node: node,
            bytes: node.bytes,
            inaccessiblePathCount: node.inaccessiblePathCount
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

    nonisolated private static func scanDirectory(
        at url: URL,
        rootVolumeUUID: String?,
        scanRoot: URL,
        fileManager: FileManager,
        resourceKeys: Set<URLResourceKey>
    ) -> DirectoryNode {
        let directory = DirectoryNode()
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            Self.debugLog("Could not enumerate \(url.path)")
            directory.inaccessiblePathCount = 1
            return directory
        }

        // The directories from `url` down to the parent of the current item.
        // Each one's totals are added to its parent once it has been walked.
        var stack = [directory]
        func close(downTo depth: Int) {
            while stack.count > depth {
                let finished = stack.removeLast()
                stack[stack.count - 1].bytes += finished.bytes
                stack[stack.count - 1].inaccessiblePathCount += finished.inaccessiblePathCount
            }
        }

        for case let fileURL as URL in enumerator {
            var stopScanning = false
            autoreleasepool {
                if Task.isCancelled {
                    stopScanning = true
                    return
                }
                close(downTo: max(enumerator.level, 1))
                let parent = stack[stack.count - 1]
                if Self.isNestedDataVolumeAlias(fileURL, scanRoot: scanRoot) {
                    enumerator.skipDescendants()
                    return
                }
                guard let v = try? fileURL.resourceValues(forKeys: resourceKeys) else {
                    Self.debugLog("Resource value failure for \(fileURL.path)")
                    parent.inaccessiblePathCount += 1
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
                    let unreadable = DirectoryNode()
                    unreadable.inaccessiblePathCount = 1
                    parent.children[fileURL.lastPathComponent] = unreadable
                    parent.inaccessiblePathCount += 1
                    enumerator.skipDescendants()
                    return
                }
                if !Self.isOnSameVolume(v.volumeUUIDString, as: rootVolumeUUID) {
                    enumerator.skipDescendants()
                    return
                }
                if v.isDirectory == true, v.isHidden == true, !fileURL.lastPathComponent.hasPrefix(".") {
                    let hidden = Self.scanDirectory(
                        at: fileURL,
                        rootVolumeUUID: rootVolumeUUID,
                        scanRoot: scanRoot,
                        fileManager: fileManager,
                        resourceKeys: resourceKeys
                    )
                    parent.children[fileURL.lastPathComponent] = hidden
                    parent.bytes += hidden.bytes
                    parent.inaccessiblePathCount += hidden.inaccessiblePathCount
                    enumerator.skipDescendants()
                    return
                }
                if v.isDirectory == true {
                    let child = DirectoryNode()
                    parent.children[fileURL.lastPathComponent] = child
                    stack.append(child)
                } else if v.isRegularFile == true {
                    parent.bytes += Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
                }
            }
            if stopScanning {
                break
            }
        }
        close(downTo: 1)
        return directory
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
