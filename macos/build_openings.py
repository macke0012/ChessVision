"""Compile the offline practice lines with python-chess when building the overlay.

The first line of each opening is the default. Additional lines are followed
as soon as their position appears, including after a takeback or transposition.
"""
import csv
import json
import sys
from collections import Counter
from pathlib import Path

import chess
import chess.engine


# Short sample continuations, not an opening evaluation or an exhaustive book.
OPENINGS = {
    "1. e4  ·  Open games": {
        "Italian Game": [
            "e4 e5 Nf3 Nc6 Bc4 Bc5 c3 Nf6 d3 d6 O-O O-O Re1 a6",
            "e4 e5 Nf3 Nc6 Bc4 Nf6 d3 Bc5 O-O d6 c3 O-O Re1 a6",
            "e4 e5 Nf3 Nc6 Bc4 Bc5 d3 Nf6 O-O d6 c3 O-O Re1 a6",
            "e4 e5 Nf3 Nc6 Bc4 Bc5 d3 d6 Nc3 Nf6 O-O O-O Re1 a6",
        ],
        "Ruy Lopez": [
            "e4 e5 Nf3 Nc6 Bb5 a6 Ba4 Nf6 O-O Be7 Re1 b5 Bb3 d6",
            "e4 e5 Nf3 Nc6 Bb5 Nf6 O-O Nxe4 d4 Nd6 Bxc6 dxc6",
        ],
        "Scotch Game": [
            "e4 e5 Nf3 Nc6 d4 exd4 Nxd4 Bc5 Be3 Qf6 c3 Nge7",
            "e4 e5 Nf3 Nc6 d4 exd4 Nxd4 Nf6 Nxc6 bxc6 e5 Qe7",
        ],
        "Vienna Game": [
            "e4 e5 Nc3 Nf6 f4 d5 fxe5 Nxe4 Nf3 Be7",
            "e4 e5 Nc3 Nc6 Bc4 Bc5 d3 Nf6 f4 d6",
        ],
        "King’s Gambit": [
            "e4 e5 f4 exf4 Nf3 g5 h4 g4 Ne5 Nf6",
            "e4 e5 f4 Bc5 Nf3 d6 c3 Nf6 d4 exd4",
        ],
        "Petroff Defense": [
            "e4 e5 Nf3 Nf6 Nxe5 d6 Nf3 Nxe4 d4 d5 Bd3 Be7 O-O O-O",
        ],
    },
    "Defenses to 1. e4": {
        "Sicilian Defense": [
            "e4 c5 Nf3 d6 d4 cxd4 Nxd4 Nf6 Nc3 a6 Be3 e5 Nb3 Be6",
            "e4 c5 Nf3 Nc6 d4 cxd4 Nxd4 Nf6 Nc3 e5 Ndb5 d6",
            "e4 c5 Nf3 d6 d4 cxd4 Nxd4 Nf6 Nc3 g6 Be3 Bg7 f3 O-O",
            "e4 c5 c3 Nf6 e5 Nd5 d4 cxd4 Nf3 Nc6",
            "e4 c5 Nc3 Nc6 g3 g6 Bg2 Bg7 d3 d6",
        ],
        "French Defense": [
            "e4 e6 d4 d5 e5 c5 c3 Nc6 Nf3 Qb6 a3 Nh6",
            "e4 e6 d4 d5 Nc3 Bb4 e5 c5 a3 Bxc3+ bxc3 Ne7",
            "e4 e6 d4 d5 exd5 exd5 Nf3 Nf6 Bd3 Bd6",
            "e4 e6 d4 d5 Nd2 c5 exd5 exd5 Ngf3 Nc6",
        ],
        "Caro-Kann Defense": [
            "e4 c6 d4 d5 e5 Bf5 Nf3 e6 Be2 c5 O-O Nc6",
            "e4 c6 d4 d5 Nc3 dxe4 Nxe4 Bf5 Ng3 Bg6 h4 h6",
            "e4 c6 d4 d5 exd5 cxd5 Bd3 Nc6 c3 Nf6",
        ],
        "Scandinavian Defense": [
            "e4 d5 exd5 Qxd5 Nc3 Qa5 d4 Nf6 Nf3 c6 Bc4 Bf5",
            "e4 d5 exd5 Nf6 d4 Nxd5 Nf3 g6 c4 Nb6",
        ],
        "Pirc Defense": [
            "e4 d6 d4 Nf6 Nc3 g6 f4 Bg7 Nf3 O-O Bd3 Na6",
            "e4 d6 d4 Nf6 Nc3 g6 Nf3 Bg7 Be2 O-O O-O c6",
        ],
    },
    "1. d4  ·  Queen’s pawn": {
        "London System": [
            "d4 d5 Bf4 Nf6 e3 e6 Nf3 c5 c3 Nc6 Nbd2 Bd6",
            "d4 Nf6 Bf4 g6 e3 Bg7 Nf3 O-O Be2 d6 O-O",
            "d4 Nf6 Bf4 d5 e3 e6 Nf3 c5 c3 Nc6 Nbd2 Bd6",
            "d4 d5 Nf3 Nf6 Bf4 e6 e3 c5 c3 Nc6 Nbd2 Bd6",
        ],
        "Queen’s Gambit": [
            "d4 d5 c4 e6 Nc3 Nf6 Bg5 Be7 e3 O-O Nf3 Nbd7",
            "d4 d5 c4 dxc4 Nf3 Nf6 e3 e6 Bxc4 c5 O-O a6",
            "d4 d5 c4 c6 Nf3 Nf6 Nc3 dxc4 a4 Bf5 e3 e6",
        ],
        "Slav Defense": [
            "d4 d5 c4 c6 Nf3 Nf6 Nc3 dxc4 a4 Bf5 e3 e6",
            "d4 d5 c4 c6 cxd5 cxd5 Nc3 Nf6 Bf4 Nc6",
        ],
        "King’s Indian Defense": [
            "d4 Nf6 c4 g6 Nc3 Bg7 e4 d6 Nf3 O-O Be2 e5 O-O Nc6",
            "d4 Nf6 c4 g6 Nc3 Bg7 e4 d6 f3 O-O Be3 e5 d5 c6",
        ],
        "Nimzo-Indian Defense": [
            "d4 Nf6 c4 e6 Nc3 Bb4 e3 O-O Bd3 d5 Nf3 c5 O-O Nc6",
            "d4 Nf6 c4 e6 Nc3 Bb4 Qc2 O-O a3 Bxc3+ Qxc3 b6",
        ],
        "Dutch Defense": [
            "d4 f5 g3 Nf6 Bg2 g6 Nf3 Bg7 O-O O-O c4 d6",
        ],
    },
    "Flank openings": {
        "English Opening": [
            "c4 e5 Nc3 Nf6 Nf3 Nc6 g3 d5 cxd5 Nxd5 Bg2 Nb6",
            "c4 c5 Nc3 Nc6 g3 g6 Bg2 Bg7 e3 e6",
            "c4 Nf6 Nc3 e6 Nf3 d5 d4 Be7 Bg5 O-O",
        ],
        "Réti Opening": [
            "Nf3 d5 c4 e6 g3 Nf6 Bg2 Be7 O-O O-O",
            "Nf3 d5 c4 dxc4 e3 Nf6 Bxc4 e6 O-O c5",
        ],
    },
}


