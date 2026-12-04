//! 路由：编译期的路由表、分组和中间件，按处理函数的签名注入参数（用户 2026-12-03 定，见 docs/dsl.md 第 8 节）。
//!
//!     const Api = http.Router(App, Ctx, .{
//!         .{ "GET /health", health },
//!         .{ "/api", .{ logRequest, requireTenant }, .{                // 分组：前缀、中间件、路由
//!             .{ "GET /notes", listNotes },                          // fn (ctx: *Ctx, req: chain.TableRequest) !chain.Page(Note)
//!             .{ "GET /notes/{id}", getNote },                       // fn (ctx: *Ctx, id: i64) !Note
//!             .{ "POST /notes", createNote },                        // fn (ctx: *Ctx, body: http.Json(NewNote)) !http.Created(Note)
//!         } },
//!     });
//!
//! - App：全局的状态（连接池、配置）。可选声明 `pub fn errorStatus(err: anyerror) ?std.http.Status`（错误名 → 状态码的补充）、
//!   `pub fn onError(app: *App, req: *Request, err: anyerror) void`（500 的错误，默认记日志）。
//! - Ctx：每个请求一份，`pub fn init(app: *App, req: *Request) !Ctx` 造出来（鉴权、取租户、`app.db.with(…)`），
//!   有 `deinit` 就在响应后调。不需要时写 void。
//! - 处理函数的参数按类型注入：`*App`、`*Ctx`、`*Request`、`Path(T)`（按名字）、`Query(T)`、`Json(T)`、
//!   有 `fromRequest(req: *Request) !T` 或 `fromQuery(arena, query, *problem) !T` 的类型（如 chain.TableRequest）；
//!   其余标量参数按顺序对应路径里的 `{x}`（0.17 的 @typeInfo 拿不到参数名）。类型不认识、个数对不上都是编译错误。
//! - 中间件：`fn (ctx: *Ctx, req: *Request, next: anytype) !Response`，`try next.run()` 往下走，也可以直接返回；
//!   编译期展开成直接调用。处理函数的错误在到达中间件之前已经变成错误响应（日志中间件看得到状态码）。
//! - 请求不对（参数解析不了、JSON 不合类型、table 的键不认识）是 400，原因是 problem+json 的 detail。

const std = @import("std");
const server = @import("server.zig");
const response = @import("response.zig");
const typed = @import("../typed.zig");
const jsonc = @import("../jsonc.zig");
const dynamic = @import("../orm/dynamic.zig");

const Request = server.Request;
const Response = response.Response;
const log = std.log.scoped(.http);

/// 路径参数，按名字：`Path(struct { id: i64 })` 对应路由里的 `{id}`（名字在编译期对上）
pub fn Path(comptime T: type) type {
    return struct {
        value: T,
        pub const http_path = true;
    };
}

/// 查询串按字段解析成 T（百分号解码；没给的字段取默认值，没有默认值是 400）
pub fn Query(comptime T: type) type {
    return struct {
        value: T,
        pub const http_query = true;
    };
}

/// 请求体按类型严格解码（typed.zig：不认识的键、缺的键、类型不对都是 400，原因带路径和行列号）
pub fn Json(comptime T: type) type {
    return struct {
        value: T,
        pub const http_json = true;
    };
}

const Seg = union(enum) { lit: []const u8, param: []const u8 };
const max_segments = 32;

fn parsePath(comptime path: []const u8) []const Seg {
    var segs: []const Seg = &.{};
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |s| segs = segs ++ &[_]Seg{if (s[0] == '{' and s[s.len - 1] == '}') .{ .param = s[1 .. s.len - 1] } else .{ .lit = s }};
    return segs;
}

fn parseMethod(comptime route: []const u8) struct { std.http.Method, []const Seg } {
    @setEvalBranchQuota(20_000); // stringToEnum 在编译期建表（排序）
    const sp = std.mem.findScalar(u8, route, ' ') orelse @compileError("route '" ++ route ++ "' must look like 'GET /path'");
    const method = std.meta.stringToEnum(std.http.Method, route[0..sp]) orelse @compileError("unknown HTTP method in '" ++ route ++ "'");
    return .{ method, parsePath(route[sp + 1 ..]) };
}

