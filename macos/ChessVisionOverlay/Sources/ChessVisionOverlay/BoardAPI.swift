import Foundation

/// Response of `POST /analyze` from scripts/board_api.py.
struct Analysis: Decodable {
    struct Pin: Decodable {
        let pinned: String
        let pinner: String
        let king: String
        let color: String
    }

    struct AttackedPiece: Decodable {
        let square: String
        let piece: String
        let attackers: [String]
        let defenders: Int
        let level: String   // "danger" or "defended"
        let reason: String
    }

    /// A forced mate for `side` (n = 1 or 2), or with kind "mate" an opponent's mate threat.
    struct Mate: Decodable {
        let side: String
        let n: Int
        let from: String
        let to: String
        let line: [String]
        let kind: String?
    }

    /// A move that attacks two pieces at once (or gives check and attacks a piece): `gain` is what it
    /// should win, `targets` the squares it hits.
    struct Fork: Decodable {
        let side: String
        let from: String
        let to: String
        let san: String
        let targets: [String]
        let gain: Int
        let check: Bool
    }

    /// Stockfish's view of the position (analysed in the background by the API).
    struct Engine: Decodable {
        let state: String   // "ready", "thinking", "needs side to move", "illegal position", "not installed"
        struct BestMove: Decodable {
            let from: String
            let to: String
            let san: String
        }
        let bestMove: BestMove?
        let brilliantMove: BestMove?
        let cp: Int?        // centipawns from White's side
        let mate: Int?      // moves to mate from White's side (negative = Black mates)
        let win: Double?    // White's winning chances, -1...1
        let depth: Int?
        let elo: Int?
        let critical: Bool? // the side to move has only one move that keeps the evaluation
        let loss: Double?   // pawns the next-best move gives away

        var text: String {
            if let mate { return mate == 0 ? ((win ?? 0) >= 0 ? "White wins" : "Black wins") : "M\(abs(mate))" }
            if let cp { return String(format: "%+.1f", Double(cp) / 100) }
            return ""
        }
    }

    /// Stockfish's view of the move that was just played to reach this position.
    struct MoveReview: Decodable {
        let state: String    // "ready", "thinking", "illegal position", "not installed"
        let side: String?
        let from: String?
        let to: String?
        let san: String?
        let kind: String?    // "brilliant", "great", "best", "excellent", "good", "inaccuracy", "mistake", "blunder"
        let symbol: String?
        let label: String?
        let drop: Double?
        let reason: String?
        let best: Engine.BestMove?
    }

    let found: Bool
    let image: [Int]
    let bbox: [Double]?     // x0, y0, x1, y1 in image pixels
    let fen: String?
    let flip: Bool?         // board shown from Black's side (worked out by the API when flip=auto)
    let flipSource: String?
    let uncertain: Int?
    let reused: Bool?
    let ms: Double?
    let pins: [Pin]
    let attacked: [AttackedPiece]
    let turn: String?       // "white", "black" or nil when unknown
    let turnSource: String?
    let highlights: [String]?
    let mates: [Mate]?
    let matesComplete: Bool?
    let threats: [Mate]?
    let forks: [Fork]?      // forks for the side to move (both sides when it's unknown)
    let forkThreats: [Fork]?  // forks the opponent would have if it were their move
    let engine: Engine?
    let moveReview: MoveReview?

    var clipboardFEN: String? {
        guard let fen else { return nil }
        let fields = fen.split(whereSeparator: \.isWhitespace)
        if fields.count == 6 { return fields.joined(separator: " ") }
        guard fields.count == 1, let turn, ["white", "black"].contains(turn) else { return nil }
        // A single screenshot has no clocks or castling history. Keep any observed double pawn push.
        let rights = fen == Opening.startingFEN ? "KQkq" : "-"
        var enPassant = "-"
        if let move = moveReview, let from = move.from, let to = move.to, let file = to.first,
           from == "\(file)\(turn == "black" ? 2 : 7)", to == "\(file)\(turn == "black" ? 4 : 5)",
           pieceMap(fen)[to] == (turn == "black" ? "P" : "p") {
            enPassant = "\(file)\(turn == "black" ? 3 : 6)"
        }
        return "\(fields[0]) \(turn == "white" ? "w" : "b") \(rights) \(enPassant) 0 1"
    }

    static func decode(_ data: Data) throws -> Analysis {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Analysis.self, from: data)
    }
}

/// Response of `GET /moves`: every legal move of one piece, rated for the hover tracker.
struct MoveSafety: Decodable {
    struct Option: Decodable {
        let to: String
        let san: String
        let kind: String   // "safe", "trade", "blunder", "wins" or "mate"
        let delta: Int     // material change in pawns (negative = you lose material)
    }

    let square: String
    let piece: String?
    let moves: [Option]
    let note: String?
}

