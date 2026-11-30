//! Compression of the chunks of a standalone file on several threads.
//!
//! The chunks of a file are independent, so they are compressed concurrently
//! through `std.Io` and written in order. The library itself stays single
//! threaded and free of global state; all concurrency lives here.
//!
//! Every thread takes the next chunk that nobody has taken, compresses it
//! and puts the result in its place; the caller writes the places out in
//! order. There are more places than threads, so a thread whose chunk is
//! done does not wait for the chunks before it to be written. Without that
//! slack, measured on 8 and on 24 processors, the threads stood idle for a
//! third of the time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const standalone = @import("standalone.zig");
const ChunkConfig = @import("chunk_config.zig").ChunkConfig;
const chunk_index = @import("chunk_index.zig");
const decisions = @import("decisions.zig");
const wrapped = @import("wrapped.zig");
const chunk_core = @import("decompress/chunk.zig");
const Progress = @import("progress.zig").Progress;
const Source = @import("io/source.zig").Source;
const WorkMemory = @import("work_memory.zig").WorkMemory;
const Diagnostics = errors.Diagnostics;

pub const Options = struct {
    diagnostics: ?*Diagnostics = null,
    /// See `standalone.CompressOptions.chunk_checksums`.
    chunk_checksums: bool = false,
    /// See `standalone.CompressOptions.index`.
    index: bool = true,
    /// See `standalone.CompressOptions.reuse_decisions`.
    reuse_decisions: bool = true,
    /// How many chunks are compressed at the same time, each on a thread of
    /// the `std.Io` implementation: fewer if it has fewer to give, and one
    /// after the other in the caller if it has none or if this is one. Up to
    /// `places_per_thread` times as many compressed chunks are held in
    /// memory, waiting for the chunks before them to be written.
    max_concurrent_chunks: usize = 8,
};

/// How many compressed chunks may wait to be written, per thread. Three gives
/// hybrid P+E CPUs enough slack that an efficiency-core straggler does not
/// stall performance cores waiting for an output place.
pub const places_per_thread = 3;

const cache_line = std.atomic.cache_line;

/// One thread's working memory, padded to a cache line so concurrent workers
/// do not false-share `WorkMemory` metadata.
const WorkSlot = struct {
    memory: WorkMemory align(cache_line),
};

pub const Error = errors.CompressError || std.Io.Cancelable;

/// Where one compressed chunk waits to be written: its bytes, or why it
/// failed. Padded to a cache line to prevent false sharing between workers
/// filling adjacent places and the writer draining the oldest place.
const Place = struct {
    out: std.Io.Writer.Allocating align(cache_line),
    result: errors.CompressError!void = {},
    diag: Diagnostics = .{},
    chunk_n: usize = 0,
    /// Set by the thread that compressed the chunk, cleared by the caller
    /// once it is written; guarded by the mutex of the job.
    done: bool = false,
};

/// Non-generic scheduler state shared by all `Job(T)` instantiations so queue
/// and condition-variable code is compiled once instead of once per number type.
const ChunkQueue = struct {
    io: std.Io,
    n_per_chunk: []const usize,
    places: []Place,
    mutex: std.Io.Mutex align(cache_line) = .init,
    room: std.Io.Condition = .init,
    compressed: std.Io.Condition = .init,
    decided: std.Io.Condition = .init,
    next: usize = 0,
    next_start: usize = 0,
    written: usize = 0,
    stopped: bool = false,

    const Claim = struct { index: usize, start: usize, len: usize };

    noinline fn take(q: *ChunkQueue) ?Claim {
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        while (!q.stopped and q.next < q.n_per_chunk.len and q.next >= q.written + q.places.len) {
            q.room.waitUncancelable(q.io, &q.mutex);
        }
        if (q.stopped or q.next == q.n_per_chunk.len) return null;
        const chunk_n = q.n_per_chunk[q.next];
        const claim: Claim = .{ .index = q.next, .start = q.next_start, .len = chunk_n };
        q.next += 1;
        q.next_start += chunk_n;
        return claim;
    }

    noinline fn markDone(q: *ChunkQueue, place: *Place) void {
        q.mutex.lockUncancelable(q.io);
        place.done = true;
        q.mutex.unlock(q.io);
        q.compressed.signal(q.io);
    }

    noinline fn awaitChunk(q: *ChunkQueue, index: usize) std.Io.Cancelable!*Place {
        const place = &q.places[index % q.places.len];
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        while (!place.done) try q.compressed.wait(q.io, &q.mutex);
        return place;
    }

    noinline fn release(q: *ChunkQueue, place: *Place) void {
        q.mutex.lockUncancelable(q.io);
        place.done = false;
        q.written += 1;
        q.mutex.unlock(q.io);
        q.room.signal(q.io);
    }

    noinline fn stop(q: *ChunkQueue) void {
        q.mutex.lockUncancelable(q.io);
        q.stopped = true;
        q.mutex.unlock(q.io);
        q.room.broadcast(q.io);
        q.decided.broadcast(q.io);
    }
};

