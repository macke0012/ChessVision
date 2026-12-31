import Foundation
import XCTest
@testable import ChessVisionOverlay

final class OpeningGuideTests: XCTestCase {
    // build_app.sh moves the compiled book from macos/build/openings.json into the app bundle, so read it there.
    static let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let bookURL = macos.appendingPathComponent("build/ChessVision Overlay.app/Contents/Resources/openings.json")
    static let ecoURL = macos.appendingPathComponent("openings/eco.json")

    func testOpeningBookAndEcoHints() throws {
        for url in [Self.bookURL, Self.ecoURL] where !FileManager.default.fileExists(atPath: url.path) {
            throw XCTSkip("Missing \(url.path); run macos/build_app.sh first")
        }
        let data = try Data(contentsOf: Self.bookURL)
        let book = try JSONDecoder().decode([Opening].self, from: data)
        XCTAssert(Set(book.map(\.name)).count == book.count && !book.isEmpty)
        var checked = 0
        for opening in book {
            XCTAssert(!opening.lines.isEmpty)
            for line in opening.lines {
                XCTAssert(!line.moves.isEmpty)
                for (ply, move) in line.moves.enumerated() {
                    let white = ply.isMultiple(of: 2)
                    let guide = opening.guide(fen: move.fen, turn: white ? "white" : "black")
                    guard case let .next(next, index) = guide else { return XCTFail(opening.name) }
                    XCTAssert(index == ply && next.fen == move.fen)
                    XCTAssert(guide.caption == opening.guide(fen: move.fen, turn: nil).caption)
                    guard case .turnMismatch = opening.guide(fen: move.fen, turn: white ? "black" : "white")
                    else { return XCTFail("Wrong turn accepted") }
                    checked += 1
                }
                guard case .completed = opening.guide(fen: line.end, turn: nil)
                else { return XCTFail("Missing completion for \(opening.name)") }
            }
        }
        let sicilian = try XCTUnwrap(book.first { $0.name == "Sicilian Defense" })
        let start = sicilian.lines[0].moves[0].fen
        let e4 = sicilian.lines[0].moves[1].fen
        let e4e5 = try XCTUnwrap(book.first { $0.name == "Italian Game" }).lines[0].moves[2].fen
        guard case let .next(reply, _) = sicilian.guide(fen: e4, turn: "black") else { return XCTFail() }
        XCTAssert(reply.from == "c7" && reply.to == "c5")
        guard case .offLine = sicilian.guide(fen: e4e5, turn: nil) else { return XCTFail() }
        XCTAssert(sicilian.guide(fen: start, turn: nil).caption == "1. e4")
        let alapin = try XCTUnwrap(sicilian.lines.first { $0.notation.contains("2. c3") })
        let afterC3 = alapin.moves[3].fen
        XCTAssert(sicilian.line(for: afterC3)?.notation == alapin.notation)
        XCTAssert(sicilian.guide(fen: afterC3, turn: nil).caption == "2… Nf6")

        // Automatic detection: neutral at start, detects Sicilian after 1. e4 c5, switches to Ruy Lopez on 3. Bb5.
        XCTAssert(Opening.detect(fen: Opening.startingFEN, turn: "white", current: nil, from: book) == nil)
        let afterE4C5 = sicilian.lines[0].moves[2].fen
        XCTAssert(Opening.detect(fen: afterE4C5, turn: "white", current: nil, from: book)?.name == "Sicilian Defense")
        let ruy = try XCTUnwrap(book.first { $0.name == "Ruy Lopez" })
        let italian = try XCTUnwrap(book.first { $0.name == "Italian Game" })
        let ruyBb5 = ruy.lines[0].moves[5].fen  // after 1.e4 e5 2.Nf3 Nc6 3.Bb5
        XCTAssert(Opening.detect(fen: ruyBb5, turn: "black", current: italian, from: book)?.name == "Ruy Lopez")
        XCTAssert(Opening.detect(fen: "8/8/8/8/8/8/4K3/4k3", turn: "white", current: ruy, from: book) == nil)

        // Full Lichess ECO variation + recommended next book move + sticky middlegame fallback.
        let ecoData = try Data(contentsOf: Self.ecoURL)
        let eco = try JSONDecoder().decode([String: EcoEntry].self, from: ecoData)
        XCTAssert(Opening.autoHint(fen: Opening.startingFEN, turn: "white", currentLabel: "Italian Game", eco: eco).label == nil)

        let sicilianRes = Opening.autoHint(fen: afterE4C5, turn: "white", currentLabel: nil, eco: eco)
        XCTAssert(sicilianRes.label == "Sicilian Defense" && sicilianRes.hint?.move?.san == "Nf3")

        let najdorfFEN = "rnbqkb1r/1p2pppp/p2p1n2/8/3NP3/2N5/PPP2PPP/R1BQKB1R"
        let najdorfRes = Opening.autoHint(fen: najdorfFEN, turn: "white", currentLabel: nil, eco: eco)
        XCTAssert(najdorfRes.label == "Sicilian Defense: Najdorf Variation" && najdorfRes.hint?.move?.san == "Bg5")

        let ruyRes = Opening.autoHint(fen: ruyBb5, turn: "black", currentLabel: "Italian Game", eco: eco)
        XCTAssert(ruyRes.label == "Ruy Lopez" && ruyRes.hint?.move?.san == "a6")

        let italianBc5 = "r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R"
        let evansCheck = Opening.autoHint(fen: italianBc5, turn: "white", currentLabel: nil, eco: eco)
        XCTAssert(evansCheck.hint?.gambit?.name == "Italian Game: Evans Gambit" && evansCheck.hint?.gambit?.move.san == "b4")

        let offBook22 = "r1bq1rk1/ppp2ppp/2n2n2/2bpp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1"
        let stickyRes = Opening.autoHint(fen: offBook22, turn: "white", currentLabel: "Italian Game: Giuoco Piano", eco: eco)
        XCTAssert(stickyRes.hint == nil && stickyRes.label == "Italian Game: Giuoco Piano")
        XCTAssert(Opening.autoHint(fen: "8/8/8/8/8/8/4K3/4k3", turn: "white", currentLabel: "Italian Game", eco: eco).label == nil)
        print("Passed \(checked) position checks across \(book.count) openings and \(eco.count) ECO positions")
    }
}
