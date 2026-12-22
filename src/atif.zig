//! Opt-in ATIF export. The writer sees only the current task, visible replies,
//! normalized tool calls and observations. Never replay private session files.
//! The shared tracer owns the recorder. Each live turn has independent reply
//! state, including when several workers are executing concurrently.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Agent = @import("agent.zig").Agent;
const messages = @import("messages.zig");
const util = @import("util.zig");
const ToolCall = @import("tools.zig").ToolCall;
const ExecResult = @import("tools.zig").ExecResult;
const Json = std.json;
const Text = []const u8;

// Filter text before JSON serialization so an echoed credential cannot
// change field names, numeric values, or escape sequences in the document.
fn clean(a: Allocator, key: Text, raw: Text) !Text {
    const text = messages.sanitizeUtf8(a, raw);
    if (key.len == 0 or std.mem.indexOf(u8, text, key) == null) return text;
    return std.mem.replaceOwned(u8, a, text, key, "[redacted]");
}

fn arguments(a: Allocator, key: Text, value: Json.Value) !Json.Value {
    switch (value) {
        .string => |s| return .{ .string = try clean(a, key, s) },
        .array => |array| {
            var copy = Json.Array.init(a);
            for (array.items) |item| try copy.append(try arguments(a, key, item));
            return .{ .array = copy };
        },
        .object => |obj| {
            var copy: Json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |entry|
                try copy.put(a, try clean(a, key, entry.key_ptr.*), try arguments(a, key, entry.value_ptr.*));
            return .{ .object = copy };
        },
        else => return value,
    }
}

const Encoded = struct {
    bytes: Text,
    pub fn jsonStringify(self: Encoded, s: *Json.Stringify) !void {
        try s.print("{s}", .{self.bytes});
    }
};

const Document = struct {
    trajectory_id: Text,
    agent: struct {
        name: Text = "graff",
        version: Text = @import("main.zig").harness_version,
        model_name: Text,
    },
    steps: std.ArrayList(Encoded) = .empty,

    fn write(self: Document, s: *Json.Stringify, children: []const *Document) !void {
        try s.beginObject();
        try s.objectField("schema_version");
        try s.write("ATIF-v1.7");
        try s.objectField("trajectory_id");
        try s.write(self.trajectory_id);
        try s.objectField("agent");
        try s.write(self.agent);
        try s.objectField("steps");
        try s.write(self.steps.items);
        if (children.len != 0) {
            try s.objectField("subagent_trajectories");
            try s.beginArray();
            for (children) |child| try child.write(s, &.{});
            try s.endArray();
        }
        try s.endObject();
    }
};

pub const Recorder = struct {
    dir: Io.Dir,
    name: Text,
    storage: std.heap.ArenaAllocator,
    mutex: Io.Mutex = .init,
    root: ?*Document = null,
    children: std.ArrayList(*Document) = .empty,
    published: bool = false,

    pub fn open(init: std.process.Init) !?Recorder {
        const path = init.environ_map.get("GRAFF_ATIF_PATH") orelse return null;
        if (!std.fs.path.isAbsolute(path) or std.fs.path.basename(path).len == 0)
            return error.InvalidAtifOutputPath;
        const parent = std.fs.path.dirname(path) orelse return error.InvalidAtifOutputPath;
        return .{
            .dir = try Io.Dir.openDirAbsolute(init.io, parent, .{}),
            .name = std.fs.path.basename(path),
            .storage = .init(init.gpa),
        };
    }

    pub fn close(self: *Recorder, io: Io) void {
        self.dir.close(io);
        self.storage.deinit();
    }

    // Serialize each step once, before its scratch arena can be reset by the
    // next model call. A timeout will leave the previous complete file readable.
    fn publish(self: *Recorder, io: Io) !void {
        const root = self.root orelse return;
        var file = try self.dir.createFileAtomic(io, self.name, .{
            .replace = self.published,
            .permissions = @import("credential_store.zig").private_file,
        });
        defer file.deinit(io);
        var buffer: [16384]u8 = undefined;
        var out = file.file.writer(io, &buffer);
        var json: Json.Stringify = .{ .writer = &out.interface };
        try root.write(&json, self.children.items);
        try out.interface.flush();
        if (self.published) try file.replace(io) else try file.link(io);
        self.published = true;
    }

    fn newDoc(self: *Recorder, model: Text, sub: bool) !*Document {
        const a = self.storage.allocator();
        const doc = try a.create(Document);
        doc.* = .{
            .trajectory_id = if (sub) try std.fmt.allocPrint(a, "worker-{d}", .{self.children.items.len + 1}) else "root",
            .agent = .{ .model_name = try a.dupe(u8, model) },
        };
        return doc;
    }
};