/// What the threads of one call share.
fn Job(comptime T: type) type {
    return struct {
        file: *const standalone.FileCompressor,
        config: *const ChunkConfig,
        nums: []const T,
        /// The decisions chunks take over, if they do; its count of chunks
        /// gives the place in the file of the first chunk of the call.
        log: ?*standalone.DecisionLog(T),
        first_chunk: usize,
        q: ChunkQueue,

        const Self = @This();
        const Taken = struct { index: usize, nums: []const T };

        /// What a thread does: chunk after chunk until none is left.
        fn work(job: *Self, slot: *WorkSlot) void {
            const memory = &slot.memory;
            while (job.q.take()) |claim| {
                const place = &job.q.places[claim.index % job.q.places.len];
                place.result = job.compressChunk(.{ .index = claim.index, .nums = job.nums[claim.start..][0..claim.len] }, memory, place);
                job.q.markDone(place);
            }
        }

        /// Compresses one chunk into `place`. The working memory comes from
        /// `memory` and is recycled from one chunk to the next: mapping
        /// fresh pages every time costs a third of the time.
        fn compressChunk(job: *Self, taken: Taken, memory: *WorkMemory, place: *Place) errors.CompressError!void {
            place.out.clearRetainingCapacity();
            const gpa = memory.allocator();
            const k = job.first_chunk + taken.index;
            const is_head = job.log != null and decisions.isHead(k);
            const PublishCtx = struct {
                job: *Self,
                k: usize,
                published: bool = false,
                fn onDecision(ctx: *anyopaque, decision: ?standalone.DecisionLog(T).Decision) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.published = true;
                    self.job.publish(self.k, decision);
                }
            };
            var pub_ctx: PublishCtx = .{ .job = job, .k = k };
            const carry: wrapped.Carry(T) = if (job.log != null) .{
                .hint = job.awaitHint(k),
                .on_decision = if (is_head) .{ .ctx = &pub_ctx, .func = PublishCtx.onDecision } else null,
            } else .{};
            var chunk = job.file.chunkCompressorBorrowing(T, gpa, taken.nums, job.config, carry, &place.diag) catch |err| {
                // Nobody waits for a decision that will not come.
                if (is_head and !pub_ctx.published) job.publish(k, null);
                return err;
            };
            defer chunk.deinit();
            try place.out.ensureUnusedCapacity(chunk.sizeHint());
            try chunk.write(gpa, &place.out.writer);
        }

        /// The hint of chunk `k`, once the chunk it comes from has decided,
        /// or none if the job stops first.
        fn awaitHint(job: *Self, k: usize) ?standalone.DecisionLog(T).Decision {
            const log = job.log.?;
            job.q.mutex.lockUncancelable(job.q.io);
            defer job.q.mutex.unlock(job.q.io);
            while (!log.ready(k)) {
                if (job.q.stopped) return null;
                job.q.decided.waitUncancelable(job.q.io, &job.q.mutex);
            }
            return log.hint(k);
        }

        fn publish(job: *Self, k: usize, decision: ?standalone.DecisionLog(T).Decision) void {
            job.q.mutex.lockUncancelable(job.q.io);
            job.log.?.record(k, decision);
            job.q.mutex.unlock(job.q.io);
            job.q.decided.broadcast(job.q.io);
        }
    };
}

/// Like `standalone.compressInto`, with the chunks compressed concurrently.
/// `gpa` must be thread-safe. The paging of `config` decides how the numbers
/// are divided into chunks; the output is byte-for-byte what the sequential
/// function writes.
pub fn compressInto(
    comptime T: type,
    io: std.Io,
    gpa: Allocator,
    nums: []const T,
    config: *const ChunkConfig,
    writer: *std.Io.Writer,
    options: Options,
) Error!void {
    const diag = options.diagnostics;
    try config.validate(.of(T), diag);
    // Before the header: a refused call writes nothing.
    if (options.max_concurrent_chunks == 0) return errors.invalidArgument(diag, .zero_concurrent_chunks);
    const file: standalone.FileCompressor = .init(.{
        .n_hint = nums.len,
        .uniform_type = .of(T),
        .chunk_checksums = options.chunk_checksums,
        .extended_format = config.delta_spec.isExtension(),
    });
    try file.writeHeader(writer);
    var page_stack: [32]usize = undefined;
    const pages = try config.paging_spec.pageSizes(&page_stack, gpa, nums.len, diag);
    defer pages.deinit(gpa);
    var index: chunk_index.Builder = .init(file.headerSize());
    defer index.deinit(gpa);
    const use_decisions = options.reuse_decisions and pages.items.len > decisions.group_n;
    var log: standalone.DecisionLog(T) = .{};
    defer log.deinit(gpa);
    try compressChunksInto(T, io, gpa, &file, nums, pages.items, config, writer, if (options.index) &index else null, if (use_decisions) &log else null, options);
    try file.writeFooter(writer);
    if (options.index) try index.write(writer);
}

/// The memory of concurrent compression: working memory for every thread
/// and places for the compressed chunks. Kept from one call of
/// `compressChunksWith` to the next it is mapped once: a program that
/// compresses a stream piece by piece otherwise pays for the page faults of
/// fresh working memory with every piece.
pub const Slots = struct {
    gpa: Allocator,
    /// One per thread; its backing allocator is `gpa`.
    works: []WorkSlot,
    tasks: []std.Io.Future(void),
    places: []Place,

    /// For `max_concurrent_chunks` threads. `gpa` must be thread-safe and
    /// outlive the slots.
    pub fn init(gpa: Allocator, max_concurrent_chunks: usize) Allocator.Error!Slots {
        const works = try gpa.alloc(WorkSlot, max_concurrent_chunks);
        errdefer gpa.free(works);
        const tasks = try gpa.alloc(std.Io.Future(void), max_concurrent_chunks);
        errdefer gpa.free(tasks);
        const places = try gpa.alloc(Place, max_concurrent_chunks * places_per_thread);
        for (works) |*work| work.* = .{ .memory = .init(gpa) };
        for (places) |*place| place.* = .{ .out = .init(gpa) };
        return .{ .gpa = gpa, .works = works, .tasks = tasks, .places = places };
    }

    pub fn deinit(slots: *Slots) void {
        for (slots.works) |*work| work.memory.deinit();
        for (slots.places) |*place| place.out.deinit();
        slots.gpa.free(slots.works);
        slots.gpa.free(slots.tasks);
        slots.gpa.free(slots.places);
        slots.* = undefined;
    }
};

