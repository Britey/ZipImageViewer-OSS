import Foundation
import XCTest
@testable import ZipImageViewer

final class ArchiveSourceCopierTests: XCTestCase {
    private func withSource(_ body: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let bytes = Data("01234567".utf8)
        try bytes.write(to: source)
        try body(source, root.appendingPathComponent("staged"))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testKnownAndUnknownLengthCopiesKeepExactBytes() throws {
        for size in [UInt64(8), nil] {
            try withSource { source, destination in
                var progress: [Double] = []
                let copier = ArchiveSourceCopier(maximumBytes: nil, expectedSize: size, chunkSize: 4)
                try copier.copy(source, to: destination, cancellation: ArchiveCancellationToken()) { progress.append($0) }
                XCTAssertEqual(progress, size == nil ? [1] : [0.5, 1])
                XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: source))
            }
        }
    }

    func testFreshSizeTracksReplacementsAtTheSameURL() throws {
        try withSource { _, url in
            for length in [8, 3, 12] {
                try Data(repeating: 0, count: length).write(to: url)
                XCTAssertEqual(try ArchiveSourceCopier.freshSize(of: url), UInt64(length))
            }
        }
    }

    func testChangedLengthCannotReportSuccess() throws {
        for expected: UInt64 in [0, 7, 9] {
            try withSource { source, destination in
                let copier = ArchiveSourceCopier(maximumBytes: nil, expectedSize: expected, chunkSize: 4)
                XCTAssertThrowsError(try copier.copy(source, to: destination, cancellation: ArchiveCancellationToken()) {
                    XCTAssertLessThan($0, 1)
                }) { XCTAssertEqual($0 as? ArchiveImportError, .storageFailure) }
            }
        }
    }

    func testCancellationStopsBeforeTheNextChunk() throws {
        try withSource { source, destination in
            let token = ArchiveCancellationToken()
            let copier = ArchiveSourceCopier(maximumBytes: nil, expectedSize: 8, chunkSize: 4)
            XCTAssertThrowsError(try copier.copy(source, to: destination, cancellation: token) { fraction in
                XCTAssertEqual(fraction, 0.5)
                token.cancel()
            }) { XCTAssertEqual($0 as? ArchiveImportError, .cancelled) }
            XCTAssertEqual(try Data(contentsOf: destination), Data("0123".utf8))
        }
    }

    func testSourceLimitCoversMetadataAndActualBytes() throws {
        for size in [UInt64(8), nil] {
            try withSource { source, destination in
                let copier = ArchiveSourceCopier(maximumBytes: 7, expectedSize: size, chunkSize: 4)
                XCTAssertThrowsError(try copier.copy(source, to: destination, cancellation: ArchiveCancellationToken()) {
                    _ in XCTFail("Oversized copy completed")
                }) { error in
                    guard case ArchiveImportError.resourceLimit = error else { return XCTFail("\(error)") }
                }
                if size != nil { XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path)) }
                else { XCTAssertEqual(try Data(contentsOf: destination).count, 4) }
            }
        }
    }

    func testDiskReserveIsCheckedBeforeCreatingAndWhileWriting() throws {
        for size in [UInt64(8), nil] {
            try withSource { source, destination in
                var checks = 0
                let copier = ArchiveSourceCopier(maximumBytes: nil, expectedSize: size, chunkSize: 4,
                    minimumFreeBytes: 100, availableBytes: { _ in
                        checks += 1
                        return checks == 1 ? 104 : 100
                    })
                XCTAssertThrowsError(try copier.copy(source, to: destination, cancellation: ArchiveCancellationToken()) {
                    _ in XCTFail("Insufficient space")
                }) { XCTAssertEqual($0 as? ArchiveImportError, .storageFailure) }
                XCTAssertEqual(checks, size == nil ? 2 : 1)
                if size == nil { XCTAssertEqual(try Data(contentsOf: destination).count, 4) }
                else { XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path)) }
            }
        }
    }
}
