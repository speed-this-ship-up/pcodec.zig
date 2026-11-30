//! Entropy bounds used when judging whether a mode is worth it.

const std = @import("std");

fn singleCategoryEntropy(p: f64) f64 {
    return if (p == 0.0 or p == 1.0) 0.0 else -p * @log2(p);
}

/// The entropy in bits of the least compressible distribution over
/// `1 + n_categories_m1` categories in which one category has probability
/// `concentrated_p`: the rest of the probability is spread evenly.
pub fn worstCaseCategoricalEntropy(concentrated_p: f64, n_categories_m1: f64) f64 {
    return singleCategoryEntropy(concentrated_p) +
        n_categories_m1 * singleCategoryEntropy((1.0 - concentrated_p) / n_categories_m1);
}

test "singleCategoryEntropy is zero at certainty" {
    try std.testing.expectEqual(@as(f64, 0.0), singleCategoryEntropy(0.0));
    try std.testing.expectEqual(@as(f64, 0.0), singleCategoryEntropy(1.0));
    try std.testing.expectEqual(@as(f64, 0.5), singleCategoryEntropy(0.5));
}
