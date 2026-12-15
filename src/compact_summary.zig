//! Text gate for a completed client compaction. Check the model's visible
//! answer alone, before appending the task pin, checklist or durable state.
//! Reject rather than truncate: the final line may contain the correction.

const std = @import("std");

// Responses requests 4096 output tokens. Leave room for long tokens but
// don't install an unbounded transcript if a gateway ignores the limit.
const max_bytes = 32 * 1024;

/// No required language or headings: a short factual answer is legitimate.
/// Reject scaffolding, blank replies (including invisible Unicode spacing),
/// and the common explicit opt-outs, not prose that happens to mention one.
pub fn usable(text: []const u8) bool {
    if (text.len == 0 or text.len > max_bytes) return false;
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    var substantive: usize = 0;
    while (it.nextCodepoint()) |cp| switch (cp) {
        '\t', '\n', '\r' => {},
        0...8, 11, 12, 14...31, 0x7f...0x9f => return false,
        'a'...'z', 'A'...'Z', '0'...'9' => substantive += 1,
        0xa0, 0xad, 0x1680, 0x2000...0x206f, 0x3000, 0xfeff => {},
        else => if (cp > 0x7f) {
            substantive += 1;
        },
    };
    if (substantive < 2) return false;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    next: while (lines.next()) |line| {
        const plain = std.mem.trim(u8, line, " \t.#*_-:!`[]()<>\"'");
        if (plain.len == 0) continue;
        for ([_][]const u8{
            "summary",    "current objective",    "user corrections",     "decisions", "unfinished work",
            "none",       "null",                 "n/a",                  "ok",        "done",
            "no summary", "no summary available", "nothing to summarize",
        }) |empty| if (std.ascii.eqlIgnoreCase(plain, empty)) continue :next;
        return true;
    }
    return false;
}

test "client summary rejects unusable text instead of adopting a populated wrapper" {
    for ([_][]const u8{
        "",                      " \r\t\n",              "\u{feff}\u{200b}\u{a0}\u{3000}", "---\n...",
        "…",
        "x",                     "OK!",                  "done.",                          "## Current objective:\n-\n## Decisions:\n## Unfinished work:\nNone.",
        "{}",                    "**Summary:**",         " NONE. ",                        "(N/A)",
        "No summary available.", "Nothing to summarize", "bad\x00reply",                   "bad\xffreply",
        "bad\x1b[2Jreply",
    }) |text| try std.testing.expect(!usable(text));
    const oversized: [max_bytes + 1]u8 = @splat('a');
    try std.testing.expect(!usable(&oversized));
}

test "client summary allows concise localized and free-form handoffs without truncation" {
    const full: [max_bytes]u8 = @splat('a');
    for ([_][]const u8{ "Tests pass.", "修复完毕。", "None of the proposed fixes passed.\nNext: retry the parser test.", &full }) |text| {
        try std.testing.expect(usable(text));
    }
}
