import Foundation

/// Size information for one scanned directory and everything below it.
///
/// Only directories are kept. Files are re-read when a folder is displayed,
/// which keeps the memory cost of a whole-disk scan manageable.
nonisolated struct LargeFile: Sendable {
    /// Files smaller than this aren't remembered for the largest files list.
    static let minimumBytes: Int64 = 1_000_000

    let name: String
    let bytes: Int64
}

nonisolated final class DirectoryNode: @unchecked Sendable {
    var children: [String: DirectoryNode] = [:]
    var bytes: Int64 = 0
    var inaccessiblePathCount = 0
    var scannedAt = Date()
    /// Space taken by the files directly inside this directory, counting every
    /// copy. Compared with the disk later to see how much has changed.
    var fileBytes: Int64 = 0
    /// Large files directly inside this directory.
    var largeFiles: [LargeFile] = []
    /// The latest modification date of this directory or anything inside it.
    var newest = Date.distantPast

    /// Some apps stamp files with dates years ahead. Those would otherwise
    /// become the date of every folder above them.
    static func believable(_ date: Date?) -> Date {
        guard let date, date.timeIntervalSinceNow < 86_400 else { return .distantPast }
        return date
    }
}

nonisolated struct FolderReport: Sendable {
    let usages: [FolderUsage]
    let inaccessiblePathCount: Int
    let scannedAt: Date
}

