//! 列表页的动态查询：请求里的排序键（sortBy）、表格请求（table）的解析和运行期拼条件（交给运行期规划器）。
//! 请求格式同 easy-query-ts 的 TableRequest（packages/core/src/table.ts），前端组件库的 useTableQuery / FilterBar 可以直接用。
//! 用户 2026-12-03 定：sortBy 编译期备好候选、运行期按键挑；table(request) 走运行期规划器；严格模式；每页上限 2000。
//! 请求不对都是 error.InvalidRequest，原因写进调用方给的 sql.Diag（HTTP 层回 400）。

const std = @import("std");
const orm = @import("orm.zig");
const sql = @import("sql.zig");
const jsonc = @import("../jsonc.zig");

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

// ───────── 表格请求 ─────────

/// 每页条数的上限：超过时报错，不悄悄少给（同 easy-query-ts、Spring Data 的 max-page-size）
pub const max_page_size = 2000;

/// 解析好的列表请求（同 easy-query-ts 的 TableRequest）：
///
///     GET /orders?page=2&pageSize=20&sort=-amount,name&total=368&filter.status=draft&filter.status=paid&search.supplier=启航&keyword=泵
///
/// 键是结果里的字段名；哪些键能筛、能排由 table() 的白名单决定。字符串都在解析时给的 arena 里（或指向查询串本身）。
pub const TableRequest = struct {
    /// 页码，从 1 起
    page: u32 = 1,
    page_size: u32 = 10,
    /// 排序参数原文（`-amount,name` 或 `amount desc, name asc`）
    sort: []const u8 = "",
    /// 前端已知的总数（只翻页、换排序时带来）；有它时不再 COUNT
    total: ?i64 = null,
    /// 表头的多选筛选 `filter.键`：值在其中
    filters: []const Values = &.{},
    /// 表头的关键字 `search.键`：文字包含
    searches: []const Text = &.{},
    /// 条件树（FilterBar 的高级筛选，参数 condition 里的 JSON 原文）
    condition: ?[]const u8 = null,
    /// 其余参数（查询栏的条件），原样交给使用方
    params: []const Values = &.{},

    pub const Values = struct { key: []const u8, values: []const []const u8 };
    pub const Text = struct { key: []const u8, text: []const u8 };

    /// 其余参数里某个键的第一个值
    pub fn param(r: TableRequest, key: []const u8) ?[]const u8 {
        for (r.params) |p| if (std.mem.eql(u8, p.key, key)) return if (p.values.len > 0) p.values[0] else null;
        return null;
    }

    /// 处理函数的参数直接写成 TableRequest 时，router 用它解析查询串；不对时 problem 是回给前端的原因（400）
    pub fn fromQuery(arena: std.mem.Allocator, query: []const u8, problem: *[]const u8) !TableRequest {
        var diag: sql.Diag = .{};
        return parseTableRequest(arena, query, &diag) catch |err| {
            if (err == error.InvalidRequest) problem.* = try arena.print("{f}", .{diag});
            return err;
        };
    }
};

// ───────── 官方 search 的参数约定 ─────────

pub const SearchOpts = struct {
    /// 能搜的字段（null 是都行；table() 的白名单照样管）
    fields: ?[]const []const u8 = null,
    /// 没给 sort 时的排序（`name:desc`）
    default_sort: []const []const u8 = &.{},
    /// 不认识的字段、比较方式报错；关掉时忽略
    strict: bool = true,
};

