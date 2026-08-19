const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const host_target = @import("../../core/hosts/target.zig");
const io_mod = @import("../../core/shared/io.zig");

const Allocator = std.mem.Allocator;

/// Firecrawl renders the page remotely and returns Markdown, so web_fetch keeps
/// its own converter for the default transport and only classifies the payload
/// when this backend is selected.
pub const markdown_mime = "text/markdown";
pub const api_key_env = "FIRECRAWL_API_KEY";
pub const backend_env = "FX_WEB_FETCH_BACKEND";
pub const backend_name = "firecrawl";
pub const scrape_endpoint = "https://api.firecrawl.dev/v2/scrape";

const user_agent = "fx (web_fetch; +https://github.com/vercel-labs/fx)";
const socket_timeout_sec: i64 = 30;
const remote_timeout_ms: u32 = 25_000;
const max_response_bytes: usize = 10 * 1024 * 1024;
const send_buffer_len: usize = 8192;
const transfer_buffer_len: usize = 64 * 1024;

pub const Request = struct {
    api_key: []const u8,
    url: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

/// Scraped page owned by the caller.
pub const Document = struct {
    final_url: []u8,
    status: std.http.Status,
    mime_type: []u8,
    markdown: []u8,

    pub fn deinit(self: *Document, alloc: Allocator) void {
        alloc.free(self.final_url);
        alloc.free(self.mime_type);
        alloc.free(self.markdown);
        self.* = undefined;
    }
};

/// Raw Firecrawl reply owned by the caller.
pub const Response = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *Response, alloc: Allocator) void {
        alloc.free(self.body);
        self.* = .{ .status = .ok, .body = &.{} };
    }
};

pub const PostFn = *const fn (*anyopaque, Allocator, Request, []const u8) anyerror!Response;

pub const Client = struct {
    ctx: *anyopaque,
    post: PostFn,
};

var default_client_ctx: u8 = 0;

pub fn defaultClient() Client {
    return .{ .ctx = @ptrCast(&default_client_ctx), .post = postDefault };
}

/// Returns the key only when the operator opted this backend in explicitly, so
/// an unrelated `FIRECRAWL_API_KEY` in the environment never redirects
/// web_fetch away from direct retrieval.
pub fn selectedApiKey() ?[]const u8 {
    return selectedApiKeyForProbe(.{
        .backend = io_mod.getenv(backend_env),
        .api_key = io_mod.getenv(api_key_env),
    });
}

const CredentialProbe = struct {
    backend: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
};

fn selectedApiKeyForProbe(probe: CredentialProbe) ?[]const u8 {
    const backend = probe.backend orelse return null;
    if (!std.ascii.eqlIgnoreCase(backend, backend_name)) return null;
    const api_key = probe.api_key orelse return null;
    if (api_key.len == 0) return null;
    return api_key;
}

pub fn scrape(alloc: Allocator, request: Request, client: Client) !Document {
    if (request.api_key.len == 0) return error.FirecrawlApiKeyMissing;
    try checkCancelled(request);

    const payload = try buildScrapeRequest(alloc, request.url);
    defer alloc.free(payload);

    var response = try client.post(client.ctx, alloc, request, payload);
    defer response.deinit(alloc);
    try checkCancelled(request);

    if (response.status != .ok) {
        debug_trace.logf("tool", "web_fetch firecrawl scrape rejected status={d}", .{@intFromEnum(response.status)});
        return scrapeStatusError(response.status);
    }
    return parseScrapeResponse(alloc, response.body, request.url);
}

fn checkCancelled(request: Request) !void {
    const cancel_flag = request.cancel_flag orelse return;
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
}

const StatusError = error{
    FirecrawlAuthorizationFailed,
    FirecrawlCreditsExhausted,
    FirecrawlRateLimited,
    FirecrawlRequestFailed,
};

fn scrapeStatusError(status: std.http.Status) StatusError {
    return switch (status) {
        .unauthorized, .forbidden => error.FirecrawlAuthorizationFailed,
        .payment_required => error.FirecrawlCreditsExhausted,
        .too_many_requests => error.FirecrawlRateLimited,
        else => error.FirecrawlRequestFailed,
    };
}

fn buildScrapeRequest(alloc: Allocator, url: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"url\":");
    try std.json.Stringify.value(url, .{}, &out.writer);
    try out.writer.print(
        ",\"formats\":[\"markdown\"],\"onlyMainContent\":true,\"timeout\":{d}}}",
        .{remote_timeout_ms},
    );
    return try out.toOwnedSlice();
}

