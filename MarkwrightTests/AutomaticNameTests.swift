//
//  AutomaticNameTests.swift
//  MarkwrightTests
//
//  A new sheet is named after its first line, as in Notes, until the person names it.
//

import Foundation
import Testing

extension FileHandling {
    @Suite("Names from the first line")
    @MainActor
    struct AutomaticNames {

        // MARK: The first line

        @Test(arguments: [
            ("Groceries\nmilk", "Groceries"),
            ("\n\n   \nGroceries", "Groceries"),
            ("# Trip to **Rome**", "Trip to Rome"),
            ("First line\nsecond line of the same paragraph", "First line"),
            ("- [ ] Call *Ann*", "Call Ann"),
            ("1. Buy milk", "Buy milk"),
            ("> Quoted\n> more", "Quoted"),
            ("[Apple](https://apple.com) news", "Apple news"),
            ("See [[Other sheet|that one]]", "See that one"),
            ("#idea", "#idea"),
            ("`code` first", "code first"),
            ("```swift\n\nlet x = 1\n```", "let x = 1"),
            ("| Name | Age |\n|---|---|\n| Ann | 5 |", "Name Age"),
            ("---\ntags: [a]\n---\n\nReal title", "Real title"),
            ("<!-- note to self -->\nReal title", "Real title"),
            ("---\nReal title", "Real title"),
            ("![photo](Untitled-images/a.jpg)\n\nMushrooms", "Mushrooms"),
            ("![photo](a.jpg)\nMushrooms", "Mushrooms"),
            ("Title\n=====", "Title"),
            ("  spaced \t out  ", "spaced out"),
            ("\u{1F389}", "\u{1F389}"),
        ])
        func titleIsTheFirstLineWithText(markdown: String, title: String) {
            #expect(AutomaticName.title(of: markdown) == title)
        }

        @Test(arguments: ["", "\n\n", "# ", "#", "- ", "- [ ] ", "> ", "---", "![photo](a.jpg)", "<!-- hidden -->", "**", "---\ntags: [a]\n---\n"])
        func noTitleYet(markdown: String) {
            #expect(AutomaticName.title(of: markdown) == nil)
            #expect(AutomaticName.name(for: markdown) == "Untitled")
        }

        @Test func namesThatFilesCanHave() {
            #expect(AutomaticName.fileName("Lunch 12/27: Ann") == "Lunch 12-27- Ann")
            #expect(AutomaticName.fileName("...and then.") == "and then", "not hidden, no double dot")
            #expect(AutomaticName.fileName("Notes v1.2") == "Notes v1.2")
            #expect(AutomaticName.fileName("...") == "Untitled")
            let long = AutomaticName.fileName(String(repeating: "word ", count: 60))
            #expect(long.count <= 100 && long.hasSuffix("word"), "cut between words")
            #expect(AutomaticName.fileName(String(repeating: "x", count: 300)).count == 100)
            #expect(AutomaticName.fileName(String(repeating: "\u{65E5}", count: 300)).utf8.count <= 200)
        }

        // MARK: Following it

        private let library = LibraryModel.shared

        private func newSheet(in folder: TempFolder) throws -> Document {
            try Document.open(url: AutomaticName.newSheet(in: folder.url))
        }

        private func type(_ text: String, in document: Document) {
            document.text = text
            document.textDidChange()
            #expect(document.settle())
        }