/// 官方 search 扩展的参数约定 → 列表请求（条件树 + 排序 + 分页），交给 table()：
/// `字段=值&字段-op=比较方式`（eq ne gt ge lt le、lk nl 包含、lml nlml 开头、lmr nlmr 结尾、in ni、
/// 区间 rc ro roc rco 和取反的 nrc …（两端是 `字段-1`、`字段-2`，缺一端不限）、inn（true 是不为空）），
/// 一组值是同名参数或 `字段-1`、`字段-2` …；`sort=id:asc,name:desc`（也认 ascend / descend）、`current` 页码、`pageSize`
pub fn parseSearchRequest(arena: std.mem.Allocator, query: []const u8, opts: SearchOpts, diag: *sql.Diag) (Error || std.mem.Allocator.Error)!TableRequest {
    var r = try parseTableRequest(arena, query, diag);
    if (r.param("current")) |c| r.page = std.fmt.parseInt(u32, c, 10) catch return fail(diag, .{ "current must be a page number, got '", c, "'" });
    if (r.page == 0) return fail(diag, .{"current must be at least 1"});
    // 排序：`字段:方向` 写成 `字段 方向`
    var sort: std.ArrayList(u8) = .empty;
    const sort_items: []const []const u8 = if (r.sort.len > 0) blk: {
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, r.sort, ',');
        while (it.next()) |s| try list.append(arena, s);
        break :blk list.items;
    } else opts.default_sort;
    for (sort_items, 0..) |s, i| {
        if (i > 0) try sort.append(arena, ',');
        try sort.appendSlice(arena, try std.mem.replaceOwned(u8, arena, std.mem.trim(u8, s, " "), ":", " "));
    }
    r.sort = sort.items;

    var nodes: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var seen: std.ArrayList([]const u8) = .empty;
    for (r.params) |p| {
        const field = baseField(p.key);
        if (isReserved(field) or indexOf(seen.items, field) != null) continue;
        try seen.append(arena, field);
        if (opts.fields) |allowed| if (indexOf(allowed, field) == null) {
            if (opts.strict) return fail(diag, .{ "cannot search by '", field, "'" });
            continue;
        };
        const op = r.param(try std.mem.concat(arena, u8, &.{ field, "-op" })) orelse "eq";
        const node = try searchNode(arena, r, field, op) orelse {
            if (opts.strict) return fail(diag, .{ "unknown search op '", op, "' on '", field, "'" });
            continue;
        };
        if (node.len == 0) continue;
        if (count > 0) try nodes.append(arena, ',');
        try nodes.appendSlice(arena, node);
        count += 1;
    }
    r.condition = if (count == 0) null else try std.mem.concat(arena, u8, &.{ "{\"all\":[", nodes.items, "]}" });
    r.params = &.{};
    return r;
}

