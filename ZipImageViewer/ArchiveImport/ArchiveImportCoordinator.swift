import Foundation

/// Owns copied archives, native work and password attempts; completed caches live in the shared store.
/// Only this main-actor owner publishes output; blocking file and decoder work runs on `worker`.
@MainActor
final class ArchiveImportCoordinator {
    enum State {
        case idle, preparingSource, copying(Double?), opening, extracting(Double?)
        case compressing(Double?), preparingPreviews(Double?), finalizing, committing
        case awaitingPassword(ArchiveImportError)
        case cancelling
        case completed([URL])
        case failed(Error)
    }

    struct SourceAccess {
        var start: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
        var stop: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
        // Invoked within the coordinator's single coordinated read transaction.
        var copy: (URL, URL, ArchiveSourceCopier, ArchiveCancellationToken, (Double) -> Void) throws -> Void = {
            source, destination, copier, token, progress in
            try copier.copy(source, to: destination, cancellation: token, progress: progress)
        }
    }

    private final class Operation {
        let directory: URL
        let archive: URL
        let source: URL
        let compressExtractedImages: Bool
        let cancellation = ArchiveCancellationToken()
        var signature: String?
        var attemptID: UUID?
        var cancelled = false

        init(root: URL, source: URL, compressExtractedImages: Bool) {
            self.source = source
            self.compressExtractedImages = compressExtractedImages
            directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            archive = directory.appendingPathComponent("archive").appendingPathExtension(source.pathExtension)
        }
    }

    private enum CopyResult {
        case copied(String)
        case cached(ArchiveReaderSession)
    }

    private let rootDirectory: URL
    private let extractor: ArchiveExtracting
    private let sourceAccess: SourceAccess
    private let imageProcessor: any ExtractedImagePreparing
    private let worker = DispatchQueue(label: "ZipImageViewer.archive-import", qos: .userInitiated)
    private var operation: Operation?
    private var operationTask: Task<Void, Never>?
    private let cacheStore: ArchiveCacheStore
    private let usesProductionWorkspace: Bool
    private var preparedSession: ArchiveReaderSession?
    private var clearingCache = false
    private(set) var state: State = .idle
    var onStateChange: ((State) -> Void)?
    var isBusy: Bool { operation != nil || clearingCache }

    init(
        rootDirectory: URL? = nil,
        extractor: ArchiveExtracting = SevenZipExtractor(),
        sourceAccess: SourceAccess = SourceAccess(),
        cacheStore: ArchiveCacheStore? = nil,
        imageProcessor: any ExtractedImagePreparing = ExtractedImageProcessor()
    ) {
        self.rootDirectory = rootDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ZipImageViewer7zImports", isDirectory: true)
        self.usesProductionWorkspace = rootDirectory == nil
        self.extractor = extractor
        self.sourceAccess = sourceAccess
        self.imageProcessor = imageProcessor
        if let cacheStore {
            self.cacheStore = cacheStore
        } else if let rootDirectory {
            self.cacheStore = ArchiveCacheStore(
                cacheDirectory: rootDirectory.appendingPathComponent("retained", isDirectory: true),
                supportDirectory: rootDirectory.appendingPathComponent("catalog", isDirectory: true))
        } else {
            self.cacheStore = .shared
        }
    }

    /// Transfers the pending lease to the viewer without changing the legacy state API.
    func takePreparedSession() -> ArchiveReaderSession? {
        defer { preparedSession = nil }
        return preparedSession
    }

    func beginImport(from source: URL, compressExtractedImages: Bool? = nil) async {
        guard !isBusy, !Task.isCancelled else { return }
        preparedSession?.release()
        preparedSession = nil
        let current = Operation(root: rootDirectory, source: source,
                                compressExtractedImages: compressExtractedImages ?? cacheStore.preferences.compressExtractedImages)
        operation = current
        let task = Task { await self.copyAndExtract(source: source, operation: current) }
        operationTask = task
        setState(.preparingSource)
        await waitForOperation(task, operation: current)
    }

    /// An empty password is a submitted value; cancellation is represented by `cancel()`.
    func submitPassword(_ password: String) async {
        guard let current = operation, !current.cancelled,
              case .awaitingPassword = state else { return }
        // Change state before yielding so a second submission cannot start another decoder.
        let task = Task { await self.extract(operation: current, password: password) }
        operationTask = task
        setState(.opening)
        await waitForOperation(task, operation: current)
    }

