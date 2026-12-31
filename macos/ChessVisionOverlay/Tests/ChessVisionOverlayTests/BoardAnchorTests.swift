import CoreGraphics
import XCTest
@testable import ChessVisionOverlay

final class BoardAnchorTests: XCTestCase {
    func expect(_ actual: CGRect, _ expected: CGRect, line: UInt = #line) { XCTAssertEqual(actual, expected, line: line) }
    let board = CGRect(x: 100, y: 120, width: 640, height: 640)

    func testNoiseAndIsolatedSpike() {
        var anchor = BoardAnchor()
        expect(anchor.update(board), board)
        for offset in [1, -3, 4, -4, 10, 0, 10] {
            expect(anchor.update(board.offsetBy(dx: CGFloat(offset), dy: 0)), board)
        }
    }

    func testCumulativeMovementAndResize() {
        var anchor = BoardAnchor()
        _ = anchor.update(board)
        for n in 1...5 { expect(anchor.update(board.offsetBy(dx: 0, dy: CGFloat(n))), board) }
        let moved = board.offsetBy(dx: 0, dy: 6)
        expect(anchor.update(moved), moved)
        let resized = moved.insetBy(dx: 7, dy: 7)
        expect(anchor.update(resized), moved)
        expect(anchor.update(resized), resized)
        expect(anchor.update(board.offsetBy(dx: 60, dy: 0)), board.offsetBy(dx: 60, dy: 0))
    }
}
