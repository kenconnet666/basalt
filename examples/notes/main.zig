//! 示例应用：多租户的笔记服务。用到 ORM 的租户、自动填列、乐观锁、软删除、table 列表，和 HTTP 的路由分组、中间件、参数注入。
//!
//!     zig build notes -- 8080            （连接串从 .local/db.env 的 BASALT_PG_URL 读，表建在 basalt_notes schema）
//!     curl -H "x-tenant: 1" -H "x-user: 42" localhost:8080/api/notes?sort=-id
//!
//! 租户和用户来自请求头（示例省掉了鉴权，真实应用在 Ctx.init 里验证令牌）。

const std = @import("std");
const basalt = @import("basalt");
const chain = basalt.chain;
const http = basalt.http;
const Note = basalt.schema.Note;
const Folder = basalt.schema.Folder;

const n = basalt.refs.note;

/// 全局的状态
pub const App = struct {
    db: basalt.postgres.Db,
};

/// 每个请求一份：租户和用户从请求头取，带上它们的执行器让租户条件、创建人自动生效
pub const Ctx = struct {
    db: Db,
    arena: std.mem.Allocator,

    const Db = basalt.orm.Scoped(*basalt.postgres.Db, Tenant, .{});
    const Tenant = struct { tenant_id: i64, user_id: i64 };

    pub fn init(app: *App, req: *http.Request) !Ctx {
        const tenant = req.header("x-tenant") orelse return error.Unauthorized;
        const user = req.header("x-user") orelse return error.Unauthorized;
        return .{
            .db = app.db.with(Tenant{
                .tenant_id = std.fmt.parseInt(i64, tenant, 10) catch return error.Unauthorized,
                .user_id = std.fmt.parseInt(i64, user, 10) catch return error.Unauthorized,
            }),
            .arena = req.arena,
        };
    }
};

fn health() []const u8 {
    return "ok";
}

/// 中间件：响应都不让缓存
fn noStore(_: *Ctx, req: *http.Request, next: anytype) !http.Response {
    var res = try next.run();
    const headers = try req.arena.alloc(std.http.Header, res.headers.len + 1);
    @memcpy(headers[0..res.headers.len], res.headers);
    headers[res.headers.len] = .{ .name = "cache-control", .value = "no-store" };
    res.headers = headers;
    return res;
}

const NewFolder = struct { name: []const u8 };

fn createFolder(ctx: *Ctx, body: http.Json(NewFolder)) !http.Created(Folder) {
    return .{ .value = try chain.insert(Folder).values(.{ .name = body.value.name }).returnEntity(ctx.db, ctx.arena) };
}

/// 列表里的一行：文件夹名经导航取
const NoteCard = struct { id: i64, title: []const u8, version: i64, folder: ?[]const u8 };

fn listNotes(ctx: *Ctx, req: *http.Request, table: chain.TableRequest) !chain.Page(NoteCard) {
    return chain.from(Note).select(NoteCard, .{ .folder = n.folder().name }).orderBy(.{n.id})
        .table(ctx.db, ctx.arena, table, .{ .filterable = .all, .sortable = .all }, &req.diag);
}

fn getNote(ctx: *Ctx, id: i64) !Note {
    return try chain.from(Note).find(ctx.db, ctx.arena, id) orelse error.NotFound;
}

const NewNote = struct { folder_id: i64, title: []const u8 };

fn createNote(ctx: *Ctx, req: *http.Request, body: http.Json(NewNote)) !http.Created(Note) {
    const note = try chain.insert(Note).values(body.value).returnEntity(ctx.db, ctx.arena);
    return .{ .value = note, .location = try req.arena.print("/api/notes/{d}", .{note.id}) };
}

/// 改标题：带上读到的版本，别人先改过就是 409
const EditNote = struct { title: []const u8, version: i64 };

fn editNote(ctx: *Ctx, id: i64, body: http.Json(EditNote)) !Note {
    var note = try getNote(ctx, id);
    note.title = body.value.title;
    note.version = body.value.version;
    _ = try chain.update(Note).entity(note).execute(ctx.db, ctx.arena);
    return getNote(ctx, id);
}

