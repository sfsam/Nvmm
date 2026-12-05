//
//  Nvmm
//  CursorTrail.swift
//
//  Renderer-independent cursor-trail geometry.
//

import CoreGraphics
import Foundation

/// Pure cursor geometry shared by trail state construction and tests.
nonisolated enum CursorTrailGeometry {
    /// The shortest move that leaves a trail, in cell heights between the
    /// cursors' centers.
    static let minimumTravel: CGFloat = 1.5

    /// True for the grid's exact bottom-left cell.
    static func isBottomLeft(row: Int, column: Int, gridHeight: Int) -> Bool {
        gridHeight > 0 && row == gridHeight - 1 && column == 0
    }

    /// The cursor rectangle in the coordinate space supplied by `cellSize`.
    static func cursorRect(row: Int, column: Int, cellWidth: Int,
                           shape: CursorShape, cellSize: CGSize,
                           lineThickness: CGFloat,
                           cursorHeight: CGFloat? = nil) -> CGRect {
        let origin = CGPoint(x: CGFloat(column) * cellSize.width,
                             y: CGFloat(row) * cellSize.height)
        let width = cellSize.width * CGFloat(max(1, cellWidth))
        let thickness = max(0, lineThickness)
        let height = min(max(0, cursorHeight ?? cellSize.height),
                         cellSize.height)
        let cursorOrigin = CGPoint(x: origin.x,
                                   y: origin.y +
                                      floor((cellSize.height - height) / 2))

        switch shape {
        case .block, .blockOutline:
            return CGRect(origin: cursorOrigin,
                          size: CGSize(width: width, height: height))
        case .vertical:
            return CGRect(origin: cursorOrigin,
                          size: CGSize(width: min(thickness, width),
                                       height: height))
        case .horizontal:
            let barHeight = min(thickness, height)
            return CGRect(x: cursorOrigin.x,
                          y: cursorOrigin.y + height - barHeight,
                          width: width, height: barHeight)
        }
    }
}
