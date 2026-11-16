//! Fork-only: answers a Claude model request through the user's own Claude
//! Code CLI, the way the Claude Agent SDK does.
//!
//! Each request starts `claude -p` in stream-json mode. Claude Code signs in
//! with its own login, so fx never holds a subscription credential. fx keeps
//! running its own agent loop:
//!
//! - Claude Code's built-in tools are off, and fx's tools reach the model as
//!   one SDK-hosted MCP server named `fx`, so their names arrive as
//!   `mcp__fx__<name>`.
//! - Claude Code asks fx before it runs a tool, and fx never answers. fx reads
//!   the model's reply up to `message_stop`, then stops the process, and runs
//!   the tool calls itself.
//! - Claude Code takes the conversation as one user message, so the earlier
//!   turns, tool calls, and tool results go in it as a transcript.
//!
//! `--include-partial-messages` carries the Messages API stream events as they
//! arrive, so the Anthropic reducer reads them as an ordinary SSE stream.
const std = @import("std");
const anthropic_messages = @import("anthropic_messages_protocol.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const sse = @import("sse.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");

const Allocator = std.mem.Allocator;

/// The prefix Claude Code puts on each tool of the `fx` MCP server.
pub const tool_prefix = "mcp__fx__";
const server_name = "fx";
/// The program fx starts. It is looked up on PATH.
pub const executable = "claude";

const max_line_bytes: usize = 32 * 1024 * 1024;
const watch_interval_ms: u64 = 25;

const transcript_preamble =
    \\This request continues a conversation. Its earlier turns appear below as a transcript, because they cannot be sent as separate messages. Every tool call in the transcript already ran, and its result follows it.
    \\
    \\Never write a tool call as text. To use a tool, call it through the tool interface. Continue as the assistant from where the transcript ends.
    \\
;

/// What one request sends to Claude Code. Owned; free with `deinit`.
pub const Prompt = struct {
    system: []u8,
    /// The MCP `tools` array, or null when the request has no tools.
    tools_json: ?[]u8,
    /// The stream-json line that carries the conversation, without its
    /// newline.
    user_line: []u8,

    pub fn deinit(self: *Prompt, alloc: Allocator) void {
        alloc.free(self.system);
        if (self.tools_json) |value| alloc.free(value);
        alloc.free(self.user_line);
        self.* = undefined;
    }
};

/// Turns a Messages API body into what Claude Code takes. The caller owns the
/// result.
pub fn buildPrompt(alloc: Allocator, body: []const u8) !Prompt {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidClaudeCodeRequest;
    const root = parsed.value.object;
    const arena = parsed.arena.allocator();

    const system = try systemText(alloc, root.get("system"));
    errdefer alloc.free(system);
    const tools_json = try mcpTools(alloc, root.get("tools"));
    errdefer if (tools_json) |value| alloc.free(value);

    const messages = root.get("messages") orelse return error.InvalidClaudeCodeRequest;
    if (messages != .array or messages.array.items.len == 0) return error.InvalidClaudeCodeRequest;
    const content = try conversationContent(arena, messages.array.items, toolChoiceNote(root.get("tool_choice")));

    var message: std.json.ObjectMap = .empty;
    try message.put(arena, "role", .{ .string = "user" });
    try message.put(arena, "content", content);
    var line: std.json.ObjectMap = .empty;
    try line.put(arena, "type", .{ .string = "user" });
    try line.put(arena, "message", .{ .object = message });
    try line.put(arena, "parent_tool_use_id", .null);
    try line.put(arena, "session_id", .{ .string = "" });

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = line }, .{}, &out.writer);
    return .{ .system = system, .tools_json = tools_json, .user_line = try out.toOwnedSlice() };
}

fn systemText(alloc: Allocator, value: ?std.json.Value) ![]u8 {
    const system = value orelse return alloc.dupe(u8, "");
    switch (system) {
        .string => |text| return alloc.dupe(u8, text),
        .array => |array| {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (array.items) |block| {
                if (block != .object) continue;
                const text = block.object.get("text") orelse continue;
                if (text != .string or text.string.len == 0) continue;
                if (out.items.len != 0) try out.appendSlice(alloc, "\n\n");
                try out.appendSlice(alloc, text.string);
            }
            return out.toOwnedSlice(alloc);
        },
        else => return alloc.dupe(u8, ""),
    }
}