pub fn begin(agent: *Agent) !?Turn {
    const tracer = agent.tracer orelse return null;
    const log = if (tracer.atif) |*log| log else return null;
    log.mutex.lockUncancelable(agent.io);
    defer log.mutex.unlock(agent.io);
    const a = log.storage.allocator();
    const model = try clean(a, agent.provider.api_key, agent.provider.model);
    const doc = if (agent.sub) try log.newDoc(model, true) else log.root orelse try log.newDoc(model, false);
    const input = messages.latestUserText(agent.messages.items);
    var turn: Turn = .{ .log = log, .doc = doc };
    try turn.append(.{
        .source = "user",
        .message = if (util.rememberInput(input)) try clean(a, agent.provider.api_key, input) else "[redacted]",
        .step_id = doc.steps.items.len + 1,
    });
    if (agent.sub) try log.children.append(a, doc) else log.root = doc;
    try log.publish(agent.io);
    return turn;
}

const Metrics = struct {
    prompt_tokens: i64,
    completion_tokens: i64,
    cached_tokens: ?i64 = null,

    fn read(root: Json.ObjectMap) ?Metrics {
        const data = root.get("usage") orelse return null;
        if (data != .object) return null;
        const u = data.object;
        const input = util.intFieldObj(u, "prompt_tokens", -1);
        const output = util.intFieldObj(u, "completion_tokens", -1);
        if (input < 0 or output < 0) return null;
        const cached = @import("openai_prompt_cache.zig").readChatUsage(u).cached;
        return .{ .prompt_tokens = input, .completion_tokens = output, .cached_tokens = if (cached > 0) cached else null };
    }
};

fn chatText(root: Json.ObjectMap) Text {
    const choices = root.get("choices") orelse return "";
    if (choices != .array or choices.array.items.len == 0) return "";
    const item = choices.array.items[0];
    if (item != .object) return "";
    const msg = item.object.get("message") orelse return "";
    if (msg != .object) return "";
    return util.strFieldObj(msg.object, "content") orelse "";
}

const Call = struct { tool_call_id: Text, function_name: Text, arguments: Json.Value };
const Result = struct {
    source_call_id: Text,
    content: Text,
    extra: struct { is_error: bool, cancelled: bool, pending: bool, not_started: bool },
};

