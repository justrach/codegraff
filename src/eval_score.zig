//! Reading a 0-100 score out of a command's or a judge's output. Moved out of
//! repl_glue.zig (which aliases `parseEvalScore`) when the reader learned to
//! tell the word `score` from text that merely contains it (ADR 0391).

const std = @import("std");

/// Extract a 0-100 score from eval output ([0,1] scales up): a `score` key
/// (JSON or key=val) if present, else a last line that IS a number — whole
/// line, never a leading prefix (#367: pytest's "4 passed in 0.01s" scored a
/// green suite 4/100, and "1 failed" → 1 → the fraction rule → a false 100;
/// prose is not a score — plain runners ride runEval's exit-code fallback).
///
/// `score` must start a word: `test_rank[score=0.5]` is a test id and
/// `highscore: 3` is somebody's log line, and reading either as the verdict
/// replaced the runner's exit code with a number nobody meant. Every
/// occurrence is tried in order, so one that is not a score no longer hides
/// the real line after it.
pub fn parseEvalScore(out: []const u8) ?f64 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, out, from, "score")) |i| {
        from = i + 5;
        if (!startsWord(out, i)) continue;
        var j = from;
        while (j < out.len and out[j] != ':' and out[j] != '=' and out[j] != '\n') j += 1;
        if (j >= out.len or out[j] == '\n') continue;
        j += 1;
        while (j < out.len and (out[j] == ' ' or out[j] == '\t' or out[j] == '"')) j += 1;
        if (parseLeadingNumber(out[j..])) |v| return normalizeScore(v);
    }
    const trimmed = std.mem.trimEnd(u8, out, " \t\r\n");
    const last = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |k| trimmed[k + 1 ..] else trimmed;
    return normalizeScore(std.fmt.parseFloat(f64, std.mem.trim(u8, last, " \t\r\n")) catch return null);
}

/// False when the text before `at` continues an identifier, a path or a
/// bracketed test id ("highscore", "test_score.py", "src/score", "[score=").
fn startsWord(out: []const u8, at: usize) bool {
    if (at == 0) return true;
    const c = out[at - 1];
    return !(std.ascii.isAlphanumeric(c) or c == '_' or c == '[' or c == '.' or c == '/');
}

fn parseLeadingNumber(s: []const u8) ?f64 {
    var end: usize = 0;
    while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.' or s[end] == '-' or s[end] == '+')) end += 1;
    if (end == 0) return null;
    return std.fmt.parseFloat(f64, s[0..end]) catch null;
}

fn normalizeScore(v: f64) f64 {
    if (v >= 0.0 and v <= 1.0) return v * 100.0;
    return v;
}

test "parseEvalScore: the forms a scorer prints are still read" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(?f64, 87), parseEvalScore("ok\nscore: 87"));
    try expectEqual(@as(?f64, 87), parseEvalScore("Final score: 87/100\ndetails follow"));
    try expectEqual(@as(?f64, 40), parseEvalScore("score = 40"));
    try expectEqual(@as(?f64, 90), parseEvalScore("{\"score\": 0.9}"));
    try expectEqual(@as(?f64, 90), parseEvalScore("{\"name\":\"a\",\"score\":90}"));
    try expectEqual(@as(?f64, 85), parseEvalScore("all checks done\n85"));
    try expectEqual(@as(?f64, null), parseEvalScore("4 passed in 0.01s"));
}

test "parseEvalScore: text that merely contains the word is not a score" {
    const expectEqual = std.testing.expectEqual;
    // A parametrised test id, as pytest -v prints it.
    try expectEqual(@as(?f64, null), parseEvalScore("tests/test_rank.py::test_rank[score=0.5] PASSED\n1 passed in 0.01s"));
    try expectEqual(@as(?f64, null), parseEvalScore("highscore: 3\n2 failed in 0.02s"));
    try expectEqual(@as(?f64, null), parseEvalScore("tests/test_score.py::test_a PASSED\n1 passed in 0.01s"));
    try expectEqual(@as(?f64, null), parseEvalScore("src/score: 3 files\nbuild ok"));
    try expectEqual(@as(?f64, null), parseEvalScore("underscore_score=7 lines kept\nbuild ok"));
}

test "parseEvalScore: a non-score occurrence no longer hides the real line after it" {
    const expectEqual = std.testing.expectEqual;
    // Before, only the first "score" in the text was examined.
    try expectEqual(@as(?f64, 87), parseEvalScore("scoreboard ready\nscore: 87"));
    try expectEqual(@as(?f64, 62), parseEvalScore("tests/test_score.py::test_a PASSED\nscore: 62\n"));
}