/// The request's tools as an MCP `tools/list` result array. Null without any.
fn mcpTools(alloc: Allocator, value: ?std.json.Value) !?[]u8 {
    const tools = value orelse return null;
    if (tools != .array or tools.array.items.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginArray();
    var count: usize = 0;
    for (tools.array.items) |tool| {
        if (tool != .object) continue;
        const name = tool.object.get("name") orelse continue;
        if (name != .string or name.string.len == 0) continue;
        try json.beginObject();
        try json.objectField("name");
        try json.write(name.string);
        if (tool.object.get("description")) |description| if (description == .string) {
            try json.objectField("description");
            try json.write(description.string);
        };
        try json.objectField("inputSchema");
        if (tool.object.get("input_schema")) |schema| {
            try json.write(schema);
        } else {
            try json.write(.{ .type = "object" });
        }
        try json.endObject();
        count += 1;
    }
    try json.endArray();
    if (count == 0) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

/// The line that asks for a tool call when the request requires one. Claude
/// Code has no way to force a tool, so the model is asked in words.
fn toolChoiceNote(value: ?std.json.Value) ?[]const u8 {
    const choice = value orelse return null;
    if (choice != .object) return null;
    const kind = choice.object.get("type") orelse return null;
    if (kind != .string) return null;
    if (std.mem.eql(u8, kind.string, "any")) return "Answer by calling one of the tools.";
    if (std.mem.eql(u8, kind.string, "tool")) return "Answer by calling the tool this request names.";
    return null;
}

/// The conversation as the content of one user message. A single user turn
/// goes as it is; anything longer becomes a transcript. Images stay image
/// blocks in their place.
fn conversationContent(arena: Allocator, messages: []const std.json.Value, note: ?[]const u8) !std.json.Value {
    if (messages.len == 1 and note == null) {
        const only = messages[0];
        if (only == .object) {
            const role = only.object.get("role");
            const content = only.object.get("content");
            if (role != null and role.? == .string and std.mem.eql(u8, role.?.string, "user") and content != null and !hasToolBlocks(content.?)) {
                return content.?;
            }
        }
    }

    var blocks: Blocks = .{ .arena = arena, .list = .init(arena) };
    try blocks.text(transcript_preamble);
    for (messages) |message| {
        if (message != .object) continue;
        const role_value = message.object.get("role") orelse continue;
        if (role_value != .string) continue;
        try blocks.print("\n<turn role=\"{s}\">\n", .{role_value.string});
        const content = message.object.get("content") orelse .null;
        switch (content) {
            .string => |text| try blocks.text(text),
            .array => |array| for (array.items) |block| try appendBlock(&blocks, block),
            else => {},
        }
        try blocks.text("\n</turn>\n");
    }
    if (note) |text| try blocks.print("\n{s}\n", .{text});
    return blocks.finish();
}

fn hasToolBlocks(content: std.json.Value) bool {
    if (content != .array) return false;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const kind = block.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (std.mem.eql(u8, kind.string, "tool_use") or std.mem.eql(u8, kind.string, "tool_result")) return true;
    }
    return false;
}

fn appendBlock(blocks: *Blocks, block: std.json.Value) !void {
    if (block != .object) return;
    const kind_value = block.object.get("type") orelse return;
    if (kind_value != .string) return;
    const kind = kind_value.string;
    if (std.mem.eql(u8, kind, "text")) {
        const text = block.object.get("text") orelse return;
        if (text == .string) try blocks.text(text.string);
    } else if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "document")) {
        try blocks.block(block);
    } else if (std.mem.eql(u8, kind, "tool_use")) {
        const id = stringField(block, "id") orelse "";
        const name = stringField(block, "name") orelse "";
        var input: std.Io.Writer.Allocating = .init(blocks.arena);
        try std.json.Stringify.value(block.object.get("input") orelse std.json.Value{ .object = .empty }, .{}, &input.writer);
        try blocks.print("\n<tool_call id=\"{s}\" name=\"{s}\">{s}</tool_call>\n", .{ id, name, input.written() });
    } else if (std.mem.eql(u8, kind, "tool_result")) {
        const id = stringField(block, "tool_use_id") orelse "";
        const is_error = if (block.object.get("is_error")) |value| value == .bool and value.bool else false;
        try blocks.print("\n<tool_result id=\"{s}\"{s}>\n", .{ id, if (is_error) " error=\"true\"" else "" });
        if (block.object.get("content")) |content| switch (content) {
            .string => |text| try blocks.text(text),
            .array => |array| for (array.items) |part| try appendBlock(blocks, part),
            else => {},
        };
        try blocks.text("\n</tool_result>\n");
    }
    // Thinking from earlier turns is not replayed: its signature belongs to a
    // request Claude Code will not see again.
}

