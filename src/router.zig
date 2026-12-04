//! 服务端实验：编译期路由表 + 按处理函数的签名注入参数（同 axum 的提取器、tokamak 的注入），返回值转 JSON。
//!
//!     const Api = Router(Ctx, .{
//!         .{ "GET /users/{id}", getUser },           // fn getUser(ctx: *Ctx, id: i64) !User
//!         .{ "GET /users", listUsers },              // fn listUsers(ctx: *Ctx, q: Query(struct { min_age: ?i32 = null })) ![]const User
//!         .{ "POST /users", createUser },            // fn createUser(ctx: *Ctx, body: Json(NewUser)) !Created(User)
//!     });
//!
//! 路径里的 `{x}` 按顺序对应处理函数里「不是 *Ctx、Json、Query」的参数（0.17 的 @typeInfo 拿不到参数名），
//! 个数对不上、类型不支持都是编译错误。路由按顺序逐条比较（几十条够用；多了再在编译期建前缀树）。

const std = @import("std");

/// 请求体按 JSON 解析成 T。
pub fn Json(comptime T: type) type {
    return struct {
        value: T,
        pub const json_body = true;
    };
}

/// 查询串按字段解析成 T（没给的字段取默认值）。实验里没做百分号解码。
pub fn Query(comptime T: type) type {
    return struct {
        value: T,
        pub const query_string = true;
    };
}

pub fn Created(comptime T: type) type {
    return struct {
        value: T,
        pub const status: std.http.Status = .created;
    };
}

pub const Response = struct {
    status: std.http.Status = .ok,
    content_type: []const u8 = "application/json",
    body: []const u8 = "",
};

const Seg = union(enum) { lit: []const u8, param };
const Pattern = struct { method: std.http.Method, segs: []const Seg };

fn parsePattern(comptime pattern: []const u8) Pattern {
    const sp = std.mem.findScalar(u8, pattern, ' ') orelse @compileError("route '" ++ pattern ++ "' must look like 'GET /path'");
    const method = std.meta.stringToEnum(std.http.Method, pattern[0..sp]) orelse @compileError("unknown HTTP method in '" ++ pattern ++ "'");
    var segs: []const Seg = &.{};
    var it = std.mem.tokenizeScalar(u8, pattern[sp + 1 ..], '/');
    while (it.next()) |s| segs = segs ++ &[_]Seg{if (s[0] == '{') .param else .{ .lit = s }};
    return .{ .method = method, .segs = segs };
}

fn match(comptime segs: []const Seg, parts: []const []const u8) bool {
    if (parts.len != segs.len) return false;
    inline for (segs, 0..) |s, i| switch (s) {
        .lit => |l| if (!std.mem.eql(u8, l, parts[i])) return false,
        .param => {},
    };
    return true;
}

pub fn Router(comptime Context: type, comptime routes: anytype) type {
    const n = @typeInfo(@TypeOf(routes)).@"struct".field_names.len;
    return struct {
        pub fn handle(ctx: *Context, method: std.http.Method, target: []const u8, body: []const u8) Response {
            const q = std.mem.findScalar(u8, target, '?') orelse target.len;
            const query = if (q < target.len) target[q + 1 ..] else "";
            var parts: [16][]const u8 = undefined;
            var count: usize = 0;
            var it = std.mem.tokenizeScalar(u8, target[0..q], '/');
            while (it.next()) |s| {
                if (count == parts.len) return text(.not_found, "not found");
                parts[count] = s;
                count += 1;
            }
            inline for (0..n) |i| {
                const pat = comptime parsePattern(routes[i][0]);
                if (method == pat.method and match(pat.segs, parts[0..count])) {
                    return call(routes[i][1], ctx, pat.segs, parts[0..count], query, body);
                }
            }
            return text(.not_found, "not found");
        }
    };
}

fn text(status: std.http.Status, body: []const u8) Response {
    return .{ .status = status, .content_type = "text/plain", .body = body };
}

