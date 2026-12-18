//
//  CloudSyncTests.swift
//  MarkwrightTests
//
//  Conflict copies, uploads that don't happen, and changes passed on by the system.
//  iCloud itself is replaced by a stand-in; the files are real.
//

import Foundation
import Testing

@MainActor
private final class FakeCloud {
    var state: CloudFileState? = CloudFileState()
    var copies: [String]? = []
    var resolved: [String] = []
    var downloads = 0

    var access: CloudAccess {
        CloudAccess(state: { _ in self.state },
                    requestDownload: { _ in self.downloads += 1 },
                    conflicts: { _ in
                        self.copies?.map { text in CloudConflict(text: text) { self.resolved.append(text) } }
                    })
    }
}

extension FileHandling {
    @Suite("iCloud")
    @MainActor
    struct Cloud {
        private func open(_ text: String, in folder: TempFolder, _ cloud: FakeCloud) throws -> Document {
            let document = try Document.open(url: folder.write(text, to: "list.md"))
            document.cloud = cloud.access
            return document
        }

        private func history(_ document: Document) -> [String] {
            document.versions.compactMap { try? String(contentsOf: $0.url, encoding: .utf8) }
        }

        @Test func aConflictCopyIsKeptAndAskedAboutOnce() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            let document = try open("from the Mac", in: folder, cloud)
            var asked: [String] = []
            document.onExternalConflict = { _, other in asked.append(other) }
            cloud.state?.hasConflicts = true
            cloud.copies = ["from the phone", "older, from the phone"]

            #expect(document.checkForExternalChange() == .conflict)
            #expect(asked == ["from the phone"])
            #expect(document.conflictText == "from the phone")
            #expect(history(document).contains("from the phone"))
            #expect(history(document).contains("older, from the phone"))
            #expect(cloud.resolved.isEmpty, "iCloud keeps its copy until there's a choice")
            #expect(document.checkForExternalChange() == .none)
            #expect(asked.count == 1)
        }

        @Test func keepingThisVersionSettlesTheConflict() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            let document = try open("mine", in: folder, cloud)
            cloud.state?.hasConflicts = true
            cloud.copies = ["theirs"]
            document.checkForExternalChange()
            document.keepThisVersion()
            #expect(cloud.resolved == ["theirs"])
            #expect(document.conflictText == nil)
            #expect(document.text == "mine")
            #expect(folder.read("list.md") == "mine")
            #expect(history(document).contains("theirs"))
        }

        @Test func usingTheOtherVersionWritesItAndKeepsMine() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            let document = try open("mine", in: folder, cloud)
            cloud.state?.hasConflicts = true
            cloud.copies = ["theirs"]
            document.checkForExternalChange()
            document.useOtherVersion(try #require(document.conflictText))
            #expect(cloud.resolved == ["theirs"])
            #expect(document.conflictText == nil)
            #expect(folder.read("list.md") == "theirs")
            #expect(history(document).contains("mine"))
        }

        @Test func anIdenticalCopyIsSettledWithoutAsking() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            let document = try open("same", in: folder, cloud)
            cloud.state?.hasConflicts = true
            cloud.copies = ["same"]
            #expect(document.checkForExternalChange() == .none)
            #expect(document.conflictText == nil)
            #expect(cloud.resolved == ["same"])
        }

        @Test func anUnreadableCopyIsNotDropped() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            let document = try open("mine", in: folder, cloud)
            cloud.state?.hasConflicts = true
            cloud.copies = nil
            #expect(document.checkForExternalChange() == .none)
            #expect(cloud.resolved.isEmpty)
            cloud.copies = ["theirs"]
            #expect(document.checkForExternalChange() == .conflict, "asked once it can be read")
        }

        @Test func aNewerVersionIsAskedForOnceInAWhile() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            let document = try open("text", in: folder, cloud)
            document.checkForExternalChange()
            #expect(cloud.downloads == 0)
            cloud.state?.isCurrent = false
            document.checkForExternalChange()
            document.checkForExternalChange()
            #expect(cloud.downloads == 1)
        }

        @Test func aLateUploadIsShownUntilItArrives() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            let document = try open("text", in: folder, cloud)
            let start = Date()
            document.now = { start }
            document.text = "edited"
            document.textDidChange()
            #expect(document.save())
            cloud.state?.isUploaded = false
            document.checkForExternalChange()
            #expect(!document.isUploadLate, "not at once")

            // Saving again while typing doesn't restart the wait.
            document.now = { start.addingTimeInterval(25) }
            document.text = "edited more"
            document.textDidChange()
            #expect(document.save())
            document.now = { start.addingTimeInterval(31) }
            document.checkForExternalChange()
            #expect(document.isUploadLate)

            cloud.state?.isUploaded = true
            document.checkForExternalChange()
            #expect(!document.isUploadLate)
        }

        @Test func aFileOutsideICloudIsNeverLate() throws {
            let folder = TempFolder(), cloud = FakeCloud()
            cloud.state = nil
            let document = try open("text", in: folder, cloud)
            let start = Date()
            document.text = "edited"
            document.textDidChange()
            #expect(document.save())
            document.now = { start.addingTimeInterval(600) }
            document.checkForExternalChange()
            #expect(!document.isUploadLate)
        }

        /// The real system registration: another writer's change arrives without any polling.
        @Test func theSystemPassesOnAnotherAppsChange() async throws {
            let folder = TempFolder(), cloud = FakeCloud()
            cloud.state = nil
            let document = try open("original", in: folder, cloud)
            document.startWatching()
            defer { document.stopWatching() }
            try await Task.sleep(for: .milliseconds(300))
            let file = try #require(document.fileURL)
            var error: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: file, options: .forReplacing, error: &error) { url in
                try? Data("from another app".utf8).write(to: url, options: .atomic)
            }
            for _ in 0..<50 where document.text != "from another app" { try await Task.sleep(for: .milliseconds(100)) }
            #expect(document.text == "from another app")
        }
    }
}