/// Compresses `nums` as chunks of the given sizes, concurrently, and writes
/// them in order: the part of a standalone file between its header and its
/// footer. `n_per_chunk` must sum to `nums.len`; `gpa` must be thread-safe.
/// Each chunk is recorded in `index`, if given, as it is written, and
/// takes over decisions through `log`, if given (see
/// `standalone.DecisionLog`).
pub fn compressChunksInto(
    comptime T: type,
    io: std.Io,
    gpa: Allocator,
    file: *const standalone.FileCompressor,
    nums: []const T,
    n_per_chunk: []const usize,
    config: *const ChunkConfig,
    writer: *std.Io.Writer,
    index: ?*chunk_index.Builder,
    log: ?*standalone.DecisionLog(T),
    options: Options,
) Error!void {
    if (options.max_concurrent_chunks == 0) return errors.invalidArgument(options.diagnostics, .zero_concurrent_chunks);
    var slots: Slots = try .init(gpa, @min(options.max_concurrent_chunks, @max(1, n_per_chunk.len)));
    defer slots.deinit();
    return compressChunksWith(T, io, &slots, file, nums, n_per_chunk, config, writer, index, log, options.diagnostics);
}

/// `compressChunksInto` with slots of the caller's, for at least one
/// thread, for calling it again and again, also after a call that failed.
/// A canceled call returns `error.Canceled` once its threads have finished
/// the chunks they were at.
pub fn compressChunksWith(
    comptime T: type,
    io: std.Io,
    slots: *Slots,
    file: *const standalone.FileCompressor,
    nums: []const T,
    n_per_chunk: []const usize,
    config: *const ChunkConfig,
    writer: *std.Io.Writer,
    index: ?*chunk_index.Builder,
    log: ?*standalone.DecisionLog(T),
    diag: ?*Diagnostics,
) Error!void {
    if (slots.works.len == 0) return errors.invalidArgument(diag, .zero_concurrent_chunks);
    // The log continues the count of the calls before for the same file,
    // and has room for every decision of this one before a thread starts.
    const first_chunk = if (log) |l| l.chunk_count else 0;
    if (log) |l| {
        try l.reserve(slots.gpa, first_chunk + n_per_chunk.len);
        l.chunk_count += n_per_chunk.len;
    }
    // A call that failed left the chunks it did not write in their places,
    // marked as done. No thread is running now, so nothing else looks.
    for (slots.places) |*place| {
        place.done = false;
        place.result = {};
        place.diag = .{};
    }
    var job: Job(T) = .{
        .file = file,
        .config = config,
        .nums = nums,
        .log = log,
        .first_chunk = first_chunk,
        .q = .{ .io = io, .n_per_chunk = n_per_chunk, .places = slots.places },
    };
    // A thread of its own for each, not `io.async`: that may run the task
    // on the spot, and a task returns only when every chunk is taken. Where
    // only one chunk could be compressed at a time, it is done here,
    // without a thread: that costs nothing, and lets the tool run under
    // tools that follow a program instruction by instruction, such as
    // Intel's emulator, which fail when a thread of Zig's own ends.
    const wanted_threads = @min(slots.works.len, n_per_chunk.len);
    var thread_n: usize = 0;
    while (wanted_threads > 1 and thread_n < wanted_threads) : (thread_n += 1) {
        slots.tasks[thread_n] = io.concurrent(Job(T).work, .{ &job, &slots.works[thread_n] }) catch break;
    }
    // The threads use the slots and `nums`: none may outlive this call.
    defer {
        job.q.stop();
        for (slots.tasks[0..thread_n]) |*task| task.await(io);
    }
    for (n_per_chunk, 0..) |chunk_n, chunk_i| {
        const place = if (thread_n > 0) try job.q.awaitChunk(chunk_i) else blk: {
            // No thread was to be had: one chunk after the other, here.
            const place = &slots.places[0];
            place.result = job.compressChunk(.{ .index = chunk_i, .nums = nums[job.q.next_start..][0..chunk_n] }, &slots.works[0].memory, place);
            job.q.next_start += chunk_n;
            break :blk place;
        };
        place.result catch |err| {
            // Running out of memory has no reason to report.
            if (diag) |d| if (place.diag.reason != .none) {
                d.* = place.diag;
            };
            return err;
        };
        try writer.writeAll(place.out.written());
        if (index) |builder| try builder.add(slots.gpa, place.out.written().len, chunk_n);
        if (thread_n > 0) job.q.release(place);
    }
}

