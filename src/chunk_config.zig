//! The configuration of a compressor, and the one place where it is
//! validated: `ChunkConfig.validate` runs before any work is done, so every
//! later stage may assume a consistent configuration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const constants = @import("constants.zig");
const errors = @import("errors.zig");
const number = @import("number.zig");
const GridConfig = @import("meta/delta_encoding.zig").GridConfig;
const Bitlen = constants.Bitlen;
const Diagnostics = errors.Diagnostics;
const NumberType = number.NumberType;

/// How the mode of a chunk is chosen. The `try_*` variants use the given
/// mode whenever it is valid for the data; they are for callers who know
/// that their numbers benefit from it.
pub const ModeSpec = union(enum) {
    /// Detects a good mode on a sample. Costs some compression time and
    /// never chooses `dict`.
    auto,
    /// The numbers are stored as they are.
    classic,
    /// Floats that are approximately multiples of this base.
    try_float_mult: f64,
    /// Floats whose lowest `k` bits are usually zero.
    try_float_quant: Bitlen,
    /// Integers that cluster around multiples of this base.
    try_int_mult: u64,
    /// Numbers drawn from a set of unique values much smaller than the
    /// chunk, such as identifiers. Slower to compress; works best with large
    /// chunks, which reuse the dictionary.
    try_dict,
};

/// How the delta encoding of a chunk is chosen.
pub const DeltaSpec = union(enum) {
    /// Detects a good encoding on a sample. Never chooses `conv1` or `grid`.
    auto,
    /// No delta encoding: for numbers in no particular order.
    no_op,
    /// Differences of adjacent numbers taken this many times (up to 7).
    /// Order 0 is the same as `no_op`.
    try_consecutive: usize,
    /// Each number relative to a similar earlier one: for repeating
    /// patterns beyond adjacent numbers. Slows compression noticeably.
    try_lookback,
    /// Each number relative to a linear combination of this many previous
    /// numbers (up to 32; 6 decodes fastest). Only for types of at most 32
    /// bits. Order 0 is the same as `no_op`.
    try_conv1: usize,
    /// Extension: numbers laid out as a row-major grid, each predicted from
    /// its left, upper and upper-left neighbours. Requires the extended
    /// format, which the reference implementation cannot read.
    try_grid: Grid,

    pub const Grid = struct {
        /// Count of numbers per row.
        row_len: u32,
        /// Count of interleaved channels: the distance to the left
        /// neighbour.
        stride: u32 = 1,
        /// Null picks the better predictor on a sample.
        predictor: ?GridConfig.Predictor = null,
    };

    /// Whether this spec needs the extended format.
    pub fn isExtension(self: DeltaSpec) bool {
        return self == .try_grid;
    }
};

/// How the bins of a latent variable are proposed, before the optimal ones
/// among them are chosen. Either way any pco decoder reads the result.
pub const BinSpec = enum {
    /// Like `equal_count`, but where a finer histogram costs little, or the
    /// plain one leaves part of the allowed bins unused, four times as many
    /// bins are made and merged into groups of equal cost: count times the
    /// bits of an offset. Compresses data with repeated values better.
    cost_balanced,
    /// Bins of equal count, as the reference implementation makes them.
    /// With it the output usually matches the reference byte for byte.
    equal_count,
};

/// How a chunk is split into pages.
pub const PagingSpec = union(enum) {
    /// As few equal pages as possible of at most this many numbers each:
    /// 150 000 numbers with a maximum of 100 000 give two pages of 75 000.
    equal_pages_up_to: usize,
    /// Exactly these page sizes. Each must be positive and they must sum to
    /// the count of numbers. The slice is borrowed.
    exact: []const usize,

    pub const default: PagingSpec = .{ .equal_pages_up_to = constants.default_max_page_n };

    pub const Error = Allocator.Error || error{InvalidArgument};

    pub const PageSizes = struct {
        items: []const usize,
        owned: ?[]usize = null,

        pub fn deinit(self: PageSizes, gpa: Allocator) void {
            if (self.owned) |o| gpa.free(o);
        }
    };

    /// Computes page sizes into `stack` when they fit, or borrows `.exact`
    /// without allocating; falls back to `gpa` when more than `stack.len`
    /// pages are needed.
    pub fn pageSizes(self: PagingSpec, stack: []usize, gpa: Allocator, n: usize, diag: ?*Diagnostics) Error!PageSizes {
        switch (self) {
            .equal_pages_up_to => |max_page_n| {
                if (max_page_n == 0) return errors.invalidArgument(diag, .invalid_paging);
                if (n == 0) return .{ .items = &.{} };
                const n_pages = (n - 1) / max_page_n + 1;
                const pages = if (n_pages <= stack.len) stack[0..n_pages] else try gpa.alloc(usize, n_pages);
                const low = n / n_pages;
                const n_high = n % n_pages;
                for (pages, 0..) |*page_n, i| page_n.* = if (i < n_high) low + 1 else low;
                return .{ .items = pages, .owned = if (n_pages <= stack.len) null else pages };
            },
            .exact => |pages| {
                var sum: usize = 0;
                for (pages) |page_n| {
                    if (page_n == 0) return errors.invalidArgument(diag, .invalid_paging);
                    sum = std.math.add(usize, sum, page_n) catch return errors.invalidArgument(diag, .invalid_paging);
                }
                if (sum != n) return errors.invalidArgument(diag, .invalid_paging);
                return .{ .items = pages };
            },
        }
    }

    /// The count of numbers of each page for `n` numbers in total. The
    /// caller owns the result.
    pub fn nPerPage(self: PagingSpec, gpa: Allocator, n: usize, diag: ?*Diagnostics) Error![]usize {
        switch (self) {
            .equal_pages_up_to => |max_page_n| {
                if (max_page_n == 0) return errors.invalidArgument(diag, .invalid_paging);
                if (n == 0) return &.{};
                const n_pages = (n - 1) / max_page_n + 1;
                const pages = try gpa.alloc(usize, n_pages);
                const low = n / n_pages;
                const n_high = n % n_pages;
                for (pages, 0..) |*page_n, i| page_n.* = if (i < n_high) low + 1 else low;
                return pages;
            },
            .exact => |pages| {
                var sum: usize = 0;
                for (pages) |page_n| {
                    if (page_n == 0) return errors.invalidArgument(diag, .invalid_paging);
                    sum = std.math.add(usize, sum, page_n) catch return errors.invalidArgument(diag, .invalid_paging);
                }
                if (sum != n) return errors.invalidArgument(diag, .invalid_paging);
                return gpa.dupe(usize, pages);
            },
        }
    }
};

