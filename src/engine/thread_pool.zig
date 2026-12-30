//! Persistent helper threads for Lazy SMP. See docs/THREADS.md.

const std = @import("std");
const platform = @import("../platform.zig");
const types = @import("../chess/types.zig");
const numa = @import("numa.zig");
const hce = @import("hce.zig");
const search = @import("search.zig");
const correction_history = @import("correction_history.zig");
const Searcher = search.Searcher;

pub const SearchJob = struct {
    color: types.Color,
    mode: hce.EvalMode,
    depth: usize,
    alpha: i32,
    beta: i32,
};

const Job = union(enum) {
    reset_heuristics,
    own_corrections_for: usize,
    search: SearchJob,
    quit,
};

pub const Worker = struct {
    job_posted: std.Io.Event align(std.atomic.cache_line) = .unset,
    idle: std.Io.Event = .unset,
    job: Job = undefined,
    helper_index: usize,
    search_thread_count: usize,
    searcher: *Searcher = undefined,
    /// The search thread, 0 for the main one, whose searcher owns the corrections this one uses.
    corrections_owner: usize = 0,
    thread: std.Thread = undefined,

    fn submit(self: *Worker, job: Job) void {
        std.debug.assert(self.is_idle());
        self.idle.reset();
        self.job = job;
        self.job_posted.set(platform.io);
    }

    pub fn is_idle(self: *const Worker) bool {
        return self.idle.isSet();
    }

    pub fn wait_idle(self: *Worker) void {
        self.idle.waitUncancelable(platform.io);
    }

    fn take_job(self: *Worker) Job {
        self.job_posted.waitUncancelable(platform.io);
        self.job_posted.reset();
        return self.job;
    }

    fn main(self: *Worker) void {
        numa.place_current_thread(self.helper_index + 1, self.search_thread_count);
        self.searcher = platform.allocator.create(Searcher) catch platform.fatal("out of memory: helper searcher", .{});
        self.searcher.init();
        self.searcher.thread_id = self.helper_index + 1;
        self.idle.set(platform.io);

        while (true) {
            switch (self.take_job()) {
                .reset_heuristics => self.searcher.new_game(),
                .own_corrections_for => |threads| self.searcher.own_corrections_for(threads),
                .search => |job| self.searcher.start_helper(job.color, job.mode, job.depth, job.alpha, job.beta),
                .quit => {
                    self.searcher.deinit();
                    platform.allocator.destroy(self.searcher);
                    return;
                },
            }
            self.idle.set(platform.io);
        }
    }
};

pub const ThreadPool = struct {
    workers: std.ArrayList(*Worker) = .empty,
    helpers_bound: bool = false,
    /// Search threads, the main one among them, that use the main searcher's corrections.
    main_corrections_users: usize = 1,

    pub fn count(self: *const ThreadPool) usize {
        return self.workers.items.len;
    }

    pub fn worker(self: *ThreadPool, index: usize) *Worker {
        return self.workers.items[index];
    }

    pub fn resize(self: *ThreadPool, target: usize) void {
        if (comptime !platform.has_threads) return;
        numa.init();
        const binds_helpers = numa.binds_threads(target + 1);
        self.release_down_to(if (binds_helpers != self.helpers_bound) 0 else target);
        self.helpers_bound = binds_helpers;
        defer self.share_corrections();

        const old_len = self.workers.items.len;
        self.workers.ensureTotalCapacity(platform.allocator, target) catch return;
        while (self.workers.items.len < target) {
            const w = platform.allocator.create(Worker) catch break;
            w.* = .{ .helper_index = self.workers.items.len, .search_thread_count = target + 1 };
            w.thread = std.Thread.spawn(.{ .stack_size = search.SEARCH_STACK_SIZE }, Worker.main, .{w}) catch {
                platform.allocator.destroy(w);
                break;
            };
            self.workers.appendAssumeCapacity(w);
        }
        for (self.workers.items[old_len..]) |w| w.wait_idle();
    }

    /// Every owner takes its table on its own thread, so that the memory is on the node of those who use it.
    fn share_corrections(self: *ThreadPool) void {
        var owner_buf: [search.MAX_SEARCH_THREADS]usize = undefined;
        const owners = owner_buf[0 .. self.count() + 1];
        numa.group_threads(self.helpers_bound, correction_history.MAX_THREADS_PER_TABLE, owners);
        self.main_corrections_users = std.mem.countScalar(usize, owners, 0);
        for (self.workers.items, owners[1..], 1..) |w, owner, thread| {
            w.corrections_owner = owner;
            w.submit(.{ .own_corrections_for = std.mem.countScalar(usize, owners, thread) });
        }
        self.wait_all();
    }

    fn release_down_to(self: *ThreadPool, target: usize) void {
        while (self.workers.items.len > target) {
            const w = self.workers.pop().?;
            w.submit(.quit);
            w.thread.join();
            platform.allocator.destroy(w);
        }
    }

    pub fn start_search(self: *ThreadPool, index: usize, job: SearchJob) void {
        self.worker(index).submit(.{ .search = job });
    }

    pub fn reset_heuristics(self: *ThreadPool) void {
        for (self.workers.items) |w| w.submit(.reset_heuristics);
        self.wait_all();
    }

    pub fn wait_all(self: *ThreadPool) void {
        for (self.workers.items) |w| w.wait_idle();
    }

    pub fn all_idle(self: *const ThreadPool) bool {
        for (self.workers.items) |w| {
            if (!w.is_idle()) return false;
        }
        return true;
    }

    pub fn deinit(self: *ThreadPool) void {
        self.resize(0);
        self.workers.clearAndFree(platform.allocator);
    }
};
