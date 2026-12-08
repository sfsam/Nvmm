//
//  Nvmm
//  OpenLink.swift
//
//  Links that open a file at a line and column, such as
//  nvmm://open?url=file:///etc/profile&line=20&column=3. The format is
//  TextMate's txmt:// scheme with Nvmm's name, so tools that write those
//  links can target Nvmm. It brings its awkward part along: the file is a
//  URL inside a URL, so it is escaped twice.
//

import Darwin
import Foundation

/// A file named by an `nvmm://open` link, and where its cursor goes.
nonisolated struct OpenLink {
    let path: String

    /// Puts the cursor on the link's line and column, in characters, and
    /// opens any fold hiding it. Nil when the link names no line.
    let cursorCommand: String?

    /// Nil unless the link names an existing file or directory on this Mac
    /// by its full path. A query or fragment in the file URL, as a "?" or
    /// "#" escaped only once makes, is refused rather than opening the
    /// shorter path before it. Anything else, such as a FIFO Neovim would
    /// hang reading, is refused too: a link can come from any web page.
    init?(_ link: URL) {
        guard link.scheme?.lowercased() == "nvmm",
              link.host()?.lowercased() == "open", link.fragment() == nil,
              let items = URLComponents(
                  url: link, resolvingAgainstBaseURL: false)?.queryItems,
              let value = items.first(where: { $0.name == "url" })?.value,
              let file = URL(string: value), file.isFileURL,
              file.query() == nil, file.fragment() == nil,
              [nil, "", "localhost"].contains(file.host()?.lowercased())
        else { return nil }
        path = file.path
        var info = stat()
        guard path.hasPrefix("/"), stat(path, &info) == 0,
              [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT)
        else { return nil }

        // Neovim refuses a line or column past Int32.max (E475).
        func number(_ name: String) -> Int? {
            guard let value = items.first(where: { $0.name == name })?.value,
                  let number = Int(value), number > 0 else { return nil }
            return min(number, Int(Int32.max))
        }
        cursorCommand = number("line").map {
            "call setcursorcharpos(\($0), \(number("column") ?? 1))"
                + " | normal! zv"
        }
    }

    /// Whether the file came from the internet: the system marks downloads
    /// with a quarantine attribute.
    var isDownloaded: Bool {
        getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) != -1
    }
}
