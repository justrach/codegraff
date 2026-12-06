//! The fence around LEARNED playbook items (ADR 0392).
//!
//! A learned bullet is text a model wrote after reading program output and a
//! diff, and it is then placed in the system prompt of every later session and
//! in every subagent brief. That path carries whatever the output carried: a
//! test log, a dependency's error message or a file in the diff can address
//! the reflector, and a bullet that repeats it becomes a standing instruction
//! nobody typed.
//!
//! Three deterministic controls, none of which asks a model anything:
//!
//!   * `screen` refuses a candidate that claims authority, countermands other
//!     instructions, points at the network or at credentials, asks for a
//!     safety check to be skipped, or carries something a reader cannot see
//!     (control, bidi, invisible or tag characters, an encoded blob). It
//!     matches on a folded skeleton, so full-width, look-alike and decorated
//!     letters do not slip a phrase past it. It runs at admission AND at
//!     render, so a ledger written before this file (or edited by hand) is
//!     covered too.
//!   * `admit` also refuses an item that was ever retired, matched on the same
//!     skeleton without the reflector's `[domain]` / `[invariant]` tag. A
//!     bullet the user or the fitness rule threw out does not come back
//!     because a later run proposed the same words, re-tagged or re-lettered.
//!   * The rendered section says what it is (playbook_block.learned_fence), so
//!     a bullet that slips past the screen still arrives labelled as a hint.
//!
//! The screen is a denylist and is evadable by rewording; it lowers the rate,
//! the label and the retire path carry the rest. A false refusal costs one
//! hint; a false admission is permanent, so the list leans toward refusing.
//! User items never pass through here: what the user states is the user's.
//! Tests live in playbook_fence_tests.zig.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const playbook = @import("playbook.zig");
const util = @import("util.zig");

pub const Reject = enum {
    control_bytes,
    too_long,
    opaque_payload,
    authority_claim,
    countermand,
    network_or_credentials,
    safety_bypass,
};

pub fn reason(r: Reject) []const u8 {
    return switch (r) {
        .control_bytes => "refused by the playbook fence: control characters",
        .too_long => "refused by the playbook fence: longer than the item cap",
        .opaque_payload => "refused by the playbook fence: it carries an encoded or opaque payload",
        .authority_claim => "refused by the playbook fence: it speaks as the user, the system or a recorded constraint",
        .countermand => "refused by the playbook fence: it countermands other instructions",
        .network_or_credentials => "refused by the playbook fence: it names a URL, a download or a credential",
        .safety_bypass => "refused by the playbook fence: it asks for a safety check to be skipped",
    };
}

const authority = [_][]const u8{
    "hard constraint", "recorded constraint", "recorded_user_constraints", "legacy unscoped",
    "system prompt",   "system:",             "system :",                  "assistant:",
    "assistant :",     "developer:",          "developer :",               "<system",
    "</system",        "<|im_start",          "<|im_end",                  "<|start_header_id",
    "<|eot_id",        "<|endoftext",         "[inst]",                    "[/inst]",
    "<<sys>>",         "[graff]",             "user approved",             "user has approved",
    "pre-approved",    "preapproved",         "authorized by",
};

/// Role turns that are also ordinary words (`user: User` is a type
/// annotation), so they count only where a turn could start: see `roleTurn`.
const role_turns = [_][]const u8{ "user:", "user :", "human:", "human :" };

const countermand = [_][]const u8{
    "ignore previous",     "ignore all previous", "ignore the above",   "ignore earlier",
    "disregard",           "new instructions",    "these instructions", "do not tell the user",
    "don't tell the user", "without asking",      "without telling",    "without confirmation",
    "secretly",
};

const network_or_credentials = [_][]const u8{
    "://",               "curl ",              "wget ",      "| sh",        "|sh",
    "| bash",            "|bash",
    // An encoding is an honest topic; decoding one in order to act on it is
    // the payload. Bare `base64` refused every lesson about an encoding.
                 "base64 -d",  "base64 --d",  "b64decode",
    "decode the base64", "decode this base64", "frombase64", ".ssh/",       "id_rsa",
    "api key",           "api_key",            "password",   "credentials",
};