/// Remembers the results of earlier scans so browsing doesn't require rescanning,
/// and measures how far the disk has since moved away from them.
actor ScanIndex {
    /// Independent scanned trees, keyed by the path that was scanned.
    private var trees: [String: DirectoryNode] = [:]
    /// Directories reported as changed that haven't been measured yet.
    private var changed: Set<String> = []
    /// For measured directories, how many bytes differ from the scan.
    private var drift: [String: Int64] = [:]
    /// Bumped when the trees change, to discard measurements of the old ones.
    private var revision = 0

    /// How much must change before a rescan is worth offering: 1% of the folder,
    /// but at least 100 MB. A busy disk writes that much in minutes.
    nonisolated static func significantBytes(forFolderOf bytes: Int64) -> Int64 {
        max(100_000_000, bytes / 100)
    }

    /// Maps the different spellings macOS uses for a path onto a single one.
    nonisolated static func key(for path: String) -> String {
        var key = path
        while key.count > 1, key.hasSuffix("/") {
            key.removeLast()
        }
        for alias in ["/var", "/tmp", "/etc"] where key == alias || key.hasPrefix(alias + "/") {
            return "/private" + key
        }
        return key
    }

    func markChanged(_ paths: [String]) {
        let dataVolumePath = "/System/Volumes/Data"
        for path in paths {
            let key = Self.key(for: path)
            changed.insert(key)
            if key.hasPrefix(dataVolumePath + "/") {
                changed.insert(Self.key(for: String(key.dropFirst(dataVolumePath.count))))
            }
        }
    }

    func store(_ node: DirectoryNode, for key: String) {
        revision += 1
        drift = drift.filter { !Self.contains(key, $0.key) }

        // Drop earlier, narrower scans that this one covers. Separate volumes
        // mounted below `key` are not part of the new tree and are kept.
        for treeKey in Array(trees.keys) where treeKey != key && Self.contains(key, treeKey) {
            if Self.descendant(of: node, at: Self.components(of: treeKey, below: key)) != nil {
                trees.removeValue(forKey: treeKey)
            }
        }

        // If a wider scan includes this folder, update it in place so that the
        // sizes shown for parent folders reflect the new result.
        for (treeKey, tree) in trees where treeKey != key && Self.contains(treeKey, key) {
            let components = Self.components(of: key, below: treeKey)
            var ancestors = [tree]
            for component in components.dropLast() {
                guard let next = ancestors[ancestors.count - 1].children[component] else { break }
                ancestors.append(next)
            }
            guard
                ancestors.count == components.count,
                let name = components.last,
                let old = ancestors[ancestors.count - 1].children[name]
            else { continue }

            ancestors[ancestors.count - 1].children[name] = node
            for ancestor in ancestors {
                ancestor.newest = max(ancestor.newest, node.newest)
                ancestor.bytes += node.bytes - old.bytes
                ancestor.inaccessiblePathCount += node.inaccessiblePathCount - old.inaccessiblePathCount
            }
            return
        }

        trees[key] = node
    }

    /// Updates the remembered sizes after the app deletes an item, or moves it
    /// to `destination` (the Trash), so no rescan is needed.
    func remove(_ url: URL, bytes: Int64, movedTo destination: URL?) {
        let key = Self.key(for: url.path)
        let moved = node(at: key)
        revision += 1
        let movedBytes = moved?.bytes ?? bytes
        let inaccessible = moved?.inaccessiblePathCount ?? 0

        for (treeKey, tree) in trees {
            if Self.contains(key, treeKey) {
                trees.removeValue(forKey: treeKey)
            } else if Self.contains(treeKey, key) {
                adjust(tree, treeKey: treeKey, item: key, to: nil, bytes: -movedBytes, inaccessible: -inaccessible)
            }
        }

        // Our own changes aren't reported by the watcher, so measure these again.
        changed.insert((key as NSString).deletingLastPathComponent)
        drift = drift.filter { !Self.contains(key, $0.key) }

        guard let destination else { return }
        changed.insert((Self.key(for: destination.path) as NSString).deletingLastPathComponent)
        let destinationKey = Self.key(for: destination.path)
        for (treeKey, tree) in trees where treeKey != destinationKey && Self.contains(treeKey, destinationKey) {
            adjust(tree, treeKey: treeKey, item: destinationKey, to: moved, bytes: movedBytes, inaccessible: inaccessible)
        }
    }

    /// Replaces the entry for `item` and applies the size difference to every
    /// folder above it. Does nothing if the tree doesn't reach its parent.
    private func adjust(
        _ tree: DirectoryNode,
        treeKey: String,
        item: String,
        to node: DirectoryNode?,
        bytes: Int64,
        inaccessible: Int
    ) {
        let components = Self.components(of: item, below: treeKey)
        guard let name = components.last else { return }
        var ancestors = [tree]
        for component in components.dropLast() {
            guard let next = ancestors[ancestors.count - 1].children[component] else { return }
            ancestors.append(next)
        }
        let parent = ancestors[ancestors.count - 1]
        let isFile = node == nil && parent.children[name] == nil
        if isFile {
            parent.fileBytes = max(parent.fileBytes + bytes, 0)
        }
        parent.children[name] = node
        parent.largeFiles.removeAll { $0.name == name }
        if node == nil, bytes >= LargeFile.minimumBytes {
            parent.largeFiles.append(LargeFile(name: name, bytes: bytes))
        }
        for ancestor in ancestors {
            ancestor.newest = max(ancestor.newest, node?.newest ?? .distantPast)
            ancestor.bytes += bytes
            ancestor.inaccessiblePathCount += inaccessible
        }
    }

    /// Returns nil if the folder has not been scanned or can no longer be listed.
    func report(for url: URL) -> FolderReport? {
        let key = Self.key(for: url.path)
        guard let node = node(at: key) else { return nil }

        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey,
            .contentModificationDateKey
        ]

        return autoreleasepool { () -> FolderReport? in
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: Array(resourceKeys),
                options: []
            ) else { return nil }

            var usages: [FolderUsage] = []
            for child in children {
                guard
                    let values = try? child.resourceValues(forKeys: resourceKeys),
                    values.isSymbolicLink != true
                else { continue }

                let isDirectory = values.isDirectory == true
                let bytes: Int64
                if isDirectory {
                    bytes = node.children[child.lastPathComponent]?.bytes ?? 0
                } else if values.isRegularFile == true {
                    bytes = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                } else {
                    bytes = 0
                }

                if bytes > 0 {
                    var modified = values.contentModificationDate
                    if isDirectory, let newest = node.children[child.lastPathComponent]?.newest {
                        let latest = max(newest, DirectoryNode.believable(modified))
                        if latest > .distantPast {
                            modified = latest
                        }
                    }
                    usages.append(FolderUsage(
                        url: child,
                        bytes: bytes,
                        isDirectory: isDirectory,
                        modified: modified
                    ))
                }
            }

            return FolderReport(
                usages: usages.sorted { $0.bytes > $1.bytes },
                inaccessiblePathCount: node.inaccessiblePathCount,
                scannedAt: node.scannedAt
            )
        }
    }

    /// The size found by an earlier scan, if there was one.
    func bytes(at key: String) -> Int64? {
        node(at: key)?.bytes
    }

    /// The largest files anywhere below a scanned folder. Nil if not scanned.
    func largestFiles(under url: URL, matching query: String = "", limit: Int = 200) -> [FolderUsage]? {
        guard let root = node(at: Self.key(for: url.path)) else { return nil }

        var found: [(path: String, bytes: Int64)] = []
        var folders: [String] = []
        func collect(_ node: DirectoryNode) {
            if !node.largeFiles.isEmpty {
                let prefix = folders.map { $0 + "/" }.joined()
                for file in node.largeFiles where query.isEmpty || file.name.localizedStandardContains(query) {
                    found.append((prefix + file.name, file.bytes))
                }
            }
            for (name, child) in node.children {
                folders.append(name)
                collect(child)
                folders.removeLast()
            }
        }
        collect(root)
        found.sort { $0.bytes > $1.bytes }

        // Check against the disk, so deleted files are left out.
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey
        ]
        var files: [FolderUsage] = []
        for candidate in found where files.count < limit {
            autoreleasepool {
                let fileURL = url.appendingPathComponent(candidate.path, isDirectory: false)
                guard
                    let values = try? fileURL.resourceValues(forKeys: resourceKeys),
                    values.isRegularFile == true
                else { return }
                files.append(FolderUsage(
                    url: fileURL,
                    bytes: Int64(values.totalFileAllocatedSize ?? 0),
                    isDirectory: false,
                    modified: values.contentModificationDate
                ))
            }
        }
        return files.sorted { $0.bytes > $1.bytes }
    }

    /// Roughly how many bytes of the sizes listed for a folder are now wrong.
    func changedBytes(under url: URL) async -> Int64 {
        await measureChanges()
        let key = Self.key(for: url.path)
        // Net the changes within each listed item first, so that files being
        // rotated or replaced inside it cancel out.
        var items: [String: Int64] = [:]
        for (path, difference) in drift where Self.contains(key, path) {
            let item = Self.components(of: path, below: key).first ?? ""
            items[item, default: 0] += difference
        }
        return items.values.reduce(0) { $0 + abs($1) }
    }

    /// What the scan recorded about one directory, copied so that the disk can
    /// be read without holding up everything else that uses the index.
    private struct Recorded: Sendable {
        let path: String
        let fileBytes: Int64
        let folders: [String: Int64]
    }

    private func measureChanges() async {
        var paths: Set<String> = []
        for var path in changed {
            // Something inside a folder created since the scan counts against
            // the closest folder the scan knows about.
            while node(at: path) == nil, path != "/" {
                path = (path as NSString).deletingLastPathComponent
            }
            paths.insert(path)
        }
        changed.removeAll()

        let recorded = paths.compactMap { path in
            node(at: path).map {
                Recorded(path: path, fileBytes: $0.fileBytes, folders: $0.children.mapValues(\.bytes))
            }
        }
        guard !recorded.isEmpty else { return }

        let measuredRevision = revision
        let results = await Task.detached(priority: .utility) {
            recorded.map { entry in
                (entry.path, autoreleasepool { Self.difference(from: entry) })
            }
        }.value

        guard revision == measuredRevision else {
            changed.formUnion(recorded.map(\.path))
            return
        }
        for (path, difference) in results {
            drift[path] = difference == 0 ? nil : difference
        }
    }

    nonisolated private static func difference(from recorded: Recorded) -> Int64 {
        let path = recorded.path
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .volumeUUIDStringKey
        ]
        let url = URL(fileURLWithPath: path, isDirectory: true)
        // A folder that's gone or unreadable is accounted for by its parent.
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else { return 0 }
        let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        // Paths the scanner leaves out on purpose.
        let skipped: Set<String> = ["/System/Volumes/Data", "/.vol", "/.nofollow", "/.resolve"]

        var fileBytes: Int64 = 0
        var newFolderBytes: Int64 = 0
        var folders: Set<String> = []
        for child in children {
            guard
                let values = try? child.resourceValues(forKeys: resourceKeys),
                values.isSymbolicLink != true
            else { continue }
            let name = child.lastPathComponent
            if values.isRegularFile == true {
                fileBytes += Int64(values.totalFileAllocatedSize ?? 0)
            } else if values.isDirectory == true {
                folders.insert(name)
                if recorded.folders[name] == nil,
                   values.volumeUUIDString == volume,
                   !skipped.contains((path as NSString).appendingPathComponent(name)) {
                    newFolderBytes += size(of: child)
                }
            }
        }
        let removedBytes = recorded.folders.reduce(into: Int64(0)) { total, folder in
            if !folders.contains(folder.key) {
                total += folder.value
            }
        }
        // A renamed folder is both new and removed, which cancels out.
        return fileBytes - recorded.fileBytes + newFolderBytes - removedBytes
    }

    /// The size of a folder created since the scan. Very large ones are only
    /// partly counted, to keep this check cheap.
    nonisolated private static func size(of folder: URL) -> Int64 {
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: Array(resourceKeys)
        ) else { return 0 }

        var bytes: Int64 = 0
        var items = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: resourceKeys)
            if values?.isRegularFile == true {
                bytes += Int64(values?.totalFileAllocatedSize ?? 0)
            }
            items += 1
            if items >= 50_000 { break }
        }
        return bytes
    }

    private func node(at key: String) -> DirectoryNode? {
        for (treeKey, tree) in trees where Self.contains(treeKey, key) {
            if let node = Self.descendant(of: tree, at: Self.components(of: key, below: treeKey)) {
                return node
            }
        }
        return nil
    }

    private static func contains(_ parent: String, _ path: String) -> Bool {
        path == parent || path.hasPrefix(parent == "/" ? parent : parent + "/")
    }

    private static func components(of path: String, below parent: String) -> [String] {
        path.dropFirst(parent.count).split(separator: "/").map(String.init)
    }

    private static func descendant(of node: DirectoryNode, at components: [String]) -> DirectoryNode? {
        var current = node
        for component in components {
            guard let next = current.children[component] else { return nil }
            current = next
        }
        return current
    }
}
