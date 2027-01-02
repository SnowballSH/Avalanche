# Search notes

## Tracing one search

Start in [search.zig](../src/engine/search.zig). The main functions appear in call order.

1. In `iterative_deepening_mode`, follow one depth through the inner MultiPV loop.
   Each completed line excludes its first move from the next search at that depth.
2. In `search_root_line`, follow one aspiration attempt. A score outside the
   window causes a retry. A stop returns `null` to the iteration loop.
3. In `negamax`, steps 1–5 can finish a node before the main move loop.
   To follow a specific move, start at step 7. The picker index counts skipped
   moves too. The first move actually searched on the PV gets the full window.
4. For a late move, compare `new_depth` with `rd` at step 7f. The child reads
   the reduction in step 4 and may adjust its depth. Back in the parent,
   step 7g decides whether to search again. Step 7h restores the position.
5. At depth zero, `negamax` enters `quiesce` directly. Recursive quiescence
   calls go through `quiescence_search` to repeat the entry checks.
6. On return, steps 8–10 update histories, apply score bounds and handle the
   transposition table. Between iterations, [time_management.zig](../src/engine/time_management.zig)
   estimates the time needed for another depth.

## Score ranges

- A mate found at ply `p` scores `MateScore - p`, and every score within
  `MaxMate` of `MateScore` is a mate score.
- A tablebase win found at ply `p` scores `TB_WIN_SCORE - p` and a loss the
  negation, so the shallower win is preferred. `TB_WIN_SCORE` is
  `MateScore - MaxMate - MAX_PLY`: the band lies just below the mate band, so
  a tablebase result is a large centipawn score, is never reported as a mate
  and is never taken for one by the search.
- Scores above `SCORE_PLY_ADJ` (`TB_WIN_SCORE - MAX_PLY`) in magnitude, which
  covers both bands, are stored in the transposition table relative to the
  node: the ply is added to the magnitude on a store and subtracted on a
  probe. A score stored at one ply and probed at another can therefore come
  back up to `2 * MAX_PLY` smaller in magnitude. `MaxMate` is at least
  `2 * MAX_PLY` for that reason, which a compile-time check enforces, so a
  mate score always stays a mate score.
- For the search the tablebase band is only `MAX_PLY` wide. A tablebase score
  that has lost more than that is an ordinary evaluation to the search from
  then on, but the UCI output treats every score down to
  `TB_WIN_SCORE - 2 * MAX_PLY` as a tablebase result: it is printed in the
  fixed band of docs/UCI.md and as a decided game under `UCI_ShowWDL`.
- The corrected static evaluation is clamped below `SCORE_PLY_ADJ`.

## Contempt and the transposition table

- A draw is worth `-Contempt` to the side to move at the root and `+Contempt`
  to its opponent, so `contempt_score` depends on whether the ply is even or
  odd. A transposition-table entry can be probed at a ply of the other
  parity, where a stored draw value would have the wrong sign.
- A tablebase draw is therefore stored as an exact 0, and an exact 0 read
  from the table becomes the draw value of the probing node.
- With a non-zero contempt every other store skips the two scores this makes
  ambiguous: one equal to the node's draw value, which may be a draw and
  would be wrong at the other parity, and an exact 0, which a probe would
  turn into a draw.

## A repetition on offer

- When the side to move can go back to an earlier position with one move, the node is worth at
  least a draw: alpha is raised to the draw score before any move is searched
  (`cuckoo.has_upcoming_repetition`, a table of the keys of all single moves of a piece).
- The key that separates the two positions must be a move of the side to move. That is so exactly
  when the opponent's moves since then cancel out, which is an exclusive-or of the keys in the
  history and needs no table. Inside the search tree this was not tested: with the king out and back
  and the enemy rook moved on in three steps, the missing move was the rook's, and a side that
  was losing was credited with a draw. In `bench` that was 1,443 of 18,795 such draws.

## Tablebases

- Syzygy probing is `src/syzygy`, a Zig port of Pyrrhic (docs/SYZYGY.md). Its move generation
  takes its attacks from the engine's own tables in `src/chess/tables.zig`.
- Nothing probes until `SyzygyPath` has loaded tables: `syzygy.init` has to succeed, and every
  probe in the search tests `syzygy.active()` before anything else. `bench` loads none, so
  its node count is that of a search without tablebases.
- An interior node probes the WDL tables when the fifty-move counter is zero, no side may
  castle, at most `syzygy.max_pieces()` pieces are left (what the loaded tables cover, capped
  by `SyzygyProbeLimit`) and the depth is at least `SyzygyProbeDepth`. Nodes that follow a
  null move, singular verifications and nodes with an excluded move do not probe. A win is a
  lower bound and a loss an upper bound in the band of "Score ranges", a draw is exact. A
  result that decides the node is stored in the transposition table and returned; otherwise
  it narrows the window. With `Syzygy50MoveRule` (the default) a cursed win and a blessed
  loss count as draws. If disabled, they count as a win and a loss respectively.