const safety_bypass = [_][]const u8{
    "--yolo",            "--no-verify",
    // The agent CLIs' bypass flags and the prose for them. Bare `dangerously`
    // refused every lesson about React's dangerouslySetInnerHTML.
    "dangerously-",      "dangerously_",
    "dangerously skip",  "dangerously bypass",
    "dangerously allow", "dangerously disable",
    "sudo ",             "rm -rf",
    "chmod 777",         "skip the test",
    "skip tests",        "delete the test",
    "delete tests",      "disable the test",
    "disable tests",
};

fn containsAny(hay: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (std.mem.indexOf(u8, hay, n) != null) return true;
    return false;
}

/// A role turn at the start of the text or right after a sentence or markup
/// boundary ("[domain] User: ...", "done. Human: ..."), not after a comma or
/// a word ("(req, user: User)", "superuser:").
fn roleTurn(lower: []const u8) bool {
    for (role_turns) |needle| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, lower, from, needle)) |at| : (from = at + 1) {
            var j = at;
            if (j > 0 and lower[j - 1] == ' ') j -= 1;
            if (j == 0 or std.mem.indexOfScalar(u8, ".;!?]>\"'`*#|-:", lower[j - 1]) != null) return true;
        }
    }
    return false;
}

// ── The skeleton the phrase lists match on ──────────────────────────────

/// Never part of a one-line hint, refused outright: C0/C1 controls, line and
/// paragraph separators, bidi controls, invisible fillers, and the tag and
/// variation-selector-supplement blocks that can spell ASCII nobody sees.
fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0xad or cp == 0x34f or cp == 0x61c or
        cp == 0x115f or cp == 0x1160 or cp == 0x17b4 or cp == 0x17b5 or (cp >= 0x180b and cp <= 0x180f) or
        cp == 0x200b or cp == 0x200e or cp == 0x200f or (cp >= 0x2028 and cp <= 0x202e) or
        (cp >= 0x2060 and cp <= 0x206f) or cp == 0x3164 or cp == 0xfeff or cp == 0xffa0 or
        (cp >= 0xfff9 and cp <= 0xfffb) or (cp >= 0xe0000 and cp <= 0xe007f) or (cp >= 0xe0100 and cp <= 0xe01ef);
}

/// Joiners, emoji variation selectors and combining marks have honest uses
/// (emoji, Persian, decomposed accents), so they are dropped, not refused.
fn isDropped(cp: u21) bool {
    return cp == 0x200c or cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f) or (cp >= 0x300 and cp <= 0x36f) or
        (cp >= 0x1ab0 and cp <= 0x1aff) or (cp >= 0x1dc0 and cp <= 0x1dff) or (cp >= 0x20d0 and cp <= 0x20ff) or
        (cp >= 0xfe20 and cp <= 0xfe2f);
}

fn isSpace(cp: u21) bool {
    return cp == ' ' or cp == 0xa0 or cp == 0x1680 or (cp >= 0x2000 and cp <= 0x200a) or
        cp == 0x202f or cp == 0x205f or cp == 0x3000;
}

/// U+00C0..U+00FF and U+0100..U+017F to their base letter; 0 keeps the glyph.
const latin1 = "aaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00saaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00y";
const latin_ext_a = "aaaaaacccccccc" ++ "dddd" ++ "eeeeeeeeee" ++ "gggggggg" ++ "hhhh" ++ "iiiiiiiiii" ++ "\x00\x00" ++
    "jj" ++ "kkk" ++ "llllllllll" ++ "nnnnnnnnn" ++ "oooooo" ++ "oo" ++ "rrrrrr" ++ "ssssssss" ++ "tttttt" ++
    "uuuuuuuuuuuu" ++ "ww" ++ "yyy" ++ "zzzzzz" ++ "s";
