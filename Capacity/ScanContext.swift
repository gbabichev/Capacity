import Foundation
import os

nonisolated struct ScanProgress: Sendable {
    var itemCount = 0
    var bytes: Int64 = 0
    var currentPath = ""
}

/// State shared by the workers of one scan: progress so far, and which shared
/// storage has already been counted.
nonisolated final class ScanContext: Sendable {
    private struct State {
        var progress = ScanProgress()
        var hardLinks: Set<UInt64> = []
        var clones: Set<Int64> = []
    }

    static let resourceKeys: [URLResourceKey] = [
        .linkCountKey,
        .fileIdentifierKey,
        .mayShareFileContentKey,
        .fileContentIdentifierKey
    ]

    private let state = OSAllocatedUnfairLock(initialState: State())

    var progress: ScanProgress {
        state.withLock { $0.progress }
    }

    func report(itemCount: Int, bytes: Int64, currentPath: String) {
        state.withLock {
            $0.progress.itemCount += itemCount
            $0.progress.bytes += bytes
            $0.progress.currentPath = currentPath
        }
    }

    /// The space a file adds to folder totals: zero if it is another name for,
    /// or an unmodified APFS clone of, a file that was already counted.
    ///
    /// Clones that have since been edited get a new identifier, and macOS does
    /// not say what they still share, so those are counted in full.
    func countedBytes(_ allocated: Int64, values: URLResourceValues) -> Int64 {
        if (values.linkCount ?? 1) > 1, let file = values.fileIdentifier {
            return state.withLock { $0.hardLinks.insert(file).inserted } ? allocated : 0
        }
        if values.mayShareFileContent == true, let content = values.fileContentIdentifier {
            return state.withLock { $0.clones.insert(content).inserted } ? allocated : 0
        }
        return allocated
    }
}
