//! Fork-only: `fx login claude --api-key <key>` and
//! `fx login opencode-go --api-key <key>`.
//!
//! Each provider is an ordinary custom connection. Signing in saves the key
//! with `fork_keys` and writes the connection and a first model into
//! `~/.fx/settings.json`; the caller then selects it like `fx provider <name>`.
//! Everything after that, including `/model`, is upstream's custom connection
//! code, so this file is the only place that knows these providers.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const fork_keys = @import("../shared/fork_keys.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const Allocator = std.mem.Allocator;

const Provider = struct {
    id: []const u8,
    key_env: []const u8,
    /// Selected on the first sign-in. `/model` lists the rest.
    first_model: []const u8,
    /// The connection as `providers.<id>` in settings.json.
    definition: []const u8,
    /// Shown when `--api-key` is missing.
    key_hint: []const u8,
};

const providers = [_]Provider{
    .{
        .id = "opencode-go",
        .key_env = fork_keys.prefix ++ "OPENCODE_GO_API_KEY",
        .first_model = "glm-5.3",
        .definition =
        \\{"protocol":"openai-chat-completions","base_url":"https://opencode.ai/inference/go/openai/v1","auth":{"type":"bearer","env":"FX_FORK_OPENCODE_GO_API_KEY"},"headers":{"x-opencode-session":{"env":"FX_FORK_OPENCODE_SESSION"}},"fetch_models":true,"model_defaults":{"context_window":256000,"supports_tool_use":true}}
        ,
        .key_hint = "fx login opencode-go: pass your OpenCode Go key: fx login opencode-go --api-key <key>\n",
    },
    .{
        .id = "claude",
        .key_env = fork_keys.prefix ++ "CLAUDE_API_KEY",
        .first_model = "claude-sonnet-5-5",
        // The Claude API takes its key in `x-api-key`, not Authorization.
        .definition =
        \\{"protocol":"anthropic-messages","base_url":"https://api.anthropic.com/v1","auth":{"type":"none"},"headers":{"x-api-key":{"env":"FX_FORK_CLAUDE_API_KEY"}},"fetch_models":true,"model_defaults":{"context_window":200000,"max_output_tokens":32000,"supports_tool_use":true,"supports_vision":true}}
        ,
        .key_hint = "fx login claude: Anthropic allows Claude subscription sign-in only in its own apps, so fx signs in with a Claude Console API key (https://console.anthropic.com/settings/keys):\n  fx login claude --api-key <key>\n",
    },
};

pub const Outcome = union(enum) {
    /// Not one of this file's providers: upstream handles the arguments.
    not_fork,
    /// What to print to stderr before exiting as a usage error.
    usage: []const u8,
    /// The key and connection are saved; select this provider id.
    saved: []const u8,
};

const Parsed = union(enum) { usage: []const u8, key: struct { provider: *const Provider, key: []const u8 } };

fn parse(rest: []const [:0]const u8) ?Parsed {
    if (rest.len == 0) return null;
    const provider = for (&providers) |*candidate| {
        if (std.mem.eql(u8, rest[0], candidate.id)) break candidate;
    } else return null;
    const flag = "--api-key";
    const key: []const u8 = if (rest.len == 3 and std.mem.eql(u8, rest[1], flag))
        rest[2]
    else if (rest.len == 2 and std.mem.startsWith(u8, rest[1], flag ++ "="))
        rest[1][flag.len + 1 ..]
    else
        return .{ .usage = provider.key_hint };
    return .{ .key = .{ .provider = provider, .key = key } };
}

/// Handles `fx login`'s arguments when they name a fork provider.
pub fn run(alloc: Allocator, rest: []const [:0]const u8) !Outcome {
    const parsed = parse(rest) orelse return .not_fork;
    const login = switch (parsed) {
        .usage => |text| return .{ .usage = text },
        .key => |login| login,
    };
    fork_keys.save(alloc, login.provider.key_env, login.key) catch |err| switch (err) {
        error.InvalidKey => return .{ .usage = "fx login: the API key is empty, too long, or has spaces or control characters\n" },
        else => return err,
    };
    try writeSettings(alloc, login.provider);
    return .{ .saved = login.provider.id };
}

fn writeSettings(alloc: Allocator, provider: *const Provider) !void {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    const path = try profile_paths.settingsPath(alloc, home);
    defer alloc.free(path);
    const old: ?[]u8 = blk: {
        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk null,
            else => return err,
        };
        defer file.close(io_mod.getIo());
        break :blk try io_mod.readFileToEnd(alloc, &file, 4 * 1024 * 1024);
    };
    defer if (old) |text| alloc.free(text);
    const text = try mergeSettings(alloc, old orelse "{}", provider);
    defer alloc.free(text);
    try io_mod.writeFileAtomic(alloc, path, text);
}

/// `settings` with the provider's connection, and its first model unless one
/// is already chosen. Caller owns the result.
fn mergeSettings(alloc: Allocator, settings: []const u8, provider: *const Provider) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, settings, .{});
    if (root != .object) return error.InvalidSettingsShape;

    const connections = try childObject(arena, &root.object, "providers");
    try connections.put(arena, provider.id, try std.json.parseFromSliceLeaky(std.json.Value, arena, provider.definition, .{}));
    const models = try childObject(arena, &root.object, "models");
    if (!models.contains(provider.id)) try models.put(arena, provider.id, .{ .string = provider.first_model });

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn childObject(arena: Allocator, parent: *std.json.ObjectMap, key: []const u8) !*std.json.ObjectMap {
    const slot = try parent.getOrPut(arena, key);
    if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
    if (slot.value_ptr.* != .object) return error.InvalidSettingsShape;
    return &slot.value_ptr.object;
}

test "fork login leaves upstream providers to upstream" {
    try std.testing.expect(parse(&.{}) == null);
    try std.testing.expect(parse(&.{"grok"}) == null);
    try std.testing.expect(parse(&.{ "vercel", "--api-key" }) == null);
}

test "fork login reads the key in both spellings and asks for a missing one" {
    try std.testing.expectEqualStrings("k1", parse(&.{ "opencode-go", "--api-key", "k1" }).?.key.key);
    try std.testing.expectEqualStrings("k2", parse(&.{ "claude", "--api-key=k2" }).?.key.key);
    try std.testing.expect(parse(&.{"claude"}).? == .usage);
    try std.testing.expect(parse(&.{ "opencode-go", "--api-key" }).? == .usage);
}

test "fork login connections are valid custom connections" {
    const configured_provider = @import("../config/configured_provider.zig");
    const alloc = std.testing.allocator;
    for (&providers) |*provider| {
        const text = try mergeSettings(alloc, "{\"provider\":\"gateway\",\"models\":{\"gateway\":\"m\"}}", provider);
        defer alloc.free(text);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("m", parsed.value.object.get("models").?.object.get("gateway").?.string);
        try std.testing.expectEqualStrings(provider.first_model, parsed.value.object.get("models").?.object.get(provider.id).?.string);
        var registry = try configured_provider.Registry.parse(alloc, parsed.value.object.get("providers").?);
        defer registry.deinit(alloc);
        try std.testing.expect(registry.get(provider.id) != null);
        try std.testing.expect(std.mem.find(u8, provider.definition, provider.key_env) != null);
    }
}

test "fork login keeps a model that is already chosen" {
    const alloc = std.testing.allocator;
    const text = try mergeSettings(alloc, "{\"models\":{\"claude\":\"claude-fable-5-2\"}}", &providers[1]);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "claude-fable-5-2") != null);
    try std.testing.expect(std.mem.find(u8, text, providers[1].first_model) == null);
}