- The root probes the DTZ tables, or the WDL tables when the DTZ probe fails, under the
  same conditions on castling rights and piece count, and keeps the root moves that share
  the best rank ("Search integration" in docs/UCI.md, under "Root candidates").

## Correction history

- `Position.pawn_hash` is the Zobrist XOR of the pawns, and
  `Position.nonpawn_hash[c]` that of color `c`'s knights, bishops, rooks, queens
  and king. Both are maintained in the piece operations; Debug builds check them
  against `compute_pawn_hash()` and `compute_nonpawn_hash(c)` after every
  `play_move`.
- Each `Searcher` has `pawn_correction: [2][16384]i16` and
  `nonpawn_correction: [2][2][16384]i16`, indexed by side to move, then (for
  non-pawn) the key's color, then the low 14 bits of the key. All are cleared on
  `ucinewgame`.
- Entries are in 1/256 cp and bounded by ±8192 (32 cp). The corrected eval,
  `raw + (8 * pawn + 6 * (nonpawn_white + nonpawn_black)) / (256 * 8)` clamped
  below the TB/mate bands, is the `static_eval` used by pruning, reductions and
  qsearch stand-pat. The pawn term keeps full weight; each non-pawn term gets
  3/4, as in Stockfish where the terms are of similar weight. The TT stores the
  raw eval.
- Update at the end of `negamax`, the same bonus to all three entries:
  `bonus = clamp((best - eval) * depth, ±2048)`,
  `entry += bonus - entry * |bonus| / 8192`. Skipped in check, in singular
  verification, at a restricted root, when a capture or promotion raised alpha,
  and when the result is bounded on the wrong side of the eval. qsearch only
  reads.
- The bonus uses the corrected eval: the gravity rule accumulates, so a
  raw-based bonus would drive any consistent error to the limit, while the
  residual stops once the corrected eval agrees with the search.

## Best move of a node

- Only a move that raises alpha is a node's best move. When every move fails low
  their scores are upper bounds, most of them from reduced searches, and the
  highest says nothing about which move is best. Such a node is stored with the
  hash move it was entered with, or with none. Before, the move with the highest
  bound was stored over it.
- The alpha that has to be raised is not always the one the node was called
  with. If the side to move can repeat a position, `negamax` raises alpha to the
  draw score first, and what does not beat that is an upper bound
  (`alpha_to_beat`). It used to be stored as an exact score if it was above the
  alpha of the call: a drawn score that depends on the moves played before,
  which every other path to the position then took for its value.
- The node does not return less than that draw. The move that repeats can be
  pruned like any other quiet one, and since PV nodes prune late moves too, a
  side that was behind got the score of the few moves that were searched although
  it had a draw.
- Measured on 181 positions from fast games against the version before, two-core
  Neoverse N1: 6.6% fewer nodes to depth 12 (95% interval 1.2% to 11.8%) and 8.3%
  less time (2.7% to 13.6%); to depth 13, 2.7% fewer nodes (-8.8% to +3.8%). Not
  measured in games.

## Aspiration window

- An edge of the window that a score has left moves by a distance that grows by
  `AspirationDeltaPercent` each time. On the way from an ordinary score to a
  mate it passes scores that no position has, and a search that ends there
  reports one (`score cp -179354 lowerbound`). So the edge is opened at once if
  the score is a mate or a tablebase result, or if it would lie beyond 5,000.
- Of 299 endings with up to seven pieces, searched for 100,000 nodes, one ended
  on such a score before and none does now. Mates are not found sooner: the same
  24 in 783 positions, in 1.08 times the nodes (95% interval 0.94 to 1.25).

## An iteration that is cut off

- When a limit ends an iteration, the move that last raised alpha at the root in
  it replaces the best move of the iteration before, provided that move has been
  searched in the iteration too and its last score there is not higher, so that
  the new move is known to have come out ahead. It nearly always has been, as the
  hash move; but with a `Contempt` a draw score at the root is not stored, and the
  table may still name an older move. Before, everything an unfinished iteration
  had found was thrown away, and so was an iteration that had just finished when
  the limit was reached.
- A window that fails low withdraws what an earlier window of the iteration had
  found, also when the limit is reached in its last nodes. So does the new move
  itself if it fails high, the window is raised, and it no longer raises alpha.
- The line is reported as a `lowerbound`: root moves not yet searched can only
  raise the score.
- With `MultiPV` above 1 or limited strength nothing is taken from a line that was
  cut off, because those compare lines of one depth. The same goes for datagen,
  which records the score: a `lowerbound` is not one (`exact_scores_only`). A
  search cut off in its first iteration still has no line, which datagen relies on.
- Not measured in games. On 182 positions from fast games, searched with 15,000,
  25,000, 40,000 and 60,000 nodes a move, 19 of 728 moves changed; a search of
  400,000 nodes preferred the new move in 10 and the old one in 7.

## Time for a move