fn match(comptime pattern: []const Seg, segs: []const []const u8) bool {
    if (segs.len != pattern.len) return false;
    inline for (pattern, 0..) |p, i| switch (p) {
        .lit => |l| if (!std.mem.eql(u8, l, segs[i])) return false,
        .param => {},
    };
    return true;
}

fn tupleLen(comptime T: type) usize {
    return @typeInfo(T).@"struct".field_names.len;
}

pub fn Router(comptime App: type, comptime Ctx: type, comptime routes: anytype) type {
    return struct {
        /// 交给 http.serve 的处理器
        pub fn handler(app: *App) server.Handler {
            return .{ .ptr = app, .call = erased };
        }

        fn erased(ptr: *anyopaque, req: *Request) Response {
            return handle(@ptrCast(@alignCast(ptr)), req);
        }

        /// 处理一个请求（也可以不经网络直接调，测试用）
        pub fn handle(app: *App, req: *Request) Response {
            var segs: [max_segments][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.tokenizeScalar(u8, req.path, '/');
            while (it.next()) |s| {
                if (n == segs.len) return response.problem(req.arena, .not_found, null);
                segs[n] = s;
                n += 1;
            }
            var path_matched = false;
            if (dispatch(routes, &.{}, .{}, app, req, segs[0..n], &path_matched)) |res| return res;
            return response.problem(req.arena, if (path_matched) .method_not_allowed else .not_found, null);
        }

        /// 按顺序找路由；分组把前缀和中间件传下去（都在编译期展开）
        fn dispatch(comptime entries: anytype, comptime prefix: []const Seg, comptime mws: anytype, app: *App, req: *Request, segs: []const []const u8, path_matched: *bool) ?Response {
            inline for (entries) |entry| {
                switch (comptime tupleLen(@TypeOf(entry))) {
                    3 => if (dispatch(entry[2], prefix ++ comptime parsePath(entry[0]), mws ++ entry[1], app, req, segs, path_matched)) |res| return res,
                    2 => {
                        const method, const own = comptime parseMethod(entry[0]);
                        const pattern = comptime prefix ++ own;
                        if (match(pattern, segs)) {
                            path_matched.* = true;
                            if (req.method == method) return run(entry[1], pattern, mws, app, req, segs);
                        }
                    },
                    else => @compileError("route entries are .{ \"GET /path\", handler } or groups .{ \"/prefix\", .{ middleware... }, .{ routes... } }"),
                }
            }
            return null;
        }

        fn run(comptime f: anytype, comptime pattern: []const Seg, comptime mws: anytype, app: *App, req: *Request, segs: []const []const u8) Response {
            // 只在用得到的路由上造 Ctx（处理函数收 *Ctx，或有中间件）：公开的路由不受 Ctx.init 的鉴权影响
            const needs_ctx = comptime Ctx != void and (tupleLen(@TypeOf(mws)) > 0 or takesCtx(f));
            var ctx: Ctx = undefined;
            if (needs_ctx) ctx = Ctx.init(app, req) catch |err| return errorResponse(app, req, err);
            defer if (needs_ctx and @hasDecl(Ctx, "deinit")) ctx.deinit();
            const first: Chain(f, pattern, mws, 0) = .{ .app = app, .ctx = &ctx, .req = req, .segs = segs };
            return first.run() catch |err| errorResponse(app, req, err);
        }

        /// 中间件链：第 i 个中间件拿到的 next 是从第 i + 1 个起的链，最后是处理函数
        fn Chain(comptime f: anytype, comptime pattern: []const Seg, comptime mws: anytype, comptime i: usize) type {
            return struct {
                app: *App,
                ctx: *Ctx,
                req: *Request,
                segs: []const []const u8,

                pub fn run(self: @This()) anyerror!Response {
                    if (comptime i == tupleLen(@TypeOf(mws))) {
                        return callHandler(f, pattern, self.app, self.ctx, self.req, self.segs);
                    } else {
                        const next: Chain(f, pattern, mws, i + 1) = .{ .app = self.app, .ctx = self.ctx, .req = self.req, .segs = self.segs };
                        return mws[i](self.ctx, self.req, next);
                    }
                }
            };
        }

        /// 注入参数、调处理函数、返回值转响应；这里的错误都变成错误响应（中间件拿到的是响应）
        fn callHandler(comptime f: anytype, comptime pattern: []const Seg, app: *App, ctx: *Ctx, req: *Request, segs: []const []const u8) Response {
            const args = extract(f, pattern, app, ctx, req, segs) catch |err| return errorResponse(app, req, err);
            const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
            const result = if (@typeInfo(R) == .error_union)
                @call(.auto, f, args) catch |err| return errorResponse(app, req, err)
            else
                @call(.auto, f, args);
            return response.from(req.arena, result) catch |err| errorResponse(app, req, err);
        }

        fn extract(comptime f: anytype, comptime pattern: []const Seg, app: *App, ctx: *Ctx, req: *Request, segs: []const []const u8) !std.meta.ArgsTuple(@TypeOf(f)) {
            const params = @typeInfo(@TypeOf(f)).@"fn".param_types;
            const positions = comptime paramPositions(pattern);
            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
            comptime var next = 0;
            comptime var named = false;
            inline for (params, 0..) |P_opt, i| {
                const P = P_opt orelse @compileError("handler parameters must have concrete types");
                if (P == *App) {
                    args[i] = app;
                } else if (Ctx != void and P == *Ctx) {
                    args[i] = ctx;
                } else if (P == *Request) {
                    args[i] = req;
                } else if (comptime isMarked(P, "http_path")) {
                    args[i] = .{ .value = try pathStruct(@FieldType(P, "value"), pattern, req, segs) };
                    named = true;
                } else if (comptime isMarked(P, "http_query")) {
                    args[i] = .{ .value = try queryStruct(@FieldType(P, "value"), req) };
                } else if (comptime isMarked(P, "http_json")) {
                    args[i] = .{ .value = try jsonBody(@FieldType(P, "value"), req) };
                } else if (comptime isMarked(P, "fromRequest")) {
                    args[i] = try P.fromRequest(req);
                } else if (comptime isMarked(P, "fromQuery")) {
                    var problem: []const u8 = "invalid query string";
                    args[i] = P.fromQuery(req.arena, req.query, &problem) catch |err| return bad(req, err, problem);
                } else {
                    if (next >= positions.len) @compileError("handler parameter of type " ++ @typeName(P) ++ " is not injectable and the route has no more {params}");
                    args[i] = try scalar(P, pattern[positions[next]].param, try decodeSeg(req, segs[positions[next]]), req);
                    next += 1;
                }
            }
            if (!named and next != positions.len) @compileError("the route has path parameters the handler does not take");
            return args;
        }

        fn takesCtx(comptime f: anytype) bool {
            for (@typeInfo(@TypeOf(f)).@"fn".param_types) |P| if (P == *Ctx) return true;
            return false;
        }

        fn errorResponse(app: *App, req: *Request, err: anyerror) Response {
            const status = (if (@hasDecl(App, "errorStatus")) App.errorStatus(err) else null) orelse response.errorStatus(err);
            if (status == .internal_server_error) {
                if (@hasDecl(App, "onError")) app.onError(req, err) else log.err("{t} {s}: {t}", .{ req.method, req.path, err });
                return response.problem(req.arena, status, null);
            }
            const detail = if (req.diag.len > 0) req.arena.print("{f}", .{req.diag}) catch null else null;
            return response.problem(req.arena, status, detail);
        }
    };
}

fn isMarked(comptime P: type, comptime decl: []const u8) bool {
    return @typeInfo(P) == .@"struct" and @hasDecl(P, decl);
}

/// 路径里参数段的下标
fn paramPositions(comptime pattern: []const Seg) []const usize {
    var out: []const usize = &.{};
    for (pattern, 0..) |s, i| if (s == .param) {
        out = out ++ &[_]usize{i};
    };
    return out;
}

/// 请求不对：原因写进 req.diag（成为 400 的 detail）
fn bad(req: *Request, err: anyerror, problem: []const u8) anyerror {
    if (err == error.OutOfMemory) return err;
    req.diag = .{};
    req.diag.pieces[0] = problem;
    req.diag.len = 1;
    return error.BadRequest;
}

fn decodeSeg(req: *Request, s: []const u8) ![]const u8 {
    return dynamic.percentDecode(req.arena, s, false) catch |err| bad(req, err, "bad percent-encoding in the path");
}

fn pathStruct(comptime T: type, comptime pattern: []const Seg, req: *Request, segs: []const []const u8) !T {
    var out: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, F| {
        const at = comptime for (pattern, 0..) |s, i| {
            if (s == .param and std.mem.eql(u8, s.param, name)) break i;
        } else @compileError("Path field '" ++ name ++ "' is not a {param} of the route");
        @field(out, name) = try scalar(F, name, try decodeSeg(req, segs[at]), req);
    }
    inline for (pattern) |s| if (s == .param and !@hasField(T, s.param)) @compileError("route parameter {" ++ s.param ++ "} is not a field of " ++ @typeName(T));
    return out;
}

fn queryStruct(comptime T: type, req: *Request) !T {
    var out: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        var found: ?[]const u8 = null;
        var it = std.mem.tokenizeScalar(u8, req.query, '&');
        while (it.next()) |kv| {
            const eq = std.mem.findScalar(u8, kv, '=') orelse kv.len;
            const key = dynamic.percentDecode(req.arena, kv[0..eq], true) catch |err| return bad(req, err, "bad percent-encoding in the query string");
            if (std.mem.eql(u8, key, name)) found = dynamic.percentDecode(req.arena, if (eq < kv.len) kv[eq + 1 ..] else "", true) catch |err| return bad(req, err, "bad percent-encoding in the query string");
        }
        const default = comptime attrs.defaultValue(F);
        @field(out, name) = if (found) |s| try scalar(F, name, s, req) else default orelse
            return bad(req, error.Missing, "missing query parameter '" ++ name ++ "'");
    }
    return out;
}

