"""
Stockfish in the background, for the overlay: an evaluation for the eval bar, and a warning when the
side to move faces a critical move (only one move keeps the evaluation).

Positions are analysed one at a time on a worker thread, newest first, so the 10-a-second recognition
loop never waits for the engine. A search is cut short when a newer position comes in; results are
cached, so stepping back through a game shows them again at once.

"Critical" uses lichess's winning-chances scale (-1..1): the position is critical when the second-best
move scores at least 0.3 lower than the best, which is the gap lichess calls a blunder. A position
with only one legal move is never critical (there is nothing to choose).
"""
from __future__ import annotations

import hashlib
import logging
import math
import random
import shutil
import threading
from collections import OrderedDict
from pathlib import Path

import chess
import chess.engine

from .board_analysis import exposed_material, is_sacrifice, playable, see

log = logging.getLogger(__name__)

SEARCH_PATHS = ("/opt/homebrew/bin/stockfish", "/usr/local/bin/stockfish", "/usr/bin/stockfish")
CRITICAL_GAP = 0.3     # winning-chances gap (-1..1 scale) between the best and second-best move
MATE_SCORE = 10_000    # centipawns a mate counts as
MIN_DEPTH = 12         # a search cut short before this depth is thrown away
CACHE_SIZE = 4000


def find_stockfish(path: str | None = None) -> str | None:
    """The Stockfish binary: `path` if given, else on PATH, else in the usual Homebrew places."""
    if path:
        return path if Path(path).exists() else None
    found = shutil.which("stockfish")
    return found or next((p for p in SEARCH_PATHS if Path(p).exists()), None)


def winning_chances(cp: float) -> float:
    """lichess's mapping from centipawns to winning chances, -1 (lost) .. 1 (won)."""
    return 2 / (1 + math.exp(-0.00368208 * cp)) - 1


def engine_board(placement: chess.BaseBoard, turn: chess.Color) -> chess.Board | None:
    """A legal Board for the engine, with every castling right the piece placement still allows
    (castling and en passant can't be seen on a screenshot)."""
    board = playable(placement, turn)
    if board is None:
        return None
    board.set_castling_fen("KQkq")
    board.castling_rights = board.clean_castling_rights()
    return board


def _elo_params(elo: int) -> tuple[int, int, float]:
    """Return (search depth, candidate count, win-probability temperature) for a target Elo."""
    if elo <= 900:
        return 2, 8, max(0.05, 0.09 + (800 - elo) * 0.0001)
    if elo <= 1300:
        return 4, 6, 0.05
    if elo <= 1700:
        return 6, 4, 0.03
    return 9, 3, 0.015


def _pov_prob(white_win: float, turn: chess.Color) -> float:
    """Convert White's winning chances (-1..1) to `turn`'s expected score (0..1)."""
    return 0.5 * (1.0 + white_win) if turn == chess.WHITE else 0.5 * (1.0 - white_win)


def _explain_move(before_eval: dict, after_eval: dict, before_board: chess.Board, move: chess.Move,
                  kind: str, p_before: float) -> str:
    """Short plain-English explanation of why `move` received its classification."""
    piece_type = before_board.piece_type_at(move.from_square)
    piece_name = chess.piece_name(piece_type) if piece_type else "piece"
    to_name = chess.square_name(move.to_square)
    best_payload = before_eval.get("top_payload") or {}
    best_san = best_payload.get("san")
    reply_san = after_eval.get("reply_san")
    after_board = before_board.copy(stack=False)
    after_board.push(move)
    exchange = see(before_board, move)
    after_mate = after_eval.get("mate")

    if kind == "brilliant":
        if exchange <= -2:
            if after_mate is not None and after_mate < 0:
                return f"Sacrifices the {piece_name} for a forced mate"
            return f"Sacrifices the {piece_name} for a winning attack"
        return "Leaves a piece en prise for a strong tactical counter"
    if kind == "great":
        return "Only move that holds the position" if p_before < 0.70 else "Only move that keeps the advantage"
    if kind == "best":
        if after_eval.get("mated"):
            return "Delivers checkmate"
        if before_board.is_capture(move) and exchange > 0:
            return "Wins material cleanly"
        if after_board.is_check():
            return "Strong check keeping control"
        return "Top engine move"
    if kind == "excellent":
        return f"Almost equal to {best_san}" if best_san else "Keeps the evaluation"
    if kind == "good":
        return "Solid playable move"

    # inaccuracy / mistake / blunder
    if after_mate is not None and after_mate > 0:
        via = f" with {reply_san}" if reply_san else ""
        return f"Allows mate in {after_mate}{via}"
    before_mate = before_eval.get("mate")
    if before_mate is not None and before_mate > 0 and (after_mate is None or after_mate >= 0):
        return f"Misses mate in {before_mate} with {best_san}" if best_san else f"Misses mate in {before_mate}"
    if exchange <= -1:
        via = f"; {reply_san} wins it" if reply_san else ""
        return f"Puts the {piece_name} on {to_name} en prise{via}"
    exposed = exposed_material(before_board, move)
    if exposed >= 1:
        via = f"; {reply_san} takes advantage" if reply_san else ""
        return f"Leaves material undefended{via}"
    top_uci = before_eval.get("top_uci")
    if top_uci:
        top_move = chess.Move.from_uci(top_uci)
        if top_move in before_board.legal_moves and see(before_board, top_move) >= 2 and best_san:
            return f"Misses winning material with {best_san}"
    before_cp = before_eval.get("cp")
    after_cp = after_eval.get("cp")
    if before_cp is not None and after_cp is not None:
        # before_cp is from mover's POV; after_cp is from opponent's POV
        lost = (before_cp + after_cp) / 100.0
        if lost >= 0.4:
            via = f"; {reply_san} presses the edge" if reply_san else ""
            return f"Drops ~{lost:.1f} pawns{via}"
    return "Gives up advantage" + (f" vs {best_san}" if best_san else "")


