import AppKit

struct OverlayOptions {
    var showPins = true
    var showDanger = true        // attacked and undefended, attacked by a cheaper piece, or check
    var showDefended = false     // attacked but defended
    var showAttackerArrows = true
    var showMates = true         // forced mates in 1 or 2 for the side to move
    var showThreats = true       // mates the opponent threatens if it were their move
    var showTurn = true          // "White to move" in the status strip when nothing else needs saying
    var showMoveSafety = true    // rate the squares a hovered piece can move to
    var showForks = true         // forks for the side to move, and the opponent's fork threats
    var showEvalBar = true       // Stockfish evaluation beside the board
    var showOpeningMove = true   // the book move of the opening guide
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
///
/// Five hues, each always paired with a shape or a word so nothing is told by colour alone:
/// cyan = your suggested move (solid arrow + BOOK/ENGINE/!!/M1 chip), amber = gambit (dashed + ⚡)
/// or equal trade (=), red = danger to you (ring + CHECK/!/THREAT chip), blue = piece you can win
/// (ring + "+N"), purple = pin (dashed + PIN). Hover dots: green ✓, amber =, red ✕.
enum OverlayDrawing {
    private static func srgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    static let suggestion = srgb(0x38D9F0)
    static let gambitColor = srgb(0xFFB020)
    static let danger = srgb(0xFF4D4D)
    static let canWin = srgb(0x5AA9FF)
    static let pin = srgb(0xA66BFF)
    static let safe = srgb(0x3DDC84)
    static let trade = gambitColor   // always with "="
    static let blunder = danger      // always with "✕"
    static let minTextSize: CGFloat = 11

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

    /// Hover tracker: tint every square the piece can move to, with a ✓ (safe), = (equal trade) or
    /// ✕ (loses material) glyph in the dot (or beside the ring on captures) and the material change.
    static func drawHover(_ hover: HoverState, increaseContrast: Bool = false) {
        let board = hover.boardRect
        let cell = board.width / 8
        let line = max(2, cell * 0.05) * (increaseContrast ? 1.6 : 1)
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
            let color: NSColor, glyph: String
            switch option.kind {
            case "blunder": color = blunder; glyph = "✕"
            case "trade": color = trade; glyph = "="
            default: color = safe; glyph = "✓"   // safe, wins, mate
            }
            color.withAlphaComponent(0.30).setFill()
            NSBezierPath(rect: r).fill()
            let number: String? = option.kind == "mate" ? "#" : option.delta != 0 ? String(format: "%+d", option.delta) : nil
            let size = max(minTextSize, cell * 0.18)
            let capture = option.san.contains("x")
            if capture {   // ring around the piece being taken; the glyph goes in the corner label
                let ring = NSBezierPath(ovalIn: r.insetBy(dx: cell * 0.07, dy: cell * 0.07))
                ring.lineWidth = cell * (increaseContrast ? 0.12 : 0.08)
                color.withAlphaComponent(increaseContrast ? 1 : 0.85).setStroke()
                ring.stroke()
            } else {
                let d = max(size * 1.4, cell * 0.34)
                let dot = CGRect(x: r.midX - d / 2, y: r.midY - d / 2, width: d, height: d)
                color.withAlphaComponent(0.95).setFill()
                NSBezierPath(ovalIn: dot).fill()
                centeredText(glyph, in: dot, size: d * 0.62, color: .black)
            }
            if let text = capture ? [glyph, number].compactMap({ $0 }).joined(separator: " ") : number {
                labels.append { label(text, at: CGPoint(x: r.maxX - pillWidth(text, size: size) - line, y: r.maxY - size * 1.45 - line),
                                      size: size, color: color, textColor: .black) }
            }
        }
        labels.forEach { $0() }
    }

    struct Animation {
        var boardAlpha: CGFloat = 1
        var reviewProgress: CGFloat = 1
        var suggestionProgress: CGFloat = 1
        var evalWin: Double? = nil
        var dim: CGFloat = 1        // annotations fade to 35% while a piece is hovered
    }