    private func waitForOperation(_ task: Task<Void, Never>, operation current: Operation) async {
        await withTaskCancellationHandler {
            await task.value
            if Task.isCancelled, operation === current { await cancel() }
        } onCancel: {
            // This handler can execute on any thread, so touch only the thread-safe token here.
            current.cancellation.cancel()
            Task { @MainActor [weak self] in
                guard let self, self.operation === current else { return }
                await self.cancel()
            }
        }
    }

    /// Stop accepting commands immediately. All callers wait for the same
    /// cleanup, which cannot remove files until native work returns.
    @discardableResult
    func requestCancellation() -> Task<Void, Never>? {
        guard let current = operation else { return nil }
        guard !current.cancelled else { return operationTask }
        current.cancellation.cancel()
        guard current.cancellation.isCancelled else { return operationTask } // Already committing.
        current.cancelled = true
        current.attemptID = nil
        let runningTask = operationTask
        let cleanup = Task {
            await runningTask?.value
            guard operation === current else { return }
            await remove(current.directory)
            operation = nil
            operationTask = nil
            setState(.idle)
        }
        operationTask = cleanup
        setState(.cancelling)
        return cleanup
    }

    func cancel() async {
        await requestCancellation()?.value
    }

    func clearCache() async throws {
        guard !clearingCache else { return }
        clearingCache = true
        defer { clearingCache = false }
        await cancel()
        preparedSession?.release()
        preparedSession = nil
        let store = cacheStore
        let result: Result<Void, Error> = await onWorker { try store.clear() }
        setState(.idle)
        try result.get()
    }

