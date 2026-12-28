//
//  Document.swift
//  Markwright
//
//  One open document: its text, file, auto-save, untitled draft and version history.
//  Shared by the Mac and the iPad.
//

import SwiftUI
import CryptoKit

struct DocumentVersion: Identifiable, Hashable {
    let url: URL
    let date: Date
    var id: URL { url }
    var label: String { date.formatted(date: .abbreviated, time: .shortened) }
}

@MainActor
@Observable
final class Document: Identifiable {
    let id: UUID
    var text: String
    private(set) var lastSavedText: String
    /// What the document contained when it was opened this session ("Revert to Last Opened").
    private(set) var openedText: String
    private(set) var fileURL: URL? {
        didSet { if isWatching, fileURL != oldValue { registerPresenter() } }
    }
    private(set) var bookmarkData: Data?
    private(set) var hasUnsavedChanges = false
    private(set) var versions: [DocumentVersion] = []
    /// How the file is encoded on disk (BOM, line endings); restored on every save.
    var fileFormat = TextFileFormat()
    /// Text the window showing this document should select and flash once its editor is up
    /// (set when a sheet is opened from a library search).
    var pendingJump: JumpRequest? = nil

    struct JumpRequest: Equatable {
        let id = UUID()
        let text: String
    }

    @ObservationIgnored private var autosaveTask: Task<Void, Never>? = nil
    @ObservationIgnored var onFileChange: (() -> Void)? = nil
    /// The file got a new name or place without the owner asking (its first line changed, or another
    /// device or app moved it). The owner updates everything that refers to it, this document included.
    @ObservationIgnored var onMoved: ((_ old: URL, _ new: URL) -> Void)? = nil
    /// The file was named after its first line on this device, and its pictures haven't followed yet
    /// (iPhone and iPad: they do once the person leaves the sheet, since that changes its links).
    @ObservationIgnored var hasNewNameForPictures = false
    /// The first line the file was last named for.
    @ObservationIgnored private var namedFor: String?
    /// Both this copy and the file on disk changed. Called with the other text, already kept in history.
    @ObservationIgnored var onExternalConflict: ((Document, String) -> Void)? = nil
    /// The other text waiting for the person's choice. It stays until they choose, so a sheet that
    /// wasn't on screen when it arrived asks when it next is.
    private(set) var conflictText: String? = nil
    /// The other text already kept and reported, so one conflict is raised once.
    @ObservationIgnored private var reportedOtherText: String? = nil
    /// The file's date when last read or written, to make the periodic check cheap.
    @ObservationIgnored private var lastSeenFileDate: Date? = nil

    static let autosaveDelay: Duration = .seconds(1.5)
    /// Minimum spacing between automatic version snapshots.
    static let versionInterval: TimeInterval = 5 * 60
    static let maxVersions = 50

    init(id: UUID = UUID(), text: String = "", fileURL: URL? = nil, bookmarkData: Data? = nil) {
        self.id = id
        self.text = text
        self.fileURL = fileURL
        self.bookmarkData = bookmarkData
        self.lastSavedText = fileURL == nil ? "" : text
        self.openedText = text
        self.hasUnsavedChanges = text != lastSavedText
        if fileURL != nil {
            namedFor = AutomaticName.title(of: text)
            reloadVersions()
        }
    }

    var isUntitled: Bool { fileURL == nil }
    /// The file's name without its extension; before there is a file, what its first line suggests.
    var name: String { fileURL?.deletingPathExtension().lastPathComponent ?? AutomaticName.name(for: text) }
    var title: String { fileURL?.lastPathComponent ?? name }

    /// Key for per-document settings such as writing goals.
    var goalKey: String { fileURL.map(Self.stablePath) ?? "untitled:\(id.uuidString)" }