/// Streams chunks of up to `chunk_n` numbers from `source` (`source.read([]T)`)
/// through a chunk-granularity ring buffer of `threads + 4` chunk slots,
/// overlapping reading, concurrent compression, and ordered writing.
/// On a single slot (or when `io` cannot spawn threads), reads and compresses
/// one chunk at a time in a single `chunk_n`-element buffer.
pub fn compressStreamWith(
    comptime T: type,
    io: std.Io,
    slots: *Slots,
    file: *const standalone.FileCompressor,
    chunk_n: usize,
    source: anytype,
    config: *const ChunkConfig,
    writer: *std.Io.Writer,
    index: ?*chunk_index.Builder,
    log: ?*standalone.DecisionLog(T),
    diag: ?*Diagnostics,
) (Error || @typeInfo(@TypeOf(source.read(@as([]T, &.{})))).error_union.error_set)!void {
    if (slots.works.len == 0) return errors.invalidArgument(diag, .zero_concurrent_chunks);
    const gpa = slots.gpa;
    const SourcePtr = @TypeOf(source);
    const SourceErr = @typeInfo(@TypeOf(source.read(@as([]T, &.{})))).error_union.error_set;

    if (slots.works.len <= 1) {
        const buf = try gpa.alloc(T, chunk_n);
        defer gpa.free(buf);
        const work_gpa = slots.works[0].memory.allocator();
        var k: usize = if (log) |l| l.chunk_count else 0;
        while (true) {
            const n = try source.read(buf);
            if (n == 0) break;
            if (log) |l| {
                try l.reserve(gpa, k + 1);
                l.chunk_count = k + 1;
            }
            const is_head = log != null and decisions.isHead(k);
            var made: ?standalone.DecisionLog(T).Decision = null;
            const carry: wrapped.Carry(T) = if (log) |l| .{ .hint = l.hint(k), .made = if (is_head) &made else null } else .{};
            var chunk = try file.chunkCompressorBorrowing(T, work_gpa, buf[0..n], config, carry, diag);
            defer chunk.deinit();
            if (is_head) log.?.record(k, made);
            const written = try chunk.writeCounted(work_gpa, writer);
            if (index) |builder| try builder.add(gpa, written, n);
            k += 1;
        }
        return;
    }

    const ring_n = slots.works.len + 4;
    const ring_storage = try gpa.alloc(T, std.math.mul(usize, ring_n, chunk_n) catch return error.OutOfMemory);
    defer gpa.free(ring_storage);
    const RingSlot = struct { chunk_index: usize = 0, len: usize = 0 };
    const ring_slots = try gpa.alloc(RingSlot, ring_n);
    defer gpa.free(ring_slots);
    const free_slots = try gpa.alloc(usize, ring_n);
    defer gpa.free(free_slots);
    const ready_queue = try gpa.alloc(usize, ring_n);
    defer gpa.free(ready_queue);
    for (0..ring_n) |i| free_slots[i] = ring_n - 1 - i;

    for (slots.places) |*place| {
        place.done = false;
        place.result = {};
        place.diag = .{};
        place.chunk_n = 0;
    }

    const first_chunk = if (log) |l| l.chunk_count else 0;

    const StreamJob = struct {
        io: std.Io,
        gpa: Allocator,
        file: *const standalone.FileCompressor,
        config: *const ChunkConfig,
        chunk_n: usize,
        source: SourcePtr,
        log: ?*standalone.DecisionLog(T),
        first_chunk: usize,
        places: []Place,
        ring_storage: []T,
        ring_slots: []RingSlot,
        free_slots: []usize,
        ready_queue: []usize,

        mutex: std.Io.Mutex align(cache_line) = .init,
        slot_free: std.Io.Condition = .init,
        chunk_ready: std.Io.Condition = .init,
        room: std.Io.Condition = .init,
        compressed: std.Io.Condition = .init,
        decided: std.Io.Condition = .init,
        free_count: usize,
        ready_head: usize = 0,
        ready_len: usize = 0,
        read_count: usize = 0,
        written: usize = 0,
        eof: bool = false,
        stopped: bool = false,
        read_err: ?SourceErr = null,
        alloc_err: ?Allocator.Error = null,

        const Self = @This();
        const Taken = struct { index: usize, slot_id: usize, nums: []const T };

        fn ringBuf(self: *Self, slot_id: usize) []T {
            return self.ring_storage[slot_id * self.chunk_n ..][0..self.chunk_n];
        }

        fn readLoop(self: *Self) void {
            while (true) {
                self.mutex.lockUncancelable(self.io);
                while (!self.stopped and self.free_count == 0) {
                    self.slot_free.waitUncancelable(self.io, &self.mutex);
                }
                if (self.stopped) {
                    self.mutex.unlock(self.io);
                    return;
                }
                self.free_count -= 1;
                const slot_id = self.free_slots[self.free_count];
                self.mutex.unlock(self.io);

                const buf = self.ringBuf(slot_id);
                const n = self.source.read(buf) catch |err| {
                    self.mutex.lockUncancelable(self.io);
                    self.read_err = err;
                    self.eof = true;
                    self.stopped = true;
                    self.mutex.unlock(self.io);
                    self.broadcastAll();
                    return;
                };

                self.mutex.lockUncancelable(self.io);
                if (n == 0) {
                    self.free_slots[self.free_count] = slot_id;
                    self.free_count += 1;
                    self.eof = true;
                    self.mutex.unlock(self.io);
                    self.chunk_ready.broadcast(self.io);
                    self.compressed.broadcast(self.io);
                    return;
                }
                const idx = self.read_count;
                if (self.log) |l| {
                    l.reserve(self.gpa, self.first_chunk + idx + 1) catch |err| {
                        self.free_slots[self.free_count] = slot_id;
                        self.free_count += 1;
                        self.alloc_err = err;
                        self.eof = true;
                        self.stopped = true;
                        self.mutex.unlock(self.io);
                        self.broadcastAll();
                        return;
                    };
                    l.chunk_count = self.first_chunk + idx + 1;
                }
                self.read_count = idx + 1;
                self.ring_slots[slot_id] = .{ .chunk_index = idx, .len = n };
                self.ready_queue[(self.ready_head + self.ready_len) % self.ready_queue.len] = slot_id;
                self.ready_len += 1;
                self.mutex.unlock(self.io);
                self.chunk_ready.signal(self.io);
            }
        }

        fn work(self: *Self, slot: *WorkSlot) void {
            const memory = &slot.memory;
            while (self.take()) |taken| {
                const place = &self.places[taken.index % self.places.len];
                place.result = self.compressChunk(taken, memory, place);
                place.chunk_n = taken.nums.len;
                self.mutex.lockUncancelable(self.io);
                self.free_slots[self.free_count] = taken.slot_id;
                self.free_count += 1;
                place.done = true;
                self.mutex.unlock(self.io);
                self.slot_free.signal(self.io);
                self.compressed.signal(self.io);
            }
        }

        fn take(self: *Self) ?Taken {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (!self.stopped) {
                if (self.ready_len == 0) {
                    if (self.eof) return null;
                    self.chunk_ready.waitUncancelable(self.io, &self.mutex);
                    continue;
                }
                const slot_id = self.ready_queue[self.ready_head];
                const idx = self.ring_slots[slot_id].chunk_index;
                if (idx >= self.written + self.places.len) {
                    self.room.waitUncancelable(self.io, &self.mutex);
                    continue;
                }
                self.ready_head = (self.ready_head + 1) % self.ready_queue.len;
                self.ready_len -= 1;
                return .{ .index = idx, .slot_id = slot_id, .nums = self.ringBuf(slot_id)[0..self.ring_slots[slot_id].len] };
            }
            return null;
        }

        fn compressChunk(self: *Self, taken: Taken, memory: *WorkMemory, place: *Place) errors.CompressError!void {
            place.out.clearRetainingCapacity();
            const work_gpa = memory.allocator();
            const k = self.first_chunk + taken.index;
            const is_head = self.log != null and decisions.isHead(k);
            const PublishCtx = struct {
                job: *Self,
                k: usize,
                published: bool = false,
                fn onDecision(ctx: *anyopaque, decision: ?standalone.DecisionLog(T).Decision) void {
                    const p: *@This() = @ptrCast(@alignCast(ctx));
                    p.published = true;
                    p.job.publish(p.k, decision);
                }
            };
            var pub_ctx: PublishCtx = .{ .job = self, .k = k };
            const carry: wrapped.Carry(T) = if (self.log != null) .{
                .hint = self.awaitHint(k),
                .on_decision = if (is_head) .{ .ctx = &pub_ctx, .func = PublishCtx.onDecision } else null,
            } else .{};
            var chunk = self.file.chunkCompressorBorrowing(T, work_gpa, taken.nums, self.config, carry, &place.diag) catch |err| {
                if (is_head and !pub_ctx.published) self.publish(k, null);
                return err;
            };
            defer chunk.deinit();
            try place.out.ensureUnusedCapacity(chunk.sizeHint());
            try chunk.write(work_gpa, &place.out.writer);
        }

        fn awaitHint(self: *Self, k: usize) ?standalone.DecisionLog(T).Decision {
            const l = self.log.?;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (!l.ready(k)) {
                if (self.stopped) return null;
                self.decided.waitUncancelable(self.io, &self.mutex);
            }
            return l.hint(k);
        }

        fn publish(self: *Self, k: usize, decision: ?standalone.DecisionLog(T).Decision) void {
            self.mutex.lockUncancelable(self.io);
            self.log.?.record(k, decision);
            self.mutex.unlock(self.io);
            self.decided.broadcast(self.io);
        }

        fn broadcastAll(self: *Self) void {
            self.slot_free.broadcast(self.io);
            self.chunk_ready.broadcast(self.io);
            self.room.broadcast(self.io);
            self.compressed.broadcast(self.io);
            self.decided.broadcast(self.io);
        }

        fn stop(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.stopped = true;
            self.mutex.unlock(self.io);
            self.broadcastAll();
        }
    };

    var job: StreamJob = .{
        .io = io,
        .gpa = gpa,
        .file = file,
        .config = config,
        .chunk_n = chunk_n,
        .source = source,
        .log = log,
        .first_chunk = first_chunk,
        .places = slots.places,
        .ring_storage = ring_storage,
        .ring_slots = ring_slots,
        .free_slots = free_slots,
        .ready_queue = ready_queue,
        .free_count = ring_n,
    };

    var reader_task: ?std.Io.Future(void) = io.concurrent(StreamJob.readLoop, .{&job}) catch null;
    var thread_n: usize = 0;
    if (reader_task != null) {
        while (thread_n < slots.works.len) : (thread_n += 1) {
            slots.tasks[thread_n] = io.concurrent(StreamJob.work, .{ &job, &slots.works[thread_n] }) catch break;
        }
    }
    defer {
        job.stop();
        if (reader_task) |*rt| rt.await(io);
        for (slots.tasks[0..thread_n]) |*task| task.await(io);
    }

    if (reader_task == null or thread_n == 0) {
        // Unable to spawn reader + workers: stop any spawned reader and run sequentially.
        if (reader_task) |*rt| {
            job.stop();
            rt.await(io);
            reader_task = null;
        }
        const buf = ring_storage[0..chunk_n];
        const work_gpa = slots.works[0].memory.allocator();
        var k: usize = first_chunk;
        while (true) {
            const n = try source.read(buf);
            if (n == 0) break;
            if (log) |l| {
                try l.reserve(gpa, k + 1);
                l.chunk_count = k + 1;
            }
            const is_head = log != null and decisions.isHead(k);
            var made: ?standalone.DecisionLog(T).Decision = null;
            const carry: wrapped.Carry(T) = if (log) |l| .{ .hint = l.hint(k), .made = if (is_head) &made else null } else .{};
            var chunk = try file.chunkCompressorBorrowing(T, work_gpa, buf[0..n], config, carry, diag);
            defer chunk.deinit();
            if (is_head) log.?.record(k, made);
            const written = try chunk.writeCounted(work_gpa, writer);
            if (index) |builder| try builder.add(gpa, written, n);
            k += 1;
        }
        return;
    }

    var chunk_i: usize = 0;
    while (true) : (chunk_i += 1) {
        const place = &slots.places[chunk_i % slots.places.len];
        job.mutex.lockUncancelable(io);
        while (!place.done and !(job.eof and chunk_i >= job.read_count) and !job.stopped) {
            job.compressed.wait(io, &job.mutex) catch |err| {
                job.mutex.unlock(io);
                return err;
            };
        }
        const done = place.done;
        const read_err = job.read_err;
        const alloc_err = job.alloc_err;
        const eof_done = !done and job.eof and chunk_i >= job.read_count;
        job.mutex.unlock(io);

        if (read_err) |err| return err;
        if (alloc_err) |err| return err;
        if (eof_done) break;
        if (!done) break;

        place.result catch |err| {
            if (diag) |d| if (place.diag.reason != .none) {
                d.* = place.diag;
            };
            return err;
        };
        try writer.writeAll(place.out.written());
        if (index) |builder| try builder.add(gpa, place.out.written().len, place.chunk_n);
        job.mutex.lockUncancelable(io);
        place.done = false;
        job.written += 1;
        job.mutex.unlock(io);
        job.room.signal(io);
    }
}

