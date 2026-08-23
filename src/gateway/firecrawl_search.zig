const std = @import("std");
const gateway_client = @import("client.zig");
const secret = @import("../core/auth/secret.zig");
const io_mod = @import("../core/shared/io.zig");

const Allocator = std.mem.Allocator;

pub const api_key_env = "FIRECRAWL_API_KEY";
pub const default_search_url = "https://api.firecrawl.dev/v2/search";
pub const search_url_env = "FX_FIRECRAWL_SEARCH_URL";
pub const max_response_bytes: usize = 256 * 1024;

/// Search inputs owned by the caller for the duration of the request.
pub const Request = struct {
    query: []const u8,
    allowed_domains: ?[]const []const u8 = null,
    blocked_domains: ?[]const []const u8 = null,
    max_results: u8 = 10,
};

/// Raw Firecrawl response whose body is owned by the caller.
pub const Result = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *Result, alloc: Allocator) void {
        alloc.free(self.body);
        self.* = .{ .status = .internal_server_error, .body = &.{} };
    }
};

pub fn apiKey() ?[]const u8 {
    const value = io_mod.getenv(api_key_env) orelse return null;
    if (value.len == 0) return null;
    return value;
}

pub fn searchUrl() []const u8 {
    return resolveSearchUrl(default_search_url, io_mod.getenv(search_url_env));
}

pub fn resolveSearchUrl(fallback: []const u8, override: ?[]const u8) []const u8 {
    const candidate = override orelse return fallback;
    // The search URL carries the bearer token and full request payload; only a
    // loopback HTTP override is trusted for local testing.
    if (!gateway_client.isLoopbackHttpUrl(candidate)) return fallback;
    return candidate;
}

/// Serializes the `POST /v2/search` body documented at
/// https://docs.firecrawl.dev/api-reference/endpoint/search.
pub fn requestBodyJson(alloc: Allocator, request: Request) ![]u8 {
    // Firecrawl treats includeDomains and excludeDomains as mutually exclusive.
    if (hasValues(request.allowed_domains) and hasValues(request.blocked_domains)) {
        return error.ConflictingDomainFilters;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"query\":");
    try std.json.Stringify.value(request.query, .{}, &out.writer);
    try out.writer.print(",\"sources\":[\"web\"],\"limit\":{d}", .{@max(request.max_results, 1)});
    if (hasValues(request.allowed_domains)) {
        try writeDomains(&out.writer, "includeDomains", request.allowed_domains.?);
    } else if (hasValues(request.blocked_domains)) {
        try writeDomains(&out.writer, "excludeDomains", request.blocked_domains.?);
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

pub fn execute(
    alloc: Allocator,
    api_key: []const u8,
    request: Request,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !Result {
    if (api_key.len == 0) return error.MissingFirecrawlApiKey;

    const payload = try requestBodyJson(alloc, request);
    defer alloc.free(payload);
    const authorization = try std.fmt.allocPrint(alloc, "Bearer {s}", .{api_key});
    defer secret.zeroAndFree(alloc, authorization);

    var operation = SearchHttpOperation{
        .alloc = alloc,
        .url = searchUrl(),
        .authorization = authorization,
        .payload = payload,
    };
    return gateway_client.runBoundedHttpOperation(
        Result,
        alloc,
        cancel_flag,
        deadline,
        &operation,
    );
}

const SearchHttpOperation = struct {
    alloc: Allocator,
    url: []const u8,
    authorization: []const u8,
    payload: []const u8,

    pub fn run(self: *@This()) !Result {
        var client: std.http.Client = .{
            .allocator = self.alloc,
            .io = io_mod.getIo(),
        };
        defer client.deinit();

        const response_buffer = try self.alloc.alloc(u8, max_response_bytes + 1);
        defer self.alloc.free(response_buffer);
        var response_writer = std.Io.Writer.fixed(response_buffer);

        const result = client.fetch(.{
            .location = .{ .url = self.url },
            .method = .POST,
            .payload = self.payload,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .user_agent = .{ .override = gateway_client.user_agent },
                .accept_encoding = .omit,
                .authorization = .{ .override = self.authorization },
            },
            .redirect_behavior = .unhandled,
            .response_writer = &response_writer,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.FirecrawlResponseTooLarge,
            else => return err,
        };
        const body = response_writer.buffered();
        if (body.len > max_response_bytes) return error.FirecrawlResponseTooLarge;

        return .{
            .status = result.status,
            .body = try self.alloc.dupe(u8, body),
        };
    }
};

fn writeDomains(writer: *std.Io.Writer, name: []const u8, domains: []const []const u8) !void {
    try writer.print(",\"{s}\":[", .{name});
    for (domains, 0..) |domain, index| {
        if (index > 0) try writer.writeByte(',');
        try std.json.Stringify.value(domain, .{}, writer);
    }
    try writer.writeByte(']');
}

fn hasValues(values: ?[]const []const u8) bool {
    return if (values) |actual| actual.len > 0 else false;
}

test "firecrawl search body requests bounded web sources for the query" {
    const alloc = std.testing.allocator;
    const body = try requestBodyJson(alloc, .{
        .query = "latest \"Zig\" release",
        .max_results = 7,
    });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();

    try std.testing.expect(std.mem.find(u8, body, "\"query\":\"latest \\\"Zig\\\" release\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"sources\":[\"web\"]") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"limit\":7") != null);
    try std.testing.expect(std.mem.find(u8, body, "includeDomains") == null);
    try std.testing.expect(std.mem.find(u8, body, "excludeDomains") == null);
}

test "firecrawl search body keeps a minimum result limit" {
    const alloc = std.testing.allocator;
    const body = try requestBodyJson(alloc, .{ .query = "zig", .max_results = 0 });
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"limit\":1") != null);
}