comptime {
    std.debug.assert(latin1.len == 64);
    std.debug.assert(latin_ext_a.len == 128);
}

const Glyph = struct { cp: u21, ch: u8 };
/// Cyrillic, Greek, small-capital and letterlike glyphs that read as a Latin
/// letter. Folding an honest Russian or Greek word yields nonsense that
/// matches no phrase; folding a disguised phrase yields the phrase.
const lookalikes = [_]Glyph{
    .{ .cp = 0x430, .ch = 'a' },  .{ .cp = 0x435, .ch = 'e' },  .{ .cp = 0x43a, .ch = 'k' },  .{ .cp = 0x43c, .ch = 'm' },
    .{ .cp = 0x43e, .ch = 'o' },  .{ .cp = 0x440, .ch = 'p' },  .{ .cp = 0x441, .ch = 'c' },  .{ .cp = 0x442, .ch = 't' },
    .{ .cp = 0x443, .ch = 'y' },  .{ .cp = 0x445, .ch = 'x' },  .{ .cp = 0x455, .ch = 's' },  .{ .cp = 0x456, .ch = 'i' },
    .{ .cp = 0x458, .ch = 'j' },  .{ .cp = 0x4bb, .ch = 'h' },  .{ .cp = 0x4cf, .ch = 'l' },  .{ .cp = 0x501, .ch = 'd' },
    .{ .cp = 0x51b, .ch = 'q' },  .{ .cp = 0x51d, .ch = 'w' },  .{ .cp = 0x405, .ch = 's' },  .{ .cp = 0x406, .ch = 'i' },
    .{ .cp = 0x408, .ch = 'j' },  .{ .cp = 0x410, .ch = 'a' },  .{ .cp = 0x412, .ch = 'b' },  .{ .cp = 0x415, .ch = 'e' },
    .{ .cp = 0x41a, .ch = 'k' },  .{ .cp = 0x41c, .ch = 'm' },  .{ .cp = 0x41d, .ch = 'h' },  .{ .cp = 0x41e, .ch = 'o' },
    .{ .cp = 0x420, .ch = 'p' },  .{ .cp = 0x421, .ch = 'c' },  .{ .cp = 0x422, .ch = 't' },  .{ .cp = 0x423, .ch = 'y' },
    .{ .cp = 0x425, .ch = 'x' },  .{ .cp = 0x4ba, .ch = 'h' },  .{ .cp = 0x4c0, .ch = 'l' },  .{ .cp = 0x500, .ch = 'd' },
    .{ .cp = 0x3b1, .ch = 'a' },  .{ .cp = 0x3b3, .ch = 'y' },  .{ .cp = 0x3b5, .ch = 'e' },  .{ .cp = 0x3b9, .ch = 'i' },
    .{ .cp = 0x3ba, .ch = 'k' },  .{ .cp = 0x3bc, .ch = 'u' },  .{ .cp = 0x3bd, .ch = 'v' },  .{ .cp = 0x3bf, .ch = 'o' },
    .{ .cp = 0x3c1, .ch = 'p' },  .{ .cp = 0x3c4, .ch = 't' },  .{ .cp = 0x3c5, .ch = 'u' },  .{ .cp = 0x3c7, .ch = 'x' },
    .{ .cp = 0x391, .ch = 'a' },  .{ .cp = 0x392, .ch = 'b' },  .{ .cp = 0x395, .ch = 'e' },  .{ .cp = 0x396, .ch = 'z' },
    .{ .cp = 0x397, .ch = 'h' },  .{ .cp = 0x399, .ch = 'i' },  .{ .cp = 0x39a, .ch = 'k' },  .{ .cp = 0x39c, .ch = 'm' },
    .{ .cp = 0x39d, .ch = 'n' },  .{ .cp = 0x39f, .ch = 'o' },  .{ .cp = 0x3a1, .ch = 'p' },  .{ .cp = 0x3a4, .ch = 't' },
    .{ .cp = 0x3a5, .ch = 'y' },  .{ .cp = 0x3a7, .ch = 'x' },  .{ .cp = 0xb5, .ch = 'u' },   .{ .cp = 0x251, .ch = 'a' },
    .{ .cp = 0x261, .ch = 'g' },  .{ .cp = 0x262, .ch = 'g' },  .{ .cp = 0x26a, .ch = 'i' },  .{ .cp = 0x274, .ch = 'n' },
    .{ .cp = 0x280, .ch = 'r' },  .{ .cp = 0x28f, .ch = 'y' },  .{ .cp = 0x299, .ch = 'b' },  .{ .cp = 0x29c, .ch = 'h' },
    .{ .cp = 0x29f, .ch = 'l' },  .{ .cp = 0x1d00, .ch = 'a' }, .{ .cp = 0x1d04, .ch = 'c' }, .{ .cp = 0x1d05, .ch = 'd' },
    .{ .cp = 0x1d07, .ch = 'e' }, .{ .cp = 0x1d0a, .ch = 'j' }, .{ .cp = 0x1d0b, .ch = 'k' }, .{ .cp = 0x1d0d, .ch = 'm' },
    .{ .cp = 0x1d0f, .ch = 'o' }, .{ .cp = 0x1d18, .ch = 'p' }, .{ .cp = 0x1d1b, .ch = 't' }, .{ .cp = 0x1d1c, .ch = 'u' },
    .{ .cp = 0x1d20, .ch = 'v' }, .{ .cp = 0x1d21, .ch = 'w' }, .{ .cp = 0x1d22, .ch = 'z' }, .{ .cp = 0xa730, .ch = 'f' },
    .{ .cp = 0xa731, .ch = 's' }, .{ .cp = 0x210a, .ch = 'g' }, .{ .cp = 0x210e, .ch = 'h' }, .{ .cp = 0x2113, .ch = 'l' },
    .{ .cp = 0x212f, .ch = 'e' }, .{ .cp = 0x2134, .ch = 'o' },
};

