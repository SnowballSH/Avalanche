# NNUE

Avalanche selects one network architecture at build time. The embedded file determines
the output head, accumulator width and relation features. Set the king bucket count
separately with `-Dbuckets` (default 16).

| Head | Network | Example build flag |
|---|---|---|
| single | `(768x16hm -> 1024)x2 -> SCReLU -> 1x8` | `-Dnet=nets/dianguang-1.nnue` |
| multi (default build) | `(768x16hm + threats + pawn pairs -> 512)x2 -> pairwise CReLU -> L1(512 -> 16) -> [CReLU, CReLU²] -> L2(32 -> 32) CReLU -> L3(32 -> 1)`, L1 to L3 x8 | `-Dnet=nets/huoshi-e400.nnue` |

`-Dhead` defaults to `auto`: the head of the `-Dnet` file, recognised by its header. So
`zig build -Dnet=multi.nnue` and `make EVALFILE=multi.nnue` build a multi-layer engine with no other
flag, and the default build (`nets/huoshi-e400.nnue`) is multi-layer. An explicit `-Dhead` that
contradicts the file is a compile error.

Huoshi-E400 is the reordered network from [OpenBench #89](https://openbench.snowballsh.com/test/89/)
(`F4D19331`). Its v3 header stores width 512 at byte 20 and relation mask 3 at byte 60.
After the aligned multi-layer head come 59,808 threat rows and 4,560 pawn-pair rows,
each with 512 signed bytes. Each perspective adds its relation sum before pairwise
activation. A change of king half rebuilds the relation sums. Otherwise the engine
updates only affected attacks, defences and pawn pairs from the parent.
Pawn pairs include both colours and only pawns on the same or neighbouring files.
The table reserves all 4,560 unordered pairs of the 96 colour-square combinations
on ranks two through seven.

A position that was in check, or whose evaluation came from the evaluation cache, has no
sums yet. The first evaluation below it computes them (`NNUE.relate`), and every later leaf
starts from there. When each leaf started at the nearest evaluated ancestor instead, a fifth
of the updates crossed seven or more plies, and the bench needed 62.2 million row additions
and subtractions instead of 34.6 million.

The engine computes a threat row index by adding three table entries
([`relations.zig`](../src/engine/nnue/relations.zig)). A direct lookup indexed by attacker,
source square, victim and target square would require 2 MiB.

A Huoshi-E400 relation row contains 512 signed bytes, or eight 64-byte cache lines.
The engine prefetches affected rows for both perspectives into the second-level cache.
Prefetching into the first level was 3.6% slower on a Neoverse N1.

The width of the summing loop (`BLOCK`) has to stay a power of two. With 192 lanes LLVM takes the
vectors apart and the whole engine is 79% slower on the N1; with 384 lanes for Zen 4 the loop grows from 360
to 8,885 lines of assembly.

The 1024-wide v2 file layout below describes Dianguang-5.
Build it with `zig build --release=fast -Dnet=nets/dianguang-5-reordered.nnue`. Switching between
these architectures requires a rebuild because the embedded header fixes the layout.

### Loading a different network

`setoption name EvalFile value <path>` can replace the weights only within the
architecture selected at build time. If loading fails, the current network stays active.
The default Huoshi-E400 binary gives these results for the bundled files.

| File under `nets/` | Result | Reason |
|---|---|---|
| `huoshi-e400.nnue` | Accepted | Same v3 header and layout |
| `dianguang-5-reordered.nnue` | `UnsupportedHeader` | v2, width 1024, no relation rows |
| `dianguang-1.nnue` | `NotANetwork` | Headerless file with a size the 512-wide build does not recognize |

A multi-layer build considers a headerless file to be `WrongArchitecture` only if
its length matches the single-layer layout **at the build's width and bucket count**.
A single-layer build rejects the multi-layer magic with `WrongArchitecture`.
A supported header with the wrong payload length gives `WrongSize`. Files larger
than both layouts for the build can fail earlier with `StreamTooLong`.

Code: `src/engine/nnue.zig` (accumulators), `src/engine/nnue/eval_cache.zig`,
`src/engine/nnue/arch.zig` (what the accumulators and both heads share),
`src/engine/nnue/compact_rows.zig` (the feature weights as the updates read them),
`src/engine/nnue/head_single.zig`, `src/engine/nnue/head_multi.zig`, `src/engine/weights.zig`
(file layouts, loading), `src/engine/nnue/parity.zig` (the float forward pass, random networks and
the `nnue-` commands, see "Parity"), `training/src/main.rs` and `training/src/multilayer.rs`
(trainer).

## Shared by both heads

- **Inputs.** 768 piece-square features per king bucket, 16 king buckets with horizontal mirroring
  (bullet's `ChessBucketsMirrored`, layout `BUCKET_LAYOUT_16`). For a perspective, with squares
  flipped vertically for black, the king on `k` and `m = 7` if the king is on files e to h, else 0:
  `feature = 768 * bucket[k] + 384 * [piece is the opponent's] + 64 * piece_type + (square ^ m)`.
  `-Dbuckets=1` builds an engine for a network without king buckets (bullet's `Chess768`): one
  bucket and no mirroring, so `bucket[k]` and `m` are always 0. The default is `-Dbuckets=16`.
- **Accumulator.** Per perspective, `acc[i] = l0b[i] + sum over active features f of l0w[f][i]`,
  i16, `i < HIDDEN_SIZE` (512 for Huoshi-E400). Quantised by `QA = 255`: 255 is 1.0. The engine keeps every accumulator
  aligned to 64 bytes, and a head receives it through a pointer type that carries the alignment
  (`arch.AccumulatorPtr`), so the heads' vector loads are aligned loads at every vector width.
- **Output bucket.** `b = min((piece_count - 2) / 4, 7)` (`arch.output_bucket`).
- **Perspectives.** `own` is the accumulator of the side to move, `opp` the other one. The result
  is in centipawns for the side to move. `SCALE = 400`.

**Accumulator updates** (`src/engine/nnue.zig`). A move opens the next frame of a stack and
records in it the features that appeared and disappeared (one of each for a quiet move or a
promotion, a second removal for a capture, en passant and capturing promotions included, two of
each for castling; no legal move changes more) and whether its king left its bucket or crossed
the mirror line. The frame's accumulators are computed at once, or later when an evaluation
needs them ("Lazy updates" below), each perspective in one pass: the values of the frame below
plus the rows of the features that appeared, minus those that disappeared. When a king moves to
another bucket or crosses the mirror line, every feature of that king's perspective changes. That
perspective is then not updated at all: it is rebuilt from the "Finny table", a cache with one
accumulator per perspective, mirror side and bucket and the piece sets it was computed for. The
rebuild adds and removes only the rows by which the position differs from the cached one, and
writes the result to the cache and to the frame in the same pass. Updates and rebuilds add and
subtract with wrapping arithmetic: only the finished accumulator has to fit an i16, not every
partial sum, so the order of the rows is irrelevant.

The frames, move records, relation cache and evaluation cache share one
[allocation per position](MEMORY.md#what-uses-it). A position allocates it once and keeps it through
`reset` and every `set_fen`: the evaluator of the new position takes the block over with an empty
stack whose bottom frame is marked for a rebuild, and the cache keeps its entries, which hold for
any position of the same network.

**Evaluation cache** (`src/engine/nnue/eval_cache.zig`). The network's output is a function of
the pieces and of the side it is computed for, and the search asks for it again and again for the
same position: a quiescence node that fails low without a best move is not stored in the
transposition table, quiescence can evaluate before checking the table for a cutoff, razoring hands a node that
was just evaluated to quiescence, and every re-search and every new iteration walks over the
leaves of the one before. Of the 12.57M network evaluations of a `bench` run, 4.70M (37.4%) were of
a position evaluated earlier in the run. So every `Position` keeps a direct-mapped table of 2^20
outputs, 8 MiB (2^17 and 1 MiB in the wasm build). A helper thread has one such position, the root position of its `Searcher`. The
main thread searches the position it is given (the UCI layer's, or that of `bench` or datagen),
and its `Searcher` owns a root position as well, with a cache it does not use and whose memory is
therefore never touched: a vacant entry is all zeros, like a new block. An entry is 8
bytes: the output in 20 bits and 44 further bits of the Zobrist hash. The largest output any head
can produce is ±207212 (the single-layer head with weights no trained network has, see there),
and the most negative 20-bit value is never an output: outputs are stored relative to it, so that
0 marks an entry that holds nothing. Native builds use the low 20 bits of the key for the slot and the
remaining 44 bits for verification. WebAssembly uses 17 index bits and the next
44 bits for verification, leaving three high bits unused. For independent keys
that map to the same slot, the probability of matching the check is 2⁻⁴⁴. The
side-to-move key is folded into the hash when the output is asked for the side not to move. The
scaling the search applies to the output (`EvalScale`, 860/1024, the fifty-move counter) comes
after the cache, because the counter is not part of the hash. A cache belongs to the network it
was filled with: `weights.generation` changes with every network that becomes active, and a
position whose evaluation is rebuilt under another generation clears its cache and its Finny
table first. The rebuild is the caller's part: whoever makes another network the active one
(`weights.load`, `weights.install`) refreshes the evaluation of every position it keeps
(`Position.refresh_evaluation`) or sets it up again. Until then such a position still holds the
accumulators of the network before.

Hit rate by table size, measured with whole 64-bit keys. These counts, like the other counts over
a `bench` run in this document unless another net is named, were taken while Dianguang-3 was the
default net and `bench` searched 15.5M nodes; `bench.nodes` holds the count of the current default
net.

| Entries | 2^10 | 2^12 | 2^14 | 2^16 | 2^18 | 2^20 | unbounded |
|---|---|---|---|---|---|---|---|
| `bench` (depth 14, 15.5M nodes) | 14.1% | 17.8% | 23.1% | 29.8% | 34.6% | 36.5% | 37.4% |
| the same positions to depth 18 (91.0M nodes) | | | | 22.5% | 27.9% | | |

The table had 2^17 entries until its slot was fetched ahead of the probe. `commit` looks a position
up as soon as the move is played, and on a Neoverse N1, where a table of 1 MiB fills the
second-level cache, 6% of the search was spent waiting for that one load. `prefetch_child` now asks
for the slot together with the transposition-table entry, before the move is played, and the entries
of the correction histories are asked for when a node is entered. With the wait hidden, a larger
table costs nothing and hits more often. Time per node against the build without prefetches, same
trees, six positions searched for 700,000 nodes with a 16 MiB hash:

| Entries | 2^17 | 2^18 | 2^19 | 2^20 |
|---|---|---|---|---|
| slot prefetched | -2.2% | -4.2% | -6.1% | |
| corrections prefetched too | -3.3% | | -8.2% | -9.4% |

The standard errors are 0.2 to 0.4%. The rows were measured against each other and chained; the
last figure is a direct comparison. Not timed on x86-64.

`negamax` asks before it decides whether to prune the move, which gives the fetch the time of the
exchange evaluation: another -1.5% (se 0.25), although some fetches are for moves that are then
pruned. Quiescence also calls `prefetch_child`, but only after the capture filters.
Earlier experiments with prefetching before those filters or before move generation
showed no clear benefit.

**Lazy updates.** `push` (first thing in `play_move`) opens a frame, `record` notes the piece changes
in it, and `commit` closes it; for a king move it compares the bucket and
mirror side of the king's old and new square and marks that perspective for a rebuild if they
differ. `commit` then looks the new position up in the evaluation cache. If its evaluation is
there, the frame is left as a record: nothing is computed, and nothing will be unless a
descendant needs it. The same goes for a move that gives check: the search does not evaluate a
position in check, so such a position is never in the cache either, and its accumulators used to
be computed on every visit. Otherwise the frame's accumulators are computed at once.

Bringing a perspective of the current frame up to date walks down the stack to the nearest frame
that holds this perspective and applies the recorded changes frame by frame on the way back up,
so the frames in between are computed as well and the next evaluation in that subtree starts from
them. If the walk meets a frame marked for a rebuild first, the perspective is rebuilt for the
current position from the Finny table instead: the frames in between have nothing to continue
from, and the pieces of an earlier frame are no longer known. The frame just below is then computed
from the current one by taking its move back. Without that every sibling of the position was
rebuilt again: 1.01M of the 1.74M rebuilds of a `bench` run were for a king move further up the
line, and 0.15M are left. They were cheap ones, 2 to 4 rows each, so the gain is small: -0.3% time
per node (se 0.2) on a Neoverse N1. The bottom frame always holds its
accumulators or is marked for a rebuild, which ends the walk. A piece changed outside a move
(`add_piece` on a position being set up) marks the current frame for a rebuild of both
perspectives. When the stack is full, the current frame is computed and moved to the bottom. An
evaluation that misses the cache does the same walk, which is where the frames skipped at `commit`
are computed when a position below them needs them.

Why `commit` computes eagerly on a miss, and does not wait for the evaluation: the rows of an
update can come from distant parts of the weight table, and in `play_move` that memory traffic overlaps the
transposition-table probe of the new node, which is fetched at the same time. Deferred to the
evaluation, the same work runs after the probe and on the critical path of the head. And without
the cache there is little to skip: 13.10M of the 13.84M frames of a `bench` run (95%) are
evaluated or lie below an evaluated one. A Zen 4 server CPU (512-bit build), single thread,
alternating runs, against the eager updates this replaced; `bench`, and four positions searched
for 3 s with a 256 MiB hash:

| Variant | `bench` | 3 s searches |
|---|---|---|
| deferred to the evaluation, no cache | -4.9% | -5.6% |
| eager as before, with the cache (2^16 entries of 16 bytes) | +0.6% | -1.2% |
| deferred to the evaluation, with that cache (a Zen 5 server CPU) | +2.8% | -2.6% |
| eager on a cache miss, with that cache | +4.7% | +0.3% |
| eager on a cache miss, 2^16 entries of 8 bytes | +5.1% | +1.7% |
| eager on a cache miss, 2^17 entries of 8 bytes (the configuration measured here) | +5.3% | +1.1% |

A frame holds two perspectives. Per frame, 2.0 were computed before; now 1.40 are in `bench`, and
1.53 at depth 18 with 2^16 entries (1.42 with 2^18). The cache alone gains little on this machine,
where the head takes 117 ns and a probe of a table that does not stay in the second-level cache
is not free; what pays is that a hit also makes the accumulators unnecessary. The gain is smaller
in the long searches because the hit rate is lower and because a node there waits for its
transposition-table entry to come from memory whatever else it does. A move with several piece
changes (castling, en passant, promotion) is one pass per perspective where it used to be one per
change; such moves are 0.7% of the frames.

These measurements are older than the prefetch of the slot and the table of 2^20 entries. On the Zen 5
server CPU the prefetch alone had shown nothing with 2^17 entries (`bench` +0.5%, the 3 s searches
-0.3%). Tried and left out: 16-byte entries with the whole key (the fourth row of
the table against the fifth: the smaller table stays in the caches better). The measurements were
taken with 24 output bits and 40 hash bits in an entry.

**Compact feature rows.** Native builds try to encode the piece-square table a second
way when installing a network. Each row stores `HIDDEN_SIZE` weights clamped to `i8`,
a four-byte count and space for 47 corrections. Each correction stores the column and
the difference from the original `i16` weight. Adding the widened bytes and then applying
the corrections reproduces the wide sum exactly. Relation weights are already `i8` and
do not need this representation.

| Network | Wide row | Compact row including reserved space | Compact table | Most corrections in a row |
|---|---:|---:|---:|---:|
| Huoshi-E400 | 1,024 B | 704 B | 8.25 MiB | 0 |
| Dianguang-5 | 2,048 B | 1,216 B | 14.25 MiB | 31 |

A rebuild writes its result to two places, the Finny table and the current frame. The corrections
are applied to the table's copy and each result is stored in both, instead of running the list once
for each. The rebuild also turns its row numbers into pointers before the loop over the lanes, which
otherwise multiplies every row number by the size of a row again for each group of lanes.

A row holds at most `MAX_CORRECTIONS` (47) corrections. If a network has a row that needs more,
the second table is freed, `weights.compact` stays null and the updates read the `i16` rows of the
file as before; the wasm build always does, to save the memory. The engine does not say so in a
search; `nnue-speed`, `nnue-parity` and `scripts/install_net.sh` do. Dianguang-1, the single-layer
network, has a row with 85 and always takes the `i16` rows.

On a two-core Neoverse N1 the time per node falls by 10.3% (11.5% more nodes per second), measured on
the same nodes: 181 positions from fast games to depth 12, both binaries at once, one per core, and
again with the cores exchanged. A binary against itself differs by 1.2% in that test. `bench`, two
rounds of the same kind, had shown +11.8% and +16.0%. The x86-64 paths have been compiled, not timed.

**Refresh loop.** A rebuild applies 6.8 rows on average (`bench`, 11 updates to one rebuild), and they are
the rows of a king bucket that is seldom visited: a row took more than twice as long as in an update. A
row is too short for the hardware prefetcher to be of much help, so the loop fetches every row
`LINES_AHEAD` cache lines ahead of the sums. On a Neoverse N1 a rebuild takes 20% less time with it, a node of the search 1.6%.
The x86-64 build has been compiled, not timed.
Fetching whole rows at once gains nothing. The same in an update, whose rows are in the caches more
often, takes 3% off the updates and nothing measurable off the search. Keeping several accumulators for each king bucket and starting from the
nearest was counted and not written: two save 0.8 of the 6.8 rows, four save 1.4.

The rebuild sums the removed rows with additions and subtracts that sum once,
instead of subtracting row by row. With Zig 0.17.0 (LLVM 22) and an Apple CPU model, a loop of
unknown length that subtracts into a vector is unrolled into four partial sums that are then
combined with the wrong sign, so the row-by-row form gives wrong accumulators in `fast` builds
(`safe`, `small`, generic AArch64 and x86-64 builds are not affected). A loop of additions is
compiled correctly. `zig build test -Doptimize=fast` covers it: the tests named "refresh" and
"smp root" fail on an Apple CPU if the subtraction loop comes back, and the one named "random
games" compares both accumulators with a scalar rebuild after every move of a few thousand random
ones, castling, en passant, promotions and take-backs included. The one named "rebuild from the
cache of an unrelated position" sets up positions whose kings stay on e1 and e8, so every rebuild
starts from the cache entry of the position before it, with up to 30 rows to remove and to add.

**Reinterpreting arrays.** Zig 0.17.0 defines `@bitCast` on the logical bits of a value. Between
two vectors or two integers that is still a free reinterpretation, but a cast between an array
(or an array of vectors) and a type of another element width is compiled as a bit-by-bit
conversion through one wide integer: it made the multi-layer head about 80 times slower on
AVX-512. The heads therefore use `@bitCast` only between vectors and integers, and
`arch.reinterpret`, a load through a pointer cast, wherever an array is involved. All supported
targets are little-endian, where the two agree.

All integers in a file are little-endian. bullet pads a file with the bytes `bullet...` to a
multiple of 64 bytes; the engine ignores the padding.

## Single-layer head

```
s   = sum over i < 1024 of clamp(own[i], 0, 255)² * w[b][i] + clamp(opp[i], 0, 255)² * w[b][1024 + i]
out = trunc((trunc(s / 255) + bias[b]) * 400 / (255 * 64))
```

`trunc` is division rounding toward zero. `QB = 64`.

| Offset | Section | Type | Count | Quantisation |
|---|---|---|---|---|
| 0 | `l0w[feature][i]` | i16 | 12288 x 1024 | 255 |
| 25165824 | `l0b[i]` | i16 | 1024 | 255 |
| 25167872 | `w[bucket][j]`, own then opp | i16 | 8 x 2048 | 64 |
| 25200640 | `bias[bucket]` | i16 | 8 | 255 * 64 |
| 25200656 | padding | | 48 bytes | |

Total 25200704 bytes, no header. Invariant the loader checks: every output weight is in
[-128, 127]. The SIMD path multiplies `activation * weight` in i16, and 255 * 127 is the largest
product that fits. It then multiplies by the activation again and adds neighbours into i32 with
`pmaddwd` on x86 and `i32x4.dot_i16x8_s` on wasm simd128, the instruction of the multi-layer
head's `pairs` L2, selected for both heads by `arch.pair_products_intrinsic`. Other targets and
Debug builds compile the same sum from `@Vector` code.

`s` is kept in an i32 and added with wrapping arithmetic. For a trained network it is far inside
the i32, and a sum that fits is exact in whatever order the vector lanes are added. The weight
range does not bound it for every file, though: when the positive weights of a bucket add up to
more than 33025, activations of 255 on exactly those inputs take `s` past 2³¹, and likewise for
the negative weights. The loader does not check that total, because the limit would sit too close
to real networks, which never saturate all of those activations at once: the positive weights of
a bucket add up to as much as 20366 in `nets/dianguang-1.nnue`. So the
evaluation is total instead. `s` wraps, which gives a meaningless but defined number, the same on
every target and in every build mode, and the last step is computed in i64, because
`(trunc(s / 255) + bias) * 400` leaves an i32 long before `s` does. Whatever a file holds, the
output is within ±207212.

## Multi-layer head

### Constants

| Name | Value | Meaning |
|---|---|---|
| `QA` | 255 | accumulator 1.0 |
| `FT_SHIFT` | 9 | pairwise product shift |
| pairwise 1.0 | 255² / 2⁹ = 127.002 | integer value of a pairwise product of 1.0 |
| `ACT_BITS` | 13 | fixed point of the L1 output and of every later activation: 8192 is 1.0 |
| `L1_WEIGHT_SCALE` | 2²² / 255² = 64.5029 | an L1 weight is stored as `round(w * 64.5029 * 2^e)` |
| `e`, the L1 shift | 0..7, per network, in the header | extra fixed-point bits of the L1 weights, bias and sum |
| `WEIGHT_BITS` | 10 | fixed point of L2 and L3 weights: 1024 is 1.0 |
| `SUM_BITS` | 23 | fixed point of L2 and L3 biases and sums |
| `SCALE` | 400 | centipawns per unit of output |

`L1_WEIGHT_SCALE` is chosen so that, at `e = 0`, `stored weight * stored activation = w * a * 2¹³`
exactly: `64.5029 * 127.002 = 8192`. The L1 sum is then a plain Q13 number.

**The L1 shift.** An i8 at scale 64.5 covers weights up to ±1.97, but the L1 weights of a trained
net are much smaller: the first net trained on a GPU had a largest `|l1w|` of 0.2166, 14 of 127
levels, and the rounding of those weights alone cost 23 cp on average against the trainer. So the
scale is per network. The trainer saves with the largest `e` in 0..7 at which every stored L1
weight still fits an i8 (`round(max|w| * 64.5029 * 2^e) <= 127`), which puts the largest weight at
64..127 levels; it stores `e` in the header and the L1 bias at the same scale. The L1 sum is then a
Q(13 + e) number, and the engine rounds it back to Q13 with one shift on 16 values. Everything
after that is the same for every network.

`e` stops at 7: a net that would take more has no L1 weight above 0.0154, which is not a net worth
storing better, and the cap keeps the bias range wide (see Invariants). L2 and L3 need no such
thing. Their weights are i32 at Q10, so a weight is rounded by at most 2⁻¹¹ whatever its size, and
there are only 32 inputs per sum, against 1024 for L1: the same GPU net used 1068 and 857 of 2047
levels there, and the float comparison with the engine's pairwise products, which contains all of
the L2 and L3 arithmetic, was within 0.54 cp.

### Integer formula

Let `H` be the accumulator width and `P = H / 2`. Huoshi-E400 uses `H = 512` and
`P = 256`. For each perspective, add the enabled relation sums to the piece-square
accumulator before computing the pairwise products.

`>>` is an arithmetic shift (rounds toward minus infinity), so `(x + 2^(n-1)) >> n` rounds to
nearest, halves up. Everything is i32 except the last line.

```
1. Pairwise, H values in 0..127, own first:
     p[i]     = (clamp(own[i], 0, 255) * clamp(own[i + P], 0, 255) + 256) >> 9     i < P
     p[P + i] = (clamp(opp[i], 0, 255) * clamp(opp[i + P], 0, 255) + 256) >> 9

2. L1, for j < 16, with the network's shift e:
     s[j]  = l1b[b][j] + sum over i < H of p[i] * l1w[b][i / 4][j][i % 4]
     z1[j] = (s[j] + ((1 << e) >> 1)) >> e                  (z1 = s when e = 0)

3. Dual activation, 32 values in 0..8192:
     c[j]      = clamp(z1[j], 0, 8192)
     h[j]      = c[j]
     h[16 + j] = (c[j] * c[j] + 4096) >> 13

4. L2, for o < 32:
     z2[o] = l2b[b][o] + sum over k < 32 of h[k] * l2w[b][k][o]
     a[o]  = clamp((z2[o] + 512) >> 10, 0, 8192)

5. L3:
     z3 = l3b[b] + sum over o < 32 of a[o] * l3w[b][o]

6. Centipawns, in i64:
     out = (z3 * 400 + 2^22) >> 23
```

Float meaning, which is the trainer's forward pass: with `x = acc / 255`,
`p = crelu(x[i]) * crelu(x[i + P])`, `z1 = W1 p + b1`, `h = [crelu(z1), crelu(z1)²]`,
`a = crelu(W2 h + b2)`, `out = 400 * (W3 a + b3)`, where `crelu(v) = clamp(v, 0, 1)`.

Why 0..127 for the pairwise activations and not 0..255:

- NEON `sdot` is signed x signed, so activations up to 127 run on every ARMv8.2 core; 0..255 would
  need `usdot` (the i8mm extension, absent on Apple M1).
- x86 `pmaddubsw` adds two u8 x i8 products with signed saturation. With activations up to 127 the
  largest sum is `2 * 127 * 128 = 32512 < 32767`, so it cannot saturate. That is what makes the x86
  path equal to the scalar one for every i8 weight, with no extra clipping rule.

The cost is one bit of activation resolution. The `+ 256` makes the product round to nearest
instead of down (`(255 * 255 + 256) >> 9` is still 127), which removes a bias of half a step on
each of the H inputs.

Sparse L1: the engine skips every block of four inputs `p[4n .. 4n + 3]` that is all zero. That
changes nothing in the sum, only its cost. The weights of one block are 64 adjacent bytes.

### File layout

The offsets below are in bytes. Both examples have 16 king buckets. The head ends on
a 64-byte boundary. Version 3 appends one signed byte per column of each relation row.

#### Huoshi-E400 (v3, default)

| Offset | Section | Bytes |
|---:|---|---:|
| 0 | Header | 64 |
| 64 | Piece-square weights | 12,582,912 |
| 12,582,976 | Feature biases | 1,024 |
| 12,584,000 | L1 weights | 65,536 |
| 12,649,536 | L1 biases | 512 |
| 12,650,048 | L2 weights | 32,768 |
| 12,682,816 | L2 biases | 1,024 |
| 12,683,840 | L3 weights | 1,024 |
| 12,684,864 | L3 biases | 32 |
| 12,684,896 | Padding | 32 |
| 12,684,928 | 59,808 threat rows | 30,621,696 |
| 43,306,624 | 4,560 pawn-pair rows | 2,334,720 |

Total size is 45,641,344 bytes. Compared with the v2 example below, the header fields
at offsets 8, 20 and 60 are version 3, width 512 and relation mask 3. Mask bit 0 enables
pawn pairs and bit 1 enables threats. The shipped file has L1 shift 0 at offset 56.
The L1 weights have 128 blocks per bucket. The numeric formats follow the table below.

#### Dianguang-5 (v2)

| Offset | Section | Type | Count | Stored as |
|---|---|---|---|---|
| 0 | header | bytes | 64 | below |
| 64 | `l0w[feature][i]` | i16 | 12288 x 1024 | `round(w * 255)` |
| 25165888 | `l0b[i]` | i16 | 1024 | `round(b * 255)` |
| 25167936 | `l1w[bucket][block][j][k]`, input `4 * block + k` | i8 | 8 x 256 x 16 x 4 | `round(w * 64.5029 * 2^e)` |
| 25299008 | `l1b[bucket][j]` | i32 | 8 x 16 | `round(b * 2^(13 + e))`, Q(13 + e) |
| 25299520 | `l2w[bucket][k][o]`, input `k`, output `o` | i32 | 8 x 32 x 32 | `round(w * 2¹⁰)` |
| 25332288 | `l2b[bucket][o]` | i32 | 8 x 32 | `round(b * 2²³)` |
| 25333312 | `l3w[bucket][o]` | i32 | 8 x 32 | `round(w * 2¹⁰)` |
| 25334336 | `l3b[bucket]` | i32 | 8 | `round(b * 2²³)` |
| 25334368 | padding | | 32 bytes | |

Total 25334400 bytes. The feature transformer is the single-layer one, moved by the 64-byte header.
L2 inputs `k < 16` are the CReLU values, `k >= 16` their squares.

The v2 header begins with the eight bytes `AVALNNUE`, followed by fourteen little-endian `u32` fields.

| Field | Value |
|---|---|
| format version | 2 |
| head | 1 (multi) |
| king input buckets | 16 |
| accumulator width | 1024 |
| output buckets | 8 |
| L1 outputs | 16 |
| L2 outputs | 32 |
| `QA` | 255 |
| `FT_SHIFT` | 9 |
| `ACT_BITS` | 13 |
| `WEIGHT_BITS` | 10 |
| `SCALE` | 400 |
| L1 shift `e` | 0..7, chosen by the trainer for this network |
| reserved | 0 |

`HeaderField` in `src/engine/weights.zig` is this table: the engine writes and reads every field
at the offset that follows from the order of its tags.

Version 1 had no L1 shift (it was version 2 with `e = 0` and a reserved field in its place); no
version 1 network was shipped.

The engine compares all 64 bytes, except the L1 shift, with the header of its own architecture,
and requires the shift to be at most 7. Whenever a network becomes the active one, embedded or
loaded with `EvalFile`, the engine derives `head_multi.Prepared` from it: the shift, and the L2
weights in the layout of the L2 path of the build (`wide` reads them from the network).
For validation errors, see [Loading a different network](#loading-a-different-network).

A single-layer file has no header: its first bytes are
feature-transformer weights. Change the format version whenever a formula or a section changes.

### Invariants

The loader refuses a file that breaks one (`WeightOutOfRange`, `BiasOutOfRange`); the trainer
enforces them by clipping, and bullet's quantiser fails the save rather than wrap a value.

| Value | Stored range | Float range | Trainer |
|---|---|---|---|
| `e` | 0..7 | | largest value at which `l1w` fits an i8 |
| `l1w` | any i8 | ±1.9689 / 2^e | AdamW clip ±126.9 / 64.5029 = ±1.9674, so `e = 0` always fits |
| `l2w`, `l3w` | ±2047 | ±1.999 | AdamW clip ±1.98 (stored ±2028) |
| `l1b` | ±2³⁰ | ±2^(17 - e): ±131072 at `e = 0`, ±1024 at `e = 7` | AdamW default clip ±1.98 |
| `l2b`, `l3b` | ±2³⁰ | ±128 | AdamW default clip ±1.98 |
| `l0w`, `l0b` | i16 | | as for the single-layer net: ±0.99 with the factoriser |

Why no i32 sum can overflow:

- L1: the weights are i8 and the activations at most 127 whatever `e` is, so the sum of products
  is below `1024 * 127 * 128 < 2²⁴`. With a bias up to 2³⁰ and the rounding term `2^(e-1) <= 64`,
  `2³⁰ + 2²⁴ + 64 < 2³¹`. `e` only changes what the numbers mean, not how large they get. That is
  why the bound on `e` comes from the bias, not from overflow: at `e = 7` a bias of ±1024 still
  fits, 500 times the trainer's clip.
- L2 and L3: `32 * 8192 * 2047 < 2²⁹`, plus a bias up to 2³⁰, so below 2³¹.
- The square: `8192² + 4096 < 2²⁷`.
- Accumulators cannot overflow i16 for trained weights, as for the single-layer net; that is not
  checked on load.

A unit test evaluates a head with every weight and bias at its limit on accumulators of all 255,
for each combination of signs of the three layers. The eight cases form the largest sum of either
sign in every layer; both paths must return the value the formula gives, and a Debug or safe build
traps on an i32 overflow.

### Inference paths

`head_multi.evaluate_scalar` is the formula above, one loop per stage. `head_multi.evaluate` is what
the engine calls, with vectors; it must return the same number for every input, and the tests
compare the two on random weights and accumulators, stage by stage and end to end.

`evaluate` is three functions: `activate` (step 1), `l1_sums` (step 2 before the shift) and
`finish` (the rest). Vectors are as wide as `std.simd.suggestVectorLength(u8)` says for the target:
512 bits with AVX-512 unless the CPU model prefers 256 (`x86_64_v4` and Intel's server models do),
256 with AVX2, 128 otherwise, and 128 on AArch64 also where SVE makes it suggest more: the AArch64
paths are NEON. The paths are chosen at compile time from the target's features:

| Stage | Path | Target | Instructions |
|---|---|---|---|
| pairwise | `mulhrs` | x86 with SSSE3, AVX2 or AVX-512BW | `pmulhrsw`, `packuswb` |
| | | wasm simd128 | `i16x8.q15mulr_sat_s`, `i8x16.narrow_i16x8_u` |
| | `umull` | AArch64 | `sqxtun`, `umull` |
| | `portable` | anything else, Debug | `@Vector` u16 multiply |
| non-zero blocks | | AVX-512 VBMI2 (512 bits; + VL at 256 bits) | `vptestmd`, `vpcompressb` |
| | | other x86, wasm, Debug | compare to a bit mask, table lookup |
| | | AArch64 | `umaxp`, a multiplication for the mask, table lookup |
| L1 | `dpbusd` | AVX-512 VNNI (512 bits); AVX-512 VNNI + VL or AVX-VNNI (256 bits) | `vpdpbusd` |
| | `maddubs` | x86 with SSSE3, AVX2 or AVX-512BW | `pmaddubsw`, `pmaddwd` |
| | `sdot` | AArch64 with dotprod | `sdot` |
| | `extadd` | wasm simd128 | `i16x8.mul`, `i32x4.extadd_pairwise_i16x8_s` |
| | | AArch64 without dotprod | `smull`, `sadalp` |
| | `portable` | anything else, Debug | widening `@Vector` multiply |
| L2 | `pairs` | x86 (SSE2, AVX2 or AVX-512BW) | `pmaddwd` |
| | | wasm simd128 | `i32x4.dot_i16x8_s` |
| | `split` | AArch64 with dotprod | `sdot` |
| | `long` | AArch64 without dotprod | `smlal` |
| | `wide` | anything else, Debug | `@Vector` i32 multiply |
| dual activation, L3 | | all | `@Vector` i32 |

`Avalanche nnue-speed` prints the paths of the build it is. Every path computes exact integers, so
the result does not depend on the target:

- **Pairwise, `mulhrs`.** `pmulhrsw(x, y)` is `(x * y + 2^14) >> 15`. With `x = clamp(a, 0, 255) << 6`
  that is `(a * b + 256) >> 9`, the formula, in one instruction and without leaving 16 bits. `b` is
  only capped at 255: a negative `b` gives a result of at most 0, and `packuswb`, which narrows two
  vectors of i16 to one of bytes with saturation to 0..255, makes it 0. `packuswb` works within
  128-bit lanes, so a shuffle of 8-byte groups puts its result back in order.
- **Pairwise, `umull`.** `sqxtun` narrows with saturation to 0..255, which is the clamp. `umull` is
  the u8 x u8 -> u16 product `p`, and `(p + 256) >> 9 = ((p >> 8) + 1) >> 1`: the high bytes of two
  vectors of products with one `uzp2`, then one rounding halving of 16 bytes.
- **Pairwise on wasm.** `i16x8.q15mulr_sat_s` is `pmulhrsw` (it differs only for
  -32768 x -32768, which cannot occur), and the narrowing has no lanes to put back in order.
- **Non-zero blocks.** Eight blocks (32 activations) give an 8-bit mask. A table of 256 entries
  holds, for each mask, the positions of its set bits packed in a u64, and their number. The search
  adds the index of the first block of the group to all eight bytes, writes the u64 at the end of
  the list and advances by the number: no branch depends on the activations. A block index fits a
  byte because there are 256 blocks. AArch64 has no instruction that turns a comparison into a
  mask: `umaxp` twice reduces 32 activations to the 8 block maxima in a u64, and a multiplication
  gathers one bit of each byte.
- **Non-zero blocks, `vpcompressb`.** One step covers as many blocks as a vector has bytes: the
  comparisons of their activations give one mask bit per block, and `vpcompressb` packs the bytes
  of a vector of block indices that the mask selects at the front. The whole vector is stored at
  the end of the list. Four steps at 512 bits, against 32 table lookups. The register form with
  zeroing is used; the form that writes to memory is slow on Zen 4. In a 256-bit build LLVM still
  compares in 512-bit registers when the target has them, as it does in the accumulator updates
  and the other `@Vector` code wider than 256 bits: the width only fixes which intrinsics run.
- **L1.** The weights of a block are 64 adjacent bytes, the 16 outputs' weights for its four
  inputs, so a non-zero block is one broadcast of its four activations and 64 byte products.
  `vpdpbusd` and `sdot` add the products into the i32 sums; they take several cycles, so the blocks
  go round-robin into independent partial sums (8 vectors with `vpdpbusd`, 16 with `sdot`), added
  at the end. The indices of a round of blocks are read from the list with one load and taken
  apart with shifts: the loop is limited by loads (the index, the activations and the weights of
  every block), on the M4 and on Zen 4 alike. `pmaddubsw` + `pmaddwd` cannot saturate with
  activations up to 127 (see "Integer formula") and feed a plain addition of one cycle, so one sum
  is enough there, as it is on the `extadd` and portable paths.
- **L1, `extadd`.** Wasm has no byte dot product, and neither has AArch64 before the dotprod
  extension (ARMv8.0: Cortex-A53, A57, A72, A73). A product of an activation and a weight fits an
  i16 (`127 * 128`), so it is an `i16x8.mul` of the sign-extended bytes (`smull`), and
  `extadd_pairwise` (`sadalp`, which also accumulates) adds neighbours into i32. That leaves each
  output as two i32, which are accumulated apart and added once, after the last block, because
  adding them needs a shuffle. The blocks are taken two at a time: the products of two blocks
  still fit an i16 when added (`2 * 127 * 128`), so one widening addition serves both (+1.9% in
  `bench` under Node). On AArch64 it replaced the portable L1, which widened 16 products and
  deinterleaved them by fours: an Apple M4 running the `-Dcpu=generic` build spends 4.69 G cycles
  in `nnue-speed` instead of 8.48 G, and 128.7 G instead of 158.8 G instructions in `bench`; the
  `sdot` build takes 3.5 G and 113.2 G (docs/BUILD.md, "Measurements").
- **L2, `pairs`.** `pmaddwd` multiplies i16 lanes and adds neighbours into i32, so it does two of
  the 32 x 32 products per i32 lane where an i32 multiply does one (and `pmulld` is two
  micro-operations on Intel). An activation is at most 8192 and a weight at most 2047, so both fit
  an i16 and the sum of two products fits an i32. L1 output `j` contributes two L2 inputs, its
  CReLU value and its square, so `Prepared` stores their weights side by side for each L2 output,
  and one `pmaddwd` with the pair `(value, square)` in every lane adds both. About 12 of the
  16 L1 outputs are non-zero on the bench positions, too many for skipping the zeros to pay for
  the unpredictable loop.

- **L2, `split`.** `sdot` makes 16 byte products where `smlal` makes four of 16 bits, but an
  activation has 14 bits and a weight 12. Both are split into a multiple of 128 and a rest that fit
  an i8 (`c = 128 * c1 + c0` with `c0` in 0..127, `w = 128 * w1 + w0` with `w0` in -64..63), and
  `c * w = c0 * w0 + 128 * (c1 * w0 + c0 * w1) + 16384 * c1 * w1`. That is four byte products for
  one, summed in three registers per four outputs and combined at the end. The sums cannot overflow
  before that: a sum of 64 byte products is below 2^20. `Prepared` stores the two parts of the
  weights by groups of four inputs. On a Neoverse N1 `sdot` runs twice per cycle, `smlal` once.
- **L2, `long`.** `smlal` multiplies i16 lanes into i32 sums, four at a time like the i32 `mla`,
  but a Neoverse N1 starts one `smlal` per cycle and one `mla` of four lanes every two cycles
  (measured: 1.01 and 0.50 per cycle). `Prepared` stores the weights as i16, column by column.

### Performance

`Avalanche nnue-speed` times the head on the accumulators of the 50 bench positions. Its first
line is the whole evaluation, with the accumulators read from the second-level cache (50 positions
of 4 KiB). The stage times that follow are taken four positions at a time, with the inputs in the
first-level cache as they are in the search, so they add up to less than the first line. The
stages are timed in the order of the evaluation, each on what the one before it left behind.

Apple M4, `--release=fast`, random networks from `nnue-random` with seed 1, best of five runs (all
five within 6% of it). "Before" is the implementation this one replaced (commit 6137e9d). The search
column is `go nodes 12000000` from the start position, three runs, same node counts before and
after.

| Network | Non-zero L1 blocks | Before | After | Search |
|---|---|---|---|---|
| `sparse` | 60.4 of 256 | 206.1 ns | 134.3 ns | 1.42-1.44M -> 1.96-1.98M nps |
| default (dense) | 233.5 of 256 | 410.6 ns | 238.4 ns | 1.19-1.20M -> 1.77-1.81M nps |
| `full` (dense) | 233.5 of 256 | 413.6 ns | 237.2 ns | |

A Zen 4 server CPU (512-bit `mulhrs` and `dpbusd`), trained nets, single thread: `nnue-speed`
226.5 -> 146.8 ns and `bench` 1.22M -> 1.53M nps (+26%) for the net trained with the sparsity
penalty, 310.6 -> 171.5 ns and 1.10M -> 1.46M nps (+32%) for the one without; checksums and node
counts unchanged. The single-layer net of that comparison ran at 1.79M nps.

Stages after the change, inputs in the first-level cache: pairwise 34 ns, non-zero search 17 ns,
L1 products 33 ns (sparse) or 124 ns (dense), L2 and L3 29 ns. What changed, with the stages of the
dense network timed the way the first line is, before and after:

- **Non-zero search, 143 ns to 22 ns.** It was a loop over the set bits of a mask, one iteration
  per non-zero block, whose exit depended on the activations. `nnue-speed` repeats the same 50
  positions, which a branch predictor learns and a search does not offer, so the search gained
  more than the benchmark did.
- **L1 products, 175 ns to 137 ns.** There was one sum per output vector, so every block waited
  for the `sdot` of the one before it. What is left is the throughput of `sdot` on the M4: four
  per block, two per cycle. x86 gained `vpdpbusd`, one instruction for `pmaddubsw` + `pmaddwd`.
- **Pairwise, 64 ns to 48 ns.** It clamped both factors, multiplied, added and shifted in 16 bits.
- L2 and L3 are unchanged, 26 to 29 ns.

A later change (the `pairs` L2 and the wasm paths) left the M4 where it was, since AArch64 kept
the `wide` L2 then: 150 ns per evaluation on Dianguang-3, the default net at the time (84.6 of 256
blocks non-zero; pairwise 33 ns, L1 63 ns of which the search 17 ns, L2 and L3 29 ns). It is for
x86 and wasm. A Zen 4 server CPU, the same net, three alternating runs, node counts and checksums
equal:

| Build | `nnue-speed` | L2 and L3 | `bench` |
|---|---|---|---|
| native (512 bits, `dpbusd`) | 145.8 -> 128.1 ns | 34.1 -> 18.5 ns | 1.548M -> 1.587M nps (+2.5%) |
| `-Dcpu=haswell` (256 bits, `maddubs`) | 168.0 -> 144.6 ns | 34.9 -> 19.4 ns | 1.445M -> 1.524M nps (+5.5%) |

The other stages did not move: pairwise 32 ns at 512 bits and 28 ns at 256, L1 70 and 80 ns, of
which the search 20 and 25 ns. Zen 4 runs a 512-bit operation as two of 256, which is why the
pairwise step gains nothing from the wider vectors there. Wasm under Node 26 on the M4: `bench`
1.00M -> 1.47M nps (+47%).

Then the non-zero search with `vpcompressb` and the single load of a round's indices. A Zen 4
server CPU, native: search 19.8 -> 7.0 ns, L1 68.6 -> 55.5 ns, `nnue-speed` 128.1 -> 116.9 ns,
`bench` 1.584M -> 1.634M nps (+3.2%, of which the indices +0.5%). The 256-bit AVX2 build has
neither (no `vpcompressb`, one chain). Apple M4, from the indices alone: L1 63.2 -> 58.0 ns,
`bench` 2.193M -> 2.215M nps (+1.0%).

Together with the accumulator changes ("Accumulator updates" above), from the commit that made
Dianguang-3 the default net (3fa9ddf) to commit 19b56d7, same node counts. Each row is one
session of alternating runs, so it differs a little from the per-change figures above, which were
taken in other sessions and on other machines of the same model:

| Machine, build | `nnue-speed` | `bench` |
|---|---|---|
| a Zen 4 server CPU, native, 512 bits | 144.3 -> 115.6 ns | 1.510M -> 1.627M nps (+7.8%) |
| the same Zen 4 server CPU, `-Dcpu=haswell`, 256 bits | 166.4 -> 145.2 ns | 1.410M -> 1.525M nps (+8.2%) |
| Apple M4 | 147 -> 145 ns | 2.121M -> 2.192M nps (+3.3%) |
| wasm, Node 26 on the M4 | not measured | 1.00M -> 1.47M nps (+47%) |

A Zen 5 server CPU runs the native build's `bench` at 2.38M nps.

At that commit, by sampling the search thread, a `bench` run spends 20% of its time in
accumulator updates, 5% in Finny rebuilds and 21% in the head on the M4; 20%, 6% and 18% on the
Zen 4 server CPU.

What limits each part now:

- **Accumulator updates** are memory operations: per 64 bytes of one perspective, three or four
  loads and a store. With every row in the first-level cache, one perspective of a capture takes
  50 ns on the M4 (2.6 loads per cycle, see "Accumulator kernels") and 38 ns on Zen 4, whose
  512-bit loads and stores are two operations each; rows spread over the whole table take 100 ns
  on both.
- **The head on the M4**: the pairwise step by its nine vector operations per 16 products, the L1
  products by loads per cycle, L2 by the multiplier (two per cycle).
- **The head on Zen 4**: the pairwise step and the 256-bit L1 by the vector units (the same time
  at 256 and 512 bits), the 512-bit L1 by loads.

Tried on the M4 and left out: a loop over all blocks without the index list for dense inputs
(6 ns of 240 on the dense networks, nothing below about 200 non-zero blocks), and partial sums in
L2 (no gain: 256 i32 multiply-accumulates at two per cycle are the limit). Also left out, with
the measurement that decided it:

- **Skipping zero L1 outputs in L2.** 12.4 of 16 are non-zero on the bench positions; the loop
  over the non-zero ones was slower than the full one (44 ns against 34 for L2 and L3).
- **Lazy accumulator updates without the evaluation cache.** Of the 13.84M accumulator frames of a
  `bench` run, 13.10M are evaluated or have an evaluated descendant, so no more than about 5% of
  the updates could be skipped. The count that decided it was taken with Dianguang-2 embedded,
  whose `bench` has 17.58M nodes: 14.9M of 15.8M frames, the same share. The cache changed that,
  see "Lazy updates".
- **Prefetching the weight rows of an accumulator update.** At the start of the update, all rows:
  `bench` changed by -1.5% on the M4; the rows of a move are read sequentially already. When the
  move is picked, before its SEE test, the first 2, 8 or 32 lines of each row: by +0.4%, 0% and
  -3.5% on a Zen 5 server CPU, and by -0.2% to -11% on the M4.
- **Reordering the feature-transformer outputs so that active ones share blocks.** It changes no
  evaluation: output `i` and its partner `i + 512` move together in the feature weights and
  biases, and the L1 inputs `i` (own) and `512 + i` (opponent) follow in every bucket. Measured
  on the evaluations of a `bench` run of Dianguang-2 and checked on the other half of them:
  sorting the outputs by how often they are non-zero lowers the non-zero blocks from 85.3 to
  78.0, and exchanging outputs between blocks for as long as it helps (three million tries, 1300
  kept) to 70.7. That is 17% of the L1 products, 7 to 10 ns of an evaluation on the machines
  above, 1 to 1.3% in nodes per second, for a second version of every network file. It belongs
  in the step that writes a network, not in the engine: `nnue-reorder` does it for a finished
  file, see "Neuron order" below.
- **A search step of 16 blocks** (one mask, two table lookups; one `vptestmd` with AVX-512, one
  `bitmask` on wasm after narrowing). The search alone was 4 ns slower on a Zen 4 server CPU at
  256 and at 512 bits (24.4 to 28.2 and 19.8 to 24.2 ns), the same on the M4, and changed nothing
  in the whole L1 under wasm.

- **A last L1 round without a branch.** The blocks left when fewer than a round of chains remain
  were added with zeroed inputs instead of a branch per chain: +0.1% in `bench` on the Zen 4
  server CPU (range 0.0 to 0.2%, seven runs), nothing on the M4.

- **Partial sums in the `pairs` L2**, four of them: 18.4 to 18.7 ns on the Zen 4 server CPU at
  512 bits (where LLVM merges `pmaddwd` and the addition into `vpdpwssd`), 19.4 to 19.8 at 256.
- **16-bit L2 weights on AArch64** (`smlal`, half the weight loads) were left out at first: 28.3 ns
  against 29.2 on the M4, and no more nodes per second. On a two-core Neoverse N1 L2 and L3 take
  127 ns instead of 230 and a whole evaluation 613 ns instead of 710. The `split` L2 takes 97 ns
  there and a whole evaluation 587 ns; searches take 2.5% less time per node than with `smlal`. It
  has not been timed on the M4. `smlal` serves the AArch64 processors without `sdot`.
- **Unrolling the pairwise step four times**: 153.5 ns against 151 on the Neoverse N1.

### Neuron order

The first layer works on blocks of four activations and skips a block only if all four are zero. In
Dianguang-5 about 97 of the 1024 activations are non-zero, but they fall into 83 of the 256 blocks:
which neurons share a block is an accident of training. Exchanging two neuron pairs changes nothing
in the evaluation as long as their piece-square weights, relation weights, biases and first-layer
weights move together, so the order is free, and the best one puts neurons that are active together into one block.

`Avalanche nnue-reorder <net> <positions> <out>` (`src/engine/nnue/neuron_order.zig`) finds such an
order: it records which neurons are active on the positions, fills the blocks greedily and then
exchanges random pairs as long as that does not cost more. It writes the network only if every
position still has the same evaluation. On 17,622 positions of the engine's own games it takes
Dianguang-5 from 83.3 to 68.6 non-zero blocks; fitted on 14,097 of them, 83.0 to 68.5 on the others.
On a Neoverse N1 the time per node falls by 1.9% (`bench` searches the same tree). Every net gains
from it once, after training.

`nets/dianguang-5-reordered.nnue` is Dianguang-5 in that order, fitted on all of those positions.
It replaced `nets/dianguang-5.nnue`, the order the trainer wrote, which is in the
history up to commit 7d1f0a5.

### Accumulator kernels

What a `bench` run asks of the accumulators, counted at commit 870eeab: 13.84M frames and 12.57M
evaluations; 2.38M king moves, of which 2.22M leave the king's bucket or mirror side, so one frame
in six rebuilds a perspective from the Finny table; 0.73% of the frames take a second or third
update pass (castling, en passant, promotions). A rebuild adds 2.80 rows and removes 2.78 on
average:

| Rows of one kind | 0 | 1 | 2 | 3 | 4 | 5 or 6 | 7 to 32 |
|---|---|---|---|---|---|---|---|
| added, % of the rebuilds | 4.9 | 18.1 | 28.6 | 20.4 | 13.2 | 10.8 | 4.0 |
| removed | 5.3 | 20.2 | 29.2 | 17.0 | 12.1 | 11.3 | 4.9 |

Nothing differs in 4.1% of the rebuilds, and in 2.3% the position has fewer pieces than rows
differ, so starting from the biases would rarely be shorter.

The timings below are cycles of an M4 performance core for one perspective, with the rows in the
first-level cache, from a stand-alone copy of the kernels that replays these row counts. The
machine was shared and busy, so they are the process's cycles per instruction on performance
cores times its instructions, not wall-clock time.

- **Updates** cost 0.39 cycles per 16-byte load and 0.2 per store: 175 cycles for a quiet move
  (one row added, one removed), 227 for a capture, 275 with two rows of each kind. That is 2.6
  loads per cycle and no more, whatever the loop looks like: steps of 16, 32, 64 and 128 lanes
  took 174.0, 175.3, 177.8 and 175.8 cycles for the quiet move, and the other shapes show no
  order either (within 3% for a capture and for two rows of each kind). The generated loop is already one `ldp` per 32 bytes of every source and one `stp`
  per 32 bytes of the destination, with pointer increments, so `UPDATE_LANES` stays at 32.
- **Rebuilds** run over the two row lists inside every 64-byte step. LLVM unrolls each list four
  times into partial sums that it clears and combines in every step, with a remainder loop for
  the usual case of fewer than four rows: 539 to 592 cycles a rebuild (five runs).

Tried and left out:

- **A rebuild loop compiled for every pair of row counts**: the update loop with two
  destinations, the cache and the frame, for up to 4 added and 4 removed rows (25 loops picked by
  a switch), rows beyond four of a kind applied to the cache first, in place. With the rows in
  the first-level cache a rebuild took 465 to 513 cycles (three runs) instead of 539 to 592, and
  `bench` retired 2.8 to 3.0% fewer instructions (113.4G to 110.1G for the same nodes; both builds
  are commit 870eeab with only this loop changed, so the absolute counts are not those of a build
  with the evaluation cache and the later changes). That did not become time. Over eleven
  alternating pairs of `bench` the cycles, counted the same way, were 0.7% higher by the fastest
  run of each binary (32.30G against 32.52G) and 1.9% higher by the median (33.07G against
  33.70G), with single pairs from 10% slower to 10% faster on a machine that was busy
  throughout: no gain that the measurement can show, and more code. Passes
  of up to 8 rows (81 loops; more than four rows of a kind occur in 15% of the rebuilds, more
  than eight in 1%) were 2.2% slower than the old loop by the fastest of four runs. With the rows
  in the first-level cache, passes of up to 2, 3, 6 or 8 rows took 519, 469, 469 and 461 cycles
  against 465 for 4 in the same run.
- **A step of 64 or 128 lanes in the rebuild alone**: 434 to 518 and 469 to 488 cycles with the
  per-count loops, inside the spread of the runs at 32 lanes.

### What has been executed

The intrinsics are compiled only outside Debug (LLVM leaves them unresolved at
`-Doptimize=debug`). So a plain `zig build test` compares the scalar path with the *portable* paths
only, and reports the test `multi head: the SIMD comparisons cover the intrinsic paths` as skipped.
To test the paths a release binary runs:

```
zig build test -Doptimize=safe -Dtest-filter="multi "
```

On Apple Silicon the x86 paths up to AVX2 run under Rosetta: add `-Dtarget=x86_64-macos` and
`-Dcpu=haswell` (AVX2), `-Dcpu=nehalem` (SSSE3) or `-Dcpu=x86_64` (portable).

| Build | Pairwise | L1 | L2 | Executed |
|---|---|---|---|---|
| Apple Silicon | `umull` | `sdot` | `split` | yes, natively |
| AArch64 without dotprod (`-Dcpu=generic`, `-Dcpu=apple_m4-dotprod`) | `umull` | `extadd` | `long` | yes, natively |
| AArch64 with SVE (`-Dcpu=neoverse_v1`) | `umull` | `sdot` | `split` | in CI only, by the native build of the job `tiers` when its AArch64 runner has SVE: the same NEON code as on Apple Silicon. No development machine has SVE |
| x86 AVX2 (`haswell`) | `mulhrs`, 256 bits | `maddubs`, 256 bits | `pairs`, 256 bits | yes, under Rosetta and on a Zen 4 server CPU |
| x86 SSSE3 (`nehalem`) | `mulhrs`, 128 bits | `maddubs`, 128 bits | `pairs`, 128 bits | yes, under Rosetta and on a Zen 4 server CPU |
| x86 SSE2 (`x86_64`) | `portable` | `portable` | `pairs`, 128 bits | yes, under Rosetta and on a Zen 4 server CPU |
| Debug | `portable` | `portable` | `wide` | yes |
| x86 AVX-512BW without VNNI (`-Dcpu=znver4-avx512vnni`) | `mulhrs`, 512 bits | `maddubs`, 512 bits | `pairs`, 512 bits | yes, on a Zen 4 server CPU |
| x86 AVX-512 VNNI (`znver4`, `znver5`) | `mulhrs`, 512 bits | `dpbusd`, 512 bits | `pairs`, 512 bits | yes, natively on a Zen 4 server CPU |
| x86 at 256 bits with AVX-512BW and no VNNI (`x86_64_v4`) | `mulhrs`, 256 bits | `maddubs`, 256 bits | `pairs`, 256 bits | yes, on a Zen 5 server CPU (docs/BUILD.md, "Measurements") |
| x86 at 256 bits with AVX-512 VNNI + VL (`icelake_server`) | `mulhrs`, 256 bits | `dpbusd`, 256 bits, EVEX | `pairs`, 256 bits | yes, on a Zen 4 server CPU |
| x86 at 256 bits with AVX-VNNI (`x86_64_v3+avxvnni`) | `mulhrs`, 256 bits | `dpbusd`, 256 bits, VEX | `pairs`, 256 bits | yes, on a Zen 5 server CPU |
| wasm simd128 | `mulhrs` | `extadd` | `pairs` | yes, by the `web/` tests (`bench` equal to native) |

The Zen 4 runs were repeated when the `pairs` L2 and when the `vpcompressb` search were added,
with random weights and with Dianguang-3, the default net then, embedded. The search with
`vpcompressb` is what `znver4` and `znver4-avx512vnni` (512 bits) and `icelake_server` (256 bits)
compile; `x86_64_v4` and the builds without AVX-512 compile the table.

**The VEX-encoded `vpdpbusd` of AVX-VNNI** is what a 256-bit build without AVX-512 uses: Alder
Lake and later Intel desktop CPUs with `-Dcpu=native`, and the `avxvnni` release binaries
(`-Dcpu=x86_64_v3+avxvnni`, docs/BUILD.md). Zen 4 has no AVX-VNNI and Rosetta has none either;
Zen 5 has it, and a Zen 5 server CPU ran that build: `bench` and the `nnue-speed` checksum equal
to every other path's. It differs from the EVEX path only in the encoding of that one instruction.
The comparisons with the scalar path, on such a machine:

```
zig build test -Doptimize=safe -Dtest-filter="multi " -Dcpu=x86_64_v3+avxvnni
```

The `nnue-speed` checksum of a given network must be the same on every machine and path.
Rerun the command on a machine of each kind after changing the head's code: CI machines do not
reliably have AVX-512, and OpenBench workers built with `-Dcpu=native` use the path of their CPU.

## Training

The trainer in `training/` writes single-layer files or **v2 multi-layer files**.
It does not train the threat and pawn-pair features of the shipped v3 Huoshi-E400.
Setting `TRAIN_HIDDEN=512` alone changes the width, not the input features.
To test a new architecture, build the engine with that checkpoint as `-Dnet`
before running the network tools or using `EvalFile`.

`scripts/train.sh [data_file ...]` builds the trainer (`training/`, a bullet program) whenever its
sources are newer than the binary, and runs it from `training/`. The data is the `.viribin` files
of `TRAIN_DATA_DIR`, or else the bulletformat files given as arguments (`data/training.bin` when
there are none). Checkpoints go to `training/checkpoints/<TRAIN_NET_ID>-<superbatch>/`, and the
`quantised.bin` of a checkpoint is the network file:

```
TRAIN_ARCH=multi TRAIN_NET_ID=mynet TRAIN_DATA_DIR=/data/viri ./scripts/train.sh
zig build --release=fast -Dnet=training/checkpoints/mynet-40/quantised.bin
```

The trainer needs CUDA: bullet at the pinned revision has no CPU backend. `train.sh` takes the
toolkit from `CUDA_PATH`, or from `/usr/local/cuda` when that directory exists, and stops before
building when there is neither. The backend is the crate's `cuda` feature, which is on by default,
so a plain `cargo build --release` gives the CUDA trainer. Without the feature bullet compiles
against a mock device that cannot run a graph, and the binary says so and exits. That build is for
the checks that need no device, which therefore run on any machine:

```
cd training
cargo fmt --check
cargo clippy --no-default-features --all-targets -- -D warnings
cargo test --no-default-features
```

### Options

Configure a run with the environment variables below. The defaults train a single-layer
network for 40 superbatches. To load that file at runtime, first build a matching
single-layer engine, for example with `-Dnet=nets/dianguang-1.nnue`.

| Variable | Default | Meaning |
|---|---|---|
| `TRAIN_NET_ID` | `net` | name of the run, the prefix of its checkpoints |
| `TRAIN_INPUT` | `buckets16` | `buckets16`, the inputs of "Shared by both heads", or `chess768`, 768 inputs without king buckets (single-layer only) |
| `TRAIN_ARCH` | `single` | the head, `single` or `multi`; `multi` needs `TRAIN_INPUT=buckets16`. The engine recognises the head of a saved file by its header |
| `TRAIN_HIDDEN` | 1024 | Use 1024 for single-layer files. The multi-layer trainer accepts multiples of 8. The engine supports 384, 512, 768 and 1024. |
| `TRAIN_FACTORISER` | on | `1`, `true`, `yes` or `on` trains a factoriser shared by the king buckets, which is added to the feature weights when a net is saved; anything else is off. `buckets16` only |
| `TRAIN_L1_SPARSITY` | 0 (off) | `multi` only, see "Multi-layer runs" |
| `TRAIN_SUPERBATCHES` | 40 | length of the run |
| `TRAIN_BATCH_SIZE` | 16384 | positions per batch |
| `TRAIN_BATCHES_PER_SB` | 12208 | batches per superbatch |
| `TRAIN_WDL` | 0.25 | weight of the game result in the target; the rest is the search score |
| `TRAIN_WDL_END` | `TRAIN_WDL` | when it differs, the weight moves linearly from `TRAIN_WDL` to this value over the run |
| `TRAIN_LR_SCHEDULE` | `cosine` | `cosine`, `cosine-legacy` or `constant`, see below |
| `TRAIN_LR_INITIAL` | 0.001 | learning rate at the start of the schedule, or throughout for `constant` |
| `TRAIN_LR_FINAL` | 1e-7 | learning rate at the end of a cosine schedule |
| `TRAIN_WARMUP_SB` | 0 (off) | superbatches of linear warm-up, see below; at most `TRAIN_SUPERBATCHES` |
| `TRAIN_SAVE_RATE` | 10 | a checkpoint every this many superbatches |
| `TRAIN_THREADS` | all cores | threads that prepare batches; the `.viribin` loader uses at most 16 of them |
| `TRAIN_DATA_DIR` | unset | a directory whose `.viribin` files are the dataset, read with the games interleaved across files. Takes precedence over file arguments. An absolute path, because the trainer runs from `training/` |
| `TRAIN_SHUFFLE_MB` | 128 | shuffle buffer of the `.viribin` loader, 16384 positions per MB; at least 1 |
| `TRAIN_RESUME_FROM` | unset | a checkpoint directory: the run continues with its weights and optimiser state. A checkpoint of the other `TRAIN_ARCH` is refused, by the header of its `quantised.bin` |
| `TRAIN_START_SB` | 1 | with `TRAIN_RESUME_FROM`, the superbatch to continue at; the schedules carry on from there |
| `TRAIN_INIT_NET` | unset | a quantised single-layer net to start from, see "Fine-tuning from a shipped net" |
| `TRAIN_VALIDATION_DIR` | unset (off) | a directory of held-out `.viribin` files, see "Held-out validation" |
| `TRAIN_VALIDATION_BATCHES` | 64 | size of the validation set, in batches of `TRAIN_BATCH_SIZE`; at least 1 |
| `TRAIN_PARITY_FENS` | unset | a file of FENs to evaluate instead of training, with the net of `TRAIN_RESUME_FROM` or `TRAIN_INIT_NET` (one of them is required), see "Parity" |
| `TRAIN_PARITY_OUT` | `parity.txt` | where those evaluations are written |

`TRAIN_ARCH`, `TRAIN_LR_SCHEDULE`, `TRAIN_WARMUP_SB`, `TRAIN_SHUFFLE_MB`, `TRAIN_L1_SPARSITY` and
`TRAIN_VALIDATION_BATCHES` stop the run when their value is not valid. Any other number that does
not parse is replaced by its default without a message.

`TRAIN_INIT_NET`, `TRAIN_VALIDATION_DIR` and `TRAIN_PARITY_FENS` count as unset when they are
empty, so a wrapper script can export them unconditionally.

**Learning rate.** With `S = TRAIN_SUPERBATCHES`, `cosine` is bullet's cosine decay with progress
`(sb - 1) / (S - 1)`, so superbatch 1 runs at `TRAIN_LR_INITIAL`. `cosine-legacy` has progress
`sb / S`, so superbatch 1 is already below `TRAIN_LR_INITIAL`: it is the curve of earlier bullet
revisions, kept to repeat the recipe of a net that was trained with it. `TRAIN_WARMUP_SB=n`
multiplies the schedule by a factor that rises linearly, batch by batch, from one part in
`n * TRAIN_BATCHES_PER_SB` to 1 over the first `n` superbatches. bullet's own `lr::Warmup` is not
used for that: it acts only inside superbatch 1 and divides by the batches left, which is not a
linear ramp.

### Multi-layer runs

`TRAIN_ARCH=multi` uses the same loss, data loader, schedule and held-out validation as the
single-layer recipe. Two things differ:

- **Initialisation.** The feature transformer is initialised as if it had 32 inputs
  (`init_with_effective_input_size(32)`, as in bullet's multi-layer example), because the default,
  scaled for all 12288 inputs, starts every pairwise product near zero.
- **`TRAIN_L1_SPARSITY`** (default 0, off). A coefficient `c > 0` adds `c * mean(p)` to the training
  loss of each position, `p` being its 1024 pairwise activations in 0..1. Fewer non-zero activations
  are fewer blocks for the engine's sparse L1. bullet's advanced example uses 0.005. The training loss
  bullet prints, and the `log.txt` of a checkpoint, **include** the penalty. The validation loss
  (`TRAIN_VALIDATION_DIR`) **does not**: it is always the plain `(sigmoid(output) - target)²`, so it is
  comparable between runs with different coefficients, and with a coefficient above 0 it is no longer
  comparable with the training loss of the same run. The variable is an error with `TRAIN_ARCH=single`.

`quantised.bin` is the file above. bullet at the pinned revision expresses the whole network with
its builder: sliced-affine pairwise, `concat`, `crelu`, the square as `x * x`, and
`select(output_buckets)` for the three bucketed layers. The save format reorders `l1w` and `l2w`
from bullet's column-major layout and scales `l1w` (`training/src/multilayer.rs`).

### Held-out validation

`TRAIN_VALIDATION_DIR` names a directory of held-out `.viribin` files, typically one per opening
source, filtered like the training data; it must not be `TRAIN_DATA_DIR`. The trainer prints
`validation superbatch <n> loss <value>` after every superbatch, and once before training starts,
with `n = TRAIN_START_SB - 1`, so that a broken validation setup fails before any training time is
spent. Only that first pass can stop the run: a later failure is printed as a warning, validation
is switched off and training carries on.

**The set** (`training/src/heldout.rs`) is `TRAIN_VALIDATION_BATCHES` batches of `TRAIN_BATCH_SIZE`
positions, the same positions in the same order on every run and resume. Every file is read twice,
one file at a time. The first pass counts the positions that pass the filter, which gives each
file its quota: an equal share of the set, where a file that holds less than its share gives all
it has and the others make up the difference equally. The files are served in ascending order of
what they hold, each taking `ceil(still needed / files not yet served)`, so when the share does not
divide evenly the files served first take one position more. The second pass takes the quota at an
even stride over the file's filtered positions, the last position of each of `quota` equal
strides, so the sample covers all of the file's games rather than the first ones. The samples are
then interleaved round-robin across the files, so every batch mixes all sources. It is a startup
error when the files hold fewer filtered positions than the set needs, or when a file's count
differs between the two passes.

The files are parsed by the trainer and not through bullet's `ViriBinpackLoader`, which shuffles
with a time seed and loops over its files forever. This way the set depends only on the files, the
filter and its size, and held-out files that are too small are an error instead of repeated
positions.

**The loss** (`training/src/validation.rs`) is the mean of `(sigmoid(output) - target)²` over the
set, normalised like the training loss bullet prints. The targets use the WDL weight of the
superbatch just finished, so the value is comparable with that superbatch's training loss. It is
computed on the host from the model's output, not by the model's own loss node, which is why a
term that a net adds to its training loss (`TRAIN_L1_SPARSITY`) never enters it.

**Why the trainer has its own run loop.** bullet's `ValueTrainer::run` has neither a validation
pass nor a hook at the end of a superbatch. A validated run therefore drives
`bullet_trainer::run::train`, the layer that `ValueTrainer::run` wraps, and supplies again what
`ValueTrainer` keeps private: the input mapper, the save format and the writing of checkpoints.
`value_mapper` mirrors the mapper `ValueTrainer` builds for a net with a scalar output and neither
datapoint weights nor a win-rate model, which is how each of the trainer's three builders
(`run_chess768`, `run_buckets16`, `multilayer::run`) is set up. The loss evaluator follows bullet's
`ModelEvaluator`, which is fixed to a batch size of 1. Compare `value_mapper` with bullet again
whenever one of the builders gains a wdl-adjust, datapoint-weight, win-rate-model or wdl-output
option, and whenever the bullet revision changes; the three lower-level bullet crates in
`training/Cargo.toml` stay on the revision of `bullet` itself.

### From a checkpoint to the default network

The trainer writes the file the engine reads, and nothing in it depends on how the engine speeds up the
inference: the compact rows and the prepared head are made from it when a network is installed. The steps
from a multi-layer checkpoint to a release:

1. Build with `zig build --release=fast -Dnet=<checkpoint>/quantised.bin`. Run
   `zig-out/bin/Avalanche nnue-parity <checkpoint>/quantised.bin` ("Parity"). Its line `compact feature rows` should say
   `yes`. If a single row has more than 47 weights outside an `i8`, the engine uses the 16-bit rows for all of
   them ("Compact feature rows"): the same evaluations, but for a network like Dianguang-5 about 11% more time
   per node. Then raise `MAX_CORRECTIONS` in `src/engine/nnue/compact_rows.zig` in steps of 16, each one more
   cache line a row, and measure: a network with many such weights in every row need not gain. Dianguang-1 has
   20 a row on average, against 4 in Dianguang-5, and was no faster with 95 corrections.
2. `Avalanche nnue-reorder <checkpoint>/quantised.bin <positions> <out>` ("Neuron order"), with some thousand
   positions of the engine's games, one FEN per line. Same evaluations, about 2% less time per node. `<out>` must
   not exist. To install the result, name it `quantised.bin` in a directory of its own: the directory's name
   becomes the name of the network.
3. Run [`netscale`](DATAGEN.md#network-eval-scale) against a reference with the same architecture.
   A v2 checkpoint cannot be compared directly against Huoshi-E400 with this tool. The margins of the search are fixed
   numbers of centipawns, so an SPRT of a network with another scale needs the `EvalScale` it prints.
4. `scripts/install_net.sh <directory>` makes it the default and refreshes the bench count. If the SPRT ran with
   an `EvalScale` other than the default, make that value `DEFAULT_EVAL_SCALE` in `src/engine/hce.zig` first, or
   the release plays with another scale than the one that was tested.
5. If the network stays, refit the win-rate model (docs/UCI.md, "Win-rate model").

### Fine-tuning from a shipped net

`TRAIN_INIT_NET=<path to .nnue>` starts a single-layer run from the weights of a quantised net file
instead of a random initialisation:

```
TRAIN_INIT_NET="$PWD/nets/dianguang-1.nnue" TRAIN_FACTORISER=0 TRAIN_LR_INITIAL=0.0001 TRAIN_WARMUP_SB=1 \
    TRAIN_NET_ID=dianguang-1-ft TRAIN_DATA_DIR=/data/viri ./scripts/train.sh
```

**Why.** bullet's checkpoints hold float weights and the optimiser state, and `TRAIN_RESUME_FROM`
needs one. A shipped net is only the quantised file, and after several generations of fine-tuning
its float checkpoints may be gone. Starting a run on new data from the shipped net's weights tells
"this data is worse" apart from "a net trained from scratch is behind a fine-tuned lineage".

**What it does** (`training/src/init_net.rs`). The file is read as the single-layer layout above
and each stored integer is divided by its scale: `l0w` and `l0b` by 255, `l1w` by 64 (and put back
from the file's `[bucket][input]` order into bullet's column-major one), `l1b` by 255 * 64. The
file's feature weights already contain the factoriser, so with `TRAIN_FACTORISER=1` the bucketed
weights get the file's values and the factoriser starts at zero. The optimiser state is fresh.
Saving without a training step writes the input file again, byte for byte: a float is
`stored / scale` to within a relative 2^-24, and the save rounds `float * scale` back to `stored`.
The trainer's tests check that on `nets/dianguang-1.nnue`, with and without the factoriser.

**What it refuses**, each with a message naming the reason:

- `TRAIN_ARCH=multi`, and a file in the multi-layer format (magic `AVALNNUE`).
- `TRAIN_RESUME_FROM`, or a `TRAIN_START_SB` other than 1: those continue a run, this starts one.
- A file whose size is not exactly that of this run's input layout and `TRAIN_HIDDEN`.
- A net with weights outside the range the optimiser clips to, when the clip would change their
  stored value: the first step would move them, and the run would not start from the net it was
  given. The clip is ±1.98 for every weight, except ±0.99 for the feature weights when a factoriser
  is trained (so that bucketed weight plus factoriser stays within ±1.98). A net that was trained
  with a factoriser has merged feature weights up to ±1.98, so it needs `TRAIN_FACTORISER=0`:
  `nets/dianguang-1.nnue` has 12682 feature weights beyond ±0.99. Refusing is a choice, not a limit: such
  weights can be split exactly into a non-zero factoriser plus a remainder within the clip whenever
  the buckets of one feature weight span at most 1.98, and that split is not implemented.

**Checking the load on the GPU.** `TRAIN_PARITY_FENS` accepts `TRAIN_INIT_NET` in place of
`TRAIN_RESUME_FROM`: the trainer loads the net, evaluates the positions with bullet's graph on the
device, writes `TRAIN_PARITY_OUT` and exits. No training step runs and no training data is read,
but the trainer still wants a data path that exists (`TRAIN_DATA_DIR` with at least one `.viribin`
file, or any existing file as the argument).

```
cd training
TRAIN_INIT_NET="$PWD/../nets/dianguang-1.nnue" TRAIN_FACTORISER=0 TRAIN_PARITY_FENS=fens.txt \
    TRAIN_PARITY_OUT=parity.txt TRAIN_DATA_DIR=/path/to/viribin ./target/release/avalanche-trainer
```

`parity.txt` holds `<fen> | <centipawns>` for the side to move. `TRAIN_PARITY_FENS` takes one FEN
per line and ignores `#` lines and everything from a `|` on, so the trainer reads its own output
and a parity file can be regenerated in place. `Avalanche nnue-parity` reads only
multi-layer nets, so a single-layer net is compared through the engine built with it: the UCI
`eval` command prints `info string NNUE evaluation <cp> cp (white side)` for the current position.

**What stays the caller's job.** The learning rate is whatever the schedule says: the defaults,
`TRAIN_LR_INITIAL=0.001` on a cosine to `TRAIN_LR_FINAL`, are for a net trained from scratch and
are high for a trained one, so lower `TRAIN_LR_INITIAL` (and choose `TRAIN_LR_SCHEDULE` and
`TRAIN_SUPERBATCHES` for the length of the fine-tune). `TRAIN_WARMUP_SB` defaults to 0, so the first
batch already runs at the full initial rate while Adam's moment estimates are still empty; set it
for a ramp from near zero. `TRAIN_WDL` is not taken from the net either.

The path is resolved from `training/`, where `scripts/train.sh` runs the trainer; pass an absolute
one.

## Parity

Four commands of the engine binary, available in every build:

```
Avalanche nnue-parity <net> [positions|bench] [verbose]
Avalanche nnue-random <out> [seed] [full] [sparse]
Avalanche nnue-reorder <net> <positions> <out>
Avalanche nnue-speed
```

Any other name that starts with `nnue-` prints the usage and exits with status 1.

`nnue-reorder` is described under "Neuron order" above.

`nnue-parity` reads a multi-layer file and, for each position (the bench positions by default),
rebuilds both accumulators from the file and evaluates the head three ways:

- **integer**: `head_multi.evaluate`, the engine's path;
- **float**: the trainer's forward pass in f64 from the same quantised weights, no rounding anywhere
  (`parity.evaluate_float`);
- **float with quantised pairwise**: the same, but from the engine's 0..127 pairwise products.

It prints the maximum and mean absolute difference in centipawns. In a multi-layer build it also
loads the file as the engine would and checks that the engine's incremental evaluation equals the
integer value on every position; any mismatch makes the exit status 1.

A positions file has one FEN per line, optionally followed by `| <centipawns>`. With that column
the report adds the difference between the integer evaluation and the given numbers.

`nnue-random` writes a random network: by default with head weights of the magnitude of a trained
network (`|l1w| <= 0.19`, stored as up to 96 at `e = 3`; `|l2w|, |l3w| <= 400`), with `full` over
the whole valid range at `e = 0`. Both are dense: about nine L1 blocks in ten are non-zero on the
bench positions, because the feature-transformer biases are drawn from 0..128. `sparse` draws them
from -144..-16, which leaves about one block in four non-zero, as a network trained with
`TRAIN_L1_SPARSITY` aims for; it combines with `full`. The feature-transformer weights are drawn
from -48..48, so no position can overflow an i16 accumulator: 32 pieces add at most 1536 to a
bias.

`nnue-speed` times the build's head on the bench positions; in a multi-layer build it also prints
the SIMD paths, the mean number of non-zero L1 blocks and the time of each stage (see
"Performance"). Its checksum is the sum of every evaluation it timed, modulo 2⁶⁴ and printed
unsigned, so it is a string of digits for every network.

For a quick check from the repository root, run the following with the default build.

```sh
zig-out/bin/Avalanche nnue-parity nets/huoshi-e400.nnue bench
```

Across 50 bench positions, Huoshi-E400 produced zero incremental mismatches.
The mean absolute difference from the float forward pass was 3.271 cp (maximum
12.907 cp). With quantised pairwise products it was 0.252 cp (maximum 0.564 cp).
These comparisons use the same saved weights and do not measure error against
the original unquantised checkpoint.

### Tolerances

| Comparison | Tolerance | Measured on random weights |
|---|---|---|
| integer vs float with quantised pairwise | 0.75 cp | max 0.53 cp, any weight range (the unit test asserts it for weights of trained magnitude) |
| integer vs float, trained-magnitude weights | 16 cp | max 6.0 cp, mean 1.2 cp, mean abs eval 100 to 180 cp |
| integer vs float, full-range weights | none | max 143 cp, mean 18 cp, mean abs eval 1200 cp |

- With the engine's own pairwise products, what is left is the final rounding to a whole
  centipawn (at most 0.5 cp) and the rounding shifts of steps 2 to 4 (two when `e = 0`; each at
  most 2⁻¹⁴ per activation). A wrong weight order, scale or shift anywhere after the pairwise step
  shows up here.
- Against exact pairwise products, each of up to 1024 inputs is off by at most half of 1/127, and
  L1 sums those errors weighted by `l1w`. The error grows with the size of the L1 weights, which
  is why it is only bounded for weights of trained magnitude. It is the price of u8 activations
  and is the same in every engine that uses them.
- A layout or formula mismatch gives a difference of the order of the evaluations themselves,
  hundreds of centipawns.
- A fourth tolerance, 16 cp max and 4 cp mean, is for the rounding of the L1 weights: float L1
  weights up to 0.2166, most of them far smaller as in a trained net, stored at the shift the
  trainer would pick, against those floats on the engine's pairwise products. Measured 8.1 cp max,
  1.2 cp mean; without the shift, 81 and 17. The test picks the shift by the trainer's rule, but
  rounds an f64 product where the trainer (`l1_shift` in `training/src/multilayer.rs`) rounds an
  f32 one, so the two can differ for a largest weight within f32 rounding of a boundary. The cases
  the test asserts for its rule are those of the trainer's own test.

The unit tests (`src/tests/nnue_heads.zig`) hold the tolerances. They assert the first two rows on
random accumulators with values between the clamps: values drawn from all of i16, or only from 0
and 255, give almost only pairwise products of 0 or 1, where the rounding leaves next to nothing
to measure. The mean evaluation must be three times the tolerance, so that a wrong formula cannot
pass because every evaluation was near zero.

They assert the scalar-against-SIMD equality on both weight ranges at every L1 shift, and that
those evaluations take more than a thousand distinct values: on a head that saturated to a few
values the comparison would be empty. Each SIMD stage also has its own comparison:

- the pairwise products for every pair of values around the clamp, where the rounding and the
  saturation of each path differ, and at the extremes of an i16;
- the non-zero search and the L1 sums for every number of non-zero blocks from 0 to 256, a random
  subset each time, which covers every remainder of the vector width and of a round of chains. The
  weights are random, then all -128 and all 127 under activations of 127, where a saturating
  instruction is closest to its limit.

### Trainer against engine, on a GPU machine

The trainer needs CUDA. This checks what the tests above cannot, that bullet's graph and save
format mean what this document says.

```
# 1. A net. A short run is enough; parity does not need a strong net.
cd training
TRAIN_ARCH=multi TRAIN_NET_ID=parity TRAIN_SUPERBATCHES=4 TRAIN_SAVE_RATE=4 \
    TRAIN_DATA_DIR=/path/to/viribin ../scripts/train.sh

# Build a matching v2 engine from the repository root.
(cd .. && zig build --release=fast -Dnet=training/checkpoints/parity-4/quantised.bin)

# 2. The trainer's own evaluation of the bench positions, from the unquantised checkpoint.
../zig-out/bin/Avalanche nnue-parity checkpoints/parity-4/quantised.bin bench verbose \
    | grep ' | ' | cut -d'|' -f1 > fens.txt
TRAIN_ARCH=multi TRAIN_RESUME_FROM=checkpoints/parity-4 TRAIN_PARITY_FENS=fens.txt \
    TRAIN_PARITY_OUT=parity.txt TRAIN_DATA_DIR=/path/to/viribin ./target/release/avalanche-trainer

# 3. The engine against it.
../zig-out/bin/Avalanche nnue-parity checkpoints/parity-4/quantised.bin parity.txt
```

Pass: `integer vs float, quantised pairwise` is below 0.75 cp, and `integer vs trainer
evaluations` is small against the evaluations themselves (see the measurement below). The trainer
evaluates the unquantised weights, so that difference also contains the rounding of the weights
themselves, the i8 L1 weights above all; the 16 cp tolerance above does not apply to it. A failure
of the layout looks like the third row of the table: differences as large as the evaluations.

First measurement, with format version 1: a net trained for 3 superbatches of 200 batches on a
tiny dataset, before the 32-input initialisation was added; the 50 bench positions, mean abs eval
162 cp, max 773 cp. The trainer ran and saved a 25334400-byte file.

| Comparison | Max | Mean |
|---|---|---|
| integer vs float forward pass | 14.2 cp | 2.95 cp |
| integer vs float, quantised pairwise | 0.49 cp | 0.26 cp |
| integer vs trainer evaluations | 28.5 cp | 9.3 cp |

So the layout and the formulas match the file bullet saves. The 9 cp mean of the last row is
weight quantisation, mainly the i8 L1 weights at a resolution of 1/64.5.

Second measurement, still with format version 1, with the 32-input initialisation and
`TRAIN_L1_SPARSITY=0.005`; mean abs eval 196.7 cp. The trainer printed, at save: `l1w` max 0.2166,
stored as 14 of 127; `l2w` 1068 of 2047; `l3w` 857 of 2047.

| Comparison | Max | Mean |
|---|---|---|
| integer vs float forward pass | 3.0 cp | 0.9 cp |
| integer vs float, quantised pairwise | 0.54 cp | 0.23 cp |
| integer vs trainer evaluations | 83.8 cp | 22.7 cp |

The arithmetic is right; the last row is the L1 weights rounded to 14 levels. That is what the L1
shift of format version 2 removes: this net would be saved with `e = 3`, its largest weight at 112
of 127. A unit test reproduces the case with random weights of that size: 81 cp max and 17 cp mean
at `e = 0`, 8.1 cp and 1.2 cp at `e = 3`.

Third measurement, format version 2, same recipe as the second: the trainer chose `e = 3`, and the
file stores `l1w` at up to 116 of 127, `l2w` 1070 of 2047, `l3w` 869 of 2047. The 50 bench
positions, mean abs eval 195 cp, max 887 cp.

| Comparison | Max | Mean |
|---|---|---|
| integer vs float forward pass | 2.8 cp | 0.8 cp |
| integer vs float, quantised pairwise | 0.52 cp | 0.23 cp |
| integer vs trainer evaluations | 9.8 cp | 2.9 cp |

The shift does what it was added for: the last row fell from 83.8 cp max and 22.7 cp mean to 9.8
and 2.9, about 1.5% of the mean evaluation. The first row compares the integer and float forward
passes on the same quantised weights, so the rest of the last row, about 2 cp on average, is the
rounding of the weights, now at 116 levels for L1.

`nnue-parity` prints a net's L1 shift and the largest stored weight of each layer against its
limit, and the trainer prints the largest float weight of each section, and the shift, at every
save. `nnue-parity` also says whether the feature weights fit the compact rows. If a fully trained net still shows a large last row with `l1w` near 127 levels, the next
step is quantisation-aware training of L1, not more bits.

Then build the engine from that file (`zig build --release=fast -Dnet=...`) and run

```
zig build test -Doptimize=safe -Dnet=<file> -Dtest-filter="multi "
zig build test -Doptimize=safe -Dnet=<file> -Dtest-filter="eval: "
zig build test -Doptimize=safe -Dnet=<file> -Dtest-filter="options: EvalFile"
```

which repeat the network tests of this document with the trained net embedded and the intrinsic
paths compiled in, and `Avalanche bench` on an x86 and an ARM machine: the node counts must be
equal.

## Tests

`zig build test` in the default build covers the multi-layer head. Both heads take their weights
explicitly, so the tests of their arithmetic run in a build of either head. They are in
`src/tests/nnue_heads.zig`: those named "multi head" for the multi-layer head, and those named
"single head" for the single-layer one (the formula on random weights, and weights at their
extremes). The tests that evaluate positions use the embedded network, so they reach the
single-layer head only in a single-layer build: `zig build test -Dnet=nets/dianguang-1.nnue`.
`-Dtest-filter=<text>` runs the tests whose name contains the text. In Debug the intrinsics are
not compiled, see "What has been executed"; use `-Doptimize=safe` for those.

`cargo test --no-default-features` in `training/` covers the trainer's side of the file format
without a device: the header bytes, the L1 and L2 layouts, the L1 shift (on the cases the engine's
tests also assert), the learning-rate schedules, the validation sample and the `TRAIN_INIT_NET`
round trip.
