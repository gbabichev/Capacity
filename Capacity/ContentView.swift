import SwiftUI
import AppKit
import Combine
import DiskArbitration
import QuickLook

struct FolderUsage: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
    let bytes: Int64
    let isDirectory: Bool
    /// For folders, the latest change to anything inside.
    let modified: Date?
}

private struct ScanVolume: Identifiable {
    let url: URL
    let name: String
    let icon: String

    var id: URL { url }

    /// An SF Symbol showing what kind of volume is mounted at `url`.
    static func icon(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsInternalKey])
        if values?.volumeIsLocal == false {
            return "network"
        }
        if isDiskImage(url) {
            return "opticaldiscdrive"
        }
        return url.path == "/" || values?.volumeIsInternal == true ? "internaldrive" : "externaldrive"
    }

    private static func isDiskImage(_ url: URL) -> Bool {
        guard
            let session = DASessionCreate(nil),
            let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL),
            let description = DADiskCopyDescription(disk) as? [String: Any]
        else { return false }
        return description[kDADiskDescriptionDeviceProtocolKey as String] as? String == "Virtual Interface"
    }
}

private struct TopLevelScanResult: Sendable {
    let name: String
    let node: DirectoryNode?
    let bytes: Int64
    let inaccessiblePathCount: Int
    var modified: Date?
    var largeFile: LargeFile?
    /// Set for files: their full size, even if counted elsewhere.
    var fileBytes: Int64 = 0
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
    /// Set when the displayed folder's size has moved noticeably since the scan.
    @Published var changedBytes: Int64?
    @Published var isDeleting = false
    @Published var deletionError: String?
    @Published var progress = ScanProgress()
    /// Estimated share of the scan that is done. Nil when there is nothing to
    /// measure against, such as the first scan of a folder.
    @Published var progressFraction: Double?
    /// Nil while loading.
    @Published var largestFiles: [FolderUsage]?
    /// Filters the list by name.
    @Published var searchText = "" {
        didSet {
            if searchText != oldValue, showsLargestFiles {
                loadLargestFiles()
            }
        }
    }
    @Published var showsLargestFiles = false {
        didSet { loadLargestFiles() }
    }

    private var scanTask: Task<Void, Never>?
    private var scanDisplayTask: Task<Void, Never>?
    private var scanGeneration = 0
    private let scanner = DiskScanner()
    private let index = ScanIndex()
    private var watchers: [String: FolderWatcher] = [:]
    /// Folders to go back to, each with the name of the item opened from it.
    private var history: [(root: URL, opened: String)] = []
    private var pendingScrollName: String?
    /// The folder whose items are on screen, which lags `scannedRoot` while loading.
    @Published var displayedRoot: URL?
    /// The item to scroll to when that folder appears.
    @Published var scrollName: String?
    private var isCheckingChanges = false
    /// Folder sizes from earlier scans, kept between launches to estimate progress.
    private let scanSizesKey = "scanSizes"