fn jsonBody(comptime T: type, req: *Request) !T {
    var diag: jsonc.Diagnostic = .{};
    return typed.parseAs(T, req.arena, req.body, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        const msg = req.arena.print("request body: {s} (line {d}, column {d})", .{ diag.message(), diag.line, diag.column }) catch return error.OutOfMemory;
        return bad(req, err, msg);
    };
}

/// 一个参数的文字按类型解析：整数、小数、布尔（true / false）、枚举（成员名）、文字、可空
fn scalar(comptime T: type, comptime name: []const u8, s: []const u8, req: *Request) !T {
    return switch (@typeInfo(T)) {
        .optional => |o| try scalar(o.child, name, s, req),
        .int => std.fmt.parseInt(T, s, 10) catch |err| bad(req, err, "'" ++ name ++ "' expects an integer"),
        .float => std.fmt.parseFloat(T, s) catch |err| bad(req, err, "'" ++ name ++ "' expects a number"),
        .bool => if (std.mem.eql(u8, s, "true")) true else if (std.mem.eql(u8, s, "false")) false else bad(req, error.Bool, "'" ++ name ++ "' expects true or false"),
        .@"enum" => std.meta.stringToEnum(T, s) orelse bad(req, error.Enum, "'" ++ name ++ "' expects one of the allowed values"),
        else => if (T == []const u8) s else @compileError("unsupported parameter type " ++ @typeName(T) ++ " for '" ++ name ++ "'"),
    };
}

