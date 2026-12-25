const std = @import("std");

/// Limits `value` to the range from `low` to `high`.
pub fn clamp(value: i32, low: i32, high: i32) i32 {
    std.debug.assert(low <= high);
    return @max(low, @min(value, high));
}

test clamp {
    try std.testing.expectEqual(5, clamp(5, 0, 10));
    try std.testing.expectEqual(0, clamp(-3, 0, 10));
    try std.testing.expectEqual(10, clamp(42, 0, 10));
}
