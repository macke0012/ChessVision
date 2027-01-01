import CoreGraphics
import XCTest
@testable import ChessVisionOverlay

final class GambitHoverTests: XCTestCase {
    // A real depth-12 GET /gambits response after 1. e4 e5 (replies, sacrifice and cp fields trimmed).
    static let kingsGambit = #"""
    {"state": "ready", "fen": "rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 2", "gambits": [
     {"san": "f4", "uci": "f2f4", "name": "King's Gambit", "eval": {"text": "-0.50"}, "verdict": "sound",
      "vs_best": 0.86, "depth": 12, "rank": 1,
      "line": ["f4", "exf4", "Be2", "Nc6", "d4", "g5", "h4", "d5", "Nc3", "Bg7", "hxg5", "Qxg5"],
      "reasons": [
       {"kind": "open_lines", "engine": true, "short": "half-open f-file", "text": "Open lines: your f-pawn is gone, leaving a half-open f-file toward the king on e8 for your rooks."},
       {"kind": "compensation", "engine": true, "short": "1 down, eval -0.50", "text": "Compensation: 1 pawn unit down after the engine line, yet the engine rates it -0.50: the activity is worth about 0.5 pawns."},
       {"kind": "principle", "engine": false, "short": "their centre pawn is deflected", "text": "General principle (not engine-checked): taking pulls their e-pawn off the centre, leaving you more room for central pawns."}],
      "why": "half-open f-file, 1 down, eval -0.50"},
     {"san": "b4", "uci": "b2b4", "name": null, "eval": {"text": "-1.33"}, "verdict": "speculative",
      "vs_best": 1.69, "depth": 12, "rank": 2, "line": ["b4", "Nf6", "Nf3"],
      "reasons": [{"kind": "principle", "engine": false, "short": "a pawn for time", "text": "General principle (not engine-checked): in the opening a pawn is roughly worth two or three tempi of development."}],
      "why": "a pawn for time (principle)"}],
     "settings": {"engine": "Stockfish 19", "depth": 12, "strength": "full (Skill Level 20, UCI_LimitStrength off)"}}
    """#

    func testKingsGambitHoverMessage() throws {
        let report = try GambitReport.decode(Data(Self.kingsGambit.utf8))
        // the ECO hint shows the King's Gambit as f2 -> f4; hovering f4 finds it in the engine ranking
        let f4 = try XCTUnwrap(report.gambit(from: "f2", to: "f4"))
        let line = StatusLine.gambit(report, f4)
        XCTAssertEqual(line, StatusLine(chip: "⚡ #1/2", text: "King's Gambit f4 -0.50 sound",
                                        detail: "Why: half-open f-file, 1 down, eval -0.50 · f4 exf4 Be2 Nc6 d4 … · depth 12, full",
                                        tone: .warning))
        XCTAssertLessThanOrEqual(line.text.count, 32)  // the 13pt message stays short; detail truncates first
        XCTAssertEqual(OverlayDrawing.toneColor(line.tone), OverlayDrawing.gambitColor)  // the gambit's amber
        XCTAssertNil(report.gambit(from: "e2", to: "e4"))
    }

    /// The hover message takes the one strip: it replaces the book-move message but not a mate threat.
    func testGambitHoverSitsInTheStatusPriority() throws {
        let report = try GambitReport.decode(Data(Self.kingsGambit.utf8))
        let gambit = StatusLine.gambit(report, try XCTUnwrap(report.gambit(from: "f2", to: "f4")))
        var options = OverlayOptions()
        OverlayMode.openings.apply(to: &options)
        options.openingHint = OpeningHint(name: "King's Pawn Game", caption: "2. Nf3",
                                          move: Opening.Move(fen: "", from: "g1", to: "f3", san: "Nf3"), side: "White",
                                          gambit: GambitHint(name: "King's Gambit", move: Opening.Move(fen: "", from: "f2", to: "f4", san: "f4")))
        func state(_ extra: String) throws -> OverlayState {
            let json = #"{"found": true, "image": [800, 800], "fen": "rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR", "pins": [], "attacked": [], "turn": "white""#
                + extra + "}"
            return OverlayState(boardRect: CGRect(x: 0, y: 0, width: 512, height: 512), flip: false,
                                analysis: try Analysis.decode(Data(json.utf8)))
        }
        let calm = try state("")
        XCTAssertEqual(StatusLine.make(calm, options: options)?.chip, "BOOK")
        XCTAssertEqual(StatusLine.make(calm, options: options, gambit: gambit), gambit)
        let threat = try state(#", "threats": [{"side": "black", "n": 1, "from": "d8", "to": "h4", "line": ["Qh4#"], "kind": "mate"}]"#)
        XCTAssertEqual(StatusLine.make(threat, options: options, gambit: gambit)?.chip, "THREAT")
    }

    func testDetailListHasEveryGambitInFull() throws {
        let report = try GambitReport.decode(Data(Self.kingsGambit.utf8))
        let lines = report.detailLines()
        XCTAssertEqual(lines.first, "⚡ #1: f4 King's Gambit · -0.50 sound · costs 0.86 vs best · depth 12, full strength")
        XCTAssert(lines.contains("    Line: f4 exf4 Be2 Nc6 d4 g5 h4 d5 Nc3 Bg7 hxg5 Qxg5"))
        XCTAssert(lines.contains { $0.contains("General principle (not engine-checked)") && $0.contains("e-pawn") })
        XCTAssert(lines.contains { $0.hasPrefix("⚡ #2: b4 off-book") })
        XCTAssertEqual(lines.count, 2 + 3 + 2 + 1)
    }

    func testNotInstalledDecodes() throws {
        let report = try GambitReport.decode(Data(#"{"state": "not installed"}"#.utf8))
        XCTAssertNil(report.gambits)
        XCTAssertEqual(report.detailLines(), [])
    }
}
