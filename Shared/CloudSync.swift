//
//  CloudSync.swift
//  Markwright
//
//  What iCloud Drive says about an open file, and the registration that makes the system pass on
//  changes to it. Shared by the Mac and the iPad.
//

import Foundation

/// What this device knows about a file's place in iCloud.
nonisolated struct CloudFileState: Equatable, Sendable {
    /// The copy here is the newest this device has heard of.
    var isCurrent = true
    var isUploaded = true
    var isUploading = false
    /// Two devices saved different text and iCloud kept both.
    var hasConflicts = false
    var uploadError: String? = nil

    /// Nil for a file that isn't in iCloud.
    static func read(_ url: URL) -> CloudFileState? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey, .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemUploadingErrorKey
        ]), values.isUbiquitousItem == true else { return nil }
        return CloudFileState(
            isCurrent: values.ubiquitousItemDownloadingStatus.map { $0 == .current } ?? true,
            isUploaded: values.ubiquitousItemIsUploaded ?? true,
            isUploading: values.ubiquitousItemIsUploading ?? false,
            hasConflicts: values.ubiquitousItemHasUnresolvedConflicts ?? false,
            uploadError: values.ubiquitousItemUploadingError.map { "\($0.domain) \($0.code): \($0.localizedDescription)" })
    }
}

/// A version iCloud set aside because another device saved at the same time.
struct CloudConflict {
    let text: String
    /// Tells iCloud the conflict is settled and drops its copy.
    let resolve: () -> Void
}

/// The iCloud calls a document makes; tests replace them.
struct CloudAccess {
    var state: (URL) -> CloudFileState?
    var requestDownload: (URL) throws -> Void
    /// Newest first. Nil when one of them can't be read yet, so none is dropped unseen.
    var conflicts: (URL) -> [CloudConflict]?

    static let live = CloudAccess(
        state: { CloudFileState.read($0) },
        requestDownload: { try FileManager.default.startDownloadingUbiquitousItem(at: $0) },
        conflicts: { url in
            let versions = (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [])
                .sorted { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }
            var found: [CloudConflict] = []
            for version in versions {
                guard let text = try? TextFileIO.read(version.url).text else { return nil }
                found.append(CloudConflict(text: text) {
                    version.isResolved = true
                    do {
                        try version.remove()
                    } catch {
                        Diagnostics.log("sync: settled conflict copy of \(url.lastPathComponent) not removed: \(error.localizedDescription)")
                    }
                })
            }
            return found
        })
}

/// Registers a file or folder with the system as open in this app. Without a presenter iOS has no
/// reason to keep the file up to date while it is on screen, and nobody is told of a conflict.
/// The system keeps a presenter alive until `stop()`.
nonisolated final class CloudPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemOperationQueue: OperationQueue
    private let lock = NSLock()
    private var url: URL
    private let accessed: URL?
    private let onChange: @Sendable () -> Void
    private let onMove: (@Sendable (URL) -> Void)?

    /// `onChange`, and `onMove` with the item's new place, are called on a background queue.
    init(url: URL, onMove: (@Sendable (URL) -> Void)? = nil, onChange: @escaping @Sendable () -> Void) {
        self.url = url
        self.onMove = onMove
        self.onChange = onChange
        // The access lasts as long as the registration.
        accessed = url.startAccessingSecurityScopedResource() ? url : nil
        presentedItemOperationQueue = OperationQueue()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    func stop() {
        NSFileCoordinator.removeFilePresenter(self)
        accessed?.stopAccessingSecurityScopedResource()
    }

    var presentedItemURL: URL? { lock.withLock { url } }

    var observedPresentedItemUbiquityAttributes: Set<URLResourceKey> {
        [.ubiquitousItemIsUploadedKey, .ubiquitousItemDownloadingStatusKey,
         .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemUploadingErrorKey]
    }

    func presentedItemDidChange() { onChange() }
    func presentedItemDidChangeUbiquityAttributes(_ attributes: Set<URLResourceKey>) { onChange() }
    func presentedItemDidGain(_ version: NSFileVersion) { onChange() }
    func presentedItemDidMove(to newURL: URL) {
        lock.withLock { url = newURL }
        onMove?(newURL)
    }
    func presentedSubitemDidChange(at url: URL) { onChange() }
    func presentedSubitemDidAppear(at url: URL) { onChange() }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { onChange() }
}
