# Memory

Where the engine's large data lives, which of it is on huge pages, and why.

## What is large

| Data                         | Size                 | Owner                         | Access pattern                                            |
| ---------------------------- | -------------------- | ----------------------------- | --------------------------------------------------------- |
| Transposition table          | `Hash` (16 MiB default) | process                    | one random 64-byte cluster of four entries per node, every thread |
| Network weights              | 24.2 MiB             | process, read-only            | the output head only, where the compact rows are used      |
| Compact feature rows         | 14.3 MiB             | process, read-only            | two or three random rows of 1 KiB and a line of corrections per perspective per node (docs/NNUE.md) |
| Quiet-move histories         | 1.9 MiB              | each search thread            | continuation 1.1 MiB: a few 1.5 KiB sub-tables per node, chosen by the last moves; by pawn structure 768 KiB: one such sub-table per node; main 64 KiB: random |
| Correction histories         | 192 KiB for each of its search threads, rounded up to a power of two of them | a group of up to 32 search threads | three random slots of 12 bytes per node (docs/THREADS.md, "Correction histories") |
| `Searcher` (other histories) | 252 KiB              | each search thread            | random: PV 79 KiB, counter moves, capture history         |
| Evaluator storage            | 10 MiB               | each `Position`               | two adjacent 4 KiB accumulator frames per node, by ply, and one random 8-byte entry of the 8 MiB evaluation cache |
| `Position` with Finny table  | 239 KiB              | each `Position`               | board state every node, one 2 KiB Finny entry per refresh; 102 KiB of it is the undo stack (docs/BOARD.md), one 48-byte entry per ply |

A search thread therefore owns 12.6 MiB, not counting its 64 MiB of mostly untouched stack, which
Windows nevertheless counts against the commit limit (docs/THREADS.md, "Smaller items").

With 4 KiB pages the first four rows alone are thousands of pages, far beyond the 64 to 96
entries of a first-level data TLB and, with the hash table, beyond the second level as well. On
2 MiB pages the network is 13 entries, the compact rows are 8 and a thread's quiet-move
histories are 1.

## `large_memory` (`src/platform/large_memory.zig`)

One interface for memory that is large, long-lived and worth its own pages:

```zig
pub const ALIGNMENT: usize; // 2 MiB on Linux, the page size on macOS and Windows, a cache line on wasm
pub const Placement = *const fn (index: usize, parts: usize) void;
pub fn empty(comptime T: type) []align(ALIGNMENT) T;
pub fn alloc(comptime T: type, n: usize, comptime label: [:0]const u8) Error![]align(ALIGNMENT) T;
pub fn alloc_populated(comptime T: type, n: usize, comptime label: [:0]const u8, threads: usize, placement: ?Placement) Error![]align(ALIGNMENT) T;
pub fn free(comptime T: type, memory: []align(ALIGNMENT) T) void;
pub fn create(comptime T: type, comptime label: [:0]const u8) Error!*align(ALIGNMENT) T;
pub fn destroy(comptime T: type, item: *align(ALIGNMENT) T) void;
pub fn zero(bytes: []u8, threads: usize) void;
pub fn huge_page_bytes(bytes: []const u8) u64;
pub fn live_bytes() usize;
```

Blocks come straight from the OS (`mmap`, `NtAllocateVirtualMemory`), not from the C allocator, so
they are zeroed, page-aligned and returned to the OS when freed, whatever libc the build links.
The alignment is part of the pointer types, so handing `free` or `destroy` memory from another
allocator does not compile without a cast. `live_bytes` counts what is mapped, in Debug builds and
in tests, which is how the tests check that nothing is leaked.

| Target  | Backing                                                                                                   |
| ------- | --------------------------------------------------------------------------------------------------------- |
| Linux   | 2 MiB-aligned, a whole number of 2 MiB, `madvise(MADV_HUGEPAGE)`: transparent huge pages when the system allows them (`enabled` = `madvise` or `always`) |
| macOS   | ordinary pages (16 KiB on Apple Silicon); the OS offers no huge pages to ask for                          |
| Windows | ordinary 4 KiB pages; see "Not done"                                                                      |
| wasm    | the wasm allocator, zeroed by hand                                                                        |

