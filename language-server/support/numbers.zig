// Shared port of src/vs/base/common/numbers.ts.
/// Move an unsigned position by a signed delta, clamping to [0, maximum].
pub fn offsetClamped(value: usize, delta: isize, maximum: usize) usize {
    const distance = @abs(delta);
    return @min(maximum, if (delta < 0) value -| distance else value +| distance);
}