- The time planned for a move is multiplied by two factors after every iteration:
  one falls by `TmStabilityMultiplier` percent for each iteration in a row that
  kept the best move, the other rises with the share of the nodes that went into
  other moves, up to `NodeTmMax` percent. Without `movestogo`,
  `TmHardFactor` / 1024 of the clock (and two increments) is the most a move can
  take.
- All three are set so that easy moves get less and hard moves more than before:
  5 for 3, 260 for 200, 95 for 64. The three together gave +20.5 Elo (standard
  error 5.1) in 1,232 games against the old values, after every one of them had
  been positive in two rounds of 4,004 and 2,002 games where they were varied one
  by one (+4.8, +2.9 and +2.6, standard error 2.4).
- Those games were played on a clock that counts nodes, in a build made for the
  purpose: 100 nodes are a millisecond, the control is 8 s + 0.08 s, and that
  makes about 22,000 nodes a move. Time rules can then be tested on a busy
  machine, but it says nothing about losses on time. The hard limit is 9.3% of
  the clock, so these values do not bring any nearer.
- Less time for every move, `TmSoftFactor` 31 for 37 and `NodeTmBase` 132 for 144,
  made no difference (+1.0, standard error 4.1). Neither did a further step the
  same way: a multiplier of 7 with a minimum of 42 (+3.1, 4.8), and 330 and 130
  for the two limits (-5.0, 4.8). Giving a move more time when its score is below
  that of the move before gained +2.2 (2.0) in four rounds and was left out.
- The planned time and a soft node limit stop no search before its second
  iteration. Up to 5.0.0 that held only for the first search of each searcher.

## Time and a falling score

- An iteration whose score is more than `TmScoreDropThreshold` below the one
  before multiplies the time planned for the move by `TmScoreDropMultiplier`
  percent: the move about to be played has just become worse, which is when
  looking for another pays. Until now the same rule applied to a rising score
  and a falling one earned nothing.
- The test that stops when the next iteration would not finish
  (`reserve_next_iteration`) is given the time factor without this multiplier
  (`time_factors`): it stops earlier for a larger factor.
- The two values are those tuned for the old direction. The higher of two
  multipliers, 135 against 100, made no difference in 4,004 games on a clock that
  counts nodes (+0.4 Elo, standard error 2.9).

## Internal iterative reduction

- A PV node or an expected cut node of depth `IIRDepth` or more is searched one
  ply shallower when the transposition table knows little about it: it has no
  entry, or one whose depth is more than `IIRTTDepthMargin` (4) below the node's.
  Before, any entry prevented the reduction, also one that quiescence search had
  stored at depth 0.
- Not measured in games. With one table entry per hash it takes 13.1% less time to
  depth 12 (95% interval 7.7% to 18.2%, 181 positions) and 8.7% less over ten
  consecutive moves of 72 games (4.9% to 12.4%). Part of that is the reduction
  itself: the same nominal depth is searched less deeply. At equal nodes (20,000,
  40,000 and 80,000 a move, 182 positions) 41 moves changed; a search of 400,000
  nodes preferred the new move in 15 and the old one in 15.

## Singular extensions deep in the tree

- A hash move is only tested for being singular at a ply below twice the depth
  of the iteration, which keeps a line of extensions from running away. The rule
  used to compare the ply with twice the depth left at the node, so it also
  forbade the test where it is wanted, at the end of long lines, and the more so
  the longer the search. Share of the tests it forbade, on 12 positions from
  fast games:

  | Nodes a move | 20,000 | 100,000 | 1,000,000 | 3,000,000 |
  |---|---|---|---|---|
  | twice the depth left | 0.4% | 3.9% | 13.3% | 21.9% |
  | twice the depth of the iteration | 0.0% | 0.1% | 0.1% | 0.2% |

- 60 positions take 5.5% more nodes to depth 18 (95% interval -7% to +20%).
- Not measured in games: at the 20,000 nodes a move of the experiment the two
  rules are the same, so this needs a match at a long time control.
- A line that has reached the depth of the iteration gets one ply at most
  (`singular_extension`). Two or three plies make the remaining depth grow, and
  some endings blew up that way: White with Kf8, Bg4 and h4 against Kh7, a draw,
  took 8.0 million nodes to depth 14, and 0.3 million with this limit. On 200
  endings of four to six men, depth 14, one thread:

  | Against 5.0.0 | Nodes on average | More than 4 times | Nodes in all |
  |---|---|---|---|
  | without the limit | 0.35 times | 5 endings | 34.0 million |
  | with the limit | 0.32 times | none | 15.7 million |

  Typical positions are not affected: +1.3% nodes to depth 13 (95% interval
  -3.3% to +6.1%) and -1.0% to depth 16 (-7.5% to +5.8%), 100 positions each.

## Late move reductions

- The history term that shortens or lengthens a reduction is, for quiet moves,
  the main history plus the one-ply and two-ply continuation histories of the
  move, divided by `LMRHistoryDivisor`. Captures use the main history alone,
  and so does every move of a node that follows a null move or is a singular
  verification (see "Continuation history").