ECO_DIR = Path(__file__).resolve().parent / "openings"


def compile_line(line):
    board = chess.Board()
    moves = []
    for token in line.split():
        move = board.parse_san(token)
        san = board.san(move)
        if san != token:
            raise ValueError(f"Expected {san} instead of {token} in {line}")
        moves.append({"fen": board.board_fen(), "from": chess.square_name(move.from_square),
                      "to": chess.square_name(move.to_square), "san": san})
        board.push(move)
    return {"moves": moves, "end": board.board_fen()}


def build_book():
    return [{"group": group, "name": name, "lines": [compile_line(line) for line in lines]}
            for group, openings in OPENINGS.items() for name, lines in openings.items()]


def _common_opening_name(names: list[str]) -> str:
    """Dominant opening/variation prefix shared by lines passing through a branch position."""
    bases = Counter(n.split(":")[0].strip() for n in names)
    top_base = bases.most_common(1)[0][0]
    group = [n for n in names if n.split(":")[0].strip() == top_base]
    parts_list = [[p.strip() for p in n.replace(",", ":").split(":")] for n in group]
    prefix = parts_list[0]
    for parts in parts_list[1:]:
        k = 0
        while k < len(prefix) and k < len(parts) and prefix[k] == parts[k]:
            k += 1
        prefix = prefix[:k]
    if not prefix:
        return top_base
    if len(prefix) == 1:
        return prefix[0]
    return f"{prefix[0]}: " + ", ".join(prefix[1:])


def _find_stockfish() -> str | None:
    import shutil
    found = shutil.which("stockfish")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/stockfish", "/usr/local/bin/stockfish", "/usr/bin/stockfish"):
        if Path(candidate).exists():
            return candidate
    return None


def _is_gambit_offer(name: str) -> bool:
    tail = name.split(":")[-1].split(",")[-1].strip()
    return tail.endswith("Gambit") or tail.endswith("Countergambit")


