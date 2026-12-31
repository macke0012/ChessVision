import AppKit

struct OverlayOptions {
    var showPins = true
    var showDanger = true        // attacked and undefended, attacked by a cheaper piece, or check
    var showDefended = false     // attacked but defended
    var showAttackerArrows = true
    var showMates = true         // forced mates in 1 or 2 for the side to move
    var showThreats = true       // mates the opponent threatens if it were their move
    var showTurn = true          // "White to move" label above the board
    var showMoveSafety = true    // rate the squares a hovered piece can move to
    var showForks = true         // forks for the side to move, and the opponent's fork threats
    var showEvalBar = true       // Stockfish evaluation beside the board
    var showBestMove = false
    var bestMoveElo: Int? = 800
    var showBrilliant = false    // highlight Chess.com-style sacrifices with "!!" (quiet on normal moves)
    var showMoveReview = false   // classify the move just played (blunder, mistake, good, best, brilliant...)
    var showGambits = false      // highlight when a Lichess ECO gambit move is available
    var opening: Opening?
    var openingHint: OpeningHint? // automatic Lichess ECO hint (variation + next book move)
    var openingLabel: String?    // recognized opening name shown in the status strip
    var showCritical = true      // warn when the side to move has only one good move (Stockfish)
}

/// The squares a hovered (or dragged) piece can move to, rated.
struct HoverState {
    var fen: String
    var boardRect: CGRect
    var flip: Bool
    var safety: MoveSafety
}

struct OverlayState {
    var boardRect: CGRect        // where the board is, in the drawing's top-left-origin coordinates
    var flip: Bool               // board shown from Black's side
    var analysis: Analysis
    var engine: Analysis.Engine? = nil  // the evaluation to show (may be the previous position's while Stockfish thinks)
    var engineStale = false             // `engine` belongs to the previous position
    var canvasWidth: CGFloat = 0        // width of the drawing area (0 = unknown), to keep the eval bar on it
    var canvasHeight: CGFloat = 0       // height of the drawing area (0 = unknown), for bottom-edge placement
}

