"""
Local HTTP API used by the macOS overlay app (macos/ChessVisionOverlay): finds a digital chessboard
in an image, recognizes the position and annotates pins and attacked pieces.

    python scripts/board_api.py [--port 8765]

    GET  /health                       -> {"ok": true}
    GET  /moves?fen=<placement>&square=e4
         -> {"square", "piece", "moves": [{"to", "san", "kind": safe|trade|blunder|wins|mate, "delta"}]}
         rates each legal move of that piece (as if its side were to move) for the hover tracker.
    GET  /gambits?fen=<full FEN, or placement>&turn=white|black&depth=14
         -> gambit explorer for the opening trainer (see chessvision/gambits.py): every book gambit
            and off-book sacrifice for the side to move, ranked by full-strength Stockfish, each with
            its eval, verdict, sacrifice, main line, best replies, search depth, "reasons" (why to play
            it, each flagged engine=true when the engine line shows it, false for a general principle)
            and a short "why", plus "settings"
            (engine, depth, strength). turn is needed with a bare placement (castling then assumed
            from the piece placement). Takes seconds: one search per candidate move.
    POST /analyze?flip=auto|0|1&region=0|1&turn=auto|white|black&elo=800|full  body: PNG or JPEG bytes of a screen capture
         -> {"found": bool, "bbox": [x0, y0, x1, y1] (image pixels, end-exclusive), "fen": str,
             "flip": bool, "flip_source": str, "uncertain": int, "reused": bool, "ms": float,
             "pins": [...], "attacked": [...], "turn": "white"|"black"|null, "turn_source": str,
             "highlights": [squares], "mates": [...], "mates_complete": bool, "threats": [...],
             "forks": [...], "fork_threats": [...], "engine": {...}}
         region=1 means the image is just the board's area (enables faster detection).
         flip=1 means the board is shown from Black's side, flip=0 from White's; flip=auto (default)
         works it out from where each side's pieces stand, and the response's "flip" says which.
         turn=auto works out the side to move from a check, the moves it sees being played, or the
         last-move highlight.
         engine (Stockfish, analysed in the background once the side to move is known):
           {"state": "ready", "cp": int|null, "mate": int|null (both from White's side), "win": -1..1
            (White's winning chances), "depth": int, "critical": bool (the side to move has only one
            move that keeps the evaluation), "loss": pawns the next-best move gives away,
            "best_move": {"from", "to", "san"} when a principal variation is available,
            "brilliant_move": {"from", "to", "san"} when the top move is a Chess.com-style sacrifice},
         "move_review": {"state": "ready"|"thinking"|"not installed", "side", "from", "to", "san",
                         "kind", "symbol", "label", "drop", "best"} for the move just played
           or {"state": "thinking" | "needs side to move" | "illegal position" | "not installed"}

Listens on 127.0.0.1 only. Requests are handled one at a time (the recognizer is not thread-safe).
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from functools import lru_cache
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import chess
import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from live_board import DEFAULT_WEIGHTS, DETECT_MAX_SIDE, REGION_DETECT_MAX_SIDE, Recognizer  # noqa: E402

from chessvision.board_analysis import (  # noqa: E402
    analyze_position, find_move, find_single_move, infer_side_to_move, move_safety, orientation_score, rotate)
from chessvision.engine import EngineAnalyser, engine_board, find_stockfish  # noqa: E402
from chessvision import gambits  # noqa: E402

MAX_BODY = 64 * 1024 * 1024


@lru_cache(maxsize=512)
def cached_move_safety(fen: str, square: str) -> dict:
    return move_safety(chess.BaseBoard(fen), square)


@lru_cache(maxsize=256)
def cached_analysis(fen: str, turn: chess.Color | None) -> dict:
    return analyze_position(chess.BaseBoard(fen), turn)


class OrientationTracker:
    """Which colour is at the bottom of the screen, from where each side's pieces stand (see
    orientation_score). Decided on the first position that is clear enough (|score| >= 1) and kept
    after that, unless a position strongly says the opposite (|score| >= 2.5), e.g. a new game shown
    from the other side. Only positions seen in two requests in a row count, so one misread frame
    never turns the board."""

    DECIDE, SWITCH = 1.0, 2.5

    def __init__(self):
        self.flipped = False
        self.decided = False
        self.candidate: str | None = None

    def resolve(self, seen_fen: str, requested: str) -> tuple[bool, str]:
        """seen_fen = the board read as if White were at the bottom. Returns (Black at the bottom, how decided)."""
        if requested in ("0", "1"):
            return requested == "1", "set in menu"
        stable, self.candidate = seen_fen == self.candidate, seen_fen
        if stable:
            score = orientation_score(chess.BaseBoard(seen_fen))
            if not self.decided and abs(score) >= self.DECIDE:
                self.flipped, self.decided = score < 0, True
            elif self.decided and (score >= self.SWITCH if self.flipped else score <= -self.SWITCH):
                self.flipped = not self.flipped
        return self.flipped, "from piece positions" if self.decided else "not sure yet, assuming White"


def _rotate_square(name: str) -> str:
    return chess.square_name(63 - chess.parse_square(name))


class TurnTracker:
    """Side to move for the position on screen, in order of preference:
    1. a king in check (only the side to move can be in check)
    2. the move it saw being played: the previous stable position plus one legal move gives this one
       (positions already seen keep the side they had, which handles stepping back through a game)
    3. the last-move highlight
    A position counts as "stable" once it has been seen in two requests in a row, so a one-frame
    misread is never taken for a move. The known side is kept while the position stays the same."""

    MEMORY = 2000

    def __init__(self):
        self.candidate: str | None = None
        self.stable: str | None = None
        self.known: dict[str, tuple[chess.Color, str]] = {}   # placement -> (side to move, how decided)
        self.last_move: tuple[str, chess.Color, chess.Move, str, str] | None = None  # before, mover, move, san, after

    def _remember(self, fen: str, turn: chess.Color, source: str) -> None:
        self.known.pop(fen, None)
        self.known[fen] = (turn, source)
        while len(self.known) > self.MEMORY:
            self.known.pop(next(iter(self.known)))

    def resolve(self, fen: str, highlights, requested: str) -> tuple[chess.Color | None, str]:
        placement = chess.BaseBoard(fen)
        if fen != self.stable and fen == self.candidate:  # just became stable
            if self.stable is not None:
                before_turn = self.known[self.stable][0] if self.stable in self.known else None
                forward = find_single_move(chess.BaseBoard(self.stable), placement, turn=before_turn)
                if forward is None and before_turn is not None:
                    forward = find_single_move(chess.BaseBoard(self.stable), placement)
                if forward is not None:
                    mover, move, san = forward
                    self.last_move = (self.stable, mover, move, san, fen)
                    if fen not in self.known:
                        self._remember(fen, not mover, f"saw {'' if mover else '…'}{san}")
                else:
                    self.last_move = None
                    if fen not in self.known:
                        found = find_move(chess.BaseBoard(self.stable), placement)
                        if found is not None:
                            self._remember(fen, *found)
            self.stable = fen
        self.candidate = fen

        if requested in ("white", "black"):
            return requested == "white", "set in menu"
        turn, source = infer_side_to_move(placement, highlights)
        if source == "check":
            return turn, source
        if fen in self.known:
            return self.known[fen]
        if turn is not None:  # last-move highlight
            if fen == self.stable:
                self._remember(fen, turn, source)
            return turn, source
        return None, source


def engine_payload(analyser: EngineAnalyser | None, fen: str, turn: chess.Color | None, elo: int | None = None) -> dict:
    if analyser is None:
        return {"state": "not installed"}
    if turn is None:
        return {"state": "needs side to move"}
    return analyser.request(fen, turn, elo=elo) or {"state": "thinking"}


def review_payload(analyser: EngineAnalyser | None, tracker: TurnTracker, fen: str) -> dict | None:
    if tracker.last_move is None or tracker.last_move[4] != fen:
        return None
    before_fen, mover, move, san, after_fen = tracker.last_move
    if analyser is None:
        return {"state": "not installed", "side": "white" if mover else "black",
                "from": chess.square_name(move.from_square), "to": chess.square_name(move.to_square), "san": san}
    return analyser.review_move(before_fen, mover, move, san, after_fen)


def _parse_elo(raw: str | None, default: int | None) -> int | None:
    if raw is None:
        return default
    if raw in ("full", "0", ""):
        return None
    try:
        value = int(raw)
        return value if value > 0 else None
    except ValueError:
        return default


def parse_gambit_query(q: dict) -> tuple[chess.Board, int]:
    """The position and depth of a /gambits request; ValueError when they don't make a legal position."""
    fen = q["fen"][0]
    depth = min(max(int(q.get("depth", [gambits.DEFAULT_DEPTH])[0]), 1), 22)
    if " " in fen.strip():
        board = chess.Board(fen)
    else:
        turn = {"white": chess.WHITE, "black": chess.BLACK}[q["turn"][0]]
        board = engine_board(chess.BaseBoard(fen), turn)
    if board is None or not board.is_valid():
        raise ValueError("illegal position")
    return board, depth


