//! Fixed CPU-bound workload used to normalise timing comparisons across
//! GitHub runner hardware. It deliberately does not touch the `ui` library: a
//! regression in a measured scenario must not also slow the normaliser.
//!
//! The committed baseline stores this measurement, and `--check` multiplies
//! every other recorded median by `current_calibration / baseline_calibration`.
//! A slower or faster runner therefore does not look like a code regression;
//! allocation counts are never scaled.

const std = @import("std");
const harness = @import("../harness.zig");

pub const measurement_label = "calibration: fixed integer workload";

const work_iterations: usize = 2_000_000;

const State = struct {
    value: u64 = 0x9e3779b97f4a7c15,
};

fn step(state: *State, _: usize) !void {
    var value = state.value;
    for (0..work_iterations) |_| {
        value = value *% 6364136223846793005 +% 1442695040888963407;
        // The compiler may otherwise vectorise or fold the recurrence into a
        // closed form; the barrier keeps one dependent multiply-add per
        // iteration, which is the workload this normaliser measures.
        std.mem.doNotOptimizeAway(value);
    }
    state.value = value;
    // The value must be observed, otherwise a compiler could fold the
    // dependency chain away and the normaliser would measure nothing.
    if (value == 0) return error.ImpossibleCalibrationValue;
}

pub const scenario = harness.Scenario{
    .name = "calibration",
    .description = "Fixed integer workload used to scale timing comparisons across runners",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var state = State{};
    try ctx.measure(measurement_label, &state, step);
}