fn call(comptime f: anytype, ctx: anytype, comptime segs: []const Seg, parts: []const []const u8, query: []const u8, body: []const u8) Response {
    const params = @typeInfo(@TypeOf(f)).@"fn".param_types;
    const param_at = comptime blk: {
        var at: []const usize = &.{};
        for (segs, 0..) |s, i| if (s == .param) {
            at = at ++ &[_]usize{i};
        };
        break :blk at;
    };
    var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    comptime var next_param = 0;
    inline for (params, 0..) |P_opt, i| {
        const P = P_opt orelse @compileError("handler parameters must have concrete types");
        if (P == @TypeOf(ctx)) {
            args[i] = ctx;
        } else if (@typeInfo(P) == .@"struct" and @hasDecl(P, "json_body")) {
            const v = std.json.parseFromSliceLeaky(@FieldType(P, "value"), ctx.arena, body, .{}) catch return text(.bad_request, "invalid JSON body");
            args[i] = .{ .value = v };
        } else if (@typeInfo(P) == .@"struct" and @hasDecl(P, "query_string")) {
            args[i] = .{ .value = parseQuery(@FieldType(P, "value"), query) catch return text(.bad_request, "invalid query string") };
        } else if (@typeInfo(P) == .@"struct" and @hasDecl(P, "fromQuery")) {
            // 类型自己解析查询串（如 ORM 的 TableRequest），不对时的原因回 400
            var problem: []const u8 = "invalid query string";
            args[i] = P.fromQuery(ctx.arena, query, &problem) catch return text(.bad_request, problem);
        } else {
            if (next_param >= param_at.len) @compileError("handler has more path parameters than its route");
            args[i] = parseValue(P, parts[param_at[next_param]]) catch return text(.bad_request, "invalid path parameter");
            next_param += 1;
        }
    }
    if (next_param != param_at.len) @compileError("route has path parameters the handler does not take");
    const result = @call(.auto, f, args) catch |err| {
        if (std.mem.eql(u8, @errorName(err), "NotFound")) return text(.not_found, "not found");
        if (std.mem.eql(u8, @errorName(err), "InvalidRequest")) return text(.bad_request, "invalid request");
        return text(.internal_server_error, @errorName(err));
    };
    return respond(ctx.arena, result);
}

fn respond(arena: std.mem.Allocator, result: anytype) Response {
    const T = @TypeOf(result);
    if (T == []const u8) return text(.ok, result);
    const status: std.http.Status, const v = if (@typeInfo(T) == .@"struct" and @hasDecl(T, "status")) .{ T.status, result.value } else .{ .ok, result };
    const json = std.json.Stringify.valueAlloc(arena, v, .{}) catch @panic("OOM");
    return .{ .status = status, .body = json };
}

fn parseValue(comptime T: type, s: []const u8) !T {
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, s, 10),
        .optional => |o| try parseValue(o.child, s),
        .bool => if (std.mem.eql(u8, s, "true")) true else if (std.mem.eql(u8, s, "false")) false else error.InvalidValue,
        else => if (T == []const u8) s else @compileError("unsupported parameter type " ++ @typeName(T)),
    };
}

fn parseQuery(comptime T: type, query: []const u8) !T {
    var out: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        var found: ?[]const u8 = null;
        var it = std.mem.tokenizeScalar(u8, query, '&');
        while (it.next()) |kv| {
            const eq = std.mem.findScalar(u8, kv, '=') orelse kv.len;
            if (std.mem.eql(u8, kv[0..eq], name)) found = if (eq < kv.len) kv[eq + 1 ..] else "";
        }
        @field(out, name) = if (found) |s| try parseValue(F, s) else attrs.defaultValue(F) orelse return error.MissingField;
    }
    return out;
}

// ───────── 测试 ─────────

const User = struct { id: i64, name: []const u8, age: ?i32 };
const NewUser = struct { name: []const u8, age: ?i32 = null };

const Ctx = struct {
    arena: std.mem.Allocator,
    users: std.ArrayList(User),
};

fn getUser(ctx: *Ctx, id: i64) !User {
    for (ctx.users.items) |u| if (u.id == id) return u;
    return error.NotFound;
}