// ───────── 测试 ─────────

const TestUser = struct { id: i64, name: []const u8, age: ?i32 = null };

const TestApp = struct {
    users: std.ArrayList(TestUser),
    gpa: std.mem.Allocator,
    errors: u32 = 0,

    pub fn errorStatus(err: anyerror) ?std.http.Status {
        return if (err == error.Teapot) .teapot else null;
    }

    /// 500 的错误记下来（测试里 err 级日志算失败）
    pub fn onError(app: *TestApp, _: *Request, _: anyerror) void {
        app.errors += 1;
    }
};

/// 每个请求一份：从请求头取当前用户
const TestCtx = struct {
    app: *TestApp,
    user: ?[]const u8,

    pub fn init(app: *TestApp, req: *Request) !TestCtx {
        if (req.header("x-deny") != null) return error.Forbidden;
        return .{ .app = app, .user = req.header("x-user") };
    }
};

fn health() []const u8 {
    return "ok";
}

fn getUser(ctx: *TestCtx, id: i64) !TestUser {
    for (ctx.app.users.items) |u| if (u.id == id) return u;
    return error.NotFound;
}

fn listUsers(ctx: *TestCtx, q: Query(struct { min_age: ?i32 = null })) ![]const TestUser {
    const min = q.value.min_age orelse return ctx.app.users.items;
    var out: std.ArrayList(TestUser) = .empty;
    for (ctx.app.users.items) |u| if ((u.age orelse 0) >= min) try out.append(ctx.app.gpa, u);
    return out.items;
}

