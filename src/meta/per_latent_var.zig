//! A value per latent variable of a chunk.

const std = @import("std");

/// The latent variables a chunk may have, in the order they are stored.
pub const LatentVarKey = enum {
    /// The lookbacks of the lookback delta encoding.
    delta,
    primary,
    secondary,

    pub const all = [_]LatentVarKey{ .delta, .primary, .secondary };
};

/// One `T` for the primary latent variable and optionally one for each of
/// the delta and secondary latent variables.
pub fn PerLatentVar(comptime T: type) type {
    return struct {
        delta: ?T = null,
        primary: T,
        secondary: ?T = null,

        const Self = @This();

        pub fn get(self: *const Self, key: LatentVarKey) ?*const T {
            return switch (key) {
                .delta => if (self.delta) |*value| value else null,
                .primary => &self.primary,
                .secondary => if (self.secondary) |*value| value else null,
            };
        }

        pub fn getMut(self: *Self, key: LatentVarKey) ?*T {
            return switch (key) {
                .delta => if (self.delta) |*value| value else null,
                .primary => &self.primary,
                .secondary => if (self.secondary) |*value| value else null,
            };
        }

        pub fn has(self: *const Self, key: LatentVarKey) bool {
            return self.get(key) != null;
        }
    };
}