    static func draw(_ state: OverlayState, options: OverlayOptions, hover: MoveSafety? = nil, gambit: StatusLine? = nil,
                     anim: Animation = Animation(), increaseContrast: Bool = false) {
        let board = state.boardRect
        let a = state.analysis
        let cell = board.width / 8
        let line = max(2, cell * 0.043) * (increaseContrast ? 1.6 : 1)
        let labelSize = min(16, max(minTextSize, cell * 0.16))
        let chipHeight = labelSize * 1.5
        func rect(_ square: String) -> CGRect? { squareRect(square, in: board, flip: state.flip) }
        var labels: [() -> Void] = []  // drawn last, so arrows never cover them
        let suggestion = Suggestion.pick(state, options: options)

        NSGraphicsContext.saveGraphicsState()
        if !increaseContrast && anim.boardAlpha * anim.dim < 1 {
            NSGraphicsContext.current?.cgContext.setAlpha(anim.boardAlpha * anim.dim)
        }

        if options.showEvalBar, let engine = state.engine, engine.state != "not installed" {
            drawEvalBar(engine, displayWin: anim.evalWin, stale: state.engineStale, board: board, flip: state.flip,
                        turn: a.turn, maxX: state.canvasWidth)
        }

        // only move (Stockfish): a red frame around the board and ONLY MOVE above its right corner;
        // the move itself is not shown.
        let onlyMoveShown = options.showCritical && !state.engineStale && state.engine?.critical == true && a.turn != nil
        var stripReserve: CGFloat = 0
        if onlyMoveShown {
            let frame = NSBezierPath(roundedRect: board.insetBy(dx: -line * 0.5, dy: -line * 0.5), xRadius: cell * 0.05, yRadius: cell * 0.05)
            frame.lineWidth = line
            danger.setStroke()
            frame.stroke()
            let text = "ONLY MOVE"
            let size = max(minTextSize, cell * 0.18)
            stripReserve = pillWidth(text, size: size) + 6
            let y = board.minY >= size * 1.8 ? board.minY - size * 1.7 : board.minY + line
            labels.append { label(text, at: CGPoint(x: board.maxX - pillWidth(text, size: size), y: y), size: size,
                                  color: danger, textColor: .black) }
        }

        // attacked pieces. Yours in danger: red ring + CHECK or "!". The opponent's in danger: blue
        // ring + "+N" (skipped when the suggested move already takes it). Defended: amber "=".
        for piece in a.attacked {
            let isDanger = piece.level == "danger"
            guard isDanger ? options.showDanger : options.showDefended, let target = rect(piece.square) else { continue }
            let pieceIsWhite = piece.piece.uppercased() == piece.piece
            let mine = a.turn.map { ($0 == "white") == pieceIsWhite } ?? true
            let color: NSColor, chip: String
            if !isDanger {
                color = trade; chip = "="
            } else if mine {
                color = danger; chip = piece.reason == "check" ? "CHECK" : "!"
            } else {
                if suggestion?.to == piece.square { continue }
                color = canWin; chip = winGain(piece, fen: a.fen).map { "+\($0)" } ?? "+"
            }
            if isDanger && options.showAttackerArrows {
                for attacker in piece.attackers {
                    guard let from = rect(attacker) else { continue }
                    arrow(from: center(from), to: center(target), stopShort: cell * 0.42, width: line * 0.6,
                          color: color.withAlphaComponent(increaseContrast ? 1 : 0.6), dashed: true)
                }
            }
            let ring = NSBezierPath(roundedRect: target.insetBy(dx: line, dy: line), xRadius: cell * 0.12, yRadius: cell * 0.12)
            color.withAlphaComponent(0.09).setFill()
            ring.fill()
            ring.lineWidth = line
            color.setStroke()
            ring.stroke()
            labels.append { label(chip, at: CGPoint(x: target.minX + line * 0.5, y: target.maxY - chipHeight - line * 0.5),
                                  size: labelSize, color: color, textColor: .black) }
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
                pin.withAlphaComponent(increaseContrast ? 1 : 0.75).setStroke()
                path.stroke()

                let circle = NSBezierPath(ovalIn: pinned.insetBy(dx: cell * 0.06, dy: cell * 0.06))
                circle.lineWidth = line
                circle.setLineDash([cell * 0.10, cell * 0.06], count: 2, phase: 0)
                pin.setStroke()
                circle.stroke()
                labels.append { label("PIN", at: CGPoint(x: pinned.minX + line, y: pinned.minY + line), size: labelSize, color: pin) }
            }
        }

        // opponent's mate threats: dashed red arrow + THREAT chip
        if options.showThreats {
            for t in a.threats ?? [] {
                guard let from = rect(t.from), let to = rect(t.to) else { continue }
                arrow(from: center(from), to: center(to), stopShort: cell * 0.30, width: line * 0.9,
                      color: danger.withAlphaComponent(increaseContrast ? 1 : 0.85), dashed: true)
                let text = "THREAT M\(t.n)"
                labels.append { label(text, at: CGPoint(x: to.minX + line, y: to.maxY - chipHeight - line), size: labelSize,
                                      color: danger, textColor: .black) }
            }
        }

