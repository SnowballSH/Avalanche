# Strength limiting

`Skill Level` (0–20) and `UCI_LimitStrength` + `UCI_Elo` weaken play. Level 20
(the default) is full strength and takes exactly the normal search path. With
`UCI_LimitStrength` enabled, `UCI_Elo` overrides `Skill Level`.

## Model (`src/engine/strength.zig`)

For a level `L` below 20, possibly fractional, the engine makes three adjustments.

1. **Depth.** Iterative deepening stops at a target of `1 + floor(L)` plies.
   Extensions and quiescence can search deeper.
2. **Candidates.** The engine searches `max(MultiPV, 2 + floor((20 - L) / 3))`
   lines, capped by the number of eligible root moves. It reports only the
   requested `MultiPV` lines.
3. **Choice.** The engine clamps each score to ±2000 and samples a line with
   weight `exp(-(best - score) / T)`. The temperature `T = 2 + 0.6 * (20 - L)^2`
   uses internal score units. A move trailing by `T` has about 37% of the best
   move's weight.

At level 19, `T = 2.6`, so even a small gap favours the best move. At level 0,
`T = 242`, so several moves with similar scores have nearly equal chances.
The engine looks for a ponder reply on the chosen line, with the usual
[transposition-table fallback](UCI.md#search-integration).

## Elo mapping

`UCI_Elo` in `[1320, 3000]` maps linearly onto levels `[0, 20]`, so the
maximum (and default) Elo is full strength even when `UCI_LimitStrength` is
on. The mapping is **not calibrated** against a rating list. Treat Elo as a
strength setting. Calibration would require matches against rated engines at a
fixed time control and fitting a curve to the results. The constants at the
top of `strength.zig` define the bounds and sampling parameters.
