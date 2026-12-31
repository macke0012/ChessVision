import AppKit

/// `ChessVisionOverlay --render input.png output.png [--flip|--white] [--defended] [--best-move] [--brilliant] [--elo N|full] [--opening name] [--turn auto|white|black] [--hover sq] [--port N]`
/// Without --flip (Black at the bottom) or --white, the API works out the orientation itself.
/// Sends a saved screenshot to the board API and draws the overlay onto it, for checking the
/// drawing without screen capture.
enum RenderTest {
    static func run(_ args: [String]) -> Int32 {
        let turn = args.firstIndex(of: "--turn").flatMap { args[safe: $0 + 1] } ?? "auto"
        let hoverSquare = args.firstIndex(of: "--hover").flatMap { args[safe: $0 + 1] }
        let openingName = args.firstIndex(of: "--opening").flatMap { args[safe: $0 + 1] }
        let eloArg = args.firstIndex(of: "--elo").flatMap { args[safe: $0 + 1] }
        let positional = args.filter { !$0.hasPrefix("--") && Int($0) == nil && !["auto", "white", "black", "full"].contains($0) && $0 != hoverSquare && $0 != openingName && $0 != eloArg }
        guard positional.count >= 2 else {
            print("usage: ChessVisionOverlay --render input.png output.png [--flip|--white] [--defended] [--best-move] [--brilliant] [--elo N|full] [--opening name] [--turn auto|white|black] [--hover sq] [--port N]")
            return 2
        }
        let flipArg = args.contains("--flip") ? "1" : args.contains("--white") ? "0" : "auto"
        var options = OverlayOptions()
        options.showDefended = args.contains("--defended")
        options.showBestMove = args.contains("--best-move")
        options.showBrilliant = args.contains("--brilliant")
        if let eloArg {
            options.bestMoveElo = eloArg == "full" ? nil : Int(eloArg)
        }
        if args.contains("--opening") {
            guard let name = openingName,
                  let opening = Opening.book.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                print("Choose a bundled opening from: " + Opening.book.map(\.name).joined(separator: ", "))
                return 2
            }
            options.opening = opening
        }
        let port = args.firstIndex(of: "--port").flatMap { Int(args[safe: $0 + 1] ?? "") } ?? 8765

        guard let image = loadImage(at: URL(fileURLWithPath: positional[0])), let jpeg = jpegData(from: image) else {
            print("cannot read \(positional[0])")
            return 1
        }
        var outcome: Result<Analysis, Error>?
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                // the API decides the orientation once it has seen a position twice in a row
                let api = BoardAPI(port: port)
                if flipArg == "auto" { _ = try await api.analyze(jpeg: jpeg, flip: flipArg, region: false, turn: turn, elo: options.bestMoveElo) }
                var result = try await api.analyze(jpeg: jpeg, flip: flipArg, region: false, turn: turn, elo: options.bestMoveElo)
                for _ in 0..<20 where result.engine?.state == "thinking" {  // wait for Stockfish (up to ~4 s)
                    try await Task.sleep(nanoseconds: 200_000_000)
                    result = try await api.analyze(jpeg: jpeg, flip: flipArg, region: false, turn: turn, elo: options.bestMoveElo)
                }
                outcome = .success(result)
            }
            catch { outcome = .failure(error) }
            done.signal()
        }
        done.wait()
        let analysis: Analysis
        switch outcome {
        case let .success(a): analysis = a
        case let .failure(e): print("API error: \(e.localizedDescription)"); return 1
        case .none: return 1
        }
        guard analysis.found, let b = analysis.bbox, b.count == 4 else {
            print("no board found")
            return 1
        }
        if let opening = options.opening, let fen = analysis.fen {
            print("\(opening.name) · \(opening.guide(fen: fen, turn: analysis.turn).caption)")
        }
        let flip = analysis.flip ?? (flipArg == "1")

        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let board = CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
        OverlayDrawing.draw(OverlayState(boardRect: board, flip: flip, analysis: analysis, engine: analysis.engine,
                                         canvasWidth: CGFloat(w)), options: options)
        if let square = args.firstIndex(of: "--hover").flatMap({ args[safe: $0 + 1] }), let fen = analysis.fen {
            var hoverResult: MoveSafety?
            let fetched = DispatchSemaphore(value: 0)
            Task.detached {
                hoverResult = try? await BoardAPI(port: port).moves(fen: fen, square: square)
                fetched.signal()
            }
            fetched.wait()
            if let safety = hoverResult {
                OverlayDrawing.drawHover(HoverState(fen: fen, boardRect: board, flip: flip, safety: safety))
                print("hover \(safety.piece ?? "-")@\(square): " + safety.moves.map { "\($0.san)=\($0.kind)\($0.delta == 0 ? "" : String(format: "%+d", $0.delta))" }.joined(separator: ", "))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let out = ctx.makeImage(), writePNG(out, to: URL(fileURLWithPath: positional[1])) else { return 1 }

        print("fen \(analysis.fen ?? "-") | \(flip ? "black" : "white") at bottom (\(analysis.flipSource ?? "-")) | turn \(analysis.turn ?? "unknown") (\(analysis.turnSource ?? "-")) | highlights \(analysis.highlights ?? [])")
        for m in analysis.mates ?? [] { print("mate in \(m.n) for \(m.side): \(m.line.joined(separator: " "))") }
        for t in analysis.threats ?? [] { print("threat: \(t.side) mates in \(t.n) with \(t.line.joined(separator: " "))") }
        if let e = analysis.engine {
            print("engine: \(e.state) \(e.text) depth \(e.depth ?? 0) critical \(e.critical ?? false) loss \(e.loss ?? 0)" + (e.brilliantMove.map { " brilliant \($0.san)" } ?? ""))
        }
        for f in analysis.forks ?? [] { print("fork for \(f.side): \(f.san) hits \(f.targets.joined(separator: ",")), wins ~\(f.gain)") }
        for f in analysis.forkThreats ?? [] { print("fork threat: \(f.side) \(f.san) hits \(f.targets.joined(separator: ",")), wins ~\(f.gain)") }
        for p in analysis.pins { print("pin \(p.pinned) by \(p.pinner) to king \(p.king)") }
        for a in analysis.attacked where a.level == "danger" || options.showDefended {
            print("\(a.level) \(a.piece)@\(a.square) attacked by \(a.attackers.joined(separator: ",")) (\(a.reason))")
        }
        return 0
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