    func scan(
        root: URL,
        appendHistory: Bool = false,
        preserveHistory: Bool = false,
        forceRefresh: Bool = false,
        scrollingTo scrollName: String? = nil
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
                history.append((previousRoot, root.lastPathComponent))
            }
        } else if !preserveHistory {
            history.removeAll()
        }

        pendingScrollName = scrollName
        if root != scannedRoot {
            searchText = ""
        }
        scannedRoot = root
        canGoBack = !history.isEmpty
        isScanning = false
        changedBytes = nil
        largestFiles = nil

        scanTask = Task {
            if !forceRefresh, let report = await index.report(for: root) {
                let volumeInfo = await scanner.volumeUsage(for: root)
                guard !Task.isCancelled else { return }
                let time = report.scannedAt.formatted(date: .omitted, time: .shortened)
                apply(report, volumeInfo: volumeInfo, status: "Showing results scanned at \(time).")
                await updateChangedBytes()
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
            let context = ScanContext()
            // A whole disk reports how much it uses. For a folder, the best
            // guess is what the last scan of it found.
            let volume = await scanner.volumeUsage(for: root)
            let expectedBytes: Int64?
            if let volume, volume.isVolumeRoot {
                expectedBytes = volume.used
            } else if let known = await index.bytes(at: key) {
                expectedBytes = known
            } else {
                expectedBytes = (UserDefaults.standard.dictionary(forKey: scanSizesKey)?[key] as? NSNumber)?.int64Value
            }
            guard !Task.isCancelled else { return }
            let progressTask = Task {
                while !Task.isCancelled, scanGeneration == generation {
                    progress = context.progress
                    if let expectedBytes, expectedBytes > 0 {
                        progressFraction = min(Double(progress.bytes) / Double(expectedBytes), 0.99)
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            progress = ScanProgress()
            progressFraction = nil
            let node = await scanner.computeUsage(at: root, context: context)
            progressTask.cancel()
            guard !Task.isCancelled else { return }
            await index.store(node, for: key)
            var sizes = UserDefaults.standard.dictionary(forKey: scanSizesKey) ?? [:]
            sizes[key] = NSNumber(value: node.bytes)
            UserDefaults.standard.set(sizes, forKey: scanSizesKey)
            let report = await index.report(for: root) ?? FolderReport(
                usages: [],
                inaccessiblePathCount: node.inaccessiblePathCount,
                scannedAt: node.scannedAt
            )
            let volumeInfo = await scanner.volumeUsage(for: root)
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
            await updateChangedBytes()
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
        // Busy folders report constantly, so measure a batch every few seconds.
        guard !isCheckingChanges else { return }
        isCheckingChanges = true
        try? await Task.sleep(for: .seconds(5))
        isCheckingChanges = false
        await updateChangedBytes()
    }

    private func updateChangedBytes() async {
        guard !isScanning, let root = scannedRoot else { return }
        let bytes = await index.changedBytes(under: root)
        guard !isScanning, scannedRoot == root else { return }
        let threshold = ScanIndex.significantBytes(forFolderOf: selectionTotalBytes)
        changedBytes = bytes >= threshold ? bytes : nil
    }

    /// Moves items to the Trash, or removes them for good if `permanently` is set.
    func delete(_ usages: [FolderUsage], permanently: Bool) {
        guard !isScanning, !isDeleting, let first = usages.first else { return }
        let subject = usages.count == 1 ? first.url.lastPathComponent : "\(usages.count) items"
        isDeleting = true
        statusText = permanently ? "Deleting \(subject)..." : "Moving \(subject) to the Trash..."

        Task {
            var failures: [String] = []
            for usage in usages {
                let url = usage.url
                do {
                    let destination = try await Task.detached(priority: .userInitiated) { () throws -> URL? in
                        if permanently {
                            try FileManager.default.removeItem(at: url)
                            return nil
                        }
                        var trashed: NSURL?
                        try unsafe FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
                        return trashed as URL?
                    }.value
                    await index.remove(url, bytes: usage.bytes, movedTo: destination)
                    largestFiles?.removeAll { $0.url.path == url.path || $0.url.path.hasPrefix(url.path + "/") }
                } catch {
                    // A failed delete can still have removed part of a folder.
                    await index.markChanged([url.path, url.deletingLastPathComponent().path])
                    failures.append(error.localizedDescription)
                }
            }

            let status: String
            if failures.isEmpty {
                status = permanently ? "Deleted \(subject)." : "Moved \(subject) to the Trash."
            } else if usages.count == 1 {
                status = "Could not delete \(subject)."
            } else {
                status = "Could not delete \(failures.count) of \(usages.count) items."
            }
            await reloadAfterDeletion(status: status)
            if let failure = failures.first {
                deletionError = usages.count == 1 ? failure : "\(status) \(failure)"
            }
            isDeleting = false
        }
    }

    private func reloadAfterDeletion(status: String) async {
        guard !isScanning, let root = scannedRoot, let report = await index.report(for: root) else { return }
        let volumeInfo = await scanner.volumeUsage(for: root)
        guard !isScanning, scannedRoot == root else { return }
        apply(report, volumeInfo: volumeInfo, status: status)
        await updateChangedBytes()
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
        scan(root: previous.root, preserveHistory: true, scrollingTo: previous.opened)
    }

    private func clearDisplayedReport() {
        folderUsage = []
        displayedRoot = nil
        usedCapacityBytes = nil
        totalCapacityBytes = nil
        volumeRoot = nil
        isVolumeRoot = false
        inaccessiblePathCount = 0
        selectionTotalBytes = 0
        largestFiles = nil
    }

    private func apply(
        _ report: FolderReport,
        volumeInfo: (used: Int64, total: Int64, volume: URL, isVolumeRoot: Bool)?,
        status: String
    ) {
        if displayedRoot != scannedRoot {
            scrollName = pendingScrollName
            displayedRoot = scannedRoot
        }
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
        loadLargestFiles()
    }

    private func loadLargestFiles() {
        // Loaded even while hidden, so switching to it is immediate.
        guard !isScanning, let root = scannedRoot else { return }
        let query = searchText
        Task {
            let files = await index.largestFiles(under: root, matching: query)
            guard scannedRoot == root, searchText == query, !isScanning else { return }
            largestFiles = files ?? []
        }
    }
}

private struct PendingDeletion {
    let items: [FolderUsage]
    let permanently: Bool
    let warnings: [String]
    /// Set when some of this shares storage, so less than its size is freed.
    let reclaimableBytes: Int64?

    var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.bytes }
    }

    init(items: [FolderUsage], permanently: Bool, reclaimableBytes: Int64? = nil) {
        self.items = items
        self.permanently = permanently
        var warnings: [String] = []
        for item in items {
            let warning = DeletionSafety.warning(for: item.url) ?? DeletionSafety.bundleWarning(for: item.url)
            if let warning, !warnings.contains(warning) {
                warnings.append(warning)
            }
        }
        self.warnings = warnings
        self.reclaimableBytes = reclaimableBytes
    }
}

struct ContentView: View {
    @StateObject private var viewModel = DiskUsageViewModel()
    @AppStorage("showFullDiskAccessPrompt") private var showFullDiskAccessPrompt = true
    @State private var showUnaccountedHelp = false
    @State private var copyToastMessage: String?
    @State private var copyToastToken = UUID()
    @State private var pendingDeletion: PendingDeletion?
    @State private var isDropTargeted = false
    @AppStorage("listOrder") private var listOrder = ListOrder.size
    @AppStorage("listOrderReversed") private var listOrderReversed = false
    @State private var selection: Set<String> = []
    @State private var previewURL: URL?
    @FocusState private var listFocused: Bool

    var body: some View {
        NavigationStack {
            // Nothing sits above the list, so it can scroll under the toolbar.
            VStack(alignment: .leading, spacing: 8) {
                list
                totals
            }
            .frame(minWidth: 700, minHeight: 520)
            .contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                scanDroppedFolder(urls)
            } isTargeted: {
                isDropTargeted = $0
            }
            // The empty screen highlights its own border instead.
            .overlay {
                if isDropTargeted, canAcceptDrop, !displayedItems.isEmpty {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.accentColor, lineWidth: 3)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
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
            .alert(
                pendingDeletion.map { deletionTitle($0) } ?? "",
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                ),
                presenting: pendingDeletion
            ) { deletion in
                Button(deletionButtonTitle(deletion), role: .destructive) {
                    viewModel.delete(deletion.items, permanently: deletion.permanently)
                }
                Button("Cancel", role: .cancel) {}
            } message: { deletion in
                Text(deletionMessage(deletion))
            }
            .alert(
                "Couldn't delete",
                isPresented: Binding(
                    get: { viewModel.deletionError != nil },
                    set: { if !$0 { viewModel.deletionError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(viewModel.deletionError ?? "")
            }
            .searchable(text: $viewModel.searchText, placement: .toolbar, prompt: "Filter by Name")
            // One file at a time: giving Quick Look a collection that changes
            // under it, as filtering or deleting would, crashes the app.
            .quickLookPreview($previewURL)
            // Follows the selection, and closes once nothing selected is visible.
            .onChange(of: selectedItems.map(\.id)) {
                if previewURL != nil {
                    previewURL = selectedItems.first?.url
                }
            }
            .onChange(of: viewModel.showsLargestFiles) {
                selection = []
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

                ToolbarItem(placement: .principal) {
                    Picker("View", selection: $viewModel.showsLargestFiles) {
                        Text("Folders").tag(false)
                        Text("Largest Files").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .help("Show folder sizes or the largest files")
                    .disabled(viewModel.scannedRoot == nil)
                }

                // Keeps the switch centered and pushes the rest over to the filter field.
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.flexible)
                }

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        // macOS can hide menu item icons unless asked for them.
                        Group {
                            Button {
                                viewModel.scan(root: FileManager.default.homeDirectoryForCurrentUser)
                            } label: {
                                Label("Home", systemImage: "house")
                            }

                            // The startup disk, "/", sorts first and sits with Home.
                            let volumes = mountedScanVolumes
                            ForEach(volumes.prefix(1)) { volume in
                                volumeButton(volume)
                            }

                            Divider()

                            if volumes.count > 1 {
                                ForEach(volumes.dropFirst()) { volume in
                                    volumeButton(volume)
                                }

                                Divider()
                            }

                            Button {
                                pickFolder()
                            } label: {
                                Label("Pick a Folder…", systemImage: "folder")
                            }
                        }
                        .labelStyle(.titleAndIcon)
                    } label: {
                        Label("Scan", systemImage: "externaldrive")
                    }
                    .help("Scan a folder or disk")
                    .disabled(viewModel.isScanning)
                }

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Group {
                            Picker("Sort By", selection: $listOrder) {
                                ForEach(ListOrder.allCases, id: \.self) { order in
                                    Text(order.rawValue).tag(order)
                                }
                            }
                            .pickerStyle(.inline)
                            Toggle("Reverse Order", isOn: $listOrderReversed)

                            Divider()

                            Button {
                                openCurrentFolderInFinder()
                            } label: {
                                Label("Open in Finder", systemImage: "folder")
                            }
                            .disabled(viewModel.scannedRoot == nil)
                            Button {
                                copyCurrentFolderPath()
                            } label: {
                                Label("Copy Path to Clipboard", systemImage: "doc.on.doc")
                            }
                            .disabled(viewModel.scannedRoot == nil)
                            Button {
                                refreshCurrentFolder()
                            } label: {
                                Label("Rescan", systemImage: "arrow.clockwise")
                            }
                            .disabled(viewModel.scannedRoot == nil || viewModel.isScanning)
                        }
                        .labelStyle(.titleAndIcon)
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .menuIndicator(.hidden)
                    .help("Sorting and folder actions")
                }

                if viewModel.isScanning {
                    ToolbarItem(placement: .primaryAction) {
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
        .focusedSceneValue(\.windowActions, windowActions)
    }

    private func deletionButtonTitle(_ deletion: PendingDeletion) -> String {
        let title = deletion.permanently ? "Delete" : "Move to Trash"
        return deletion.warnings.isEmpty ? title : title + " Anyway"
    }

    private func deletionMessage(_ deletion: PendingDeletion) -> String {
        var paragraphs = deletion.warnings.map { "⚠️ " + $0 }
        if deletion.items.count == 1 {
            paragraphs.append("\(deletion.items[0].url.path)\n\(bytesString(deletion.totalBytes))")
        } else {
            var names = deletion.items.prefix(8).map(\.url.lastPathComponent)
            if deletion.items.count > names.count {
                names.append("and \(deletion.items.count - names.count) more")
            }
            paragraphs.append(names.joined(separator: "\n"))
            paragraphs.append("\(bytesString(deletion.totalBytes)) in total")
        }
        if let reclaimable = deletion.reclaimableBytes {
            paragraphs.append("Some of this shares storage with other copies, so deleting it frees only about \(bytesString(reclaimable)).")
        }
        paragraphs.append(deletion.permanently
            ? "This can't be undone."
            : "Disk space isn't freed until you empty the Trash.")
        return paragraphs.joined(separator: "\n\n")
    }

    private func deletionTitle(_ deletion: PendingDeletion) -> String {
        let subject = deletion.items.count == 1
            ? "“\(deletion.items[0].url.lastPathComponent)”"
            : "\(deletion.items.count) items"
        return deletion.permanently
            ? "Permanently delete \(subject)?"
            : "Move \(subject) to the Trash?"
    }

    private var windowActions: WindowActions {
        WindowActions(
            openFolder: viewModel.isScanning ? nil : { pickFolder() },
            goBack: viewModel.canGoBack ? { viewModel.goBack() } : nil,
            rescan: viewModel.scannedRoot == nil || viewModel.isScanning ? nil : { refreshCurrentFolder() }
        )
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
            // Leaves out volumes Finder hides too, such as Recovery.
            options: [.skipHiddenVolumes]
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

            let name: String
            if path == "/" {
                name = "/"
            } else {
                let values = try? url.resourceValues(forKeys: Set(resourceKeys))
                name = values?.volumeName ?? url.lastPathComponent
            }
            volumes.append(ScanVolume(url: url, name: name, icon: ScanVolume.icon(for: url)))
        }

        return volumes.sorted { lhs, rhs in
            if lhs.url.path == "/" { return true }
            if rhs.url.path == "/" { return false }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private func volumeButton(_ volume: ScanVolume) -> some View {
        Button {
            viewModel.scan(root: volume.url)
        } label: {
            Label(volume.name, systemImage: volume.icon)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if viewModel.isScanning || viewModel.isDeleting {
                ProgressView()
                    .controlSize(.small)
            }

            Text(viewModel.isScanning && viewModel.progress.itemCount > 0 ? progressText : viewModel.statusText)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if let changed = viewModel.changedBytes, !viewModel.isScanning {
                Label("About \(bytesString(changed)) changed since the scan", systemImage: "exclamationmark.arrow.circlepath")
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

    private var progressText: String {
        let progress = viewModel.progress
        return "Scanned \(progress.itemCount.formatted()) items, \(bytesString(progress.bytes)) · \(progress.currentPath)"
    }

    private var displayedItems: [FolderUsage] {
        var items = viewModel.folderUsage
        if viewModel.showsLargestFiles {
            // Already filtered, so that the search covers every large file.
            items = viewModel.largestFiles ?? []
        } else if !viewModel.searchText.isEmpty {
            items = items.filter { $0.url.lastPathComponent.localizedStandardContains(viewModel.searchText) }
        }
        return listOrder.sorted(items, reversed: listOrderReversed)
    }

    /// Only what is visible counts, so a filtered-out item is never acted on.
    private var selectedItems: [FolderUsage] {
        items(withIDs: selection)
    }

    private func items(withIDs ids: Set<String>) -> [FolderUsage] {
        ids.isEmpty ? [] : displayedItems.filter { ids.contains($0.id) }
    }

    private var list: some View {
        Group {
            if displayedItems.isEmpty {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(
                        isDropTargeted && canAcceptDrop ? Color.accentColor : Color.secondary,
                        style: .init(lineWidth: isDropTargeted && canAcceptDrop ? 3 : 1, dash: [6, 8])
                    )
                    // Only outlined while a folder can be dropped on it.
                    .opacity(canAcceptDrop && !isListingFiles && viewModel.searchText.isEmpty ? 1 : 0)
                    .overlay(
                        VStack(spacing: 8) {
                            if viewModel.isScanning {
                                if let fraction = viewModel.progressFraction {
                                    ProgressView(value: fraction)
                                        .frame(width: 280)
                                    Text("Scanning, about \(Int(fraction * 100))% done")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                } else {
                                    ProgressView()
                                        .progressViewStyle(.linear)
                                        .frame(width: 280)
                                    Text(viewModel.progress.itemCount > 0
                                        ? "Scanning, \(bytesString(viewModel.progress.bytes)) found so far"
                                        : "Scanning folders…")
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundColor(.secondary)
                                }
                            } else if !viewModel.searchText.isEmpty, viewModel.scannedRoot != nil,
                                      !viewModel.showsLargestFiles || viewModel.largestFiles != nil {
                                Text("Nothing matches “\(viewModel.searchText)”.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            } else if viewModel.showsLargestFiles, viewModel.scannedRoot != nil {
                                if viewModel.largestFiles == nil {
                                    ProgressView()
                                } else {
                                    Text("No files over \(bytesString(LargeFile.minimumBytes)) here.")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            } else {
                                VStack(spacing: 6) {
                                    Image(systemName: "hand.wave")
                                        .font(.system(size: 28, weight: .regular))
                                        .foregroundColor(.secondary)
                                    Text("Drop a folder here, or run a scan to see disk usage.")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    )
                    .frame(maxWidth: .infinity, minHeight: 260)
                    .padding(16)
            } else {
                ScrollViewReader { proxy in
                List(selection: $selection) {
                    ForEach(Array(displayedItems.enumerated()), id: \.element.id) { index, usage in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(usage.url.lastPathComponent.isEmpty ? usage.url.path : usage.url.lastPathComponent)
                                    .font(.headline)
                                Text(viewModel.showsLargestFiles
                                    ? usage.url.deletingLastPathComponent().path
                                    : usage.url.path)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if let modified = usage.modified {
                                Text(modified.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .help(usage.isDirectory
                                        ? "Latest change to anything inside"
                                        : "Last modified")
                            }
                            Text(bytesString(usage.bytes))
                                .font(.headline.monospacedDigit())
                                .frame(minWidth: 110, alignment: .trailing)
                            if usage.isDirectory || viewModel.showsLargestFiles {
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
                    }
                }
                .listStyle(.inset)
                .focused($listFocused)
                // Right-click acts on the selection; double-click and Return open.
                .contextMenu(forSelectionType: String.self) { ids in
                    rowMenu(for: items(withIDs: ids))
                } primaryAction: { ids in
                    open(items(withIDs: ids))
                }
                .onKeyPress(.space) {
                    guard let first = selectedItems.first else { return .ignored }
                    previewURL = previewURL == nil ? first.url : nil
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    guard selectedItems.first?.isDirectory == true else { return .ignored }
                    open(selectedItems)
                    return .handled
                }
                .onKeyPress(.leftArrow) {
                    guard viewModel.canGoBack else { return .ignored }
                    viewModel.goBack()
                    return .handled
                }
                // ⌘⌫, as in Finder.
                .onKeyPress(keys: [.delete, KeyEquivalent("\u{7F}")]) { press in
                    guard press.modifiers.contains(.command), !selectedItems.isEmpty else { return .ignored }
                    askToTrash(selectedItems)
                    return .handled
                }
                .onAppear {
                    selection = []
                    // Focus once the new list is in the window. Don't take the
                    // keyboard away from the search field.
                    if viewModel.searchText.isEmpty {
                        // The flag can still be set from the previous list,
                        // and setting it again would then do nothing.
                        listFocused = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            listFocused = true
                        }
                    }
                    guard
                        !viewModel.showsLargestFiles,
                        let name = viewModel.scrollName,
                        let item = displayedItems.first(where: { $0.url.lastPathComponent == name })
                    else { return }
                    selection = [item.id]
                    // The rows have to be laid out before they can be scrolled to.
                    DispatchQueue.main.async {
                        proxy.scrollTo(item.id, anchor: .center)
                    }
                }
                }
                // A new folder gets a new list, so it starts at the top.
                .id(viewModel.displayedRoot)
            }
        }
    }

    private func open(_ items: [FolderUsage]) {
        guard !viewModel.isScanning, items.count == 1, let item = items.first else { return }
        if viewModel.showsLargestFiles {
            showContainingFolder(of: item)
        } else if item.isDirectory {
            viewModel.scan(root: item.url, appendHistory: true)
        }
    }

    private func askToTrash(_ items: [FolderUsage]) {
        guard !viewModel.isScanning, !viewModel.isDeleting else { return }
        pendingDeletion = PendingDeletion(items: items, permanently: false)
    }

    @ViewBuilder
    private func rowMenu(for items: [FolderUsage]) -> some View {
        if !items.isEmpty {
            if items.count == 1, items[0].isDirectory, !viewModel.showsLargestFiles {
                Button {
                    open(items)
                } label: {
                    Label("Open", systemImage: "arrow.right.circle")
                }
                .disabled(viewModel.isScanning)
            }
            Button {
                selection = Set(items.map(\.id))
                previewURL = items[0].url
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
            Button {
                NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }
            Button {
                copyPaths(of: items.map(\.url))
            } label: {
                Label(items.count == 1 ? "Copy Path" : "Copy Paths", systemImage: "doc.on.doc")
            }

            if viewModel.showsLargestFiles, items.count == 1 {
                Button {
                    showContainingFolder(of: items[0])
                } label: {
                    Label("Show Containing Folder", systemImage: "arrow.turn.down.right")
                }
                .disabled(viewModel.isScanning)
            }

            Divider()

            Group {
                Button {
                    askToTrash(items)
                } label: {
                    Label("Move to Trash…", systemImage: "trash")
                }
                Button(role: .destructive) {
                    confirmPermanentDeletion(of: items)
                } label: {
                    Label("Delete Immediately…", systemImage: "trash.slash")
                }
            }
            .disabled(viewModel.isScanning || viewModel.isDeleting)
        }
    }

    private func showContainingFolder(of usage: FolderUsage) {
        viewModel.showsLargestFiles = false
        viewModel.scan(
            root: usage.url.deletingLastPathComponent(),
            appendHistory: true,
            scrollingTo: usage.url.lastPathComponent
        )
    }

    /// True when the empty list is Largest Files of a folder, not a fresh window.
    private var isListingFiles: Bool {
        viewModel.showsLargestFiles && viewModel.scannedRoot != nil
    }

    /// Working out how much a large file shares with its copies can take a
    /// while, so it happens off the main thread. Moving to the Trash frees
    /// nothing by itself and doesn't need it.
    private func confirmPermanentDeletion(of items: [FolderUsage]) {
        let sizes = items.map { ($0.url, $0.bytes) }
        Task {
            let freed = await Task.detached(priority: .userInitiated) {
                sizes.reduce(into: Int64(0)) { total, item in
                    total += DeletionSafety.reclaimableBytes(for: item.0) ?? item.1
                }
            }.value
            let total = sizes.reduce(0) { $0 + $1.1 }
            pendingDeletion = PendingDeletion(
                items: items,
                permanently: true,
                reclaimableBytes: freed < total ? freed : nil
            )
        }
    }

    private var canAcceptDrop: Bool {
        !viewModel.isScanning && !viewModel.isDeleting
    }

    private func scanDroppedFolder(_ urls: [URL]) -> Bool {
        let folder = urls.first {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
        guard canAcceptDrop, let folder else { return false }
        viewModel.scan(root: folder)
        return true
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
        copyPaths(of: [root])
    }

    private func copyPaths(of urls: [URL]) {
        NSPasteboard.general.clearContents()
        let didCopy = NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
        let copied = urls.count == 1 ? "Path copied" : "\(urls.count) paths copied"
        showCopyToast(didCopy ? "\(copied) to clipboard" : "Unable to copy")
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
    
    @ViewBuilder
    private var totals: some View {
        if let used = viewModel.usedCapacityBytes, let total = viewModel.totalCapacityBytes {
            TotalsBar(
                listedBytes: viewModel.selectionTotalBytes,
                selectedCount: selectedItems.count,
                selectedBytes: selectedItems.reduce(0) { $0 + $1.bytes },
                usedBytes: used,
                totalBytes: total,
                volumePath: viewModel.volumeRoot?.path ?? viewModel.scannedRoot?.path ?? "/",
                isVolumeRoot: viewModel.isVolumeRoot,
                inaccessiblePathCount: viewModel.inaccessiblePathCount,
                onExplainDifference: { showUnaccountedHelp = true }
            )
            .padding([.horizontal, .bottom], 16)
        }
    }
}

private func bytesString(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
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
        .contentModificationDateKey,
        .volumeUUIDStringKey,
        .linkCountKey,
        .fileIdentifierKey,
        .mayShareFileContentKey,
        .fileContentIdentifierKey
    ]

    func computeUsage(at root: URL, context: ScanContext = ScanContext()) async -> DirectoryNode {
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
                                resourceKeys: resourceKeys,
                                context: context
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
            rootNode.newest = max(
                rootNode.newest,
                result.node?.newest ?? DirectoryNode.believable(result.modified)
            )
            rootNode.bytes += result.bytes
            rootNode.fileBytes += result.fileBytes
            rootNode.inaccessiblePathCount += result.inaccessiblePathCount
            if let node = result.node {
                rootNode.children[result.name] = node
            }
            if let file = result.largeFile {
                rootNode.largeFiles.append(file)
            }
        }
        return rootNode
    }

    nonisolated private static func scanTopLevelChild(
        _ child: URL,
        root: URL,
        rootVolumeUUID: String?,
        fileManager: FileManager,
        resourceKeys: Set<URLResourceKey>,
        context: ScanContext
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
            let allocated = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            let counted = context.countedBytes(allocated, values: values)
            context.report(itemCount: 1, bytes: counted, currentPath: root.path)
            return TopLevelScanResult(
                name: name,
                node: nil,
                bytes: counted,
                inaccessiblePathCount: 0,
                modified: values.contentModificationDate,
                largeFile: allocated >= LargeFile.minimumBytes ? LargeFile(name: name, bytes: allocated) : nil,
                fileBytes: allocated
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
            resourceKeys: resourceKeys,
            context: context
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
        resourceKeys: Set<URLResourceKey>,
        context: ScanContext
    ) -> DirectoryNode {
        let directory = DirectoryNode()
        let ownDate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        directory.newest = DirectoryNode.believable(ownDate)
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
                stack[stack.count - 1].newest = max(stack[stack.count - 1].newest, finished.newest)
                stack[stack.count - 1].bytes += finished.bytes
                stack[stack.count - 1].inaccessiblePathCount += finished.inaccessiblePathCount
            }
        }

        // Progress is sent in batches to keep the workers out of each other's way.
        var itemCount = 0
        var countedBytes: Int64 = 0

        for case let fileURL as URL in enumerator {
            itemCount += 1
            if itemCount == 512 {
                context.report(
                    itemCount: itemCount,
                    bytes: countedBytes,
                    currentPath: fileURL.deletingLastPathComponent().path
                )
                itemCount = 0
                countedBytes = 0
            }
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
                        resourceKeys: resourceKeys,
                        context: context
                    )
                    parent.children[fileURL.lastPathComponent] = hidden
                    parent.newest = max(parent.newest, hidden.newest)
                    parent.bytes += hidden.bytes
                    parent.inaccessiblePathCount += hidden.inaccessiblePathCount
                    enumerator.skipDescendants()
                    return
                }
                if v.isDirectory == true {
                    let child = DirectoryNode()
                    child.newest = DirectoryNode.believable(v.contentModificationDate)
                    parent.children[fileURL.lastPathComponent] = child
                    stack.append(child)
                } else if v.isRegularFile == true {
                    parent.newest = max(parent.newest, DirectoryNode.believable(v.contentModificationDate))
                    let allocated = Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
                    let counted = context.countedBytes(allocated, values: v)
                    parent.bytes += counted
                    parent.fileBytes += allocated
                    countedBytes += counted
                    if allocated >= LargeFile.minimumBytes {
                        parent.largeFiles.append(LargeFile(name: fileURL.lastPathComponent, bytes: allocated))
                    }
                }
            }
            if stopScanning {
                break
            }
        }
        close(downTo: 1)
        context.report(itemCount: itemCount, bytes: countedBytes, currentPath: url.path)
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
