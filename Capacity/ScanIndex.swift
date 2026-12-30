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
    /// Large files directly inside this directory.
    var largeFiles: [LargeFile] = []
    /// The latest modification date of this directory or anything inside it.
    var newest = Date.distantPast
}

nonisolated struct FolderReport: Sendable {
    let usages: [FolderUsage]
    let inaccessiblePathCount: Int
    let scannedAt: Date
}

/// Remembers the results of earlier scans so browsing doesn't require rescanning,
/// and tracks which directories have changed on disk since.
actor ScanIndex {
    /// Independent scanned trees, keyed by the path that was scanned.
    private var trees: [String: DirectoryNode] = [:]
    /// Changed directories, with the order in which the change was seen.
    private var changes: [String: Int] = [:]
    private var changeCount = 0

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
            changeCount += 1
            changes[key] = changeCount
            if key.hasPrefix(dataVolumePath + "/") {
                changes[Self.key(for: String(key.dropFirst(dataVolumePath.count)))] = changeCount
            }
        }
    }

    /// Call before scanning, and pass the result to `store`, so that changes
    /// made while the scan is running are not forgotten.
    func changeMarker() -> Int {
        changeCount
    }

    func store(_ node: DirectoryNode, for key: String, changeMarker: Int) {
        changes = changes.filter { path, order in
            order > changeMarker || !Self.contains(key, path)
        }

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
        let movedBytes = moved?.bytes ?? bytes
        let inaccessible = moved?.inaccessiblePathCount ?? 0

        for (treeKey, tree) in trees {
            if Self.contains(key, treeKey) {
                trees.removeValue(forKey: treeKey)
            } else if Self.contains(treeKey, key) {
                adjust(tree, treeKey: treeKey, item: key, to: nil, bytes: -movedBytes, inaccessible: -inaccessible)
            }
        }

        guard let destination else { return }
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
                        modified = max(newest, modified ?? .distantPast)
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
    func largestFiles(under url: URL, limit: Int = 200) -> [FolderUsage]? {
        guard let root = node(at: Self.key(for: url.path)) else { return nil }

        var found: [(path: String, bytes: Int64)] = []
        var folders: [String] = []
        func collect(_ node: DirectoryNode) {
            if !node.largeFiles.isEmpty {
                let prefix = folders.map { $0 + "/" }.joined()
                for file in node.largeFiles {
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

    func hasChanges(under url: URL) -> Bool {
        let key = Self.key(for: url.path)
        // Changes in places the scan skipped, such as other volumes, don't count.
        return changes.keys.contains { Self.contains(key, $0) && node(at: $0) != nil }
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
