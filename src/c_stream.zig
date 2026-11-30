//! Streaming standalone files through the C interface: a compressor that
//! takes the numbers piece by piece and hands the file to the program's
//! write function chunk by chunk, and a decompressor that pulls the file
//! from the program's read function and returns as many numbers as asked
//! for at a time. Neither holds more than a chunk (and, with threads, a few
//! chunks per thread) in memory.

const std = @import("std");
const c_api = @import("c_api.zig");
const c_io = @import("c_io.zig");
const constants = @import("constants.zig");
const errors = @import("errors.zig");
const standalone = @import("standalone.zig");
const parallel = @import("parallel.zig");
const chunk_core = @import("decompress/chunk.zig");
const chunk_index = @import("chunk_index.zig");
const NumberType = @import("number.zig").NumberType;
const Source = @import("io/source.zig").Source;
const WorkMemory = @import("work_memory.zig").WorkMemory;
const Status = c_api.Status;
const Span = c_api.Span;
const full_batch_n = constants.full_batch_n;
const gpa = c_api.work_allocator;

/// The buffer between the codec and the program's functions.
const io_buffer_len = 64 * 1024;

/// What a compressor handle points at; the rest of the state, which
/// depends on the number type, lies around it.
const Header = struct {
    number_type: NumberType,
};

const State = union(enum) {
    open,
    finished,
    /// The file the program received is broken off; every call returns
    /// this again.
    failed: struct { status: Status, diag: errors.Diagnostics },
};

fn CompressorOf(comptime T: type) type {
    return struct {
        header: Header = .{ .number_type = .of(T) },
        settings: c_api.Settings,
        file: standalone.FileCompressor,
        threaded: std.Io.Threaded,
        slots: parallel.Slots,
        index: chunk_index.Builder,
        log: standalone.DecisionLog(T) = .{},
        out: c_io.CallbackWriter,
        state: State = .open,
        threads_warmed: bool = false,
        buffer: [io_buffer_len]u8,

        const Self = @This();

        fn create(settings: c_api.Settings, n_hint: u64, target: c_api.Writer) std.mem.Allocator.Error!*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            const file: standalone.FileCompressor = .init(.{
                .n_hint = n_hint,
                .uniform_type = .of(T),
                .chunk_checksums = settings.options.chunk_checksums,
                .extended_format = settings.config.delta_spec.isExtension(),
            });
            self.* = .{
                .settings = settings,
                .file = file,
                .threaded = c_io.threadedIo(settings.threads),
                .slots = try .init(gpa, settings.threads),
                .index = .init(file.headerSize()),
                .out = undefined,
                .buffer = undefined,
            };
            self.out = .init(target, &self.buffer);
            // Into the buffer, which holds it: the program receives it with
            // the first chunks or at the end.
            self.file.writeHeader(&self.out.interface) catch unreachable;
            return self;
        }

        fn destroy(self: *Self) void {
            self.threaded.deinit();
            self.slots.deinit();
            self.index.deinit(gpa);
            self.log.deinit(gpa);
            gpa.destroy(self);
        }

        fn write(self: *Self, nums: ?*const anyopaque, n: usize, diag: *errors.Diagnostics) Status {
            switch (self.state) {
                .open => {},
                .finished => return .invalid_argument,
                .failed => |failed| {
                    diag.* = failed.diag;
                    return failed.status;
                },
            }
            const span = Span.of(nums, n, @sizeOf(T), @alignOf(T)) orelse return .invalid_argument;
            if (n == 0) return .ok;
            return self.settle(self.compress(span.numbers(T), diag), diag);
        }

        fn compress(self: *Self, nums: []const T, diag: *errors.Diagnostics) Status {
            var page_stack: [32]usize = undefined;
            const pages = self.settings.config.paging_spec.pageSizes(&page_stack, gpa, nums.len, diag) catch |err| return compressStatus(err);
            defer pages.deinit(gpa);
            var shield: ?c_io.SignalShield = null;
            if (self.settings.threads > 1 and pages.items.len > 1) {
                if (self.settings.threads <= c_io.max_warm_threads) {
                    if (!self.threads_warmed) {
                        c_io.warmThreads(&self.threaded, self.settings.threads);
                        self.threads_warmed = true;
                    }
                } else {
                    shield = .raise();
                }
            }
            defer if (shield) |*s| s.lower();
            self.out.shield = if (shield) |*s| s else null;
            defer self.out.shield = null;
            const index = if (self.settings.options.index) &self.index else null;
            const log = if (self.settings.options.reuse_decisions) &self.log else null;
            parallel.compressChunksWith(T, self.threaded.io(), &self.slots, &self.file, nums, pages.items, &self.settings.config, &self.out.interface, index, log, diag) catch |err| return compressStatus(err);
            self.out.interface.flush() catch return .io_error;
            return .ok;
        }

        fn finish(self: *Self, diag: *errors.Diagnostics) Status {
            switch (self.state) {
                .open => {},
                .finished => return .invalid_argument,
                .failed => |failed| {
                    diag.* = failed.diag;
                    return failed.status;
                },
            }
            const status: Status = status: {
                self.file.writeFooter(&self.out.interface) catch |err| break :status compressStatus(err);
                if (self.settings.options.index) self.index.write(&self.out.interface) catch break :status .io_error;
                self.out.interface.flush() catch break :status .io_error;
                break :status .ok;
            };
            if (status == .ok) self.state = .finished;
            return self.settle(status, diag);
        }

        /// A call that fails leaves the file broken off.
        fn settle(self: *Self, status: Status, diag: *const errors.Diagnostics) Status {
            if (status != .ok) self.state = .{ .failed = .{ .status = status, .diag = diag.* } };
            return status;
        }
    };
}