fn isReserved(key: []const u8) bool {
    for ([_][]const u8{ "current", "page", "pageSize", "sort", "total" }) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

/// `amount-1`、`amount-op` → `amount`
fn baseField(key: []const u8) []const u8 {
    const dash = std.mem.findScalarLast(u8, key, '-') orelse return key;
    const suffix = key[dash + 1 ..];
    if (std.mem.eql(u8, suffix, "op")) return key[0..dash];
    _ = std.fmt.parseInt(u32, suffix, 10) catch return key;
    return key[0..dash];
}

/// 一个字段的值：同名参数，再是 `字段-1`、`字段-2` …
fn fieldValues(arena: std.mem.Allocator, r: TableRequest, field: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (r.params) |p| if (std.mem.eql(u8, p.key, field)) try out.appendSlice(arena, p.values);
    var i: u32 = 1;
    while (i < 100) : (i += 1) {
        const v = r.param(try arena.print("{s}-{d}", .{ field, i })) orelse break;
        try out.append(arena, v);
    }
    return out.items;
}

/// 一个字段的条件树节点（JSON）；比较方式不认识是 null，没有要加的条件是空串
fn searchNode(arena: std.mem.Allocator, r: TableRequest, field: []const u8, op_raw: []const u8) !?[]const u8 {
    const values = try fieldValues(arena, r, field);
    const first = if (values.len > 0) values[0] else "";
    const negated = op_raw.len > 1 and op_raw[0] == 'n' and !std.mem.eql(u8, op_raw, "ne") and !std.mem.eql(u8, op_raw, "nl") and !std.mem.eql(u8, op_raw, "ni");
    const op = if (negated) op_raw[1..] else op_raw;
    const eq = std.mem.eql;
    const node: []const u8 = if (eq(u8, op, "eq") or eq(u8, op, "ne") or eq(u8, op, "gt") or eq(u8, op, "lt")) try leafJson(arena, field, op, first) //
        else if (eq(u8, op, "ge")) try leafJson(arena, field, "gte", first) //
        else if (eq(u8, op, "le")) try leafJson(arena, field, "lte", first) //
        else if (eq(u8, op, "lk")) try leafJson(arena, field, "contains", first) //
        else if (eq(u8, op, "nl")) try leafJson(arena, field, "notContains", first) //
        else if (eq(u8, op, "lml")) try leafJson(arena, field, "startsWith", first) //
        else if (eq(u8, op, "lmr")) try leafJson(arena, field, "endsWith", first) //
        else if (eq(u8, op, "in") or eq(u8, op, "ni")) try listJson(arena, field, if (eq(u8, op, "in")) "in" else "notIn", values) //
        else if (eq(u8, op, "inn")) try nullJson(arena, field, eq(u8, first, "true")) //
        else if (eq(u8, op, "rc") or eq(u8, op, "ro") or eq(u8, op, "roc") or eq(u8, op, "rco")) try rangeJson(arena, r, field, op) //
        else return null;
    if (node.len == 0) return node;
    return if (negated) try std.mem.concat(arena, u8, &.{ "{\"not\":", node, "}" }) else node;
}

fn jsonString(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    return arena.print("\"{f}\"", .{std.zig.fmtString(s)});
}

fn leafJson(arena: std.mem.Allocator, field: []const u8, op: []const u8, value: []const u8) ![]const u8 {
    return arena.print("{{\"field\":{s},\"op\":\"{s}\",\"value\":{s}}}", .{ try jsonString(arena, field), op, try jsonString(arena, value) });
}

fn listJson(arena: std.mem.Allocator, field: []const u8, op: []const u8, values: []const []const u8) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (values, 0..) |v, i| {
        if (i > 0) try list.append(arena, ',');
        try list.appendSlice(arena, try jsonString(arena, v));
    }
    return arena.print("{{\"field\":{s},\"op\":\"{s}\",\"value\":[{s}]}}", .{ try jsonString(arena, field), op, list.items });
}

fn nullJson(arena: std.mem.Allocator, field: []const u8, not_null: bool) ![]const u8 {
    return arena.print("{{\"field\":{s},\"op\":\"{s}\"}}", .{ try jsonString(arena, field), if (not_null) "notNull" else "isNull" });
}

/// 区间：两端是 `字段-1`、`字段-2`，rc 是闭区间，ro 开区间，roc / rco 半开；缺一端不限
fn rangeJson(arena: std.mem.Allocator, r: TableRequest, field: []const u8, op: []const u8) ![]const u8 {
    const lo = r.param(try std.mem.concat(arena, u8, &.{ field, "-1" })) orelse "";
    const hi = r.param(try std.mem.concat(arena, u8, &.{ field, "-2" })) orelse "";
    const lo_op = if (op.len > 1 and op[1] == 'c') "gte" else "gt";
    const hi_op = if (op[op.len - 1] == 'c') "lte" else "lt";
    var parts: std.ArrayList(u8) = .empty;
    if (lo.len > 0) try parts.appendSlice(arena, try leafJson(arena, field, lo_op, lo));
    if (hi.len > 0) {
        if (parts.items.len > 0) try parts.append(arena, ',');
        try parts.appendSlice(arena, try leafJson(arena, field, hi_op, hi));
    }
    if (parts.items.len == 0) return "";
    return std.mem.concat(arena, u8, &.{ "{\"all\":[", parts.items, "]}" });
}