        private func names(in folder: TempFolder) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.url.path)) ?? []).sorted()
        }

        @Test func theFileFollowsTheFirstLine() throws {
            let folder = TempFolder()
            let document = try newSheet(in: folder)
            #expect(document.title == "Untitled.md")
            type("Groceries", in: document)
            #expect(document.title == "Groceries.md")
            type("Groceries for Ann\n\nmilk", in: document)
            #expect(names(in: folder) == ["Groceries for Ann.md"], "renamed, not copied")
            #expect(folder.read("Groceries for Ann.md") == "Groceries for Ann\n\nmilk")
            type("groceries for Ann", in: document)
            #expect(names(in: folder) == ["groceries for Ann.md"], "a change of case counts")
            type("", in: document)
            #expect(names(in: folder) == ["Untitled.md"], "back to no name, as in Notes")
        }

        @Test func aPauseInTypingIsEnough() async throws {
            let folder = TempFolder()
            let document = try newSheet(in: folder)
            document.text = "Typed"
            document.textDidChange()
            #expect(await waitUntil { document.title == "Typed.md" })
        }

        @Test func aNameInUseGetsANumber() throws {
            let folder = TempFolder()
            folder.write("other", to: "groceries.md")
            folder.write("", to: ".Groceries 2.md.icloud")
            let document = try newSheet(in: folder)
            type("Groceries", in: document)
            #expect(document.title == "Groceries 3.md")
            #expect(folder.read("groceries.md") == "other")
            // The name being free again is no reason to rename while other lines are typed.
            try FileManager.default.removeItem(at: folder.url.appending(path: "groceries.md"))
            type("Groceries\nmilk", in: document)
            #expect(document.title == "Groceries 3.md")
        }

        @Test func aSheetStillFollowsAfterReopening() throws {
            let folder = TempFolder()
            type("One", in: try newSheet(in: folder))
            let again = try Document.open(url: folder.url.appending(path: "One.md"))
            type("Two", in: again)
            #expect(names(in: folder) == ["Two.md"])
        }

        @Test func filesThatWerentNewSheetsKeepTheirName() throws {
            let folder = TempFolder()
            for name in ["README.md", "Untitled.md", "Heading.md"] {
                let document = try Document.open(url: folder.write("Heading", to: name))
                type("Another heading", in: document)
                #expect(document.title == name)
            }
        }

        @Test func openingNeverRenames() throws {
            let folder = TempFolder()
            let url = try AutomaticName.newSheet(in: folder.url)
            try TextFileIO.write(Data("Written elsewhere".utf8), to: url)
            let document = try Document.open(url: url)
            #expect(document.settle())
            #expect(names(in: folder) == ["Untitled.md"])
        }

        @Test func aFirstLineFromAnotherDeviceIsNamedThere() throws {
            let folder = TempFolder()
            let document = try newSheet(in: folder)
            type("Mine", in: document)
            try TextFileIO.write(Data("Theirs\n".utf8), to: folder.url.appending(path: "Mine.md"))
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                                  ofItemAtPath: folder.url.appending(path: "Mine.md").path)
            #expect(document.checkForExternalChange() == .reloaded)
            type("Theirs\nand a line of mine", in: document)
            #expect(document.title == "Mine.md")
        }

        // MARK: Names the person chose

        @Test func aRenameInTheLibrarySticks() async throws {
            let folder = TempFolder()
            library.setFolder(folder.url)
            let url = try #require(library.newSheet())
            #expect(await waitUntil { library.root?.allFiles.count == 1 && !library.isScanning })
            let document = try Document.open(url: url)
            let node = try #require(library.root?.allFiles.first)
            let renamed = try #require(library.rename(node, to: "My name"))
            document.fileMoved(to: renamed)
            type("First line", in: document)
            #expect(document.title == "My name.md")
        }

        @Test func aRenameInFinderSticks() throws {
            let folder = TempFolder()
            let document = try newSheet(in: folder)
            type("First", in: document)
            try FileManager.default.moveItem(at: folder.url.appending(path: "First.md"), to: folder.url.appending(path: "Mine.md"))
            type("Second", in: document)
            #expect(names(in: folder) == ["Mine.md"])
            #expect(document.title == "Mine.md")
        }

        @Test func savingUnderANameSticks() throws {
            let folder = TempFolder()
            let document = Document(text: "First line")
            #expect(document.title == "First line", "the name offered when saving")
            try document.write(to: folder.url.appending(path: "First line.md"))
            type("Second line", in: document)
            #expect(document.title == "First line.md")
        }

        @Test func movingToAGroupKeepsFollowing() async throws {
            let folder = TempFolder()
            folder.write("x", to: "Group/In.md")
            library.setFolder(folder.url)
            let url = try #require(library.newSheet())
            let document = try Document.open(url: url)
            type("One", in: document)
            let group = folder.url.appending(path: "Group", directoryHint: .isDirectory)
            try library.move(folder.url.appending(path: "One.md"), into: group, onMoved: { document.fileMoved(to: $1) })
            type("Two", in: document)
            #expect(folder.exists("Group/Two.md") && !folder.exists("Group/One.md"))
        }

        @Test func aSheetThatIsLinkedToKeepsItsName() async throws {
            let folder = TempFolder()
            library.setFolder(folder.url)
            let document = try Document.open(url: try #require(library.newSheet()))
            type("Plan", in: document)
            folder.write("See [[Plan]]", to: "Index.md")
            library.refresh()
            #expect(await waitUntil { !library.backlinks(to: document.fileURL).isEmpty })
            type("Plan B", in: document)
            #expect(document.title == "Plan.md")
        }

        // MARK: Two devices

        @Test func anOlderOrSecondTextDoesntRename() throws {
            let folder = TempFolder()
            let document = try newSheet(in: folder)
            var state = CloudFileState(isCurrent: false)
            document.cloud = CloudAccess(state: { _ in state }, requestDownload: { _ in }, conflicts: { _ in [] })
            type("Early", in: document)
            #expect(document.title == "Untitled.md")
            state = CloudFileState()
            #expect(document.settle())
            #expect(document.title == "Early.md", "named once iCloud has caught up")
        }

        /// Saving replaces the file; a bookmark of the replaced one can't follow a rename.
        @Test func aRenameElsewhereIsFollowedAfterSaving() throws {
            let folder = TempFolder()
            let document = try Document.open(url: folder.write("text", to: "before.md"))
            type("edited", in: document)
            var told: [String] = []
            document.onMoved = { old, new in
                told = [old.lastPathComponent, new.lastPathComponent]
                document.fileMoved(to: new)
            }
            try FileManager.default.moveItem(at: folder.url.appending(path: "before.md"), to: folder.url.appending(path: "after.md"))
            document.checkForExternalChange()
            #expect(document.title == "after.md")
            #expect(told == ["before.md", "after.md"])
        }

        // MARK: What refers to the file

        @Test func versionsAndGoalComeAlong() throws {
            let folder = TempFolder()
            let document = try newSheet(in: folder)
            type("One", in: document)
            document.saveVersion()
            GoalStore.shared.set(WritingGoal(target: 12), for: document.goalKey)
            let count = document.versions.count
            type("Two", in: document)
            #expect(document.versions.count >= count)
            #expect(GoalStore.shared.goal(for: document.goalKey)?.target == 12)
            GoalStore.shared.set(nil, for: document.goalKey)
        }

        @Test func openRecentListsTheSheetOnce() throws {
            let store = DocumentStore.shared
            store.clearRecents()
            let folder = TempFolder()
            let document = try #require(store.openDocument(at: AutomaticName.newSheet(in: folder.url)))
            type("One", in: document)
            type("Two", in: document)
            #expect(store.recents.map(\.name) == ["Two.md"])
            #expect(store.document(for: folder.url.appending(path: "Two.md")) === document)
            store.windowWillClose(documentID: document.id)
            store.clearRecents()
        }

        @Test func quittingRightAfterTypingNamesTheSheetAndKeepsItInTheSession() throws {
            let store = DocumentStore.shared
            let folder = TempFolder()
            let document = try #require(store.openDocument(at: AutomaticName.newSheet(in: folder.url)))
            document.text = "Typed just now"
            document.textDidChange()
            #expect(store.flushForTermination().isEmpty)
            store.isTerminating = false
            #expect(names(in: folder) == ["Typed just now.md"])
            struct Entry: Decodable { var bookmark: Data? }
            let data = try #require(UserDefaults.standard.data(forKey: "openDocuments"))
            let entries = try JSONDecoder().decode([Entry].self, from: data)
            let restored = entries.compactMap { $0.bookmark.flatMap(Document.restore) }
            #expect(restored.contains { $0.text == "Typed just now" })
            store.windowWillClose(documentID: document.id)
            store.clearRecents()
        }

        @Test func picturesStayLinkedAndFollowWhenTheSheetIsLeft() throws {
            let folder = TempFolder()
            let picture = "photo-20261120-084924.jpg"
            folder.write("jpg", to: "Untitled-images/\(picture)")
            let document = try newSheet(in: folder)
            document.cloud = CloudAccess(state: { _ in nil }, requestDownload: { _ in }, conflicts: { _ in [] })
            let text = "![photo](Untitled-images/\(picture))\n\nMushrooms"
            type(text, in: document)
            #expect(document.title == "Mushrooms.md")
            #expect(document.text == text && folder.exists("Untitled-images/\(picture)"), "nothing moves while typing")
            #expect(document.hasNewNameForPictures)
            PadImageStore.bringPictures(along: document)
            #expect(folder.exists("Mushrooms-images/\(picture)"))
            #expect(folder.read("Mushrooms.md").contains("(Mushrooms-images/\(picture))"))
        }
    }
}