    private func copyAndExtract(source: URL, operation current: Operation) async {
        guard isCurrent(current) else { return }
        let copyID = UUID()
        current.attemptID = copyID
        let report: (Double?) -> Void = { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.isCurrent(current), current.attemptID == copyID else { return }
                self.setState(.copying(fraction))
            }
        }
        let store = cacheStore
        let access = sourceAccess
        let prepareWorkspace = usesProductionWorkspace
        let result: Result<CopyResult, Error> = await onWorker {
            if prepareWorkspace { ArchiveImportWorkspace.prepare() }
            let scoped = access.start(source)
            defer { if scoped { access.stop(source) } }
            try current.cancellation.checkCancellation()
            var coordinationError: NSError?
            var prepared: Result<CopyResult, Error>?
            NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readableURL in
                prepared = Result {
                    let size = try readableURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    let signature = try ArchiveIdentity.signature(for: readableURL, identityURL: source,
                                                                 cancellation: current.cancellation.checkCancellation)
                    if let session = try store.acquire(signature: signature) {
                        return .cached(session)
                    }
                    try FileManager.default.createDirectory(at: current.directory, withIntermediateDirectories: true)
                    // 7z limits apply to extracted pages, not the compressed source.
                    let copier = ArchiveSourceCopier(maximumBytes: nil, expectedSize: size.flatMap { UInt64(exactly: $0) })
                    report(copier.expectedSize == nil ? nil : 0)
                    try access.copy(readableURL, current.archive, copier, current.cancellation) { report($0) }
                    try current.cancellation.checkCancellation()
                    return .copied(signature)
                }
            }
            if let coordinationError { throw coordinationError }
            guard let prepared else { throw ArchiveImportError.storageFailure }
            return try prepared.get()
        }
        current.attemptID = nil
        guard isCurrent(current) else { return }
        switch result {
        case .success(.cached(let session)):
            preparedSession = session
            operation = nil
            operationTask = nil
            setState(.completed(session.imageURLs))
        case .success(.copied(let signature)):
            current.signature = signature
            await extract(operation: current, password: nil)
        case .failure(let error):
            await fail(error, operation: current)
        }
    }

    private func extract(operation current: Operation, password: String?) async {
        guard isCurrent(current) else { return }
        let attemptID = UUID()
        current.attemptID = attemptID
        let output = current.directory.appendingPathComponent(attemptID.uuidString, isDirectory: true)
        let decoder = extractor
        setState(.opening)
        let result: Result<[URL], Error> = await onWorker { [weak self] in
            try current.cancellation.checkCancellation()
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let images = try decoder.extract(
                archiveURL: current.archive, destinationURL: output, password: password,
                cancellation: current.cancellation
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrent(current), current.attemptID == attemptID else { return }
                    self.publish(progress)
                }
            }
            try current.cancellation.checkCancellation()
            let validated = try ArchiveOutputPolicy.validatedImages(images, in: output, cancellation: current.cancellation)
            guard !validated.isEmpty else { throw ArchiveImportError.noSupportedImages }
            return validated
        }
        current.attemptID = nil
        guard isCurrent(current) else { return }
        switch result {
        case .success(let images):
            let preparationID = UUID()
            current.attemptID = preparationID
            setState(current.compressExtractedImages ? .compressing(0) : .preparingPreviews(0))
            let processor = imageProcessor
            let preparation: Result<[ArchivePreparedPage], Error> = await onWorker { [weak self] in
                try processor.prepare(images: images, imageRoot: output,
                                      compress: current.compressExtractedImages,
                                      cancellation: current.cancellation.checkCancellation) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrent(current), current.attemptID == preparationID else { return }
                        self.setState(current.compressExtractedImages ? .compressing(fraction) : .preparingPreviews(fraction))
                    }
                }
            }
            current.attemptID = nil
            guard isCurrent(current) else { return }
            let pages: [ArchivePreparedPage]
            switch preparation {
            case .success(let prepared): pages = prepared
            case .failure(let error):
                // Post-extraction errors must never be presented as password failures.
                await fail(error, operation: current)
                return
            }
            setState(.finalizing)
            guard let signature = current.signature else {
                await fail(ArchiveImportError.storageFailure, operation: current)
                return
            }
            let store = cacheStore
            let publication: Result<ArchiveReaderSession, Error> = await onWorker {
                try current.cancellation.checkCancellation()
                return try store.publish(preparedPages: pages, imageRoot: output,
                                         displayName: current.source.lastPathComponent,
                                         sourceIdentity: current.source.standardizedFileURL.path,
                                         signature: signature, format: current.source.pathExtension.lowercased(),
                                         willCommit: {
                                             try current.cancellation.beginCommit()
                                             Task { @MainActor in
                                                 guard self.operation === current else { return }
                                                 self.setState(.committing)
                                             }
                                         }, cancellation: current.cancellation.checkCancellation)
            }
            guard operation === current else {
                if case .success(let session) = publication { session.release() }
                return
            }
            switch publication {
            case .success(let session):
                // Durable publication is the cancellation cutoff. It may already
                // have replaced an older snapshot, so a later cancellation cannot
                // turn the committed import into an apparent failure or idle state.
                await remove(current.directory)
                preparedSession = session
                operation = nil
                operationTask = nil
                setState(.completed(session.imageURLs))
            case .failure(let error):
                guard isCurrent(current) else { return }
                await fail(error, operation: current)
            }
        case .failure(let error):
            await remove(output)
            guard isCurrent(current) else { return }
            if let failure = error as? ArchiveImportError, Self.canRequestPassword(failure) {
                operationTask = nil
                setState(.awaitingPassword(failure))
            } else {
                await fail(error, operation: current)
            }
        }
    }

    private func fail(_ error: Error, operation current: Operation) async {
        await remove(current.directory)
        guard isCurrent(current) else { return }
        operation = nil
        operationTask = nil
        if (error as? ArchiveImportError) == .cancelled { setState(.idle) }
        else { setState(.failed(error)) }
    }

    private func isCurrent(_ current: Operation) -> Bool {
        operation === current && !current.cancelled && !current.cancellation.isCancelled
    }

    private func setState(_ newState: State) {
        state = newState
        onStateChange?(newState)
    }

    private func publish(_ progress: ArchiveImportProgress) {
        switch progress.stage {
        case .copying: setState(.copying(progress.fractionCompleted))
        case .opening: setState(.opening)
        case .extracting: setState(.extracting(progress.fractionCompleted))
        case .finalizing: setState(.finalizing)
        }
    }

    private nonisolated static func canRequestPassword(_ error: ArchiveImportError) -> Bool {
        switch error {
        case .passwordRequired, .openFailed, .passwordOrDamagedArchive: return true
        default: return false
        }
    }

    private func remove(_ url: URL) async {
        let _: Result<Void, Error> = await onWorker {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    private func onWorker<T>(_ body: @escaping () throws -> T) async -> Result<T, Error> {
        await withCheckedContinuation { continuation in
            worker.async { continuation.resume(returning: Result(catching: body)) }
        }
    }
}
