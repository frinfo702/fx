//! Fork-only: the `claude` connection's sign-in.
//!
//! A Claude Pro/Max subscription is used through the user's own Claude Code
//! CLI, the way the Claude Agent SDK uses it: Claude Code signs in with
//! `claude auth login` and keeps its own credential, and fx starts `claude`
//! for each model request (`src/gateway/fork_claude_code.zig`). fx never
//! reads, stores, or sends that credential.
//!
//! The other way in is a Claude Console API key, which fx keeps in
//! `fork_keys` and sends to the Messages API itself.
const std = @import("std");
const configured_provider = @import("../config/configured_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fork_keys = @import("../shared/fork_keys.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const Allocator = std.mem.Allocator;

pub const api_key_env = fork_keys.prefix ++ "CLAUDE_API_KEY";
const executable = "claude";
const max_status_bytes: usize = 64 * 1024;

/// What Claude Code says about its own sign-in.
pub const Status = union(enum) {
    /// `claude` is not on PATH, or it would not run.
    not_installed,
    signed_out,
    /// `method` is Claude Code's `authMethod`, such as `claude.ai`. Owned;
    /// free with `deinit`.
    signed_in: struct { method: []u8, plan: ?[]u8 },

    pub fn deinit(self: *Status, alloc: Allocator) void {
        switch (self.*) {
            .signed_in => |value| {
                alloc.free(value.method);
                if (value.plan) |plan| alloc.free(plan);
            },
            else => {},
        }
        self.* = undefined;
    }
};

/// Asks `claude auth status` whether Claude Code is signed in. The caller
/// frees the result with `deinit`.
pub fn status(alloc: Allocator) !Status {
    if (comptime host_target.is_wasm) return .not_installed;
    const io = io_mod.getIo();
    var child = std.process.spawn(io, .{
        .argv = &.{ executable, "auth", "status", "--json" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| {
        debug_trace.logf("auth", "Claude Code status start failed err={s}", .{@errorName(err)});
        return .not_installed;
    };
    defer child.kill(io);
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const bytes = reader.interface.allocRemaining(alloc, .limited(max_status_bytes)) catch |err| {
        debug_trace.logf("auth", "Claude Code status read failed err={s}", .{@errorName(err)});
        return .not_installed;
    };
    defer alloc.free(bytes);
    return parseStatus(alloc, bytes);
}

fn parseStatus(alloc: Allocator, bytes: []const u8) !Status {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return .not_installed;
    defer parsed.deinit();
    if (parsed.value != .object) return .not_installed;
    const object = parsed.value.object;
    const signed_in = if (object.get("loggedIn")) |value| value == .bool and value.bool else false;
    if (!signed_in) return .signed_out;
    const method = if (object.get("authMethod")) |value| if (value == .string) value.string else "unknown" else "unknown";
    const owned_method = try alloc.dupe(u8, method);
    errdefer alloc.free(owned_method);
    const plan: ?[]u8 = if (object.get("subscriptionType")) |value|
        if (value == .string and value.string.len != 0) try alloc.dupe(u8, value.string) else null
    else
        null;
    return .{ .signed_in = .{ .method = owned_method, .plan = plan } };
}

/// Runs `claude auth login` in this terminal, so Claude Code signs in with
/// its own flow. True when it exited successfully.
pub fn runLogin() !bool {
    if (comptime host_target.is_wasm) return false;
    const io = io_mod.getIo();
    var child = std.process.spawn(io, .{
        .argv = &.{ executable, "auth", "login", "--claudeai" },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        debug_trace.logf("auth", "Claude Code login start failed err={s}", .{@errorName(err)});
        return error.ClaudeCodeNotInstalled;
    };
    const term = child.wait(io) catch |err| {
        child.kill(io);
        return err;
    };
    return term.success();
}

/// Removes what an earlier fx build saved when it signed in to Claude itself:
/// its token file and the values its requests read. fx no longer uses them.
pub fn forgetLegacySignIn(alloc: Allocator) void {
    if (comptime host_target.is_wasm) return;
    for (legacy_keys) |name| {
        fork_keys.remove(alloc, name) catch |err| switch (err) {
            error.HomeNotSet => return,
            else => debug_trace.logf("auth", "Claude legacy key cleanup failed name={s} err={s}", .{ name, @errorName(err) }),
        };
    }
    const home = io_mod.homeDir() orelse return;
    for (legacy_files) |file_name| {
        const path = profile_paths.rootPath(alloc, home, &.{file_name}) catch return;
        defer alloc.free(path);
        std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => debug_trace.logf("auth", "Claude legacy file cleanup failed file={s} err={s}", .{ file_name, @errorName(err) }),
        };
    }
}

const legacy_keys = [_][]const u8{
    fork_keys.prefix ++ "CLAUDE_OAUTH_TOKEN",
    fork_keys.prefix ++ "CLAUDE_ANTHROPIC_BETA",
    fork_keys.prefix ++ "CLAUDE_USER_AGENT",
    fork_keys.prefix ++ "CLAUDE_CODE_VERSION",
};
const legacy_files = [_][]const u8{ "claude-auth.json", "claude-auth.lock" };

/// Removes an API key saved by `fx login claude --api-key`.
pub fn logoutApiKey(alloc: Allocator) !void {
    fork_keys.remove(alloc, api_key_env) catch |err| switch (err) {
        error.HomeNotSet => {},
        else => return err,
    };
}

/// True for the custom `claude` connection this fork owns, whether it goes
/// through Claude Code or sends an API key.
pub fn isDefinition(definition: *const configured_provider.Definition) bool {
    return std.mem.eql(u8, definition.id, "claude");
}

/// True when the `claude` connection goes through Claude Code: it has no
/// credential of its own, neither a bearer token nor an `x-api-key` header.
pub fn usesClaudeCode(definition: *const configured_provider.Definition) bool {
    if (!isDefinition(definition)) return false;
    if (definition.auth != .none) return false;
    for (definition.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "x-api-key")) return false;
    }
    return true;
}

test "Claude Code status reads its sign-in" {
    const alloc = std.testing.allocator;
    {
        var result = try parseStatus(alloc, "{\"loggedIn\":true,\"authMethod\":\"claude.ai\",\"subscriptionType\":\"max\"}");
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("claude.ai", result.signed_in.method);
        try std.testing.expectEqualStrings("max", result.signed_in.plan.?);
    }
    {
        var result = try parseStatus(alloc, "{\"loggedIn\":false,\"authMethod\":\"none\"}");
        defer result.deinit(alloc);
        try std.testing.expect(result == .signed_out);
    }
    {
        var result = try parseStatus(alloc, "command not found");
        defer result.deinit(alloc);
        try std.testing.expect(result == .not_installed);
    }
}
