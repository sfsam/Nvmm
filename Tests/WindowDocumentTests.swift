//
//  NvmmTests
//  WindowDocumentTests.swift
//

import Foundation
import XCTest
@testable import Nvmm

final class WindowDocumentTests: XCTestCase {
    /// The proxy icon needs an item that exists on this Mac: a missing path,
    /// no path, or a path from a remote Neovim resolves to nothing.
    func testRepresentedDocumentURLRequiresExistingLocalItem() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let state = DocumentState(path: file.path, isModified: false)
        XCTAssertEqual(
            WindowController.representedDocumentURL(
                for: state, documentPathsAreLocal: true),
            file.standardizedFileURL)
        XCTAssertNil(WindowController.representedDocumentURL(
            for: state, documentPathsAreLocal: false))

        let missing = DocumentState(
            path: file.appendingPathExtension("missing").path,
            isModified: false)
        XCTAssertNil(WindowController.representedDocumentURL(
            for: missing, documentPathsAreLocal: true))
        XCTAssertNil(WindowController.representedDocumentURL(
            for: .empty, documentPathsAreLocal: true))
    }

    /// With no title from Neovim, the window names the buffer as a Mac
    /// document window does, whether or not the file exists here.
    func testDocumentTitleIsTheFileNameOrUntitled() {
        let state = DocumentState(path: "/no/such/dir/notes.txt",
                                  isModified: true)
        XCTAssertEqual(WindowController.documentTitle(for: state),
                       "notes.txt")
        XCTAssertEqual(WindowController.documentTitle(for: .empty),
                       "Untitled")
    }
}