/// Draws the annotations over a board. Expects a flipped (top-left origin) graphics context,
/// which both the overlay view and the --render test provide.
enum OverlayDrawing {
    static let openingColor = NSColor(srgbRed: 1, green: 0.83, blue: 0.27, alpha: 1)
    static let best = NSColor(srgbRed: 0.19, green: 0.91, blue: 0.98, alpha: 1)
    static let brilliant = NSColor(srgbRed: 0.10, green: 0.67, blue: 0.64, alpha: 1)
    static let gambitColor = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.12, alpha: 1)
    static let great = NSColor(srgbRed: 0.36, green: 0.55, blue: 0.78, alpha: 1)
    static let goodMove = NSColor(srgbRed: 0.44, green: 0.72, blue: 0.28, alpha: 1)
    static let inaccuracy = NSColor(srgbRed: 0.96, green: 0.76, blue: 0.24, alpha: 1)
    static let mistake = NSColor(srgbRed: 0.92, green: 0.55, blue: 0.16, alpha: 1)
    static let blunderMove = NSColor(srgbRed: 0.85, green: 0.20, blue: 0.19, alpha: 1)
    static let threatened = NSColor(calibratedRed: 0.93, green: 0.16, blue: 0.16, alpha: 0.95)  // in danger / your piece
    static let canWin = NSColor(calibratedRed: 0.10, green: 0.55, blue: 0.95, alpha: 0.95)      // opponent piece you can win
    static let defended = NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.0, alpha: 0.95)
    static let pin = NSColor(calibratedRed: 0.58, green: 0.25, blue: 0.95, alpha: 0.95)
    static let mate = NSColor(calibratedRed: 0.10, green: 0.78, blue: 0.30, alpha: 0.95)
    static let threat = NSColor(calibratedRed: 0.80, green: 0.05, blue: 0.20, alpha: 0.95)
    static let fork = NSColor(calibratedRed: 0.91, green: 0.21, blue: 0.56, alpha: 0.95)
    static let critical = NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.0, alpha: 0.95)

    static func squareRect(_ name: String, in board: CGRect, flip: Bool) -> CGRect? {
        let chars = Array(name.unicodeScalars)
        guard chars.count == 2 else { return nil }
        let file = Int(chars[0].value) - 97   // a...h
        let rank = Int(chars[1].value) - 49   // 1...8
        guard (0..<8).contains(file), (0..<8).contains(rank) else { return nil }
        let col = flip ? 7 - file : file
        let row = flip ? rank : 7 - rank
        let w = board.width / 8, h = board.height / 8
        return CGRect(x: board.minX + CGFloat(col) * w, y: board.minY + CGFloat(row) * h, width: w, height: h)
    }

    static let safe = NSColor(calibratedRed: 0.15, green: 0.75, blue: 0.30, alpha: 1)
    static let trade = NSColor(calibratedRed: 0.97, green: 0.78, blue: 0.10, alpha: 1)
    static let blunder = NSColor(calibratedRed: 0.93, green: 0.16, blue: 0.16, alpha: 1)

    /// Square under a point, or nil outside the board.
    static func square(at point: CGPoint, in board: CGRect, flip: Bool) -> String? {
        guard board.contains(point) else { return nil }
        let col = min(7, max(0, Int((point.x - board.minX) / (board.width / 8))))
        let row = min(7, max(0, Int((point.y - board.minY) / (board.height / 8))))
        let file = flip ? 7 - col : col
        let rank = flip ? row : 7 - row
        guard let letter = UnicodeScalar(97 + file) else { return nil }
        return "\(Character(letter))\(rank + 1)"
    }

    /// Hover tracker: tint every square the piece can move to (green safe, yellow equal trade,
    /// red loses material), with a dot (or a ring on captures) and the material change.
    static func drawHover(_ hover: HoverState) {
        let board = hover.boardRect
        let cell = board.width / 8
        let line = max(2, cell * 0.05)
        func rect(_ square: String) -> CGRect? { squareRect(square, in: board, flip: hover.flip) }

        if let from = rect(hover.safety.square) {
            let ring = NSBezierPath(roundedRect: from.insetBy(dx: line, dy: line), xRadius: cell * 0.1, yRadius: cell * 0.1)
            ring.lineWidth = line
            NSColor.white.withAlphaComponent(0.95).setStroke()
            ring.stroke()
        }
        var labels: [() -> Void] = []
        for option in hover.safety.moves {
            guard let r = rect(option.to) else { continue }
            let color: NSColor
            switch option.kind {
            case "blunder": color = blunder
            case "trade": color = trade
            default: color = safe   // safe, wins, mate
            }
            color.withAlphaComponent(0.30).setFill()
            NSBezierPath(rect: r).fill()
            if option.san.contains("x") {   // capture: ring around the piece being taken
                let ring = NSBezierPath(ovalIn: r.insetBy(dx: cell * 0.07, dy: cell * 0.07))
                ring.lineWidth = cell * 0.08
                color.withAlphaComponent(0.85).setStroke()
                ring.stroke()
            } else {
                let d = cell * 0.30
                color.withAlphaComponent(0.9).setFill()
                NSBezierPath(ovalIn: CGRect(x: r.midX - d / 2, y: r.midY - d / 2, width: d, height: d)).fill()
            }
            let text: String? = option.kind == "mate" ? "#"
                : option.delta != 0 ? String(format: "%+d", option.delta)
                : option.kind == "trade" ? "=" : nil
            if let text {
                let size = max(9, cell * 0.18)
                labels.append { label(text, at: CGPoint(x: r.maxX - size * 2.0 - line, y: r.maxY - size * 1.45 - line), size: size, color: color) }
            }
        }
        labels.forEach { $0() }
    }

    struct Animation {
        var boardAlpha: CGFloat = 1
        var reviewProgress: CGFloat = 1
        var suggestionProgress: CGFloat = 1
        var evalWin: Double? = nil
    }

    static func draw(_ state: OverlayState, options: OverlayOptions, anim: Animation = Animation()) {
        let board = state.boardRect
        let a = state.analysis
        let cell = board.width / 8
        let line = max(2, cell * 0.043)
        let labelSize = min(16, max(9, cell * 0.16))
        func rect(_ square: String) -> CGRect? { squareRect(square, in: board, flip: state.flip) }
        var labels: [() -> Void] = []  // drawn last, so arrows never cover them

        NSGraphicsContext.saveGraphicsState()
        if anim.boardAlpha < 1 {
            NSGraphicsContext.current?.cgContext.setAlpha(anim.boardAlpha)
        }

        if options.showEvalBar, let engine = state.engine, engine.state != "not installed" {
            drawEvalBar(engine, displayWin: anim.evalWin, stale: state.engineStale, board: board, flip: state.flip, maxX: state.canvasWidth)
        }

        // critical move (Stockfish): only one move keeps the evaluation. An orange frame around the
        // board and a warning above its right corner; the move itself is not shown.
        if options.showCritical, let engine = state.engine, !state.engineStale, engine.critical == true, let turn = a.turn {
            let frame = NSBezierPath(roundedRect: board.insetBy(dx: -line * 0.5, dy: -line * 0.5), xRadius: cell * 0.05, yRadius: cell * 0.05)
            frame.lineWidth = line
            critical.setStroke()
            frame.stroke()
            let text = "Critical · \(turn.capitalized)"
            let size = max(10, cell * 0.2)
            let y = board.minY >= size * 1.8 ? board.minY - size * 1.7 : board.minY + line
            labels.append { label(text, at: CGPoint(x: board.maxX - pillWidth(text, size: size), y: y), size: size, color: critical) }
        }

        // attacked pieces. With the side to move known: its pieces in danger are threatened (red),
        // the opponent's pieces in danger can be won (blue). Unknown: all red.
        for piece in a.attacked {
            let isDanger = piece.level == "danger"
            guard isDanger ? options.showDanger : options.showDefended, let target = rect(piece.square) else { continue }
            let pieceIsWhite = piece.piece.uppercased() == piece.piece
            var color = defended
            if isDanger {
                if let turn = a.turn { color = (turn == "white") == pieceIsWhite ? threatened : canWin } else { color = threatened }
            }
            if isDanger && options.showAttackerArrows {
                for attacker in piece.attackers {
                    guard let from = rect(attacker) else { continue }
                    arrow(from: center(from), to: center(target), stopShort: cell * 0.42, width: line * 0.8,
                          color: color.withAlphaComponent(0.6))
                }
            }
            let ring = NSBezierPath(roundedRect: target.insetBy(dx: line, dy: line), xRadius: cell * 0.12, yRadius: cell * 0.12)
            color.withAlphaComponent(0.09).setFill()
            ring.fill()
            ring.lineWidth = line
            color.setStroke()
            ring.stroke()
        }

        // pins: dashed line pinner -> king through the pinned piece, dashed circle and a label
        if options.showPins {
            for p in a.pins {
                guard let pinned = rect(p.pinned), let pinner = rect(p.pinner), let king = rect(p.king) else { continue }
                let path = NSBezierPath()
                path.move(to: center(pinner))
                path.line(to: center(king))
                path.lineWidth = line
                path.lineCapStyle = .round
                path.setLineDash([cell * 0.16, cell * 0.10], count: 2, phase: 0)
                pin.withAlphaComponent(0.75).setStroke()
                path.stroke()

                let circle = NSBezierPath(ovalIn: pinned.insetBy(dx: cell * 0.06, dy: cell * 0.06))
                circle.lineWidth = line
                circle.setLineDash([cell * 0.10, cell * 0.06], count: 2, phase: 0)
                pin.setStroke()
                circle.stroke()
                labels.append { label("PIN", at: CGPoint(x: pinned.minX + line, y: pinned.minY + line), size: labelSize, color: pin) }
            }
        }

        // opponent's mate threats: dashed arrow + label
        if options.showThreats {
            for t in a.threats ?? [] {
                guard let from = rect(t.from), let to = rect(t.to) else { continue }
                arrow(from: center(from), to: center(to), stopShort: cell * 0.30, width: line * 1.1,
                      color: threat.withAlphaComponent(0.85), dashed: true)
                let text = t.n == 1 ? "THREAT #" : "THREAT M\(t.n)"
                labels.append { label(text, at: CGPoint(x: to.minX + line, y: to.maxY - labelSize * 1.5 - line), size: labelSize, color: threat) }
            }
        }

        // forks: an arrow to the forking square, thin dashed lines on to the pieces it hits, and
        // "FORK +N" (N = material it should win). The opponent's forks (if it were their move) are
        // dashed and labelled "THREAT FORK".
        if options.showForks {
            let forks = (a.forks ?? []).map { ($0, false) } + (a.forkThreats ?? []).map { ($0, true) }
            for (f, isThreat) in forks {
                guard let from = rect(f.from), let to = rect(f.to) else { continue }
                arrow(from: center(from), to: center(to), stopShort: cell * 0.30, width: line * (isThreat ? 1.0 : 1.2),
                      color: fork.withAlphaComponent(isThreat ? 0.8 : 0.95), dashed: isThreat)
                for target in f.targets {
                    guard let t = rect(target) else { continue }
                    arrow(from: center(to), to: center(t), stopShort: cell * 0.36, width: line * 0.6,
                          color: fork.withAlphaComponent(0.55), dashed: true)
                }
                let side = a.turn == nil ? (f.side == "white" ? "W " : "B ") : ""
                let text = isThreat ? "THREAT FORK" : "\(side)FORK +\(f.gain)"
                labels.append { label(text, at: CGPoint(x: to.minX + line, y: to.maxY - labelSize * 1.5 - line), size: labelSize, color: fork) }
            }
        }

        // forced mates for the side to move (both sides when it's unknown): solid green arrow + M1/M2
        if options.showMates {
            for m in a.mates ?? [] {
                guard let from = rect(m.from), let to = rect(m.to) else { continue }
                arrow(from: center(from), to: center(to), stopShort: cell * 0.30, width: line * 1.4, color: mate)
                let side = a.turn == nil ? (m.side == "white" ? "W " : "B ") : ""
                labels.append { label("\(side)M\(m.n)", at: CGPoint(x: to.maxX - labelSize * 2.6 - line, y: to.minY + line), size: labelSize, color: mate) }
            }
        }

        // A single status strip keeps the move name away from the pieces.
        let manualGuide = a.fen.flatMap { options.opening?.guide(fen: $0, turn: a.turn) }
        let autoHint = options.openingHint
        let bookMove: Opening.Move? = {
            if let move = autoHint?.move { return move }
            if case let .next(move, _) = manualGuide { return move }
            return nil
        }()
        let readyEngine = !state.engineStale && a.turn != nil && state.engine?.state == "ready" ? state.engine : nil
        let brilliantMove = options.showBrilliant ? readyEngine?.brilliantMove : nil
        let engineMove = options.showBestMove ? readyEngine?.bestMove : nil
        let suggestion: (from: String, to: String, color: NSColor, engineLabel: String?, badge: String?, highlightSquares: Bool)?
        if let move = bookMove {
            suggestion = (move.from, move.to, openingColor, nil, nil, false)
        } else if let move = brilliantMove {
            suggestion = (move.from, move.to, brilliant, "!!  \(move.san) (\(move.from)→\(move.to))", "!!", true)
        } else if let move = engineMove {
            let eloTag = state.engine?.elo.map { " (\($0))" } ?? ""
            suggestion = (move.from, move.to, best, "Best\(eloTag)  \(move.san)", nil, false)
        } else {
            suggestion = nil
        }
        if let suggestion, let from = rect(suggestion.from), let to = rect(suggestion.to) {
            let sProg = easeOutCubic(min(1, max(0, anim.suggestionProgress)))
            if suggestion.highlightSquares {
                if sProg < 0.9 {
                    let expand = cell * 0.16 * sProg
                    for sqRect in [from, to] {
                        let pulse = NSBezierPath(roundedRect: sqRect.insetBy(dx: -expand, dy: -expand),
                                                 xRadius: cell * 0.14, yRadius: cell * 0.14)
                        pulse.lineWidth = max(1.5, line * (1.1 - 0.5 * sProg))
                        suggestion.color.withAlphaComponent((1 - sProg) * 0.65).setStroke()
                        pulse.stroke()
                    }
                }
                for sqRect in [from, to] {
                    let ring = NSBezierPath(roundedRect: sqRect.insetBy(dx: line * 0.7, dy: line * 0.7),
                                            xRadius: cell * 0.12, yRadius: cell * 0.12)
                    suggestion.color.withAlphaComponent(0.16 * sProg).setFill()
                    ring.fill()
                    ring.lineWidth = line * 1.15
                    suggestion.color.withAlphaComponent(0.95 * sProg).setStroke()
                    ring.stroke()
                }
            }
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
            shadow.shadowBlurRadius = line * 0.75
            shadow.shadowOffset = .zero
            shadow.set()
            arrow(from: center(from), to: center(to), stopShort: cell * 0.19, width: line * 1.65,
                  color: suggestion.color, progress: sProg)
            NSGraphicsContext.restoreGraphicsState()
            if let badge = suggestion.badge {
                let badgeScale = popScale(t: min(1, sProg / 0.85))
                labels.append {
                    label(badge, at: CGPoint(x: to.maxX - pillWidth(badge, size: labelSize) - line * 0.5, y: to.minY + line * 0.5),
                          size: labelSize, color: suggestion.color, scale: badgeScale, alpha: sProg)
                }
            }
        }
        var gambitCallout: String?
        if options.showGambits, let gambit = autoHint?.gambit,
           let gFrom = rect(gambit.move.from), let gTo = rect(gambit.move.to) {
            let sProg = easeOutCubic(min(1, max(0, anim.suggestionProgress)))
            let sameAsPrimary = suggestion?.from == gambit.move.from && suggestion?.to == gambit.move.to
            if !sameAsPrimary {
                arrow(from: center(gFrom), to: center(gTo), stopShort: cell * 0.24, width: line * 1.2,
                      color: gambitColor.withAlphaComponent(0.92), dashed: true, progress: sProg)
            }
            let badgeText = "GAMBIT"
            let gSize = max(8.5, labelSize * 0.78)
            let onBottom = (suggestion?.badge != nil && suggestion?.to == gambit.move.to)
            let gBadgeY = onBottom ? gTo.maxY - gSize * 1.5 - line * 0.5 : gTo.minY + line * 0.5
            labels.append {
                label(badgeText, at: CGPoint(x: gTo.minX + line * 0.5, y: gBadgeY),
                      size: gSize, color: gambitColor, textColor: .black, scale: popScale(t: sProg), alpha: sProg)
            }
            gambitCallout = "\u{26A1} Gambit: \(gambit.name) (\(gambit.move.san))"
        }
        var reviewText: String?
        var reviewColor: NSColor?
        var reviewReasonLine: (text: String, color: NSColor, alpha: CGFloat, offsetY: CGFloat)?
        if options.showMoveReview, let review = a.moveReview, review.state == "ready",
           let toSq = review.to, let target = rect(toSq), let symbol = review.symbol, let kind = review.kind {
            let color = reviewBadgeColor(kind)
            let t = min(1, max(0, anim.reviewProgress))
            let fadeIn = min(1, t / 0.28)
            if t < 0.70 {
                let pulse = t / 0.70
                let expand = cell * 0.20 * pulse
                let halo = NSBezierPath(roundedRect: target.insetBy(dx: -expand, dy: -expand),
                                        xRadius: cell * 0.14, yRadius: cell * 0.14)
                halo.lineWidth = max(1.5, line * (1.2 - 0.6 * pulse))
                color.withAlphaComponent((1 - pulse) * 0.75).setStroke()
                halo.stroke()
            }
            let ring = NSBezierPath(roundedRect: target.insetBy(dx: line * 0.8, dy: line * 0.8), xRadius: cell * 0.10, yRadius: cell * 0.10)
            color.withAlphaComponent(0.14 * fadeIn).setFill()
            ring.fill()
            ring.lineWidth = line * 0.9
            color.withAlphaComponent(0.85 * fadeIn).setStroke()
            ring.stroke()

            let bottomCorner = suggestion?.badge != nil && suggestion?.to == toSq
            let badgeY = bottomCorner ? target.maxY - labelSize * 1.45 - line * 0.5 : target.minY + line * 0.5
            let textColor: NSColor = (kind == "inaccuracy") ? .black : .white
            let badgeScale = popScale(t: min(1, t / 0.42))
            labels.append {
                label(symbol, at: CGPoint(x: target.maxX - pillWidth(symbol, size: labelSize) - line * 0.5, y: badgeY),
                      size: labelSize, color: color, textColor: textColor, scale: badgeScale, alpha: fadeIn)
            }
            if let san = review.san, let moveLabel = review.label {
                let bestHint = review.best.map { " (best: \($0.san))" } ?? ""
                reviewText = "\(san) \(symbol)  \(moveLabel)\(bestHint)"
                reviewColor = color
                if let reason = review.reason, !reason.isEmpty {
                    let slide = (1 - easeOutCubic(min(1, t / 0.35))) * 6
                    reviewReasonLine = ("\(san) \(symbol)  \(moveLabel) — \(reason)\(bestHint)", color, fadeIn, slide)
                }
            }
        }
        if options.showTurn || suggestion != nil || manualGuide != nil || autoHint != nil || reviewText != nil || options.openingLabel != nil {
            var parts: [String] = []
            if let autoHint {
                parts.append(autoHint.name)
                if let caption = autoHint.caption { parts.append(caption) }
                if let side = autoHint.side ?? a.turn?.capitalized { parts.append(side) }
            } else if let manualGuide, let opening = options.opening {
                parts = [options.openingLabel ?? opening.name, manualGuide.caption]
                if case let .next(_, ply) = manualGuide {
                    parts.append(ply.isMultiple(of: 2) ? "White" : "Black")
                } else if options.showTurn, let turn = a.turn {
                    parts.append(turn.capitalized)
                }
            } else {
                if let label = options.openingLabel { parts.append(label) }
                if options.showTurn {
                    parts.append(a.turn.map { $0.capitalized + " to move" } ?? "Turn unknown")
                }
            }
            if let reviewText { parts.append(reviewText) }
            if let engineLabel = suggestion?.engineLabel { parts.append(engineLabel) }
            let text = parts.joined(separator: "   ·   ")
            var size = min(18, max(10, cell * 0.19))
            let criticalShown = options.showCritical && !state.engineStale && state.engine?.critical == true && a.turn != nil
            let available = board.width - (criticalShown ? cell * 2.3 : 0)
            size = min(size, size * available / pillWidth(text, size: size))
            let y = board.minY >= size * 2 ? board.minY - size * 1.95 : board.minY + line
            labels.append {
                label(text, at: CGPoint(x: board.minX, y: y), size: size,
                      color: NSColor(white: 0.09, alpha: 0.96), textColor: suggestion?.color ?? reviewColor ?? .white)
            }
        }
        var bottomPills: [(text: String, color: NSColor, alpha: CGFloat, offsetY: CGFloat)] = []
        if let reason = reviewReasonLine {
            bottomPills.append(reason)
        }
        if let gambitCallout {
            let gAlpha = easeOutCubic(min(1, max(0, anim.suggestionProgress)))
            bottomPills.append((gambitCallout, gambitColor, gAlpha, (1 - gAlpha) * 4))
        }
        let rSizeBase = min(15, max(9.5, cell * 0.165))
        let totalBottomH = CGFloat(bottomPills.count) * (rSizeBase * 1.85)
        let belowFits = state.canvasHeight <= 0 || board.maxY + totalBottomH + line <= state.canvasHeight
        var cursorY = belowFits ? board.maxY + line * 1.4 : board.maxY - totalBottomH - line
        for pill in bottomPills {
            var rSize = rSizeBase
            rSize = min(rSize, rSize * board.width / pillWidth(pill.text, size: rSize))
            let yPos = cursorY + pill.offsetY
            labels.append {
                label(pill.text, at: CGPoint(x: board.minX, y: yPos), size: rSize,
                      color: NSColor(white: 0.09, alpha: 0.94), textColor: pill.color, alpha: pill.alpha)
            }
            cursorY += rSize * 1.75
        }
        labels.forEach { $0() }
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func easeOutCubic(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }

    private static func popScale(t: CGFloat) -> CGFloat {
        guard t < 1 else { return 1 }
        let c1: CGFloat = 1.70158
        let c3 = c1 + 1
        let x = t - 1
        return max(0.5, 1 + c3 * x * x * x + c1 * x * x)
    }

    private static func reviewBadgeColor(_ kind: String) -> NSColor {
        switch kind {
        case "brilliant": return brilliant
        case "great": return great
        case "best", "excellent", "good": return goodMove
        case "inaccuracy": return inaccuracy
        case "mistake": return mistake
        default: return blunderMove
        }
    }

    private static func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }

    /// Eval bar beside the board: on the right (chess.com and lichess put their own on the left), or
    /// on the left when the board reaches the right edge of the canvas. White's share comes from
    /// lichess's winning chances and sits at White's end of the board; the evaluation is written at
    /// the end of the side that is ahead. Dimmed while it still shows the previous position.
    static func drawEvalBar(_ engine: Analysis.Engine, displayWin: Double? = nil, stale: Bool,
                            board: CGRect, flip: Bool, maxX: CGFloat) {
        let cell = board.width / 8
        let width = max(7, cell * 0.145), gap = max(8, cell * 0.19)
        var x = board.maxX + gap
        if maxX > 0, x + width > maxX - 2 { x = board.minX - gap - width }
        let bar = CGRect(x: x, y: board.minY, width: width, height: board.height)
        let radius = width * 0.5
        let alpha: CGFloat = stale ? 0.55 : 0.95
        let shape = NSBezierPath(roundedRect: bar, xRadius: radius, yRadius: radius)
        NSColor(white: 0.12, alpha: alpha).setFill()
        shape.fill()

        let size = max(8, cell * 0.13)
        guard engine.state == "ready", let targetWin = engine.win else {
            let text = engine.state == "needs side to move" ? "?" : engine.state == "thinking" ? "\u{2026}" : "\u{2013}"
            label(text, at: CGPoint(x: bar.midX - pillWidth(text, size: size) / 2, y: bar.midY - size * 0.6), size: size,
                  color: NSColor(white: 0.4, alpha: 0.95))
            return
        }
        let win = displayWin ?? targetWin
        let share = CGFloat(max(0, min(1, 0.5 + 0.5 * win)))  // White's part of the bar
        let whitePart = flip ? CGRect(x: bar.minX, y: bar.minY, width: width, height: bar.height * share)
                             : CGRect(x: bar.minX, y: bar.maxY - bar.height * share, width: width, height: bar.height * share)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        NSColor(white: 0.97, alpha: alpha).setFill()
        NSBezierPath(rect: whitePart).fill()
        NSColor(white: 0.5, alpha: alpha).setFill()
        NSBezierPath(rect: CGRect(x: bar.minX, y: bar.midY - 0.75, width: width, height: 1.5)).fill()
        NSGraphicsContext.restoreGraphicsState()

        let whiteAhead = targetWin >= 0
        let text = engine.text
        let w = pillWidth(text, size: size)
        let atBottom = whiteAhead != flip   // White's end is the bottom unless the board is flipped
        let y = atBottom ? bar.maxY - size * 1.3 - 2 : bar.minY + 2
        label(text, at: CGPoint(x: bar.midX - w / 2, y: y), size: size,
              color: whiteAhead ? NSColor(white: 0.97, alpha: 0.95) : NSColor(white: 0.2, alpha: 0.95),
              textColor: whiteAhead ? .black : .white)
    }

    /// Width of the pill `label` draws for this text.
    static func pillWidth(_ text: String, size: CGFloat) -> CGFloat {
        NSAttributedString(string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)]).size().width + size * 0.9
    }

    private static func arrow(from a: CGPoint, to b: CGPoint, stopShort: CGFloat, width: CGFloat, color: NSColor,
                              dashed: Bool = false, progress: CGFloat = 1) {
        let p = min(1, max(0.05, progress))
        let dx = b.x - a.x, dy = b.y - a.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > stopShort * 1.5 else { return }
        let ux = dx / length, uy = dy / length
        let start = CGPoint(x: a.x + ux * stopShort * 0.5, y: a.y + uy * stopShort * 0.5)
        let fullTip = CGPoint(x: b.x - ux * stopShort, y: b.y - uy * stopShort)
        let tip = CGPoint(x: start.x + (fullTip.x - start.x) * p, y: start.y + (fullTip.y - start.y) * p)
        let head = width * 3.2 * min(1, p / 0.6)
        let base = CGPoint(x: tip.x - ux * head, y: tip.y - uy * head)

        let shaft = NSBezierPath()
        shaft.move(to: start)
        shaft.line(to: base)
        shaft.lineWidth = width
        shaft.lineCapStyle = .round
        if dashed { shaft.setLineDash([width * 2.5, width * 1.6], count: 2, phase: 0) }
        color.withAlphaComponent(color.alphaComponent * min(1, p / 0.35)).setStroke()
        shaft.stroke()

        let tri = NSBezierPath()
        tri.move(to: tip)
        tri.line(to: CGPoint(x: base.x - uy * head * 0.6, y: base.y + ux * head * 0.6))
        tri.line(to: CGPoint(x: base.x + uy * head * 0.6, y: base.y - ux * head * 0.6))
        tri.close()
        color.withAlphaComponent(color.alphaComponent * min(1, p / 0.45)).setFill()
        tri.fill()
    }

    private static func label(_ text: String, at origin: CGPoint, size: CGFloat, color: NSColor,
                              textColor: NSColor = .white, scale: CGFloat = 1, alpha: CGFloat = 1) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold),
            .foregroundColor: textColor.withAlphaComponent(alpha),
        ]
        let string = NSAttributedString(string: text, attributes: attrs)
        let textSize = string.size()
        let pill = CGRect(x: origin.x, y: origin.y, width: textSize.width + size * 0.9, height: textSize.height + size * 0.28)
        NSGraphicsContext.saveGraphicsState()
        if scale != 1 {
            let xform = NSAffineTransform()
            xform.translateX(by: pill.midX, yBy: pill.midY)
            xform.scale(by: scale)
            xform.translateX(by: -pill.midX, yBy: -pill.midY)
            xform.concat()
        }
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35 * alpha)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        color.withAlphaComponent(color.alphaComponent * alpha).setFill()
        let badge = NSBezierPath(roundedRect: pill, xRadius: size * 0.42, yRadius: size * 0.42)
        badge.fill()
        shadow.shadowColor = nil
        shadow.set()
        NSColor.white.withAlphaComponent(0.24 * alpha).setStroke()
        badge.lineWidth = 0.8
        badge.stroke()
        string.draw(at: CGPoint(x: pill.minX + size * 0.45, y: pill.minY + size * 0.14))
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Transparent, click-through view covering the screen; top-left origin like the capture coordinates.
final class OverlayView: NSView {
    private static let reviewDuration: TimeInterval = 0.85
    private static let suggestionDuration: TimeInterval = 0.28
    private static let fadeInDuration: TimeInterval = 0.18

