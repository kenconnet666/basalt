//! 测试帮手：假执行器、SQL 断言、实库校验的日志。

const std = @import("std");
const builtin = @import("builtin");
const orm = @import("orm.zig");
const sql = @import("sql.zig");

/// 实库校验（zig build test-sql）：环境变量 BASALT_SQL_LOG 给了文件时，测试里渲染出的每句 SQL 记一行（`种类<TAB>SQL`），
/// tools/check.zig 再拿到各库上逐句 PREPARE（检查语法、列名、类型，不执行）。
/// 种类是方言名（要校验的语句）或「方言名-ddl」（建表）。
pub fn logSql(kind: []const u8, text: []const u8) void {
    if (!builtin.is_test) return;
    writeLog(kind, text) catch |err| std.debug.panic("BASALT_SQL_LOG: {t}", .{err});
}

var sql_log: ?std.Io.File = null;
var sql_log_opened = false;

fn writeLog(kind: []const u8, text: []const u8) !void {
    const io = std.testing.io;
    if (!sql_log_opened) {
        sql_log_opened = true;
        const gpa = std.testing.allocator;
        const path = std.testing.environ.getAlloc(gpa, "BASALT_SQL_LOG") catch |err| switch (err) {
            error.EnvironmentVariableMissing => return,
            else => return err,
        };
        defer gpa.free(path);
        sql_log = try std.Io.Dir.cwd().createFile(io, path, .{});
    }
    const f = sql_log orelse return;
    for ([_][]const u8{ kind, "\t", text, "\n" }) |s| try f.writeStreamingAll(io, s);
}

/// 假执行器：按顺序给出预先定好的结果，记下执行过的 SQL。执行器的接口见 postgres.zig 开头。
pub const FakeDb = Fake(.postgres);

pub fn Fake(comptime d: sql.Dialect) type {
    return struct {
        pub const dialect = d;

        responses: []const []const []const orm.Value = &.{},
        sqls: [8][]const u8 = undefined,
        params: [8][]const orm.Value = undefined,
        count: usize = 0,

        const Self = @This();

        pub fn query(db: *Self, arena: std.mem.Allocator, text: []const u8, params: []const orm.Value) ![]const []const orm.Value {
            logSql(@tagName(dialect), text);
            db.sqls[db.count] = try arena.dupe(u8, text);
            db.params[db.count] = try arena.dupe(orm.Value, params);
            db.count += 1;
            return db.responses[db.count - 1];
        }

        /// 影响的行数：取预先定好的那一组结果的行数
        pub fn exec(db: *Self, arena: std.mem.Allocator, text: []const u8, params: []const orm.Value) !u64 {
            return (try db.query(arena, text, params)).len;
        }

        pub fn with(db: *Self, ctx: anytype) orm.Scoped(*Self, @TypeOf(ctx), .{}) {
            return .{ .inner = db, .ctx = ctx };
        }

        pub fn without(db: *Self, comptime f: orm.Filter) orm.Scoped(*Self, struct {}, (orm.Filters{}).off(f)) {
            return .{ .inner = db, .ctx = .{} };
        }

        /// 事务：就是它自己（假执行器不分提交和回滚）
        pub fn begin(db: *Self) !*Self {
            return db;
        }
        pub fn commit(_: *Self) !void {}
        pub fn end(_: *Self) void {}
    };
}

/// 断言 PG 的 SQL 和参数；同一条的 MySQL 写法也渲染一遍，记进日志给 test-sql 校验。
pub fn expectSql(q: anytype, expected: []const u8, expected_params: []const orm.Value) !void {
    return expectSqlWith(q, struct {}{}, expected, expected_params);
}

/// 同 expectSql，按带上下文 ctx 的执行器渲染（租户、orm.ctx 的值从 ctx 取）
pub fn expectSqlWith(q: anytype, ctx: anytype, expected: []const u8, expected_params: []const orm.Value) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pg_db: Fake(.postgres) = .{};
    var my_db: Fake(.mysql) = .{};
    const pg = try q.render(pg_db.with(ctx), arena);
    logSql("postgres", pg.sql);
    try std.testing.expectEqualStrings(expected, pg.sql);
    try std.testing.expectEqualDeep(expected_params, pg.params);
    logSql("mysql", (try q.render(my_db.with(ctx), arena)).sql);
}
