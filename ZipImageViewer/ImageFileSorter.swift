import Foundation

enum SortCriterion: Int, CaseIterable {
    case filename
    case modifiedDate
    case createdDate
    case folder

    var wireValue: String {
        switch self {
        case .filename: return "filename"
        case .modifiedDate: return "modified"
        case .createdDate: return "created"
        case .folder: return "folder"
        }
    }

    var title: String {
        switch self {
        case .filename: return "Filename"
        case .modifiedDate: return "Modified"
        case .createdDate: return "Created"
        case .folder: return "Folder, then filename"
        }
    }
}

enum SortOrder: Int, CaseIterable {
    case ascending
    case descending

    var title: String {
        switch self {
        case .ascending: return "Ascending"
        case .descending: return "Descending"
        }
    }
}

enum ImageFileSorter {
    static func sort(_ urls: [URL], criterion: SortCriterion, order: SortOrder,
                     metadata: [URL: ArchivePreparedPage] = [:]) -> [URL] {
        // Read each date once, outside the comparator. The comparison must stay
        // consistent even if filesystem metadata changes while sorting.
        let entries = urls.map { url -> (url: URL, identity: String, folders: [String], name: String, date: Date?) in
            let date: Date?
            switch criterion {
            case .filename, .folder:
                date = nil
            case .modifiedDate:
                if let page = metadata[url] { date = page.modificationDate }
                else { date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
            case .createdDate:
                if let page = metadata[url] { date = page.creationDate }
                else { date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate }
            }
            let path = metadata[url]?.originalRelativePath ?? url.path
            let folders = criterion == .folder ? path.split(separator: "/").dropLast().map(String.init) : []
            return (url, path, folders, (path as NSString).lastPathComponent, date)
        }

        return entries.sorted { lhs, rhs in
            var result = ComparisonResult.orderedSame
            switch criterion {
            case .filename: break
            case .folder:
                for (left, right) in zip(lhs.folders, rhs.folders) {
                    result = left.compare(right, options: [.caseInsensitive, .numeric])
                    if result == .orderedSame { result = left.compare(right, options: .literal) }
                    if result != .orderedSame { break }
                }
                if result == .orderedSame && lhs.folders.count != rhs.folders.count {
                    result = lhs.folders.count < rhs.folders.count ? .orderedAscending : .orderedDescending
                }
            case .modifiedDate, .createdDate:
                switch (lhs.date, rhs.date) {
                case let (left?, right?):
                    if left < right { result = .orderedAscending }
                    if left > right { result = .orderedDescending }
                case (nil, nil): break
                case (nil, _): result = .orderedDescending
                case (_, nil): result = .orderedAscending
                }
            }
            if result == .orderedSame {
                result = criterion == .folder
                    ? lhs.name.compare(rhs.name, options: [.caseInsensitive, .numeric])
                    : lhs.name.localizedStandardCompare(rhs.name)
            }
            if result == .orderedSame {
                // Duplicate filenames in different folders need a deterministic tie-break.
                result = lhs.identity.compare(rhs.identity)
            }
            return order == .ascending ? result == .orderedAscending : result == .orderedDescending
        }.map(\.url)
    }
}
