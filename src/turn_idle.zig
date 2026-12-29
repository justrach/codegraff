//! Turn-state latches shared by the line REPL, ACP, and step-boundary wakes
//! (extracted from the retired `peer_idle.zig`). Tracks only whether a root
//! turn is in flight, settled, or yielded for human input — no peer mail state.

const std = @import("std");

var suppress_idle_wake: bool = false;
var waiting_for_input: bool = false;
var settled: bool = false;
var turn_busy: std.atomic.Value(bool) = .init(false);

pub fn resetForTest() void {
    suppress_idle_wake = false;
    waiting_for_input = false;
    settled = false;
    turn_busy.store(false, .release);
}

/// Root `runTurn` latch. Idle auto-turns stay off while a prompt is in flight.
pub fn noteTurnStart() void {
    turn_busy.store(true, .release);
}

pub fn noteTurnEnd() void {
    turn_busy.store(false, .release);
}

pub fn isBusy() bool {
    return turn_busy.load(.acquire);
}

/// Accepted `attempt_completion` marks the task settled until a human prompt.
pub fn noteCompletion() void {
    settled = true;
}

/// A root turn ended with an ordinary final answer.
pub fn noteFinalAnswer() void {
    settled = true;
}

pub fn isSettled() bool {
    return settled;
}

/// A handoff waits for human input without completing a goal.
pub fn noteHandoff() void {
    suppress_idle_wake = true;
    waiting_for_input = true;
}

pub fn waitingForInput() bool {
    return waiting_for_input;
}

/// A later human prompt re-opens idle auto-turns.
pub fn noteHumanPrompt() void {
    suppress_idle_wake = false;
    waiting_for_input = false;
    settled = false;
}

pub fn idleWakeSuppressed() bool {
    return suppress_idle_wake;
}

test "turn_idle tracks busy, settled, handoff, and human prompt reset" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(!isBusy());
    try std.testing.expect(!isSettled());
    try std.testing.expect(!waitingForInput());
    try std.testing.expect(!idleWakeSuppressed());

    noteTurnStart();
    try std.testing.expect(isBusy());
    noteTurnEnd();
    try std.testing.expect(!isBusy());

    noteCompletion();
    try std.testing.expect(isSettled());
    noteHandoff();
    try std.testing.expect(waitingForInput());
    try std.testing.expect(idleWakeSuppressed());

    noteHumanPrompt();
    try std.testing.expect(!isSettled());
    try std.testing.expect(!waitingForInput());
    try std.testing.expect(!idleWakeSuppressed());
}
