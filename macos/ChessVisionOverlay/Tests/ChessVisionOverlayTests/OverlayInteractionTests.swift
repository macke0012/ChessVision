import AppKit
import XCTest
@testable import ChessVisionOverlay

final class OverlayInteractionTests: XCTestCase {
    private func analysis(fen: String, extra: String = "") throws -> Analysis {
        let json = #"{"found":true,"image":[512,512],"pins":[],"attacked":[],"fen":"\#(fen)"\#(extra)}"#
        return try Analysis.decode(Data(json.utf8))
    }

    func testCopyPreservesBlackTurnAndAllSuppliedFields() throws {
        let placement = "r3k2r/8/8/8/3pP3/8/8/R3K2R"
        for metadata in ["b Qk e3 0 37", "b Qk - 14 43"] {
            let fen = "\(placement) \(metadata)"
            XCTAssertEqual(try analysis(fen: fen).clipboardFEN, fen)
        }
        XCTAssertEqual(try analysis(fen: placement, extra: #","turn":"black""#).clipboardFEN,
                       "\(placement) b - - 0 1")
        let lastMove = #","turn":"black","move_review":{"state":"thinking","from":"e2","to":"e4"}"#
        XCTAssertEqual(try analysis(fen: placement, extra: lastMove).clipboardFEN, "\(placement) b - e3 0 1")
        XCTAssertNil(try analysis(fen: placement).clipboardFEN)
    }

    @MainActor func testOrientationHotkeyAndMenuShareSelection() throws {
        let delegate = AppDelegate()
        let root = delegate.orientationItem
        let menu = try XCTUnwrap(root.submenu)
        let cycle = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(cycle.keyEquivalent, "f")
        XCTAssertEqual(cycle.keyEquivalentModifierMask, [.control, .option])
        func selection() -> [String] {
            menu.items.filter { $0.state == .on }.compactMap { $0.representedObject as? String }
        }
        XCTAssertEqual(selection(), ["auto"])
        for (mode, title) in [("white", "White at bottom"), ("black", "Black at bottom"), ("auto", "Automatic")] {
            delegate.handleHotKey(11)
            XCTAssertEqual(selection(), [mode])
            XCTAssertEqual(root.title, "Board orientation: " + title)
        }
        let black = try XCTUnwrap(menu.items.last)
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(black.action), to: black.target, from: black))
        XCTAssertEqual(selection(), ["black"])
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(cycle.action), to: cycle.target, from: cycle))
        XCTAssertEqual(selection(), ["auto"])
    }

    @MainActor func testTrackingAreaForwardsEnterMovementAndExit() throws {
        let view = OverlayView(frame: NSRect(x: 0, y: 0, width: 512, height: 512))
        view.updateTrackingAreas()
        view.updateTrackingAreas()
        let area = try XCTUnwrap(view.trackingAreas.first)
        XCTAssertEqual(view.trackingAreas.count, 1)
        XCTAssertTrue(area.options.isSuperset(of: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .enabledDuringMouseDrag]))
        var points: [CGPoint?] = []
        view.onHover = { point, _ in points.append(point) }
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: 3, y: 4), modifierFlags: [],
                                                     timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        view.mouseEntered(with: event)
        view.mouseMoved(with: event)
        view.mouseExited(with: event)
        XCTAssertEqual(points, [view.convert(event.locationInWindow, from: nil), view.convert(event.locationInWindow, from: nil), nil])
    }

    func testGambitCardDocksOutsideBoardAndStaysOnScreen() throws {
        let canvas = CGRect(x: 0, y: 0, width: 1024, height: 768)
        let text = NSAttributedString(string: "King's Gambit f4 −0.50 sound\nWhy: half-open f-file")
        for (x, right) in [(0, true), (256, true), (512, false)] {
            let board = CGRect(x: x, y: 680, width: 512, height: 512)
            let frame = try XCTUnwrap(OverlayDrawing.gambitCardFrame(board: board, canvas: canvas.size, text: text))
            XCTAssertTrue(canvas.contains(frame))
            XCTAssertFalse(board.intersects(frame))
            XCTAssertEqual(frame.minX >= board.maxX, right)
        }
        XCTAssertNil(OverlayDrawing.gambitCardFrame(board: canvas, canvas: canvas.size, text: text))
    }

    @MainActor func testIncreaseContrastMakesThreatArrowWiderAndOpaque() throws {
        let board = CGRect(x: 0, y: 0, width: 128, height: 128)
        let a = try analysis(fen: Opening.startingFEN, extra: #","threats":[{"side":"black","n":1,"from":"a4","to":"h4","line":["Rh4#"]}]"#)
        let state = OverlayState(boardRect: board, flip: false, analysis: a)
        func arrowPixels(increaseContrast: Bool) throws -> [UInt8] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            context.translateBy(x: 0, y: board.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            OverlayDrawing.draw(state, options: OverlayOptions(), increaseContrast: increaseContrast)
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return (65..<80).flatMap { y in (22..<85).map { x in pixels[(y * 128 + x) * 4 + 3] } }
        }
        let normal = try arrowPixels(increaseContrast: false)
        let strong = try arrowPixels(increaseContrast: true)
        XCTAssertGreaterThan(normal.max() ?? 0, 0)
        XCTAssertLessThan(normal.max() ?? 255, 255)
        XCTAssertEqual(strong.max(), 255)
        XCTAssertGreaterThan(strong.filter { $0 > 100 }.count, normal.filter { $0 > 100 }.count)
    }
}
