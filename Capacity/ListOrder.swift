import Foundation

/// How the list is sorted. Each order starts with what's usually wanted first:
/// the biggest, the start of the alphabet, or the newest.
nonisolated enum ListOrder: String, CaseIterable {
    case size = "Size"
    case name = "Name"
    case date = "Date Modified"

    func sorted(_ items: [FolderUsage], reversed: Bool) -> [FolderUsage] {
        let sorted = items.sorted { first, second in
            switch self {
            case .size:
                return first.bytes > second.bytes
            case .name:
                return first.url.lastPathComponent
                    .localizedStandardCompare(second.url.lastPathComponent) == .orderedAscending
            case .date:
                return (first.modified ?? .distantPast) > (second.modified ?? .distantPast)
            }
        }
        return reversed ? sorted.reversed() : sorted
    }
}
