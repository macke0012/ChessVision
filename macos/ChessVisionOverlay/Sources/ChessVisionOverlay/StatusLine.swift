import Foundation

/// The one move the overlay suggests: the only solid arrow, with a chip naming its source.
struct Suggestion: Equatable {
    enum Source: Equatable { case mate, book, brilliant, engine }
    var from: String
    var to: String
    var san: String?
    var source: Source
    var chip: String

    static func bookMove(_ a: Analysis, options: OverlayOptions) -> Opening.Move? {
        if let move = options.openingHint?.move { return move }
        if let fen = a.fen, case let .next(move, _)? = options.opening?.guide(fen: fen, turn: a.turn) { return move }
        return nil
    }

    /// Priority: forced mate › book move › brilliant sacrifice › engine pick.
    static func pick(_ state: OverlayState, options: OverlayOptions) -> Suggestion? {
        let a = state.analysis
        if options.showMates, let turn = a.turn, let m = (a.mates ?? []).first(where: { $0.side == turn }) {
            return Suggestion(from: m.from, to: m.to, san: m.line.first, source: .mate, chip: "M\(m.n)")
        }
        if options.showOpeningMove, let move = bookMove(a, options: options) {
            return Suggestion(from: move.from, to: move.to, san: move.san, source: .book, chip: "BOOK")
        }
        let ready = !state.engineStale && a.turn != nil && state.engine?.state == "ready" ? state.engine : nil
        if options.showBrilliant, let m = ready?.brilliantMove {
            return Suggestion(from: m.from, to: m.to, san: m.san, source: .brilliant, chip: "!!")
        }
        if options.showBestMove, let m = ready?.bestMove {
            return Suggestion(from: m.from, to: m.to, san: m.san, source: .engine,
                              chip: ready?.elo.map { "ENGINE \($0)" } ?? "ENGINE")
        }
        return nil
    }
}

/// What a "piece you can win" ring is worth: the piece's value, less the cheapest attacker when
/// it's defended. Nil when that comes to nothing (the ring then has a bare "+").
func winGain(_ piece: Analysis.AttackedPiece, fen: String?) -> Int? {
    let values: [Character: Int] = ["p": 1, "n": 3, "b": 3, "r": 5, "q": 9, "k": 0]
    guard let value = piece.piece.lowercased().first.flatMap({ values[$0] }) else { return nil }
    if piece.defenders == 0 { return value > 0 ? value : nil }
    let board = fen.map(pieceMap) ?? [:]
    let cheapest = piece.attackers.compactMap { board[$0].flatMap { values[Character($0.lowercased())] } }.min()
    guard let cheapest, value - cheapest > 0 else { return nil }
    return value - cheapest
}

/// The single message in the strip above the board: a chip, one line, and muted detail.
/// Priority: threat › only move › hover (gambit square or piece) › engine paused › move review › suggestion › opening › side to move.
struct StatusLine: Equatable {
    enum Tone: Equatable { case danger, suggestion, good, warning, info, paused }
    var chip: String
    var text: String
    var detail: String?
    var tone: Tone
    var announce = false   // worth a VoiceOver announcement

    var spoken: String { [text, detail].compactMap { $0 }.joined(separator: ". ") }

    static let pausedText = "Engine paused: side to move unknown"
    static let pausedDetail = "Press ⌃⌥T to set White or Black"

    /// The mouse over the square where a gambit is shown: its rank, eval and why, in the gambit's amber.
    static func gambit(_ report: GambitReport, _ g: GambitReport.Gambit) -> StatusLine {
        let line = g.line.prefix(5).joined(separator: " ") + (g.line.count > 5 ? " …" : "")
        let strength = report.settings?.strength.components(separatedBy: " (").first ?? "full"
        return StatusLine(chip: "⚡ #\(g.rank)/\(report.gambits?.count ?? 1)",
                          text: "\(g.name ?? "Off-book") \(g.san) \(g.eval.text) \(g.verdict)",
                          detail: "Why: \(g.why) · \(line) · depth \(g.depth), \(strength)", tone: .warning)
    }