    /// A file's path for use as a storage key. `standardizedFileURL` only drops "/private" from a file
    /// that exists, so on its own it gives a different answer once a file has been moved away.
    static func stablePath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }

    /// Keywords stored as `tags` in the document's front matter.
    var keywords: [String] { FrontMatter.keywords(in: text) }

    func setKeywords(_ keywords: [String]) {
        text = FrontMatter.settingKeywords(keywords, in: text)
        textDidChange()
    }

    /// The file was renamed or moved on disk (e.g. from the library sidebar).
    func fileMoved(to url: URL) {
        let oldKey = goalKey
        if let old = fileURL { Self.moveVersions(from: old, to: url) }
        fileURL = url
        bookmarkData = FileBookmark.make(url)
        GoalStore.shared.rename(from: oldKey, to: goalKey)
        reloadVersions()
        onFileChange?()
    }
    var windowTitle: String { hasUnsavedChanges ? "\(title) — Edited" : title }

    // MARK: - Opening

    /// Opens a file chosen by the user (open panel, Finder, drag).
    static func open(url: URL) throws -> Document {
        let (content, format) = try TextFileIO.read(url)
        return opened(url: url, content: content, format: format)
    }

    /// A document for a file already read (on the iPad off the main thread, since the read may
    /// have to wait for iCloud to download it).
    static func opened(url: URL, content: String, format: TextFileFormat) -> Document {
        let bookmark = FileBookmark.make(url)
        let document = Document(text: content, fileURL: url, bookmarkData: bookmark)
        document.fileFormat = format
        document.lastSeenFileDate = Self.fileDate(of: url)
        document.snapshot(content)
        return document
    }

    /// Re-opens a file from a session bookmark. Returns nil if it is gone or inaccessible.
    static func restore(bookmark: Data) -> Document? {
        do {
            var isStale = false
            let url = try FileBookmark.resolve(bookmark, isStale: &isStale)
            if url.path.contains("/.Trash/") || !FileManager.default.fileExists(atPath: url.path) { return nil }
            guard url.startAccessingSecurityScopedResource() else { return nil }
            defer { url.stopAccessingSecurityScopedResource() }
            let (content, format) = try TextFileIO.read(url)
            var data = bookmark
            if isStale, let fresh = FileBookmark.make(url) {
                data = fresh
            }
            let document = Document(text: content, fileURL: url, bookmarkData: data)
            document.fileFormat = format
            document.lastSeenFileDate = Self.fileDate(of: url)
            document.snapshot(content)
            return document
        } catch {
            return nil
        }
    }

    // MARK: - Editing & auto-save

    func textDidChange() {
        hasUnsavedChanges = text != lastSavedText
        scheduleAutosave()
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        guard hasUnsavedChanges else { return }
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: Document.autosaveDelay)
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    /// Saves, and gives an automatically named sheet the name its first line now asks for. For the
    /// quiet moments: a pause in typing, leaving the sheet or the app. Its file can move, so code
    /// about to use the file's URL calls `autosaveNow()` instead.
    @discardableResult
    func settle() -> Bool {
        guard autosaveNow() else { return false }
        followFirstLine()
        return true
    }

    private func followFirstLine() {
        guard let old = fileURL else { return }
        let title = AutomaticName.title(of: text)
        guard title != namedFor else { return }
        // With a newer or a second text around, this first line may not be the one that stays.
        if conflictText != nil { return }
        if let state = cloud.state(old), !state.isCurrent || state.hasConflicts { return }
        namedFor = title
        // Links to a sheet are by name, so one that is linked to keeps its name.
        guard AutomaticName.isAutomatic(old), LibraryModel.shared.backlinks(to: old).isEmpty else { return }
        let new = AutomaticName.freeURL(named: AutomaticName.name(for: text), in: old.deletingLastPathComponent(),
                                        extension: old.pathExtension, current: old)
        guard new.lastPathComponent != old.lastPathComponent else { return }
        do {
            try TextFileIO.move(old, to: new, presenter: presenter)
        } catch {
            Diagnostics.log("naming: \(old.lastPathComponent) not renamed: \(error.localizedDescription)")
            return
        }
        AutomaticName.mark(new)
        Diagnostics.log("naming: \(old.lastPathComponent) is now \(new.lastPathComponent)")
        moved(from: old, to: new)
        hasNewNameForPictures = true
        if LibraryModel.shared.contains(new) { LibraryModel.shared.scheduleRefresh() }
    }

    private func moved(from old: URL, to new: URL) {
        if let onMoved { onMoved(old, new) } else { fileMoved(to: new) }
    }

    /// Another device or app renamed or moved the file: this stays the same document.
    private func followMove(to url: URL) {
        guard let old = fileURL, old.resolvingSymlinksInPath().path != url.resolvingSymlinksInPath().path,
              !url.path.contains("/.Trash/"), FileManager.default.fileExists(atPath: url.path) else { return }
        Diagnostics.log("sync: \(old.lastPathComponent) was moved to \(url.lastPathComponent)")
        moved(from: old, to: url)
    }

    /// Persists pending changes without UI: to the file, or to a recovery draft when untitled.
    /// Returns false only when a titled document could not be written.
    @discardableResult
    func autosaveNow() -> Bool {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard hasUnsavedChanges else { return true }
        return isUntitled ? writeDraft() : save()
    }

    /// Writes to the document's own file. Returns false when untitled or the write fails.
    @discardableResult
    func save() -> Bool {
        guard let bookmarkData else { return false }
        do {
            var isStale = false
            let url = try FileBookmark.resolve(bookmarkData, isStale: &isStale)
            #if os(macOS)
            guard url.startAccessingSecurityScopedResource() else { return false }
            defer { url.stopAccessingSecurityScopedResource() }
            #else
            // A sheet inside the library folder is reached through the folder's access.
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            #endif
            if isStale, let fresh = FileBookmark.make(url) {
                self.bookmarkData = fresh
            }
            // The bookmark follows a file renamed behind our back; its history and goal go with it.
            followMove(to: url)
            snapshotBeforeOverwrite()
            // Never overwrite what another device or app wrote without keeping it first.
            var overwritten: String? = nil
            if let onDisk = try? TextFileIO.read(url, presenter: presenter).text, onDisk != lastSavedText, onDisk != text {
                snapshot(onDisk)
                if onDisk != reportedOtherText { overwritten = onDisk }
            }
            try TextFileIO.write(fileFormat.encode(text), to: url, presenter: presenter)
            // Saving replaced the file, and a bookmark of the old one can't find it under another name.
            if let fresh = FileBookmark.make(url) { self.bookmarkData = fresh }
            lastSavedText = text
            fileURL = url
            hasUnsavedChanges = false
            reportedOtherText = nil
            lastSaveDate = now()
            if unsentSince == nil { unsentSince = lastSaveDate }
            lastSeenFileDate = Self.fileDate(of: url)
            Diagnostics.log("sync: saved \(url.lastPathComponent)")
            if LibraryModel.shared.contains(url) { LibraryModel.shared.scheduleRefresh() }
            if let overwritten { report(overwritten) }
            return true
        } catch {
            print("Save failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Save As: writes to a new location and adopts it as the document's file.
    func write(to url: URL) throws {
        try fileFormat.encode(text).write(to: url, options: .atomic)
        let oldKey = goalKey
        if fileURL == nil { openedText = text }   // a new file's baseline is what was first saved
        fileURL = url
        GoalStore.shared.rename(from: oldKey, to: goalKey)
        bookmarkData = FileBookmark.make(url)
        lastSavedText = text
        hasUnsavedChanges = false
        removeDraft()
        reloadVersions()
        snapshot(text)
        onFileChange?()
    }

    // MARK: - Changes made elsewhere

    enum ExternalChange: Equatable {
        case none
        /// The file changed and nothing was edited here, so this copy now shows the new text.
        case reloaded
        /// Both changed. The other text is in version history and the owner has been told.
        case conflict
    }

    private static func fileDate(of url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// The iCloud calls; tests replace them.
    @ObservationIgnored var cloud = CloudAccess.live
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored private var presenter: CloudPresenter? = nil
    @ObservationIgnored private var isWatching = false
    /// Conflict copies whose text has been kept here, waiting for the person's choice.
    @ObservationIgnored private var openConflicts: [CloudConflict] = []
    /// The first save iCloud hasn't confirmed yet, and the latest one.
    @ObservationIgnored private var unsentSince: Date? = nil
    @ObservationIgnored private var lastSaveDate: Date = .distantPast
    @ObservationIgnored private var loggedUploadState: CloudFileState? = nil
    /// The last save is only on this device, well after it should have reached iCloud.
    private(set) var isUploadLate = false

    /// iCloud takes a moment to notice a save; until then it still calls the file uploaded.
    static let uploadGrace: TimeInterval = 3
    static let uploadLateAfter: TimeInterval = 30

    /// Has the system pass on changes to the file, for as long as the document is open in front.
    func startWatching() {
        isWatching = true
        registerPresenter()
    }

    /// Apps must not stay registered in the background.
    func stopWatching() {
        isWatching = false
        presenter?.stop()
        presenter = nil
    }

    private func registerPresenter() {
        presenter?.stop()
        presenter = nil
        guard isWatching, let fileURL else { return }
        var url = fileURL
        var stale = false
        if let bookmarkData, let resolved = try? FileBookmark.resolve(bookmarkData, isStale: &stale) { url = resolved }
        presenter = CloudPresenter(url: url, onMove: { [weak self] moved in
            Task { @MainActor [weak self] in self?.followMove(to: moved) }
        }, onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.checkForExternalChange() }
        })
    }

    /// When this device last asked iCloud for a newer version, so a slow download isn't asked for
    /// again every few seconds.
    @ObservationIgnored private var lastDownloadRequest: Date? = nil

    /// Asks iCloud for the newest version of a file it says is out of date here. The system
    /// updates files on its own schedule, which on an iPhone or iPad can be minutes; asking makes
    /// it fetch now, and the next check sees the new date.
    private func requestNewerVersion(_ url: URL) {
        if let last = lastDownloadRequest, Date().timeIntervalSince(last) < 30 { return }
        lastDownloadRequest = Date()
        do {
            try cloud.requestDownload(url)
            Diagnostics.log("sync: asked iCloud for newer \(url.lastPathComponent)")
        } catch {
            Diagnostics.log("sync: download request for \(url.lastPathComponent) failed: \(error.localizedDescription)")
        }
    }

    /// Follows a save until iCloud has it, and notes when it is taking too long.
    private func followUpload(_ url: URL, _ state: CloudFileState) {
        if unsentSince == nil, !state.isUploaded { unsentSince = now() }
        guard let since = unsentSince else { return }
        let waited = now().timeIntervalSince(since)
        if state.isUploaded {
            guard now().timeIntervalSince(lastSaveDate) >= Self.uploadGrace else { return }
            Diagnostics.log("sync: uploaded \(url.lastPathComponent), seen \(Int(waited)) s after the first unsent save")
            unsentSince = nil
            loggedUploadState = nil
            if isUploadLate { isUploadLate = false }
        } else if waited >= Self.uploadLateAfter {
            if !isUploadLate { isUploadLate = true }
            if loggedUploadState != state {
                loggedUploadState = state
                Diagnostics.log("sync: \(url.lastPathComponent) not uploaded after \(Int(waited)) s (uploading \(state.isUploading), current \(state.isCurrent), conflicts \(state.hasConflicts), error \(state.uploadError ?? "none"))")
            }
        }
    }

    /// iCloud kept two versions: keep the other text in history and ask which to use.
    private func checkForConflictCopies(_ url: URL) -> ExternalChange {
        guard openConflicts.isEmpty else { return .none }
        guard let conflicts = cloud.conflicts(url) else {
            Diagnostics.log("sync: conflict copies of \(url.lastPathComponent) can't be read yet")
            return .none
        }
        guard !conflicts.isEmpty else { return .none }
        for conflict in conflicts.reversed() { snapshot(conflict.text) }
        guard let other = conflicts.first(where: { $0.text != text }) else {
            conflicts.forEach { $0.resolve() }
            Diagnostics.log("sync: conflict in \(url.lastPathComponent) settled, both the same")
            return .none
        }
        openConflicts = conflicts
        reportedOtherText = other.text
        Diagnostics.log("sync: iCloud kept \(conflicts.count) other version(s) of \(url.lastPathComponent)")
        report(other.text)
        return .conflict
    }

    private func report(_ other: String) {
        conflictText = other
        onExternalConflict?(self, other)
    }

    private func settleConflicts() {
        conflictText = nil
        guard !openConflicts.isEmpty, let fileURL else { return }
        let accessing = fileURL.startAccessingSecurityScopedResource()
        defer { if accessing { fileURL.stopAccessingSecurityScopedResource() } }
        openConflicts.forEach { $0.resolve() }
        openConflicts = []
        Diagnostics.log("sync: conflict in \(fileURL.lastPathComponent) settled")
    }

    /// Looks for changes made to the file by another device or app, such as the iPad through iCloud Drive.
    @discardableResult
    func checkForExternalChange() -> ExternalChange {
        guard let fileURL else { return .none }
        var url = fileURL
        var stale = false
        if let bookmarkData,
           let resolved = try? FileBookmark.resolve(bookmarkData, isStale: &stale) {
            url = resolved
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        followMove(to: url)

        let state = cloud.state(url)
        if let state {
            if !state.isCurrent { requestNewerVersion(url) }
            followUpload(url, state)
        }
        let change = readChange(url)
        if change != .conflict, state?.hasConflicts == true, checkForConflictCopies(url) == .conflict { return .conflict }
        return change
    }

    /// Compares the file on this device with what was last read or written.
    private func readChange(_ url: URL) -> ExternalChange {
        let date = Self.fileDate(of: url)
        guard date != lastSeenFileDate else { return .none }
        guard let (onDisk, format) = try? TextFileIO.read(url, presenter: presenter) else { return .none }
        lastSeenFileDate = date
        if onDisk == lastSavedText || onDisk == reportedOtherText { return .none }
        let modified = date.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
        if onDisk == text {
            // Both sides arrived at the same text.
            lastSavedText = onDisk
            hasUnsavedChanges = false
            return .none
        }
        if hasUnsavedChanges {
            snapshot(onDisk)
            reportedOtherText = onDisk
            report(onDisk)
            Diagnostics.log("sync: conflict in \(url.lastPathComponent), file modified \(modified)")
            return .conflict
        }
        snapshot(lastSavedText)
        text = onDisk
        lastSavedText = onDisk
        namedFor = AutomaticName.title(of: onDisk)
        fileFormat = format
        Diagnostics.log("sync: reloaded \(url.lastPathComponent), file modified \(modified)")
        return .reloaded
    }

    /// Resolves a conflict in favour of the other text. What was here stays in version history.
    func useOtherVersion(_ other: String) {
        snapshot(text)
        text = other
        textDidChange()
        autosaveNow()
        settleConflicts()
    }

    /// Resolves a conflict in favour of this copy. The other text is already in version history.
    func keepThisVersion() {
        autosaveNow()
        settleConflicts()
    }

    // MARK: - Untitled drafts

    static var draftsFolder: URL {
        let folder = SupportFolder.url.appending(path: "Drafts", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func draftURL(for id: UUID) -> URL {
        draftsFolder.appending(path: "\(id.uuidString).md")
    }

    static func loadDraft(id: UUID) -> String? {
        try? String(contentsOf: draftURL(for: id), encoding: .utf8)
    }

    private func writeDraft() -> Bool {
        do {
            try text.write(to: Self.draftURL(for: id), atomically: true, encoding: .utf8)
            return true
        } catch {
            print("Could not save draft: \(error.localizedDescription)")
            return false
        }
    }

    func removeDraft() {
        try? FileManager.default.removeItem(at: Self.draftURL(for: id))
    }

    // MARK: - Versions

    private static func versionsFolder(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(stablePath(url).utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined().prefix(24)
        return SupportFolder.url
            .appending(path: "Versions", directoryHint: .isDirectory)
            .appending(path: String(key), directoryHint: .isDirectory)
    }

    private var versionsFolder: URL? {
        fileURL.map { Self.versionsFolder(for: $0) }
    }

    /// Versions are stored by the file's path, so they have to move when the file does.
    static func moveVersions(from old: URL, to new: URL) {
        let source = versionsFolder(for: old)
        let target = versionsFolder(for: new)
        let fm = FileManager.default
        guard source != target, let items = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) else { return }
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        for item in items {
            try? fm.moveItem(at: item, to: target.appending(path: item.lastPathComponent))
        }
        try? fm.removeItem(at: source)
    }

    private func reloadVersions() {
        guard let folder = versionsFolder,
              let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            versions = []
            return
        }
        versions = urls.compactMap { url -> DocumentVersion? in
            guard url.pathExtension == "md" else { return nil }
            let name = url.deletingPathExtension().lastPathComponent
            guard let millis = Double(name) else { return nil }
            return DocumentVersion(url: url, date: Date(timeIntervalSince1970: millis / 1000))
        }
        .sorted { $0.date > $1.date }
    }

    /// Keeps the content that is about to be overwritten on disk, at most every few minutes.
    private func snapshotBeforeOverwrite() {
        guard let latest = versions.first else {
            snapshot(lastSavedText)
            return
        }
        if Date().timeIntervalSince(latest.date) >= Self.versionInterval {
            snapshot(lastSavedText)
        }
    }

    /// Stores `content` as a new version unless it matches the newest one.
    private func snapshot(_ content: String) {
        guard let folder = versionsFolder else { return }
        if let latest = versions.first, (try? String(contentsOf: latest.url, encoding: .utf8)) == content { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Named by the millisecond; two in the same one must not overwrite each other.
            var millis = Int(Date().timeIntervalSince1970 * 1000)
            while FileManager.default.fileExists(atPath: folder.appending(path: "\(millis).md").path) { millis += 1 }
            try content.write(to: folder.appending(path: "\(millis).md"), atomically: true, encoding: .utf8)
        } catch {
            print("Could not write version: \(error.localizedDescription)")
        }
        reloadVersions()
        for old in versions.dropFirst(Self.maxVersions) {
            try? FileManager.default.removeItem(at: old.url)
        }
        if versions.count > Self.maxVersions { reloadVersions() }
    }

    /// Explicit "Save a Version": snapshots the current text.
    func saveVersion() {
        snapshot(text)
    }

    func revert(to version: DocumentVersion) {
        guard let content = try? String(contentsOf: version.url, encoding: .utf8) else { return }
        snapshot(text)   // keep what we are leaving, so the revert itself can be undone
        text = content
        textDidChange()
    }

    func revertToOpened() {
        snapshot(text)
        text = openedText
        textDidChange()
    }
}
