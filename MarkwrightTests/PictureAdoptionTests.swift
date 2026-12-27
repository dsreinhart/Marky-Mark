//
//  PictureAdoptionTests.swift
//  MarkwrightTests
//
//  A sheet renamed on the iPhone or iPad takes its pictures along, without ever costing a picture
//  or saving an old text over one another device wrote.
//

import Foundation
import Testing

extension FileHandling {
    @Suite("Pictures of a renamed sheet")
    @MainActor
    struct PictureAdoption {
        private let here = "photo-20261120-084924.jpg"
        private let notHere = "photo-20261121-101500.jpg"

        /// "Journey.md", called "Trip.md" until a moment ago, with one picture.
        private func renamed(in folder: TempFolder, state: CloudFileState? = CloudFileState(),
                             conflicts: [String] = []) throws -> Document {
            folder.write("jpg", to: "Trip-images/\(here)")
            let document = try Document.open(url: folder.write("![a](Trip-images/\(here))", to: "Journey.md"))
            document.cloud = CloudAccess(state: { _ in state }, requestDownload: { _ in },
                                         conflicts: { _ in conflicts.map { CloudConflict(text: $0) {} } })
            return document
        }

        private func isUntouched(_ folder: TempFolder) -> Bool {
            folder.exists("Trip-images/\(here)") && !folder.exists("Journey-images")
                && folder.read("Journey.md") == "![a](Trip-images/\(here))"
        }

        @Test func aRenameBringsThePicturesAndSavesTheLinks() throws {
            let folder = TempFolder()
            let document = try renamed(in: folder)
            PadImageStore.bringPictures(along: document)
            #expect(folder.exists("Journey-images/\(here)") && !folder.exists("Trip-images"))
            #expect(folder.read("Journey.md") == "![a](Journey-images/\(here))", "saved at once, so links and pictures agree")
            #expect(!document.hasUnsavedChanges)
        }

        @Test func anOlderTextThanICloudsIsLeftAlone() throws {
            let folder = TempFolder()
            let document = try renamed(in: folder, state: CloudFileState(isCurrent: false))
            PadImageStore.bringPictures(along: document)
            #expect(isUntouched(folder))
        }

        @Test func aSheetWithTwoVersionsIsLeftAlone() throws {
            let folder = TempFolder()
            let document = try renamed(in: folder, state: CloudFileState(hasConflicts: true), conflicts: ["from the Mac"])
            PadImageStore.bringPictures(along: document)
            #expect(isUntouched(folder))
            #expect(document.conflictText == "from the Mac")
            PadImageStore.bringPictures(along: document)
            #expect(isUntouched(folder), "nor while the question is open")
        }

        @Test func aTextThatJustArrivedIsTheOneKept() throws {
            let folder = TempFolder()
            let document = try renamed(in: folder)
            let newer = folder.write("![a](Trip-images/\(here))\n\nWritten on the Mac.", to: "Journey.md")
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: newer.path)
            PadImageStore.bringPictures(along: document)
            #expect(folder.read("Journey.md") == "![a](Journey-images/\(here))\n\nWritten on the Mac.")
        }

        @Test func picturesNotDownloadedYetAreNotDeleted() {
            let folder = TempFolder()
            let text = "![a](Trip-images/\(notHere))"
            let sheet = folder.write(text, to: "Journey.md")
            // How iCloud can show a picture that is only in the cloud so far.
            folder.write("stand-in", to: "Trip-images/.\(notHere).icloud")
            #expect(PadImageStore.adoptPictures(text: text, documentURL: sheet) == nil)
            #expect(folder.exists("Trip-images/.\(notHere).icloud"))
        }

        @Test func aFolderOnlyPartlyDownloadedStaysWhole() {
            let folder = TempFolder()
            let text = "![a](Trip-images/\(here)) ![b](Trip-images/\(notHere))"
            let sheet = folder.write(text, to: "Journey.md")
            folder.write("a", to: "Trip-images/\(here)")
            folder.write("stand-in", to: "Trip-images/.\(notHere).icloud")
            #expect(PadImageStore.adoptPictures(text: text, documentURL: sheet) == nil)
            #expect(folder.exists("Trip-images/\(here)"))
            #expect(folder.exists("Trip-images/.\(notHere).icloud"))
        }

        @Test func aFolderWithAnyOtherHiddenFileIsKept() {
            let folder = TempFolder()
            let text = "![a](Trip-images/\(here))"
            let sheet = folder.write(text, to: "Journey.md")
            folder.write("a", to: "Trip-images/\(here)")
            folder.write("?", to: "Trip-images/.something")
            #expect(PadImageStore.adoptPictures(text: text, documentURL: sheet) == "![a](Journey-images/\(here))")
            #expect(folder.exists("Trip-images/.something"))
        }

        @Test func aFolderAnotherSheetUsesStays() {
            let folder = TempFolder()
            let text = "![a](Trip-images/\(here))"
            let sheet = folder.write(text, to: "Journey.md")
            folder.write(text, to: "Other.md")
            folder.write("a", to: "Trip-images/\(here)")
            #expect(PadImageStore.adoptPictures(text: text, documentURL: sheet) == nil)
            #expect(folder.exists("Trip-images/\(here)"))
        }
    }
}
