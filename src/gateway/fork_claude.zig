//! Fork-only: the `claude` connection's model requests.
//!
//! With a Claude Console API key, requests go to the Messages API like any
//! other `anthropic-messages` connection. Without one, the connection uses
//! the user's Claude subscription through their own Claude Code CLI
//! (`fork_claude_code.zig`). Both ways get the effort control each Claude
//! model takes.
const std = @import("std");
const anthropic_messages = @import("anthropic_messages_protocol.zig");
const catalog = @import("../core/gateway/model_catalog.zig");
const chat_completions = @import("chat_completions.zig");
const classifier = @import("../core/permissions/auto_classifier.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const fork_claude = @import("../core/auth/fork_claude.zig");
const fork_claude_code = @import("fork_claude_code.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const review_messages = @import("vercel_protocol.zig");
const sse = @import("sse.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const gateway_step = @import("../core/agent/runtime/gateway_step.zig");
const gateway_client = @import("client.zig");
const types = @import("../core/shared/types.zig");
const transport = @import("configured_transport.zig");

const Allocator = std.mem.Allocator;

/// The levels Claude's effort parameter offers on current models. `auto` is
/// fx's word for "send no level", so the model's own default applies.
const adaptive_all_efforts = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("medium"),
    types.ReasoningEffort.literal("high"),
    types.ReasoningEffort.literal("xhigh"),
    types.ReasoningEffort.literal("max"),
};

/// Claude 4.6 has effort but not xhigh.
const adaptive_46_efforts = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("medium"),
    types.ReasoningEffort.literal("high"),
    types.ReasoningEffort.literal("max"),
};

/// Claude 4.5 and older use the legacy thinking budget instead of effort.
const legacy_efforts = [_]types.ReasoningEffort{
    types.ReasoningEffort.literal("low"),
    types.ReasoningEffort.literal("medium"),
    types.ReasoningEffort.literal("high"),
    types.ReasoningEffort.literal("max"),
};

const adaptive_all_levels = [_]configured_provider.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"low\"}" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"medium\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"high\"}" }} } },
    .{ .name = "xhigh", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"xhigh\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"max\"}" }} } },
};

const adaptive_46_levels = [_]configured_provider.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"low\"}" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"medium\"}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"high\"}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "output_config", .value_json = "{\"effort\":\"max\"}" }} } },
};

const legacy_levels = [_]configured_provider.EffortLevel{
    .{ .name = "low", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\",\"budget_tokens\":1024}" }} } },
    .{ .name = "medium", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\",\"budget_tokens\":4096}" }} } },
    .{ .name = "high", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\",\"budget_tokens\":16384}" }} } },
    .{ .name = "max", .fields = .{ .fields = &.{.{ .key = "thinking", .value_json = "{\"type\":\"enabled\",\"budget_tokens\":30000}" }} } },
};

const EffortMode = enum { adaptive, legacy };

/// Which wire control a Claude model uses. The subscription and API-key
/// connections both reach here, so an existing login gets this without being
/// written into settings again.
fn effortMode(model: []const u8) EffortMode {
    if (std.mem.find(u8, model, "-4-5") != null) return .legacy;
    return .adaptive;
}

fn effortOptions(model: []const u8) []const types.ReasoningEffort {
    return switch (effortMode(model)) {
        .legacy => &legacy_efforts,
        .adaptive => if (std.mem.find(u8, model, "-4-6") != null) &adaptive_46_efforts else &adaptive_all_efforts,
    };
}

fn effortLevels(model: []const u8) []const configured_provider.EffortLevel {
    return switch (effortMode(model)) {
        .legacy => &legacy_levels,
        .adaptive => if (std.mem.find(u8, model, "-4-6") != null) &adaptive_46_levels else &adaptive_all_levels,
    };
}

fn supportsModel(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "claude-");
}