    static func make(_ state: OverlayState, options: OverlayOptions, hover: MoveSafety? = nil,
                     gambit: StatusLine? = nil) -> StatusLine? {
        let a = state.analysis
        if options.showThreats, let t = a.threats?.first {
            return StatusLine(chip: "THREAT", text: "\(t.side.capitalized) threatens mate in \(t.n)",
                              detail: t.line.joined(separator: " "), tone: .danger, announce: true)
        }
        if options.showDanger, let king = a.attacked.first(where: { $0.reason == "check" }) {
            let side = king.piece == "K" ? "White" : "Black"
            return StatusLine(chip: "CHECK", text: "\(side) is in check", detail: nil, tone: .danger, announce: true)
        }
        if options.showCritical, !state.engineStale, let e = state.engine, e.critical == true, let turn = a.turn {
            return StatusLine(chip: "ONLY MOVE", text: "\(turn.capitalized) has only one good move",
                              detail: e.loss.map { String(format: "The next best gives away about %.1f", $0) },
                              tone: .danger, announce: true)
        }
        if let gambit { return gambit }
        if let hover {
            let safe = hover.moves.filter { !["trade", "blunder"].contains($0.kind) }.count
            let trades = hover.moves.filter { $0.kind == "trade" }.count
            let losses = hover.moves.filter { $0.kind == "blunder" }.count
            var parts: [String] = []
            if safe > 0 { parts.append("\(safe) safe") }
            if trades > 0 { parts.append("\(trades) equal trade\(trades == 1 ? "" : "s")") }
            if losses > 0 { parts.append("\(losses) lose\(losses == 1 ? "s" : "") material") }
            let text = parts.isEmpty ? "No legal moves" : parts.joined(separator: ", ")
            return StatusLine(chip: "MOVES", text: text, detail: "From \(hover.square) · ✓ safe  = trade  ✕ loses", tone: .info)
        }
        let engineWanted = options.showBestMove || options.showBrilliant || options.showEvalBar || options.showCritical
        let bookMove = options.showOpeningMove ? Suggestion.bookMove(a, options: options) : nil
        if engineWanted, a.turn == nil, state.engine?.state == "needs side to move", bookMove == nil {
            return StatusLine(chip: "PAUSED", text: pausedText, detail: pausedDetail, tone: .paused)
        }
        if options.showMoveReview, let r = a.moveReview, r.state == "ready", let san = r.san, let label = r.label,
           let symbol = r.symbol {
            let tone: Tone
            switch r.kind {
            case "brilliant": tone = .suggestion
            case "inaccuracy": tone = .warning
            case "mistake", "blunder": tone = .danger
            default: tone = .good
            }
            let detail = [r.reason, r.best.map { "Best was \($0.san)" }].compactMap { $0 }.filter { !$0.isEmpty }
            return StatusLine(chip: symbol, text: "\(san) \(label)", detail: detail.isEmpty ? nil : detail.joined(separator: " · "),
                              tone: tone, announce: true)
        }

        let openingName = options.openingHint?.name ?? options.openingLabel ?? options.opening?.name
        var notes: [String] = []
        if let name = openingName { notes.append(name) }
        if options.showGambits, let g = options.openingHint?.gambit { notes.append("⚡ Gambit: \(g.name) (\(g.move.san))") }
        let notesText = notes.isEmpty ? nil : notes.joined(separator: " · ")

        if let s = Suggestion.pick(state, options: options) {
            let san = s.san ?? "\(s.from)→\(s.to)"
            let text: String
            switch s.source {
            case .mate: text = "Mate in \(s.chip.dropFirst()): \(san)"
            case .book: text = "Book move: \(san)"
            case .brilliant: text = "Brilliant sacrifice: \(san)"
            case .engine: text = "Engine pick\(state.engine?.elo.map { " (\($0))" } ?? ""): \(san)"
            }
            return StatusLine(chip: s.chip, text: text, detail: notesText, tone: .suggestion)
        }
        if let name = openingName {
            var detail = notes.dropFirst().joined(separator: " · ")
            if let fen = a.fen, let guide = options.opening?.guide(fen: fen, turn: a.turn) {
                detail = [guide.caption, detail].filter { !$0.isEmpty }.joined(separator: " · ")
            } else if options.openingHint == nil {
                detail = "Left the book"
            }
            return StatusLine(chip: "OPENING", text: name, detail: detail.isEmpty ? nil : detail, tone: .info)
        }
        guard options.showTurn else { return nil }
        if let turn = a.turn {
            let eval = state.engine?.state == "ready" && !state.engineStale ? state.engine.map(\.text) : nil
            return StatusLine(chip: turn.uppercased(), text: "\(turn.capitalized) to move", detail: eval, tone: .info)
        }
        return StatusLine(chip: "?", text: "Side to move unknown", detail: pausedDetail, tone: .paused)
    }
}

/// Rate-limits VoiceOver announcements so a flickering recognition doesn't repeat them:
/// a message is spoken once, and at most one message every `minInterval` seconds.
struct Announcer {
    var minInterval: TimeInterval = 2
    private var lastText: String?
    private var lastTime = Date.distantPast

    mutating func shouldAnnounce(_ text: String, at now: Date = Date()) -> Bool {
        guard text != lastText, now.timeIntervalSince(lastTime) >= minInterval else { return false }
        lastText = text
        lastTime = now
        return true
    }
}