fn stringField(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

/// Content blocks built in order, with adjacent text joined into one block.
const Blocks = struct {
    arena: Allocator,
    list: std.json.Array,
    pending: std.ArrayList(u8) = .empty,

    fn text(self: *Blocks, value: []const u8) !void {
        try self.pending.appendSlice(self.arena, value);
    }

    fn print(self: *Blocks, comptime format: []const u8, args: anytype) !void {
        try self.pending.print(self.arena, format, args);
    }

    fn block(self: *Blocks, value: std.json.Value) !void {
        try self.flush();
        try self.list.append(value);
    }

    fn flush(self: *Blocks) !void {
        if (self.pending.items.len == 0) return;
        var object: std.json.ObjectMap = .empty;
        try object.put(self.arena, "type", .{ .string = "text" });
        try object.put(self.arena, "text", .{ .string = try self.pending.toOwnedSlice(self.arena) });
        try self.list.append(.{ .object = object });
    }

    fn finish(self: *Blocks) !std.json.Value {
        try self.flush();
        return .{ .array = self.list };
    }
};

/// The arguments that start Claude Code for one request. Borrows `prompt`,
/// `model`, and `effort`; the caller frees the list with `alloc.free`.
pub fn argv(alloc: Allocator, prompt: *const Prompt, model: []const u8, effort: ?[]const u8, mcp_config: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    try list.appendSlice(alloc, &.{
        executable,
        "--print",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--include-partial-messages",
        "--model",
        model,
        "--system-prompt",
        prompt.system,
        // fx's tools only: Claude Code's own tools, settings, hooks, plugins,
        // CLAUDE.md, and MCP servers stay out of fx's conversation.
        "--tools",
        "",
        "--safe-mode",
        "--setting-sources",
        "",
        "--strict-mcp-config",
        "--disable-slash-commands",
        "--no-session-persistence",
        // Every tool asks fx first, and fx never says yes.
        "--permission-mode",
        "default",
        "--permission-prompt-tool",
        "stdio",
    });
    if (prompt.tools_json != null) try list.appendSlice(alloc, &.{ "--mcp-config", mcp_config });
    if (effort) |level| try list.appendSlice(alloc, &.{ "--effort", level });
    return list.toOwnedSlice(alloc);
}

pub const mcp_config_json = "{\"mcpServers\":{\"" ++ server_name ++ "\":{\"type\":\"sdk\",\"name\":\"" ++ server_name ++ "\"}}}";

/// Why a Claude Code request ended without a reply.
pub const Failure = struct {
    kind: stream_provider.FailureKind,
    /// Owned by the session; dupe it to keep it.
    detail: []const u8,
};

/// One running Claude Code request. It reads Claude Code's stdout, answers
/// its control requests, and offers the reply's stream events through
/// `interface` as SSE.
pub const Session = struct {
    alloc: Allocator,
    io: std.Io,
    stdin: std.Io.File,
    stdout_reader: std.Io.File.Reader,
    tools_json: ?[]const u8,
    interface: std.Io.Reader,
    pending: std.ArrayList(u8) = .empty,
    pending_at: usize = 0,
    line: std.Io.Writer.Allocating,
    detail: std.ArrayList(u8) = .empty,
    failure_kind: ?stream_provider.FailureKind = null,
    finished: bool = false,
    stdin_failed: bool = false,

    /// `stdout_buffer` and `interface_buffer` must outlive the session.
    pub fn init(
        self: *Session,
        alloc: Allocator,
        io: std.Io,
        stdin: std.Io.File,
        stdout: std.Io.File,
        tools_json: ?[]const u8,
        stdout_buffer: []u8,
        interface_buffer: []u8,
    ) void {
        self.* = .{
            .alloc = alloc,
            .io = io,
            .stdin = stdin,
            .stdout_reader = stdout.readerStreaming(io, stdout_buffer),
            .tools_json = tools_json,
            .interface = .{ .vtable = &vtable, .buffer = interface_buffer, .seek = 0, .end = 0 },
            .line = .init(alloc),
        };
    }

    pub fn deinit(self: *Session) void {
        self.pending.deinit(self.alloc);
        self.line.deinit();
        self.detail.deinit(self.alloc);
    }

    /// Sends the opening control request and the conversation.
    pub fn start(self: *Session, user_line: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"type\":\"control_request\",\"request_id\":\"fx-init\",\"request\":{\"subtype\":\"initialize\"");
        if (self.tools_json != null) try out.writer.writeAll(",\"sdkMcpServers\":[\"" ++ server_name ++ "\"]");
        try out.writer.writeAll("}}\n");
        try out.writer.writeAll(user_line);
        try out.writer.writeByte('\n');
        try self.write(out.written());
    }

    /// Why the request failed, when Claude Code said. Borrowed.
    pub fn failure(self: *const Session) ?Failure {
        const kind = self.failure_kind orelse return null;
        return .{ .kind = kind, .detail = if (self.detail.items.len != 0) self.detail.items else "Claude Code ended the request without a reply" };
    }

    fn write(self: *Session, bytes: []const u8) !void {
        if (self.stdin_failed) return error.ClaudeCodeWriteFailed;
        self.stdin.writeStreamingAll(self.io, bytes) catch {
            self.stdin_failed = true;
            return error.ClaudeCodeWriteFailed;
        };
    }

    const vtable: std.Io.Reader.VTable = .{ .stream = streamFn };

    fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Session = @alignCast(@fieldParentPtr("interface", r));
        while (self.pending_at == self.pending.items.len) {
            self.pending.clearRetainingCapacity();
            self.pending_at = 0;
            if (self.finished) return error.EndOfStream;
            self.readLine() catch |err| switch (err) {
                error.EndOfStream => {
                    self.finished = true;
                    return error.EndOfStream;
                },
                else => {
                    debug_trace.logf("gateway", "Claude Code stream read failed err={s}", .{@errorName(err)});
                    self.finished = true;
                    return error.ReadFailed;
                },
            };
        }
        const available = limit.slice(self.pending.items[self.pending_at..]);
        try w.writeAll(available);
        self.pending_at += available.len;
        return available.len;
    }

    /// Reads one stdout line and acts on it. Stream events land in `pending`.
    fn readLine(self: *Session) !void {
        self.line.clearRetainingCapacity();
        const stdout = &self.stdout_reader.interface;
        _ = stdout.streamDelimiterLimit(&self.line.writer, '\n', .limited(max_line_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return error.ClaudeCodeLineTooLong,
            else => return err,
        };
        // The delimiter, or the end of the output.
        _ = stdout.takeByte() catch |err| switch (err) {
            error.EndOfStream => if (self.line.written().len == 0) return error.EndOfStream,
            else => return err,
        };
        const text = std.mem.trim(u8, self.line.written(), " \t\r");
        if (text.len == 0) return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, text, .{}) catch {
            debug_trace.logf("gateway", "Claude Code wrote a line that is not JSON bytes={d}", .{text.len});
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const message = parsed.value.object;
        const kind = stringOf(message.get("type")) orelse return;
        if (std.mem.eql(u8, kind, "stream_event")) return self.onStreamEvent(message);
        if (std.mem.eql(u8, kind, "control_request")) return self.onControlRequest(message);
        if (std.mem.eql(u8, kind, "control_response")) return self.onControlResponse(message);
        if (std.mem.eql(u8, kind, "assistant")) return self.onAssistant(message);
        if (std.mem.eql(u8, kind, "result")) return self.onResult(message);
    }

    fn onStreamEvent(self: *Session, message: std.json.ObjectMap) !void {
        // A subagent's events carry the tool call that started it. fx starts
        // none, but they are never part of this reply.
        if (message.get("parent_tool_use_id")) |parent| if (parent != .null) return;
        const event = message.get("event") orelse return;
        if (event != .object) return;
        var out: std.Io.Writer.Allocating = .fromArrayList(self.alloc, &self.pending);
        defer self.pending = out.toArrayList();
        try out.writer.writeAll("data: ");
        try std.json.Stringify.value(event, .{}, &out.writer);
        try out.writer.writeAll("\n\n");
        if (stringOf(event.object.get("type"))) |event_kind| {
            if (std.mem.eql(u8, event_kind, "message_stop")) self.finished = true;
        }
    }

    fn onControlRequest(self: *Session, message: std.json.ObjectMap) !void {
        const request_id = stringOf(message.get("request_id")) orelse return;
        const request = message.get("request") orelse return;
        if (request != .object) return;
        const subtype = stringOf(request.object.get("subtype")) orelse return;
        if (std.mem.eql(u8, subtype, "mcp_message")) return self.answerMcp(request_id, request.object);
        // `can_use_tool` stays unanswered: fx reads the reply to its end and
        // runs the call itself, so Claude Code never runs it. Anything else
        // fx does not offer.
        if (std.mem.eql(u8, subtype, "can_use_tool")) return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.write(.{
            .type = "control_response",
            .response = .{ .subtype = "error", .request_id = request_id, .@"error" = "fx does not handle this request" },
        });
        try out.writer.writeByte('\n');
        try self.write(out.written());
    }

    fn answerMcp(self: *Session, request_id: []const u8, request: std.json.ObjectMap) !void {
        const rpc = request.get("message") orelse return;
        if (rpc != .object) return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try writeMcpAnswer(&out.writer, request_id, rpc.object, self.tools_json);
        try self.write(out.written());
    }

    fn onControlResponse(self: *Session, message: std.json.ObjectMap) !void {
        const response = message.get("response") orelse return;
        if (response != .object) return;
        const subtype = stringOf(response.object.get("subtype")) orelse return;
        if (!std.mem.eql(u8, subtype, "error")) return;
        try self.fail(.provider_error, stringOf(response.object.get("error")) orelse "Claude Code refused fx's setup");
        self.finished = true;
    }

    /// A reply Claude Code made up itself carries `error`: a failed sign-in,
    /// a rate limit, or a refused request. Its text says why.
    fn onAssistant(self: *Session, message: std.json.ObjectMap) !void {
        const code = stringOf(message.get("error")) orelse return;
        var text: []const u8 = code;
        if (message.get("message")) |body| if (body == .object) {
            if (body.object.get("content")) |content| if (content == .array) for (content.array.items) |block| {
                if (block != .object) continue;
                if (stringOf(block.object.get("text"))) |value| {
                    text = value;
                    break;
                }
            };
        };
        try self.fail(failureKind(code), text);
    }

    fn onResult(self: *Session, message: std.json.ObjectMap) !void {
        self.finished = true;
        const is_error = if (message.get("is_error")) |value| value == .bool and value.bool else false;
        if (!is_error or self.failure_kind != null) return;
        try self.fail(.provider_error, stringOf(message.get("result")) orelse "Claude Code ended the request with an error");
    }

    fn fail(self: *Session, kind: stream_provider.FailureKind, text: []const u8) !void {
        self.failure_kind = kind;
        self.detail.clearRetainingCapacity();
        try self.detail.appendSlice(self.alloc, text);
    }
};