pub const Turn = struct {
    log: *Recorder,
    doc: *Document,
    has_batch: bool = false,
    text: Text = "",
    metrics: ?Metrics = null,

    pub fn reply(self: *Turn, root: Json.ObjectMap) void {
        self.has_batch = false;
        self.text = chatText(root);
        self.metrics = Metrics.read(root);
    }

    fn append(self: *Turn, step: anytype) !void {
        const a = self.log.storage.allocator();
        const raw = try Json.Stringify.valueAlloc(a, step, .{ .emit_null_optional_fields = false });
        try self.doc.steps.append(a, .{ .bytes = raw });
    }

    pub fn tools(self: *Turn, agent: *Agent, calls: []const ToolCall, results: []const ExecResult) !void {
        if (calls.len == 0) return;
        self.has_batch = true;
        // A successful attempt_completion carries the visible answer in its arguments.
        try self.record(agent, agent.completed orelse self.text, calls, results);
    }

    pub fn finish(self: *Turn, agent: *Agent, done: ?Text) !void {
        if (!self.has_batch) try self.record(agent, done orelse self.text, &.{}, &.{});
    }

    fn record(self: *Turn, agent: *Agent, text: Text, calls: []const ToolCall, results: []const ExecResult) !void {
        var tmp = std.heap.ArenaAllocator.init(agent.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const key = agent.provider.api_key;
        const invocations = try a.alloc(Call, calls.len);
        const observations = try a.alloc(Result, results.len);
        const step_id = self.doc.steps.items.len + 1;
        for (calls, results, 0..) |call, result, i| {
            const id = if (call.id.len != 0) try clean(a, key, call.id) else try std.fmt.allocPrint(a, "call-{d}-{d}", .{ step_id, i + 1 });
            invocations[i] = .{
                .tool_call_id = id,
                .function_name = try clean(a, key, call.name),
                .arguments = if (call.input == .object) try arguments(a, key, call.input) else .{ .object = .empty },
            };
            observations[i] = .{
                .source_call_id = id,
                .content = try clean(a, key, result.text),
                .extra = .{ .is_error = result.is_error, .cancelled = result.cancelled, .pending = result.pending, .not_started = result.not_started },
            };
        }
        self.log.mutex.lockUncancelable(agent.io);
        defer self.log.mutex.unlock(agent.io);
        try self.append(.{
            .source = "agent",
            .step_id = step_id,
            .model_name = try clean(a, key, agent.provider.model),
            .message = try clean(a, key, text),
            .metrics = self.metrics,
            .tool_calls = if (calls.len > 0) invocations else null,
            .observation = if (calls.len > 0) .{ .results = observations } else null,
        });
        try self.log.publish(agent.io);
    }
};

const testing = std.testing;

fn fixture(a: Allocator, tracer: *@import("trace.zig").Tracer) Agent {
    return .{
        .gpa = testing.allocator,
        .arena = a,
        .io = testing.io,
        .client = undefined,
        .provider = .{ .id = "fixture", .kind = .openai, .auth = .bearer, .url = "", .api_key = "dummy-fixture-key", .model = "example", .context = 100_000 },
        .messages = .init(a),
        .sub = false,
        .label = "fixture",
        .out = null,
        .tracer = tracer,
    };
}

fn loadDoc(dir: Io.Dir, a: Allocator) !Json.ObjectMap {
    const data = try dir.readFileAlloc(testing.io, "trajectory.json", a, .limited(50000));
    try testing.expect(std.mem.indexOf(u8, data, "dummy-fixture-key") == null);
    try testing.expect(std.mem.indexOf(u8, data, "private-field") == null);
    return (try Json.parseFromSliceLeaky(Json.Value, a, data, .{})).object;
}

fn testTracer(dir: Io.Dir) @import("trace.zig").Tracer {
    return .{
        .io = testing.io,
        .gpa = testing.allocator,
        .out = null,
        .start = Io.Timestamp.now(testing.io, .awake),
        .atif = .{ .storage = .init(testing.allocator), .dir = dir, .name = "trajectory.json" },
    };
}

test "ATIF snapshots contain the live task, one linked batch and independently numbered worker steps" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tracer = testTracer(tmp.dir);
    defer tracer.atif.?.storage.deinit();
    var agent = fixture(a, &tracer);
    try agent.messages.append(try messages.textMessage(a, "user", "private-field"));
    try agent.messages.append(try messages.textMessage(a, "user", "run the tests"));
    var root = (try begin(&agent)).?;
    const first = try loadDoc(tmp.dir, a);
    try testing.expectEqual(1, first.get("steps").?.array.items.len);
    var worker = fixture(a, &tracer);
    worker.sub = true;
    try worker.messages.append(try messages.textMessage(a, "user", "check files"));
    var child = (try begin(&worker)).?;
    worker.completed = "checked";
    try child.tools(&worker, &.{.{
        .id = "finish",
        .name = "attempt_completion",
        .input = try Json.parseFromSliceLeaky(Json.Value, a,
            \\{"result":"checked"}
        , .{}),
    }}, &.{.{ .text = "completion recorded", .is_error = false }});
    try child.finish(&worker, worker.completed);
    const response = try Json.parseFromSliceLeaky(Json.Value, a,
        \\{"choices":[{"message":{"content":"checking","reasoning_content":"private-field"}}],"usage":{"prompt_tokens":12,"completion_tokens":3}}
    , .{});
    root.reply(response.object);
    try root.tools(&agent, &.{
        .{ .id = "a", .name = "read_file", .input = try Json.parseFromSliceLeaky(Json.Value, a,
            \\{"path":["dummy-fixture-key",{"a":"embedded dummy-fixture-key"}]}
        , .{}) },
        .{ .id = "", .name = "shell", .input = .null, .args_ok = false },
    }, &.{
        .{ .text = "test output \xff", .is_error = false },
        .{ .text = "error dummy-fixture-key", .is_error = true, .not_started = true },
    });
    try root.finish(&agent, null);
    // Simulate a history rewrite between requests.
    agent.messages.clearRetainingCapacity();
    root.reply(.empty);
    try root.finish(&agent, "finished");
    const final = try loadDoc(tmp.dir, a);
    const steps = final.get("steps").?.array.items;
    try testing.expectEqual(3, steps.len);
    try testing.expectEqualStrings("run the tests", steps[0].object.get("message").?.string);
    try testing.expectEqualStrings("checking", steps[1].object.get("message").?.string);
    try testing.expectEqual(12, steps[1].object.get("metrics").?.object.get("prompt_tokens").?.integer);
    const calls = steps[1].object.get("tool_calls").?.array.items;
    const results = steps[1].object.get("observation").?.object.get("results").?.array.items;
    try testing.expectEqual(2, results.len);
    for (calls, results) |call, result| {
        try testing.expectEqualStrings(call.object.get("tool_call_id").?.string, result.object.get("source_call_id").?.string);
        try testing.expect(call.object.get("arguments").? == .object);
    }
    try testing.expectEqualStrings("test output ?", results[0].object.get("content").?.string);
    try testing.expect(results[1].object.get("extra").?.object.get("is_error").?.bool);
    try testing.expectEqual(3, steps[2].object.get("step_id").?.integer);
    try testing.expectEqualStrings("finished", steps[2].object.get("message").?.string);
    const nested = final.get("subagent_trajectories").?.array.items[0].object;
    try testing.expectEqualStrings("worker-1", nested.get("trajectory_id").?.string);
    try testing.expectEqual(2, nested.get("steps").?.array.items.len);
    try testing.expectEqualStrings("checked", nested.get("steps").?.array.items[1].object.get("message").?.string);
    try testing.expectEqual(1, nested.get("steps").?.array.items[0].object.get("step_id").?.integer);
}

test "ATIF stays off by default and never clobbers another invocation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var tracer = testTracer(tmp.dir);
    defer tracer.atif.?.storage.deinit();
    var agent = fixture(testing.allocator, &tracer);
    agent.tracer = null;
    try testing.expect(try begin(&agent) == null);
    agent.tracer = &tracer;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "trajectory.json", .data = "original" });
    try testing.expectError(error.PathAlreadyExists, begin(&agent));
    const data = try tmp.dir.readFileAlloc(testing.io, "trajectory.json", testing.allocator, .limited(100));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("original", data);
}
