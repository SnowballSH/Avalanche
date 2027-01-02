# UCI support

## Commands

| Command | Notes |
| --- | --- |
| `uci`, `isready`, `ucinewgame`, `quit` | standard |
| `setoption name <name> [value <value>]` | names are case-insensitive and may contain spaces; `value` with nothing after it sets an empty value |
| `position startpos\|fen <fen> [moves ...]` | FEN accepts X-FEN and Shredder castling fields |
| `go ...` | `wtime btime winc binc movestogo depth nodes movetime mate infinite ponder searchmoves`, in any combination |
| `stop`, `ponderhit` | accepted while searching, as are `isready` and `quit`; any other line that arrives during a search is answered with `info string ignored while searching` |
| `eval` | names the network, then prints the static evaluation of the current position from White's point of view: the network output, and the static score after endgame handling and scaling, before search history corrections |
| `d`, `perft N`, `perftdiv N`, `spsa`, `spsa++` | engine-specific |
| `genfens N seed S book <None\|path> [frc\|dfrc]` | prints `N` opening positions for OpenBench data generation, then exits |

Otherwise a line whose first word is not one of these commands is ignored.

## Command line

Without arguments the engine speaks UCI on standard input. A first argument that names a tool runs
that tool: `bench`; `datagen`, `tbfilter` and `netscale` ([DATAGEN.md](DATAGEN.md)); `nnue-parity`,
`nnue-random`, `nnue-reorder` and `nnue-speed` ([NNUE.md](NNUE.md)).

Any other arguments are UCI command lines, one per argument. They are run in order before standard
input is read, exactly as if they had been typed first; OpenBench relies on this
(`Avalanche "genfens 100 seed 1 book None" "quit"`). An argument whose first word is not a UCI
command is an error. The engine prints usage to standard error and exits with status 2.
The `nnue-` prefix has a separate dispatcher. Unknown `nnue-*` tools exit with status 1.

## Options

By default, `uci` lists 18 options on native platforms and 12 on WebAssembly.

| Option | Type | Default | Notes |
| --- | --- | --- | --- |
| Hash | spin | 16 | MB, up to 1048576; up to 2047 on wasm, see [WASM.md](WASM.md) |
| Threads | spin | 1 | 1–512 on native builds, fixed at 1 on wasm. See [Threads](THREADS.md). |
| NumaPolicy | combo | auto | On multi-node Linux systems, `auto` applies [NUMA placement](THREADS.md) when the threads outgrow one node. `none` leaves placement to the OS. Native only. |
| Move Overhead | spin | 25 | 0–5000 ms. The former name `MoveOverhead` is still accepted |
| MultiPV | spin | 1 | up to 256 |
| Ponder | check | false | tells GUIs pondering is supported; setting it changes nothing, pondering itself is driven by `go ponder` |
| Clear Hash | button | | |
| UCI_Chess960 | check | false | king-captures-rook castling notation |
| UCI_LimitStrength | check | false | uses `UCI_Elo` instead of `Skill Level` |
| UCI_Elo | spin | 3000 | 1320–3000, see [STRENGTH.md](STRENGTH.md) |
| Skill Level | spin | 20 | 0–20 |
| SyzygyPath | string | `<empty>` | [Tablebase directories](SYZYGY.md). An empty value or `<empty>` unloads them. Native only. |
| SyzygyProbeDepth | spin | 1 | 1–100 plies for interior probes. Native only. |
| SyzygyProbeLimit | spin | 7 | 1–7 pieces, native only |
| Syzygy50MoveRule | check | true | Honour the fifty-move rule in tablebase probes. Native only. |
| EvalFile | string | `<embedded>` | load a network file at runtime (same architecture as the embedded net); `<embedded>` or an empty value restores the built-in net; unavailable on wasm |
| UCI_ShowWDL | check | false | |
| Contempt | spin | 0 | −100 to 100 |