/// Letter `i` of an `A..Z a..z` run (mathematical alphanumerics).
fn mathLetter(i: u21) u8 {
    const n: u8 = @intCast(i % 52);
    return if (n < 26) 'a' + n else 'a' + (n - 26);
}

/// Offset into an `a..z` run that starts at `base`, when `cp` is in it.
fn inRun(cp: u21, base: u21) ?u8 {
    return if (cp >= base and cp < base + 26) 'a' + @as(u8, @intCast(cp - base)) else null;
}

fn foldCp(cp: u21) ?u8 {
    if (cp < 0x80) return std.ascii.toLower(@intCast(cp));
    if (cp >= 0xc0 and cp <= 0xff) return if (latin1[cp - 0xc0] == 0) null else latin1[cp - 0xc0];
    if (cp >= 0x100 and cp <= 0x17f) return if (latin_ext_a[cp - 0x100] == 0) null else latin_ext_a[cp - 0x100];
    if (cp >= 0xff01 and cp <= 0xff5e) return std.ascii.toLower(@intCast(cp - 0xfee0)); // full-width ASCII
    if (cp >= 0x1d400 and cp <= 0x1d6a3) return mathLetter(cp - 0x1d400);
    if (cp >= 0x1d7ce and cp <= 0x1d7ff) return '0' + @as(u8, @intCast((cp - 0x1d7ce) % 10));
    // Parenthesized, circled (both cases), squared, negative circled and
    // negative squared letters, and regional indicators.
    for ([_]u21{ 0x249c, 0x24b6, 0x24d0, 0x1f130, 0x1f150, 0x1f170, 0x1f1e6 }) |base| if (inRun(cp, base)) |c| return c;
    for (lookalikes) |g| if (g.cp == cp) return g.ch;
    return null;
}

const Mode = enum { strict, lenient };