fn fallbackCapabilities(model: []const u8) model_capabilities.Capabilities {
    if (!supportsModel(model)) return .{};
    return .{
        .supports_reasoning = true,
        .reasoning_efforts = .fromSlice(effortOptions(model)),
        .supports_tool_use = true,
        .supports_vision = true,
        .context_window = 200_000,
        .max_output_tokens = if (std.mem.find(u8, model, "-5-5") != null) 64_000 else 32_000,
    };
}

/// Fills the catalog entry with the controls this module will actually send.
/// A catalog fetched from settings may have no levels, and a cached one may
/// predate them.
fn applyCatalogEfforts(alloc: Allocator, entries: *std.ArrayList(catalog.ModelCatalogEntry)) Allocator.Error!void {
    for (entries.items) |*entry| {
        if (!supportsModel(entry.id)) continue;
        entry.has_reasoning = true;
        entry.reasoning_efforts.clearRetainingCapacity();
        try entry.reasoning_efforts.appendSlice(alloc, effortOptions(entry.id));
        if (entry.context_window == 0) entry.context_window = 200_000;
        entry.max_tokens = if (std.mem.find(u8, entry.id, "-5-5") != null) 64_000 else 32_000;
    }
}

/// Owned by the composition root and valid while its provider set is used.
pub const Context = struct {
    definition: *const configured_provider.Definition,
    base_model_catalog: ?catalog.Provider = null,
    base_cli_catalog: ?gateway_provider.CliModelCatalogProvider = null,

    fn streamProvider(self: *Context) stream_provider.Provider {
        return .{
            .context = self,
            .stream_fn = stream,
            .build_request_fn = buildForProvider,
            .project_replay_fn = anthropic_messages.project_replay,
        };
    }
};

pub fn bundle(context: *Context) provider_set.Bundle {
    const base = chat_completions.bundle(context.definition);
    context.base_model_catalog = base.model_catalog;
    context.base_cli_catalog = base.cli_model_catalog;

    const model_provider: catalog.Provider = base.model_catalog orelse .{
        .fetch_fn = unavailableCatalogFetch,
    };
    return .{
        .capabilities = base.capabilities,
        .fallback_model_capabilities_fn = fallbackCapabilities,
        .title_model = null,
        .agent_stream = context.streamProvider(),
        .cli_model_catalog = .{ .context = context, .fetch_fn = fetchCliCatalog },
        .model_catalog = .{
            .context = context,
            .fetch_fn = fetchCatalog,
            .lookup_capabilities_fn = lookupCapabilities,
            .provider_id = model_provider.provider_id,
        },
        .permission_reviewer = .{ .context = context, .review_fn = review },
    };
}

fn definitionOf(raw: ?*anyopaque) *const configured_provider.Definition {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    return context.definition;
}

fn unavailableCatalogFetch(_: ?*anyopaque, _: Allocator, _: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    return .{ .failure = .{ .category = .runtime } };
}

fn lookupCapabilities(raw: ?*anyopaque, model: []const u8) model_capabilities.Capabilities {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    var capabilities: model_capabilities.Capabilities = if (context.base_model_catalog) |base|
        if (base.lookup_capabilities_fn) |lookup| lookup(base.context, model) else .{}
    else
        .{};
    if (!supportsModel(model)) return capabilities;
    capabilities.supports_reasoning = true;
    capabilities.reasoning_efforts = .fromSlice(effortOptions(model));
    capabilities.supports_tool_use = true;
    capabilities.supports_vision = true;
    capabilities.context_window = capabilities.context_window orelse 200_000;
    capabilities.max_output_tokens = if (std.mem.find(u8, model, "-5-5") != null) 64_000 else 32_000;
    return capabilities;
}

