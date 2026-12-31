"""Run with python -m unittest scripts.test_board_edges from the project root."""
import unittest
from pathlib import Path

import cv2
import numpy as np

from chessvision.digital_board import BoardNotFound, PARITY, board_still_aligned, find_board


class BoardEdges(unittest.TestCase):
    def test_borderless_board(self):
        for size in (32, 64, 78):
            board = np.where(PARITY, 80, 219).astype(np.uint8)
            board = np.repeat(np.repeat(board, size, axis=0), size, axis=1)
            image = cv2.cvtColor(board, cv2.COLOR_GRAY2BGR)
            self.assertEqual(find_board(image), (0, 0, 8 * size, 8 * size))

    def test_plain_grid_is_not_a_board(self):
        image = np.full((512, 512, 3), 220, dtype=np.uint8)
        image[::64] = image[:, ::64] = 0
        with self.assertRaises(BoardNotFound):
            find_board(image)

    @staticmethod
    def board(name, size):
        path = Path(__file__).resolve().parents[1] / "screenshots" / (name + ".png")
        image = cv2.imread(str(path))
        left, top, right, bottom = find_board(image)
        return cv2.resize(image[top:bottom, left:right], (size, size), interpolation=cv2.INTER_AREA)

    def test_scaled_low_contrast_boards(self):
        for name in ("italian_midgame", "italian_midgame 2"):
            for side in (317, 400, 456, 538, 744):
                with self.subTest(name=name, side=side):
                    board = self.board(name, side)
                    frame = np.full((982, 1512, 3), 34, dtype=np.uint8)
                    frame[64:64+side, 64:64+side] = cv2.convertScaleAbs(board, alpha=0.55, beta=45)
                    blurred = cv2.GaussianBlur(frame, (5, 5), 0.85)
                    encoded = cv2.imencode(".jpg", blurred, [cv2.IMWRITE_JPEG_QUALITY, 80])[1]
                    decoded = cv2.imdecode(encoded, cv2.IMREAD_COLOR)
                    bbox = find_board(decoded)
                    np.testing.assert_allclose(bbox, (64, 64, 64 + side, 64 + side), atol=3)
                    self.assertTrue(board_still_aligned(decoded, bbox))

    def test_tracking_follows_grid_not_pieces(self):
        frame = np.full((576, 576, 3), 34, dtype=np.uint8)
        frame[32:544, 32:544] = self.board("start", 512)
        bbox = find_board(frame)
        frame[32:544, 32:544] = self.board("italian_midgame", 512)
        cv2.arrowedLine(frame, (320, 320), (384, 192), (35, 145, 35), 8)
        self.assertTrue(board_still_aligned(frame, bbox))
        moved = np.roll(frame, 10, axis=1)
        self.assertFalse(board_still_aligned(moved, bbox))
        np.testing.assert_allclose(find_board(moved), (42, 32, 554, 544), atol=2)
        self.assertFalse(board_still_aligned(np.zeros_like(frame), bbox))

    def test_displaced_diagonal_crop_is_rejected(self):
        frame = np.full((640, 640, 3), 34, dtype=np.uint8)
        frame[:512, :512] = self.board("start", 512)
        self.assertFalse(board_still_aligned(frame, (64, 64, 576, 576)))