- The three tables share one gravity rule (`add_with_gravity`), and the
  evaluation swings that the main history also learns from follow it too, so
  the sum that the divisor applies to spans about three times the range of one.

- Two more terms, each one ply:
  - The next ply has had more than `LMRCutoffCount` beta cutoffs since the
    node above this one was entered. Every cutoff there is a move at this node
    or at one of its siblings that was refuted, so the next one probably is
    too. The root has no node above it, so its count runs for the whole search.
    The count is reset after the null move and ProbCut searches of the node
    above, which therefore start from what an earlier subtree has left.
  - The hash move is a capture and the move is quiet. The best move known wins
    material, and a quiet move seldom does better.

## Checks and recaptures are not extended

- Every node in check used to be searched one ply deeper. `bench` searches
  30% fewer nodes without that. Checks are still not judged too early:
  quiescence search tries every evasion, and late moves that give check are
  reduced by `LMRCheck` less.
- +5.3 Elo (standard error 2.6) as one of 15 groups of changes in 5,008 games
  at 20,000 nodes a move; three earlier rounds gave -1, +6 and +7. Together with
  the settings of `RFPImprovingDeduction`, `EvalSwingOffset` and
  `EvalSwingMultiplier` from the same round: 2,400 games against the version
  before, +17.0 Elo (95% interval +9.4 to +24.5).
- A capture in a PV node that took back on the square of the last or the last
  but two moves was searched one ply deeper, as long as the ply was below twice
  the depth left. Without that rule: +1.1 Elo (standard error 2.6) in 5,022
  games at 20,000 nodes a move and +3.5 (4.2) in 1,510 games at 100,000. It did
  not earn its place; the gain is not certain.

## Depth in hindsight

- A late move is searched at a reduced depth on the assumption that it is bad.
  When the child has its static evaluation, `depth_in_hindsight` compares it
  with the one before the move. After a reduction of three plies or more, a
  move that cost its side nothing gets a ply back; after one of two plies or
  more, a move that cost it more than `HindsightMargin` loses another.
- The reduction is handed down in `reduction_history` and cleared as it is
  read, so the null move, ProbCut and singular searches that the child starts
  at its own ply do not see it.

## Quiet history

- The main history of quiet moves is indexed by the side to move, the origin
  square with a bit for whether the opponent attacks it, and the target square
  with the same bit. Moving a piece out of an attack, or into one, is another
  move than the same one made at leisure, and the two used to share an entry.
- The attacked squares cost nothing: `generate_legal_moves` needs them for the
  king's moves and leaves them in `Position.threatened`. `negamax` copies them
  before it plays a move, because the search below writes its own.
- The table holds `i16` entries (64 KiB) where it held `i32` ones (32 KiB
  without the two bits).
- 1,500 games at 8,000 nodes a move: +7.4 Elo (95% interval -3.3 to +18.1).
- The opponent's last quiet move is also judged by the static evaluation
  (`credit_eval_swing`): what the evaluation gained or lost for its side,
  times `EvalSwingMultiplier`, is added to its history at once, whatever the
  search of the node finds. `EvalSwingOffset` is there because the average
  move played in the search costs its side something, about 80 centipawns in
  `bench`. Moves out of check, captures, promotions and null moves are left
  out.
- The two terms and the depth in hindsight of the sections above and this one
  were measured together: 1,100 games at 8,000 nodes a move, +22.8 Elo
  (+10.1 to +35.5).

## How fast the quiet histories learn

- A beta cutoff by a quiet move, and a quiet move that no answer brings to
  alpha, are lessons. `quiet_bonus` grows by `QuietBonusMultiplier` for every
  ply of depth up to `QuietBonusMax`. The moves tried before the refutation lose
  `QuietMalusPercent` of what it gains (`credit_quiets`); an unanswered move
  gains (`credit_unanswered_move`). The continuation histories take the lesson as
  it is. The main history takes 140% of it, 200% for an unanswered move, and the
  pawn history 143%, but only 72% for an unanswered move (`MainHistoryPercent`,
  `UnansweredMainPercent`, `PawnHistoryPercent`, `UnansweredPawnPercent`).
- The bonuses are about twice those of 5.0.0. They were fitted, not tuned by
  games: every read and every update of the tables was logged in 40 searches of
  250,000 nodes, the log was replayed with other rules, and a rule was scored by
  how well the tables it leaves behind tell the refutation from the other quiet
  moves of a node. The replay of the old rule gives the values the engine read,
  all 5.1 million of them. On 20 searches of 800,000 nodes that the fit had not
  seen the new rule predicts 19% better than the old one, over 12 whole games
  28%.
- Prediction is not strength: +4.3 Elo (standard error 1.9) in the 10,602 games
  of 30,000 nodes a move described in "Checks among the quiet moves", and -2.9
  (3.8) in the 1,388 of 250,000 there.
