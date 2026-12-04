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
pub const FakeDb = struct {
    pub const dialect: sql.Dialect = .postgres;

    responses: []const []const []const orm.Value,
    sqls: [8][]const u8 = undefined,
    params: [8][]const orm.Value = undefined,
    count: usize = 0,

    pub fn query(db: *FakeDb, arena: std.mem.Allocator, text: []const u8, params: []const orm.Value) ![]const []const orm.Value {
        logSql(@tagName(dialect), text);
        db.sqls[db.count] = try arena.dupe(u8, text);
        db.params[db.count] = try arena.dupe(orm.Value, params);
        db.count += 1;
        return db.responses[db.count - 1];
    }

    /// 影响的行数：取预先定好的那一组结果的行数
    pub fn exec(db: *FakeDb, arena: std.mem.Allocator, text: []const u8, params: []const orm.Value) !u64 {
        return (try db.query(arena, text, params)).len;
    }
};

/// 断言 PG 的 SQL 和参数；同一条的 MySQL 写法也渲染一遍，记进日志给 test-sql 校验。
pub fn expectSql(q: anytype, expected: []const u8, expected_params: []const orm.Value) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pg = try q.render(.postgres, arena);
    logSql("postgres", pg.sql);
    try std.testing.expectEqualStrings(expected, pg.sql);
    try std.testing.expectEqualDeep(expected_params, pg.params);
    logSql("mysql", (try q.render(.mysql, arena)).sql);
}
