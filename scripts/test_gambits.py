"""Gambit explorer tests. The engine tests run real Stockfish (skipped when it isn't installed).

    python -m unittest scripts.test_gambits -v
"""
import json
import unittest
from pathlib import Path

import chess

from chessvision.engine import find_stockfish
from chessvision.gambits import book_gambits, candidates, explore, open_engine

DEPTH = 10
KINGS_GAMBIT = "rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 2"  # 1. e4 e5, White to move
OFF_BOOK = "r1bq1rk1/pp1nbppp/2n1p3/2ppP3/3P4/2PB1N2/PP1N1PPP/R1BQK2R w KQ - 0 8"  # French-type middlegame
ECO = json.loads((Path(__file__).resolve().parents[1] / "macos/openings/eco.json").read_text(encoding="utf-8"))


class Candidates(unittest.TestCase):
    def test_book_has_kings_gambit(self):
        board = chess.Board(KINGS_GAMBIT)
        self.assertEqual(book_gambits()[(board.board_fen(), board.turn)]["f2f4"], "King's Gambit")

    def test_start_position_offers_nothing(self):
        self.assertEqual(candidates(chess.Board()), [])

    def test_off_book_position_is_not_in_book(self):
        board = chess.Board(OFF_BOOK)
        self.assertNotIn(board.board_fen(), ECO)
        cands = candidates(board)
        self.assertTrue(cands)
        self.assertTrue(all(c["source"] == "engine" and c["material"] >= 1 for c in cands))


@unittest.skipUnless(find_stockfish(), "Stockfish not installed")
class Explore(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.engine = open_engine()

    @classmethod
    def tearDownClass(cls):
        cls.engine.quit()

    def check_common(self, result):
        self.assertEqual(result["settings"]["depth"], DEPTH)
        self.assertIn("full", result["settings"]["strength"])
        scores = [g["score"] for g in result["gambits"]]
        self.assertEqual(scores, sorted(scores, reverse=True))
        self.assertEqual([g["rank"] for g in result["gambits"]], list(range(1, len(scores) + 1)))
        for g in result["gambits"]:
            self.assertEqual(g["depth"], DEPTH)
            self.assertEqual(g["line"][0], g["san"])
            self.assertGreater(len(g["line"]), 2)
            self.assertTrue(g["replies"])
            self.assertEqual(g["replies"][0]["san"], g["line"][1])
            self.assertEqual(g["replies"][0]["eval"]["text"], g["eval"]["text"])

    def test_kings_gambit(self):
        result = explore(chess.Board(KINGS_GAMBIT), self.engine, depth=DEPTH)
        self.check_common(result)
        f4 = next(g for g in result["gambits"] if g["san"] == "f4")
        self.assertEqual((f4["source"], f4["name"]), ("book", "King's Gambit"))
        self.assertEqual((f4["sacrifice"]["kind"], f4["sacrifice"]["material"]), ("pawn", 1))
        self.assertIn("exf4", [r["san"] for r in f4["replies"]])
        self.assertGreater(f4["score"], -150)  # a playable gambit, not a blunder
        self.assertGreaterEqual(f4["vs_best"], 0)  # at full strength it's not better than the best move

    def test_off_book(self):
        result = explore(chess.Board(OFF_BOOK), self.engine, depth=DEPTH)
        self.check_common(result)
        self.assertTrue(result["gambits"])
        self.assertTrue(all(g["source"] == "engine" and g["name"] is None for g in result["gambits"]))
        self.assertTrue(all(g["score"] >= -300 for g in result["gambits"]))
        self.assertGreater(result["discarded"], 0)  # hopeless sacrifices such as Bxh7+ are left out

    def test_no_gambit(self):
        result = explore(chess.Board(), self.engine, depth=DEPTH)
        self.assertEqual(result["gambits"], [])
        self.assertEqual(result["discarded"], 0)
        self.assertIn(result["best"]["san"], {"e4", "d4", "Nf3", "c4"})


if __name__ == "__main__":
    unittest.main()
