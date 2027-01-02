# Avalanche documentation

## Running the engine

- [Build](BUILD.md) covers Zig options, CPU requirements and release binaries.
- [UCI](UCI.md) lists commands, settings and score conventions.
- [Strength limiting](STRENGTH.md) explains how the engine selects a weaker move.
- [Chess960](CHESS960.md) covers castling notation, FEN and opening generation.
- [Syzygy](SYZYGY.md) explains how to load and use endgame tables.
- [WebAssembly](WASM.md) covers the host interface, browser workers and Node.
- [TCEC](TCEC.md) describes the competition installer and version checks.

## Following a search

Start with [Tracing one search](SEARCH.md#tracing-one-search). For a closer look at
a particular operation, follow these guides.

- [Board](BOARD.md) explains move generation, make and undo, and the position history.
- [NNUE](NNUE.md) explains the network layout, incremental updates and inference.
- [Threads](THREADS.md) covers parallel search, stop conditions and NUMA placement.
- [Memory](MEMORY.md) lists the sizes and owners of the main allocations.

## Training and testing

[Data generation](DATAGEN.md) covers self-play, score labels and dataset validation.
[Training](NNUE.md#training) describes the trainer included here. Check
[network compatibility](NNUE.md#loading-a-different-network) before testing a checkpoint.

## History

The [changelog](CHANGELOG.md) records past releases and match results.
See [early network experiments](old_nets.txt) for the original training notes.
Historical measurements in these guides refer to the builds used for each experiment.
For the current default build, see [bench.nodes](../bench.nodes) and
[nnue-speed.checksum](../nnue-speed.checksum).
