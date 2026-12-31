import Foundation

/// Positions are compiled with python-chess at build time. Matching the whole
/// placement keeps the guide synchronized after undo, replay and transpositions.
struct EcoEntry: Decodable {
    let n: String      // opening or variation name
    let m: [String]?   // [from, to, san] continuation ranked by Stockfish + Lichess frequency
    let p: Int?        // 0-based ply of the next move
    let t: String?     // "white" or "black"
    let g: [String]?   // [from, to, san, gambitName] when a sound gambit move is available
}

struct GambitHint: Equatable {
    let name: String
    let move: Opening.Move
}

struct OpeningHint: Equatable {
    let name: String
    let caption: String?
    let move: Opening.Move?
    let side: String?
    let gambit: GambitHint?
}

struct Opening: Decodable {
    struct Move: Decodable, Equatable {
        let fen: String
        let from: String
        let to: String
        let san: String
    }

    struct Line: Decodable {
        let moves: [Move]
        let end: String

        var notation: String {
            moves.enumerated().map { index, move in
                index.isMultiple(of: 2) ? "\(index / 2 + 1). \(move.san)" : move.san
            }.joined(separator: " ")
        }
    }

    enum Guide {
        case next(Move, ply: Int)
        case completed
        case offLine
        case turnMismatch

        var caption: String {
            switch self {
            case let .next(move, ply):
                return "\(ply / 2 + 1)\(ply.isMultiple(of: 2) ? "." : "…") \(move.san)"
            case .completed: return "Line complete"
            case .offLine: return "Off line"
            case .turnMismatch: return "Check side to move"
            }
        }
    }

    let group: String
    let name: String
    let lines: [Line]

    static let startingFEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR"

    static let book: [Opening] = {
        guard let url = Bundle.main.url(forResource: "openings", withExtension: "json") else { return [] }
        do {
            return try JSONDecoder().decode([Opening].self, from: Data(contentsOf: url))
        } catch {
            NSLog("Could not read the opening guide: %@", error.localizedDescription)
            return []
        }
    }()

    static let eco: [String: EcoEntry] = {
        guard let url = Bundle.main.url(forResource: "eco", withExtension: "json") else { return [:] }
        do {
            return try JSONDecoder().decode([String: EcoEntry].self, from: Data(contentsOf: url))
        } catch {
            NSLog("Could not read the ECO table: %@", error.localizedDescription)
            return [:]
        }
    }()

    func guide(fen: String, turn: String?) -> Guide {
        for line in lines {
            if let ply = line.moves.firstIndex(where: { $0.fen == fen }) {
                // A static board may have no last-move highlight. The line itself
                // supplies the turn in that case, but never override a known turn.
                if let turn, turn != (ply.isMultiple(of: 2) ? "white" : "black") {
                    return .turnMismatch
                }
                return .next(line.moves[ply], ply: ply)
            }
        }
        return lines.contains(where: { $0.end == fen }) ? .completed : .offLine
    }

    func line(for fen: String?) -> Line? {
        guard let fen else { return lines.first }
        return lines.first { line in
            line.end == fen || line.moves.contains { $0.fen == fen }
        } ?? lines.first
    }

    /// Detects the matching opening for a live position, keeping `current` while still in line and
    /// switching automatically when play enters another opening (or returning nil once off-book).
    static func detect(fen: String, turn: String?, current: Opening?, from book: [Opening] = Opening.book) -> Opening? {
        guard fen != startingFEN else { return nil }
        func isNext(_ opening: Opening) -> Bool {
            if case .next = opening.guide(fen: fen, turn: turn) { return true }
            return false
        }
        func isInBook(_ opening: Opening) -> Bool {
            switch opening.guide(fen: fen, turn: turn) {
            case .next, .completed: return true
            case .offLine, .turnMismatch: return false
            }
        }
        if let current, isInBook(current) { return current }
        let matches = book.filter(isInBook)
        return matches.first(where: isNext) ?? matches.first
    }

    static func pieceCount(in fen: String) -> Int {
        fen.split(separator: " ").first?.reduce(0) { $0 + ($1.isLetter ? 1 : 0) } ?? 0
    }

    /// Resolves both the variation name and the recommended next book move across the full Lichess ECO book.
    static func autoHint(fen: String, turn: String?, currentLabel: String?,
                         eco: [String: EcoEntry] = Opening.eco) -> (hint: OpeningHint?, label: String?) {
        guard fen != startingFEN else { return (nil, nil) }
        if let entry = eco[fen] {
            let turnMatches = turn == nil || entry.t == nil || turn == entry.t
            let gambit: GambitHint? = {
                guard turnMatches, let g = entry.g, g.count == 4 else { return nil }
                return GambitHint(name: g[3], move: Move(fen: fen, from: g[0], to: g[1], san: g[2]))
            }()
            if let m = entry.m, m.count == 3, turnMatches {
                let caption = entry.p.map { "\($0 / 2 + 1)\($0.isMultiple(of: 2) ? "." : "…") \(m[2])" } ?? m[2]
                let move = Move(fen: fen, from: m[0], to: m[1], san: m[2])
                let side = entry.t?.capitalized ?? entry.p.map { $0.isMultiple(of: 2) ? "White" : "Black" }
                return (OpeningHint(name: entry.n, caption: caption, move: move, side: side, gambit: gambit), entry.n)
            }
            if entry.m == nil {
                return (OpeningHint(name: entry.n, caption: "Line complete", move: nil, side: turn?.capitalized, gambit: gambit), entry.n)
            }
            return (gambit.map { OpeningHint(name: entry.n, caption: nil, move: nil, side: turn?.capitalized, gambit: $0) }, entry.n)
        }
        let sticky = (currentLabel != nil && pieceCount(in: fen) >= 18) ? currentLabel : nil
        return (nil, sticky)
    }
}