/// 把查询串（`a=1&b=2`，不带 `?`）解析成列表请求：百分号和 `+` 解码，同名参数是多个值。
/// 页码、条数、总数不对，或条数超过 max_page_size 时是 error.InvalidRequest。
pub fn parseTableRequest(arena: std.mem.Allocator, query: []const u8, diag: *sql.Diag) (Error || std.mem.Allocator.Error)!TableRequest {
    var keys: std.ArrayList([]const u8) = .empty;
    var groups: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    var it = std.mem.tokenizeScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.findScalar(u8, kv, '=') orelse kv.len;
        const key = try decodeComponent(arena, kv[0..eq], diag);
        const value = try decodeComponent(arena, if (eq < kv.len) kv[eq + 1 ..] else "", diag);
        const i = indexOf(keys.items, key) orelse blk: {
            try keys.append(arena, key);
            try groups.append(arena, .empty);
            break :blk keys.items.len - 1;
        };
        try groups.items[i].append(arena, value);
    }

    var r: TableRequest = .{};
    var filters: std.ArrayList(TableRequest.Values) = .empty;
    var searches: std.ArrayList(TableRequest.Text) = .empty;
    var params: std.ArrayList(TableRequest.Values) = .empty;
    for (keys.items, groups.items) |key, group| {
        const values = group.items;
        const first = std.mem.trim(u8, values[0], " \t");
        if (std.mem.startsWith(u8, key, "filter.")) {
            var kept: std.ArrayList([]const u8) = .empty;
            for (values) |v| if (std.mem.trim(u8, v, " \t").len > 0) try kept.append(arena, std.mem.trim(u8, v, " \t"));
            if (kept.items.len > 0) try filters.append(arena, .{ .key = key["filter.".len..], .values = kept.items });
        } else if (std.mem.startsWith(u8, key, "search.")) {
            if (first.len > 0) try searches.append(arena, .{ .key = key["search.".len..], .text = first });
        } else if (std.mem.eql(u8, key, "page")) {
            r.page = try positive(first, "page", diag);
        } else if (std.mem.eql(u8, key, "pageSize")) {
            r.page_size = try positive(first, "pageSize", diag);
            if (r.page_size > max_page_size) return fail(diag, .{ "pageSize must not exceed 2000, got ", first });
        } else if (std.mem.eql(u8, key, "total")) {
            if (first.len > 0) r.total = std.fmt.parseInt(u31, first, 10) catch return fail(diag, .{ "total must be a non-negative integer, got '", first, "'" });
        } else if (std.mem.eql(u8, key, "sort")) {
            r.sort = first;
        } else if (std.mem.eql(u8, key, "condition")) {
            if (first.len > 0) r.condition = first;
        } else {
            try params.append(arena, .{ .key = key, .values = values });
        }
    }
    r.filters = filters.items;
    r.searches = searches.items;
    r.params = params.items;
    return r;
}

fn positive(text: []const u8, comptime name: []const u8, diag: *sql.Diag) Error!u32 {
    const v = std.fmt.parseInt(u32, text, 10) catch 0;
    if (v == 0) return fail(diag, .{ name ++ " must be a positive integer, got '", text, "'" });
    return v;
}