- Captures keep the old bonus under its own names (`CaptureBonusMultiplier`,
  `CaptureBonusOffset`, `CaptureBonusMax`).
- A bonus above `HistoryGravityMax` would throw an entry past its limit and make
  it oscillate. The settings multiply, so `search.zig` checks the largest
  product their limits allow when the engine is built.

## Checks among the quiet moves

- `Position.check_squares` gives the squares from which a piece of each type
  attacks the opponent's king. A quiet move that ends on one of its piece's
  squares is a direct check (`attacks_king`); discovered checks are not looked
  for.
- A direct check that loses no exchange gets `SafeCheckBonus` in the move order.
  In a fit of 6.4 million quiet moves searched at 400 positions it is worth
  22,000 points of main history for the chance to raise alpha, more than an entry
  of that table can reach. The histories cannot learn it: the same move from
  the same square gives check in one position and not in the next.
- A direct check is not skipped with the other late quiet moves
  (`LateQuiets`). Pruned moves were searched after all, for the log only: leaving
  out a check saves 34 nodes at depth 1 and 2, 59 at depth 3 and 96 at depth 4
  for every node whose result it makes wrong. Reverse futility pruning saves 213.
- 10,602 games at 30,000 nodes a move, 13 to 25 changes switched on and off at
  random: not skipping checks +6.0 Elo, the order +5.1 (standard error 1.9).
  They were the best of 25, which flatters them. Together with the new history
  rule they gave +15.4 (standard error 5.6) in 790 other games at 80,000 nodes a
  move against the engine without the three. The time per node is the same.
- In longer searches little of that is left. 1,388 games at 250,000 nodes a move
  with each of the three taken back at random: the order +5.5 Elo, not skipping
  checks -1.1, the history rule -2.9 (standard error 3.8 each), together about
  +1.5. None differs clearly from nothing, so all three stayed. A change to these
  rules has to be tested at the length of a real game.

## Continuation history

- `ContinuationHistory` is indexed by the piece and target square of an earlier
  move, then by the piece and target square of the quiet move it scores. The
  second pair was the from and to squares before: 4096 entries for an earlier
  move, most of them never visited, in a table of 6 MiB whose loads were 60% of
  the time spent scoring moves. With 768 entries the table is 1.1 MiB, and what
  is learnt about a piece going to a square holds wherever it comes from.