/// Projects the reply onto the fields web_fetch reports. The upstream status
/// comes from Firecrawl's page metadata so a fetched error page stays visible
/// as one instead of being reported as a successful retrieval.
fn parseScrapeResponse(alloc: Allocator, body: []const u8, requested_url: []const u8) !Document {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch
        return error.FirecrawlResponseInvalid;
    defer parsed.deinit();
    if (parsed.value != .object) return error.FirecrawlResponseInvalid;

    const data = parsed.value.object.get("data") orelse return error.FirecrawlResponseInvalid;
    if (data != .object) return error.FirecrawlResponseInvalid;
    const markdown = data.object.get("markdown") orelse return error.FirecrawlMarkdownMissing;
    if (markdown != .string) return error.FirecrawlMarkdownMissing;

    const metadata = metadataObject(data.object);
    const owned_markdown = try alloc.dupe(u8, markdown.string);
    errdefer alloc.free(owned_markdown);
    const owned_mime = try alloc.dupe(u8, markdown_mime);
    errdefer alloc.free(owned_mime);
    return .{
        .final_url = try alloc.dupe(u8, finalUrl(metadata) orelse requested_url),
        .status = upstreamStatus(metadata),
        .mime_type = owned_mime,
        .markdown = owned_markdown,
    };
}

fn metadataObject(data: std.json.ObjectMap) ?std.json.ObjectMap {
    const metadata = data.get("metadata") orelse return null;
    if (metadata != .object) return null;
    return metadata.object;
}

fn finalUrl(metadata: ?std.json.ObjectMap) ?[]const u8 {
    const object = metadata orelse return null;
    const value = object.get("sourceURL") orelse object.get("url") orelse return null;
    if (value != .string) return null;
    if (value.string.len == 0) return null;
    return value.string;
}

fn upstreamStatus(metadata: ?std.json.ObjectMap) std.http.Status {
    const object = metadata orelse return .ok;
    const value = object.get("statusCode") orelse return .ok;
    if (value != .integer) return .ok;
    if (value.integer < 100 or value.integer > 599) return .ok;
    return @enumFromInt(@as(u16, @intCast(value.integer)));
}

/// Bounds a stalled connection the same way the Vercel sandbox transport does.
/// The remote `timeout` field only bounds Firecrawl's own page load.
fn setSocketTimeout(conn: *std.http.Client.Connection) void {
    if (comptime host_target.is_wasm) {
        return;
    } else {
        const sock = conn.stream_writer.stream.socket.handle;
        const timeout = std.posix.timeval{ .sec = socket_timeout_sec, .usec = 0 };
        std.posix.setsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch |err| {
            debug_trace.logf("tool", "web_fetch firecrawl receive timeout setup failed err={s}", .{@errorName(err)});
        };
        std.posix.setsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch |err| {
            debug_trace.logf("tool", "web_fetch firecrawl send timeout setup failed err={s}", .{@errorName(err)});
        };
    }
}

fn postDefault(_: *anyopaque, alloc: Allocator, request: Request, payload: []const u8) anyerror!Response {
    const auth_header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{request.api_key});
    defer alloc.free(auth_header);

    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    var headers: std.http.Client.Request.Headers = .{};
    headers.accept_encoding = .omit;
    headers.user_agent = .{ .override = user_agent };
    headers.authorization = .{ .override = auth_header };
    headers.content_type = .{ .override = "application/json" };

    const uri = try std.Uri.parse(scrape_endpoint);
    var req = try client.request(.POST, uri, .{
        .headers = headers,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });
    defer req.deinit();

    if (req.connection) |conn| setSocketTimeout(conn);
    req.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [send_buffer_len]u8 = undefined;
    var request_writer = try req.sendBodyUnflushed(&send_buffer);
    try request_writer.writer.writeAll(payload);
    try request_writer.end();
    try req.connection.?.flush();

    var response = try req.receiveHead(&.{});
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(alloc);
    var transfer_buffer: [transfer_buffer_len]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    reader.appendRemaining(alloc, &body, .limited(max_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.FirecrawlResponseTooLarge,
        else => |remaining| return response.bodyErr() orelse remaining,
    };
    return .{
        .status = response.head.status,
        .body = try body.toOwnedSlice(alloc),
    };
}

const FakeClient = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    seen_payload: ?[]u8 = null,

    fn client(self: *@This()) Client {
        return .{ .ctx = @ptrCast(self), .post = post };
    }

    fn post(raw_ctx: *anyopaque, alloc: Allocator, _: Request, payload: []const u8) anyerror!Response {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        if (self.seen_payload) |seen| alloc.free(seen);
        self.seen_payload = try alloc.dupe(u8, payload);
        return .{
            .status = self.status,
            .body = try alloc.dupe(u8, self.body),
        };
    }

    fn deinit(self: *@This(), alloc: Allocator) void {
        if (self.seen_payload) |seen| alloc.free(seen);
        self.seen_payload = null;
    }
};