    var state: OverlayState? {
        didSet {
            updateAnimations(wasNil: oldValue == nil)
            needsDisplay = true
        }
    }
    var hover: HoverState? { didSet { needsDisplay = true } }
    var options = OverlayOptions() {
        didSet {
            updateSuggestionAnimation()
            needsDisplay = true
        }
    }

    private var boardFadeStart: Date?
    private var reviewAnimStart: Date?
    private var lastReviewKey: String?
    private var suggestionAnimStart: Date?
    private var lastSuggestionKey: String?
    private var displayedWin: Double?
    private var targetWin: Double?
    private var lastTick: Date?
    private var animTimer: Timer?

    override var isFlipped: Bool { true }

    deinit { animTimer?.invalidate() }

    private func updateAnimations(wasNil: Bool) {
        guard let state else {
            boardFadeStart = nil
            lastReviewKey = nil
            reviewAnimStart = nil
            lastSuggestionKey = nil
            suggestionAnimStart = nil
            displayedWin = nil
            targetWin = nil
            animTimer?.invalidate()
            animTimer = nil
            return
        }
        if wasNil { boardFadeStart = Date() }

        if let engine = state.engine, engine.state == "ready", let win = engine.win {
            targetWin = win
            if displayedWin == nil { displayedWin = win }
        }

        if options.showMoveReview, let review = state.analysis.moveReview, review.state == "ready",
           let fen = state.analysis.fen {
            let key = "\(fen)|\(review.san ?? "")|\(review.kind ?? "")"
            if key != lastReviewKey {
                lastReviewKey = key
                reviewAnimStart = Date()
            }
        }
        updateSuggestionAnimation()
        ensureAnimTimer()
    }