fn fetchCatalog(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    if (context.base_model_catalog) |base| {
        var result = try base.fetch_fn(base.context, alloc, input);
        switch (result) {
            .catalog => |*entries| {
                if (entries.items.len != 0) {
                    applyCatalogEfforts(alloc, entries) catch |err| {
                        model_catalog.freeModelCatalog(alloc, entries);
                        return err;
                    };
                    return result;
                }
                model_catalog.freeModelCatalog(alloc, entries);
            },
            .failure => {},
        }
    }
    var result = try staticCatalog(context.definition, alloc, input);
    switch (result) {
        .catalog => |*entries| applyCatalogEfforts(alloc, entries) catch |err| {
            model_catalog.freeModelCatalog(alloc, entries);
            return err;
        },
        .failure => {},
    }
    return result;
}

fn staticCatalog(
    definition: *const configured_provider.Definition,
    alloc: Allocator,
    input: catalog.FetchInput,
) Allocator.Error!catalog.ProviderResult {
    const provider = chat_completions.declared_model_catalog_provider(definition);
    return provider.fetch_fn(provider.context, alloc, input);
}

fn fetchCliCatalog(raw: ?*anyopaque, alloc: Allocator, input: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const base = context.base_cli_catalog orelse return .{ .failure = .{
        .access = .init(input.access),
        .anonymous_fallback_used = false,
        .failure = .{ .category = .runtime },
    } };
    return base.fetch_fn(base.context, alloc, input);
}

fn buildForProvider(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    const definition = definitionOf(raw);
    var request_value = request;
    if (request_value.provider_options.reasoning) |effort| {
        if (supportsModel(request.model) and !effortSupported(request.model, effort.label())) {
            request_value.provider_options.reasoning = .auto;
        }
    }

    var local = definition.*;
    var metadata_override: [1]configured_provider.ModelMetadata = undefined;
    if (supportsModel(request.model)) {
        var selected_metadata: configured_provider.ModelMetadata = definition.metadata_for(request.model) orelse .{ .id = request.model };
        selected_metadata.reasoning_efforts = effortLevels(request.model);
        metadata_override[0] = selected_metadata;
        local.model_metadata = metadata_override[0..];
    }

    const body = try chat_completions.build_for(&local, alloc, request_value);
    defer alloc.free(body);
    return transformBody(alloc, body, request.model, request_value.provider_options.reasoning orelse .auto, true);
}

/// The request body with the thinking control `model` takes. Caller owns the
/// result.
fn transformBody(
    alloc: Allocator,
    body: []const u8,
    model: []const u8,
    effort: types.ReasoningEffort,
    apply_thinking: bool,
) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return alloc.dupe(u8, body);
    const arena = parsed.arena.allocator();
    const root = &parsed.value.object;
    if (apply_thinking) try applyThinking(arena, root, model, effort);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(parsed.value, .{}, &out.writer);
    return out.toOwnedSlice();
}

/// Adds the thinking control Claude expects for `model` and, when the asker
/// chose one, the level it should use. Current models take adaptive thinking
/// and `output_config.effort`; 4.5 and older take the legacy budget.
fn applyThinking(
    arena: Allocator,
    root: *std.json.ObjectMap,
    model: []const u8,
    effort: types.ReasoningEffort,
) !void {
    if (!supportsModel(model)) return;
    switch (effortMode(model)) {
        .adaptive => {
            if (root.get("thinking") == null) {
                var thinking: std.json.ObjectMap = .empty;
                try thinking.put(arena, "type", .{ .string = "adaptive" });
                try root.put(arena, "thinking", .{ .object = thinking });
            }
            if (effort != .auto and effortSupported(model, effort.label())) {
                var config: std.json.ObjectMap = .empty;
                if (root.get("output_config")) |value| {
                    if (value == .object) config = value.object;
                }
                const label = try arena.dupe(u8, effort.label());
                try config.put(arena, "effort", .{ .string = label });
                try root.put(arena, "output_config", .{ .object = config });
            }
        },
        .legacy => {
            if (effort == .auto or root.get("thinking") != null) return;
            const budget = legacyBudget(effort.label()) orelse return;
            var thinking: std.json.ObjectMap = .empty;
            try thinking.put(arena, "type", .{ .string = "enabled" });
            try thinking.put(arena, "budget_tokens", .{ .integer = budget });
            try root.put(arena, "thinking", .{ .object = thinking });
        },
    }
}

