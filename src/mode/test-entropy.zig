//! Tests of the public declarations of `entropy.zig`.

const std = @import("std");
const entropy = @import("entropy.zig");

test "worstCaseCategoricalEntropy of a uniform distribution is log2 of the count" {
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), entropy.worstCaseCategoricalEntropy(0.25, 3.0), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), entropy.worstCaseCategoricalEntropy(0.5, 1.0), 1e-12);
}

test "worstCaseCategoricalEntropy vanishes when one category is certain" {
    try std.testing.expectEqual(@as(f64, 0.0), entropy.worstCaseCategoricalEntropy(1.0, 255.0));
}

test "worstCaseCategoricalEntropy grows as the concentration drops" {
    const high = entropy.worstCaseCategoricalEntropy(0.99, 1023.0);
    const low = entropy.worstCaseCategoricalEntropy(0.5, 1023.0);
    try std.testing.expect(high < low);
    try std.testing.expect(low < 10.0 + 1e-9);
}
