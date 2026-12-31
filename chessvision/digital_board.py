"""
Locate flat digital chessboards (lichess, chess.com, ...) in screenshots.

The board is found from its 8x8 grid of light/dark squares, so no board-extraction
model is needed. Works for axis-aligned boards only (screenshots, not photos).
"""
from __future__ import annotations

import cv2
import numpy as np

from .cv_globals import BOARD_SIZE
from .data_processing.extract_squares import extract_squares

EDGE_THRESHOLD = 25  # min colour step between neighbouring pixels that counts as an edge


class BoardNotFound(Exception):
    pass


def _strong_edges(img: np.ndarray, axis: int) -> np.ndarray:
    """Boolean map of large colour steps between neighbouring pixels along `axis`."""
    # OpenCV computes the difference directly in uint8, including for strided crops.
    before, after = (img[:, :-1], img[:, 1:]) if axis == 1 else (img[:-1], img[1:])
    diff = cv2.absdiff(before, after)
    return cv2.inRange(diff, (0, 0, 0), (EDGE_THRESHOLD,) * 3) == 0


def _soft_edges(img: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """JPEG and browser scaling can spread a square boundary across several pixels.
    Compare pixels three apart, aligning each difference with the middle boundary.
    """
    gray = cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    ex = cv2.absdiff(gray[:, 3:], gray[:, :-3]) > 15
    ey = cv2.absdiff(gray[3:], gray[:-3]) > 15
    return np.pad(ex, ((0, 0), (1, 1))), np.pad(ey, ((1, 1), (0, 0)))


def _line_centers(profile: np.ndarray, min_count: float) -> np.ndarray:
    """Centres of runs of positions whose edge count reaches min_count."""
    idx = np.flatnonzero(profile >= min_count)
    if idx.size == 0:
        return np.empty(0)
    centers = []
    for group in np.split(idx, np.flatnonzero(np.diff(idx) > 2) + 1):
        weights = profile[group].astype(float)
        centers.append(float((group * weights).sum() / weights.sum()))
    return np.array(centers)


def _grids(centers: np.ndarray, min_spacing: float, intervals: int = 8) -> list[tuple[float, float]]:
    """All (first, last) line pairs with the requested number of equal intervals, largest first."""
    found = []
    n = len(centers)
    for i in range(n):
        for j in range(n - 1, i, -1):
            spacing = (centers[j] - centers[i]) / intervals
            if spacing < min_spacing:
                break
            expected = centers[i] + spacing * np.arange(1, intervals)
            pos = np.clip(np.searchsorted(centers, expected), 1, n - 1)
            dist = np.minimum(np.abs(centers[pos] - expected), np.abs(centers[pos - 1] - expected))
            tolerance = max(3.0 if intervals == 6 else 2.0, 0.04 * spacing)
            if (dist <= tolerance).all():
                found.append((centers[i], centers[j]))
                if intervals == 8:
                    break
    return sorted(found, key=lambda g: g[0] - g[1])


PARITY = (np.add.outer(np.arange(8), np.arange(8)) % 2).astype(bool)  # True = dark square (top-left is light)
HIGHLIGHT_THRESHOLD = 30.0  # colour distance from the usual square colour that counts as highlighted


def _square_colors(board: np.ndarray) -> np.ndarray:
    """Background colour of each square (8x8x3), sampled in the corners where pieces rarely reach."""
    h, w = board.shape[:2]
    s = min(h, w) / 8
    inset, size = max(1, int(0.06 * s)), max(2, int(0.08 * s))
    colors = np.zeros((8, 8, 3))
    for r in range(8):
        for c in range(8):
            y0, x0, y1, x1 = int(r * s), int(c * s), int((r + 1) * s), int((c + 1) * s)
            corners = [board[y0 + inset:y0 + inset + size, x0 + inset:x0 + inset + size],
                       board[y0 + inset:y0 + inset + size, x1 - inset - size:x1 - inset],
                       board[y1 - inset - size:y1 - inset, x0 + inset:x0 + inset + size],
                       board[y1 - inset - size:y1 - inset, x1 - inset - size:x1 - inset]]
            # median over all corner pixels: robust to a coordinate label in one corner
            colors[r, c] = np.median(np.concatenate([p.reshape(-1, 3) for p in corners]), axis=0)
    return colors


def highlighted_squares(board: np.ndarray) -> list[tuple[int, int]]:
    """(row, col) of squares whose background differs from the usual light/dark colour, e.g. the
    last-move highlight that lichess and chess.com draw. Row 0 is the top of the image."""
    colors = _square_colors(board)
    found = []
    for dark in (False, True):
        base = np.median(colors[PARITY == dark], axis=0)
        distance = np.linalg.norm(colors - base, axis=2)
        found += [(r, c) for r in range(8) for c in range(8)
                  if PARITY[r, c] == dark and distance[r, c] > HIGHLIGHT_THRESHOLD]
    return sorted(found)


def _check_checkerboard(board: np.ndarray) -> None:
    """Raise BoardNotFound unless the crop's squares alternate light/dark like a chessboard."""
    colors = _square_colors(board)
    parity = PARITY
    light, dark = np.median(colors[~parity], axis=0), np.median(colors[parity], axis=0)
    if np.linalg.norm(light - dark) < 20:
        raise BoardNotFound("detected grid has no light/dark square pattern")
    if light.mean() <= dark.mean():
        raise BoardNotFound("top-left square of detected grid is not a light square")
    to_light = np.linalg.norm(colors - light, axis=2)
    to_dark = np.linalg.norm(colors - dark, axis=2)
    matches = np.where(parity, to_dark < to_light, to_light < to_dark)
    # A grid displaced by a whole file or rank can still match 56 squares.
    # Require the checkerboard pattern to extend to all four edges.
    if min(matches[0].sum(), matches[-1].sum(), matches[:, 0].sum(), matches[:, -1].sum()) < 5:
        raise BoardNotFound("checkerboard stops before the outer rank or file")
    consistent = int(matches.sum())
    if consistent < 56:
        raise BoardNotFound(f"only {consistent}/64 squares match a checkerboard pattern")


def _interior_grids(profile: np.ndarray, threshold: float, minimum: float):
    """Infer the outer edges from seven internal lines, even for a borderless board."""
    centers = _line_centers(profile, threshold)
    for first, last in _grids(centers, minimum, intervals=6):
        # Fit all seven lines so a piece touching either end cannot skew the crop.
        expected = np.linspace(first, last, 7)
        lines = centers[np.abs(centers[:, None] - expected).argmin(axis=0)]
        step = np.dot(lines, np.arange(-3, 4)) / 28  # sum of squared offsets
        mid = lines.mean() + 1
        start, end = round(mid - 4 * step), round(mid + 4 * step)
        if start >= -2 and end <= len(profile) + 3:
            yield max(0, start), min(len(profile) + 1, end)


def _find_interior(ex, ey, img, min_spacing):
    h, w = img.shape[:2]
    for left, right in _interior_grids(ex.sum(axis=0), 0.14 * h, min_spacing):
        side = right - left
        for top, bottom in _interior_grids(ey[:, left:right].sum(axis=1), 0.32 * side, min_spacing):
            if abs(bottom - top - side) > 0.03 * side:
                continue
            try:
                _check_checkerboard(img[top:bottom, left:right])
            except BoardNotFound:
                continue
            return left, top, right, bottom
    return None


def _aligned_axis(gray: np.ndarray) -> bool:
    """Check for alternating light-to-dark steps at the seven predicted boundaries."""
    h, w = gray.shape
    # Stay near the corners of squares, away from pieces and legal-move dots.
    rows = np.floor((np.arange(8)[:, None] + [0.16, 0.84]) * (h / 8)).astype(int)
    edges = np.rint(np.arange(1, 8) * (w / 8)).astype(int)
    left = gray[rows[:, :, None], edges - 3].astype(np.int16)
    right = gray[rows[:, :, None], edges + 2]
    signed = np.where(PARITY[:, None, :7], right - left, left - right)
    # A highlight or arrow may obscure part of a line, but not the whole grid.
    return np.count_nonzero((signed > 12).sum(axis=(0, 1)) >= 9) >= 5


def board_still_aligned(img: np.ndarray, bbox: tuple[int, int, int, int]) -> bool:
    """Reuse a crop only while the board is visibly aligned in the current frame."""
    x0, y0, x1, y1 = bbox
    if not (0 <= x0 < x1 <= img.shape[1] and 0 <= y0 < y1 <= img.shape[0]):
        return False
    if min(x1 - x0, y1 - y0) < 96:
        return False
    crop = img[y0:y1, x0:x1]
    gray = cv2.cvtColor(crop, cv2.COLOR_BGR2GRAY)
    if not (_aligned_axis(gray) and _aligned_axis(gray.T)):
        return False
    try:
        _check_checkerboard(crop)
    except BoardNotFound:
        return False
    return True


def find_board(img: np.ndarray) -> tuple[int, int, int, int]:
    """Locate an axis-aligned digital chessboard in a BGR image. Returns (x0, y0, x1, y1), end-exclusive."""
    h, w = img.shape[:2]
    if min(h, w) < 32:
        raise BoardNotFound("image too small for a board")
    ex, ey = _strong_edges(img, axis=1), _strong_edges(img, axis=0)
    min_spacing = 0.15 * min(h, w) / 8
    reasons = []

    for x_first, x_last in _grids(_line_centers(ex.sum(axis=0), 0.2 * h), min_spacing)[:5]:
        xa, xb = int(round(x_first)), int(round(x_last))
        ys = _grids(_line_centers(ey[:, xa:xb].sum(axis=1), 0.5 * (xb - xa)), min_spacing)
        ys = [g for g in ys if abs((g[1] - g[0]) - (xb - xa)) <= 0.03 * (xb - xa)]
        if not ys:
            reasons.append("no matching horizontal grid lines")
            continue
        ya, yb = int(round(ys[0][0])), int(round(ys[0][1]))
        # refine the vertical lines using only rows inside the board
        xs = _grids(_line_centers(ex[ya:yb].sum(axis=0), 0.5 * (yb - ya)), min_spacing)
        xs = [g for g in xs if abs((g[1] - g[0]) - (yb - ya)) <= 0.03 * (yb - ya)]
        if xs:
            xa, xb = int(round(xs[0][0])), int(round(xs[0][1]))
        # an edge at index i lies between pixels i and i+1
        x0, y0, x1, y1 = xa + 1, ya + 1, xb + 1, yb + 1
        try:
            _check_checkerboard(img[y0:y1, x0:x1])
        except BoardNotFound as e:
            reasons.append(str(e))
            continue
        return x0, y0, x1, y1

    interior = _find_interior(ex, ey, img, min_spacing)
    if interior is not None:
        return interior
    # Faint inner boundaries still have to pass the same 64-square colour check.
    interior = _find_interior(*_soft_edges(img), img, min_spacing)
    if interior is not None:
        return interior
    raise BoardNotFound("; ".join(reasons) or "no 8x8 grid found")


def board_to_squares(img: np.ndarray, bbox: tuple[int, int, int, int], flip: bool):
    """Crop, resize and split the board exactly like the inference pipeline expects.

    Returns (512x512 grey board, squares of shape (64, 64, 64, 1), square names).
    """
    x0, y0, x1, y1 = bbox
    board = cv2.resize(img[y0:y1, x0:x1], BOARD_SIZE, interpolation=cv2.INTER_AREA)
    board = cv2.cvtColor(board, cv2.COLOR_BGR2GRAY)
    squares, names = extract_squares(board, flip=flip)
    return board, squares, names