fn effortSupported(model: []const u8, label: []const u8) bool {
    for (effortOptions(model)) |option| {
        if (std.mem.eql(u8, option.label(), label)) return true;
    }
    return false;
}

fn legacyBudget(label: []const u8) ?i64 {
    if (std.mem.eql(u8, label, "low")) return 1024;
    if (std.mem.eql(u8, label, "medium")) return 4096;
    if (std.mem.eql(u8, label, "high")) return 16384;
    if (std.mem.eql(u8, label, "max")) return 30000;
    return null;
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) !stream_provider.Result {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);

    const payload = request.prepared_request_body orelse
        try buildForProvider(context, alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);

    if (!fork_claude.usesClaudeCode(context.definition)) {
        return transport.send(alloc, context.definition, request, payload, consume);
    }
    return fork_claude_code.send(alloc, request, payload, claudeCodeEffort(request), limitsFor(request, fork_claude_code.tool_prefix));
}

/// The `--effort` level for Claude Code, or null for the model's default.
fn claudeCodeEffort(request: stream_provider.ModelRequest) ?[]const u8 {
    const effort = request.provider_options.reasoning orelse return null;
    if (effort == .auto or !supportsModel(request.model)) return null;
    if (!effortSupported(request.model, effort.label())) return null;
    // `--effort` sets Claude Code's adaptive effort; older models take a
    // thinking budget it does not offer.
    if (effortMode(request.model) != .adaptive) return null;
    return effort.label();
}

fn limitsFor(request: stream_provider.ModelRequest, tool_name_prefix: ?[]const u8) anthropic_messages.Limits {
    var limits: anthropic_messages.Limits = .{ .tool_name_prefix = tool_name_prefix };
    if (request.content_capture_limit) |limit| limits.content_bytes = @min(limit, limits.content_bytes);
    return limits;
}

fn consume(alloc: Allocator, reader: *std.Io.Reader, request: stream_provider.ModelRequest, progress: ?sse.Progress) !stream_provider.Result {
    return anthropic_messages.consume_stream(alloc, reader, request.data(), limitsFor(request, null), request.events, request.cancel_flag, progress);
}

const Review = struct {
    context: *Context,
    input: classifier.ProviderInput,
};

fn review(raw: ?*anyopaque, alloc: Allocator, input: classifier.ProviderInput, request: classifier.ReviewRequest) !classifier.ParseOutcome {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    var state = Review{ .context = context, .input = input };
    return classifier.Reviewer.withTransportModel(.{
        .context = &state,
        .build_fn = buildReview,
        .send_fn = sendReview,
    }, input.cancel_flag, classifier.Reviewer.default_timeout_ms, context.definition.reviewer_model orelse request.review_turn.model).review(alloc, request);
}

fn buildReview(
    raw: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    _: []const u8,
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
    follow_up: []const types.ChatMessage,
    target_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel: *std.atomic.Value(bool),
) ![]u8 {
    // This reviewer does not read stored answers, so it never gets read turns.
    if (follow_up.len > 0) return error.ReadTurnsUnsupported;
    const state: *Review = @ptrCast(@alignCast(raw));
    const expanded = try review_messages.expandPendingToolReviewMessages(alloc, messages, target_id, deadline, cancel);
    defer alloc.free(expanded);
    const output_limit = if (state.context.definition.metadata_for(model)) |metadata|
        @min(metadata.max_output_tokens orelse 2048, 2048)
    else
        2048;
    const body = try chat_completions.build_for(state.context.definition, alloc, .{
        .model = model,
        .instructions = instructions,
        .messages = expanded,
        .tools = .{ .additional_functions = &.{classifier.function_schema} },
        .tool_choice = .required,
        .provider_options = .{},
        .max_output_tokens = output_limit,
    });
    defer alloc.free(body);
    return transformBody(alloc, body, model, .auto, false);
}

fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}

fn freeResult(raw: *anyopaque, alloc: Allocator) void {
    const result: *stream_provider.Result = @ptrCast(@alignCast(raw));
    result.deinit(alloc);
    alloc.destroy(result);
}

fn sendReview(
    raw: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    payload: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel: *std.atomic.Value(bool),
) !classifier.TransportOutcome {
    const state: *Review = @ptrCast(@alignCast(raw));
    var delivery: stream_provider.DeliveryCertainty = .init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var event_context: u8 = 0;
    var result = gateway_step.streamModelCompletion(state.context.streamProvider(), alloc, .{
        .credential = .{ .direct = .{
            .secret_bytes = state.input.credential,
            .source = state.input.credential_source,
        } },
        .model = model,
        .retry_count = 1,
        .messages = &.{},
        .tools = .{ .additional_functions = &.{classifier.function_schema} },
        .tool_choice = .required,
        .provider_options = .{},
        .prepared_request_body = payload,
        .trace_ctx = .{},
        .content_capture_limit = 16 * 1024,
        .deadline = deadline,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &event_context, .emit_fn = ignoreEvent },
        .cancel_flag = cancel,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .cancelled,
        error.RequiredToolMissing => return .{ .completion = .{ .completion = .{} } },
        else => return .{ .failed = classifier.TransportFailure.ofError(err, gateway_client.networkFailureCause(err)) },
    };
    errdefer result.deinit(alloc);
    if (result == .failed) {
        const failure = classifier.TransportFailure.ofProvider(result.failed);
        result.deinit(alloc);
        return .{ .failed = failure };
    }
    if (result.completed.completion.finish_reason == .length) {
        result.deinit(alloc);
        return .{ .failed = .{ .kind = .rejected, .error_name = "output_limit" } };
    }
    const owned = try alloc.create(stream_provider.Result);
    owned.* = result;
    return .{ .completion = .{ .completion = owned.completed.completion, .context = owned, .deinit_fn = freeResult } };
}

test "Claude bodies carry the thinking control each model takes" {
    const alloc = std.testing.allocator;
    const body =
        \\{"model":"claude-sonnet-5-5","max_tokens":4096,"stream":true,"system":"be brief","messages":[{"role":"user","content":"abcdefghijklmnopqrstu"}],"tools":[{"name":"read_file","description":"Read","input_schema":{}}]}
    ;
    const rewritten = try transformBody(alloc, body, "claude-sonnet-5-5", .auto, true);
    defer alloc.free(rewritten);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rewritten, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("be brief", root.get("system").?.string);
    try std.testing.expectEqualStrings("read_file", root.get("tools").?.array.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("adaptive", root.get("thinking").?.object.get("type").?.string);
    try std.testing.expect(root.get("output_config") == null);

    const high = try transformBody(alloc, body, "claude-sonnet-5-5", types.ReasoningEffort.literal("xhigh"), true);
    defer alloc.free(high);
    var parsed_high = try std.json.parseFromSlice(std.json.Value, alloc, high, .{});
    defer parsed_high.deinit();
    try std.testing.expectEqualStrings("xhigh", parsed_high.value.object.get("output_config").?.object.get("effort").?.string);

    const legacy = try transformBody(alloc, body, "claude-haiku-4-5", types.ReasoningEffort.literal("high"), true);
    defer alloc.free(legacy);
    var parsed_legacy = try std.json.parseFromSlice(std.json.Value, alloc, legacy, .{});
    defer parsed_legacy.deinit();
    try std.testing.expectEqualStrings("enabled", parsed_legacy.value.object.get("thinking").?.object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 16384), parsed_legacy.value.object.get("thinking").?.object.get("budget_tokens").?.integer);
}