const NewUser = struct { name: []const u8, age: ?i32 = null };

fn createUser(ctx: *TestCtx, req: *Request, body: Json(NewUser)) !response.Created(TestUser) {
    const u: TestUser = .{ .id = @intCast(ctx.app.users.items.len + 1), .name = body.value.name, .age = body.value.age };
    try ctx.app.users.append(ctx.app.gpa, u);
    return .{ .value = u, .location = try req.arena.print("/api/users/{d}", .{u.id}) };
}

fn renameUser(app: *TestApp, p: Path(struct { id: i64, name: []const u8 })) !response.NoContent {
    for (app.users.items) |*u| if (u.id == p.value.id) {
        u.name = p.value.name;
        return .{};
    };
    return error.NotFound;
}

fn tableEcho(r: *Request, req: dynamic.TableRequest) ![]const u8 {
    return r.arena.print("page {d} size {d} sort {s}", .{ req.page, req.page_size, req.sort });
}

fn teapot() !void {
    return error.Teapot;
}

fn boom() !void {
    return error.Boom;
}

/// 中间件：没有登录就直接 401；登录了往下走，给响应加一个头
fn requireUser(ctx: *TestCtx, req: *Request, next: anytype) !Response {
    if (ctx.user == null) return response.problem(req.arena, .unauthorized, "x-user header is required");
    var res = try next.run();
    const headers = try req.arena.alloc(std.http.Header, res.headers.len + 1);
    @memcpy(headers[0..res.headers.len], res.headers);
    headers[res.headers.len] = .{ .name = "x-seen-by", .value = ctx.user.? };
    res.headers = headers;
    return res;
}

const TestApi = Router(TestApp, TestCtx, .{
    .{ "GET /health", health },
    .{ "GET /table", tableEcho },
    .{ "GET /teapot", teapot },
    .{ "GET /boom", boom },
    .{ "/api", .{requireUser}, .{
        .{ "GET /users", listUsers },
        .{ "GET /users/{id}", getUser },
        .{ "POST /users", createUser },
        .{ "PUT /users/{id}/name/{name}", renameUser },
    } },
});

fn call(app: *TestApp, arena: std.mem.Allocator, method: std.http.Method, target: []const u8, body: []const u8, user: ?[]const u8) Response {
    var req = Request.init(arena, method, target, body);
    if (user) |name| req.headers = arena.dupe(std.http.Header, &.{.{ .name = "X-User", .value = name }}) catch unreachable;
    return TestApi.handle(app, &req);
}

