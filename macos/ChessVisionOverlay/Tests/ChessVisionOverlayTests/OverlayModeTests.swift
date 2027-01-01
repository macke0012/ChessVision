import CoreGraphics
import Foundation
import XCTest
@testable import ChessVisionOverlay

final class OverlayModeTests: XCTestCase {
    /// An /analyze response with the required fields filled in; `extra` is spliced into the JSON object.
    func analysis(_ extra: String = "") throws -> Analysis {
        let json = #"{"found": true, "image": [800, 800], "fen": "r1bqkbnr/pppp1ppp/2n5/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R", "pins": [], "attacked": []"#
            + (extra.isEmpty ? "" : ", " + extra) + "}"
        return try Analysis.decode(Data(json.utf8))
    }

    func state(_ a: Analysis, stale: Bool = false) -> OverlayState {
        OverlayState(boardRect: CGRect(x: 0, y: 0, width: 512, height: 512), flip: false, analysis: a,
                     engine: a.engine, engineStale: stale)
    }

    func options(_ mode: OverlayMode) -> OverlayOptions {
        var o = OverlayOptions()
        mode.apply(to: &o)
        return o
    }

    let readyEngine = #""engine": {"state": "ready", "best_move": {"from": "f1", "to": "b5", "san": "Bb5"}, "cp": 30, "win": 0.05, "depth": 17, "elo": 800}"#

    // MARK: modes

    func testPresetsAreRecognisedAndLeftByHand() {
        for mode in OverlayMode.allCases {
            var o = options(mode)
            XCTAssertEqual(OverlayMode.matching(o), mode)
            o.showPins.toggle()
            o.showMoveSafety.toggle()
            XCTAssertNil(OverlayMode.matching(o), "\(mode) still ticked after changing switches")
        }
        // a mode overrides whatever was set before
        var o = options(.quiet)
        OverlayMode.analyse.apply(to: &o)
        XCTAssertEqual(OverlayMode.matching(o), .analyse)
    }

    func testPresetContents() {
        let openings = options(.openings), analyse = options(.analyse), quiet = options(.quiet)
        XCTAssert(openings.showOpeningMove && openings.showGambits && !openings.showBestMove && !openings.showBrilliant)
        XCTAssert(analyse.showBestMove && analyse.showBrilliant && analyse.showEvalBar && analyse.showCritical)
        XCTAssert(!quiet.showOpeningMove && !quiet.showBestMove && !quiet.showEvalBar && !quiet.showMoveSafety)
        XCTAssert(quiet.showDanger && quiet.showThreats, "Quiet still warns about danger")
    }