def build_eco():
    """Compile Lichess's CC0 chess-openings TSVs into fen -> {n, m, p, t, g} with Stockfish-ranked branches."""
    exact_names: dict[str, tuple[int, str]] = {}
    lines_by_fen: dict[str, list[str]] = {}
    children: dict[str, dict[tuple[chess.Move, str], set[int]]] = {}
    gambit_cands: dict[str, list[tuple[chess.Move, str, str]]] = {}
    meta_for_fen: dict[str, tuple[chess.Color, int]] = {}
    start_fen = chess.Board().board_fen()

    row_idx = 0
    for tsv in sorted(ECO_DIR.glob("*.tsv")):
        with tsv.open(encoding="utf-8") as handle:
            for row in csv.DictReader(handle, delimiter="\t"):
                board = chess.Board()
                tokens = [tok for tok in row["pgn"].split() if not (tok[0].isdigit() and "." in tok)]
                fens = [board.board_fen()]
                turns = [board.turn]
                moves = []
                for tok in tokens:
                    mv = board.parse_san(tok)
                    moves.append((mv, board.san(mv)))
                    board.push(mv)
                    fens.append(board.board_fen())
                    turns.append(board.turn)
                end_fen = fens[-1]
                ply = len(tokens)
                name = row["name"]
                if end_fen not in exact_names or ply >= exact_names[end_fen][0]:
                    exact_names[end_fen] = (ply, name)
                for f in fens[1:]:
                    lines_by_fen.setdefault(f, []).append(name)
                for i, mv_item in enumerate(moves):
                    fen = fens[i]
                    if fen == start_fen:
                        continue
                    meta_for_fen.setdefault(fen, (turns[i], i))
                    children.setdefault(fen, {}).setdefault(mv_item, set()).add(row_idx)
                if len(moves) >= 2 and _is_gambit_offer(name):
                    gambit_fen = fens[-2]
                    if gambit_fen != start_fen:
                        g_mv, g_san = moves[-1]
                        gambit_cands.setdefault(gambit_fen, []).append((g_mv, g_san, name))
                row_idx += 1

    sf_path = _find_stockfish()
    sf = chess.engine.SimpleEngine.popen_uci(sf_path) if sf_path else None
    if sf is not None:
        sf.configure({"Threads": 4, "Hash": 64})
    best_move_for: dict[str, tuple[chess.Move, str]] = {}
    gambit_for: dict[str, tuple[chess.Move, str, str]] = {}
    try:
        for fen, cand_dict in children.items():
            cands = list(cand_dict.keys())
            need_eval = len(cand_dict) > 1 or fen in gambit_cands
            scores: dict[chess.Move, int] = {}
            if need_eval and sf is not None:
                turn, _ = meta_for_fen[fen]
                b = chess.Board(None)
                b.set_piece_map(chess.BaseBoard(fen).piece_map())
                b.turn = turn
                b.set_castling_fen("KQkq")
                b.castling_rights = b.clean_castling_rights()
                search_moves = [mv for mv, _ in cands if mv in b.legal_moves]
                if search_moves:
                    info = sf.analyse(b, chess.engine.Limit(depth=6), multipv=len(search_moves), root_moves=search_moves)
                    scores = {x["pv"][0]: x["score"].pov(turn).score(mate_score=10000) for x in info if x.get("pv")}
            if len(cand_dict) == 1:
                best_move_for[fen] = cands[0]
            else:
                top_s = max(scores.values()) if scores else 0
                best_mv, best_san = max(
                    cands,
                    key=lambda item: (
                        scores.get(item[0], -9999) >= top_s - 45 if scores else True,
                        len(cand_dict[item]),
                        scores.get(item[0], -9999),
                    ),
                )
                best_move_for[fen] = (best_mv, best_san)

            if fen in gambit_cands:
                sound = [g for g in gambit_cands[fen] if not scores or scores.get(g[0], -9999) >= -160]
                if sound:
                    top_g = max(scores.get(g[0], 0) for g in sound) if scores else 0
                    gambit_for[fen] = max(
                        sound,
                        key=lambda g: (
                            scores.get(g[0], -9999) >= top_g - 40 if scores else True,
                            len(cand_dict.get((g[0], g[1]), ())),
                            scores.get(g[0], -9999),
                        ),
                    )
    finally:
        if sf is not None:
            sf.quit()

    eco: dict[str, dict] = {}
    for fen in sorted((set(exact_names) | set(best_move_for)) - {start_fen}):
        name = exact_names[fen][1] if fen in exact_names else _common_opening_name(lines_by_fen[fen])
        entry: dict = {"n": name}
        if fen in best_move_for:
            mv, san = best_move_for[fen]
            turn, ply = meta_for_fen[fen]
            entry["m"] = [chess.square_name(mv.from_square), chess.square_name(mv.to_square), san]
            entry["p"] = ply
            entry["t"] = "white" if turn else "black"
        if fen in gambit_for:
            g_mv, g_san, g_name = gambit_for[fen]
            entry["g"] = [chess.square_name(g_mv.from_square), chess.square_name(g_mv.to_square), g_san, g_name]
        eco[fen] = entry
    return eco


def load_or_build_eco(rebuild: bool = False) -> dict:
    cached = ECO_DIR / "eco.json"
    tsv_mtime = max((p.stat().st_mtime for p in ECO_DIR.glob("*.tsv")), default=0)
    if not rebuild and cached.exists() and cached.stat().st_mtime >= tsv_mtime:
        return json.loads(cached.read_text(encoding="utf-8"))
    data = build_eco()
    if ECO_DIR.exists():
        cached.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    return data


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if a != "--rebuild-eco"]
    rebuild = "--rebuild-eco" in sys.argv[1:]
    Path(args[0]).write_text(json.dumps(build_book(), ensure_ascii=False), encoding="utf-8")
    if len(args) > 1:
        Path(args[1]).write_text(json.dumps(load_or_build_eco(rebuild=rebuild), ensure_ascii=False), encoding="utf-8")
