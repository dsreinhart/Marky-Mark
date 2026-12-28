//
//  AutomaticName.swift
//  Markwright
//
//  Names a new sheet after its first line, as Notes does, and keeps the name in step with that line
//  until the person names the sheet themselves. Shared by the Mac and the iPad.
//

import Foundation

enum AutomaticName {
    nonisolated static let placeholder = "Untitled"
    /// Longest name in characters and in bytes. A file name holds 255 bytes, and the picture
    /// folder's "-images" and a number still have to fit.
    private static let maxLength = 100
    private static let maxBytes = 200

    // MARK: - The first line

    /// The first line with something to read, without its Markdown. Nil when there is none yet:
    /// an empty sheet, or one that holds only pictures, front matter or comments.
    static func title(of markdown: String) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        for (block, span) in MarkdownParser.parseWithLines(markdown) {
            let candidates: [String]
            var isCode = false
            switch block {
            case .paragraph: candidates = span.map { lines[$0] }
            case .heading(_, let text), .unorderedListItem(let text, _), .orderedListItem(_, let text, _),
                 .taskListItem(_, let text, _), .footnoteDefinition(_, let text): candidates = [text]
            case .blockquote(let text): candidates = text.components(separatedBy: "\n")
            case .codeBlock(_, let code):
                candidates = code.components(separatedBy: "\n")
                isCode = true
            case .table(let headers, _): candidates = [headers.joined(separator: " ")]
            case .horizontalRule, .comment, .frontMatter, .blank: continue
            }
            for candidate in candidates {
                // Markup typed so far, with its text still to come ("# ", "- [ ] ").
                if !isCode, candidate.allSatisfy({ "#>*+-_`~|=[]() \t".contains($0) }) { continue }
                let text = isCode ? candidate : TextStatistics.plain(candidate, includingPictures: false)
                let title = text.split { $0.isWhitespace || $0 == "\u{FFFC}" }.joined(separator: " ")
                if !title.isEmpty { return title }
            }
        }
        return nil
    }

    /// The name for a sheet with this text, without an extension.
    static func name(for markdown: String) -> String {
        title(of: markdown).map { fileName($0) } ?? placeholder
    }

    /// `title` as a file name: no "/" or ":", not hidden, and cut between words when it's long.
    static func fileName(_ title: String) -> String {
        var name = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        name.unicodeScalars.removeAll { CharacterSet.controlCharacters.contains($0) && $0 != "\u{200D}" }
        let edges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "."))
        name = name.trimmingCharacters(in: edges)
        if name.count > maxLength || name.utf8.count > maxBytes {
            var cut = String(name.prefix(maxLength))
            while cut.utf8.count > maxBytes { cut.removeLast() }
            let next = name.dropFirst(cut.count).first
            if next?.isWhitespace != true, let space = cut.lastIndex(of: " ") { cut = String(cut[..<space]) }
            name = cut.trimmingCharacters(in: edges)
        }
        return name.isEmpty ? placeholder : name
    }

    // MARK: - Files

    /// `name` in `folder`, or "name 2", "name 3"… when that is taken. `current` is the file being
    /// renamed: its own name isn't taken.
    nonisolated static func freeURL(named name: String, in folder: URL, extension ext: String, current: URL? = nil) -> URL {
        // "Notes" and "notes" are one name on the Mac but two on an iPhone, so case is ignored.
        // iCloud can show a file that isn't downloaded yet as ".Name.md.icloud".
        var taken = Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map { item in
            (LibraryModel.iCloudPlaceholderTarget(folder.appending(path: item))?.lastPathComponent ?? item).lowercased()
        })
        if let current { taken.remove(current.lastPathComponent.lowercased()) }
        var candidate = name + "." + ext
        var number = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(name) \(number).\(ext)"
            number += 1
        }
        return folder.appending(path: candidate)
    }

    /// Creates an empty sheet that will be named after its first line.
    nonisolated static func newSheet(in folder: URL) throws -> URL {
        let url = freeURL(named: placeholder, in: folder, extension: "md")
        try TextFileIO.write(Data(), to: url)
        mark(url)
        return url
    }

    // MARK: - The mark

    /// A sheet that still follows its first line carries the name Markwright gave it in an extended
    /// attribute. Any other name, given in Finder, Files or here, no longer matches and so is kept.
    /// The "#S" makes iCloud Drive pass the attribute on, so another device can carry on.
    nonisolated private static let attribute = "com.gethappyllc.markwright.automatic-name#S"

    nonisolated static func mark(_ url: URL) {
        setMark(url.deletingPathExtension().lastPathComponent, on: url)
    }

    nonisolated static func setMark(_ name: String, on url: URL) {
        let bytes = Array(name.utf8)
        if setxattr(url.path, attribute, bytes, bytes.count, 0, 0) != 0 {
            print("Could not mark \(url.lastPathComponent): errno \(errno)")
        }
    }

    nonisolated static func removeMark(_ url: URL) {
        removexattr(url.path, attribute, 0)
    }

    nonisolated static func markedName(of url: URL) -> String? {
        let size = getxattr(url.path, attribute, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        let read = getxattr(url.path, attribute, &bytes, size, 0, 0)
        return read > 0 ? String(decoding: bytes.prefix(read), as: UTF8.self) : nil
    }

    /// Whether the file still has the name Markwright gave it.
    nonisolated static func isAutomatic(_ url: URL) -> Bool {
        markedName(of: url) == url.deletingPathExtension().lastPathComponent
    }
}
