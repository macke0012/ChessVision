"""
Gambit explorer for the opening trainer: every gambit the side to move can play in a position, ranked
by Stockfish.

Candidates come from two places:
  * book   - gambit moves from the Lichess ECO lines in macos/openings/*.tsv (a line whose name ends
             in "Gambit" or "Countergambit" offers a gambit with its last move, the rule
             macos/build_openings.py uses), matched on the position so transpositions count;
  * engine - any other legal move that gives up at least a pawn by static exchange (see()) or leaves
             material newly undefended (exposed_material()).

Each candidate gets one full-strength MultiPV search of the position after it, so the opponent's best
replies and the expected main line come out of the same search as the rating. The rating is that
search's best score from the gambit player's side; options are ranked on it, best first. Off-book
moves that score worse than OFF_BOOK_FLOOR are plain blunders, not gambits, and are left out (and
counted). The result states the depth each search reached and the engine settings.

    python -m chessvision.gambits "<FEN>" [--depth 14]
"""
from __future__ import annotations

import argparse
import csv
import json
import time
from functools import lru_cache
from pathlib import Path

import chess
import chess.engine

from .board_analysis import VALUES, exposed_material, see
from .engine import MATE_SCORE, find_stockfish, winning_chances

BOOK_DIR = Path(__file__).resolve().parents[1] / "macos" / "openings"
DEFAULT_DEPTH = 14
SEARCH_TIME = 3.0       # seconds cap per search, so a busy middlegame can't stall the explorer
REPLIES = 3
OFF_BOOK_FLOOR = -300   # centipawns: an off-book "sacrifice" scoring worse than this is a blunder
VERDICTS = ((-50, "sound"), (-150, "speculative"), (-300, "dubious"))  # else "unsound"
ENGINE_OPTIONS = {"Threads": 2, "Hash": 64}


def _is_gambit_name(name: str) -> bool:
    tail = name.split(":")[-1].split(",")[-1].strip()
    return tail.endswith("Gambit") or tail.endswith("Countergambit")


@lru_cache(maxsize=1)
def book_gambits() -> dict[tuple[str, bool], dict[str, str]]:
    """(board_fen, turn) -> {uci: name} for every gambit move in the ECO book, the shortest line's name."""
    found: dict[tuple[str, bool], dict[str, tuple[int, str]]] = {}
    for tsv in sorted(BOOK_DIR.glob("*.tsv")):
        with tsv.open(encoding="utf-8") as handle:
            for row in csv.DictReader(handle, delimiter="\t"):
                if not _is_gambit_name(row["name"]):
                    continue
                board = chess.Board()
                tokens = [t for t in row["pgn"].split() if not (t[0].isdigit() and "." in t)]
                for token in tokens[:-1]:
                    board.push_san(token)
                move = board.parse_san(tokens[-1])
                names = found.setdefault((board.board_fen(), board.turn), {})
                if move.uci() not in names or len(tokens) < names[move.uci()][0]:
                    names[move.uci()] = (len(tokens), row["name"])
    return {key: {uci: name for uci, (_, name) in moves.items()} for key, moves in found.items()}


def material_offered(board: chess.Board, move: chess.Move) -> tuple[int, str]:
    """(pawns of material `move` puts en prise, what is offered), (0, "") for a safe move."""
    exchange = see(board, move)
    if exchange < 0:
        return -exchange, chess.piece_name(board.piece_type_at(move.from_square))
    exposed = exposed_material(board, move)
    return exposed, ("pawn" if exposed < 3 else "piece") if exposed else ""


def _material(board: chess.Board, color: chess.Color) -> int:
    return sum(VALUES[p.piece_type] * (1 if p.color == color else -1)
               for p in board.piece_map().values() if p.piece_type != chess.KING)


def _score(score: chess.engine.PovScore, color: chess.Color) -> dict:
    pov = score.pov(color)
    cp, mate = pov.score(), pov.mate()
    return {"cp": cp, "mate": mate,
            "text": f"#{mate}" if mate is not None else f"{cp / 100:+.2f}",
            "win": round(winning_chances(pov.score(mate_score=MATE_SCORE)), 3)}


def _verdict(cp: int) -> str:
    return next((label for floor, label in VERDICTS if cp >= floor), "unsound")


def _san_line(board: chess.Board, moves: list[chess.Move]) -> list[str]:
    b, out = board.copy(stack=False), []
    for move in moves:
        if move not in b.legal_moves:
            break
        out.append(b.san(move))
        b.push(move)
    return out


def candidates(board: chess.Board) -> list[dict]:
    """Every gambit move available: book gambits first, then off-book moves that offer material."""
    book = book_gambits().get((board.board_fen(), board.turn), {})
    out = []
    for move in board.legal_moves:
        if move.promotion not in (None, chess.QUEEN):
            continue
        material, what = material_offered(board, move)
        name = book.get(move.uci())
        if name is None and material < 1:
            continue
        out.append({"move": move, "source": "book" if name else "engine", "name": name,
                    "material": material, "what": what})
    return sorted(out, key=lambda c: c["source"] != "book")