        // forks: dashed lines to the forking square and on to the pieces it hits. Yours are blue
        // ("FORK +N", material it should win); the opponent's (if it were their move) red "THREAT FORK".
        if options.showForks {
            let forks = (a.forks ?? []).map { ($0, false) } + (a.forkThreats ?? []).map { ($0, true) }
            for (f, isThreat) in forks {
                guard let from = rect(f.from), let to = rect(f.to) else { continue }
                let color = isThreat ? danger : canWin
                arrow(from: center(from), to: center(to), stopShort: cell * 0.30, width: line * 0.9,
                      color: color.withAlphaComponent(increaseContrast ? 1 : 0.85), dashed: true)
                for target in f.targets {
                    guard let t = rect(target) else { continue }
                    arrow(from: center(to), to: center(t), stopShort: cell * 0.36, width: line * 0.5,
                          color: color.withAlphaComponent(increaseContrast ? 1 : 0.55), dashed: true)
                }
                let side = a.turn == nil ? (f.side == "white" ? "W " : "B ") : ""
                let text = isThreat ? "THREAT FORK" : "\(side)FORK +\(f.gain)"
                labels.append { label(text, at: CGPoint(x: to.minX + line, y: to.maxY - chipHeight - line), size: labelSize,
                                      color: color, textColor: .black) }
            }
        }

        // forced mates other than the suggested one (both sides when the side to move is unknown):
        // thin dashed cyan line + M1/M2 chip
        if options.showMates {
            for m in a.mates ?? [] where !(suggestion?.source == .mate && suggestion?.from == m.from && suggestion?.to == m.to) {
                guard let from = rect(m.from), let to = rect(m.to) else { continue }
                arrow(from: center(from), to: center(to), stopShort: cell * 0.30, width: line * 0.9,
                      color: Self.suggestion.withAlphaComponent(increaseContrast ? 1 : 0.85), dashed: true)
                let text = (a.turn == nil ? (m.side == "white" ? "W " : "B ") : "") + "M\(m.n)"
                labels.append { label(text, at: CGPoint(x: to.maxX - pillWidth(text, size: labelSize) - line, y: to.minY + line),
                                      size: labelSize, color: Self.suggestion, textColor: .black) }
            }
        }

        // the suggested move: the only solid arrow, with a chip naming its source
        if let suggestion, let from = rect(suggestion.from), let to = rect(suggestion.to) {
            let color = Self.suggestion
            let sProg = easeOutCubic(min(1, max(0, anim.suggestionProgress)))
            if suggestion.source == .brilliant {
                if sProg < 0.9 {
                    let expand = cell * 0.16 * sProg
                    for sqRect in [from, to] {
                        let pulse = NSBezierPath(roundedRect: sqRect.insetBy(dx: -expand, dy: -expand),
                                                 xRadius: cell * 0.14, yRadius: cell * 0.14)
                        pulse.lineWidth = max(1.5, line * (1.1 - 0.5 * sProg))
                        color.withAlphaComponent((1 - sProg) * 0.65).setStroke()
                        pulse.stroke()
                    }
                }
                for sqRect in [from, to] {
                    let ring = NSBezierPath(roundedRect: sqRect.insetBy(dx: line * 0.7, dy: line * 0.7),
                                            xRadius: cell * 0.12, yRadius: cell * 0.12)
                    color.withAlphaComponent(0.16 * sProg).setFill()
                    ring.fill()
                    ring.lineWidth = line * 1.15
                    color.withAlphaComponent(0.95 * sProg).setStroke()
                    ring.stroke()
                }
            }
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
            shadow.shadowBlurRadius = line * 0.75
            shadow.shadowOffset = .zero
            shadow.set()
            arrow(from: center(from), to: center(to), stopShort: cell * 0.19, width: line * 1.65, color: color, progress: sProg)
            NSGraphicsContext.restoreGraphicsState()
            let chip = suggestion.chip
            let chipScale = popScale(t: min(1, sProg / 0.85))
            labels.append {
                label(chip, at: CGPoint(x: to.maxX - pillWidth(chip, size: labelSize) - line * 0.5, y: to.minY + line * 0.5),
                      size: labelSize, color: color, textColor: .black, scale: chipScale, alpha: sProg)
            }
        }