fn stringOf(value: ?std.json.Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

/// The control response line that answers one MCP message for the `fx`
/// server, newline included.
fn writeMcpAnswer(w: *std.Io.Writer, request_id: []const u8, rpc: std.json.ObjectMap, tools_json: ?[]const u8) !void {
    const method = stringOf(rpc.get("method")) orelse "";
    const id = rpc.get("id") orelse std.json.Value{ .integer = 0 };
    try w.writeAll("{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":");
    try std.json.Stringify.value(request_id, .{}, w);
    try w.writeAll(",\"response\":{\"mcp_response\":{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    if (std.mem.eql(u8, method, "initialize")) {
        const params = rpc.get("params");
        const version = if (params != null and params.? == .object) stringOf(params.?.object.get("protocolVersion")) else null;
        try w.writeAll(",\"result\":{\"protocolVersion\":");
        try std.json.Stringify.value(version orelse "2025-06-18", .{}, w);
        try w.writeAll(",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fx\",\"version\":\"1\"}}");
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try w.writeAll(",\"result\":{\"tools\":");
        try w.writeAll(tools_json orelse "[]");
        try w.writeAll("}");
    } else if (std.mem.eql(u8, method, "tools/call")) {
        // Only reached if a setting outside fx let the call through. fx runs
        // the call itself from the reply.
        try w.writeAll(",\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"fx runs this tool itself.\"}]}");
    } else if (std.mem.startsWith(u8, method, "notifications/")) {
        try w.writeAll(",\"result\":{}");
    } else {
        try w.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}");
    }
    // mcp_response, both responses, and the line itself.
    try w.writeAll("}}}}\n");
}

/// Claude Code's own error codes, as fx's failure kinds.
fn failureKind(code: []const u8) stream_provider.FailureKind {
    const table = [_]struct { []const u8, stream_provider.FailureKind }{
        .{ "authentication_failed", .unauthorized },
        .{ "oauth_org_not_allowed", .forbidden },
        .{ "billing_error", .quota_exhausted },
        .{ "rate_limit", .rate_limited },
        .{ "invalid_request", .invalid_request },
        .{ "server_error", .server_error },
        .{ "max_output_tokens", .invalid_request },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], code)) return entry[1];
    return .provider_error;
}