def classify_move(before_eval: dict, after_eval: dict, before_board: chess.Board, move: chess.Move) -> dict:
    """Classify `move` played from `before_board` using full-strength before/after evaluations."""
    turn = before_board.turn
    p_before = _pov_prob(before_eval["win"], turn)
    p_after = _pov_prob(after_eval["win"], turn)
    second_win = before_eval.get("second_win")
    p_second = _pov_prob(second_win, turn) if second_win is not None else None
    drop = max(0.0, p_before - p_after)
    is_top = move.uci() == before_eval.get("top_uci")
    only_good = p_second is not None and (p_before - p_second) >= 0.15 and p_second < 0.86
    sac = p_after > 0.32 and (p_second is None or p_second < 0.86) and is_sacrifice(before_board, move)

    if after_eval.get("mated"):
        kind, symbol, label = "best", "★", "Best"
    elif (is_top or drop <= 0.015) and (move.uci() == before_eval.get("brilliant_uci") or sac):
        kind, symbol, label = "brilliant", "!!", "Brilliant"
    elif is_top and only_good:
        kind, symbol, label = "great", "!", "Great"
    elif is_top or drop <= 0.01:
        kind, symbol, label = "best", "★", "Best"
    elif drop <= 0.025:
        kind, symbol, label = "excellent", "✓", "Excellent"
    elif drop <= 0.055:
        kind, symbol, label = "good", "✓", "Good"
    elif drop <= 0.105:
        kind, symbol, label = "inaccuracy", "?!", "Inaccuracy"
    elif drop <= 0.20:
        kind, symbol, label = "mistake", "?", "Mistake"
    else:
        kind, symbol, label = "blunder", "??", "Blunder"

    out: dict = {
        "kind": kind,
        "symbol": symbol,
        "label": label,
        "drop": round(drop, 3),
        "reason": _explain_move(before_eval, after_eval, before_board, move, kind, p_before),
    }
    if kind in ("inaccuracy", "mistake", "blunder") and before_eval.get("top_payload"):
        out["best"] = before_eval["top_payload"]
    return out


