//! 列表页的动态查询：请求里的排序键（sortBy）、表格请求（table）的解析和运行期拼条件。
//! 请求格式同 easy-query-ts 的 TableRequest（packages/core/src/table.ts），前端组件库的 useTableQuery / FilterBar 可以直接用。
//! 用户 2026-12-03 定：sortBy 编译期备好候选、运行期按键挑；table(request) 走运行期规划器；严格模式；每页上限 2000。
//! 请求不对都是 error.InvalidRequest，原因写进调用方给的 sql.Diag（HTTP 层回 400）。

const std = @import("std");
const orm = @import("orm.zig");
const sql = @import("sql.zig");

pub const Error = error{InvalidRequest};

fn fail(diag: *sql.Diag, pieces: anytype) Error {
    inline for (pieces, 0..) |s, i| diag.pieces[i] = s;
    diag.len = pieces.len;
    return error.InvalidRequest;
}

// ───────── 排序 ─────────

/// 排序参数里的一项：`-amount`、`amount desc`、`name asc`、`name`
const SortItem = struct { key: []const u8, desc: bool, raw: []const u8, dir_ok: bool = true };

/// `-amount,name` 或 `amount desc, name asc` 里的一项项（空项跳过）
const SortItems = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    fn next(self: *SortItems) ?SortItem {
        while (self.it.next()) |raw| {
            const item = std.mem.trim(u8, raw, " \t");
            if (item.len == 0) continue;
            if (item[0] == '-') return .{ .key = std.mem.trim(u8, item[1..], " \t"), .desc = true, .raw = item };
            const sp = std.mem.findAny(u8, item, " \t") orelse return .{ .key = item, .desc = false, .raw = item };
            const dir = std.mem.trim(u8, item[sp..], " \t");
            const desc = std.ascii.eqlIgnoreCase(dir, "desc") or std.ascii.eqlIgnoreCase(dir, "descend");
            const asc = std.ascii.eqlIgnoreCase(dir, "asc") or std.ascii.eqlIgnoreCase(dir, "ascend");
            return .{ .key = item[0..sp], .desc = desc, .raw = item, .dir_ok = desc or asc };
        }
        return null;
    }
};

fn sortItems(text: []const u8) SortItems {
    return .{ .it = std.mem.splitScalar(u8, text, ',') };
}

/// sortBy：请求里的排序键 → sql.sortCode 打包的整数（没给是 null）。keys 是候选的名字，allowed 是报错时列出的那串。
/// 同一个键只取第一次。
pub fn packSort(text: []const u8, keys: []const []const u8, allowed: []const u8, diag: *sql.Diag) Error!?i64 {
    var code: u64 = 0;
    var k: usize = 0;
    var it = sortItems(text);
    while (it.next()) |item| {
        if (!item.dir_ok) return fail(diag, .{ "unknown sort direction in '", item.raw, "' (use asc or desc)" });
        const i = indexOf(keys, item.key) orelse return fail(diag, .{ "cannot sort by '", item.key, "' (allowed: ", allowed, ")" });
        if (picked(code, i)) continue;
        if (k == sql.max_sort_keys) return fail(diag, .{"at most 8 sort keys"});
        code = sql.sortCode(code, @intCast(k), @intCast(i), item.desc);
        k += 1;
    }
    return if (k == 0) null else @bitCast(code);
}

fn picked(code: u64, choice: usize) bool {
    var c = code;
    while (c != 0) : (c >>= 8) if (((c & 0xff) >> 1) - 1 == choice) return true;
    return false;
}

fn indexOf(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

/// 编译期把名字用 ", " 连起来（报错里列出能用的键）
pub fn joinNames(comptime names: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (names, 0..) |n, i| out = out ++ (if (i > 0) ", " else "") ++ n;
        return out;
    }
}

// ───────── 测试 ─────────

test "排序参数：减号和 asc / desc 两种写法、重复的键只取第一次、不认识的键报错" {
    const keys = &[_][]const u8{ "name", "age", "id" };
    var diag: sql.Diag = .{};
    try std.testing.expectEqual(null, try packSort(" , ", keys, "", &diag));
    const code = (try packSort("-age, name asc,age", keys, "", &diag)).?;
    try std.testing.expectEqual(sql.sortCode(sql.sortCode(0, 0, 1, true), 1, 0, false), @as(u64, @bitCast(code)));
    try std.testing.expectEqual(sql.sortCode(0, 0, 2, true), @as(u64, @bitCast((try packSort("id DESC", keys, "", &diag)).?)));
    try std.testing.expectError(error.InvalidRequest, packSort("nope", keys, "name, age, id", &diag));
    try std.testing.expectFmt("cannot sort by 'nope' (allowed: name, age, id)", "{f}", .{diag});
    try std.testing.expectError(error.InvalidRequest, packSort("name sideways", keys, "", &diag));
}