fn compressStatus(err: parallel.Error) Status {
    return switch (err) {
        error.InvalidArgument => .invalid_argument,
        error.OutOfMemory => .out_of_memory,
        // The only way the program's writer fails.
        error.WriteFailed => .io_error,
        // Nothing here cancels.
        error.Canceled => unreachable,
    };
}

fn headerOf(handle: ?*c_api.Compressor) ?*Header {
    return @ptrCast(@alignCast(handle orelse return null));
}

/// Starts a standalone file of `number_type` numbers, `n_hint` of them if
/// known (0 if not), written to `writer`. The header is passed on with the
/// first chunks.
pub const pcodec_compressor_new = c_api.Settled(impl_compressor_new).function;

fn impl_compressor_new(
    number_type: u8,
    config: ?*const c_api.Config,
    n_hint: u64,
    writer: ?*const c_api.Writer,
    out: ?*?*c_api.Compressor,
    diag: *errors.Diagnostics,
) Status {
    const result = out orelse return .invalid_argument;
    result.* = null;
    const settings = c_api.readSettings(config) orelse return .invalid_argument;
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    const target = (writer orelse return .invalid_argument).*;
    if (target.write == null) return .invalid_argument;
    settings.config.validate(tag, diag) catch return .invalid_argument;
    switch (tag) {
        inline else => |known| {
            const compressor = CompressorOf(known.Type()).create(settings, n_hint, target) catch return .out_of_memory;
            result.* = @ptrCast(&compressor.header);
            return .ok;
        },
    }
}

/// Compresses `n` more numbers as chunks of up to `max_page_n` and passes
/// them to the write function before returning.
pub const pcodec_compressor_write = c_api.Settled(impl_compressor_write).function;

fn impl_compressor_write(handle: ?*c_api.Compressor, nums: ?*const anyopaque, n: usize, diag: *errors.Diagnostics) Status {
    const header = headerOf(handle) orelse return .invalid_argument;
    switch (header.number_type) {
        inline else => |known| {
            const C = CompressorOf(known.Type());
            const compressor: *C = @alignCast(@fieldParentPtr("header", header));
            return compressor.write(nums, n, diag);
        },
    }
}

/// Ends the file: its termination byte and chunk index.
pub const pcodec_compressor_finish = c_api.Settled(impl_compressor_finish).function;

fn impl_compressor_finish(handle: ?*c_api.Compressor, diag: *errors.Diagnostics) Status {
    const header = headerOf(handle) orelse return .invalid_argument;
    switch (header.number_type) {
        inline else => |known| {
            const C = CompressorOf(known.Type());
            const compressor: *C = @alignCast(@fieldParentPtr("header", header));
            return compressor.finish(diag);
        },
    }
}

pub fn pcodec_compressor_free(handle: ?*c_api.Compressor) callconv(.c) void {
    const header = headerOf(handle) orelse return;
    switch (header.number_type) {
        inline else => |known| {
            const C = CompressorOf(known.Type());
            const compressor: *C = @alignCast(@fieldParentPtr("header", header));
            compressor.destroy();
        },
    }
}