/// Runs one request through Claude Code and reduces its reply. `body` is the
/// Messages API body fx built for the request.
pub fn send(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    body: []const u8,
    effort: ?[]const u8,
    limits: anthropic_messages.Limits,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    var prompt = try buildPrompt(alloc, body);
    defer prompt.deinit(alloc);
    const args = try argv(alloc, &prompt, request.model, effort, mcp_config_json);
    defer alloc.free(args);

    try request.admission.admit();
    const io = io_mod.getIo();
    var child = std.process.spawn(io, .{
        .argv = args,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        // Its own process group, so stopping it also stops what it started,
        // and the terminal's Ctrl-C reaches fx alone.
        .pgid = 0,
    }) catch |err| {
        debug_trace.logf("gateway", "Claude Code start failed err={s}", .{@errorName(err)});
        return switch (err) {
            error.FileNotFound => error.ClaudeCodeNotInstalled,
            else => error.ClaudeCodeStartFailed,
        };
    };
    var watcher: Watcher = .{ .pid = child.id.?, .cancel_flag = request.cancel_flag, .deadline = request.deadline };
    const thread = std.Thread.spawn(.{}, Watcher.run, .{&watcher}) catch |err| {
        child.kill(io);
        return err;
    };
    defer {
        watcher.done.store(true, .seq_cst);
        thread.join();
        // The group while its leader is unreaped, so its id is still Claude
        // Code's.
        stopGroup(watcher.pid);
        child.kill(io);
    }

    var stdout_buffer: [64 * 1024]u8 = undefined;
    var interface_buffer: [64 * 1024]u8 = undefined;
    var session: Session = undefined;
    session.init(alloc, io, child.stdin.?, child.stdout.?, prompt.tools_json, &stdout_buffer, &interface_buffer);
    defer session.deinit();

    request.delivery.markPossiblySent();
    session.start(prompt.user_line) catch |err| {
        if (watcher.stopped()) |reason| return reason;
        return err;
    };

    var result = anthropic_messages.consume_stream(alloc, &session.interface, request.data(), limits, request.events, request.cancel_flag, null) catch |err| {
        if (watcher.stopped()) |reason| return reason;
        if (session.failure()) |reason| return failed(alloc, reason);
        debug_trace.logf("gateway", "Claude Code reply failed err={s}", .{@errorName(err)});
        return switch (err) {
            error.IncompleteStream, error.ReadFailed => error.ClaudeCodeEndedEarly,
            else => err,
        };
    };
    if (watcher.stopped()) |reason| {
        result.deinit(alloc);
        return reason;
    }
    return result;
}