/// Like `standalone.compress`, with the chunks compressed concurrently.
/// `gpa` must be thread-safe. The caller owns the result.
pub fn compress(comptime T: type, io: std.Io, gpa: Allocator, nums: []const T, config: *const ChunkConfig, options: Options) Error![]u8 {
    // Room for a ratio of two up front: growing the output by reallocation
    // is done by one thread while the others wait to hand in their chunks.
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, standalone.guarantee.headerSize(.{ .chunk_checksums = options.chunk_checksums }) + nums.len * @sizeOf(T) / 2);
    defer out.deinit();
    compressInto(T, io, gpa, nums, config, &out.writer, options) catch |err| switch (err) {
        // The only way an allocating writer fails.
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };
    return out.toOwnedSlice();
}

pub const DecompressOptions = struct {
    diagnostics: ?*Diagnostics = null,
    /// How many chunks are decoded at the same time: on the caller and on
    /// threads of the `std.Io` implementation, as many as it gives.
    max_concurrent_chunks: usize = 8,
};

pub const DecompressError = standalone.DecompressError;

/// Like `standalone.decompressInto`, with the chunks decoded concurrently
/// where the file has a chunk index; without one, one after the other.
/// `gpa` must be thread-safe.
pub fn decompressInto(comptime T: type, io: std.Io, gpa: Allocator, src_bytes: []const u8, dst: []T, options: DecompressOptions) errors.DecompressError!Progress {
    const diag = options.diagnostics;
    if (options.max_concurrent_chunks == 0) return errors.invalidArgument(diag, .zero_concurrent_chunks);
    const index = try standalone.readIndex(src_bytes, .{ .diagnostics = diag }) orelse
        return standalone.decompressInto(T, gpa, src_bytes, dst, .{ .diagnostics = diag });
    const n = @min(dst.len, index.numberCount());
    try decompressIndexed(T, io, gpa, src_bytes, index, dst[0..n], options);
    return .{ .n_processed = n, .finished = n == index.numberCount() };
}