fn listUsers(ctx: *Ctx, q: Query(struct { min_age: ?i32 = null })) ![]const User {
    const min = q.value.min_age orelse return ctx.users.items;
    var out: std.ArrayList(User) = .empty;
    for (ctx.users.items) |u| if ((u.age orelse 0) >= min) try out.append(ctx.arena, u);
    return out.items;
}

fn createUser(ctx: *Ctx, body: Json(NewUser)) !Created(User) {
    const u: User = .{ .id = @intCast(ctx.users.items.len + 1), .name = body.value.name, .age = body.value.age };
    try ctx.users.append(ctx.arena, u);
    return .{ .value = u };
}

/// 列表页的表格请求：参数类型自己解析查询串（fromQuery）
fn listTable(ctx: *Ctx, req: @import("orm/dynamic.zig").TableRequest) ![]const u8 {
    return ctx.arena.print("page {d} size {d} sort {s}", .{ req.page, req.page_size, req.sort });
}

const Api = Router(Ctx, .{
    .{ "GET /users/{id}", getUser },
    .{ "GET /users", listUsers },
    .{ "POST /users", createUser },
    .{ "GET /table", listTable },
});

fn testCtx(arena: std.mem.Allocator) !Ctx {
    var ctx: Ctx = .{ .arena = arena, .users = .empty };
    try ctx.users.appendSlice(arena, &.{ .{ .id = 1, .name = "ann", .age = 30 }, .{ .id = 2, .name = "bob", .age = null } });
    return ctx;
}

test "路由：路径参数、查询串、JSON 请求体、错误映射" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var ctx = try testCtx(arena_state.allocator());

    var r = Api.handle(&ctx, .GET, "/users/2", "");
    try std.testing.expectEqual(std.http.Status.ok, r.status);
    try std.testing.expectEqualStrings("{\"id\":2,\"name\":\"bob\",\"age\":null}", r.body);

    r = Api.handle(&ctx, .GET, "/users?min_age=18", "");
    try std.testing.expectEqualStrings("[{\"id\":1,\"name\":\"ann\",\"age\":30}]", r.body);

    r = Api.handle(&ctx, .POST, "/users", "{\"name\":\"cat\"}");
    try std.testing.expectEqual(std.http.Status.created, r.status);
    try std.testing.expectEqualStrings("{\"id\":3,\"name\":\"cat\",\"age\":null}", r.body);

    try std.testing.expectEqual(std.http.Status.not_found, Api.handle(&ctx, .GET, "/users/9", "").status);
    try std.testing.expectEqual(std.http.Status.bad_request, Api.handle(&ctx, .GET, "/users/abc", "").status);
    try std.testing.expectEqual(std.http.Status.bad_request, Api.handle(&ctx, .POST, "/users", "{").status);
    try std.testing.expectEqual(std.http.Status.not_found, Api.handle(&ctx, .DELETE, "/users/1", "").status);

    r = Api.handle(&ctx, .GET, "/table?page=3&pageSize=50&sort=-name%2Cid", "");
    try std.testing.expectEqualStrings("page 3 size 50 sort -name,id", r.body);
    r = Api.handle(&ctx, .GET, "/table?pageSize=5000", "");
    try std.testing.expectEqual(std.http.Status.bad_request, r.status);
    try std.testing.expectEqualStrings("pageSize must not exceed 2000, got 5000", r.body);
}

fn serveOne(io: std.Io, server: *std.Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var w = stream.writer(io, &wbuf);
    var http = std.http.Server.init(&r.interface, &w.interface);
    var req = try http.receiveHead();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var ctx = try testCtx(arena_state.allocator());
    const res = Api.handle(&ctx, req.head.method, req.head.target, "");
    try req.respond(res.body, .{
        .status = res.status,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = res.content_type }},
    });
    try w.interface.flush();
}

test "路由：std.http.Server + std.Io.Threaded 在本机回环地址上收发一次" {
    const io = std.testing.io;
    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var serving = try io.concurrent(serveOne, .{ io, &server });

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll("GET /users/1 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    const resp = try r.interface.allocRemaining(std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(resp);
    try serving.await(io);

    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\n{\"id\":1,\"name\":\"ann\",\"age\":30}"));
}