fn failed(alloc: Allocator, reason: Failure) !stream_provider.Result {
    return .{ .failed = .{
        .kind = reason.kind,
        .detail = try alloc.dupe(u8, reason.detail),
        .ownership = .owned,
    } };
}

fn stopGroup(pid: std.process.Child.Id) void {
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
}

/// Stops Claude Code when the request is cancelled or its deadline passes,
/// since a blocked read cannot see either.
const Watcher = struct {
    pid: std.process.Child.Id,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    done: std.atomic.Value(bool) = .init(false),
    reason: std.atomic.Value(u8) = .init(0),

    fn run(self: *Watcher) void {
        const io = io_mod.getIo();
        while (!self.done.load(.seq_cst)) {
            if (self.cancel_flag.load(.seq_cst)) return self.stop(1);
            if (self.deadline) |deadline| {
                if (!std.Io.Clock.Timestamp.compare(std.Io.Clock.Timestamp.now(io, .awake), .lt, deadline)) return self.stop(2);
            }
            io_mod.sleep(watch_interval_ms * std.time.ns_per_ms);
        }
    }

    fn stop(self: *Watcher, reason: u8) void {
        self.reason.store(reason, .seq_cst);
        stopGroup(self.pid);
    }

    fn stopped(self: *const Watcher) ?anyerror {
        return switch (self.reason.load(.seq_cst)) {
            1 => error.Cancelled,
            2 => error.Timeout,
            else => null,
        };
    }
};