/// Like `standalone.decompress`, with the chunks decoded concurrently where
/// the file has a chunk index. `gpa` must be thread-safe. The caller owns
/// the result.
pub fn decompress(comptime T: type, io: std.Io, gpa: Allocator, src_bytes: []const u8, limit: std.Io.Limit, options: DecompressOptions) DecompressError![]T {
    const diag = options.diagnostics;
    if (options.max_concurrent_chunks == 0) return errors.invalidArgument(diag, .zero_concurrent_chunks);
    const index = try standalone.readIndex(src_bytes, .{ .diagnostics = diag }) orelse
        return standalone.decompress(T, gpa, src_bytes, limit, .{ .diagnostics = diag });
    // Nothing is allocated for numbers beyond the limit.
    const total = index.numberCount();
    if (total > (limit.toInt() orelse std.math.maxInt(usize))) {
        Diagnostics.set(diag, .limit_exceeded, null);
        return error.OutputLimitExceeded;
    }
    const nums = try gpa.alloc(T, @intCast(total));
    errdefer gpa.free(nums);
    try decompressIndexed(T, io, gpa, src_bytes, index, nums, options);
    return nums;
}

/// Working memory and tasks kept across concurrent decompression rounds,
/// so `WorkMemory` slabs stay mapped between rounds.
pub const DecompressSlots = struct {
    gpa: Allocator,
    works: []WorkSlot,
    tasks: []std.Io.Future(void),

    /// For `max_concurrent_chunks` threads. `gpa` must be thread-safe and
    /// outlive the slots.
    pub fn init(gpa: Allocator, max_concurrent_chunks: usize) Allocator.Error!DecompressSlots {
        const works = try gpa.alloc(WorkSlot, max_concurrent_chunks);
        errdefer gpa.free(works);
        const tasks = try gpa.alloc(std.Io.Future(void), max_concurrent_chunks);
        for (works) |*work| work.* = .{ .memory = .init(gpa) };
        return .{ .gpa = gpa, .works = works, .tasks = tasks };
    }

    pub fn deinit(slots: *DecompressSlots) void {
        for (slots.works) |*work| work.memory.deinit();
        slots.gpa.free(slots.works);
        slots.gpa.free(slots.tasks);
        slots.* = undefined;
    }
};