2 MiB is the huge page of x86-64 and of arm64 with 4 KiB pages. An arm64 kernel built for 16 KiB
or 64 KiB pages has huge pages of 32 MiB or 512 MiB: blocks there stay on ordinary pages, and
nothing else changes.

Rounding a block up to whole huge pages matters: Linux only installs a huge page where the whole
2 MiB range belongs to the mapping, so an unrounded tail stays on 4 KiB pages. The price is up to
2 MiB of slack per block, which is why only data that fills its block well is given one. The
correction histories are the exception: those of a single thread fill a tenth of theirs.

### Who backs a block, and on which NUMA node

`alloc` backs nothing until a page is written, and Linux then puts the page on the node of the
thread that wrote it. That places the per-thread tables of a helper: the helper thread is bound to
its node first, when search threads are bound at all (docs/THREADS.md, "NUMA placement"), and then
allocates and clears its own `Searcher` and quiet-move histories. The main searcher is the
exception. The UCI thread creates it, and that thread is not bound, so the main thread's tables
are on whatever node the UCI thread ran on. Its correction histories are allocated anew by the
search thread when more than one thread uses them (docs/THREADS.md, "Correction histories").

`alloc_populated` is for the table the search threads share. It splits the block into up to
`threads` parts of at least 32 MiB and backs each part by storing one byte to every page: the OS
hands out zeroed pages, so nothing has to be cleared a second time, but it has to be a store,
because reading a fresh page only maps the kernel's shared zero page. A part is a whole number of
huge pages, because the first store to a huge page backs all of it on the storing thread's node.
Given a `placement`, every part gets a thread of its own, which calls `placement(index, parts)`
before touching anything; the calling thread only waits, since it must not be moved. The
transposition table's placement binds the thread of part `i` of `n` like search thread
`i * threads / n`: with a part per thread that is search thread `i`, and a table too small for
that (under 32 MiB per thread) still has its parts spread evenly over all the search threads. The
table has a placement only when the search threads are bound (docs/THREADS.md, "NUMA placement"),
and it is then spread over the nodes in proportion to the threads on each. The thread count used
for that decision is the one that will search: one, until `Threads` has been set.

Limits of that, as the code stands:

- The table asks for one part per search thread once `Threads` has been set. Before that it asks
  for one per CPU: how many threads will search is not known yet, and a large table is backed
  faster by many.
- A table is not moved afterwards. One created before `Threads` or `NumaPolicy` changed stays
  where it is until `Hash` is set again.
- Without a placement (a single node, too few threads to bind, `NumaPolicy none`, other operating
  systems) no thread is bound: the calling thread backs the last part itself, and a table under
  64 MiB starts no thread at all, because engines under test are started thousands of times on
  busy machines. The 32 MiB per part is a judgement, not a measurement.
- A private table (`tt.Sharing.private`: datagen gives every game thread its own two) is backed
  by the thread that creates it, in one part and with no thread started. Datagen creates all of
  them on its main thread before the game threads exist.
- This placement has only run on single-node machines. The binding is covered by the tests of
  `numa.zig` and `platform/affinity.zig` and the mapping of parts to threads by tests with a
  recording placement, but no per-node page counts (`numa_maps`) have been looked at.

`zero` is the parallel `memset` for a table already in use; it moves no pages and binds no thread.

The threads that back or clear a part get a 2 MiB stack although they hardly use any. glibc takes
a thread's static thread-local block out of its stack, that block is about 256 KiB in this
executable, and `pthread_create` refuses a stack that cannot hold it, which `std.Thread.spawn`
treats as unreachable.

### What uses it

- **Transposition table** (`tt.zig`): `alloc_populated` on `Hash`, `zero` on `ucinewgame` and
  `Clear Hash`. Label `hash`.
- **Network weights** (`weights.zig`): `weights.MODEL` points at the embedded network, aligned in
  the executable, until `use_embedded` has copied it into one block. The embedded network is declared
  as the embedded file itself (`@embedFile(...).*` with an alignment, its type left to be
  inferred) and viewed through a typed pointer: declaring it as a compile-time copy of a slice of
  the file made the compiler run for minutes and crash on a 64-core machine, while 4- and 8-core
  machines built it normally. Once copied, `EvalFile` overwrites that block
  in place. Label `network`. Wasm keeps running on the embedded image. The alternative, a
  2 MiB-aligned global with its own `madvise`, leaves the last 168 KiB (the whole head) on
  4 KiB pages.
