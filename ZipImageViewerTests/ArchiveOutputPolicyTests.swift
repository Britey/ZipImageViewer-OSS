import Foundation
import XCTest
@testable import ZipImageViewer

final class ArchiveOutputPolicyTests: XCTestCase {
    func testFolderOrderUsesOriginalPathsAndKeepsNestedChaptersTogether() {
        let paths = ["cover.jpg", "Ch01/1.jpg", "Ch01/3.jpg", "Ch1/2.jpg", "Ch1/4.jpg",
                        "Ch2/01.jpg", "Ch2/1.jpg", "Ch2/10.jpg", "Ch2/extra/1.jpg", "Ch10/1.jpg"]
        var metadata: [URL: ArchivePreparedPage] = [:]
        let files = paths.reversed().enumerated().map { index, path in
            let file = URL(fileURLWithPath: "/cache/\(index).jxl")
            metadata[file] = ArchivePreparedPage(originalRelativePath: path, storedRelativePath: file.lastPathComponent)
            return file
        }
        for order in SortOrder.allCases {
            let result = ImageFileSorter.sort(files, criterion: .folder, order: order, metadata: metadata)
            XCTAssertEqual(result.compactMap { metadata[$0]?.originalRelativePath },
                           order == .ascending ? paths : Array(paths.reversed()))
        }
        XCTAssertEqual(SortCriterion.allCases.map(\.rawValue), [0, 1, 2, 3])
    }

    func testReturnedImagesMatchVisibleFilesAndReaderOrderThroughWorkspaceAlias() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = root.appendingPathComponent("work/output")
        let alias = root.appendingPathComponent("alias")
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createSymbolicLink(at: alias, withDestinationURL: output.deletingLastPathComponent())
        let names = ["b/10.png", "b/2.PNG", "a/2.PNG", "文/3.jpg", ".hidden/1.jpg", "a/.skip.png", "notes.txt"]
        let files = try names.map { name in
            let file = output.appendingPathComponent(name)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
            return file.resolvingSymlinksInPath()
        }
        let actual = try ArchiveOutputPolicy.validatedImages(files, in: alias.appendingPathComponent("output"),
                                                             cancellation: ArchiveCancellationToken())
        XCTAssertEqual(actual, Array(files.prefix(4)))
        let enumerator = try XCTUnwrap(manager.enumerator(at: output, includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles]))
        let visible = enumerator.compactMap { element -> URL? in
            guard let url = element as? URL, ["jpg", "png"].contains(url.pathExtension.lowercased()) else { return nil }
            return url.resolvingSymlinksInPath()
        }
        for criterion in SortCriterion.allCases {
            for order in SortOrder.allCases {
                XCTAssertEqual(ImageFileSorter.sort(actual, criterion: criterion, order: order),
                               ImageFileSorter.sort(visible, criterion: criterion, order: order))
            }
        }
    }

    func testReturnedFilesRejectOtherRootsDirectoriesAndSymlinks() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = root.appendingPathComponent("pages")
        let folder = output.appendingPathComponent("folder.jpg")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let outside = root.appendingPathComponent("pages-other.png")
        let image = folder.appendingPathComponent("image.png")
        for url in [outside, image] { try Data([1]).write(to: url) }
        let link = output.appendingPathComponent("link.png")
        let parent = output.appendingPathComponent("linked")
        try manager.createSymbolicLink(at: link, withDestinationURL: image)
        try manager.createSymbolicLink(at: parent, withDestinationURL: folder)
        for url in [outside, folder, link, parent.appendingPathComponent("image.png")] {
            XCTAssertThrowsError(try ArchiveOutputPolicy.validatedImages([url], in: output,
                                                                        cancellation: ArchiveCancellationToken())) {
                guard case ArchiveImportError.unsafeOutput = $0 else { return XCTFail("\($0)") }
            }
        }
    }
}