The default build omits `EvalScale` and the 91 SPSA search parameters from the list printed by `uci`.
Scripts can still set them by name with `setoption`. For a GUI or tuner that discovers them
through `uci`, build with `zig build --release=fast -Dtuning=true` or `make TUNING=true`.
Both builds list search parameters and their live values with `spsa`. The `spsa++` command
selects the subset marked for tuning.

`EvalScale` multiplies the network output in parts per thousand (500–2000, default 996 for
Huoshi-E400). Changing it clears the hash. See [network evaluation scale](DATAGEN.md#network-eval-scale).

An option the build target cannot honour is neither advertised by `uci` nor accepted by `setoption`.
A failed `setoption` is reported as `info string setoption failed (<reason>): <the rest of the line>`:
`UnknownOption` when no option or tunable has that name, `InvalidValue` when the name is known and the
value does not fit its type. Spin values outside the advertised range are clamped to it.

The engine reads `MultiPV`, `UCI_LimitStrength`, `UCI_Elo` and `Skill Level` from
`options.Settings` when a `go` starts. Other settings take effect immediately. The `Ponder` option is a compatibility flag.

## Search integration

- **Root position**: the engine starts at the starting position, and `ucinewgame` returns to it. In
  both cases the key of that position is already in the search history, as it is after `position`,
  so a `go` that is not preceded by `position` searches the same tree as `position startpos`
  followed by the same `go`.
- **Time**: `src/engine/uci/go.zig` turns a `go` command into a `TimeBudget`.
  Clock and `movetime` limits combine (the tighter wins); `depth`, `nodes` and
  `mate` are independent stop conditions. Without a clock or `movetime` the
  search ignores time. Out of the remaining clock time the budget keeps back
  `Move Overhead` plus 5 ms for each helper thread, 25 ms at most.
- **Unusual `go` values**: a `depth`, `nodes`, `movetime` or `mate` value that is not a number or
  is not positive becomes 1, the smallest limit, and never an unlimited search; a limit keyword
  that ends the line without a value is ignored. A clock at or below zero, which a GUI can send
  under lag, counts as 1 ms. `movestogo 0` means no `movestogo`. The budget arithmetic saturates,
  and a budget is never larger than that of a search without a clock, so clocks and increments up
  to the integer limits are safe. `searchmoves` takes the words after it for as long as they are
  legal moves, so other limits may follow the list.
- **Pondering**: `go ponder` sets `Searcher.shared.pondering`. While it is set, time
  limits are ignored; `ponderhit` clears it and the budget, measured from the
  original `go`, applies again, so a long ponder can end the search at once.
  `bestmove` is never printed during `go ponder` or `go infinite` until
  `ponderhit`/`stop`, even if the search finishes early.
- **bestmove ... ponder**: the second move of the chosen PV, or, when the PV
  is one move long, the transposition-table move of the resulting position if
  it is legal.
- **MultiPV**: each iteration searches line `k` at the root with the first
  moves of lines `0..k-1` excluded (`Searcher.root_excluded`), each with its
  own aspiration window; lines are then sorted by score. Root TT stores are
  skipped for `k > 0` because those scores describe a restricted move set.
  With MultiPV 1 the search path is unchanged.
- **Root candidates**: `searchmoves` and the Syzygy DTZ filter narrow
  `Searcher.root_moves`; helpers receive the same candidates and exclusions.
  A filter that would leave no move is ignored.
- **Live feedback**: once a search has run for 3 s, the main thread also
  reports `info depth D currmove M currmovenumber N` as it starts each root
  move, and `lowerbound`/`upperbound` lines when an aspiration window fails
  high/low. `D` is the depth of the iteration, also while an aspiration
  re-search runs at a lower depth. Bounds are reported only with a single PV
  line, as in Stockfish, because only then does the bounded score refer
  unambiguously to the line a GUI displays; a search with limited strength
  keeps several candidate lines and reports none. Shorter searches print
  only one line per completed iteration (and MultiPV line), and a `lowerbound`
  line for an iteration that a limit cut off after it had found a better move
  (docs/SEARCH.md, "An iteration that is cut off").
- **Network name**: every `go` (and `eval`) starts with
  `info string NNUE evaluation using <name> (<architecture>, <size> MiB)`,
  where `<name>` is the stem of the `-Dnet` file the binary embeds (e.g.
  `huoshi-e400`) or the file name of the network loaded with `EvalFile`. The default network
  reports `768x16+threats+pawn-pairs->512->pairwise->16x2->32->1x8`.
- **EvalFile**: a file is validated (architecture, exact size, weight ranges)
  into a temporary buffer before it replaces the active network, so a bad file
  never leaves the engine without a network; cached accumulators are then
  refreshed and the hash is cleared, because its entries hold static evaluations
  of the previous network. A position that already existed, such as a helper
  thread's copy of the root, follows the new network once its evaluation is
  rebuilt, which a helper does when it takes over the root of the next search.
  Width, head and input features must match. The [network loading examples](NNUE.md#loading-a-different-network)
  show how each bundled file behaves. A headerless single-layer file of the expected size
  can still use a different input layout, which the engine cannot detect. Only
  load networks trained for this build's architecture.
- Output lines use CRLF on Windows and the Stockfish field order
  (`depth seldepth multipv score [wdl] [lowerbound|upperbound] nodes nps hashfull tbhits time pv`),
  which some GUIs require to record PVs.
- `score cp` is normalized: `cp 100` is the internal score at which the side to move wins half of its
  games at ply 64 under the engine's win-rate model (139 centipawns of the model), as in Stockfish, so
  evaluations stay comparable across networks. A tablebase win or loss is reported as `50000 - plies` to
  the conversion, with the sign of the result. The `eval` command and the data written by `datagen` use
  the internal score. The `UCI_ShowWDL` permille are those of the side to move; a mate or
  tablebase score is shown as a certain win or loss and does not go through the model.

## Win-rate model

The model (`src/engine/wdl.zig`) is a logistic in the score whose midpoint `a` and width `b` are cubics
in `min(ply, 240) / 64`. The shipped coefficients were fitted on 13,000 games of the engine at 40+0.4,
their scores unscaled with the pawn value of the build that played them.

The training games used material-dependent scaling. The current search uses a
[fixed base scale](SEARCH.md#evaluation-scale). For ordinary evaluations, Avalanche converts
the search score back to the model's units using the root material and fifty-move counter.
It then computes WDL probabilities and normalizes the score for UCI. Match PGNs contain
that normalized score. Datagen files use internal scores.

`SCORE_UNITS` in `src/engine/wdl.zig` selects the conversion. Use `.scaled_by_material`
for the shipped coefficients and `.search` for a model fitted to current search scores.
`fit_wdl.py` prints the setting for each fit.

To refit it for a new network, run `python3 scripts/fit_wdl.py --data '<its training data>/*.viribin'`
on held-out self-play chunks, or `--format pgn --score-scale <PAWN_VALUE of the build that played the
games / 100>` on match games, whose scores are in UCI units. The script needs numpy, which
`uv run scripts/fit_wdl.py ...` supplies. It prints the two coefficient arrays and the calibration by
score bucket.

- **PGN input.** Every move comment has to start with the mover's score in pawns, as in
  `{+0.35/18 1.2s}`; a zero score may come without a sign. `{book}` moves are skipped, and a mate score
  counts as the score limit of 2000. The script prints how many comments had no score, so a format it
  does not read shows.
- **The fit** minimises the mean log-loss over a histogram of (ply, score) cells. It starts with Adam,
  which is cheap and tolerates the crude starting point, and finishes with damped Newton steps on a
  finite-difference Hessian of the analytic gradient.
- **bulletformat input** (`--format bullet`) is read as contiguous blocks of 65536 records at random
  offsets. That is an unbiased sample only of a file that is already shuffled, and far cheaper to read
  than scattered records. A record stores no ply, so this fit is against the piece count and is not
  the model `wdl.zig` uses.