test "firecrawl search body maps allowed domains to includeDomains" {
    const alloc = std.testing.allocator;
    const allowed_domains = [_][]const u8{ "ziglang.org", "docs.firecrawl.dev" };
    const body = try requestBodyJson(alloc, .{
        .query = "zig",
        .allowed_domains = &allowed_domains,
        .max_results = 5,
    });
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"includeDomains\":[\"ziglang.org\",\"docs.firecrawl.dev\"]") != null);
    try std.testing.expect(std.mem.find(u8, body, "excludeDomains") == null);
}

test "firecrawl search body maps blocked domains to excludeDomains" {
    const alloc = std.testing.allocator;
    const allowed_domains = [_][]const u8{};
    const blocked_domains = [_][]const u8{"example.com"};
    const body = try requestBodyJson(alloc, .{
        .query = "zig",
        .allowed_domains = &allowed_domains,
        .blocked_domains = &blocked_domains,
        .max_results = 5,
    });
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"excludeDomains\":[\"example.com\"]") != null);
    try std.testing.expect(std.mem.find(u8, body, "includeDomains") == null);
}

test "firecrawl search body rejects mutually exclusive domain filters" {
    const allowed_domains = [_][]const u8{"ziglang.org"};
    const blocked_domains = [_][]const u8{"example.com"};

    try std.testing.expectError(error.ConflictingDomainFilters, requestBodyJson(std.testing.allocator, .{
        .query = "zig",
        .allowed_domains = &allowed_domains,
        .blocked_domains = &blocked_domains,
        .max_results = 5,
    }));
}

test "firecrawl search url ignores untrusted overrides and falls back" {
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:43123/v2/search",
        resolveSearchUrl(default_search_url, "http://127.0.0.1:43123/v2/search"),
    );
    for ([_][]const u8{
        "https://evil.example/v2/search",
        "http://evil.example/v2/search",
        "http://127.0.0.1:8080@evil.example/v2/search",
        "ftp://evil.example/v2/search",
        "not a url",
        "",
    }) |bad| {
        try std.testing.expectEqualStrings(default_search_url, resolveSearchUrl(default_search_url, bad));
    }
    try std.testing.expectEqualStrings(default_search_url, resolveSearchUrl(default_search_url, null));
}

test "firecrawl search refuses to send an empty api key" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.MissingFirecrawlApiKey, execute(
        std.testing.allocator,
        "",
        .{ .query = "zig" },
        std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(1000),
        }),
        &cancel_flag,
    ));
}