pub const ChunkConfig = struct {
    /// From 0 to 12. Level 0 compresses little, 8 very well, 12 marginally
    /// better than 8 at a much higher cost. The meaning of the levels may
    /// change between releases.
    compression_level: usize = constants.default_compression_level,
    mode_spec: ModeSpec = .auto,
    delta_spec: DeltaSpec = .auto,
    paging_spec: PagingSpec = .default,
    bin_spec: BinSpec = .cost_balanced,
    /// Compressing `u8` or `i8` is refused unless this is set: pco is for
    /// numerical data, not for text or other symbolic bytes. Set it when the
    /// bytes are genuinely numeric, such as a colour channel.
    enable_8_bit: bool = false,

    /// Checks the configuration for numbers of `number_type`.
    pub fn validate(self: *const ChunkConfig, number_type: NumberType, diag: ?*Diagnostics) error{InvalidArgument}!void {
        if (self.compression_level > constants.max_compression_level) {
            return errors.invalidArgument(diag, .invalid_compression_level);
        }
        if (number_type.bits() == 8 and !self.enable_8_bit) return errors.invalidArgument(diag, .eight_bit_disabled);
        switch (self.paging_spec) {
            .equal_pages_up_to => |max_page_n| if (max_page_n == 0) return errors.invalidArgument(diag, .invalid_paging),
            .exact => {},
        }
        if (!self.isModeSpecValid(number_type)) return errors.invalidArgument(diag, .invalid_mode_for_type);
        try self.validateDeltaSpec(number_type, diag);
    }

    fn isModeSpecValid(self: *const ChunkConfig, number_type: NumberType) bool {
        return switch (self.mode_spec) {
            .auto, .classic, .try_dict => true,
            .try_int_mult => |base| {
                if (number_type.isFloat() or base == 0) return false;
                // The base must fit the type as it is, not truncated.
                return number_type.bits() == 64 or base >> @intCast(number_type.bits()) == 0;
            },
            .try_float_mult => |base| number_type.isFloat() and isUsableBase(number_type, base),
            .try_float_quant => |k| switch (number_type) {
                inline .f16, .f32, .f64 => |tag| k > 0 and k <= number.Float(tag.Type()).precision_bits,
                else => false,
            },
        };
    }

    fn validateDeltaSpec(self: *const ChunkConfig, number_type: NumberType, diag: ?*Diagnostics) error{InvalidArgument}!void {
        switch (self.delta_spec) {
            .auto, .no_op, .try_lookback => {},
            .try_consecutive => |order| {
                if (order > constants.max_consecutive_delta_order) return errors.invalidArgument(diag, .invalid_delta_order);
            },
            .try_conv1 => |order| {
                if (order > constants.max_conv1_delta_order) return errors.invalidArgument(diag, .invalid_delta_order);
                if (number_type.bits() > 32) return errors.invalidArgument(diag, .conv1_on_64_bit);
            },
            .try_grid => |grid| {
                const config: GridConfig = .{ .row_len = grid.row_len, .stride = grid.stride, .predictor = .plane };
                if (!config.isValid()) return errors.invalidArgument(diag, .invalid_grid_config);
            },
        }
    }
};

/// A float mult base must be finite and nonzero once rounded to the type.
fn isUsableBase(number_type: NumberType, base: f64) bool {
    switch (number_type) {
        inline .f16, .f32, .f64 => |tag| {
            const rounded: tag.Type() = @floatCast(base);
            return std.math.isFinite(rounded) and rounded != 0.0;
        },
        else => return false,
    }
}

test "isUsableBase rounds to the float type first" {
    try std.testing.expect(isUsableBase(.f64, 1.0e-300));
    try std.testing.expect(!isUsableBase(.f32, 1.0e-300));
    try std.testing.expect(!isUsableBase(.f16, 1.0e30));
    try std.testing.expect(!isUsableBase(.f64, std.math.nan(f64)));
    try std.testing.expect(!isUsableBase(.i32, 1.0));
}