- **Quiet-move histories** (`MoveHistories` in `search.zig`): the continuation history of 1.1 MiB
  used to fill just over half of its huge page. The pawn and the main history take the rest, 1.9 MiB
  together, and a compile-time check keeps them within the one page. Against both in the `Searcher`
  on 4 KiB pages, a Neoverse N1 needs 0.47% less time per node (standard error 0.12, same tree).
  Label `search`.
- **Correction histories** (`correction_history.zig`): one block per group of search threads,
  allocated and cleared by the thread that owns it. Label `corrections`. A single thread fills only
  192 KiB of its 2 MiB.
- **Evaluator storage** (`nnue.zig`): the accumulator frames, their move records and the
  evaluation cache of a `Position` are one block of 9 MiB, rounded up to five huge pages: 1 MiB of
  frames and records, then the cache of 8 MiB. The frames and records are
  a struct of their own, `FrameStack`, because Zig orders the fields of one struct as it likes, and
  a compile-time check keeps them within the first huge page. A block whose position is never
  searched has only that page resident, because a zeroed cache is an empty one. Label `evaluator`. Before the cache grew from 1 MiB to 8 MiB:
  A Zen 4 server CPU, single thread, against the block coming from the C allocator on 4 KiB pages:
  `bench` +0.4% (seven rounds, 0.998 to 1.011), 3 s searches +0.2% (1.000 to 1.005), and 0.8 ms
  less start-up.

### Checking it

`setoption name Hash` answers with what the kernel really granted:

```
info string Hash: 64 MB, 64 MB on huge pages
```

The number is read from `/proc/self/smaps` when it is asked for, not on every resize, so
start-up does not pay for it. For everything else, look at the process:

```sh
grep -A 22 'anon:avalanche' /proc/$(pidof Avalanche)/smaps | grep -E 'avalanche|AnonHugePages'
grep thp_fault /proc/vmstat        # thp_fault_alloc vs thp_fault_fallback
cat /sys/kernel/mm/transparent_hugepage/enabled
```

Blocks carry the names `[anon:avalanche-hash]`, `[anon:avalanche-network]`,
`[anon:avalanche-search]`, `[anon:avalanche-corrections]` and `[anon:avalanche-evaluator]` on kernels built with `CONFIG_ANON_VMA_NAME` (5.17 and later; many
distributions enable it). Elsewhere they are anonymous `rw-p` mappings whose size is a multiple of
2048 kB and whose `VmFlags` include `hg`. Without names Linux merges neighbouring blocks into one
mapping; `huge_page_bytes` then counts the whole mapping and is capped at the block's own size,
so it is an upper bound there.

## Measurements

Linux with 4 KiB pages and transparent huge pages in `madvise` mode (an arm64 virtual machine on
an Apple M4, kernel 7.1), `bench` with the default 16 MiB hash and one thread. From
`/proc/<pid>/smaps` during the run:

| Data                 | Before                                           | After                    |
| -------------------- | ------------------------------------------------ | ------------------------ |
| Network weights      | 24,744 kB global, 24,576 kB of it huge           | 26,624 kB block, all huge |
| Transposition table  | 16,384 kB, all huge                              | 16,384 kB, all huge      |
| Continuation history | inside a 9,008 kB C-allocator mapping, none huge | 6,144 kB block, all huge |
| `AnonHugePages`      | 40,960 kB                                        | 49,152 kB                |
| Resident (`VmRSS`)   | 77,628 kB                                        | 79,336 kB                |
| Page tables (`VmPTE`) | 216 kB                                          | 204 kB                   |

The 1.6 MiB of extra resident memory is the rounding of the network to 13 whole huge pages. The
table was taken before the compact feature rows (a block of 16,384 kB), before the continuation
history shrank to 1.1 MiB (a block of 2,048 kB) and before the evaluator storage became a block: each `Position` that is searched now adds up to five
huge pages (10,240 kB) where it had 1 MiB of C-allocator memory.

Page faults and CPU time from `perf stat` (the fault counts are exact; the machine was heavily
loaded, so the CPU times are inflated for both and only their ratio means something; start-up
figures are the mean of 20 runs):