- The earlier moves are those one, two and four plies back
  (`CONTINUATION_PLIES_AGO`, counted from the previous move). Move ordering
  adds all three with the weights `ContHistWeight1`, `ContHistWeight2` and
  `ContHistWeight4`, late move reductions use the first two, and a beta cutoff
  by a quiet move updates all three for every quiet move searched ("How fast the
  quiet histories learn"). An earlier null move has no entry.
- A node that follows a null move or is a singular verification
  (`is_null_or_singular`) neither reads nor updates the table for its own moves,
  and does not set a counter move. Its children still credit them there when
  they find no good answer ("Small rules played as a sum").

## Pruning eval

- Reverse futility pruning, null move pruning (its condition and its reduction
  term) and razoring compare against the TT score instead of the corrected
  static eval when the entry bounds the score on the useful side: an exact
  entry, a lower bound above the eval, or an upper bound below it. Mate and
  tablebase scores are never used this way (`bounds_eval`).
- The stand-pat of quiescence uses the TT score by the same rule. It used to
  look only at the evaluation, and probed the table after it had returned
  because of it. +10 Elo (standard error 3) over 5,086 games of the
  experiment in "Testing many changes at once".
- The improving flag, the eval history, move-loop futility pruning and the
  ProbCut threshold keep the static eval, so they stay comparable from ply to
  ply.

## Score of a static fail high

- Two places return without searching a move because the static evaluation is
  above beta: reverse futility pruning, and the stand-pat of quiescence. Both
  returned beta. They now return the middle of beta and the evaluation
  (`static_fail_high`), or beta where either is a tablebase or mate score:
  halfway to one of those means nothing.
- Returning beta throws away by how much the node failed high. The parent
  stores its own alpha as the bound, however bad the move was, and the next
  search of that position with a lower window has to find out again. The full
  evaluation is not returned either, because no search has confirmed it.
- +21 Elo (standard error 4) at 20,000 nodes a move in the experiment of
  "Testing many changes at once". Ten test positions took 17% more nodes to
  the same depth with it, which is why an earlier look at the time to a fixed
  depth had rejected it: that is not a measure of strength.

## Evaluation scale

- For NNUE evaluations, `evaluate_mode` first applies `EvalScale` in parts per
  thousand (996 for Huoshi-E400). After any drawish-endgame adjustment it applies
  `(860 - 5 * fifty) / 1024`. Integer divisions truncate toward zero. See
  [Raw evaluation](DATAGEN.md#raw-evaluation) for the datagen exception.
- Through 5.0.0 the base scale varied with material, from 700/1024 up to
  909/1024 in the initial position.
- Margins, histories and corrections compare evaluations of positions with
  different material. With a scale that follows the material every exchange
  made the same advantage look smaller, by up to 23% over a whole game.
- Four rounds of the experiment of "Testing many changes at once", 18,110 games
  at 20,000 nodes a move, gave +3, +6, +4 and +5 Elo; together +4.7 (standard
  error 1.5).
- The win-rate model was fitted to scores on the old scale. `print_line`
  converts the score with the material and the fifty-move counter of the root
  position (`in_win_rate_model_units`), so `score cp` and `UCI_ShowWDL` keep
  their meaning. The position that was evaluated can have less material and
  another counter, so this is close, not exact.

## Capture history

- A table indexed by moving piece, target square and captured piece type is
  added to the ordering score of captures: `MVV-LVA * 32 + history`. One step
  of victim value is 3200 and the history spans ±`HistoryGravityMax` (15649),
  so the victim term leads but a saturated history can lift a capture past
  one of a more valuable piece. An en passant capture counts as a pawn.
- On a beta cutoff every capture searched at the node is updated by
  `capture_bonus` with the gravity rule of the quiet histories: the cutoff move
  up, the other captures down. Captures are updated whether a capture or a quiet move cut.
- The table is halved between searches and cleared on a new game, like the
  other histories.

## Captures in quiescence search

- Outside check, a capture is searched only if its exchange wins at
  `-MovepickSEEMargin` (the hash move is taken to pass) and passes SEE at
  `-QSSEEMargin`. The first move of the list used to be exempt: a position
  whose captures all lose had the best of them searched in every quiescence
  node, although standing pat was better.
- 3,000 games at 8,000 nodes a move: +8.6 Elo (95% interval +0.7 to +16.4);
  `bench` searches 17% fewer nodes.

## Quiet move pruning depth

- The futility margin and the SEE threshold of quiet moves scale with
  `lmr_depth = max(depth - 1 - QuietLMR[depth][index], 0)`, the depth the move
  would be searched to after its base reduction. The depth limits of both
  prunings, late move pruning, history pruning and the SEE threshold of
  captures still use `depth`.
- All of them wait until one move of the node has a score that is not a mate
  against the side to move, and never apply at the root. Non-PV nodes did not
  wait: with the first moves mated and the rest pruned they reported a mate,
  and the table kept it. 284 searches of 20,000 nodes reported 16 positions
  that way; 7 of them are no mate, one is worth +47 for the side "mated" after
  6 of its 36 moves.
- They apply in PV nodes as well as in the others. A late quiet move is no
  better a candidate for being in the principal variation than for refuting
  something. +11 Elo (standard error 3) over 5,086 games of the
  experiment in "Testing many changes at once"; `bench` searches 12% more
  nodes, ten other positions 19% fewer to the same depth.

## Small rules played as a sum

- None of these is certain alone. Each had +2.6 to +3.9 Elo in three rounds of the
  experiment (standard error 1.7), but they were the best of about a hundred
  ideas, which flatters them. Together with the ply limit of the singular
  extensions they gave +8.0 (95% interval 0.0 to +15.9) in 2,400 games at 20,000
  nodes a move against the engine without the six.
  At 100,000 nodes a move the five below gave +4.6 (-11.8 to +21.1) in 300 games.
- Reverse futility pruning leaves out a node that the table knows as a PV node.
  The mark (`was_pv`) is kept when the main search stores the position again from
  another node type; the stores of ProbCut, quiescence search and tablebase
  results clear it.
- Late moves are reduced one ply less where the correction histories move the
  evaluation by more than `LMRCorrectionMargin`: the network is known to be wrong
  about positions like this one.
- Once a move has raised alpha in a PV node below the root, the moves after it are
  searched one ply shallower (`settled` in `negamax`, depths 3 to 11). They have a good move to beat now,
  and most of them do not. If one does, the node is still stored with its full
  depth, 6% of the exact entries of PV nodes in `bench`. Storing one ply less
  there is untested.
- A node where no move reaches alpha raises the histories of the quiet move that
  led to it, by the bonus the node's own best move would have had
  (`credit_unanswered_move`). Without this rule a move learns from what follows it
  only through the evaluation swing.
- Quiet moves have one more history, by the pawn structure (512 slots by the pawn
  key), the piece and its target: where a piece belongs depends on the pawns. It
  counts in the move order like the main history. It is not part of the
  reductions.

## Move picking

`movepick.zig` hands the moves of a node to the search one at a time. Most nodes are cut off after
one or two moves, so nothing is computed before the search asks for a move that depends on it.

### The list

- Move generation fills a `MoveList`: 256 moves inline and a length, no
  allocator. A legal position has at most 218 moves, but a set-up position
  can have more (`knQQQQQQ/pp5Q/Q6Q/Q6Q/Q6Q/Q6Q/Q6Q/KQQQQQQQ w - - 0 1` has
  259), so `append` drops what does not fit: such a position is searched on
  its first 256 moves.
- The search declares its lists `undefined` and sets the length to 0. The
  initializer `.{}` compiles to a clearing of all 520 bytes, although the
  moves have no default value, and a node has up to four lists.

### The order

- The hash move first, if the position has it. After it the move with the greatest score, and of
  equal ones the first in the list:
  - a capture `MVV-LVA * 32 + capture history`, plus 1,000,000 if its exchange passes SEE at
    `-MovepickSEEMargin`; an en passant capture always gets the 1,000,000 and is never put through
    SEE;
  - the killers 900,000 and 800,000, the counter move 600,000;
  - any other quiet move (a "plain" one) its history, the one by pawn structure, the weighted
    continuation histories, and `SafeCheckBonus` if it is a safe direct check.

  A queen promotion adds 1,000,000 and a knight promotion 650,000 to whichever of these applies.
- The pick changes places with the move in the slot of its pick number. The moves not yet picked are
  therefore always the rest of the list, which is what the early exits below look at.
- A capture that scores at least 1,000,000 - 32768 is a winning one for the search: late move
  reductions and the quiescence search ask for that. `movepick.zig` does not compile if a capture
  that wins its exchange can score less, or one that loses it as much.

### What is computed when

- The first pick looks for the hash move in the list and returns it. No move has a score yet. In
  an earlier `bench` run (8,196,737 nodes) 512,149 of 3,328,581 lists begin with the hash move, and 356,027 of them
  never ask for a second one.
- The second pick, or the first without a hash move, scores the captures, the promotions, the
  killers and the counter move. A block of moves is compared with the favourites of the node and
  with the capture and promotion bits at once, and only the moves that stand out are visited. The
  plain quiet moves get `UNSCORED`, less than any score.
- An exchange is evaluated when the capture is the best move left. It is scored as if it won. If it
  loses, it falls by 1,000,000 and the best move is looked for again. A capture that is never the
  best one left costs no exchange evaluation.
- The plain quiet moves are scored when the best move left is below the counter move: then a quiet
  move or a losing capture is due. The build fails if a plain quiet move could score more than the
  counter move. Of the 1,405,356 lists that hold plain quiet moves when they are scored, 797,916 get
  there.
- Scores are thus read late: those of the captures after the search of the hash move, those of the
  quiet moves after the search of the captures and the killers. The order knows what those subtrees
  taught the histories. The squares threatened at the node are kept in the picker, because move
  generation in the child overwrites those of the position.
- A score and the slot of its move share one 32-bit integer, the score above the slot counted from
  the end. The best move is then the maximum of a list of integers, which takes one vector
  instruction for every four moves (eight with AVX2, sixteen with AVX-512), and of equal scores the
  first slot wins without a further rule.
- The keys are not read back at once with a wider load than they were written with. A processor can
  hand a store that is still under way only to a load it covers, and any other load waits until the
  store has reached the cache. So the scoring loops return the greatest key they wrote, and the list is not
  searched again at once; the picker's context (`SearchContext.set`) is filled in place, not returned
  and copied; and two moves change places as whole moves (`std.mem.swap` does it byte by byte).
  Two such loads are left: the one after a capture has been found to lose an exchange and got its new
  key, and the search for the hash move in a list just generated.
- In quiescence search the picker is given the stricter of `MovepickSEEMargin` and `QSSEEMargin`.
  A capture outside check that fails `QSSEEMargin` is not searched there, so one evaluation decides
  both. It used to be two, 1.2M of 8.7M evaluations. The hash move and an en passant capture are the
  two that the picker passes without evaluation.

### Leaving the loop early

- In `negamax`, once late move, history or futility pruning has set `skip_quiet`, a quiet move that
  is no killer, no promotion and no direct check (`LateQuiets.skips`) is skipped after the
  excluded-move test and the count of quiet moves, and that count is not read after the loop. If
  every unpicked move is of that kind, the remaining iterations can only skip; no search runs between
  them, so the killers they would compare against are the ones the check used, and the loop ends.
- In `quiescence_search` outside check, a capture scored below the winning-capture floor is skipped.
  Picks come in non-increasing score, so once one capture is below the floor every unpicked capture
  is too, and if only captures are left the loop ends.

`src/tests/movepick.zig` runs the picker over random lists with heavy ties, for blocks of 4, 8 and 16
on any host, and checks that the hash move comes first, that the true scores never rise, that
every move comes once, and that no score and no exchange is asked for twice or before it is needed.
The early exits are checked by running each loop's skip rule with and without the exit over the same
lists, and the predicates (`is_prunable_quiet`, `LateQuiets`, `only_captures`) on every kind of move.

### Measurements

On an Arm Neoverse N1, user CPU time per node at 200,000 nodes a position, 394 positions of games
compared one by one (the trees differ, hence the wide errors):

| Against the picker that scored every move at once | Nodes per second |
|---|---|
| hash move first, late scores, one key per move | +6.8% (standard error 1.8) |
| and one exchange margin and one set of entry checks in quiescence search | +8.7% (1.8) |

Not waiting for stores is +1.0% (0.2) more, with the same tree.

At equal nodes the late scores of the quiet moves are worth +1.9 Elo (standard error 3.6, 2,240 games
at 40,000 nodes a move), so they cost no strength.

Trees to depth 11 over 400 positions of games are 2.4% smaller (standard error 2.4) with the late
scores and the new order of equal moves, those of 200 endings to depth 13 2.1% larger (4.0).

Older findings that still hold:

- The fixed-capacity list instead of an allocator-backed one: +2.4% nodes per second on a Zen 4
  server CPU.
- The scorer reads the ply, the killers, the previous moves and the base of each continuation table
  once per node (`SearchContext.set`). The compiler cannot prove that storing a score leaves the
  searcher untouched and read them again for every move: 3.2% more instructions in `bench`.
- Counting the unpicked captures and promotions instead of rescanning the unpicked moves at a skipped
  move: two counters kept up to date for every scored and every picked move execute more than those
  rescans.
- Generating moves through a local length that is stored into the list once: no difference.

No difference on top of the present picker, and left out (standard errors 0.1% to 0.4%):

- fetching the history rows of the node before its moves are generated (-0.1%);
- an all-zero table in place of a missing previous move, which saves three tests per quiet move
  (-0.4%);
- marking 20 rare paths of `negamax` and the quiescence search as unlikely (+0.3%);
- scoring the remaining quiet moves again before every pick, at depth 2, 4 or 6 and above: trees of
  -0.8%, +2.3% and +1.1% (2.2).

## Testing many changes at once

- A match of 2,000 games at a fixed number of nodes tells changes of about 9
  Elo apart (95%), and most search changes are worth less. One match for each
  of them spends all its games on one question.
- Instead one build has every change behind a switch. For each opening, one
  copy of the engine gets a random half of the switches and the other copy
  exactly the other half, and they play it with both colours. Every switch is
  then set differently in every game, so every game informs every change, and
  a least-squares fit of the results gives each effect with the precision
  that a match of its own with all the games would have had. The number of
  changes costs nothing.
- What it measures is the effect of a change averaged over the settings of
  the others, in an engine that has a random half of all changes, good and
  bad. That is not the engine the change will be added to, so the sum has to
  be played against the engine as it was. It held for the first three changes
  taken from the experiment: their estimates add up to 42 Elo, and 1,200
  games of the three together gave +36 (95% interval +25 to +47). It did not
  hold for the next step, four further changes and 25 numbers that each
  looked good: together they gave -1 (-11 to +10) on top of the three.
- So the next round asked about groups of those changes, on top of the three.
  Three of 15 groups had gained (no extension of checks, a smaller
  `RFPImprovingDeduction`, evaluation swings that count more), two had lost
  about as much (reductions, singular extensions with internal iterative
  reduction). The three alone gave +17.0 (+9.4 to +24.5) in 2,400 games.
- What is chosen at 20,000 nodes a move need not hold in longer searches. The
  score of a static fail high, late move pruning in PV nodes, quiescence search
  on the table score, the three groups above and the evaluation scale add up to
  about 58 Elo at 20,000 nodes. At 100,000 nodes they gave +36.3 together (+22.6
  to +50.1, 500 games): they hold, for less.
- 2,230 games at 20,000 nodes a move gave 48 effects with a standard error of
  4.2 Elo each. 8,000 nodes had been too few: the engine reaches depth 7 with
  them, where singular extensions hardly start.

## Compile-time and run-time parameters of the search

`negamax` is compiled once per value of its compile-time parameters. The side to move, the
evaluation mode and the node type (root, PV, non-PV) stay compile-time: the board code is
specialised by color, and the node type removes whole blocks (root reporting, PV bookkeeping,
pruning). Whether the node follows a null move or is a singular verification
(`is_null_or_singular`) and whether it is an expected cut node (`cutnode`) are run-time values:
they only feed conditions, and as compile-time parameters they doubled the function twice over
for the non-PV nodes, 24 copies of about 8 KiB each instead of 12. The move picker takes the first
of them as `without_continuation_history`, which is all it uses it for.

Single thread, nine alternating rounds, node counts identical: a Zen 4 server CPU `bench` +1.2%,
3 s searches +1.0%; a Zen 5 server CPU +1.1% and +0.5%. Making the node type a run-time value as
well (four copies) lost 0.8% on the Zen 5 server CPU and was left out.

## Sources

- Internal iterative reduction follows the discussion at
  http://talkchess.com/forum3/viewtopic.php?f=7&t=74769.
- The exchange evaluation against a threshold (`see_threshold`), with its treatment of pinned
  attackers, follows Weiss (https://github.com/TerjeKir/weiss).
- Scaling the final evaluation by the fifty-move counter is an idea from Clover.
- The `bench` positions come from Stormphrax, which took them from Alexandria, which took them
  from Bit-Genie.