fn decodeComponent(arena: std.mem.Allocator, s: []const u8, diag: *sql.Diag) (Error || std.mem.Allocator.Error)![]const u8 {
    return percentDecode(arena, s, true) catch |err| switch (err) {
        error.BadEncoding => fail(diag, .{ "bad percent-encoding in '", s, "'" }),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// URL 的百分号解码（HTTP 的路径和查询串也用）：`%XX` 是一个字节；plus 时 `+` 是空格（查询串里是，路径里不是）。
/// 没有要解的时候原样返回
pub fn percentDecode(arena: std.mem.Allocator, s: []const u8, plus: bool) error{ BadEncoding, OutOfMemory }![]const u8 {
    if (std.mem.findAny(u8, s, if (plus) "%+" else "%") == null) return s;
    const out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        switch (s[i]) {
            '%' => {
                if (i + 3 > s.len) return error.BadEncoding;
                out[n] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.BadEncoding;
                i += 3;
            },
            else => |c| {
                out[n] = if (plus and c == '+') ' ' else c;
                i += 1;
            },
        }
    }
    return out[0..n];
}

// ───────── 运行期拼条件（table）─────────

/// 白名单里的一个键：名字（结果里的字段名或自己列的键）、编译期降好的表达式、值的类型（请求里的文字按它解析）
pub const Column = struct { name: []const u8, e: orm.Expr, T: type };

/// 请求拼出来的条件、排序和它们的参数；参数序号从 base 起（前端自己的参数后面）。东西都在 arena 里
pub const Extra = struct {
    arena: std.mem.Allocator,
    diag: *sql.Diag,
    base: u16,
    where: std.ArrayList(orm.Expr) = .empty,
    order: std.ArrayList(orm.Order) = .empty,
    vals: std.ArrayList(orm.Value) = .empty,

    fn param(x: *Extra, v: orm.Value) !orm.Expr {
        try x.vals.append(x.arena, v);
        return .{ .param = x.base + @as(u16, @intCast(x.vals.items.len - 1)) };
    }

    fn box(x: *Extra, e: orm.Expr) !*const orm.Expr {
        const p = try x.arena.create(orm.Expr);
        p.* = e;
        return p;
    }

    fn cmp(x: *Extra, op: orm.CmpOp, l: orm.Expr, r: orm.Expr) !orm.Expr {
        return .{ .cmp = .{ .op = op, .l = try x.box(l), .r = try x.box(r) } };
    }

    fn isNull(x: *Extra, e: orm.Expr, negated: bool) !orm.Expr {
        return .{ .is_null = .{ .e = try x.box(e), .negated = negated } };
    }

    fn not(x: *Extra, e: orm.Expr) !orm.Expr {
        return .{ .not = try x.box(e) };
    }

    /// 几个条件的 AND / OR（只有一个时就是它，没有时是 null）
    fn group(x: *Extra, comptime kind: enum { all, any }, items: []const orm.Expr) !?orm.Expr {
        if (items.len == 0) return null;
        if (items.len == 1) return items[0];
        const owned = try x.arena.dupe(orm.Expr, items);
        return if (kind == .all) .{ .all = owned } else .{ .any = owned };
    }
};

/// 表格请求 → 条件和排序。键只认白名单里的；严格模式下不认识的键报错，否则忽略。
pub fn build(comptime filterable: []const Column, comptime sortable: []const Column, r: TableRequest, strict: bool, x: *Extra) !void {
    const can_filter = comptime joinNames(namesOf(filterable));
    for (r.filters) |f| {
        const e = try filterIn(filterable, f, x) orelse if (strict) return fail(x.diag, .{ "cannot filter by '", f.key, "' (allowed: ", can_filter, ")" }) else continue;
        try x.where.append(x.arena, e);
    }
    for (r.searches) |s| {
        const e = try searchFor(filterable, s, x) orelse if (strict) return fail(x.diag, .{ "cannot search by '", s.key, "' (allowed: ", can_filter, ")" }) else continue;
        try x.where.append(x.arena, e);
    }
    if (r.condition) |text| {
        var jd: jsonc.Diagnostic = .{};
        const tree = jsonc.parse(x.arena, text, &jd) catch |err| {
            if (err == error.OutOfMemory) return err;
            return fail(x.diag, .{ "condition must be JSON (the value of ConditionBuilder): ", try x.arena.print("{f}", .{jd}) });
        };
        if (try conditionOf(filterable, tree, strict, x)) |e| try x.where.append(x.arena, e);
    }
    const can_sort = comptime joinNames(namesOf(sortable));
    var it = sortItems(r.sort);
    while (it.next()) |item| {
        if (!item.dir_ok) return fail(x.diag, .{ "unknown sort direction in '", item.raw, "' (use asc or desc)" });
        const found = inline for (sortable) |c| {
            if (std.mem.eql(u8, c.name, item.key)) break c.e;
        } else null;
        const e = found orelse if (strict) return fail(x.diag, .{ "cannot sort by '", item.key, "' (allowed: ", can_sort, ")" }) else continue;
        try x.order.append(x.arena, .{ .e = e, .desc = item.desc });
    }
}

fn namesOf(comptime cols: []const Column) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (cols) |c| out = out ++ &[_][]const u8{c.name};
    return out;
}