| Workload                                   | Before               | After                |
| ------------------------------------------ | -------------------- | -------------------- |
| `bench`                                    | 7,611 faults         | 5,904 faults         |
| `uci`, `isready`, `quit`                   | 3,064 faults, 31.5 ms | 1,345 faults, 29.0 ms |
| the same with `setoption name Hash value 256` | 3,196 faults, 63.3 ms | 1,548 faults, 38.5 ms |
| the same with `setoption name Threads value 4` | 8,254 faults, 43.4 ms | 1,940 faults, 33.6 ms |

Start-up got cheaper for three reasons: a new hash table is touched instead of cleared a second
time, the default 16 MiB table no longer starts a thread per CPU to do it, and `smaps` is no
longer parsed on every resize.

The speed of the search itself could not be told apart there: the virtual machine exposes no
performance counters, so there are no TLB-miss counts, and alternating `bench` runs used 27.9,
29.1, 33.9 and 32.0 s of CPU before against 29.5, 29.4, 29.3 and 33.4 s after. What the continuation
history on huge pages is worth has to be read from `perf stat -e dTLB-load-misses` on real
hardware.

macOS on the same Apple M4 (16 KiB pages, no huge pages to ask for) is unchanged, as it should be:
`bench` retired 113.47, 113.62 and 113.02 billion instructions before and 113.26, 113.05 and
112.80 billion after, in alternating runs, and the three start-up sessions above took the same
time within noise (medians of 15 runs: 20.9 against 21.2 ms, 43.6 against 42.9 ms, 26.8 against
26.1 ms). Both builds are on commit 870eeab, one without this change and one with it alone: the
absolute counts are not those of a build that also has the later changes.

## The per-thread data, reviewed for cache and TLB behaviour

`Searcher` is about 252 KiB. What other threads read or write while it searches, `nodes` and
`stop` included, is one nested struct, `Searcher.shared`, on the searcher's first cache line
(docs/THREADS.md, "Searcher layout"). Zig orders the other fields by alignment, not by use, so the
remaining scalars the search touches at every node (`ply`, `seldepth`, `time_stop`, the `ttable`
and `move_histories` pointers) end up on several different 4 KiB pages, with cold arrays between
them: 106 KiB of MultiPV `lines` and the root-only `node_spent_table` of 32 KiB. That costs TLB
entries, not cache: each scalar's line stays in L1.

The tables of a `Searcher` that a thread reads at random are the counter moves (16 KiB), the
capture history (9 KiB) and the rows of `pv` in use (400 bytes per ply): 8 pages of 4 KiB and the
rows. The corrections (192 KiB for a single thread) have a huge page of their own.

The accumulator frames are touched two at a time, and a frame is exactly 4 KiB. The evaluation
cache is probed at one random entry per move played, fetched before the move is. Both are in the
evaluator's block, five huge pages on Linux. The Finny table is touched one 2 KiB entry per king-bucket refresh.

## Not done

- **One block per search thread.** `Searcher` (252 KiB) and a `Position` (239 KiB) would fit a
  huge page of their own next to the quiet-move histories and the evaluator storage. Today they
  come from the C allocator on 4 KiB pages. A block each would cost 2 MiB apiece, since a huge
  page is resident in full once one byte of it is written; packing both into one needs one owner
  for the two, and there is none: a helper searches its `Searcher`'s `root_board`, the main thread
  searches the UCI layer's `Position`, `bench` and datagen bring their own, and a `Searcher` is
  created by value in several places. Worth doing if a measurement on 4 KiB-page hardware shows
  that the `Searcher` tables matter.
- **Windows large pages.** `VirtualAlloc(MEM_LARGE_PAGES)` needs `SeLockMemoryPrivilege`, which an
  administrator must grant to the account and the process must then enable in its token. The
  fallback when it is missing is easy; the path where it is present cannot be exercised by this
  project's CI, so Windows stays on ordinary pages.
- **Explicit huge pages on Linux** (`MAP_HUGETLB`, 1 GiB pages): they need a pool reserved by the
  administrator. Transparent huge pages need nothing.
- **A copy of the network per NUMA node.** `weights.MODEL` is a pointer to a block, which is
  the shape that needs, but every evaluation would have to take the pointer of its thread's node.
- **Huge pages for the engine's own globals.** About 1.5 MiB of precomputed tables (the attack
  tables among them) are resident in `.bss` on 4 KiB pages. They could be gathered into one
  2 MiB-aligned global with its own `madvise`, or allocated here. Not measured.
