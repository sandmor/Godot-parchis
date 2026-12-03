# The Loom — Parqués: Orbital Exodus

A sci-fi parqués game for **2–4 people sharing one device**, built with Godot 4.7.

## Run

Open `project.godot` in Godot and press **F5**, or run:

```sh
godot --path .
```

## Play

1. Enter player names and choose distinct colors. Roll for starting order; highest
   total starts, with ties rerolled.
2. Roll doubles to release a pawn, then roll again. When all unfinished pawns are
   jailed, you get up to three attempts per turn.
3. Select a highlighted pawn, then a green **+steps** destination. Spend each die
   whole, split the dice between pawns, or combine both on one pawn.
4. Land on an unprotected rival to send it to jail. Seguros, salidas, and colored
   home lanes protect pawns. Reaching the goal requires an exact roll.
5. Doubles retain the turn. Three consecutive doubles send one chosen pawn directly
   to the goal. Bring all four pawns home to win.

The four lights beneath each player's name track pawns that have reached the goal.
**Options** contains guidance, sound settings, and the optional move list.
**Setup** returns to player selection for a new match.

The interface defaults to English. **Options → Language → Español** switches to
Spanish and saves the choice.

**Tutorial** on the main menu opens a guide to the game's rules.

**Camera:** wheel to zoom, middle-drag to pan, right-drag to orbit, **T** for top
view, **G** to toggle the angle. **Overview** restores the full board.

## Online play

Online matches use the Python WebSocket server in [`server/`](server/README.md):

```sh
cd server && pip install -r requirements.txt
python3 -m parques_server --port 8765     # accounts need --db (default parques.sqlite3)
```

Then open the game, choose **Multiplayer**, enter the server address
(`ws://<host>:8765`, or `wss://` behind a reverse proxy for the web build), and
register or log in. Create a room (add bots if you like), share its code, and start.
The server rolls physically simulated dice and every client replays the same throw;
**Recommend a move** asks the server for the best move and why. **Statistics** shows
your recent matches, the top winners and a win-probability estimate.

Pass `--allow-guests` to the server to let people play without an account. The wire
protocol is in [`server/PROTOCOL.md`](server/PROTOCOL.md); the design, diagrams and a
requirement-to-code map are in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## AI-assisted work

- The online-play code (`server/`, `src/network/`, the online parts of
  `GameController.gd`, `MultiplayerMenu.gd` and `DiceThrow.gd`, `docs/`) was written
  with Claude Code (Anthropic). The recommender is a
  hand-built heuristic evaluator; no language-model call happens at runtime.
- Faction portraits were generated from text prompts: see
  [`assets/factions/PORTRAIT_PROMPTS.json`](assets/factions/PORTRAIT_PROMPTS.json).
- Audio effects are synthesized by [`tools/AudioPalette.gd`](assets/audio/README.md).

## Exports

[Export presets](export_presets.cfg) cover Web, Windows/Linux x86-64, and Android
ARM64 APKs, with output under `build/` and development files excluded. Distribute
desktop executables with their accompanying `.pck`.

Android needs [SDK setup](https://docs.godotengine.org/en/stable/tutorials/export/exporting_for_android.html),
release signing, and a replacement for the placeholder ID `com.example.parques`
before shipping. Touch controls and layouts still need device testing.

### Web export

Requires Python 3 and export templates matching your Godot installation.

```sh
python3 tools/export_web.py
python3 -m http.server 8000 --directory build/web
```

Open `http://localhost:8000`. Upload the complete `build/web/` folder to your static
host. Exporting replaces that folder. Use `--godot /path/to/godot` if needed.

## Tests

Requires Python 3 and Godot on `PATH`, or an executable specified with `--godot`.

```sh
python3 tools/run_tests.py              # Headless suites
python3 tools/run_tests.py fast         # Rules and components
python3 tools/run_tests.py integration  # Game interactions and physics
python3 tools/run_tests.py visual       # Rendered checks; opens a window
python3 tests/export/test_packages.py   # Inspect release data for all four presets
```

The online suites (`integration/test_online_*`) start the real Python server; give them
a Python that has `server/requirements.txt` installed, otherwise they report a skip:

```sh
PARQUES_SERVER_PYTHON=/path/to/venv/bin/python python3 tools/run_tests.py integration
```
The server's own tests: `cd server && pip install -r requirements-dev.txt && python3 -m pytest`.

Logs are saved under `artifacts/tests/`. Use `--timeout 120` on slower machines.
On Windows, replace `python3` with `py -3`.

See [rules and decisions](PROJECT_RULES.md), [dice design](DICE_REACTOR.md), and
[portrait replacement](assets/factions/PORTRAITS.md) for further details.