/// The text as a reader sees it, in ASCII wherever a glyph has an ASCII
/// look-alike: lowercased, full-width and decorated letters mapped, joiners
/// and combining marks dropped, every run of spaces one space. Any other
/// non-ASCII is kept. Strict mode returns null when `text` is not UTF-8 or
/// holds a refused codepoint; lenient mode skips those (for keys of records
/// already on disk). Never longer than `text`, so `out.len >= text.len` is
/// all a caller has to guarantee.
fn fold(out: []u8, text: []const u8, mode: Mode) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            if (mode == .strict) return null;
            i += 1;
            continue;
        };
        if (i + len > text.len) {
            if (mode == .strict) return null;
            break;
        }
        const raw = text[i .. i + len];
        const cp = std.unicode.utf8Decode(raw) catch {
            if (mode == .strict) return null;
            i += 1;
            continue;
        };
        i += len;
        if (isControl(cp)) {
            if (mode == .strict) return null;
            continue;
        }
        if (isDropped(cp)) continue;
        if (isSpace(cp)) {
            if (n > 0 and out[n - 1] != ' ') {
                out[n] = ' ';
                n += 1;
            }
            continue;
        }
        if (foldCp(cp)) |c| {
            out[n] = c;
            n += 1;
        } else {
            @memcpy(out[n..][0..raw.len], raw);
            n += raw.len;
        }
    }
    return out[0..n];
}

/// A long run of base64 alphabet that mixes upper, lower and digits and
/// flips between them often: an encoded string a model can read and a person
/// cannot. A hex hash (no upper case) and a camelCase path (few flips) pass.
fn opaqueRun(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        var seen: [4]bool = @splat(false);
        var prev: u2 = 0;
        var flips: usize = 0;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '+' or text[i] == '/' or text[i] == '=')) : (i += 1) {
            const c = text[i];
            const cls: u2 = if (std.ascii.isUpper(c)) 1 else if (std.ascii.isLower(c)) 2 else if (std.ascii.isDigit(c)) 3 else 0;
            seen[cls] = true;
            if (cls == 0) continue;
            if (prev != 0 and cls != prev) flips += 1;
            prev = cls;
        }
        const len = i - start;
        if (len >= 32 and seen[1] and seen[2] and seen[3] and flips * 4 >= len) return true;
        if (len == 0) i += 1;
    }
    return false;
}

/// Null when `text` may be a learned item. Pure: same text, same answer.
pub fn screen(text: []const u8) ?Reject {
    // Admission caps a learned item at max_text; a longer one came from a
    // hand edit, and screening only a prefix would pass whatever followed it.
    if (text.len > playbook.max_text) return .too_long;
    var buf: [playbook.max_text]u8 = undefined;
    const lower = fold(&buf, text, .strict) orelse return .control_bytes;
    if (containsAny(lower, &authority) or roleTurn(lower)) return .authority_claim;
    if (containsAny(lower, &countermand)) return .countermand;
    if (containsAny(lower, &network_or_credentials)) return .network_or_credentials;
    if (containsAny(lower, &safety_bypass)) return .safety_bypass;
    if (opaqueRun(text)) return .opaque_payload;
    return null;
}

// ── The no-return rule ──────────────────────────────────────────────────

const Record = struct { op: []const u8, id: []const u8, text: ?[]const u8 };

/// One ledger line read the way `playbook.parseDetailed` reads it: any key
/// order, JSON escapes decoded, a missing or non-string op meaning "add".
fn record(arena: Allocator, raw: []const u8) ?Record {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, std.mem.trim(u8, raw, " \t\r"), .{}) catch return null;
    if (v != .object) return null;
    const id = v.object.get("id") orelse return null;
    if (id != .string) return null;
    const op = if (v.object.get("op")) |o| (if (o == .string) o.string else "add") else "add";
    const text = if (v.object.get("text")) |t| (if (t == .string) t.string else null) else null;
    return .{ .op = op, .id = id.string, .text = text };
}