/// filter.键：值在其中（一组值的参数，PG 是 `= ANY($n)`，MySQL 展开成 IN）；不在白名单里是 null
fn filterIn(comptime cols: []const Column, f: TableRequest.Values, x: *Extra) !?orm.Expr {
    inline for (cols) |c| if (std.mem.eql(u8, c.name, f.key)) {
        const list = try x.arena.alloc(orm.Value, f.values.len);
        for (list, f.values) |*v, text| v.* = try parseText(c.T, c.name, text, x.diag);
        return try x.cmp(.eq_any, c.e, try x.param(.{ .list = list }));
    };
    return null;
}

/// search.键：文字包含（只用在文字列上；% _ 按字面匹配）
fn searchFor(comptime cols: []const Column, s: TableRequest.Text, x: *Extra) !?orm.Expr {
    inline for (cols) |c| if (std.mem.eql(u8, c.name, s.key)) {
        if (comptime !isText(c.T)) return fail(x.diag, .{ "cannot search by '", c.name, "': it is not a text column" });
        return try x.cmp(.contains, c.e, try x.param(.{ .text = try likeLiteral(x.arena, s.text) }));
    };
    return null;
}

/// 条件树（同组件库 ConditionBuilder 的值）：`{ field, op, value }`，或 `{ all: […] }` / `{ any: […] }` / `{ not: … }`。
/// 没有条件的部分（两端都空的 between、空的 all）是 null
fn conditionOf(comptime cols: []const Column, v: jsonc.Value, strict: bool, x: *Extra) anyerror!?orm.Expr {
    if (v.data != .object) return fail(x.diag, .{"condition: each node must be an object"});
    inline for (.{ "all", "any" }) |kind| if (v.get(kind)) |items| {
        if (items.data != .array) return fail(x.diag, .{ "condition: '", kind, "' must be an array" });
        var out: std.ArrayList(orm.Expr) = .empty;
        for (items.data.array) |item| if (try conditionOf(cols, item, strict, x)) |e| try out.append(x.arena, e);
        return x.group(if (comptime std.mem.eql(u8, kind, "all")) .all else .any, out.items);
    };
    if (v.get("not")) |inner| return if (try conditionOf(cols, inner.*, strict, x)) |e| try x.not(e) else null;
    const field = v.get("field") orelse return fail(x.diag, .{"condition: a node needs field / op, or all / any / not"});
    const op = v.get("op") orelse return fail(x.diag, .{"condition: a node needs op"});
    if (field.data != .string or op.data != .string) return fail(x.diag, .{"condition: field and op must be strings"});
    inline for (cols) |c| if (std.mem.eql(u8, c.name, field.data.string)) return leafOf(c, op.data.string, if (v.get("value")) |p| p.* else null, x);
    if (strict) return fail(x.diag, .{ "cannot filter by '", field.data.string, "' (allowed: ", comptime joinNames(namesOf(cols)), ")" });
    return null;
}

const Op = enum { eq, ne, gt, gte, lt, lte, between, in, notIn, contains, notContains, startsWith, endsWith, exists, empty, isNull, notNull };

