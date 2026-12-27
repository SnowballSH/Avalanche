const std = @import("std");
const platform = @import("platform.zig");
const tables = @import("chess/tables.zig");
const zobrist = @import("chess/zobrist.zig");
const cuckoo = @import("chess/cuckoo.zig");
const search = @import("engine/search.zig");
const tt = @import("engine/tt.zig");
const interface = @import("engine/interface.zig");
const weights = @import("engine/weights.zig");
const nnue_parity = @import("engine/nnue/parity.zig");
const bench = @import("engine/bench.zig");
const datagen = @import("engine/datagen.zig");
const datagen_options = @import("engine/datagen/options.zig");
const book = @import("engine/datagen/book.zig");
const tbfilter = @import("engine/tbfilter.zig");
const netscale = @import("engine/netscale.zig");

const USAGE =
    \\Usage: Avalanche                       UCI on standard input
    \\       Avalanche "<UCI command>" ...   every argument is run as one UCI command line, then UCI on standard input
    \\       Avalanche <tool> [arguments]    bench, datagen, tbfilter, netscale, nnue-parity, nnue-random, nnue-reorder or nnue-speed
    \\
;

const DATAGEN_USAGE =
    \\Usage: datagen <threads> [book.epd | book=path] [key=value ...]
    \\  nodes=N       soft node limit per move (default 10000)
    \\  hardmult=N    hard limit = nodes * N (default 8)
    \\  plies=A-B     random plies without a book (default 8-10)
    \\  bookplies=A-B random plies after a book line (default 0-2)
    \\  randsee=N     SEE threshold for random moves (default -200)
    \\  ttmb=N        TT MiB per side per thread (default 4)
    \\  positions=N   stop after at least N positions, at a game boundary (default: unbounded)
    \\  seed=N        deterministic seed (default: random)
    \\  raweval=BOOL  true labels with the unscaled network output (default false)
    \\  out=PATH      output file, must not exist (default data_<seed>.viribin, data_<seed>.bin with format=bullet)
    \\  format=viri|bullet (default viri)
    \\
;

fn load_book(path: []const u8) book.Book {
    var diag: book.Diagnostic = .{};
    const loaded = book.Book.load(platform.allocator, path, &diag) catch |err| {
        if (err == error.InvalidBookLine) {
            std.debug.print("datagen: book '{s}' line {}: {s}\n", .{ path, diag.line, diag.reason });
        } else {
            std.debug.print("datagen: cannot load book '{s}': {s}\n", .{ path, @errorName(err) });
        }
        std.process.exit(2);
    };
    std.debug.print("Loaded {} openings from {s}\n", .{ loaded.lines.len, path });
    return loaded;
}

fn run_datagen(args: []const []const u8) !void {
    var diag: datagen_options.Diagnostic = .{};
    const opts = datagen_options.parse(args, &diag) catch |err| {
        std.debug.print("datagen: {s} for '{s}={s}'\n{s}", .{ @errorName(err), diag.key, diag.value, DATAGEN_USAGE });
        std.process.exit(2);
    };

    const seed = opts.seed orelse blk: {
        var random: u64 = undefined;
        std.Io.random(platform.io, std.mem.asBytes(&random));
        break :blk random;
    };
    var gen = datagen.Datagen.new(datagen.DatagenConfig.from_options(opts), seed);
    defer gen.deinit();
    var openings: ?book.Book = if (opts.book) |path| load_book(path) else null;
    defer if (openings) |*loaded| loaded.deinit();
    if (openings) |loaded| gen.openings = loaded.lines;

    var path_buf: [datagen.DEFAULT_OUTPUT_PATH_CAPACITY]u8 = undefined;
    const out = opts.out orelse datagen.default_output_path(&path_buf, seed, opts.format);
    gen.print_banner(opts.threads, out);
    gen.start(opts.threads, out) catch |err| std.process.exit(if (err == error.WorkerFailed) 1 else 2);

    var buffer: [512]u8 = undefined;
    var stdout = platform.Stdout.init(&buffer);
    try stdout.writer().print("{f}\n", .{std.json.fmt(gen.summary(), .{})});
    try stdout.writer().flush();
}

pub fn main(init: std.process.Init) anyerror!void {
    platform.io = init.io;

    tables.init_all();
    zobrist.init_zobrist();
    cuckoo.init();
    tt.GlobalTT.reset(tt.DEFAULT_HASH_MB);
    defer tt.GlobalTT.deinit();
    weights.use_embedded();
    search.init_lmr();

    // toSlice works on all targets (Args.Iterator.init is a Windows compile error).
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2) {
        const tool = args[1];
        if (std.mem.eql(u8, tool, "bench")) {
            try bench.bench();
            return;
        }
        if (std.mem.eql(u8, tool, "datagen")) {
            return run_datagen(args[2..]);
        }

        if (std.mem.startsWith(u8, tool, "nnue-")) {
            const code = nnue_parity.run(tool, args[2..]);
            if (code != 0) std.process.exit(code);
            return;
        }

        if (std.mem.eql(u8, tool, "tbfilter")) {
            const code = tbfilter.run(args[2..]);
            if (code != 0) std.process.exit(code);
            return;
        }
        if (std.mem.eql(u8, tool, "netscale")) {
            var buffer: [512]u8 = undefined;
            var stdout = platform.Stdout.init(&buffer);
            var err_buffer: [512]u8 = undefined;
            var stderr = std.Io.File.stderr().writerStreaming(platform.io, &err_buffer);
            const code = try netscale.run(args[2..], stdout.writer(), &stderr.interface);
            try stdout.writer().flush();
            try stderr.interface.flush();
            if (code != 0) std.process.exit(code);
            return;
        }
    }

    const startup_commands = args[@min(1, args.len)..];
    for (startup_commands) |command| {
        if (!interface.is_command(command)) {
            std.debug.print("Avalanche: '{s}' is neither a tool nor a UCI command\n{s}", .{ command, USAGE });
            std.process.exit(2);
        }
    }

    const uci = try platform.allocator.create(interface.UciInterface);
    defer platform.allocator.destroy(uci);
    uci.init();
    return uci.main_loop(startup_commands);
}
