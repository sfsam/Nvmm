//
//  NvmmTests
//  CursorTrailTests.swift
//
//  Cursor-shape geometry for cursor trails.
//

import CoreGraphics
import XCTest
@testable import Nvmm

final class CursorTrailTests: XCTestCase {
    func testBottomLeftDetectionIsExact() {
        XCTAssertTrue(CursorTrailGeometry.isBottomLeft(
            row: 23, column: 0, gridHeight: 24))
        XCTAssertFalse(CursorTrailGeometry.isBottomLeft(
            row: 22, column: 0, gridHeight: 24))
        XCTAssertFalse(CursorTrailGeometry.isBottomLeft(
            row: 23, column: 1, gridHeight: 24))
        XCTAssertFalse(CursorTrailGeometry.isBottomLeft(
            row: 0, column: 0, gridHeight: 0))
    }

    func testCursorRectsMatchRenderedShapes() {
        let cell = CGSize(width: 10, height: 20)

        XCTAssertEqual(
            CursorTrailGeometry.cursorRect(
                row: 2, column: 3, cellWidth: 1, shape: .block,
                cellSize: cell, lineThickness: 2),
            CGRect(x: 30, y: 40, width: 10, height: 20))

        XCTAssertEqual(
            CursorTrailGeometry.cursorRect(
                row: 2, column: 3, cellWidth: 2, shape: .block,
                cellSize: cell, lineThickness: 2),
            CGRect(x: 30, y: 40, width: 20, height: 20))

        XCTAssertEqual(
            CursorTrailGeometry.cursorRect(
                row: 2, column: 3, cellWidth: 1, shape: .vertical,
                cellSize: cell, lineThickness: 2),
            CGRect(x: 30, y: 40, width: 2, height: 20))

        XCTAssertEqual(
            CursorTrailGeometry.cursorRect(
                row: 2, column: 3, cellWidth: 1, shape: .horizontal,
                cellSize: cell, lineThickness: 2),
            CGRect(x: 30, y: 58, width: 10, height: 2))

        // With line space, the cursor keeps its height, centred in the cell.
        let spaced = CGSize(width: 10, height: 28)
        XCTAssertEqual(
            CursorTrailGeometry.cursorRect(
                row: 2, column: 3, cellWidth: 1, shape: .block,
                cellSize: spaced, lineThickness: 2, cursorHeight: 20),
            CGRect(x: 30, y: 60, width: 10, height: 20))
        XCTAssertEqual(
            CursorTrailGeometry.cursorRect(
                row: 2, column: 3, cellWidth: 1, shape: .vertical,
                cellSize: spaced, lineThickness: 2, cursorHeight: 20),
            CGRect(x: 30, y: 60, width: 2, height: 20))
        XCTAssertEqual(
            CursorTrailGeometry.cursorRect(
                row: 2, column: 3, cellWidth: 1, shape: .horizontal,
                cellSize: spaced, lineThickness: 2, cursorHeight: 20),
            CGRect(x: 30, y: 78, width: 10, height: 2))
    }
}
