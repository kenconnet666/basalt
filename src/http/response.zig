//! 处理函数的返回值、错误 → HTTP 响应。JSON 按类型写（typed.zig，和 zig-world 同一套强类型规则）；
//! 错误体是 RFC 9457 的 problem+json（用户 2026-12-03 定）。
//!
//! | 返回值 | 响应 |
//! |---|---|
//! | 普通值 | 200，JSON |
//! | `[]const u8` | 200，纯文本 |
//! | `Created(T)` | 201，JSON，可带 Location |
//! | `void`、`NoContent` | 204 |
//! | `Response` | 原样 |
//! | 有 `pub fn respond(self, arena) !Response` 的类型 | 它自己写（文件、重定向……） |

const std = @import("std");
const typed = @import("../typed.zig");

pub const Response = struct {
    status: std.http.Status = .ok,
    /// 空的时候不写 content-type（204）
    content_type: []const u8 = "application/json",
    body: []const u8 = "",
    /// 其它响应头；名字和值里不能有换行（服务器发送前检查，有就回 500）
    headers: []const std.http.Header = &.{},
};

/// 201：刚建好的东西，location 是它的地址
pub fn Created(comptime T: type) type {
    return struct {
        value: T,
        location: ?[]const u8 = null,
        pub const http_created = true;
    };
}

/// 204
pub const NoContent = struct {};

/// 处理函数的返回值 → 响应
pub fn from(arena: std.mem.Allocator, result: anytype) !Response {
    const T = @TypeOf(result);
    if (T == Response) return result;
    if (T == void or T == NoContent) return .{ .status = .no_content, .content_type = "" };
    if (T == []const u8 or T == []u8) return .{ .content_type = "text/plain; charset=utf-8", .body = result };
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "respond")) return result.respond(arena);
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "http_created")) {
        var res = try json(arena, .created, result.value);
        if (result.location) |l| res.headers = try arena.dupe(std.http.Header, &.{.{ .name = "location", .value = l }});
        return res;
    }
    return json(arena, .ok, result);
}

/// 一个值按类型写成 JSON（字段名照 Zig 的原样）
pub fn json(arena: std.mem.Allocator, status: std.http.Status, value: anytype) !Response {
    var out: std.Io.Writer.Allocating = .init(arena);
    typed.encode(&out.writer, value, .{ .indent = 0 }) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.NonFiniteFloat => return error.NonFiniteFloat,
    };
    return .{ .status = status, .body = out.written() };
}

/// RFC 9457 的错误体：`{ "type": "about:blank", "title": "Bad Request", "status": 400, "detail": "…" }`（没有 detail 时不写）
pub fn problem(arena: std.mem.Allocator, status: std.http.Status, detail: ?[]const u8) Response {
    const Problem = struct { type: []const u8, title: []const u8, status: u16, detail: ?[]const u8 = null };
    const body: Problem = .{ .type = "about:blank", .title = status.phrase() orelse "Error", .status = @intFromEnum(status), .detail = detail };
    var out: std.Io.Writer.Allocating = .init(arena);
    typed.encode(&out.writer, body, .{ .indent = 0, .skip_defaults = true }) catch return .{ .status = status, .content_type = "" };
    return .{ .status = status, .content_type = "application/problem+json", .body = out.written() };
}

/// 错误名 → 状态码（应用可以在 App 上声明 `pub fn errorStatus(err: anyerror) ?std.http.Status` 补充或覆盖）。
/// 其余的是 500：响应里不带错误名，由 App.onError（没有就记日志）处理
pub fn errorStatus(err: anyerror) std.http.Status {
    const table = [_]struct { []const u8, std.http.Status }{
        .{ "NotFound", .not_found },
        .{ "InvalidRequest", .bad_request },
        .{ "BadRequest", .bad_request },
        .{ "Unauthorized", .unauthorized },
        .{ "Forbidden", .forbidden },
        .{ "VersionConflict", .conflict },
        .{ "Conflict", .conflict },
        // PG 的唯一约束 / 外键冲突（postgres.ServerError）：和库里已有的数据冲突
        .{ "UniqueViolation", .conflict },
        .{ "ForeignKeyViolation", .conflict },
        .{ "PayloadTooLarge", .payload_too_large },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], @errorName(err))) return e[1];
    return .internal_server_error;
}

/// 响应头里不能有换行（响应头注入），名字不能空、不能有冒号
pub fn validHeader(h: std.http.Header) bool {
    if (h.name.len == 0 or std.mem.findAny(u8, h.name, ":\r\n") != null) return false;
    return std.mem.findAny(u8, h.value, "\r\n") == null;
}

test "响应：返回值的几种写法、problem+json、响应头检查" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const User = struct { id: i64, name: []const u8, age: ?i32 };
    var res = try from(arena, User{ .id = 1, .name = "ann", .age = null });
    try std.testing.expectEqualStrings("{\"id\":1,\"name\":\"ann\",\"age\":null}", res.body);
    res = try from(arena, Created(User){ .value = .{ .id = 2, .name = "bob", .age = 3 }, .location = "/users/2" });
    try std.testing.expectEqual(std.http.Status.created, res.status);
    try std.testing.expectEqualStrings("/users/2", res.headers[0].value);
    try std.testing.expectEqual(std.http.Status.no_content, (try from(arena, {})).status);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", (try from(arena, @as([]const u8, "hi"))).content_type);

    res = problem(arena, .bad_request, "cannot sort by 'x'");
    try std.testing.expectEqualStrings("application/problem+json", res.content_type);
    try std.testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Bad Request\",\"status\":400,\"detail\":\"cannot sort by 'x'\"}", res.body);
    try std.testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Not Found\",\"status\":404}", problem(arena, .not_found, null).body);
    try std.testing.expectEqual(std.http.Status.conflict, errorStatus(error.VersionConflict));
    try std.testing.expectEqual(std.http.Status.conflict, errorStatus(error.UniqueViolation));
    try std.testing.expectEqual(std.http.Status.internal_server_error, errorStatus(error.Boom));
    try std.testing.expect(!validHeader(.{ .name = "x", .value = "a\r\nset-cookie: y" }));
}