test "Claude Code gets one user turn as it is" {
    const alloc = std.testing.allocator;
    const body =
        \\{"model":"claude-sonnet-5-5","max_tokens":4096,"stream":true,"system":"be brief","messages":[{"role":"user","content":"hello"}],"tools":[{"name":"read_file","description":"Read","input_schema":{"type":"object","properties":{"path":{"type":"string"}}}}]}
    ;
    var prompt = try buildPrompt(alloc, body);
    defer prompt.deinit(alloc);
    try std.testing.expectEqualStrings("be brief", prompt.system);
    try std.testing.expectEqualStrings(
        \\{"type":"user","message":{"role":"user","content":"hello"},"parent_tool_use_id":null,"session_id":""}
    , prompt.user_line);
    try std.testing.expectEqualStrings(
        \\[{"name":"read_file","description":"Read","inputSchema":{"type":"object","properties":{"path":{"type":"string"}}}}]
    , prompt.tools_json.?);
}

test "Claude Code gets earlier turns and tool results as a transcript" {
    const alloc = std.testing.allocator;
    const body =
        \\{"system":[{"type":"text","text":"one"},{"type":"text","text":"two"}],"messages":[
        \\{"role":"user","content":[{"type":"text","text":"read it"}]},
        \\{"role":"assistant","content":[{"type":"thinking","thinking":"hm","signature":"s"},{"type":"tool_use","id":"toolu_1","name":"read_file","input":{"path":"a"}}]},
        \\{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":[{"type":"text","text":"body"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}}],"is_error":true}]}
        \\],"tool_choice":{"type":"any"}}
    ;
    var prompt = try buildPrompt(alloc, body);
    defer prompt.deinit(alloc);
    try std.testing.expectEqualStrings("one\n\ntwo", prompt.system);
    try std.testing.expect(prompt.tools_json == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, prompt.user_line, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("message").?.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), content.len);
    const before = content[0].object.get("text").?.string;
    try std.testing.expect(std.mem.startsWith(u8, before, transcript_preamble));
    try std.testing.expect(std.mem.find(u8, before, "<turn role=\"user\">\nread it") != null);
    try std.testing.expect(std.mem.find(u8, before, "<tool_call id=\"toolu_1\" name=\"read_file\">{\"path\":\"a\"}</tool_call>") != null);
    try std.testing.expect(std.mem.find(u8, before, "<tool_result id=\"toolu_1\" error=\"true\">\nbody") != null);
    try std.testing.expect(std.mem.find(u8, before, "hm") == null);
    try std.testing.expectEqualStrings("image", content[1].object.get("type").?.string);
    const after = content[2].object.get("text").?.string;
    try std.testing.expect(std.mem.find(u8, after, "</tool_result>") != null);
    try std.testing.expect(std.mem.endsWith(u8, after, "Answer by calling one of the tools.\n"));
}

test "Claude Code starts with fx's tools only and no settings of its own" {
    const alloc = std.testing.allocator;
    var prompt: Prompt = .{
        .system = try alloc.dupe(u8, "sys"),
        .tools_json = try alloc.dupe(u8, "[]"),
        .user_line = try alloc.dupe(u8, "{}"),
    };
    defer prompt.deinit(alloc);
    const args = try argv(alloc, &prompt, "claude-opus-5-5", "high", mcp_config_json);
    defer alloc.free(args);
    const joined = try std.mem.join(alloc, " ", args);
    defer alloc.free(joined);
    try std.testing.expectEqualStrings(executable, args[0]);
    for ([_][]const u8{ "--model claude-opus-5-5", "--system-prompt sys", "--tools  --safe-mode", "--permission-prompt-tool stdio", "--effort high", "--strict-mcp-config" }) |part| {
        try std.testing.expect(std.mem.find(u8, joined, part) != null);
    }
    try std.testing.expect(std.mem.find(u8, joined, "--mcp-config {\"mcpServers\":{\"fx\":{\"type\":\"sdk\",\"name\":\"fx\"}}}") != null);
}

test "Claude Code gets fx's tools as an SDK MCP server" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { rpc: []const u8, expect: []const u8 }{
        .{ .rpc = "{\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"},\"jsonrpc\":\"2.0\",\"id\":0}", .expect = "2025-11-25" },
        .{ .rpc = "{\"method\":\"tools/list\",\"jsonrpc\":\"2.0\",\"id\":1}", .expect = "read_file" },
        .{ .rpc = "{\"method\":\"tools/call\",\"jsonrpc\":\"2.0\",\"id\":2}", .expect = "isError" },
        .{ .rpc = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", .expect = "\"result\":{}" },
        .{ .rpc = "{\"method\":\"prompts/list\",\"jsonrpc\":\"2.0\",\"id\":3}", .expect = "-32601" },
    };
    for (cases) |case| {
        var rpc = try std.json.parseFromSlice(std.json.Value, alloc, case.rpc, .{});
        defer rpc.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeMcpAnswer(&out.writer, "req-1", rpc.value.object, "[{\"name\":\"read_file\"}]");
        const line = out.written();
        try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
        try std.testing.expect(std.mem.find(u8, line, case.expect) != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const response = parsed.value.object.get("response").?.object;
        try std.testing.expectEqualStrings("req-1", response.get("request_id").?.string);
        try std.testing.expect(response.get("response").?.object.get("mcp_response") != null);
    }
}

