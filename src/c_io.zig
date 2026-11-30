//! What the C interface needs around the codec: the program's read and write
//! functions as `std.Io` streams, and threads that leave the program's
//! signals alone.
//!
//! The process belongs to the program. The library never changes a signal
//! disposition, and the threads it starts block the asynchronous signals,
//! so that a signal meant for the program is never handled on a thread of
//! the library. The program's read and write functions run on the thread
//! that called the library, with that thread's own signal mask.

const std = @import("std");
const builtin = @import("builtin");
const c_api = @import("c_api.zig");
const posix = std.posix;

/// Whether threads have signal masks here.
const have_masks = builtin.os.tag != .windows and posix.sigset_t != void and posix.SIG != void;

/// Blocks the asynchronous signals on the calling thread from `raise` to
/// `lower`; the threads started in between inherit that mask. The signals
/// a fault raises in the thread itself stay unblocked: blocking them is
/// undefined.
pub const SignalShield = struct {
    program_mask: if (have_masks) posix.sigset_t else void,
    blocked_mask: if (have_masks) posix.sigset_t else void,

    pub fn raise() SignalShield {
        if (!have_masks) return .{ .program_mask = {}, .blocked_mask = {} };
        var blocked = posix.sigfillset();
        inline for (.{ "SEGV", "BUS", "FPE", "ILL", "TRAP", "SYS", "ABRT" }) |name| {
            if (@hasField(posix.SIG, name)) posix.sigdelset(&blocked, @field(posix.SIG, name));
        }
        var shield: SignalShield = .{ .program_mask = undefined, .blocked_mask = blocked };
        posix.sigprocmask(posix.SIG.BLOCK, &blocked, &shield.program_mask);
        return shield;
    }

    pub fn lower(shield: *const SignalShield) void {
        if (have_masks) posix.sigprocmask(posix.SIG.SETMASK, &shield.program_mask, null);
    }

    /// Lifts the shield for a call into the program, `raise`s it again
    /// after.
    fn lift(shield: ?*const SignalShield) void {
        if (shield) |s| s.lower();
    }

    fn restore(shield: ?*const SignalShield) void {
        if (have_masks) if (shield) |s| posix.sigprocmask(posix.SIG.SETMASK, &s.blocked_mask, null);
    }
};

/// A `std.Io.Threaded` with `threads` threads in all, the caller's
/// included. It must not move once its `io` is taken.
///
/// Built from `init_single_threaded`, not by `init`: `init` installs
/// handlers for SIGIO and SIGPIPE for the whole process and `deinit` puts
/// back what it found, which takes the signals away from the program while
/// it runs and can restore a stale disposition after (Zig 0.16 and later;
/// before, the start code of an executable did it). Without the handler, a
/// canceled task blocked in a system call would be sent a SIGIO that kills
/// the process; nothing in this library cancels, and its threads block
/// SIGIO besides (`SignalShield`).
pub fn threadedIo(threads: u32) std.Io.Threaded {
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = c_api.work_allocator;
    // Compression runs `threads` worker tasks while the caller writes;
    // decompression runs on the caller too and caps itself at `threads - 1`
    // helper tasks.
    const workers: usize = if (threads <= 1) 0 else @intCast(threads);
    threaded.async_limit = .limited(workers);
    threaded.concurrent_limit = .limited(workers);
    return threaded;
}

/// Maximum worker threads that `warmThreads` spawns on the stack.
pub const max_warm_threads = 64;

/// Spawns `count` worker threads of `threaded` under a `SignalShield` so they
/// inherit the blocked signal mask once; afterwards the caller keeps its own
/// signal mask and `CallbackWriter.emit` incurs zero `rt_sigprocmask` syscalls.
pub fn warmThreads(threaded: *std.Io.Threaded, count: usize) void {
    if (count <= 1 or count > max_warm_threads) return;
    const shield = SignalShield.raise();
    defer shield.lower();
    const io = threaded.io();
    var ready: std.atomic.Value(usize) = .init(0);
    var release: std.atomic.Value(bool) = .init(false);
    const Task = struct {
        fn run(r: *std.atomic.Value(usize), go: *std.atomic.Value(bool)) void {
            _ = r.fetchAdd(1, .release);
            while (!go.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var futures: [max_warm_threads]std.Io.Future(void) = undefined;
    var started: usize = 0;
    while (started < count) : (started += 1) {
        futures[started] = io.concurrent(Task.run, .{ &ready, &release }) catch break;
    }
    while (ready.load(.acquire) < started) std.atomic.spinLoopHint();
    release.store(true, .release);
    for (futures[0..started]) |*f| f.await(io);
}

/// The program's `pcodec_writer` as a `std.Io.Writer`. A failure of the
/// program's function is `error.WriteFailed` with `failed` set.
pub const CallbackWriter = struct {
    target: c_api.Writer,
    /// Set while the library's threads may run: the program's function is
    /// called with the program's own signal mask.
    shield: ?*const SignalShield = null,
    failed: bool = false,
    interface: std.Io.Writer,

    pub fn init(target: c_api.Writer, buffer: []u8) CallbackWriter {
        return .{ .target = target, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn emit(self: *CallbackWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        if (self.failed) return error.WriteFailed;
        SignalShield.lift(self.shield);
        const status = self.target.write.?(self.target.context, bytes.ptr, bytes.len);
        SignalShield.restore(self.shield);
        if (status != 0) {
            self.failed = true;
            return error.WriteFailed;
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CallbackWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.emit(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.emit(bytes);
            n += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.emit(last);
        return n + last.len * splat;
    }
};

/// The program's `pcodec_reader` as a `std.Io.Reader`. A failure of the
/// program's function, or a count it cannot have read, is
/// `error.ReadFailed` with `failed` set.
pub const CallbackReader = struct {
    source: c_api.Reader,
    failed: bool = false,
    interface: std.Io.Reader,

    pub fn init(source: c_api.Reader, buffer: []u8) CallbackReader {
        return .{ .source = source, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *CallbackReader = @alignCast(@fieldParentPtr("interface", r));
        if (self.failed) return error.ReadFailed;
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const got = self.source.read.?(self.source.context, dest.ptr, dest.len);
        if (got < 0 or got > dest.len) {
            self.failed = true;
            return error.ReadFailed;
        }
        if (got == 0) return error.EndOfStream;
        w.advance(@intCast(got));
        return @intCast(got);
    }
};