fn leafOf(comptime c: Column, op_name: []const u8, value: ?jsonc.Value, x: *Extra) !?orm.Expr {
    const op = std.meta.stringToEnum(Op, op_name) orelse return fail(x.diag, .{ "condition: unknown op '", op_name, "' on '", c.name, "'" });
    const text = comptime isText(c.T);
    switch (op) {
        inline .eq, .ne, .gt, .gte, .lt, .lte => |o| {
            const cmp_op: orm.CmpOp = switch (o) {
                .gte => .ge,
                .lte => .le,
                else => @field(orm.CmpOp, @tagName(o)),
            };
            return try x.cmp(cmp_op, c.e, try x.param(try jsonValue(c, value, x)));
        },
        .between => {
            const pair = if (value) |v| (if (v.data == .array and v.data.array.len == 2) v.data.array else null) else null;
            const ends = pair orelse return fail(x.diag, .{ "condition: between on '", c.name, "' needs [start, end]" });
            var out: [2]orm.Expr = undefined;
            var n: usize = 0;
            for (ends, [_]orm.CmpOp{ .ge, .le }, 0..) |end, cmp_op, k| if (!blank(end)) {
                // 时刻列上只写了日期的一端按整天算（UTC）：结束是「小于第二天 0 点」
                if (comptime orm.Unwrap(c.T) == orm.DateTime) if (end.data == .string and end.data.string.len == 10) {
                    const day = orm.Date.parse(end.data.string) catch return fail(x.diag, .{ "'", c.name, "' expects a date or a time, got '", end.data.string, "'" });
                    const us = (@as(i64, day.days) + @as(i64, @intCast(k))) * std.time.us_per_day;
                    out[n] = try x.cmp(if (k == 0) .ge else .lt, c.e, try x.param(.{ .int = us }));
                    n += 1;
                    continue;
                };
                out[n] = try x.cmp(cmp_op, c.e, try x.param(try jsonValue(c, end, x)));
                n += 1;
            };
            return x.group(.all, out[0..n]);
        },
        .in, .notIn => {
            const items = if (value) |v| (if (v.data == .array) v.data.array else null) else null;
            const list = items orelse return fail(x.diag, .{ "condition: ", op_name, " on '", c.name, "' needs an array of values" });
            const vals = try x.arena.alloc(orm.Value, list.len);
            for (vals, list) |*o, item| o.* = try jsonValue(c, item, x);
            const e = try x.cmp(.eq_any, c.e, try x.param(.{ .list = vals }));
            return if (op == .in) e else try x.not(e);
        },
        .contains, .notContains, .startsWith, .endsWith => {
            if (!text) return fail(x.diag, .{ "condition: ", op_name, " needs a text column; '", c.name, "' is not" });
            // 数字也按文字比（jsonc 保留数字的原文）
            const s = if (value) |v| switch (v.data) {
                .string, .number => |s| s,
                else => null,
            } else null;
            const needle = s orelse return fail(x.diag, .{ "condition: '", c.name, "' expects text to search for" });
            const cmp_op: orm.CmpOp = switch (op) {
                .startsWith => .starts_with,
                .endsWith => .ends_with,
                else => .contains,
            };
            const e = try x.cmp(cmp_op, c.e, try x.param(.{ .text = try likeLiteral(x.arena, needle) }));
            return if (op == .notContains) try x.not(e) else e;
        },
        .isNull, .notNull => return try x.isNull(c.e, op == .notNull),
        // 文字列上空串也算「空」
        .exists => return if (text) try x.group(.all, &[_]orm.Expr{ try x.isNull(c.e, true), try x.cmp(.ne, c.e, .{ .lit = "''" }) }) else try x.isNull(c.e, true),
        .empty => return if (text) try x.group(.any, &[_]orm.Expr{ try x.isNull(c.e, false), try x.cmp(.eq, c.e, .{ .lit = "''" }) }) else try x.isNull(c.e, false),
    }
}

/// between 的一端没填：null 或空串
fn blank(v: jsonc.Value) bool {
    return v.data == .null or (v.data == .string and v.data.string.len == 0);
}

/// JSON 里的值按列的类型读：文字按 parseText；数字按原文转成列的类型（整数列不接受小数）；布尔要是布尔列
fn jsonValue(comptime c: Column, value: ?jsonc.Value, x: *Extra) !orm.Value {
    const U = orm.Unwrap(c.T);
    const v = value orelse return fail(x.diag, .{ "condition: '", c.name, "' needs a value" });
    return switch (v.data) {
        .string => |s| parseTyped(c.T, c.name, s, x),
        .null => .null,
        .number => |n| switch (@typeInfo(U)) {
            .int, .float => parseText(c.T, c.name, n, x.diag),
            else => fail(x.diag, .{ "condition: '", c.name, "' does not take a number" }),
        },
        .bool => |b| if (U == bool) .{ .boolean = b } else fail(x.diag, .{ "condition: '", c.name, "' does not take true / false" }),
        else => fail(x.diag, .{ "condition: '", c.name, "' takes a single value" }),
    };
}

