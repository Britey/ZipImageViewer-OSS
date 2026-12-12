import Foundation

/// Called inside the provider's coordinated read. The caller owns the private
/// staging directory and removes it on failure, after both handles have closed.
struct ArchiveSourceCopier {
    let maximumBytes: UInt64?
    let expectedSize: UInt64?
    var chunkSize = 1024 * 1024
    var minimumFreeBytes = ArchiveExtractionLimits.default.minimumFreeDiskBytes
    var availableBytes: (URL) throws -> UInt64 = { directory in
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let free = attributes[.systemFreeSize] as? NSNumber else { throw ArchiveImportError.storageFailure }
        return free.uint64Value
    }

    /// A coordinated URL can still cache the size of a previous file at this path.
    static func freshSize(of source: URL) throws -> UInt64? {
        var url = source
        url.removeCachedResourceValue(forKey: .fileSizeKey)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return size.flatMap { UInt64(exactly: $0) }
    }

    func copy(_ source: URL, to destination: URL, cancellation: ArchiveCancellationToken,
              progress: (Double) -> Void) throws {
        try cancellation.checkCancellation()
        if let maximumBytes, let expectedSize, expectedSize > maximumBytes {
            throw ArchiveImportError.resourceLimit("The archive exceeds the source size limit.")
        }
        let directory = destination.deletingLastPathComponent()
        let diskCheckInterval = 8 * 1024 * 1024
        let readSize = min(chunkSize, diskCheckInterval)
        func budget(required: UInt64) throws -> UInt64 {
            let free = try availableBytes(directory)
            guard free >= minimumFreeBytes, free - minimumFreeBytes >= required else {
                throw ArchiveImportError.storageFailure
            }
            // Charge each write against the last reading. Recheck at least
            // every 8 MiB, and sooner when approaching the disk reserve.
            return min(free - minimumFreeBytes, UInt64(diskCheckInterval))
        }
        var remaining = try budget(required: expectedSize ?? 0)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw ArchiveImportError.storageFailure
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var total: UInt64 = 0
        var lastUpdate = -Double.infinity
        while true {
            try cancellation.checkCancellation()
            guard let data = try input.read(upToCount: readSize), !data.isEmpty else { break }
            try cancellation.checkCancellation()
            let count = UInt64(data.count)
            if let maximumBytes, count > maximumBytes - total {
                throw ArchiveImportError.resourceLimit("The archive exceeds the source size limit.")
            }
            if let expectedSize, count > expectedSize - total { throw ArchiveImportError.storageFailure }
            if count > remaining { remaining = try budget(required: count) }
            try output.write(contentsOf: data)
            remaining -= count
            total += count
            let now = ProcessInfo.processInfo.systemUptime
            if let expectedSize, total < expectedSize, now - lastUpdate >= 0.1 {
                progress(Double(total) / Double(expectedSize))
                lastUpdate = now
            }
        }
        if let expectedSize, total != expectedSize { throw ArchiveImportError.storageFailure }
        // Surface delayed write failures before handing the copy to a decoder.
        try output.synchronize()
        try cancellation.checkCancellation()
        progress(1)
    }
}