test "路由：分组和中间件、Ctx.init、路径 / 查询 / JSON 参数、返回值、错误响应" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: TestApp = .{ .users = .empty, .gpa = arena };
    try app.users.appendSlice(arena, &.{ .{ .id = 1, .name = "ann", .age = 30 }, .{ .id = 2, .name = "bob" } });

    try std.testing.expectEqualStrings("ok", call(&app, arena, .GET, "/health", "", null).body);
    // Ctx.init 只在用到 Ctx 的路由上跑：它拒绝的请求在公开路由上照样通过
    var deny = Request.init(arena, .GET, "/health", "");
    deny.headers = &.{.{ .name = "x-deny", .value = "1" }};
    try std.testing.expectEqual(std.http.Status.ok, TestApi.handle(&app, &deny).status);
    deny = Request.init(arena, .GET, "/api/users/1", "");
    deny.headers = &.{.{ .name = "x-deny", .value = "1" }};
    try std.testing.expectEqual(std.http.Status.forbidden, TestApi.handle(&app, &deny).status);
    // 分组的中间件：没登录 401；登录了响应带上它加的头
    var res = call(&app, arena, .GET, "/api/users/2", "", null);
    try std.testing.expectEqual(std.http.Status.unauthorized, res.status);
    try std.testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Unauthorized\",\"status\":401,\"detail\":\"x-user header is required\"}", res.body);
    res = call(&app, arena, .GET, "/api/users/2", "", "ann");
    try std.testing.expectEqualStrings("{\"id\":2,\"name\":\"bob\",\"age\":null}", res.body);
    try std.testing.expectEqualStrings("ann", res.headers[0].value);
    try std.testing.expectEqualStrings("[{\"id\":1,\"name\":\"ann\",\"age\":30}]", call(&app, arena, .GET, "/api/users?min_age=18", "", "ann").body);

    // JSON 请求体按类型严格解码：不认识的键、类型不对是 400，原因带路径和行列号
    res = call(&app, arena, .POST, "/api/users", "{\"name\":\"cat\"}", "ann");
    try std.testing.expectEqual(std.http.Status.created, res.status);
    try std.testing.expectEqualStrings("/api/users/3", res.headers[0].value);
    res = call(&app, arena, .POST, "/api/users", "{\"name\":\"cat\",\"agee\":3}", "ann");
    try std.testing.expectEqual(std.http.Status.bad_request, res.status);
    try std.testing.expect(std.mem.find(u8, res.body, "unknown key \\\"agee\\\"") != null);
    res = call(&app, arena, .POST, "/api/users", "{\"name\":1}", "ann");
    try std.testing.expect(std.mem.find(u8, res.body, "request body: name: expected a string, found a number (line 1, column 9)") != null);

    // 按名字的路径参数（百分号解码）、204
    res = call(&app, arena, .PUT, "/api/users/1/name/a%20b", "", "ann");
    try std.testing.expectEqual(std.http.Status.no_content, res.status);
    try std.testing.expectEqualStrings("a b", app.users.items[0].name);

    // 参数解析不了 400、没有这条路由 404、方法不对 405、NotFound 404、应用补充的状态码、其它错误 500（不带错误名）
    res = call(&app, arena, .GET, "/api/users/abc", "", "ann");
    try std.testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Bad Request\",\"status\":400,\"detail\":\"'id' expects an integer\"}", res.body);
    try std.testing.expectEqual(std.http.Status.not_found, call(&app, arena, .GET, "/nope", "", null).status);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, call(&app, arena, .DELETE, "/api/users/1", "", "ann").status);
    try std.testing.expectEqual(std.http.Status.not_found, call(&app, arena, .GET, "/api/users/9", "", "ann").status);
    try std.testing.expectEqual(std.http.Status.teapot, call(&app, arena, .GET, "/teapot", "", null).status);
    res = call(&app, arena, .GET, "/boom", "", null);
    try std.testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Internal Server Error\",\"status\":500}", res.body);
    try std.testing.expectEqual(1, app.errors);

    // 参数类型自己解析查询串（ORM 的 TableRequest），不对时原因回 400
    try std.testing.expectEqualStrings("page 3 size 50 sort -name,id", call(&app, arena, .GET, "/table?page=3&pageSize=50&sort=-name%2Cid", "", null).body);
    res = call(&app, arena, .GET, "/table?pageSize=5000", "", null);
    try std.testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Bad Request\",\"status\":400,\"detail\":\"pageSize must not exceed 2000, got 5000\"}", res.body);
}
