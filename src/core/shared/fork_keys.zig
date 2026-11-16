//! Fork-only: API keys that `fx login <provider> --api-key <key>` saves.
//!
//! A custom connection reads its key from an environment variable. This file
//! keeps keys in `~/.fx/fork_keys` (mode 0600, one `NAME=value` per line) and
//! answers `io.getenv` for names that start with `FX_FORK_`, so a saved key
//! works without exporting it. Child processes do not inherit these keys.
const std = @import("std");
const builtin = @import("builtin");
const io = @import("io.zig");
const profile_paths = @import("profile_paths.zig");

pub const prefix = "FX_FORK_";
const file_name = "fork_keys";
const max_file_bytes = 8192;
const max_key_bytes = 1024;

const unloaded = 0;
const loading = 1;
const ready = 2;
var state: std.atomic.Value(u8) = .init(unloaded);
var bytes: [max_file_bytes]u8 = undefined;
var len: usize = 0;

/// OpenCode Go routes and caches by the `x-opencode-session` header, which a
/// connection can only fill from an environment variable. This name answers
/// with an id made once per process.
// ponytail: one id per process, so a resumed conversation gets a new one and
// loses its prompt cache; key it by fx session id if that matters.
pub const session_name = prefix ++ "OPENCODE_SESSION";
var session_id: [32]u8 = undefined;

/// The saved value for `name`, or null. Borrowed for the life of the process.
pub fn lookup(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    // Unit tests never read the real profile.
    if (builtin.is_test) return null;
    if (state.load(.acquire) != ready) {
        if (state.cmpxchgStrong(unloaded, loading, .acquire, .acquire) == null) {
            load();
            state.store(ready, .release);
        } else while (state.load(.acquire) != ready) std.atomic.spinLoopHint();
    }
    if (std.mem.eql(u8, name, session_name)) return &session_id;
    return find(bytes[0..len], name);
}

fn load() void {
    var seed: [2]u64 = undefined;
    seed[0] = std.hash.Wyhash.hash(@intFromPtr(&seed), std.mem.asBytes(&io.nanoTimestamp()));
    seed[1] = std.hash.Wyhash.hash(seed[0], "fx-fork-session");
    session_id = std.fmt.bytesToHex(std.mem.asBytes(&seed), .lower);
    var path_buf: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&path_buf);
    const home = io.homeDir() orelse return;
    const path = profile_paths.rootPath(fba.allocator(), home, &.{file_name}) catch return;
    const text = std.Io.Dir.cwd().readFile(io.getIo(), path, &bytes) catch return;
    len = text.len;
}

fn find(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > name.len and line[name.len] == '=' and std.mem.startsWith(u8, line, name)) {
            return line[name.len + 1 ..];
        }
    }
    return null;
}

pub const SaveError = error{ InvalidKey, HomeNotSet, TooManyKeys };

/// Saves `value` under `name`, replacing an earlier value, and makes it
/// visible to `lookup` in this process.
pub fn save(alloc: std.mem.Allocator, name: []const u8, value: []const u8) !void {
    if (value.len == 0 or value.len > max_key_bytes) return error.InvalidKey;
    for (value) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidKey;
    const home = io.homeDir() orelse return error.HomeNotSet;
    const root = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root);
    const path = try profile_paths.rootPath(alloc, home, &.{file_name});
    defer alloc.free(path);
    const zio = io.getIo();
    _ = lookup(prefix); // Load first, so the write below is the only later change.
    try std.Io.Dir.cwd().createDirPath(zio, root);

    var old_buf: [max_file_bytes]u8 = undefined;
    const old: ?[]const u8 = std.Io.Dir.cwd().readFile(zio, path, &old_buf) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const text = try replace(alloc, old orelse "", name, value);
    defer alloc.free(text);
    if (text.len > max_file_bytes) return error.TooManyKeys;
    if (old == null) {
        // `writeFileAtomic` keeps an existing file's mode, so create it private.
        var file = try std.Io.Dir.createFileAbsolute(zio, path, .{ .permissions = .fromMode(0o600) });
        file.close(zio);
    }
    try io.writeFileAtomic(alloc, path, text);

    @memcpy(bytes[0..text.len], text);
    len = text.len;
    state.store(ready, .release);
}

/// Removes `name` from the saved keys. A name that is not there is not an
/// error. The file is left uncreated when it does not exist yet.
pub fn remove(alloc: std.mem.Allocator, name: []const u8) !void {
    if (!std.mem.startsWith(u8, name, prefix)) return;
    if (builtin.is_test) return;
    const home = io.homeDir() orelse return error.HomeNotSet;
    const path = try profile_paths.rootPath(alloc, home, &.{file_name});
    defer alloc.free(path);
    const zio = io.getIo();
    _ = lookup(prefix); // Load first, so the write below is the only later change.

    var old_buf: [max_file_bytes]u8 = undefined;
    const old: ?[]const u8 = std.Io.Dir.cwd().readFile(zio, path, &old_buf) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (old == null) {
        removeFromMemory(alloc, name);
        return;
    }
    const text = try without(alloc, old.?, name);
    defer alloc.free(text);
    try io.writeFileAtomic(alloc, path, text);
    @memcpy(bytes[0..text.len], text);
    len = text.len;
    state.store(ready, .release);
}

/// `old` without `name`'s line. Caller owns the result.
fn without(alloc: std.mem.Allocator, old: []const u8, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line.len > name.len and line[name.len] == '=' and std.mem.startsWith(u8, line, name)) continue;
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

fn removeFromMemory(alloc: std.mem.Allocator, name: []const u8) void {
    const text = without(alloc, bytes[0..len], name) catch return;
    defer alloc.free(text);
    @memcpy(bytes[0..text.len], text);
    len = text.len;
}

/// `old` without `name`'s line, then `name=value`. Caller owns the result.
fn replace(alloc: std.mem.Allocator, old: []const u8, name: []const u8, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line.len > name.len and line[name.len] == '=' and std.mem.startsWith(u8, line, name)) continue;
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }
    try out.appendSlice(alloc, name);
    try out.append(alloc, '=');
    try out.appendSlice(alloc, value);
    try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

test "fork keys replace one name and keep the others" {
    const alloc = std.testing.allocator;
    const first = try replace(alloc, "", "FX_FORK_A", "one");
    defer alloc.free(first);
    const second = try replace(alloc, first, "FX_FORK_AB", "two");
    defer alloc.free(second);
    const third = try replace(alloc, second, "FX_FORK_A", "three=3");
    defer alloc.free(third);
    try std.testing.expectEqualStrings("FX_FORK_AB=two\nFX_FORK_A=three=3\n", third);
    try std.testing.expectEqualStrings("three=3", find(third, "FX_FORK_A").?);
    try std.testing.expectEqualStrings("two", find(third, "FX_FORK_AB").?);
    try std.testing.expect(find(third, "FX_FORK_ABC") == null);
}

test "fork keys remove one name and keep the others" {
    const alloc = std.testing.allocator;
    const first = try replace(alloc, "", "FX_FORK_A", "one");
    defer alloc.free(first);
    const second = try replace(alloc, first, "FX_FORK_AB", "two");
    defer alloc.free(second);

    const removed = try without(alloc, second, "FX_FORK_A");
    defer alloc.free(removed);
    try std.testing.expectEqualStrings("FX_FORK_AB=two\n", removed);
}