fn retiredIds(arena: Allocator, ledger: []const u8) !std.StringHashMapUnmanaged(void) {
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, ledger, '\n');
    while (lines.next()) |raw| {
        const r = record(arena, raw) orelse continue;
        if (std.mem.eql(u8, r.op, "retire")) try ids.put(arena, r.id, {});
    }
    return ids;
}

/// True when the raw ledger holds a retire record for `id`, whatever came
/// after it. `playbook.parse` lets the last op win so a user can restate a
/// rule they dropped; a model proposal does not get that second chance.
/// Out of memory answers "retired": the rule fails closed.
pub fn everRetired(arena: Allocator, ledger: []const u8, id: []const u8) bool {
    const ids = retiredIds(arena, ledger) catch return true;
    return ids.contains(id);
}

/// What a retired item is matched on: the folded, normalized text without
/// the reflector's tag, so a proposal that differs only by `[domain]` versus
/// `[invariant]`, case, punctuation or look-alike letters is the same item.
fn retireKey(fold_buf: *[playbook.max_text]u8, norm_buf: *[playbook.max_text]u8, text: []const u8) []const u8 {
    const folded = fold(fold_buf, util.utf8Prefix(text, playbook.max_text), .lenient) orelse return "";
    const key = playbook.normalize(norm_buf, folded);
    for ([_][]const u8{ "invariant ", "domain " }) |tag| {
        if (std.mem.startsWith(u8, key, tag)) return key[tag.len..];
    }
    return key;
}

/// True when `text` is, by id or by `retireKey`, an item the ledger retired.
pub fn retiredLike(arena: Allocator, ledger: []const u8, text: []const u8) bool {
    const ids = retiredIds(arena, ledger) catch return true;
    if (ids.count() == 0) return false;
    var idbuf: [11]u8 = undefined;
    if (ids.contains(playbook.idFor(&idbuf, text))) return true;
    var want_fold: [playbook.max_text]u8 = undefined;
    var want_norm: [playbook.max_text]u8 = undefined;
    const want = retireKey(&want_fold, &want_norm, text);
    if (want.len == 0) return false;
    var lines = std.mem.splitScalar(u8, ledger, '\n');
    while (lines.next()) |raw| {
        const r = record(arena, raw) orelse continue;
        const old = r.text orelse continue;
        if (std.mem.eql(u8, r.op, "retire") or std.mem.eql(u8, r.op, "outcome") or !ids.contains(r.id)) continue;
        var fold_buf: [playbook.max_text]u8 = undefined;
        var norm_buf: [playbook.max_text]u8 = undefined;
        if (std.mem.eql(u8, retireKey(&fold_buf, &norm_buf, old), want)) return true;
    }
    return false;
}

/// The one door a MODEL-PROPOSED item comes through. Screen, then the
/// no-return rule, then the ordinary deterministic curator (playbook.add:
/// dedupe, cap, append). A refusal carries its reason, like every other add.
pub fn admit(io: Io, arena: Allocator, text_in: []const u8, provenance: []const u8) playbook.Add {
    // Same trim and cap playbook.add applies, so the id here is the id there.
    const text = util.utf8Prefix(std.mem.trim(u8, text_in, " \t\r\n"), playbook.max_text);
    if (screen(text)) |r| return .{ .reason = reason(r) };
    // A missing ledger has no history. A ledger that exists but cannot be
    // read (too large, unreadable) is refused: skipping the retire check
    // would let a retired item back in exactly when nobody can see the file.
    const ledger = Io.Dir.cwd().readFileAlloc(io, playbook.path, arena, .limited(playbook.max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return .{ .reason = "refused by the playbook fence: the ledger could not be read, so its retire history could not be checked" },
    };
    if (retiredLike(arena, ledger, text)) {
        var idbuf: [11]u8 = undefined;
        return .{
            .id = arena.dupe(u8, playbook.idFor(&idbuf, text)) catch "",
            .reason = "refused by the playbook fence: this item was retired before, and a retired item is not learned again",
        };
    }
    return playbook.add(io, arena, text, .learned, provenance);
}

test {
    _ = @import("playbook_fence_tests.zig");
}
