import Foundation

/// Size information for one scanned directory and everything below it.
///
/// Only directories are kept. Files are re-read when a folder is displayed,
/// which keeps the memory cost of a whole-disk scan manageable.
nonisolated final class DirectoryNode: @unchecked Sendable {
    var children: [String: DirectoryNode] = [:]
    var bytes: Int64 = 0
    var inaccessiblePathCount = 0
    var scannedAt = Date()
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
                ancestor.bytes += node.bytes - old.bytes
                ancestor.inaccessiblePathCount += node.inaccessiblePathCount - old.inaccessiblePathCount
            }
            return
        }

        trees[key] = node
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
            .totalFileAllocatedSizeKey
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
                    usages.append(FolderUsage(url: child, bytes: bytes, isDirectory: isDirectory))
                }
            }

            return FolderReport(
                usages: usages.sorted { $0.bytes > $1.bytes },
                inaccessiblePathCount: node.inaccessiblePathCount,
                scannedAt: node.scannedAt
            )
        }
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
