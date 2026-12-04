//! 移植自 easy-query-ts `packages/test/test/write-events.test.ts`（提交 817d60b）：写入事件带上写了什么。
//! 和原版的不同：审计是执行器上下文类型上的 onWrite 钩子（用户定）。事件里「写了哪些列」是 set（给的列加规则填的），
//! 插入的值在 params 里；「改之前的整行」要上下文类型声明 `pub const audit_before = true;`，用 `ev.beforeRows(Doc)` 解码。

const std = @import("std");
const chain = @import("../orm/chain.zig");
const fixture = @import("fixture.zig");
const refs = @import("refs.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Doc = fixture.Doc;

const Log = struct {
    lines: *std.ArrayList([]const u8),
    sqls: *std.ArrayList([]const u8),

    pub fn onWrite(self: Log, _: anytype, ev: chain.WriteEvent) !void {
        const a = ev.arena;
        try self.sqls.append(a, ev.sql);
        const line = switch (ev.kind) {
            .insert, .update => blk: {
                const names = try a.dupe([]const u8, ev.set);
                std.mem.sort([]const u8, names, {}, lessThan);
                break :blk try a.print("{t} {s}", .{ ev.kind, try std.mem.join(a, ",", names) });
            },
            .soft_delete => try a.print("soft delete {d}", .{ev.affected}),
            .delete => try a.print("hard delete {d}", .{ev.affected}),
        };
        try self.lines.append(a, line);
    }

    fn lessThan(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.order(u8, x, y) == .lt;
    }
};

// write-events.test.ts:15 审计拦截器按 kind 拿到各自的字段
test "审计钩子按 kind 拿到各自的字段" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    var lines: std.ArrayList([]const u8) = .empty;
    var sqls: std.ArrayList([]const u8) = .empty;
    const db = env.db.with(Log{ .lines = &lines, .sqls = &sqls });
    const d = refs.doc;
    _ = try chain.insert(Doc).values(.{ .title = "a", .created_by = "u1", .secret = fixture.Secret{ .text = "s" } }).execute(db, arena);
    _ = try chain.update(Doc).set(.{ .title = "b" }).where(.{d.id.eq(1)}).execute(db, arena);
    _ = try chain.delete(Doc).where(.{d.id.eq(1)}).execute(db, arena);
    _ = try chain.delete(Doc).hardDelete().where(.{d.id.eq(1)}).execute(db, arena);
    const want = [_][]const u8{ "insert created_by,secret,title,token", "update title,updated_at", "soft delete 1", "hard delete 1" };
    try expectEqual(want.len, lines.items.len);
    for (want, lines.items) |w, l| try expectEqualStrings(w, l);
    // 执行的语句（条件在里面）
    try expect(std.mem.startsWith(u8, sqls.items[1], "UPDATE t_doc"));
    try expect(std.mem.startsWith(u8, sqls.items[2], "UPDATE t_doc AS t0 SET deleted = TRUE"));
    try expect(std.mem.startsWith(u8, sqls.items[3], "DELETE FROM t_doc"));
}

const Before = struct {
    seen: *std.ArrayList([]const u8),
    pub const audit_before = true;

    pub fn onWrite(self: Before, _: anytype, ev: chain.WriteEvent) !void {
        if (ev.kind == .insert) return;
        var parts: std.ArrayList([]const u8) = .empty;
        for (try ev.beforeRows(Doc)) |row| try parts.append(ev.arena, try ev.arena.print("{s}/{s}", .{ row.title, row.secret.text }));
        try self.seen.append(ev.arena, try ev.arena.print("{s} {s}", .{ if (ev.kind == .update) "update" else "delete", try std.mem.join(ev.arena, ",", parts.items) }));
    }
};

// write-events.test.ts:82 声明 before 的拦截器拿到改之前的整行
test "声明了 audit_before 的钩子拿到改之前的整行（加密列已解密）" {
    var env = try fixture.open();
    defer env.deinit();
    const arena = env.arena();
    var seen: std.ArrayList([]const u8) = .empty;
    const db = env.db.with(Before{ .seen = &seen });
    const N = struct { title: []const u8, created_by: []const u8, secret: fixture.Secret };
    _ = try chain.insert(Doc).values(@as([]const N, &.{ .{ .title = "a", .created_by = "u1", .secret = .{ .text = "s1" } }, .{ .title = "b", .created_by = "u1", .secret = .{ .text = "s2" } } })).execute(db, arena);
    _ = try chain.update(Doc).set(.{ .title = "c" }).where(.{refs.doc.id.eq(1)}).execute(db, arena);
    // 逻辑删除改写成 update：before 照样是删之前的行；已删除的行读不到，条件与语句一致
    _ = try chain.delete(Doc).all().execute(db, arena);
    _ = try chain.delete(Doc).all().execute(db, arena);
    try expectEqual(3, seen.items.len);
    try expectEqualStrings("update a/s1", seen.items[0]);
    try expect(std.mem.eql(u8, seen.items[1], "delete c/s1,b/s2") or std.mem.eql(u8, seen.items[1], "delete b/s2,c/s1"));
    try expectEqualStrings("delete ", seen.items[2]);
}