test "firecrawl backend is selected only with an explicit opt-in and a key" {
    try std.testing.expectEqualStrings("fc-key", selectedApiKeyForProbe(.{
        .backend = "firecrawl",
        .api_key = "fc-key",
    }).?);
    try std.testing.expectEqualStrings("fc-key", selectedApiKeyForProbe(.{
        .backend = "Firecrawl",
        .api_key = "fc-key",
    }).?);
    try std.testing.expect(selectedApiKeyForProbe(.{ .api_key = "fc-key" }) == null);
    try std.testing.expect(selectedApiKeyForProbe(.{ .backend = "firecrawl" }) == null);
    try std.testing.expect(selectedApiKeyForProbe(.{ .backend = "firecrawl", .api_key = "" }) == null);
    try std.testing.expect(selectedApiKeyForProbe(.{ .backend = "other", .api_key = "fc-key" }) == null);
}

test "firecrawl scrape request asks for markdown and escapes the target url" {
    const alloc = std.testing.allocator;
    const payload = try buildScrapeRequest(alloc, "https://example.com/a\"b");
    defer alloc.free(payload);

    try std.testing.expectEqualStrings(
        "{\"url\":\"https://example.com/a\\\"b\",\"formats\":[\"markdown\"],\"onlyMainContent\":true,\"timeout\":25000}",
        payload,
    );
}

test "firecrawl scrape returns markdown with the upstream url and status" {
    const alloc = std.testing.allocator;
    var fake = FakeClient{
        .body = "{\"success\":true,\"data\":{\"markdown\":\"# Title\",\"metadata\":{\"sourceURL\":\"https://example.com/final\",\"statusCode\":200}}}",
    };
    defer fake.deinit(alloc);

    var document = try scrape(alloc, .{ .api_key = "fc-key", .url = "https://example.com/start" }, fake.client());
    defer document.deinit(alloc);

    try std.testing.expectEqualStrings("# Title", document.markdown);
    try std.testing.expectEqualStrings("https://example.com/final", document.final_url);
    try std.testing.expectEqualStrings(markdown_mime, document.mime_type);
    try std.testing.expectEqual(std.http.Status.ok, document.status);
    try std.testing.expect(std.mem.find(u8, fake.seen_payload.?, "https://example.com/start") != null);
}

test "firecrawl scrape preserves a non-success upstream status" {
    const alloc = std.testing.allocator;
    var fake = FakeClient{
        .body = "{\"success\":true,\"data\":{\"markdown\":\"missing\",\"metadata\":{\"statusCode\":404}}}",
    };
    defer fake.deinit(alloc);

    var document = try scrape(alloc, .{ .api_key = "fc-key", .url = "https://example.com/gone" }, fake.client());
    defer document.deinit(alloc);

    try std.testing.expectEqual(std.http.Status.not_found, document.status);
    try std.testing.expectEqualStrings("https://example.com/gone", document.final_url);
}

test "firecrawl scrape maps transport and payload failures to named errors" {
    const alloc = std.testing.allocator;
    var unused = FakeClient{};
    defer unused.deinit(alloc);

    try std.testing.expectError(error.FirecrawlApiKeyMissing, scrape(
        alloc,
        .{ .api_key = "", .url = "https://example.com" },
        unused.client(),
    ));

    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, scrape(
        alloc,
        .{ .api_key = "fc-key", .url = "https://example.com", .cancel_flag = &cancelled },
        unused.client(),
    ));

    const cases = [_]struct {
        status: std.http.Status = .ok,
        body: []const u8 = "",
        expected: anyerror,
    }{
        .{ .status = .unauthorized, .expected = error.FirecrawlAuthorizationFailed },
        .{ .status = .payment_required, .expected = error.FirecrawlCreditsExhausted },
        .{ .status = .too_many_requests, .expected = error.FirecrawlRateLimited },
        .{ .status = .internal_server_error, .expected = error.FirecrawlRequestFailed },
        .{ .body = "not json", .expected = error.FirecrawlResponseInvalid },
        .{ .body = "{\"success\":true}", .expected = error.FirecrawlResponseInvalid },
        .{ .body = "{\"data\":{\"metadata\":{}}}", .expected = error.FirecrawlMarkdownMissing },
    };

    for (cases) |case| {
        var fake = FakeClient{ .status = case.status, .body = case.body };
        defer fake.deinit(alloc);
        try std.testing.expectError(case.expected, scrape(
            alloc,
            .{ .api_key = "fc-key", .url = "https://example.com" },
            fake.client(),
        ));
    }
}