/// 同 parseText，另外认得自己会解析的列类型（有 `parse` 的：时刻、日期、定点小数、uuid …），按它的 toSql 编码
fn parseTyped(comptime T: type, key: []const u8, s: []const u8, x: *Extra) !orm.Value {
    const U = orm.Unwrap(T);
    if (comptime orm.types.isCustom(U) and @hasDecl(U, "parse")) {
        const v = U.parse(s) catch return fail(x.diag, .{ "'", key, "' cannot parse '", s, "'" });
        return v.toSql(x.arena);
    }
    return parseText(T, key, s, x.diag);
}

/// 地址栏里的文字按列的类型读成值：整数、小数、布尔（true / false / 1 / 0）、枚举（成员名）、文字原样
fn parseText(comptime T: type, key: []const u8, s: []const u8, diag: *sql.Diag) Error!orm.Value {
    const U = orm.Unwrap(T);
    switch (@typeInfo(U)) {
        .int => return .{ .int = std.fmt.parseInt(i64, s, 10) catch return fail(diag, .{ "'", key, "' expects an integer, got '", s, "'" }) },
        .float => return .{ .float = std.fmt.parseFloat(f64, s) catch return fail(diag, .{ "'", key, "' expects a number, got '", s, "'" }) },
        .bool => {
            if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "1")) return .{ .boolean = true };
            if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "0")) return .{ .boolean = false };
            return fail(diag, .{ "'", key, "' expects true or false, got '", s, "'" });
        },
        .@"enum" => return if (std.meta.stringToEnum(U, s)) |e| .{ .text = @tagName(e) } else fail(diag, .{ "'", key, "' expects one of ", comptime joinNames(@typeInfo(U).@"enum".field_names), ", got '", s, "'" }),
        else => return if (comptime orm.isString(U)) .{ .text = s } else fail(diag, .{ "cannot filter by '", key, "': its type is not supported" }),
    }
}

fn isText(comptime T: type) bool {
    return orm.isString(orm.Unwrap(T));
}

/// LIKE 的参数按字面匹配：给 \ % _ 前面加反斜杠（PG 和 MySQL 的 LIKE 默认都以反斜杠转义）
fn likeLiteral(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.findAny(u8, s, "\\%_") == null) return s;
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len + 8);
    for (s) |ch| {
        if (ch == '\\' or ch == '%' or ch == '_') try out.append(arena, '\\');
        try out.append(arena, ch);
    }
    return out.items;
}

// ───────── 测试 ─────────

test "表格请求：分页、排序、表头筛选和关键字、百分号解码、其余参数；条数超过上限报错" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: sql.Diag = .{};
    const r = try parseTableRequest(arena, "page=2&pageSize=20&sort=-amount,name&total=368&filter.status=draft&filter.status=paid&filter.kind=" ++
        "&search.supplier=%E5%90%AF%E8%88%AA&keyword=a+b&condition=%7B%22field%22%3A%22amount%22%7D", &diag);
    try std.testing.expectEqual(2, r.page);
    try std.testing.expectEqual(20, r.page_size);
    try std.testing.expectEqualStrings("-amount,name", r.sort);
    try std.testing.expectEqual(368, r.total.?);
    try std.testing.expectEqual(1, r.filters.len);
    try std.testing.expectEqualStrings("status", r.filters[0].key);
    try std.testing.expectEqualStrings("paid", r.filters[0].values[1]);
    try std.testing.expectEqualStrings("启航", r.searches[0].text);
    try std.testing.expectEqualStrings("a b", r.param("keyword").?);
    try std.testing.expectEqualStrings("{\"field\":\"amount\"}", r.condition.?);
    try std.testing.expectError(error.InvalidRequest, parseTableRequest(arena, "pageSize=2001", &diag));
    try std.testing.expectFmt("pageSize must not exceed 2000, got 2001", "{f}", .{diag});
    try std.testing.expectError(error.InvalidRequest, parseTableRequest(arena, "page=0", &diag));
    try std.testing.expectError(error.InvalidRequest, parseTableRequest(arena, "q=%zz", &diag));
}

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