/// Decodes the first `dst.len` numbers of a file with `index`: the chunks
/// that fit whole concurrently, then the part of the one that does not.
fn decompressIndexed(comptime T: type, io: std.Io, gpa: Allocator, src_bytes: []const u8, index: chunk_index.Index, dst: []T, options: DecompressOptions) errors.DecompressError!void {
    var src: Source = .initSlice(src_bytes);
    const file = try standalone.FileDecompressor.init(&src, options.diagnostics);
    var whole: usize = 0;
    while (whole < index.chunkCount() and index.entry(whole + 1).first <= dst.len) whole += 1;
    const done: usize = @intCast(index.entry(whole).first);
    try decompressChunks(T, io, gpa, &file, src_bytes, 0, index, 0, whole, dst[0..done], options);
    if (done < dst.len) {
        const start = index.entry(whole);
        const end = index.entry(whole + 1);
        const chunk_bytes = src_bytes[@intCast(start.offset)..@intCast(end.offset)];
        var chunk_src: Source = .initSlice(chunk_bytes);
        var work: WorkMemory = .init(gpa);
        defer work.deinit();
        const chunk_gpa = work.allocator();
        var scratch: chunk_core.PageScratch = undefined;
        const take = dst.len - done;
        var chunk = (file.chunkDecompressorWithScratch(T, chunk_gpa, &scratch, &chunk_src, take, options.diagnostics) catch |err| return standalone.inIndexedChunk(options.diagnostics, whole, start.offset, err)) orelse
            return standalone.inIndexedChunk(options.diagnostics, whole, start.offset, errors.corruptionAt(options.diagnostics, .invalid_index, 0));
        defer chunk.deinit(chunk_gpa);
        if (chunk.n != end.first - start.first) return standalone.inIndexedChunk(options.diagnostics, whole, start.offset, errors.corruptionAt(options.diagnostics, .invalid_index, 0));
        standalone.readPart(T, &chunk, 0, dst[done..]) catch |err| return standalone.inIndexedChunk(options.diagnostics, whole, start.offset, err);
    }
}

/// Decodes chunks `first_chunk` to `end_chunk` of a file with `index` into
/// `dst`, which starts with the first number of `first_chunk`. `src_bytes`
/// holds the bytes of the file from `src_offset` on, at least those of the
/// chunks. Up to `options.max_concurrent_chunks` at a time, the caller
/// taking its share. If several fail, the error is that of the first among
/// them in the file.
pub fn decompressChunks(
    comptime T: type,
    io: std.Io,
    gpa: Allocator,
    file: *const standalone.FileDecompressor,
    src_bytes: []const u8,
    src_offset: u64,
    index: chunk_index.Index,
    first_chunk: usize,
    end_chunk: usize,
    dst: []T,
    options: DecompressOptions,
) errors.DecompressError!void {
    if (options.max_concurrent_chunks == 0) return errors.invalidArgument(options.diagnostics, .zero_concurrent_chunks);
    const workers = @min(options.max_concurrent_chunks, @max(1, end_chunk - first_chunk));
    const stack_workers = 16;
    if (workers <= stack_workers) {
        var work_buf: [stack_workers]WorkSlot = undefined;
        var task_buf: [stack_workers]std.Io.Future(void) = undefined;
        for (work_buf[0..workers]) |*work| work.* = .{ .memory = .init(gpa) };
        defer for (work_buf[0..workers]) |*work| work.memory.deinit();
        var slots: DecompressSlots = .{ .gpa = gpa, .works = work_buf[0..workers], .tasks = task_buf[0..workers] };
        return decompressChunksWith(T, io, &slots, file, src_bytes, src_offset, index, first_chunk, end_chunk, dst, options.diagnostics);
    }
    var slots: DecompressSlots = try .init(gpa, workers);
    defer slots.deinit();
    return decompressChunksWith(T, io, &slots, file, src_bytes, src_offset, index, first_chunk, end_chunk, dst, options.diagnostics);
}