def explore(board: chess.Board, engine: chess.engine.SimpleEngine, depth: int = DEFAULT_DEPTH,
            search_time: float = SEARCH_TIME, replies: int = REPLIES) -> dict:
    """Rank every gambit available in `board` with `engine` (see the module docstring)."""
    start = time.perf_counter()
    side = board.turn
    limit = chess.engine.Limit(depth=depth, time=search_time)
    result = {"fen": board.fen(), "side": "white" if side else "black", "gambits": [], "discarded": 0,
              "settings": {"engine": engine.id.get("name", "Stockfish"), "depth": depth,
                           "time_cap_s": search_time, **ENGINE_OPTIONS,
                           "strength": "full (Skill Level 20, UCI_LimitStrength off)"}}
    if board.is_game_over():
        return result
    best = engine.analyse(board, limit)
    result["best"] = {"san": board.san(best["pv"][0]), "depth": best.get("depth", 0), **_score(best["score"], side)}
    material_before = _material(board, side)

    for cand in candidates(board):
        move = cand["move"]
        after = board.copy()
        after.push(move)
        if after.is_game_over():
            continue
        lines = engine.analyse(after, limit, multipv=min(replies, after.legal_moves.count()))
        lines = [line for line in lines if line.get("pv") and "score" in line]
        if not lines:
            continue
        rating = _score(lines[0]["score"], side)
        cp = lines[0]["score"].pov(side).score(mate_score=MATE_SCORE)
        if cand["source"] == "engine" and cp < OFF_BOOK_FLOOR:
            result["discarded"] += 1
            continue
        main = [move] + lines[0]["pv"]
        end = board.copy(stack=False)
        for m in main:
            if m not in end.legal_moves:
                break
            end.push(m)
        sac = f"{cand['what']} sacrifice (net -{cand['material']} in pawn units)" \
            if cand["material"] else "book gambit (no material en prise right away)"
        result["gambits"].append({
            "san": board.san(move), "uci": move.uci(), "source": cand["source"], "name": cand["name"],
            "sacrifice": {"kind": "pawn" if cand["what"] == "pawn" else "piece" if cand["what"] else None,
                          "material": cand["material"], "label": sac},
            "eval": rating, "verdict": _verdict(cp), "score": cp,
            "vs_best": round((best["score"].pov(side).score(mate_score=MATE_SCORE) - cp) / 100, 2),
            "depth": min(line.get("depth", 0) for line in lines),
            "line": _san_line(board, main),
            "material_after_line": _material(end, side) - material_before,
            "replies": [{"san": after.san(line["pv"][0]), "eval": _score(line["score"], side),
                         "line": _san_line(after, line["pv"])} for line in lines],
        })

    result["gambits"].sort(key=lambda g: (-g["score"], g["source"] != "book"))
    for rank, gambit in enumerate(result["gambits"], 1):
        gambit["rank"] = rank
    result["ms"] = round((time.perf_counter() - start) * 1000)
    return result


def open_engine(path: str | None = None) -> chess.engine.SimpleEngine:
    found = find_stockfish(path)
    if found is None:
        raise FileNotFoundError("Stockfish not found (brew install stockfish)")
    engine = chess.engine.SimpleEngine.popen_uci(found)
    engine.configure(ENGINE_OPTIONS)
    return engine


def format_report(result: dict) -> str:
    s = result["settings"]
    out = [f"Gambits for {result['side']} in {result['fen']}",
           f"{s['engine']}, depth {s['depth']} (cap {s['time_cap_s']}s per search), {s['strength']}, "
           f"{s['Threads']} threads, {s['Hash']} MB hash. Evals are from {result['side']}'s side."]
    if "best" in result:
        b = result["best"]
        out.append(f"Best move for comparison: {b['san']} {b['text']} (depth {b['depth']})")
    if not result["gambits"]:
        out.append("No gambit available in this position.")
    for g in result["gambits"]:
        where = f"book: {g['name']}" if g["name"] else "off-book"
        out.append(f"{g['rank']}. {g['san']:<6} {g['eval']['text']:>6}  {g['verdict']:<11} "
                   f"{g['sacrifice']['label']}; {where}; costs {g['vs_best']:+.2f} vs best; depth {g['depth']}")
        out.append(f"     line: {' '.join(g['line'])}  (material at end: {g['material_after_line']:+d})")
        out.append("     replies: " + ", ".join(f"{r['san']} {r['eval']['text']}" for r in g["replies"]))
    if result["discarded"]:
        out.append(f"({result['discarded']} off-book sacrifices scored below "
                   f"{OFF_BOOK_FLOOR / 100:+.1f} and were left out as blunders)")
    out.append(f"{result.get('ms', 0)} ms")
    return "\n".join(out)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("fen", nargs="?", default=chess.STARTING_FEN)
    parser.add_argument("--depth", type=int, default=DEFAULT_DEPTH)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    engine = open_engine()
    try:
        result = explore(chess.Board(args.fen), engine, depth=args.depth)
    finally:
        engine.quit()
    print(json.dumps(result, indent=1) if args.json else format_report(result))


if __name__ == "__main__":
    main()