def make_handler(recognizer: Recognizer, analyser: EngineAnalyser | None = None, default_elo: int | None = None):
    tracker = TurnTracker()
    orientation = OrientationTracker()

    tracking = {"frames": 0, "detected": 0, "region": False}

    class Handler(BaseHTTPRequestHandler):
        gambit_engine = None

        def _send(self, status: int, payload: dict) -> None:
            body = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):  # noqa: N802
            url = urlparse(self.path)
            if url.path == "/health":
                self._send(200, {"ok": True})
            elif url.path == "/tracking":
                self._send(200, tracking)
            elif url.path == "/moves":
                q = parse_qs(url.query)
                try:
                    fen, square = q["fen"][0].split()[0], q["square"][0]
                    chess.BaseBoard(fen)
                    chess.parse_square(square)
                except (KeyError, IndexError, ValueError):
                    self._send(400, {"error": "need ?fen=<piece placement>&square=<e.g. e4>"})
                    return
                self._send(200, cached_move_safety(fen, square))
            elif url.path == "/gambits":
                if analyser is None:
                    self._send(200, {"state": "not installed"})
                    return
                try:
                    board, depth = parse_gambit_query(parse_qs(url.query))
                except (KeyError, IndexError, ValueError):
                    self._send(400, {"error": "need ?fen=<full FEN> or ?fen=<placement>&turn=white|black, "
                                              "a legal position, optional &depth=1..22"})
                    return
                if Handler.gambit_engine is None:  # its own process: the analyser's engine is busy on its thread
                    Handler.gambit_engine = gambits.open_engine(analyser.path)
                self._send(200, {"state": "ready", **gambits.explore(board, Handler.gambit_engine, depth=depth)})
            else:
                self._send(404, {"error": "not found"})

        def do_POST(self):  # noqa: N802
            url = urlparse(self.path)
            if url.path != "/analyze":
                self._send(404, {"error": "not found"})
                return
            length = int(self.headers.get("Content-Length") or 0)
            if not 0 < length <= MAX_BODY:
                self._send(400, {"error": "missing or too large image body"})
                return
            img = cv2.imdecode(np.frombuffer(self.rfile.read(length), np.uint8), cv2.IMREAD_COLOR)
            if img is None:
                self._send(400, {"error": "could not decode image"})
                return
            q = parse_qs(url.query)
            requested_flip = q.get("flip", ["auto"])[0]
            region = q.get("region", ["0"])[0] == "1"
            requested_turn = q.get("turn", ["auto"])[0]
            requested_elo = _parse_elo(q.get("elo", [None])[0], default_elo)

            start = time.perf_counter()
            # always read the board as if White were at the bottom, then turn it if it isn't
            result = recognizer.recognize(img, False, REGION_DETECT_MAX_SIDE if region else DETECT_MAX_SIDE)
            tracking["frames"] += 1
            tracking["detected"] += int(result.fen is not None)
            tracking["region"] = region
            tracking["found"] = result.fen is not None
            payload = {"found": result.fen is not None, "image": [img.shape[1], img.shape[0]],
                       "pins": [], "attacked": [], "mates": [], "threats": [], "forks": [], "fork_threats": []}
            if result.fen is not None:
                flipped, flip_source = orientation.resolve(result.fen, requested_flip)
                fen = rotate(chess.BaseBoard(result.fen)).board_fen() if flipped else result.fen
                highlights = [_rotate_square(s) for s in result.highlights] if flipped else list(result.highlights)
                turn, source = tracker.resolve(fen, highlights, requested_turn)
                payload.update(bbox=list(result.bbox), fen=fen, flip=flipped, flip_source=flip_source,
                               uncertain=result.uncertain, reused=result.reused, highlights=highlights,
                               turn=None if turn is None else ("white" if turn else "black"), turn_source=source,
                               engine=engine_payload(analyser, fen, turn, elo=requested_elo),
                               move_review=review_payload(analyser, tracker, fen), **cached_analysis(fen, turn))
            payload["ms"] = round((time.perf_counter() - start) * 1000, 1)
            self._send(200, payload)

        def log_message(self, fmt, *args):  # keep the console quiet
            pass

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description="Board recognition API for the overlay app.")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--weights", type=Path, default=DEFAULT_WEIGHTS)
    parser.add_argument("--stockfish", help="Stockfish binary (default: on PATH or in /opt/homebrew/bin)")
    parser.add_argument("--think-time", type=float, default=0.6, help="seconds of Stockfish time per position")
    parser.add_argument("--elo", type=int, default=None, help="target Elo for best_move (default: full strength)")
    parser.add_argument("--no-engine", action="store_true", help="don't start Stockfish")
    args = parser.parse_args()
    if not args.weights.exists():
        print(f"Classifier weights not found: {args.weights}", file=sys.stderr)
        return 2
    recognizer = Recognizer(args.weights)
    analyser = None
    stockfish = None if args.no_engine else find_stockfish(args.stockfish)
    if stockfish:
        analyser = EngineAnalyser(stockfish, think_time=args.think_time)
        print(f"engine: {analyser.name} ({stockfish})", flush=True)
    elif not args.no_engine:
        print("engine: Stockfish not found (brew install stockfish); eval bar and critical-move warnings are off", flush=True)
    server = HTTPServer(("127.0.0.1", args.port), make_handler(recognizer, analyser, default_elo=args.elo))
    print(f"board API listening on http://127.0.0.1:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        if analyser is not None:
            analyser.close()
        if server.RequestHandlerClass.gambit_engine is not None:
            server.RequestHandlerClass.gambit_engine.quit()
    return 0


if __name__ == "__main__":
    sys.exit(main())