    func testEngineArrowPerMode() throws {
        let a = try analysis(#""turn": "white", "# + readyEngine)
        XCTAssertEqual(Suggestion.pick(state(a), options: options(.analyse)),
                       Suggestion(from: "f1", to: "b5", san: "Bb5", source: .engine, chip: "ENGINE 800"))
        XCTAssertNil(Suggestion.pick(state(a), options: options(.openings)))
        XCTAssertNil(Suggestion.pick(state(a), options: options(.quiet)))
        XCTAssertNil(Suggestion.pick(state(a, stale: true), options: options(.analyse)), "no arrow from a stale evaluation")
        let line = try XCTUnwrap(StatusLine.make(state(a), options: options(.analyse)))
        XCTAssertEqual(line.text, "Engine pick (800): Bb5")
        XCTAssertFalse(line.text.contains("Best"))
    }

    // MARK: side to move

    func testTurnModeCycles() {
        XCTAssertEqual(nextTurnMode("auto"), "white")
        XCTAssertEqual(nextTurnMode("white"), "black")
        XCTAssertEqual(nextTurnMode("black"), "auto")
        XCTAssertEqual(["auto", "white", "black"].map(turnModeTitle), ["Auto", "White", "Black"])
    }

    func testUnknownSideToMoveSaysEngineIsPausedAndNamesTheShortcut() throws {
        let a = try analysis(#""turn": null, "engine": {"state": "needs side to move"}"#)
        let line = try XCTUnwrap(StatusLine.make(state(a), options: options(.analyse)))
        XCTAssertEqual(line.chip, "PAUSED")
        XCTAssertEqual(line.text, StatusLine.pausedText)
        XCTAssert(line.detail?.contains("⌃⌥T") == true)
        XCTAssertEqual(line.tone, .paused)

        // without engine features it's still not silent about the unknown side
        var noEngine = options(.quiet)
        noEngine.showOpeningMove = false
        let quiet = try XCTUnwrap(StatusLine.make(state(a), options: noEngine))
        XCTAssertEqual(quiet.text, "Side to move unknown")
        XCTAssert(quiet.detail?.contains("⌃⌥T") == true)
    }

    func testKnownSideToMoveResumesTheEngine() throws {
        let a = try analysis(#""turn": "black", "# + readyEngine.replacingOccurrences(of: "f1", with: "g8"))
        let line = try XCTUnwrap(StatusLine.make(state(a), options: options(.analyse)))
        XCTAssertEqual(line.chip, "ENGINE 800")
        XCTAssertNotEqual(line.tone, .paused)
    }

    // MARK: one message, by priority

    func testStatusPriority() throws {
        let review = #""move_review": {"state": "ready", "san": "Nf3", "kind": "blunder", "symbol": "??", "label": "Blunder", "to": "f3", "reason": "hangs the queen", "best": {"from": "d2", "to": "d4", "san": "d4"}}"#
        let threat = #""threats": [{"side": "black", "n": 1, "from": "d8", "to": "h4", "line": ["Qh4#"], "kind": "mate"}]"#
        let critical = #""engine": {"state": "ready", "cp": 0, "win": 0, "critical": true, "loss": 2.5}"#

        var line = try XCTUnwrap(StatusLine.make(state(analysis(#""turn": "white", "# + review + ", " + threat)), options: options(.analyse)))
        XCTAssertEqual(line.chip, "THREAT")
        XCTAssertEqual(line.text, "Black threatens mate in 1")
        XCTAssert(line.announce)

        line = try XCTUnwrap(StatusLine.make(state(analysis(#""turn": "white", "# + review + ", " + critical)), options: options(.analyse)))
        XCTAssertEqual(line.chip, "ONLY MOVE")

        line = try XCTUnwrap(StatusLine.make(state(analysis(#""turn": "white", "# + review + ", " + readyEngine)), options: options(.analyse)))
        XCTAssertEqual(line.chip, "??")
        XCTAssertEqual(line.text, "Nf3 Blunder")
        XCTAssertEqual(line.detail, "hangs the queen · Best was d4")
        XCTAssertEqual(line.tone, .danger)

        let check = #""attacked": [{"square": "e1", "piece": "K", "attackers": ["b4"], "defenders": 0, "level": "danger", "reason": "check"}]"#
        let json = #"{"found": true, "image": [8, 8], "fen": "8/8/8/8/1b6/8/8/4K3", "pins": [], "turn": "white", "# + check + "}"
        line = try XCTUnwrap(StatusLine.make(state(Analysis.decode(Data(json.utf8))), options: options(.quiet)))
        XCTAssertEqual(line.chip, "CHECK")
        XCTAssertEqual(line.text, "White is in check")
    }

    func testHoverSummaryOutranksSuggestion() throws {
        let a = try analysis(#""turn": "white", "# + readyEngine)
        let hover = try JSONDecoder().decode(MoveSafety.self, from: Data(#"""
        {"square": "f3", "piece": "N", "moves": [
          {"to": "g5", "san": "Ng5", "kind": "safe", "delta": 0}, {"to": "h4", "san": "Nh4", "kind": "safe", "delta": 0},
          {"to": "e5", "san": "Nxe5", "kind": "wins", "delta": 1}, {"to": "d4", "san": "Nd4", "kind": "blunder", "delta": -3},
          {"to": "g1", "san": "Ng1", "kind": "trade", "delta": 0}]}
        """#.utf8))
        let line = try XCTUnwrap(StatusLine.make(state(a), options: options(.analyse), hover: hover))
        XCTAssertEqual(line.text, "3 safe, 1 equal trade, 1 loses material")
    }

    func testForcedMateIsTheSuggestion() throws {
        let a = try analysis(#""turn": "white", "mates": [{"side": "white", "n": 1, "from": "h5", "to": "f7", "line": ["Qxf7#"]}], "# + readyEngine)
        let s = try XCTUnwrap(Suggestion.pick(state(a), options: options(.analyse)))
        XCTAssertEqual(s.source, .mate)
        XCTAssertEqual(s.chip, "M1")
        XCTAssertEqual(StatusLine.make(state(a), options: options(.analyse))?.text, "Mate in 1: Qxf7#")
    }

    // MARK: colour paired with words

    func testWinGain() throws {
        func piece(_ p: String, _ sq: String, attackers: [String], defenders: Int) throws -> Analysis.AttackedPiece {
            let json = #"{"square": "\#(sq)", "piece": "\#(p)", "attackers": \#(attackers), "defenders": \#(defenders), "level": "danger", "reason": "x"}"#
            return try JSONDecoder().decode(Analysis.AttackedPiece.self, from: Data(json.utf8))
        }
        let fen = "8/8/8/3q4/4P3/8/8/8"
        XCTAssertEqual(winGain(try piece("n", "c6", attackers: [], defenders: 0), fen: fen), 3)
        XCTAssertEqual(winGain(try piece("q", "d5", attackers: ["e4"], defenders: 1), fen: fen), 8)  // queen for a pawn
        XCTAssertNil(winGain(try piece("p", "d5", attackers: ["e4"], defenders: 1), fen: fen))
    }

    func testMateTextSaysWhoWins() throws {
        let engine = try analysis(#""engine": {"state": "ready", "mate": 0, "win": 1}"#).engine
        XCTAssertEqual(engine?.text, "White wins")
        XCTAssertEqual(try analysis(#""engine": {"state": "ready", "mate": -2, "win": -1}"#).engine?.text, "M2")
    }

    // MARK: VoiceOver

    func testAnnouncerSpeaksEachMessageOnceAndRateLimits() {
        var announcer = Announcer(minInterval: 2)
        let t0 = Date()
        XCTAssertTrue(announcer.shouldAnnounce("Threat", at: t0))
        XCTAssertFalse(announcer.shouldAnnounce("Threat", at: t0.addingTimeInterval(5)), "same message twice")
        XCTAssertTrue(announcer.shouldAnnounce("Blunder", at: t0.addingTimeInterval(5)))
        XCTAssertFalse(announcer.shouldAnnounce("Only move", at: t0.addingTimeInterval(6)), "within the interval")
        XCTAssertTrue(announcer.shouldAnnounce("Only move", at: t0.addingTimeInterval(7.5)))
    }
}