test "Claude Code errors keep their own kind" {
    try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, failureKind("authentication_failed"));
    try std.testing.expectEqual(stream_provider.FailureKind.rate_limited, failureKind("rate_limit"));
    try std.testing.expectEqual(stream_provider.FailureKind.provider_error, failureKind("something_new"));
}

const TestPipes = struct {
    out_read: std.Io.File,
    out_write: std.Io.File,
    in_read: std.Io.File,
    in_write: std.Io.File,

    fn open() !TestPipes {
        var out: [2]std.c.fd_t = undefined;
        var in: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&out) != 0) return error.PipeFailed;
        if (std.c.pipe(&in) != 0) return error.PipeFailed;
        return .{
            .out_read = .{ .handle = out[0], .flags = .{ .nonblocking = false } },
            .out_write = .{ .handle = out[1], .flags = .{ .nonblocking = false } },
            .in_read = .{ .handle = in[0], .flags = .{ .nonblocking = false } },
            .in_write = .{ .handle = in[1], .flags = .{ .nonblocking = false } },
        };
    }

    fn close(self: TestPipes, io: std.Io) void {
        self.out_read.close(io);
        self.in_read.close(io);
        self.in_write.close(io);
    }
};

test "Claude Code output becomes the reply's SSE and fx answers its MCP setup" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const pipes = try TestPipes.open();
    defer pipes.close(io);
    try pipes.out_write.writeStreamingAll(io,
        \\{"type":"control_request","request_id":"r1","request":{"subtype":"mcp_message","server_name":"fx","message":{"method":"tools/list","jsonrpc":"2.0","id":1}}}
        \\{"type":"system","subtype":"init","tools":["mcp__fx__read_file"]}
        \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","role":"assistant","content":[]}},"parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":"toolu_sub"}
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"Hi"}]}}
        \\{"type":"stream_event","event":{"type":"message_stop"},"parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"after_stop"},"parent_tool_use_id":null}
        \\
    );
    pipes.out_write.close(io);

    var stdout_buffer: [256]u8 = undefined;
    var interface_buffer: [256]u8 = undefined;
    var session: Session = undefined;
    session.init(alloc, io, pipes.in_write, pipes.out_read, "[{\"name\":\"read_file\"}]", &stdout_buffer, &interface_buffer);
    defer session.deinit();
    const sse_text = try session.interface.allocRemaining(alloc, .unlimited);
    defer alloc.free(sse_text);
    try std.testing.expectEqualStrings(
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"content\":[]}}\n\n" ++
            "data: {\"type\":\"message_stop\"}\n\n",
        sse_text,
    );
    try std.testing.expect(session.failure() == null);

    var answer_buffer: [1024]u8 = undefined;
    const answer_len = try std.posix.read(pipes.in_read.handle, &answer_buffer);
    try std.testing.expect(std.mem.find(u8, answer_buffer[0..answer_len], "\"tools\":[{\"name\":\"read_file\"}]") != null);
}

test "Claude Code's own errors become the request's failure" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const pipes = try TestPipes.open();
    defer pipes.close(io);
    try pipes.out_write.writeStreamingAll(io,
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"Not logged in · Please run /login"}]},"error":"authentication_failed"}
        \\{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login"}
        \\
    );
    pipes.out_write.close(io);

    var stdout_buffer: [256]u8 = undefined;
    var interface_buffer: [256]u8 = undefined;
    var session: Session = undefined;
    session.init(alloc, io, pipes.in_write, pipes.out_read, null, &stdout_buffer, &interface_buffer);
    defer session.deinit();
    const sse_text = try session.interface.allocRemaining(alloc, .unlimited);
    defer alloc.free(sse_text);
    try std.testing.expectEqual(@as(usize, 0), sse_text.len);
    const reason = session.failure().?;
    try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, reason.kind);
    try std.testing.expectEqualStrings("Not logged in · Please run /login", reason.detail);
}
