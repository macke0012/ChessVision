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


def _developed(board: chess.Board, color: chess.Color) -> int:
    back = 0 if color == chess.WHITE else 7
    return sum(chess.square_rank(sq) != back
               for sq in board.pieces(chess.KNIGHT, color) | board.pieces(chess.BISHOP, color))


TRAP_DROP = 150  # centipawns: a top-3 reply this much worse for the opponent than their best is a trap


def explain(board: chess.Board, main: list[chess.Move], reply_cps: list[int], replies: list[dict],
            cp: int, eval_text: str, material_after: int) -> list[dict]:
    """Why the gambit is worth playing, read off the engine's main line `main` (gambit move first).

    Each reason is {kind, short, text, engine}: engine=True when the main line or the MultiPV replies
    show it, False for a general opening principle the engine did not check."""
    side, opp = board.turn, not board.turn
    end = board.copy(stack=False)
    tempo = []
    for ply, move in enumerate(main):
        if move not in end.legal_moves:
            break
        if ply % 2 == 0:  # the gambit player's moves
            san = end.san(move)
            end.push(move)
            queen = end.pieces(chess.QUEEN, opp)
            if end.is_check() or any(move.to_square in end.attackers(side, q) for q in queen):
                tempo.append(san)
        else:
            end.push(move)
    reasons = []

    lead_before = _developed(board, side) - _developed(board, opp)
    lead_after = _developed(end, side) - _developed(end, opp)
    if lead_after > max(0, lead_before):
        reasons.append({"kind": "development", "engine": True, "short": f"development lead +{lead_after}",
                        "text": f"Development lead: after the engine line you have {lead_after} more minor "
                                f"piece{'s' if lead_after > 1 else ''} out than your opponent."})

    king = end.king(opp)
    if king is not None:
        kf = chess.square_file(king)
        for f in range(max(0, kf - 1), min(7, kf + 1) + 1):
            mask = chess.BB_FILES[f]
            if board.pieces_mask(chess.PAWN, side) & mask and not end.pieces_mask(chess.PAWN, side) & mask:
                name = chess.FILE_NAMES[f]
                kind = "open" if not end.pieces_mask(chess.PAWN, opp) & mask else "half-open"
                reasons.append({"kind": "open_lines", "engine": True, "short": f"{kind} {name}-file",
                                "text": f"Open lines: your {name}-pawn is gone, leaving a {kind} {name}-file "
                                        f"toward the king on {chess.square_name(king)} for your rooks."})

    if tempo:
        reasons.append({"kind": "tempo", "engine": True, "short": f"tempo with {tempo[0]}",
                        "text": "Tempo: in the engine line you gain time with "
                                f"{', '.join(tempo)} (check or attack on the queen)."})

    if material_after < 0 and cp - 100 * material_after >= 50:
        reasons.append({"kind": "compensation", "engine": True, "short": f"{-material_after} down, eval {eval_text}",
                        "text": f"Compensation: {-material_after} pawn unit{'s' if material_after < -1 else ''} down "
                                f"after the engine line, yet the engine rates it {eval_text}: the activity is "
                                f"worth about {(cp - 100 * material_after) / 100:.1f} pawns."})
    elif material_after >= 0:
        reasons.append({"kind": "compensation", "engine": True, "short": "material comes back",
                        "text": f"Material comes back: level or better material at the end of the engine line "
                                f"(eval {eval_text})."})

    for reply, reply_cp in zip(replies[1:], reply_cps[1:]):
        if reply_cp - reply_cps[0] >= TRAP_DROP:
            reasons.append({"kind": "trap", "engine": True, "short": f"trap: {reply['san']}?",
                            "text": f"Trap: if they answer {reply['san']}, the engine gives you "
                                    f"{reply['eval']['text']}, {(reply_cp - reply_cps[0]) / 100:.1f} pawns better "
                                    "than against their best reply."})

    gambit = board.copy(stack=False)
    gambit.push(main[0])
    accept = main[1] if len(main) > 1 else None
    if accept is not None and gambit.piece_type_at(accept.from_square) == chess.PAWN \
            and chess.square_file(accept.from_square) in (3, 4) and gambit.is_capture(accept):
        pawn = chess.FILE_NAMES[chess.square_file(accept.from_square)]
        reasons.append({"kind": "principle", "engine": False, "short": "their centre pawn is deflected",
                        "text": f"General principle (not engine-checked): taking pulls their {pawn}-pawn off the "
                                "centre, leaving you more room for central pawns."})
    elif board.fullmove_number <= 12:
        reasons.append({"kind": "principle", "engine": False, "short": "a pawn for time",
                        "text": "General principle (not engine-checked): in the opening a pawn is roughly worth "
                                "two or three tempi of development."})
    return reasons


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
        reply_list = [{"san": after.san(line["pv"][0]), "eval": _score(line["score"], side),
                    "line": _san_line(after, line["pv"])} for line in lines]
        material_after = _material(end, side) - material_before
        reasons = explain(board, main, [line["score"].pov(side).score(mate_score=MATE_SCORE) for line in lines],
                          reply_list, cp, rating["text"], material_after)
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
            "material_after_line": material_after,
            "replies": reply_list,
            "reasons": reasons,
            "why": ", ".join(r["short"] + ("" if r["engine"] else " (principle)") for r in reasons[:2]),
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
        out.extend(f"     why: {r['text']}" for r in g["reasons"])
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
