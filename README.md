# Chess Vision - a computer vision chess project

> **Note**: This project has moved to [ChessVision-3LC](https://github.com/gudbrandtandberg/ChessVision-3LC)

This repository contains code and resources for extracting chess positions from images using computer vision.

## Try it

The app is sometimes up and running, if you're lucky you can try it out at
[chessvision.net](http://chessvision.net).

## Example

From *any* square input image, the ChessVision algorithm extracts and classifies any chessboard contained in the image.

<p float="left">
    <img src="./img/example_raw.JPG" width="320"/>
    <img src="./img/example2.png" width="320"/>
</p>

## Earlier work

Several solutions to the chess-extraction-and-classification problem have been posed. Most rely on a combination of computer vision and machine learning, however, many different approaches are possible.

The following two links point to internet discussions about the problem

+ https://www.chess.com/forum/view/endgames/convert-pngimage-file-to-pgn-or-fen
+ https://www.reddit.com/r/chess/comments/856pjh/is_there_a_way_to_get_a_fen_from_an_image_of_the/

The next links point to existing implementations

+ [chessputzer](https://github.com/metterklume/chessputzer) [(try)](https://www.ocf.berkeley.edu/~abhishek/putz/run.fcgi/upload)
+ [ChessFigRdrLite](http://www.kgrothapps.com/)
+ [chessgrabber](http://www.chessgrabber.nicolaas.net/)
+ [tensorflow_chessbot](https://github.com/Elucidation/tensorflow_chessbot)
+ [chessify](https://chessify.me/)
+ [chessocr](https://github.com/npcardoso/chessocr)

## ChessVision

The goal of ChessVision is to be able to correctly classify as many as possible different inputs. Since ChessVision is based on machine learning, in particular deep learning, the hope is that the performance of ChessVision will improve as more training data comes in.

We impose as few constraints on the inputs as possible, in principle any photograph of a 2D representation of a chess board should be identifyable by the algorithm. In particular, different formats such as books, screenshots, photos of screens, etc. should be allowable, under any lighting and small scale and rotational deviations. However, the input image must be square, at least 512 pixels wide, and contain exactly one chessboard filling at least 35% of the image area.

The current performance of the best models can be evaluated in this [notebook](./chessvision/notebooks/Performance&#32;Report.ipynb).

## Algorithm details

### Board extraction

The first step is to extact square chessboards from raw photographs, the following plot shows the algorithms performance on a batch of test data. 

<img src="./img/test_extraction.png" />

Board extraction is done in two steps, first the image is resized to 256x256 and fed into a deep convolutional neural network (the [unet](https://github.com/zhixuhao/unet) architecture) after which a heatmap is produced, estimating the probability that each pixel is part of a chessboard. The heatmap is then converted to a binary mask using a simple thresholding operator. Next, a contour approximation algorithm approximates the mask using four points. The board is extracted from the raw image using these four points. The next image illustrates the trained model's performance on a batch of training data. 

<img src="./img/training_extraction.png" />

#### Training

The `u_net` model is quite large (approx 35M parameters) and takes quite a while to train (approx 6 hours from scratch on a high performance GPU). In order to train this network from a relatively small training set, image augmentation is used. This [notebook](./chessvision/notebooks/View&#32;Board&#32;Extraction&#32;Training&#32;Data.ipynb) shows what a batch of training data looks like and is useful for evaluating the current augmentation scheme.  

### Board classification

The next step is to cut the board image into 64 little 64x64-pixel squares, with accompanying square-names (in order to account for board orientation). We classify squares using a small convolutional network.

The performance of the current generation of square classifiers is promising; the next image shows the results on a batch of training data (99.6% accuracy)

<img src="./img/training_classification1.png" />

#### Training data from screenshots

`scripts/screenshots_to_squares.py` turns screenshots of digital boards (lichess, chess.com, ...) with a known FEN into labelled training squares. It finds the board from its square grid (no extraction model needed) and writes 64x64 greyscale squares into the same class folders as `data/squares/training`:

```
python scripts/screenshots_to_squares.py labels.csv -o data/new_squares --debug-dir data/new_squares_debug
```

`labels.csv` has the columns `file,fen,flip` (`flip` is `true` when the board is shown from Black's side). Check the grids in the debug folder, then move the squares into `data/squares/training` / `validation`. Keep the screenshots you test with out of the labels file.

#### Retraining the square classifier

The screenshot classifier in `weights/` was made with the scripts in `scripts/training/` and the 200 captures in `data/new_raw/screenshots/` (100 chess.com analysis-board screenshots and 100 locally rendered lichess-style boards, each with its FEN):

```
python scripts/training/capture_chesscom.py data/new_raw/screenshots 100      # needs playwright + chromium
python scripts/training/render_lichess.py data/new_raw/screenshots 100        # needs pymupdf
python scripts/screenshots_to_squares.py data/new_raw/screenshots/train_chesscom.csv -o sq_new
python scripts/screenshots_to_squares.py data/new_raw/screenshots/train_lichess.csv -o sq_new
python scripts/training/build_yolo_dataset.py . sq_new yolo_ds
python scripts/training/finetune_yolo_cls.py weights/yolo_classifier_3lc_base.pt yolo_ds yolo_runs
python scripts/test_screenshots.py --weights yolo_runs/finetune/weights/last.pt
```

`train_*.csv` leave out the one capture whose position matches a test screenshot. Captures 90-99 of each site go to validation. See `weights/README.md` for the models and their scores.

## Live board

`scripts/live_board.py` watches the screen, finds a digital chessboard (lichess, chess.com, ...) and shows the recognized position in a small always-on-top window that updates four times a second (`--interval` to change). Once the board is found, only that part of the screen is captured; the whole screen is searched again if the board moves or disappears. It uses the square classifier in `weights/yolo_classifier_screenshots.pt` (a YOLO classifier fine-tuned on lichess and chess.com screenshots).

```
pip install -r requirements-live.txt
python scripts/live_board.py
```

### Overlay app (macOS)

`macos/ChessVisionOverlay` is a menu-bar app (Swift, macOS 14+) that draws over the board on screen:

- which colour is at the bottom, worked out from where each side's pieces stand (or set in the menu),
- the side to move, worked out from a check, the moves it sees being played (also when stepping back through a game), or the last-move highlight (or set in the menu),
- when you hover over (or drag) a piece: every square it can move to, green if safe, yellow for an equal trade, red with the material lost for a blunder (exchange evaluation on the square plus pieces the move leaves hanging),
- forced mates in 1 or 2 for the side to move (green arrow, M1/M2; the full line is in the menu),
- mates in 1 or 2 the opponent threatens if it were their move (dashed red arrow, THREAT # / THREAT M2),
- optional **Show top engine move (Stockfish)** in the menu bar (off by default). A cyan arrow and move notation in the turn strip show the top choice for the side to move once analysis finishes. If the turn is unknown, select White or Black in the menu.
- an eval bar beside the board and a warning (orange frame, "Critical move for White") when the side to move has only one move that keeps the evaluation, both from Stockfish running in the background (the warning doesn't say which move),
- forks: moves that hit two pieces at once (or give check and hit a piece) and should win at least 2 points, for the side to move (pink arrow, FORK +N) and for the opponent if it were their move (dashed pink arrow),
- pieces in danger (check, undefended, or attacked by a cheaper piece): red for the side to move, blue for opponent pieces you can win, with arrows from the attackers,
- pinned pieces (purple, dashed line from the pinning piece to the king) and, optionally, attacked-but-defended pieces (orange).

**Practicing openings on macOS** — On a practice or analysis board, choose **♞ → Opening guide** and select an opening. The gold arrow shows the next move for either side. The strip gives the opening name, move number, notation and side. Play the moves yourself. ChessVision matches the position after each move, so you can also step backward or join a line in progress.

The offline book contains 19 openings with 48 sample lines. The first line is the default. Supported alternative replies switch lines automatically. **Off line** means the position is outside the selected opening. **Line complete** marks the end of a continuation. **Check side to move** means the detected or manually set turn conflicts with the practice line. Stockfish’s optional cyan arrow can appear when there is no opening suggestion. **Copy practice line** copies the matching line in algebraic notation, or the default if none matches. The opening is remembered across launches. Select **Off** to clear it.

Using this during a live game is outside assistance, which chess.com and lichess forbid; use it for analysis, reviewing games and watching. It captures the screen up to about 16 times a second (one capture every 0.06 s, fewer when recognition takes longer) with ScreenCaptureKit (leaving out its own overlay), and gets the position and analysis from `scripts/board_api.py`, which it starts itself.

```
python3.10 -m venv .venv && .venv/bin/pip install -r requirements-live.txt
brew install stockfish        # optional: eval bar and critical-move warnings
macos/build_app.sh
open "macos/build/ChessVision Overlay.app"
```

The overlay's tests (board anchoring and the opening book) run with `swift test` in `macos/ChessVisionOverlay`. They need Xcode's toolchain: run `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` once, or prefix the command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. The opening-book test reads the book from the built app and is skipped until `macos/build_app.sh` has run.

If capture is paused, choose **♞ → Request or Retry Screen Recording…**. Allow ChessVision Overlay in System Settings > Privacy & Security > Screen & System Audio Recording, then retry or reopen the app. Denying access leaves capture paused until you retry or relaunch. The ♞ menu has three modes (Openings ⌃⌥1, Analyse ⌃⌥2, Quiet ⌃⌥3), side to move (⌃⌥T cycles Auto / White / Black; the engine pauses until it's known and the overlay says so), board orientation, every annotation switch under Show, a legend and Copy FEN. The API log is in `~/Library/Logs/ChessVisionOverlay/board_api.log`.

There is no Windows version yet; [docs/windows-spec.md](docs/windows-spec.md) is a spec for building one that reuses the same board API.

### Live board options

Tick "Black at bottom" (or press `f`) when the board is shown from Black's side. "Copy FEN" copies the position with White to move. On macOS, the app running Python (Terminal, iTerm, VS Code, ...) needs Screen Recording permission in System Settings > Privacy & Security. To test without the screen: `python scripts/live_board.py --image screenshots/start.png --once`.

## Install

Prerequisites: MacOS or Linux with anaconda and conda installed

First, download this repository:

```
git clone https://github.com/gudbrandtandberg/ChessVision
cd ChessVision
```

Next, run

`./install.sh`

to create a python environment named `chessvision` and install all the dependencies.

To use chessvision, add the following to your `~/.bash_profile`:

```
export CVROOT="<path-to-ChessVision-folder>"
export PYTHONPATH=$PYTHONPATH:$CVROOT/chessvision/
export PYTHONPATH=$PYTHONPATH:$CVROOT/chessvision/model/
export PYTHONPATH=$PYTHONPATH:$CVROOT/chessvision/data_processing/
export PYTHONPATH=$PYTHONPATH:$CVROOT/chessvision/training/
```

and run 

`source ~/.bash_profile`.

Now open two terminal windows and activate the `chessvision` environment: `source activate chessvision`.

After running 

``` 
cd computeroot
python cv_endpoint.py --local
````

and 

```
cd webroot
python main.py --local
```

the ChessVision web server will be listening on `localhost:5000/`. Enjoy!

## References

+ https://github.com/ChessCV/chess
+ http://cvgl.stanford.edu/teaching/cs231a_winter1415/prev/projects/chess.pdf
+ http://www.raspberryturk.com/details/vision.html
+ http://vision.soic.indiana.edu/b657/sp2016/projects/rkanchib/paper.pdf
+ http://indigenousengineering.com/index.php/16-ie-project/10-extract-chess-position-from-an-image-using-image-processing-algorithms
+ https://vision.fe.uni-lj.si/cvww2016/proceedings/papers/21.pdf
+ https://ieeexplore.ieee.org/document/489004/
+ https://arxiv.org/pdf/1708.03898.pdf
+ https://ieeexplore.ieee.org/document/5967178/
+ https://web.stanford.edu/class/ee368/Project_Spring_1415/Reports/Danner_Kafafy.pdf
+ http://rodrigob.github.io/are_we_there_yet/build/classification_datasets_results.html#4d4e495354
+ http://sci2s.ugr.es/keel/pdf/algorithm/articulo/knnAdaptive.pdf