/// Response of `GET /gambits`: every gambit for the side to move, ranked best to worst by Stockfish.
struct GambitReport: Decodable {
    struct Score: Decodable { let text: String }
    struct Reason: Decodable {
        let kind: String
        let short: String
        let text: String
        let engine: Bool   // false = a general principle the engine did not check
    }
    struct Gambit: Decodable {
        let rank: Int
        let san: String
        let uci: String
        let name: String?
        let eval: Score
        let verdict: String
        let depth: Int
        let vsBest: Double
        let line: [String]
        let reasons: [Reason]
        let why: String
    }
    struct Settings: Decodable { let strength: String }

    let state: String
    let gambits: [Gambit]?
    let settings: Settings?

    static func decode(_ data: Data) throws -> GambitReport {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(GambitReport.self, from: data)
    }

    /// The gambit a board move (from + to squares) plays, if the engine rated it.
    func gambit(from: String, to: String) -> Gambit? {
        gambits?.first { $0.uci.hasPrefix(from + to) }
    }

    /// Every gambit in full, best first, for the menu list.
    func detailLines() -> [String] {
        let strength = settings?.strength.components(separatedBy: " (").first ?? "full"
        return (gambits ?? []).flatMap { g in
            ["⚡ #\(g.rank): \(g.san) \(g.name ?? "off-book") · \(g.eval.text) \(g.verdict) · "
                + String(format: "costs %.2f vs best", g.vsBest) + " · depth \(g.depth), \(strength) strength",
             "    Line: \(g.line.joined(separator: " "))"]
                + g.reasons.map { "    • \($0.text)" }
        }
    }
}

/// Piece placement of a FEN as square name -> piece letter.
func pieceMap(_ fen: String) -> [String: Character] {
    var map: [String: Character] = [:]
    let rows = fen.split(separator: " ").first?.split(separator: "/") ?? []
    for (i, row) in rows.enumerated() {
        var file = 0
        for ch in row {
            if let n = ch.wholeNumberValue {
                file += n
            } else {
                if let letter = UnicodeScalar(97 + file) { map["\(Character(letter))\(8 - i)"] = ch }
                file += 1
            }
        }
    }
    return map
}

enum APIError: LocalizedError {
    case badStatus(Int, String)

    var errorDescription: String? {
        switch self {
        case let .badStatus(code, body): return "board API returned \(code): \(body)"
        }
    }
}

/// Client for the local board recognition API.
final class BoardAPI {
    let baseURL: URL
    private let session: URLSession

    init(port: Int) {
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        session = URLSession(configuration: config)
    }

    func isHealthy() async -> Bool {
        do {
            let (_, response) = try await session.data(from: baseURL.appendingPathComponent("health"))
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    func moves(fen: String, square: String) async throws -> MoveSafety {
        var components = URLComponents(url: baseURL.appendingPathComponent("moves"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "fen", value: fen), URLQueryItem(name: "square", value: square)]
        let (data, response) = try await session.data(from: components.url!)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw APIError.badStatus(status, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(MoveSafety.self, from: data)
    }

    /// Ranks every gambit in the position (one Stockfish search per candidate, so up to a few seconds).
    func gambits(fen: String, turn: String?, depth: Int = 12) async throws -> GambitReport {
        var components = URLComponents(url: baseURL.appendingPathComponent("gambits"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "fen", value: fen), URLQueryItem(name: "depth", value: String(depth))]
            + (turn.map { [URLQueryItem(name: "turn", value: $0)] } ?? [])
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw APIError.badStatus(status, String(data: data, encoding: .utf8) ?? "")
        }
        return try GambitReport.decode(data)
    }

    /// flip: "auto", "0" (White at the bottom) or "1" (Black at the bottom); turn: "auto", "white" or "black"
    func analyze(jpeg: Data, flip: String, region: Bool, turn: String = "auto", elo: Int? = nil) async throws -> Analysis {
        var components = URLComponents(url: baseURL.appendingPathComponent("analyze"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "flip", value: flip),
            URLQueryItem(name: "region", value: region ? "1" : "0"),
            URLQueryItem(name: "turn", value: turn),
            URLQueryItem(name: "elo", value: elo.map(String.init) ?? "full"),
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: request, from: jpeg)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw APIError.badStatus(status, String(data: data, encoding: .utf8) ?? "")
        }
        return try Analysis.decode(data)
    }
}

/// Where to find Python and the repo, written into the app bundle by macos/build_app.sh.
struct AppConfig: Decodable {
    let python: String
    let repo: String
    let port: Int

    static func load() -> AppConfig? {
        guard let url = Bundle.main.url(forResource: "config", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AppConfig.self, from: data)
    }
}

/// Runs scripts/board_api.py as a child process, logging to ~/Library/Logs/ChessVisionOverlay/board_api.log.
final class ServerProcess {
    private var process: Process?

    var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ChessVisionOverlay/board_api.log")
    }

    func start(_ config: AppConfig) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: config.python)
        process.arguments = ["scripts/board_api.py", "--port", String(config.port)]
        process.currentDirectoryURL = URL(fileURLWithPath: config.repo)
        try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        process.standardOutput = log
        process.standardError = log
        try process.run()
        self.process = process
    }

    var isRunning: Bool { process?.isRunning ?? false }

    func stop() {
        process?.terminate()
        process = nil
    }
}