    private func updateSuggestionAnimation() {
        guard let state else { return }
        let a = state.analysis
        let fen = a.fen ?? ""
        let key: String
        if let move = options.openingHint?.move {
            key = "eco|\(fen)|\(move.from)\(move.to)"
        } else if let opening = options.opening, case let .next(move, _) = opening.guide(fen: fen, turn: a.turn) {
            key = "manual|\(fen)|\(move.from)\(move.to)"
        } else if options.showBrilliant, !state.engineStale, let move = state.engine?.brilliantMove {
            key = "bril|\(fen)|\(move.from)\(move.to)"
        } else if options.showBestMove, !state.engineStale, let move = state.engine?.bestMove {
            key = "best|\(fen)|\(move.from)\(move.to)"
        } else if options.showGambits, let g = options.openingHint?.gambit {
            key = "gambit|\(fen)|\(g.move.from)\(g.move.to)"
        } else {
            key = ""
        }
        if key != lastSuggestionKey {
            lastSuggestionKey = key
            suggestionAnimStart = key.isEmpty ? nil : Date()
        }
        ensureAnimTimer()
    }

    private func ensureAnimTimer() {
        let needsEval = targetWin != nil && displayedWin != nil && abs((targetWin ?? 0) - (displayedWin ?? 0)) > 0.002
        let needsLoop = boardFadeStart != nil || reviewAnimStart != nil || suggestionAnimStart != nil || needsEval
        guard needsLoop else {
            animTimer?.invalidate()
            animTimer = nil
            lastTick = nil
            return
        }
        guard animTimer == nil else { return }
        lastTick = Date()
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepAnimations() }
        }
    }

    private func stepAnimations() {
        let now = Date()
        let dt = min(0.05, now.timeIntervalSince(lastTick ?? now))
        lastTick = now
        if let start = boardFadeStart, now.timeIntervalSince(start) >= Self.fadeInDuration { boardFadeStart = nil }
        if let start = reviewAnimStart, now.timeIntervalSince(start) >= Self.reviewDuration { reviewAnimStart = nil }
        if let start = suggestionAnimStart, now.timeIntervalSince(start) >= Self.suggestionDuration { suggestionAnimStart = nil }
        if let target = targetWin, let current = displayedWin {
            let diff = target - current
            if abs(diff) <= 0.002 {
                displayedWin = target
            } else {
                displayedWin = current + diff * (1 - exp(-dt * 14))
            }
        }
        needsDisplay = true
        ensureAnimTimer()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        let now = Date()
        let fade = boardFadeStart.map { min(1, CGFloat(now.timeIntervalSince($0) / Self.fadeInDuration)) } ?? 1
        let rev = reviewAnimStart.map { min(1, CGFloat(now.timeIntervalSince($0) / Self.reviewDuration)) } ?? 1
        let sug = suggestionAnimStart.map { min(1, CGFloat(now.timeIntervalSince($0) / Self.suggestionDuration)) } ?? 1
        let anim = OverlayDrawing.Animation(boardAlpha: fade, reviewProgress: rev, suggestionProgress: sug, evalWin: displayedWin)
        if let state { OverlayDrawing.draw(state, options: options, anim: anim) }
        if let hover, options.showMoveSafety { OverlayDrawing.drawHover(hover) }
    }
}

func makeOverlayWindow(for screen: NSScreen) -> (NSWindow, OverlayView) {
    let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.ignoresMouseEvents = true
    window.level = .statusBar
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    window.isReleasedWhenClosed = false
    let view = OverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
    window.contentView = view
    window.setFrame(screen.frame, display: true)
    window.orderFrontRegardless()
    return (window, view)
}