        // a gambit alternative: dashed amber arrow + ⚡ chip; the strip names it once
        if options.showGambits, let gambit = options.openingHint?.gambit,
           let gFrom = rect(gambit.move.from), let gTo = rect(gambit.move.to) {
            let sProg = easeOutCubic(min(1, max(0, anim.suggestionProgress)))
            let sameAsPrimary = suggestion?.from == gambit.move.from && suggestion?.to == gambit.move.to
            if !sameAsPrimary {
                arrow(from: center(gFrom), to: center(gTo), stopShort: cell * 0.24, width: line * 1.0,
                      color: gambitColor.withAlphaComponent(increaseContrast ? 1 : 0.92), dashed: true, progress: sProg)
            }
            let onBottom = suggestion?.to == gambit.move.to
            let y = onBottom ? gTo.maxY - chipHeight - line * 0.5 : gTo.minY + line * 0.5
            labels.append {
                label("⚡", at: CGPoint(x: gTo.minX + line * 0.5, y: y),
                      size: labelSize, color: gambitColor, textColor: .black, scale: popScale(t: sProg), alpha: sProg)
            }
        }

        // review of the move just played: a ring and its symbol (??, ?, ?!, !, !!...) on the square;
        // the words go in the strip
        if options.showMoveReview, let review = a.moveReview, review.state == "ready",
           let toSq = review.to, let target = rect(toSq), let symbol = review.symbol, let kind = review.kind {
            let color = reviewColor(kind)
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

            let bottomCorner = suggestion?.to == toSq
            let badgeY = bottomCorner ? target.maxY - chipHeight - line * 0.5 : target.minY + line * 0.5
            let badgeScale = popScale(t: min(1, t / 0.42))
            labels.append {
                label(symbol, at: CGPoint(x: target.maxX - pillWidth(symbol, size: labelSize) - line * 0.5, y: badgeY),
                      size: labelSize, color: color, textColor: .black, scale: badgeScale, alpha: fadeIn)
            }
        }
        labels.forEach { $0() }
        NSGraphicsContext.restoreGraphicsState()