/// The chunk being read, stored inline inside `Decompressor` to avoid a heap
/// allocation per chunk.
const OpenChunk = union(NumberType) {
    u32: standalone.ChunkDecompressor(u32),
    u64: standalone.ChunkDecompressor(u64),
    i32: standalone.ChunkDecompressor(i32),
    i64: standalone.ChunkDecompressor(i64),
    f32: standalone.ChunkDecompressor(f32),
    f64: standalone.ChunkDecompressor(f64),
    u16: standalone.ChunkDecompressor(u16),
    i16: standalone.ChunkDecompressor(i16),
    f16: standalone.ChunkDecompressor(f16),
    u8: standalone.ChunkDecompressor(u8),
    i8: standalone.ChunkDecompressor(i8),

    fn as(chunk: *OpenChunk, comptime T: type) *standalone.ChunkDecompressor(T) {
        const tag = comptime NumberType.of(T);
        std.debug.assert(std.meta.activeTag(chunk.*) == tag);
        return &@field(chunk.*, @tagName(tag));
    }

    fn deinit(chunk: *OpenChunk, memory: std.mem.Allocator) void {
        switch (chunk.*) {
            inline else => |*decompressor| decompressor.deinit(memory),
        }
    }
};

const Decompressor = struct {
    /// The memory of the decoders of the chunks, recycled from one to the
    /// next.
    work: WorkMemory,
    reader: c_io.CallbackReader,
    source: Source,
    file: standalone.FileDecompressor,
    diag: errors.Diagnostics = .{},
    chunk: ?OpenChunk = null,
    /// Numbers decoded from the last batch of a chunk that the program has
    /// not taken yet: a read that wants fewer than a batch.
    spare: [full_batch_n]u64 = undefined,
    spare_type: NumberType = .u64,
    spare_start: usize = 0,
    spare_end: usize = 0,
    /// The chunks read to their end: the number of the chunk being read.
    chunks_done: u64 = 0,
    /// The termination byte has been read.
    finished: bool = false,
    /// The stream is broken: every call returns this again.
    failed: ?Status = null,
    buffer: [io_buffer_len]u8 = undefined,
    scratch: chunk_core.PageScratch = undefined,

    fn spareAs(self: *Decompressor, comptime T: type) []T {
        return @as([*]T, @ptrCast(&self.spare))[0..full_batch_n];
    }

    fn dropChunk(self: *Decompressor) void {
        if (self.chunk) |*chunk| chunk.deinit(self.work.allocator());
        self.chunk = null;
    }

    fn status(self: *Decompressor, err: errors.DecompressError) Status {
        if (!self.finished) errors.locateChunk(&self.diag, self.chunks_done);
        return c_api.decompressStatus(err, self.diag.reason);
    }

    /// The chunk being read is read to its end.
    fn endChunk(self: *Decompressor) void {
        self.dropChunk();
        self.chunks_done += 1;
    }

    /// The type of what `read` returns next, or null at the end.
    fn nextType(self: *Decompressor) errors.DecompressError!?NumberType {
        if (self.spare_start < self.spare_end) return self.spare_type;
        if (self.chunk) |chunk| return std.meta.activeTag(chunk);
        if (self.finished) return null;
        if (self.file.uniform_type) |uniform| {
            // The termination byte may come next all the same.
            return if (try self.file.peekNumberType(&self.source, &self.diag) == null) null else uniform;
        }
        return self.file.peekNumberType(&self.source, &self.diag);
    }

    /// Reads into `dst` until it is full or the file ends; `done` counts
    /// what was written, also when it fails.
    fn readAs(self: *Decompressor, comptime T: type, dst: []T, done: *usize) Status {
        const number_type: NumberType = comptime .of(T);
        while (done.* < dst.len) {
            if (self.spare_start < self.spare_end) {
                if (self.spare_type != number_type) return if (done.* > 0) .ok else .type_mismatch;
                const spare = self.spareAs(T)[self.spare_start..self.spare_end];
                const k = @min(spare.len, dst.len - done.*);
                @memcpy(dst[done.*..][0..k], spare[0..k]);
                self.spare_start += k;
                done.* += k;
                continue;
            }
            if (self.chunk == null) {
                if (self.finished) break;
                const next = self.file.peekNumberType(&self.source, &self.diag) catch |err| return self.status(err);
                if (next) |next_type| if (next_type != number_type) return if (done.* > 0) .ok else .type_mismatch;
                const memory = self.work.allocator();
                const opened = self.file.chunkDecompressorWithScratch(T, memory, &self.scratch, &self.source, std.math.maxInt(usize), &self.diag) catch |err| return self.status(err);
                const decompressor = opened orelse {
                    self.finished = true;
                    break;
                };
                self.chunk = @unionInit(OpenChunk, @tagName(number_type), decompressor);
            }
            const chunk = (&self.chunk.?).as(T);
            const remaining = chunk.nRemaining();
            if (remaining == 0) {
                self.endChunk();
                continue;
            }
            const wanted = dst.len - done.*;
            if (wanted >= remaining or wanted >= full_batch_n) {
                // The page decompressor takes whole batches, or the rest.
                const n = if (wanted >= remaining) remaining else wanted / full_batch_n * full_batch_n;
                const progress = chunk.read(dst[done.*..][0..n]) catch |err| return self.status(err);
                done.* += progress.n_processed;
                if (progress.finished) self.endChunk();
            } else {
                // Fewer than a batch wanted: a batch aside, served from there.
                const batch = self.spareAs(T)[0..@min(full_batch_n, remaining)];
                const progress = chunk.read(batch) catch |err| return self.status(err);
                self.spare_type = number_type;
                self.spare_start = 0;
                self.spare_end = progress.n_processed;
                if (progress.finished) self.endChunk();
            }
        }
        return .ok;
    }
};

