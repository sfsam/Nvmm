//
//  NvmmTests
//  WindowPlacementTests.swift
//

import AppKit
import XCTest
@testable import Nvmm

final class WindowPlacementTests: XCTestCase {
    /// A placed window is fitted to the display holding its top-left corner,
    /// even when its placeholder frame reaches mostly onto a neighbor.
    func testDisplayHoldingTopLeft() {
        let primary = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let right = NSRect(x: 1512, y: 0, width: 1920, height: 1080)
        let above = NSRect(x: 0, y: 982, width: 1920, height: 1080)
        let left = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let displays = [primary, right, above, left]
        // Frames are 800 x 532, the placeholder size, by top-left corner.
        func frame(_ x: CGFloat, _ top: CGFloat) -> NSRect {
            NSRect(x: x, y: top - 532, width: 800, height: 532)
        }
        let cases: [(String, NSRect, Int?)] = [
            ("on the primary", frame(100, 900), 0),
            // Most of the placeholder is on the right display.
            ("near the primary's right edge", frame(1400, 900), 0),
            ("on the right display", frame(1600, 900), 1),
            ("at the primary's top edge", frame(100, 982), 0),
            // Most of the placeholder is on the primary.
            ("just above the primary", frame(100, 1000), 2),
            // Left to the window's own screen, the display it is mostly on.
            ("past the left display's left edge", frame(-2000, 900), nil),
            ("on a display that is gone", frame(-4000, 900), nil),
        ]
        for (label, frame, expected) in cases {
            XCTAssertEqual(displayHoldingTopLeft(of: frame, in: displays),
                           expected, label)
        }
    }
}
