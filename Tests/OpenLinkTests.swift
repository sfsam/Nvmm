//
//  NvmmTests
//  OpenLinkTests.swift
//
//  Coverage for reading nvmm://open links: which files they open, and
//  where the cursor goes.
//

import XCTest
@testable import Nvmm

final class OpenLinkTests: XCTestCase {

    private var base: String!

    override func setUpWithError() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("a b?.txt"))
        XCTAssertEqual(mkfifo(folder.appendingPathComponent("fifo").path,
                              0o600), 0)
        base = folder.path
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: base)
    }

    private func link(_ text: String) -> OpenLink? {
        OpenLink(URL(string: text)!)
    }

    /// An existing file or folder opens by its exact path. A FIFO, a
    /// relative or missing path, the folder before a "?" or "#" escaped
    /// only once, or a file on another host does not.
    func testWhichLinksOpen() {
        XCTAssertEqual(link("nvmm://open?url=file://\(base!)/a%2520b%253F.txt")?
            .path, base + "/a b?.txt")
        XCTAssertEqual(link("nvmm://open?url=file://\(base!)")?.path, base)
        for text in [
            "nvmm://open?url=file://\(base!)/fifo",
            "nvmm://open?url=file://\(base!)/missing",
            "nvmm://open?url=file:.",
            "nvmm://open?url=file://\(base!)%3Fc",
            "nvmm://open?url=file://\(base!)#c",
            "nvmm://open?url=file://host\(base!)",
            "nvmm://open?line=3",
        ] {
            XCTAssertNil(link(text), text)
        }
    }

    /// The cursor goes to the line and column; a column without a line, or
    /// a bad number, is ignored, and a huge line lands on the last one.
    func testCursorCommand() {
        let open = "nvmm://open?url=file://\(base!)"
        let cases: [(String, String?)] = [
            ("&column=4", nil),
            ("&line=20&column=4",
             "call setcursorcharpos(20, 4) | normal! zv"),
            ("&line=0", nil),
            ("&line=2&column=x",
             "call setcursorcharpos(2, 1) | normal! zv"),
            ("&line=99999999999",
             "call setcursorcharpos(2147483647, 1) | normal! zv"),
        ]
        for (query, command) in cases {
            XCTAssertEqual(link(open + query)?.cursorCommand, command, query)
        }
    }
}