class EngineAnalyser:
    """Analyses (piece placement, side to move) pairs with Stockfish on a worker thread."""

    def __init__(self, path: str, think_time: float = 0.6, max_depth: int = 22, threads: int = 2, hash_mb: int = 64):
        self.path, self.think_time, self.max_depth = path, think_time, max_depth
        self.options = {"Threads": threads, "Hash": hash_mb}
        self.engine = self._start()
        self.cache: OrderedDict[tuple[str, bool, int | None], dict] = OrderedDict()
        self.evals: OrderedDict[tuple[str, bool], dict] = OrderedDict()
        self.reviews: OrderedDict[tuple[str, bool, str, str], dict] = OrderedDict()
        self.pending: tuple[str, bool, int | None] | None = None
        self.pending_review: tuple[str, bool] | None = None
        self.preview: dict | None = None
        self.lock = threading.Condition()
        threading.Thread(target=self._work, name="stockfish", daemon=True).start()

    def _start(self) -> chess.engine.SimpleEngine:
        engine = chess.engine.SimpleEngine.popen_uci(self.path)
        engine.configure(self.options)
        return engine

    @property
    def name(self) -> str:
        return self.engine.id.get("name", "Stockfish")

    def request(self, fen: str, turn: chess.Color, elo: int | None = None) -> dict | None:
        """Return the cached result, a depth-qualified preview, or None while searching."""
        elo = elo if elo and elo > 0 else None
        key = (fen, turn, elo)
        with self.lock:
            if key in self.cache:
                self.cache.move_to_end(key)
                return self.cache[key]
            if self.pending == key:
                return self.preview
            self.pending = key
            self.preview = None
            self.lock.notify()
        return None

    def review_move(self, before_fen: str, turn: chess.Color, move: chess.Move, san: str, after_fen: str) -> dict:
        """Classify a move that was just played, waiting for full-strength before/after evals if needed."""
        side = "white" if turn else "black"
        base = {"side": side, "from": chess.square_name(move.from_square),
                "to": chess.square_name(move.to_square), "san": san}
        review_key = (before_fen, turn, move.uci(), after_fen)
        with self.lock:
            if review_key in self.reviews:
                self.reviews.move_to_end(review_key)
                return self.reviews[review_key]
            before_eval = self.evals.get((before_fen, turn))
            after_eval = self.evals.get((after_fen, not turn))
            if before_eval is None and self.pending_review != (before_fen, turn):
                self.pending_review = (before_fen, turn)
                self.lock.notify()
            if before_eval is None or after_eval is None:
                return {"state": "thinking", **base}

        if "win" not in before_eval or "win" not in after_eval:
            return {"state": "illegal position", **base}
        board = engine_board(chess.BaseBoard(before_fen), turn)
        if board is None or move not in board.legal_moves:
            return {"state": "illegal position", **base}
        review = {"state": "ready", **base, **classify_move(before_eval, after_eval, board, move)}
        with self.lock:
            self.reviews[review_key] = review
            while len(self.reviews) > CACHE_SIZE:
                self.reviews.popitem(last=False)
        return review

    def close(self) -> None:
        try:
            self.engine.quit()
        except Exception:  # noqa: BLE001 - the engine may already be gone
            pass

    def _work(self) -> None:
        while True:
            with self.lock:
                while self.pending is None and self.pending_review is None:
                    self.lock.wait()
                if self.pending is not None:
                    key = self.pending
                    is_review = False
                else:
                    key = (*self.pending_review, None)
                    is_review = True
            result = None
            try:
                result = self._analyse(*key)
            except chess.engine.EngineTerminatedError:
                log.warning("Stockfish stopped; restarting it")
                self.engine = self._start()
                continue
            except Exception:  # noqa: BLE001 - keep the worker alive whatever one position does
                log.exception("analysis failed for %s", key)
                continue
            finally:
                with self.lock:
                    if not is_review and self.pending == key:
                        self.pending = None
                        self.preview = None
                    elif is_review and self.pending_review == key[:2]:
                        self.pending_review = None
                    if result is not None:
                        self.cache[key] = result
                        while len(self.cache) > CACHE_SIZE:
                            self.cache.popitem(last=False)

    def _pick_elo_move(self, board: chess.Board, legal: list[chess.Move], elo: int) -> chess.Move | None:
        """Choose a human-strength move for `elo` via a fast shallow MultiPV sample."""
        depth, count, temperature = _elo_params(elo)
        lines = self.engine.analyse(board, chess.engine.Limit(depth=depth), multipv=min(count, len(legal)))
        candidates = [(info["pv"][0], info["score"].pov(board.turn).score(mate_score=MATE_SCORE))
                      for info in lines if info.get("pv") and "score" in info and info["pv"][0] in legal]
        if not candidates:
            return None
        probs = [0.5 * (winning_chances(score) + 1.0) for _, score in candidates]
        best_p = probs[0]
        weights = [math.exp(-(best_p - p) / temperature) for p in probs]
        seed = hashlib.sha256(f"{board.board_fen()}|{int(board.turn)}|{elo}".encode()).digest()
        return random.Random(seed).choices([move for move, _ in candidates], weights=weights, k=1)[0]

    def _store_eval(self, fen: str, turn: chess.Color, summary: dict) -> None:
        with self.lock:
            self.evals[(fen, turn)] = summary
            self.evals.move_to_end((fen, turn))
            while len(self.evals) > CACHE_SIZE:
                self.evals.popitem(last=False)

    def _analyse(self, fen: str, turn: chess.Color, elo: int | None = None) -> dict | None:
        board = engine_board(chess.BaseBoard(fen), turn)
        if board is None:
            self._store_eval(fen, turn, {"state": "illegal position"})
            return {"state": "illegal position"}
        legal = list(board.legal_moves)
        if not legal:  # checkmate or stalemate on the board
            mated = board.is_check()
            win = (-1.0 if turn == chess.WHITE else 1.0) if mated else 0.0
            self._store_eval(fen, turn, {"win": win, "second_win": None, "top_uci": None,
                                          "top_payload": None, "brilliant_uci": None, "mated": mated})
            return {"state": "ready", "cp": None if mated else 0, "mate": 0 if mated else None,
                    "win": win, "depth": 0, "critical": False, "loss": 0.0}

        elo_move = self._pick_elo_move(board, legal, elo) if elo and len(legal) > 1 else None

        limit = chess.engine.Limit(time=self.think_time, depth=self.max_depth)
        count = min(2, len(legal))
        with self.engine.analysis(board, limit, multipv=count) as analysis:
            for info in analysis:
                with self.lock:
                    if self.pending is not None and self.pending != (fen, turn, elo):
                        analysis.stop()
                        break
                    # Publish once after both variations finish the same depth.
                    if (self.preview is None and info.get("multipv", 1) == count
                            and info.get("depth", 0) >= MIN_DEPTH):
                        lines = analysis.multipv
                        if len(lines) == count and all("score" in line and line.get("depth") == info["depth"]
                                                       for line in lines):
                            preview = self._result(board, legal, lines, elo=elo, elo_move=elo_move)
                            self.preview = preview
                            self._store_eval(fen, turn, self._eval_summary(board, legal, lines, preview))
            lines = [info for info in analysis.multipv if "score" in info]
        if not lines or lines[0].get("depth", 0) < MIN_DEPTH:
            return None  # cut short: analyse it again when it comes back

        result = self._result(board, legal, lines, elo=elo, elo_move=elo_move)
        self._store_eval(fen, turn, self._eval_summary(board, legal, lines, result))
        return result

    @staticmethod
    def _eval_summary(board: chess.Board, legal: list[chess.Move], lines, result: dict) -> dict:
        best_score = lines[0]["score"]
        best_white = best_score.white()
        best_pov = best_score.pov(board.turn)
        second_win = None
        if len(lines) >= 2 and len(legal) >= 2:
            second_win = winning_chances(lines[1]["score"].white().score(mate_score=MATE_SCORE))
        pv = lines[0].get("pv")
        top_move = pv[0] if pv and pv[0] in legal else None
        top_payload = EngineAnalyser._move_payload(board, top_move) if top_move is not None else None
        brilliant = result.get("brilliant_move")
        return {
            "win": winning_chances(best_white.score(mate_score=MATE_SCORE)),
            "cp": best_pov.score(),
            "mate": best_pov.mate(),
            "second_win": second_win,
            "top_uci": top_move.uci() if top_move is not None else None,
            "top_payload": top_payload,
            "reply_san": top_payload["san"] if top_payload else None,
            "brilliant_uci": top_move.uci() if brilliant and top_move is not None else None,
            "mated": False,
        }

    @staticmethod
    def _move_payload(board: chess.Board, move: chess.Move) -> dict:
        return {"from": chess.square_name(move.from_square),
                "to": chess.square_name(move.to_square), "san": board.san(move)}

    @staticmethod
    def _result(board, legal, lines, elo: int | None = None, elo_move: chess.Move | None = None) -> dict:
        turn = board.turn
        best = lines[0]["score"]
        white = best.white()
        result = {"state": "ready", "cp": white.score(), "mate": white.mate(),
                  "win": round(winning_chances(white.score(mate_score=MATE_SCORE)), 3),
                  "depth": lines[0].get("depth", 0), "critical": False, "loss": 0.0}
        if elo:
            result["elo"] = elo
        pv = lines[0].get("pv")
        top_move = pv[0] if pv and pv[0] in legal else None
        move = elo_move if elo_move in legal else top_move
        if move is not None:
            result["best_move"] = EngineAnalyser._move_payload(board, move)
        if len(lines) >= 2 and len(legal) >= 2:
            first = best.pov(turn).score(mate_score=MATE_SCORE)
            second = lines[1]["score"].pov(turn).score(mate_score=MATE_SCORE)
            gap = winning_chances(first) - winning_chances(second)
            result["critical"] = gap >= CRITICAL_GAP
            result["loss"] = round(min(first - second, 2000) / 100, 1)  # pawns the next-best move gives away
            if top_move is not None and first > -200 and second < 500 and is_sacrifice(board, top_move):
                result["brilliant_move"] = EngineAnalyser._move_payload(board, top_move)
        return result