fn decompressorOf(handle: ?*c_api.Decompressor) ?*Decompressor {
    return @ptrCast(@alignCast(handle orelse return null));
}

/// Reads the header of a standalone file from `reader`.
pub const pcodec_decompressor_new = c_api.Settled(impl_decompressor_new).function;

fn impl_decompressor_new(reader: ?*const c_api.Reader, out: ?*?*c_api.Decompressor, diag: *errors.Diagnostics) Status {
    const result = out orelse return .invalid_argument;
    result.* = null;
    const source = (reader orelse return .invalid_argument).*;
    if (source.read == null) return .invalid_argument;
    const self = gpa.create(Decompressor) catch return .out_of_memory;
    self.* = .{ .work = .init(gpa), .reader = undefined, .source = undefined, .file = undefined };
    self.reader = .init(source, &self.buffer);
    self.source = .initReader(&self.reader.interface);
    self.file = standalone.FileDecompressor.init(&self.source, &self.diag) catch |err| {
        const status = c_api.decompressStatus(err, self.diag.reason);
        diag.* = self.diag;
        self.work.deinit();
        gpa.destroy(self);
        return status;
    };
    result.* = @ptrCast(self);
    return .ok;
}

/// The type of the numbers `pcodec_decompressor_read` returns next (0 at
/// the end of the file) and the count of numbers the writer announced.
pub const pcodec_decompressor_info = c_api.Settled(impl_decompressor_info).function;

fn impl_decompressor_info(handle: ?*c_api.Decompressor, number_type_out: ?*u8, n_hint_out: ?*u64, diag: *errors.Diagnostics) Status {
    if (number_type_out) |out| out.* = 0;
    if (n_hint_out) |out| out.* = 0;
    const self = decompressorOf(handle) orelse return .invalid_argument;
    if (self.failed) |status| {
        diag.* = self.diag;
        return status;
    }
    if (n_hint_out) |out| out.* = self.file.n_hint;
    const next = self.nextType() catch |err| {
        self.failed = self.status(err);
        diag.* = self.diag;
        return self.failed.?;
    };
    if (number_type_out) |out| out.* = if (next) |known| known.toByte() else 0;
    return .ok;
}

/// Reads up to `dst_cap` numbers of `number_type` into `dst`. Fewer only at
/// the end of the file, or where the next chunk holds another type.
pub const pcodec_decompressor_read = c_api.Settled(impl_decompressor_read).function;

fn impl_decompressor_read(handle: ?*c_api.Decompressor, number_type: u8, dst: ?*anyopaque, dst_cap: usize, n_out: ?*usize, diag: *errors.Diagnostics) Status {
    const out = n_out orelse return .invalid_argument;
    out.* = 0;
    const self = decompressorOf(handle) orelse return .invalid_argument;
    if (self.failed) |status| {
        diag.* = self.diag;
        return status;
    }
    const tag = NumberType.fromByte(number_type) orelse return .invalid_argument;
    switch (tag) {
        inline else => |known| {
            const T = known.Type();
            const span = Span.of(dst, dst_cap, @sizeOf(T), @alignOf(T)) orelse return .invalid_argument;
            var done: usize = 0;
            const status = self.readAs(T, span.numbers(T), &done);
            out.* = done;
            switch (status) {
                .ok => {},
                // Asked for the wrong type: nothing is taken, the stream
                // goes on.
                .type_mismatch => diag.* = .{ .reason = .number_type_mismatch, .byte_offset = self.source.bytesConsumed(), .chunk = self.chunks_done },
                else => {
                    self.failed = status;
                    diag.* = self.diag;
                },
            }
            return status;
        },
    }
}

pub fn pcodec_decompressor_free(handle: ?*c_api.Decompressor) callconv(.c) void {
    const self = decompressorOf(handle) orelse return;
    self.dropChunk();
    self.work.deinit();
    gpa.destroy(self);
}