/// 删除是软删除（Note 声明了 soft_delete）
fn deleteNote(ctx: *Ctx, id: i64) !http.NoContent {
    if (try chain.delete(Note).where(.{n.id.eq(id)}).execute(ctx.db, ctx.arena) == 0) return error.NotFound;
    return .{};
}

pub const Api = http.Router(App, Ctx, .{
    .{ "GET /health", health },
    .{ "/api", .{noStore}, .{
        .{ "POST /folders", createFolder },
        .{ "GET /notes", listNotes },
        .{ "GET /notes/{id}", getNote },
        .{ "POST /notes", createNote },
        .{ "PUT /notes/{id}", editNote },
        .{ "DELETE /notes/{id}", deleteNote },
    } },
});

/// 连库并把表建在自己的 schema 里（fresh：先删掉重建）
pub fn openDb(io: std.Io, gpa: std.mem.Allocator, url: []const u8, fresh: bool) !basalt.postgres.Db {
    var startup = std.StringHashMap([]const u8).init(gpa);
    defer startup.deinit();
    try startup.put("search_path", "basalt_notes");
    var db = try basalt.postgres.Db.initUri(io, gpa, url, .{ .size = 8, .auth = .{ .startup_parameters = startup } });
    errdefer db.deinit();
    if (fresh) _ = try db.pool.exec("DROP SCHEMA IF EXISTS basalt_notes CASCADE", .{});
    _ = try db.pool.exec("CREATE SCHEMA IF NOT EXISTS basalt_notes", .{});
    inline for (.{ Folder, Note }) |E| {
        const ddl = comptime basalt.sql.createTable(E, .postgres);
        _ = try db.pool.exec("CREATE TABLE IF NOT EXISTS" ++ ddl["CREATE TABLE".len..], .{});
    }
    return db;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else 8080;
    const url = init.environ_map.get("BASALT_PG_URL") orelse return error.MissingDatabaseUrl;
    var app: App = .{ .db = try openDb(io, gpa, url, false) };
    defer app.db.deinit();
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", port)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.log.info("listening on http://127.0.0.1:{d}", .{port});
    http.serve(io, gpa, &listener, Api.handler(&app), .{});
}

// ───────── 集成测试：在回环地址上起服务，用 std.http.Client 发真的请求（没有 BASALT_PG_URL 时跳过）─────────

fn decode(comptime T: type, arena: std.mem.Allocator, body: []const u8) !T {
    var diag: basalt.jsonc.Diagnostic = .{};
    return basalt.typed.parseAs(T, arena, body, &diag);
}

const Client = struct {
    http: std.http.Client,
    base: []const u8,
    arena: std.mem.Allocator,

    fn send(c: *Client, method: std.http.Method, path: []const u8, body: ?[]const u8, tenant: []const u8) !struct { status: std.http.Status, body: []const u8 } {
        var out: std.Io.Writer.Allocating = .init(c.arena);
        const res = try c.http.fetch(.{
            .location = .{ .url = try c.arena.print("{s}{s}", .{ c.base, path }) },
            .method = method,
            .payload = body,
            .extra_headers = &.{ .{ .name = "x-tenant", .value = tenant }, .{ .name = "x-user", .value = "42" }, .{ .name = "content-type", .value = "application/json" } },
            .response_writer = &out.writer,
        });
        return .{ .status = res.status, .body = out.written() };
    }
};