        // the strip is not dimmed by a hover: it carries the hover summary
        if let status = StatusLine.make(state, options: options, hover: hover, gambit: gambit) {
            NSGraphicsContext.saveGraphicsState()
            if anim.boardAlpha < 1 { NSGraphicsContext.current?.cgContext.setAlpha(anim.boardAlpha) }
            drawStatus(status, board: board, maxWidth: board.width - stripReserve, line: line)
            if status == gambit {
                drawGambitCard(status, board: board, canvas: CGSize(width: state.canvasWidth, height: state.canvasHeight))
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static func gambitCardFrame(board: CGRect, canvas: CGSize, text: NSAttributedString) -> CGRect? {
        // Leave the evaluation bar and its score pill visible between the board and card.
        let gap = max(40, board.width / 8 * 0.55)
        let right = canvas.width - board.maxX - gap, left = board.minX - gap
        let onRight = right >= 240 || right >= left
        let width = min(240, onRight ? right : left)
        guard width >= 140 else { return nil }
        let textSize = CGSize(width: width - 20, height: .greatestFiniteMagnitude)
        let height = ceil(text.boundingRect(with: textSize, options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 20
        guard height <= canvas.height else { return nil }
        return CGRect(x: onRight ? board.maxX + gap : board.minX - gap - width,
                      y: max(0, min(board.minY, canvas.height - height)), width: width, height: height)
    }

    private static func drawGambitCard(_ status: StatusLine, board: CGRect, canvas: CGSize) {
        let text = NSMutableAttributedString(string: status.chip + "  " + status.text, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: gambitColor,
        ])
        if let detail = status.detail {
            text.append(NSAttributedString(string: "\n" + detail, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white,
            ]))
        }
        guard let frame = gambitCardFrame(board: board, canvas: canvas, text: text) else { return }
        NSColor(white: 0.09, alpha: 0.98).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).fill()
        text.draw(with: frame.insetBy(dx: 10, dy: 10), options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    static func toneColor(_ tone: StatusLine.Tone) -> NSColor {
        switch tone {
        case .danger: return danger
        case .suggestion: return suggestion
        case .good: return safe
        case .warning: return gambitColor
        case .info: return NSColor(white: 0.88, alpha: 1)
        case .paused: return NSColor(white: 0.62, alpha: 1)
        }
    }

    /// One dark pill above the board: a coloured chip, the message at 13pt (never shrunk) and muted
    /// detail; the detail is truncated first when the board is too narrow.
    static func drawStatus(_ status: StatusLine, board: CGRect, maxWidth: CGFloat, line: CGFloat) {
        let size: CGFloat = 13
        let height = size * 1.85
        let y = board.minY >= height + 4 ? board.minY - height - 4 : board.minY + line
        let chipFont = NSFont.systemFont(ofSize: minTextSize, weight: .bold)
        let chip = NSAttributedString(string: status.chip, attributes: [.font: chipFont, .foregroundColor: NSColor.black])
        let chipSize = chip.size()
        let chipRect = CGRect(x: board.minX + 4, y: y + (height - chipSize.height - 4) / 2,
                              width: chipSize.width + 12, height: chipSize.height + 4)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let body = NSMutableAttributedString(string: status.text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: paragraph,
        ])
        if let detail = status.detail {
            body.append(NSAttributedString(string: "   " + detail, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor(white: 0.74, alpha: 1),
                .paragraphStyle: paragraph,
            ]))
        }
        let textX = chipRect.maxX + 8
        let width = min(max(maxWidth, 160), textX - board.minX + body.size().width + 12)
        let pill = CGRect(x: board.minX, y: y, width: width, height: height)
        NSColor(white: 0.09, alpha: 0.96).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
        toneColor(status.tone).setFill()
        NSBezierPath(roundedRect: chipRect, xRadius: 4, yRadius: 4).fill()
        chip.draw(at: CGPoint(x: chipRect.minX + 6, y: chipRect.minY + 2))
        let textHeight = body.size().height
        body.draw(with: CGRect(x: textX, y: y + (height - textHeight) / 2, width: pill.maxX - textX - 8, height: textHeight),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private static func easeOutCubic(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }

    private static func popScale(t: CGFloat) -> CGFloat {
        guard t < 1 else { return 1 }
        let c1: CGFloat = 1.70158
        let c3 = c1 + 1
        let x = t - 1
        return max(0.5, 1 + c3 * x * x * x + c1 * x * x)
    }

    /// Move review colours follow the palette; the symbol on the chip always says which it is.
    static func reviewColor(_ kind: String) -> NSColor {
        switch kind {
        case "brilliant": return suggestion
        case "great", "best", "excellent", "good": return safe
        case "inaccuracy": return gambitColor
        default: return danger
        }
    }

    private static func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }

    /// Eval bar beside the board: on the right (chess.com and lichess put their own on the left), or
    /// on the left when the board reaches the right edge of the canvas. Square-cornered and outlined
    /// so it doesn't read as a scrollbar, with a tick at 0, the evaluation in a pill at the end of the
    /// side that is ahead, and a disc below it in the colour of the side to move. Hatched while the
    /// engine waits for the side to move.
    static func drawEvalBar(_ engine: Analysis.Engine, displayWin: Double? = nil, stale: Bool,
                            board: CGRect, flip: Bool, turn: String? = nil, maxX: CGFloat) {
        let cell = board.width / 8
        let width = max(12, cell * 0.2), gap = max(10, cell * 0.2)
        var x = board.maxX + gap
        if maxX > 0, x + width > maxX - 2 { x = board.minX - gap - width }
        let bar = CGRect(x: x, y: board.minY, width: width, height: board.height)
        let alpha: CGFloat = stale ? 0.75 : 0.95
        let shape = NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2)
        NSColor(white: 0.14, alpha: alpha).setFill()
        shape.fill()
        let size = max(minTextSize, cell * 0.15)

        if let turn {
            let d = width
            let disc = NSBezierPath(ovalIn: CGRect(x: bar.midX - d / 2, y: bar.maxY + 5, width: d, height: d))
            (turn == "white" ? NSColor(white: 0.97, alpha: 1) : NSColor(white: 0.08, alpha: 1)).setFill()
            disc.fill()
            NSColor(white: 0.5, alpha: 1).setStroke()
            disc.lineWidth = 1
            disc.stroke()
        }

        guard engine.state == "ready", let targetWin = engine.win else {
            if engine.state == "needs side to move" {
                NSGraphicsContext.saveGraphicsState()
                shape.addClip()
                let hatch = NSBezierPath()
                var offset = -bar.width
                while offset < bar.height {
                    hatch.move(to: CGPoint(x: bar.minX, y: bar.minY + offset + bar.width))
                    hatch.line(to: CGPoint(x: bar.maxX, y: bar.minY + offset))
                    offset += 7
                }
                hatch.lineWidth = 1.5
                NSColor(white: 0.55, alpha: 0.6).setStroke()
                hatch.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
            outline(shape)
            let text = engine.state == "needs side to move" ? "?" : engine.state == "thinking" ? "\u{2026}" : "\u{2013}"
            label(text, at: CGPoint(x: bar.midX - pillWidth(text, size: size) / 2, y: bar.midY - size * 0.7), size: size,
                  color: NSColor(white: 0.3, alpha: 0.95))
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
        NSBezierPath(rect: CGRect(x: bar.minX, y: bar.midY - 1, width: width, height: 2)).fill()
        NSGraphicsContext.restoreGraphicsState()
        outline(shape)

        let whiteAhead = targetWin >= 0
        let text = engine.text
        let w = pillWidth(text, size: size)
        let atBottom = whiteAhead != flip   // White's end is the bottom unless the board is flipped
        let y = atBottom ? bar.maxY - size * 1.5 - 2 : bar.minY + 2
        label(text, at: CGPoint(x: bar.midX - w / 2, y: y), size: size,
              color: whiteAhead ? NSColor(white: 0.97, alpha: 0.98) : NSColor(white: 0.15, alpha: 0.98),
              textColor: whiteAhead ? .black : .white)
    }

    private static func outline(_ shape: NSBezierPath) {
        NSColor(white: 0.55, alpha: 0.9).setStroke()
        shape.lineWidth = 1
        shape.stroke()
    }

    private static func centeredText(_ text: String, in rect: CGRect, size: CGFloat, color: NSColor) {
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .bold), .foregroundColor: color,
        ])
        let s = string.size()
        string.draw(at: CGPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2))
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
            if oldValue?.analysis.fen != state?.analysis.fen || oldValue?.boardRect != state?.boardRect || oldValue?.flip != state?.flip {
                refreshHover()
            }
            updateAnimations(wasNil: oldValue == nil)
            needsDisplay = true
        }
    }
    var hover: HoverState? { didSet { needsDisplay = true } }
    var gambitStatus: StatusLine? { didSet { needsDisplay = true } }  // mouse over the gambit's square
    var options = OverlayOptions() {
        didSet {
            if oldValue.showMoveSafety != options.showMoveSafety || oldValue.showGambits != options.showGambits
                || oldValue.openingHint?.gambit != options.openingHint?.gambit {
                refreshHover()
            }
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

    var onHover: ((CGPoint?, Bool) -> Void)?
    private var pointerArea: NSTrackingArea?
    private var globalMouseMonitor: Any?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseMoved,
                                                         .mouseEnteredAndExited, .enabledDuringMouseDrag], owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        globalMouseMonitor = nil
        guard window != nil else { return }
        // Click-through boards belong to another application. Its mouse events bypass our tracking area.
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] _ in
            self?.refreshHover()
        }
    }

    func refreshHover() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        onHover?(bounds.contains(point) ? point : nil, NSEvent.pressedMouseButtons & 1 != 0)
    }

    override func mouseMoved(with event: NSEvent) {
        onHover?(convert(event.locationInWindow, from: nil), NSEvent.pressedMouseButtons & 1 != 0)
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { onHover?(nil, NSEvent.pressedMouseButtons & 1 != 0) }

    deinit {
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        animTimer?.invalidate()
    }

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

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func ensureAnimTimer() {
        let needsEval = targetWin != nil && displayedWin != nil && abs((targetWin ?? 0) - (displayedWin ?? 0)) > 0.002
        let needsLoop = !reduceMotion && boardFadeStart != nil || reviewAnimStart != nil || suggestionAnimStart != nil || needsEval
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
        let hovering = hover != nil && options.showMoveSafety && hover?.fen == state?.analysis.fen
        let dim: CGFloat = hovering ? 0.35 : 1
        // Reduce Motion: no fade, pulse, pop or slide, and the eval bar jumps to its value
        let anim = reduceMotion ? OverlayDrawing.Animation(dim: dim)
            : OverlayDrawing.Animation(boardAlpha: fade, reviewProgress: rev, suggestionProgress: sug, evalWin: displayedWin, dim: dim)
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if let state {
            OverlayDrawing.draw(state, options: options, hover: hovering ? hover?.safety : nil,
                                gambit: options.showGambits ? gambitStatus : nil, anim: anim, increaseContrast: increaseContrast)
        }
        if let hover, options.showMoveSafety { OverlayDrawing.drawHover(hover, increaseContrast: increaseContrast) }
    }
}

func makeOverlayWindow(for screen: NSScreen) -> (NSWindow, OverlayView) {
    let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.acceptsMouseMovedEvents = true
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
