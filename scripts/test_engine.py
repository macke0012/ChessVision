import unittest
from unittest.mock import MagicMock, patch

import chess
import chess.engine

from chessvision.engine import EngineAnalyser, MIN_DEPTH, classify_move, winning_chances


class EnginePreview(unittest.TestCase):
    def test_preview_is_position_specific_and_search_continues(self):
        engine = MagicMock()
        with patch.object(EngineAnalyser, "_start", return_value=engine), patch("threading.Thread"):
            analyser = EngineAnalyser("unused")
        key = chess.STARTING_BOARD_FEN, chess.WHITE
        self.assertIsNone(analyser.request(*key))
        analysis = engine.analysis.return_value.__enter__.return_value

        def updates():
            for depth in (MIN_DEPTH - 1, MIN_DEPTH, MIN_DEPTH + 1):
                analysis.multipv = [
                    dict(depth=depth, multipv=i, score=chess.engine.PovScore(chess.engine.Cp(cp), chess.WHITE),
                         pv=[chess.Move.from_uci(move)])
                    for i, cp, move in [(1, 30, "e2e4"), (2, 10, "d2d4")]
                ]
                yield from analysis.multipv
                if depth < MIN_DEPTH:
                    self.assertIsNone(analyser.request(*key))
                else:
                    self.assertEqual(analyser.request(*key)["depth"], MIN_DEPTH)

        analysis.__iter__.side_effect = updates
        self.assertEqual(analyser._analyse(*key)["depth"], MIN_DEPTH + 1)
        self.assertIsNone(analyser.request(key[0], chess.BLACK))

    def test_elo_move_preserves_full_eval_and_is_deterministic(self):
        engine = MagicMock()
        with patch.object(EngineAnalyser, "_start", return_value=engine), patch("threading.Thread"):
            analyser = EngineAnalyser("unused")
        key = chess.STARTING_BOARD_FEN, chess.WHITE

        engine.analyse.return_value = [
            dict(depth=2, multipv=1, score=chess.engine.PovScore(chess.engine.Cp(20), chess.WHITE),
                 pv=[chess.Move.from_uci("e2e4")]),
            dict(depth=2, multipv=2, score=chess.engine.PovScore(chess.engine.Cp(18), chess.WHITE),
                 pv=[chess.Move.from_uci("d2d4")]),
            dict(depth=2, multipv=3, score=chess.engine.PovScore(chess.engine.Cp(15), chess.WHITE),
                 pv=[chess.Move.from_uci("g1f3")]),
        ]
        analysis = engine.analysis.return_value.__enter__.return_value
        analysis.multipv = [
            dict(depth=MIN_DEPTH, multipv=1, score=chess.engine.PovScore(chess.engine.Cp(30), chess.WHITE),
                 pv=[chess.Move.from_uci("e2e4")]),
            dict(depth=MIN_DEPTH, multipv=2, score=chess.engine.PovScore(chess.engine.Cp(10), chess.WHITE),
                 pv=[chess.Move.from_uci("d2d4")]),
        ]
        analysis.__iter__.return_value = iter(analysis.multipv)

        first = analyser._analyse(*key, elo=800)
        second = analyser._analyse(*key, elo=800)
        self.assertEqual(first["cp"], 30)
        self.assertEqual(first["depth"], MIN_DEPTH)
        self.assertEqual(first["elo"], 800)
        self.assertEqual(first["best_move"], second["best_move"])
        self.assertIn(first["best_move"]["san"], {"e4", "d4", "Nf3"})

    def test_brilliant_move_requires_sacrifice_and_competitive_eval(self):
        fried_liver = chess.Board("r1bqkb1r/ppp2ppp/2n5/3np1N1/2B5/8/PPPP1PPP/RNBQK2R w KQkq - 0 6")
        sac = chess.Move.from_uci("g5f7")
        alt = chess.Move.from_uci("d2d4")
        legal = list(fried_liver.legal_moves)

        def lines(s1, s2):
            return [
                {"depth": MIN_DEPTH, "score": chess.engine.PovScore(chess.engine.Cp(s1), chess.WHITE), "pv": [sac]},
                {"depth": MIN_DEPTH, "score": chess.engine.PovScore(chess.engine.Cp(s2), chess.WHITE), "pv": [alt]},
            ]

        res = EngineAnalyser._result(fried_liver, legal, lines(85, 45))
        self.assertEqual(res["brilliant_move"], {"from": "g5", "to": "f7", "san": "Nxf7"})
        self.assertNotIn("brilliant_move", EngineAnalyser._result(fried_liver, legal, lines(650, 520)))
        self.assertNotIn("brilliant_move", EngineAnalyser._result(fried_liver, legal, lines(-250, -350)))

    def test_classify_move_tiers(self):
        board = chess.Board()
        e4 = chess.Move.from_uci("e2e4")
        h4 = chess.Move.from_uci("h2h4")
        before = {
            "win": winning_chances(20),
            "second_win": winning_chances(15),
            "top_uci": "e2e4",
            "top_payload": {"from": "e2", "to": "e4", "san": "e4"},
            "brilliant_uci": None,
        }
        self.assertEqual(classify_move(before, {"win": winning_chances(20)}, board, e4)["kind"], "best")
        self.assertEqual(classify_move(before, {"win": winning_chances(5)}, board, h4)["kind"], "excellent")
        self.assertEqual(classify_move(before, {"win": winning_chances(-30)}, board, h4)["kind"], "good")
        inacc = classify_move(before, {"win": winning_chances(-80)}, board, h4)
        self.assertEqual(inacc["kind"], "inaccuracy")
        self.assertEqual(inacc["best"]["san"], "e4")
        self.assertTrue(inacc["reason"])
        blunder = classify_move(before, {"win": winning_chances(-350), "mate": 1, "reply_san": "Qh4#"}, board, h4)
        self.assertEqual(blunder["kind"], "blunder")
        self.assertIn("Allows mate in 1 with Qh4#", blunder["reason"])
        self.assertEqual(classify_move(before, {"win": winning_chances(-160)}, board, h4)["kind"], "mistake")

        only_move_before = dict(before, win=winning_chances(50), second_win=winning_chances(-200))
        self.assertEqual(classify_move(only_move_before, {"win": winning_chances(50)}, board, e4)["kind"], "great")

        fried_liver = chess.Board("r1bqkb1r/ppp2ppp/2n5/3np1N1/2B5/8/PPPP1PPP/RNBQK2R w KQkq - 0 6")
        sac = chess.Move.from_uci("g5f7")
        sac_before = {
            "win": winning_chances(85),
            "second_win": winning_chances(45),
            "top_uci": "g5f7",
            "top_payload": {"from": "g5", "to": "f7", "san": "Nxf7"},
            "brilliant_uci": "g5f7",
        }
        self.assertEqual(classify_move(sac_before, {"win": winning_chances(85)}, fried_liver, sac)["kind"], "brilliant")