test "示例应用：经真的 HTTP 增删改查，租户隔离、乐观锁 409、严格的 JSON、table 列表、软删除" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const url = std.testing.environ.getAlloc(gpa, "BASALT_PG_URL") catch return error.SkipZigTest;
    defer gpa.free(url);
    var app: App = .{ .db = try openDb(io, gpa, url, true) };
    defer app.db.deinit();
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var serving = try io.concurrent(http.serve, .{ io, gpa, &listener, Api.handler(&app), .{} });
    defer serving.cancel(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c: Client = .{ .http = .{ .allocator = gpa, .io = io }, .base = try arena.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()}), .arena = arena };
    defer c.http.deinit();

    // 没有租户头：/api 下是 401（Ctx.init 返回的 error.Unauthorized），公开的 /health 不受影响
    var res = try c.send(.GET, "/api/notes", null, "");
    try std.testing.expectEqual(std.http.Status.unauthorized, res.status);
    try std.testing.expectEqual(std.http.Status.ok, (try c.send(.GET, "/health", null, "")).status);

    res = try c.send(.POST, "/api/folders", "{\"name\":\"inbox\"}", "1");
    try std.testing.expectEqual(std.http.Status.created, res.status);
    const folder = try decode(Folder, arena, res.body);
    try std.testing.expectEqual(1, folder.tenant_id);
    // 同一个租户里重名：唯一约束冲突 → error.UniqueViolation → 409；别的租户可以用同一个名字
    try std.testing.expectEqual(std.http.Status.conflict, (try c.send(.POST, "/api/folders", "{\"name\":\"inbox\"}", "1")).status);
    try std.testing.expectEqual(std.http.Status.created, (try c.send(.POST, "/api/folders", "{\"name\":\"inbox\"}", "2")).status);

    res = try c.send(.POST, "/api/notes", try arena.print("{{\"folder_id\":{d},\"title\":\"first\"}}", .{folder.id}), "1");
    try std.testing.expectEqual(std.http.Status.created, res.status);
    const note = try decode(Note, arena, res.body);
    try std.testing.expectEqual(42, note.created_by);
    try std.testing.expectEqualStrings("tok-42", note.token);

    // 严格的 JSON：多一个键是 400，原因在 detail 里
    res = try c.send(.POST, "/api/notes", "{\"folder_id\":1,\"title\":\"x\",\"tenant_id\":2}", "1");
    try std.testing.expectEqual(std.http.Status.bad_request, res.status);
    try std.testing.expect(std.mem.find(u8, res.body, "unknown key") != null);

    // 另一个租户看不到、改不了
    try std.testing.expectEqual(std.http.Status.not_found, (try c.send(.GET, try arena.print("/api/notes/{d}", .{note.id}), null, "2")).status);

    // 乐观锁：第一次改成功（版本 0 → 1），拿旧版本再改是 409
    const path = try arena.print("/api/notes/{d}", .{note.id});
    res = try c.send(.PUT, path, "{\"title\":\"second\",\"version\":0}", "1");
    try std.testing.expectEqual(std.http.Status.ok, res.status);
    try std.testing.expectEqual(1, (try decode(Note, arena, res.body)).version);
    res = try c.send(.PUT, path, "{\"title\":\"third\",\"version\":0}", "1");
    try std.testing.expectEqual(std.http.Status.conflict, res.status);

    // table 列表：关键字 + 排序 + 分页，导航取的文件夹名；不认识的键 400
    res = try c.send(.GET, "/api/notes?search.title=sec&sort=-id&pageSize=10", null, "1");
    try std.testing.expectEqual(std.http.Status.ok, res.status);
    const page = try decode(chain.Page(NoteCard), arena, res.body);
    try std.testing.expectEqual(1, page.total);
    try std.testing.expectEqualStrings("inbox", page.rows[0].folder.?);
    res = try c.send(.GET, "/api/notes?sort=nope", null, "1");
    try std.testing.expectEqual(std.http.Status.bad_request, res.status);
    try std.testing.expect(std.mem.find(u8, res.body, "cannot sort by 'nope'") != null);

    // 软删除：204，之后查不到；再删一次 404
    try std.testing.expectEqual(std.http.Status.no_content, (try c.send(.DELETE, path, null, "1")).status);
    try std.testing.expectEqual(std.http.Status.not_found, (try c.send(.GET, path, null, "1")).status);
    try std.testing.expectEqual(std.http.Status.not_found, (try c.send(.DELETE, path, null, "1")).status);
}