/// `decompressChunks` reusing `slots` across rounds of chunks.
pub fn decompressChunksWith(
    comptime T: type,
    io: std.Io,
    slots: *DecompressSlots,
    file: *const standalone.FileDecompressor,
    src_bytes: []const u8,
    src_offset: u64,
    index: chunk_index.Index,
    first_chunk: usize,
    end_chunk: usize,
    dst: []T,
    diag: ?*Diagnostics,
) errors.DecompressError!void {
    if (slots.works.len == 0) return errors.invalidArgument(diag, .zero_concurrent_chunks);
    std.debug.assert(first_chunk <= end_chunk and end_chunk <= index.chunkCount());
    const bytes_ok = index.entry(first_chunk).offset >= src_offset and index.entry(end_chunk).offset - src_offset <= src_bytes.len;
    if (!bytes_ok or dst.len != index.entry(end_chunk).first - index.entry(first_chunk).first) {
        return errors.invalidArgument(diag, .destination_length);
    }
    const n_chunks = end_chunk - first_chunk;
    if (n_chunks == 0) return;
    // Chunks decoded two at a time (`standalone.pair_decoding`) where there
    // are more chunks than threads: each thread handles pairs cleanly and
    // any odd tail is decoded on its own.
    const step: usize = if (standalone.pair_decoding and n_chunks > slots.works.len) 2 else 1;
    var job: DecodeJob(T) = .{ .io = io, .gpa = slots.gpa, .file = file, .src_bytes = src_bytes, .src_offset = src_offset, .index = index, .first_chunk = first_chunk, .end_chunk = end_chunk, .dst = dst, .step = step };
    const units = (n_chunks + step - 1) / step;
    const helpers_wanted = @min(slots.works.len, units) -| 1;
    var helper_n: usize = 0;
    while (helper_n < @min(helpers_wanted, max_decode_helpers)) : (helper_n += 1) {
        slots.tasks[helper_n] = io.concurrent(DecodeJob(T).work, .{ &job, &slots.works[helper_n + 1] }) catch break;
    }
    job.work(&slots.works[0]);
    for (slots.tasks[0..helper_n]) |*task| task.await(io);
    if (job.failed_chunk != std.math.maxInt(usize)) {
        if (diag) |d| d.* = job.failed_diag;
        return job.failed_err;
    }
}

/// The most threads that help a call of `decompressChunks`.
const max_decode_helpers = 255;

fn DecodeJob(comptime T: type) type {
    return struct {
        io: std.Io,
        gpa: Allocator,
        file: *const standalone.FileDecompressor,
        src_bytes: []const u8,
        src_offset: u64,
        index: chunk_index.Index,
        first_chunk: usize,
        end_chunk: usize,
        dst: []T,
        /// The chunks a thread takes at a time: 1, or 2 decoded together.
        step: usize,
        next: std.atomic.Value(usize) align(cache_line) = .init(0),
        mutex: std.Io.Mutex align(cache_line) = .init,
        /// The first chunk in the file that failed, its error and reason.
        failed_chunk: usize = std.math.maxInt(usize),
        failed_err: errors.DecompressError = undefined,
        failed_diag: Diagnostics = .{},

        const Self = @This();

        fn work(job: *Self, slot: *WorkSlot) void {
            const memory = &slot.memory;
            var scratch_a: chunk_core.PageScratch = undefined;
            var scratch_b: if (standalone.pair_decoding) chunk_core.PageScratch else void = undefined;
            while (true) {
                const i = job.first_chunk + job.step * job.next.fetchAdd(1, .monotonic);
                if (i >= job.end_chunk) return;
                if (comptime standalone.pair_decoding) {
                    if (job.step == 2 and i + 1 < job.end_chunk) {
                        const offsets = [3]u64{ job.index.entry(i).offset, job.index.entry(i + 1).offset, job.index.entry(i + 2).offset };
                        // The bytes of the job start at `src_offset` of the file.
                        const bytes = job.src_bytes[0..@intCast(offsets[2] - job.src_offset)];
                        if (standalone.decompressChunkPairAtWithScratch(T, memory.allocator(), job.file, bytes, job.src_offset, offsets, job.numbers(i), job.numbers(i + 1), .where_gains, &scratch_a, &scratch_b)) continue else |_| {}
                        // A failure is told one chunk at a time, as without pairs.
                        job.decodeOne(i, memory, &scratch_a);
                        job.decodeOne(i + 1, memory, &scratch_a);
                        continue;
                    }
                }
                job.decodeOne(i, memory, &scratch_a);
            }
        }

        /// The numbers of chunk `i` in `dst`.
        fn numbers(job: *Self, i: usize) []T {
            const base = job.index.entry(job.first_chunk).first;
            return job.dst[@intCast(job.index.entry(i).first - base)..@intCast(job.index.entry(i + 1).first - base)];
        }

        fn decodeOne(job: *Self, i: usize, memory: *WorkMemory, scratch: *chunk_core.PageScratch) void {
            const start = job.index.entry(i);
            const end = job.index.entry(i + 1);
            const chunk = job.src_bytes[@intCast(start.offset - job.src_offset)..@intCast(end.offset - job.src_offset)];
            var diag: Diagnostics = .{};
            standalone.decompressChunkWithScratch(T, memory.allocator(), scratch, job.file, chunk, job.numbers(i), &diag) catch |err| {
                standalone.locateIndexedChunk(&diag, i, start.offset);
                job.fail(i, err, diag);
            };
        }

        fn fail(job: *Self, chunk: usize, err: errors.DecompressError, diag: Diagnostics) void {
            job.mutex.lockUncancelable(job.io);
            defer job.mutex.unlock(job.io);
            if (chunk >= job.failed_chunk) return;
            job.failed_chunk = chunk;
            job.failed_err = err;
            job.failed_diag = diag;
        }
    };
}
