//! SQL 生成：规划（别名、多对一的隐式 LEFT JOIN、一对多的相关子查询、显式 join）和各库的写法（方言）。
//!
//! 规划器只看 IR 和元数据（orm.zig），同一份代码两个阶段都能跑：
//! - 编译期（`compile` / `compileWrite`）：前端降出的 IR 规划成模板，没有可选部分时整条 SQL 是常量；写错是编译错误。
//! - 运行期（`planSelect` / `planWrite`）：运行期拼出来的 IR（动态排序、条件树），写错是 `error.InvalidQuery` + `Diag`。
//! 两者的差别只在 `List`：编译期用 `++` 拼常量，运行期用分配器。
//!
//! 每条语句按顺序走一遍，写出的片段分成若干部分；顶层的 FROM（含隐式 join）在最后拼，放在列后面。
//! 子查询的 JOIN 要写在它的 WHERE 前面：第一次写子查询时先把它里面走一遍只登记，再写。
//!
//! 模板是一串片段（文字 / 参数位）和若干「部分」；可选条件（搜索表单没填的项）、可空的 limit 是带条件的部分，
//! `render` 按参数值决定写不写，并按方言写参数位（PG 的 `$n`、MySQL 的 `?`）。

const std = @import("std");
const orm = @import("orm.zig");

const Allocator = std.mem.Allocator;
const Expr = orm.Expr;
const Table = orm.Table;
const Rel = orm.Rel;
const Value = orm.Value;

/// 方言在执行器的类型上声明（`pub const dialect: sql.Dialect = .postgres;`），编译期选定。
pub const Dialect = enum {
    /// PostgreSQL：`$n` 参数、`= ANY($1)`、`||` 拼接、RETURNING、ON CONFLICT
    postgres,
    /// MySQL 8.0.19+：`?` 参数、一组值展开成 `IN (?, ?)`、CONCAT、没有 RETURNING、ON DUPLICATE KEY UPDATE（行别名取新值）
    mysql,
};

pub const Seg = union(enum) { text: []const u8, param: u16 };

pub const Template = struct {
    dialect: Dialect,
    segs: []const Seg,
    /// 按顺序写出的部分，每个是 segs 的一段
    parts: []const Part,
    /// 结果列（AS 后面的名字），解码时按它对字段
    columns: []const []const u8,
    /// update / delete：条件全被跳过时拒绝执行
    require_where: bool = false,
    /// 有要按个数展开的一组值（MySQL 的 IN (?, ?)），SQL 文字不固定
    expands: bool = false,
    /// 全部写出时的文字长度（不含参数位）和参数位个数：渲染时一次分配够
    text_len: u32 = 0,
    param_count: u32 = 0,
    /// 没有带条件的部分时整条 SQL 的文字（编译期规划时算好）
    constant: ?[]const u8 = null,
    /// 规划器加的参数（租户条件、自动填的列）要的值，序号是 spec.params + 下标：
    /// 执行器上下文的字段名，或实体上的函数（`@on_insert.字段`）。前端渲染时把这些值接在自己的参数后面
    ctx: []const []const u8 = &.{},

    pub const Part = struct {
        start: u32,
        end: u32,
        /// 顶层 AND 的一项：前面写 WHERE / AND
        where: bool = false,
        /// 实体声明的过滤条件（软删除、租户）：不算作 update / delete 的条件
        filter: bool = false,
        /// 参数值里这一项是 null 时不写
        when: ?u16 = null,
        /// 参数值里这一项不是 null 时不写
        unless: ?u16 = null,
        /// 多行 insert 的 VALUES 那一组：每行写一次（逗号隔开），参数取那一行的值（renderRows）
        repeat: bool = false,
        /// 排序的候选（sortBy）：不直接写，由 sort 部分按选中的顺序写
        choice: bool = false,
        /// 动态排序：写 ` ORDER BY ` 和选中的候选（值是第一个候选在 parts 里的下标）。
        /// 选了哪些在参数值的第 `when` 个里：每个键一个字节，低字节在前，字节 = (候选序号 + 1) << 1 | 倒序（`sortCode`）
        sort: ?u16 = null,
    };
};

/// 规划失败的原因（编译期变成编译错误的文字）。
pub const Diag = struct {
    pieces: [6][]const u8 = @splat(""),
    len: u8 = 0,

    pub fn format(d: Diag, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (d.pieces[0..d.len]) |s| try w.writeAll(s);
    }
};

pub const Error = error{ InvalidQuery, OutOfMemory };

// ───────── 入口 ─────────

/// 编译期规划查询；写错是编译错误。
pub fn compile(comptime spec: orm.SelectSpec, comptime d: Dialect) Template {
    return comptime atComptime(spec, d, planSelect);
}

pub fn compileWrite(comptime spec: orm.WriteSpec, comptime d: Dialect) Template {
    return comptime atComptime(spec, d, planWrite);
}

fn atComptime(comptime spec: anytype, comptime d: Dialect, comptime plan: anytype) Template {
    @setEvalBranchQuota(2_000_000);
    var diag: Diag = .{};
    var t = plan(Allocator.failing, spec, d, &diag) catch |err| switch (err) {
        error.InvalidQuery => {
            var msg: []const u8 = "";
            for (diag.pieces[0..diag.len]) |s| msg = msg ++ s;
            @compileError(msg);
        },
        error.OutOfMemory => unreachable,
    };
    t.constant = constantText(t);
    return t;
}

/// 规划收尾：每个部分里相邻的文字合成一段（规划时一列是 `t0` `.` `name` 三段，合并后渲染少写很多次），
/// 算出 text_len / param_count。编译期用 `++` 拼，运行期在 gpa 里拼。
fn finish(gpa: Allocator, t: *Template) Allocator.Error!void {
    if (@inComptime()) {
        // 编译期写的时候已经按部分合好了（Planner.pending），只算长度
        for (t.parts) |part| {
            if (part.where) t.text_len += " WHERE ".len;
            for (t.segs[part.start..part.end]) |s| switch (s) {
                .text => |x| t.text_len += x.len,
                .param => t.param_count += 1,
            };
        }
        return;
    }
    var segs: List(Seg) = .{};
    var parts: List(Template.Part) = .{};
    var len: usize = 0;
    var params: usize = 0;
    for (t.parts) |part| {
        if (part.where) len += " WHERE ".len;
        var merged = part;
        merged.start = @intCast(segs.items.len);
        var i = part.start;
        while (i < part.end) {
            const s = t.segs[i];
            if (s == .param) {
                params += 1;
                try segs.append(gpa, s);
                i += 1;
                continue;
            }
            var j = i;
            var run: usize = 0;
            while (j < part.end and t.segs[j] == .text) : (j += 1) run += t.segs[j].text.len;
            len += run;
            try segs.append(gpa, .{ .text = try concat(gpa, t.segs[i..j], run) });
            i = j;
        }
        merged.end = @intCast(segs.items.len);
        try parts.append(gpa, merged);
    }
    t.segs = try segs.finish(gpa);
    t.parts = try parts.finish(gpa);
    t.text_len = @intCast(len);
    t.param_count = @intCast(params);
}

fn concat(gpa: Allocator, segs: []const Seg, len: usize) Allocator.Error![]const u8 {
    if (segs.len == 1) return segs[0].text;
    if (@inComptime()) {
        var pieces: [segs.len][]const u8 = undefined;
        for (segs, &pieces) |x, *s| s.* = x.text;
        return join(&pieces);
    }
    const out = try gpa.alloc(u8, len);
    var at: usize = 0;
    for (segs) |x| {
        @memcpy(out[at..][0..x.text.len], x.text);
        at += x.text.len;
    }
    return out;
}

/// 运行期规划查询。gpa 要是 arena：模板和规划时的临时列表都在里面，和渲染结果一起释放。
pub fn planSelect(gpa: Allocator, spec: orm.SelectSpec, d: Dialect, diag: *Diag) Error!Template {
    var p: Planner = .{ .gpa = gpa, .d = d, .filters = spec.filters, .ctx_base = spec.params, .diag = diag, .kind = spec.scope_kind };
    defer p.deinit();
    @setEvalBranchQuota(2_000_000);
    var t = try selectTemplate(&p, &spec);
    t.ctx = try p.ctx.finish(gpa);
    try finish(gpa, &t);
    return t;
}

/// 一条 SELECT 的模板（还没合并片段）：顶层的查询和 in(子查询) / 标量子查询共用
fn selectTemplate(p: *Planner, spec: *const orm.SelectSpec) Error!Template {
    try noWindow(p, spec.where, "where");
    try noWindow(p, spec.having, "having");
    try noWindow(p, spec.group_by, "groupBy");
    _ = try p.addScope(spec.root_scope, spec.table, spec.via);
    for (spec.joins, 0..) |j, i| {
        if (j.scope.len == 0 or j.scope[0] == '/') return p.fail(.{"a joined table needs its own name: refs.post.as(\"p\")"});
        for (spec.joins[0..i]) |other| if (std.mem.eql(u8, other.scope, j.scope)) return p.fail(.{ "table name '", j.scope, "' is joined twice" });
        if (j.on.len == 0 and j.kind != .cross) return p.fail(.{ "join '", j.scope, "' needs an ON condition" });
        if (j.on.len > 0 and j.kind == .cross) return p.fail(.{ "cross join '", j.scope, "' takes no ON condition; put the conditions in where" });
        _ = try p.addScope(j.scope, j.table, null);
    }
    p.top_scopes = @intCast(p.scopes.items.len);
    var out: SelectOut = .{};
    try selectPass(p, spec, &out);
    return p.finishSelect(spec, &out);
}

/// 运行期规划增删改。
pub fn planWrite(gpa: Allocator, spec: orm.WriteSpec, d: Dialect, diag: *Diag) Error!Template {
    var p: Planner = .{ .gpa = gpa, .d = d, .filters = spec.filters, .ctx_base = spec.params, .diag = diag };
    p.kind = switch (spec.kind) {
        .insert, .update => .update,
        .delete => .delete,
    };
    defer p.deinit();
    _ = try p.addScope("", spec.table, null);
    var out: WriteOut = .{};
    try writePass(&p, &spec, &out);
    var parts: List(Template.Part) = .{};
    try parts.append(gpa, out.head);
    if (out.row) |r| try parts.append(gpa, r);
    for (out.where.items) |w| try parts.append(gpa, w);
    try parts.append(gpa, out.tail);
    var t: Template = .{
        .dialect = d,
        .segs = try p.segs.finish(gpa),
        .parts = try parts.finish(gpa),
        .columns = if (d == .mysql) &.{} else spec.returning,
        .require_where = spec.kind != .insert,
        .expands = p.expands,
        .ctx = try p.ctx.finish(gpa),
    };
    try finish(gpa, &t);
    return t;
}

// ───────── 渲染 ─────────

/// 一条渲染好的语句：SQL 文字和按顺序的参数。
pub const Statement = struct { sql: []const u8, params: []const Value };

/// 按模板写出 SQL：`vals` 是参数值（前端按 Src 取出来的，Expr 里的序号指它），带条件的部分按它决定写不写。
/// 结果在 gpa 里（常量 SQL 不复制）。
pub fn render(gpa: Allocator, t: Template, vals: []const Value) !Statement {
    return renderParts(gpa, t, vals, null);
}

/// 多行 insert：`rows` 是每行的参数值（按同一组 Src 取的），VALUES 的那一组每行写一次。至少要有一行。
pub fn renderRows(gpa: Allocator, t: Template, rows: []const []const Value) !Statement {
    if (rows.len == 0) return error.NoRows;
    return renderParts(gpa, t, rows[0], rows);
}

fn renderParts(gpa: Allocator, t: Template, vals: []const Value, rows: ?[]const []const Value) !Statement {
    const n_rows = if (rows) |r| r.len else 1;
    var params: std.ArrayList(Value) = try .initCapacity(gpa, t.param_count * n_rows);
    if (t.constant) |text| {
        for (t.parts) |part| for (t.segs[part.start..part.end]) |s| if (s == .param) params.appendAssumeCapacity(vals[s.param]);
        return .{ .sql = text, .params = params.items };
    }
    // 参数位按最长的 `$65535` 算；MySQL 展开的一组值超出时再增长
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, (t.text_len + 6 * t.param_count) * n_rows);
    const w = &out.writer;
    var first_where = true;
    var conds = false;
    for (t.parts) |part| {
        if (part.choice) continue;
        if (part.when) |i| if (vals[i] == .null) continue;
        if (part.unless) |i| if (vals[i] != .null) continue;
        if (part.sort) |first| {
            try w.writeAll(" ORDER BY ");
            var code: u64 = @bitCast(vals[part.when.?].int);
            var k: usize = 0;
            while (code != 0) : (code >>= 8) {
                const b: u8 = @truncate(code);
                if (k > 0) try w.writeAll(", ");
                k += 1;
                const c = t.parts[first + (b >> 1) - 1];
                for (t.segs[c.start..c.end]) |s| switch (s) {
                    .text => |x| try w.writeAll(x),
                    .param => |i| try writeParam(gpa, t.dialect, w, &params, vals[i]),
                };
                if (b & 1 != 0) try w.writeAll(" DESC");
            }
            continue;
        }
        if (part.where) {
            try w.writeAll(if (first_where) " WHERE " else " AND ");
            first_where = false;
            conds = conds or !part.filter;
        }
        const each = if (part.repeat) rows orelse &.{vals} else &.{vals};
        for (each, 0..) |row_vals, k| {
            if (k > 0) try w.writeAll(", ");
            for (t.segs[part.start..part.end]) |s| switch (s) {
                .text => |x| try w.writeAll(x),
                .param => |i| try writeParam(gpa, t.dialect, w, &params, row_vals[i]),
            };
        }
    }
    // update / delete 的条件全被跳过：等于改全表（只剩过滤条件也是），拒绝（同 easy-query-ts）
    if (t.require_where and !conds) return error.UnconditionalWrite;
    return .{ .sql = out.written(), .params = params.items };
}

/// 动态排序选中的键打成一个整数（最多 8 个键、126 个候选）：第 k 个键在第 k 个字节
pub const max_sort_choices = 126;
pub const max_sort_keys = 8;

pub fn sortCode(code: u64, k: u3, choice: u8, desc: bool) u64 {
    const b: u64 = (@as(u64, choice) + 1) << 1 | @intFromBool(desc);
    return code | b << (@as(u6, k) * 8);
}

fn writeParam(gpa: Allocator, d: Dialect, w: *std.Io.Writer, params: *std.ArrayList(Value), v: Value) !void {
    switch (d) {
        .postgres => {
            try params.append(gpa, v);
            try w.print("${d}", .{params.items.len});
        },
        .mysql => if (v == .list) {
            // 一组值展开成 ?, ?, …；空的是 NULL（IN (NULL) 什么都不匹配，IN () 是语法错误）
            if (v.list.len == 0) try w.writeAll("NULL");
            for (v.list, 0..) |x, i| {
                try w.writeAll(if (i == 0) "?" else ", ?");
                try params.append(gpa, x);
            }
        } else {
            try w.writeAll("?");
            try params.append(gpa, v);
        },
    }
}

/// 没有带条件的部分、也没有要展开的一组值时，整条 SQL 在编译期就定了。
fn constantText(comptime t: Template) ?[]const u8 {
    if (t.expands) return null;
    for (t.parts) |part| if (part.when != null or part.unless != null or part.repeat) return null;
    var pieces: [2 * t.parts.len + t.segs.len][]const u8 = undefined;
    var k: usize = 0;
    var n: u32 = 0;
    var first_where = true;
    var conds = false;
    for (t.parts) |part| {
        if (part.where) {
            pieces[k] = if (first_where) " WHERE " else " AND ";
            k += 1;
            first_where = false;
            conds = conds or !part.filter;
        }
        for (t.segs[part.start..part.end]) |seg| {
            pieces[k] = switch (seg) {
                .text => |x| x,
                .param => blk: {
                    n += 1;
                    break :blk switch (t.dialect) {
                        .postgres => "$" ++ digits(n),
                        .mysql => "?",
                    };
                },
            };
            k += 1;
        }
    }
    if (t.require_where and !conds) return null;
    return join(pieces[0..k]);
}

/// 编译期把一组字符串拼成一个：先算总长度、在刚好那么大的数组里就地复制。
/// 编译期的 `++` 每次都把已有的内容复制一遍（每个元素约 1 µs），逐段 `++` 是平方级的。
fn join(comptime pieces: []const []const u8) []const u8 {
    comptime {
        var len: usize = 0;
        for (pieces) |s| len += s.len;
        var buf: [len]u8 = undefined;
        var at: usize = 0;
        for (pieces) |s| {
            @memcpy(buf[at..][0..s.len], s);
            at += s.len;
        }
        const out = buf;
        return &out;
    }
}

/// 编译期的十进制（std.fmt.comptimePrint 一次约 2 ms）
fn digits(comptime n: u32) []const u8 {
    comptime {
        if (n < 10) return &[_]u8{'0' + n};
        return digits(n / 10) ++ &[_]u8{'0' + n % 10};
    }
}

// ───────── 规划器 ─────────

/// 编译期和运行期都能用的增长列表：编译期用 `++` 拼出常量，运行期用分配器。
fn List(comptime T: type) type {
    return struct {
        items: []const T = &.{},
        buf: std.ArrayList(T) = .empty,

        const Self = @This();

        fn append(self: *Self, gpa: Allocator, x: T) Allocator.Error!void {
            if (@inComptime()) {
                self.items = self.items ++ &[_]T{x};
            } else {
                try self.buf.append(gpa, x);
                self.items = self.buf.items;
            }
        }

        /// 交出去的结果（运行期收缩到实际长度，之后这个列表不再用）
        fn finish(self: *Self, gpa: Allocator) Allocator.Error![]const T {
            if (@inComptime()) return self.items;
            const out = try self.buf.toOwnedSlice(gpa);
            self.items = &.{};
            return out;
        }

        fn deinit(self: *Self, gpa: Allocator) void {
            if (!@inComptime()) self.buf.deinit(gpa);
        }
    };
}

/// 一张表在语句里的一次出现：根表、显式 join 的表、一对多子查询的表。
const Scope = struct {
    key: []const u8,
    table: *const Table,
    alias: u16,
    /// 多对多的元素：中间表经这个关系进来
    via: ?*const Rel = null,
    via_alias: u16 = 0,
};

// 元数据的查找。编译期交给只收编译期参数的函数：Zig 记住每组参数的结果，同样的查找只算一次
// （编译期的函数调用很贵：逐个字段 std.mem.eql 的线性查找曾占掉规划耗时的一半以上）。运行期直接找。

inline fn findColumn(t: *const Table, field: []const u8) ?[]const u8 {
    if (@inComptime()) return columnMemo(t, field);
    return t.column(field);
}

fn columnMemo(comptime t: *const Table, comptime field: []const u8) ?[]const u8 {
    return t.column(field);
}

inline fn findField(t: *const Table, field: []const u8) ?orm.Field {
    if (@inComptime()) return fieldMemo(t, field);
    return fieldOf(t, field);
}

fn fieldMemo(comptime t: *const Table, comptime field: []const u8) ?orm.Field {
    return fieldOf(t, field);
}

inline fn findRel(t: *const Table, name: []const u8) ?*const Rel {
    if (@inComptime()) return relMemo(t, name);
    return t.relation(name);
}

fn relMemo(comptime t: *const Table, comptime name: []const u8) ?*const Rel {
    return t.relation(name);
}

/// 沿多对一路径走的结果：到达的表，或者在哪张表上哪个关系不存在 / 是一对多
const Walk = union(enum) {
    table: *const Table,
    missing: struct { t: *const Table, name: []const u8 },
    to_many: struct { t: *const Table, name: []const u8 },
};

inline fn walk(t: *const Table, path: []const u8) Walk {
    if (@inComptime()) return walkMemo(t, path);
    return walkPath(t, path);
}

fn walkMemo(comptime t: *const Table, comptime path: []const u8) Walk {
    return walkPath(t, path);
}

fn walkPath(root: *const Table, path: []const u8) Walk {
    var t = root;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |name| {
        if (name.len == 0) continue;
        const rel = t.relation(name) orelse return .{ .missing = .{ .t = t, .name = name } };
        if (rel.kind != .one) return .{ .to_many = .{ .t = t, .name = name } };
        t = rel.target;
    }
    return .{ .table = t };
}

/// 多对一路径的隐式 LEFT JOIN（不改变行数）。
const Join = struct { scope: u16, path: []const u8, alias: u16, parent_alias: u16, rel: *const Rel };

/// 分组 join（groupJoin）：外层作用域 scope 的一个对多导航（同样的 where）→ 一个分组的派生表
const GroupJoin = struct { scope: u16, outer_alias: u16, sub: orm.Sub, rel: *const Rel, alias: u16 };
/// 分组 join 里的一个聚合：第 join 个分组 join 的第 index 列（a0、a1…）
const GroupAgg = struct { join: u16, index: u16, op: orm.AggOp, arg: ?*const Expr, filter: []const Expr };

const group_keys = [_][]const u8{ "g0", "g1", "g2", "g3" };
const group_aggs = [_][]const u8{ "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10", "a11", "a12", "a13", "a14", "a15" };

const Range = struct { start: u32, end: u32 };

const max_aliases = 64;
/// perGroup 外层排序用的隐藏列
const order_names = [_][]const u8{ "__o0", "__o1", "__o2", "__o3", "__o4", "__o5", "__o6", "__o7" };
const alias_names: [max_aliases][]const u8 = blk: {
    // 不用 comptimePrint：64 次格式化在编译期要 130 ms
    var out: [max_aliases][]const u8 = undefined;
    for (&out, 0..) |*a, i| a.* = if (i < 10) "t" ++ [_]u8{'0' + i} else "t" ++ [_]u8{ '0' + i / 10, '0' + i % 10 };
    break :blk out;
};
/// `t0.`：列引用最多，少写一段（编译期每写一段都不便宜）
const alias_dots: [max_aliases][]const u8 = blk: {
    var out: [max_aliases][]const u8 = undefined;
    for (&out, alias_names) |*a, n| a.* = n ++ ".";
    break :blk out;
};

const SelectOut = struct {
    ons: List(Range) = .{},
    cols: Range = undefined,
    names: List([]const u8) = .{},
    where: List(Template.Part) = .{},
    tail: List(Template.Part) = .{},
};

const WriteOut = struct {
    head: Template.Part = undefined,
    /// insert 的 VALUES (…)
    row: ?Template.Part = null,
    where: List(Template.Part) = .{},
    tail: Template.Part = undefined,
};

const Planner = struct {
    gpa: Allocator,
    d: Dialect,
    filters: orm.Filters,
    /// 上下文参数从这个序号起（前端的参数个数）
    ctx_base: u16 = 0,
    diag: *Diag,
    /// false：只登记（分配别名、记下 join 和子查询），不写片段。只在子查询写之前临时关掉（见 sub）
    emit: bool = true,
    segs: List(Seg) = .{},
    scopes: List(Scope) = .{},
    joins: List(Join) = .{},
    /// 当前可见的作用域（scopes 的下标），内层在后
    stack: [16]u16 = undefined,
    depth: u8 = 0,
    /// 下一个子查询取回 scopes 里的第几个（等于 scopes 的长度时新建）
    next_sub: u16 = 0,
    next_alias: u16 = 0,
    expands: bool = false,
    /// 编译期：还没放进 segs 的连续文字。放的时候一次拼成一段（`join`），免得每写一小段就复制一遍整个列表
    pending: []const []const u8 = &.{},
    /// 用到的上下文参数（Template.ctx）
    ctx: List([]const u8) = .{},
    /// 语句的种类（data_scope 按它取条件）
    kind: orm.StatementKind = .select,
    /// 正在写 data_scope 的条件时：self_scope 的列写成这个别名、在这张表里找列名
    self_alias: u16 = 0,
    self_table: ?*const Table = null,
    /// 正在写关系的任意条件时：owner_scope 的列写成这个别名、在这张表里找列名
    owner_alias: u16 = 0,
    owner_table: ?*const Table = null,
    /// 根表和显式 join 的表是 scopes 的前几个（groupJoin 只能挂在它们上）
    top_scopes: u16 = 1,
    group_joins: List(GroupJoin) = .{},
    group_aggs: List(GroupAgg) = .{},

    fn deinit(p: *Planner) void {
        p.ctx.deinit(p.gpa);
        p.scopes.deinit(p.gpa);
        p.joins.deinit(p.gpa);
        p.segs.deinit(p.gpa);
        p.group_joins.deinit(p.gpa);
        p.group_aggs.deinit(p.gpa);
    }

    fn fail(p: *Planner, pieces: anytype) Error {
        inline for (pieces, 0..) |s, i| p.diag.pieces[i] = s;
        p.diag.len = pieces.len;
        return error.InvalidQuery;
    }

    // ── 写片段（只登记时不写）──

    inline fn text(p: *Planner, s: []const u8) Error!void {
        if (!p.emit) return;
        if (@inComptime()) {
            p.pending = p.pending ++ &[_][]const u8{s};
        } else {
            try p.segs.append(p.gpa, .{ .text = s });
        }
    }

    inline fn param(p: *Planner, i: u16) Error!void {
        if (!p.emit) return;
        p.flush();
        try p.segs.append(p.gpa, .{ .param = i });
    }

    inline fn flush(p: *Planner) void {
        if (@inComptime()) if (p.pending.len > 0) {
            p.segs.items = p.segs.items ++ &[_]Seg{.{ .text = join(p.pending) }};
            p.pending = &.{};
        };
    }

    inline fn texts(p: *Planner, pieces: anytype) Error!void {
        if (!p.emit) return;
        inline for (pieces) |s| try p.text(s);
    }

    inline fn alias(p: *Planner, a: u16) Error!void {
        if (p.emit) try p.text(alias_names[a]);
    }

    /// `别名.列`
    inline fn qualified(p: *Planner, a: u16, col_name: []const u8) Error!void {
        if (p.emit) try p.texts(.{ alias_dots[a], col_name });
    }

    inline fn mark(p: *Planner) u32 {
        p.flush();
        return @intCast(p.segs.items.len);
    }

    inline fn range(p: *Planner, start: u32) Range {
        return .{ .start = start, .end = p.mark() };
    }

    inline fn part(p: *Planner, start: u32) Template.Part {
        return .{ .start = start, .end = p.mark() };
    }

    // ── 作用域 ──

    inline fn newAlias(p: *Planner) Error!u16 {
        if (p.next_alias == max_aliases) return p.fail(.{"too many tables in one statement"});
        p.next_alias += 1;
        return p.next_alias - 1;
    }

    /// 新的作用域（并放进可见的栈）；via 是多对多关系时同时给中间表一个别名
    fn addScope(p: *Planner, key: []const u8, table: *const Table, via: ?*const Rel) Error!u16 {
        var s: Scope = .{ .key = key, .table = table, .alias = try p.newAlias(), .via = via };
        if (via) |r| if (r.via() != .none) {
            s.via_alias = try p.newAlias();
        };
        try p.scopes.append(p.gpa, s);
        const i: u16 = @intCast(p.scopes.items.len - 1);
        try p.push(i);
        p.next_sub = @intCast(p.scopes.items.len);
        return i;
    }

    /// 子查询的作用域。写的时候，外层子查询先登记过的（见 sub）按出现的顺序取回（登记和写走的是同一段代码，顺序一致）；
    /// 其余情况新建。fresh：新建的，写之前要先登记它里面的 JOIN。
    fn openSub(p: *Planner, key: []const u8, table: *const Table, via: ?*const Rel) Error!struct { u16, bool } {
        if (p.emit and p.next_sub < p.scopes.items.len) {
            const i = p.next_sub;
            p.next_sub += 1;
            try p.push(i);
            return .{ i, false };
        }
        var s: Scope = .{ .key = key, .table = table, .alias = try p.newAlias(), .via = via };
        if (via) |r| if (r.via() != .none) {
            s.via_alias = try p.newAlias();
        };
        try p.scopes.append(p.gpa, s);
        const i: u16 = @intCast(p.scopes.items.len - 1);
        try p.push(i);
        p.next_sub = @intCast(p.scopes.items.len);
        return .{ i, true };
    }

    inline fn push(p: *Planner, i: u16) Error!void {
        if (p.depth == p.stack.len) return p.fail(.{"subqueries are nested too deeply"});
        p.stack[p.depth] = i;
        p.depth += 1;
    }

    inline fn findScope(p: *Planner, key: []const u8) Error!u16 {
        var i = p.depth;
        while (i > 0) {
            i -= 1;
            const s = p.stack[i];
            if (std.mem.eql(u8, p.scopes.items[s].key, key)) return s;
        }
        return p.fail(.{ "column refers to scope '", key, "' which is not part of this statement" });
    }

    /// 沿多对一路径走到的表
    inline fn tableAt(p: *Planner, si: u16, path: []const u8) Error!*const Table {
        return switch (walk(p.scopes.items[si].table, path)) {
            .table => |t| t,
            .missing => |m| p.fail(.{ m.t.entity, " has no relation '", m.name, "'" }),
            .to_many => |m| p.fail(.{ "'", m.name, "' is a to-many relation of ", m.t.entity, "; use any / none / count" }),
        };
    }

    inline fn relation(p: *Planner, t: *const Table, name: []const u8) Error!*const Rel {
        return findRel(t, name) orelse p.fail(.{ t.entity, " has no relation '", name, "'" });
    }

    /// 多对一路径的别名；第一次用到时加一个 LEFT JOIN
    fn pathAlias(p: *Planner, si: u16, path: []const u8) Error!u16 {
        if (path.len == 0) return p.scopes.items[si].alias;
        for (p.joins.items) |j| if (j.scope == si and std.mem.eql(u8, j.path, path)) return j.alias;
        const dot = std.mem.findScalarLast(u8, path, '.');
        const parent = if (dot) |d| path[0..d] else "";
        const name = if (dot) |d| path[d + 1 ..] else path;
        const parent_alias = try p.pathAlias(si, parent);
        const rel = try p.relation(try p.tableAt(si, parent), name);
        if (rel.kind != .one) return p.fail(.{ "'", name, "' is a to-many relation; use any / none / count" });
        const a = try p.newAlias();
        try p.joins.append(p.gpa, .{ .scope = si, .path = path, .alias = a, .parent_alias = parent_alias, .rel = rel });
        return a;
    }

    /// 一个作用域的隐式 join（按加入的顺序，父路径在前），再是挂在它上的分组 join
    fn implicitJoins(p: *Planner, si: u16) Error!void {
        for (p.joins.items) |j| if (j.scope == si) {
            const rel = j.rel;
            // required：一定有目标，内连接（没有目标的行被过滤）
            try p.text(if (rel.required) " INNER JOIN " else " LEFT JOIN ");
            if (rel.pick) |pk| try p.pickTable(rel, pk) else try p.texts(.{ rel.target.name, " " });
            try p.alias(j.alias);
            try p.text(" ON ");
            try p.relCond(rel, j.alias, j.parent_alias);
            if (rel.pick != null) {
                try p.text(" AND ");
                try p.qualified(j.alias, "eq_rn = 1");
            } else {
                // 过滤条件放进 ON：放 WHERE 会把关联不上的主表行也滤掉
                try p.filterCondsWith(rel.target, j.alias, " AND ", rel.filters);
            }
        };
        try p.groupJoins(si);
    }

    /// oneOfMany 的派生表：目标表的行加一列编号（按关联列分组、按 order 排，排序相同时按主键），过滤条件和 where 在编号之前
    fn pickTable(p: *Planner, rel: *const Rel, pk: Rel.Pick) Error!void {
        const t = rel.target;
        const d = try p.newAlias();
        try p.text("(SELECT ");
        try p.alias(d);
        try p.text(".*, ROW_NUMBER() OVER (PARTITION BY ");
        for (rel.to, 0..) |c, i| {
            if (i > 0) try p.text(", ");
            try p.qualified(d, c);
        }
        try p.text(" ORDER BY ");
        const saved = .{ p.self_alias, p.self_table };
        p.self_alias = d;
        p.self_table = t;
        defer p.self_alias, p.self_table = saved;
        var by_key = false;
        for (pk.order, 0..) |o, i| {
            if (i > 0) try p.text(", ");
            try p.order(o);
            if (o.e == .col and t.key.len == 1) if (findColumn(t, o.e.col.field)) |c| {
                by_key = by_key or std.mem.eql(u8, c, t.key[0]);
            };
        }
        // 排序相同时按主键定下一条（已经按主键排时不重复写）
        if (!by_key) for (t.key) |c| {
            try p.text(", ");
            try p.qualified(d, c);
        };
        try p.texts(.{ ") AS eq_rn FROM ", t.name, " " });
        try p.alias(d);
        var first = !(try p.filterItems(t, d, " WHERE ", rel.filters));
        if (pk.where) |w| {
            try p.text(if (first) " WHERE " else " AND ");
            first = false;
            try p.andItem(w);
        }
        try p.text(") ");
    }

    /// 关系两端怎么对上：目标表在别名 t、声明关系的表在别名 o；再加关系上固定的 where
    fn relCond(p: *Planner, rel: *const Rel, t: u16, o: u16) Error!void {
        if (rel.legs.len > 0) {
            try p.pathCond(rel.owner, rel.legs, t, o);
        } else if (rel.on) |e| {
            const saved = .{ p.self_alias, p.self_table, p.owner_alias, p.owner_table };
            p.self_alias = t;
            p.self_table = rel.target;
            p.owner_alias = o;
            p.owner_table = rel.owner;
            defer p.self_alias, p.self_table, p.owner_alias, p.owner_table = saved;
            try p.andItem(e);
        } else if (rel.through) |j| {
            // 多对多当成一个条件（直达关系经过它时）：中间表里有这一对
            const a = try p.newAlias();
            try p.texts(.{ "EXISTS (SELECT 1 FROM ", j.name, " " });
            try p.alias(a);
            try p.text(" WHERE ");
            try p.pairs(a, rel.through_to, t, rel.to);
            try p.text(" AND ");
            try p.pairs(a, rel.through_from, o, rel.from);
            try p.filterConds(j, a, " AND ");
            try p.text(")");
        } else try p.pairs(t, rel.to, o, rel.from);
        if (rel.where) |w| {
            try p.text(" AND ");
            try p.selfCond(rel.target, t, w);
        }
    }

    /// 直达关系：一段段走，中间的表各套一层 EXISTS（经几条路径到同一行也只算一次），中间的表也加过滤条件
    fn pathCond(p: *Planner, from: *const Table, legs: []const []const u8, t: u16, o: u16) Error!void {
        const rel = try p.relation(from, legs[0]);
        if (legs.len == 1) return p.relCond(rel, t, o);
        const a = try p.newAlias();
        try p.texts(.{ "EXISTS (SELECT 1 FROM ", rel.target.name, " " });
        try p.alias(a);
        try p.text(" WHERE ");
        try p.relCond(rel, a, o);
        try p.filterCondsWith(rel.target, a, " AND ", rel.filters);
        try p.text(" AND ");
        try p.pathCond(rel.target, legs[1..], t, a);
        try p.text(")");
    }

    /// `a.x1 = b.y1 AND a.x2 = b.y2`（复合键逐列比较）
    fn pairs(p: *Planner, a: u16, xs: []const []const u8, b: u16, ys: []const []const u8) Error!void {
        for (xs, ys, 0..) |x, y, i| {
            if (i > 0) try p.text(" AND ");
            try p.qualified(a, x);
            try p.text(" = ");
            try p.qualified(b, y);
        }
    }

    /// 第二条查询、分组 join 里的父键：内侧在哪个别名的哪几列、外侧（声明关系的表）是哪几列
    fn parentKey(rel: *const Rel, s: Scope) struct { alias: u16, inner: []const []const u8, outer: []const []const u8 } {
        return switch (rel.via()) {
            .none => .{ .alias = s.alias, .inner = rel.to, .outer = rel.from },
            .through => .{ .alias = s.via_alias, .inner = rel.through_from, .outer = rel.from },
            .owner => .{ .alias = s.via_alias, .inner = rel.owner.key, .outer = rel.owner.key },
        };
    }

    /// 分组 join 的聚合：登记（同一个导航、同样的 where 共用一个分组 join，同样的聚合共用一列），写出对它的引用
    fn groupAgg(p: *Planner, op: orm.AggOp, s: orm.Sub, arg: ?*const Expr, filter: []const Expr) Error!void {
        const oi = try p.findScope(s.outer_scope);
        if (oi >= p.top_scopes) return p.fail(.{"groupJoin is only supported on the query's own tables, not inside a subquery"});
        const outer_alias = try p.pathAlias(oi, s.outer_path);
        const rel = try p.relation(try p.tableAt(oi, s.outer_path), s.relation);
        if (rel.kind != .many) return p.fail(.{ "'", s.relation, "' is a to-one relation; groupJoin needs a to-many navigation" });
        if (rel.owner.key.len > group_keys.len or rel.from.len > group_keys.len) return p.fail(.{"groupJoin: at most 4 key columns"});
        const g: u16 = for (p.group_joins.items, 0..) |gj, i| {
            if (gj.scope == oi and gj.outer_alias == outer_alias and std.mem.eql(u8, gj.sub.relation, s.relation) and deepEql(orm.Sub, gj.sub, s)) break @intCast(i);
        } else blk: {
            try p.group_joins.append(p.gpa, .{ .scope = oi, .outer_alias = outer_alias, .sub = s, .rel = rel, .alias = try p.newAlias() });
            break :blk @intCast(p.group_joins.items.len - 1);
        };
        const k: u16 = for (p.group_aggs.items) |a| {
            if (a.join == g and a.op == op and deepEql(?*const Expr, a.arg, arg) and deepEql([]const Expr, a.filter, filter)) break a.index;
        } else blk: {
            var n: u16 = 0;
            for (p.group_aggs.items) |a| n += @intFromBool(a.join == g);
            if (n == group_aggs.len) return p.fail(.{"groupJoin: at most 16 aggregates on one navigation"});
            try p.group_aggs.append(p.gpa, .{ .join = g, .index = n, .op = op, .arg = arg, .filter = filter });
            break :blk n;
        };
        const a = p.group_joins.items[g].alias;
        // 没有子项时 LEFT JOIN 得到 NULL：个数要是 0
        const counting = op == .count or op == .count_distinct;
        if (counting) try p.text("COALESCE(");
        try p.qualified(a, group_aggs[k]);
        if (counting) try p.text(", 0)");
    }

    /// 挂在作用域 si 上的分组 join：`LEFT JOIN (SELECT 父键 AS g0, 聚合 AS a0… FROM 子表 … WHERE … GROUP BY 父键) 别名 ON 别名.g0 = 外层.列`
    fn groupJoins(p: *Planner, si: u16) Error!void {
        var g: u16 = 0;
        while (g < p.group_joins.items.len) : (g += 1) {
            const gj = p.group_joins.items[g];
            if (gj.scope != si) continue;
            const rel = gj.rel;
            const via: ?*const Rel = if (rel.via() != .none) rel else null;
            const inner = try p.addScope(gj.sub.scope, rel.target, via);
            const sc = p.scopes.items[inner];
            // 先只登记一遍（里面的多对一 JOIN、子查询），再写（同 sub）
            p.emit = false;
            for (p.group_aggs.items) |a| if (a.join == g) {
                if (a.arg) |x| try p.expr(x.*);
                for (a.filter) |x| try p.andItem(x);
            };
            for (gj.sub.cond) |x| try p.andItem(x);
            p.emit = true;
            p.next_sub = inner + 1;
            const key = parentKey(rel, sc);
            try p.text(" LEFT JOIN (SELECT ");
            for (key.inner, 0..) |c, i| {
                if (i > 0) try p.text(", ");
                try p.qualified(key.alias, c);
                try p.texts(.{ " AS ", group_keys[i] });
            }
            for (p.group_aggs.items) |a| if (a.join == g) {
                try p.text(", ");
                try p.aggCall(a.op, a.arg);
                if (a.filter.len > 0) {
                    try p.text(" FILTER (WHERE ");
                    try p.list(a.filter, " AND ", .any);
                    try p.text(")");
                }
                try p.texts(.{ " AS ", group_aggs[a.index] });
            };
            try p.text(" FROM ");
            try p.tableRef(inner);
            try p.implicitJoins(inner);
            var first = !(try p.filterItems(rel.target, sc.alias, " WHERE ", rel.filters.both(gj.sub.filters)));
            if (rel.where) |w| if (rel.via() != .owner) {
                try p.text(if (first) " WHERE " else " AND ");
                first = false;
                try p.selfCond(rel.target, sc.alias, w);
            };
            for (gj.sub.cond) |x| {
                try p.text(if (first) " WHERE " else " AND ");
                first = false;
                try p.andItem(x);
            }
            for (key.inner, 0..) |c, i| {
                try p.text(if (i == 0) " GROUP BY " else ", ");
                try p.qualified(key.alias, c);
            }
            try p.text(") ");
            try p.alias(gj.alias);
            try p.text(" ON ");
            for (key.outer, 0..) |c, i| {
                if (i > 0) try p.text(" AND ");
                try p.qualified(gj.alias, group_keys[i]);
                try p.text(" = ");
                try p.qualified(gj.outer_alias, c);
            }
            p.depth -= 1;
        }
    }

    /// 实体声明的过滤条件，每项前面写 prefix：`别名.软删除列 IS NULL`、`别名.租户列 = $上下文`
    fn filterConds(p: *Planner, t: *const Table, a: u16, prefix: []const u8) Error!void {
        _ = try p.filterItems(t, a, prefix, .{});
    }

    /// 同 filterConds，另外关掉 mask 里关掉的（关系、导航、join 上的开关）
    fn filterCondsWith(p: *Planner, t: *const Table, a: u16, prefix: []const u8, mask: orm.Filters) Error!void {
        _ = try p.filterItems(t, a, prefix, mask);
    }

    /// 过滤条件逐项写：第一项前面写 first，之后写 " AND "（first 是 " AND " 时就是每项都写）；返回写了没有
    fn filterItems(p: *Planner, t: *const Table, a: u16, first: []const u8, mask: orm.Filters) Error!bool {
        const saved = p.filters;
        p.filters = p.filters.both(mask);
        defer p.filters = saved;
        var n: u8 = 0;
        if (p.filters.soft_delete) if (t.soft_delete) |sd| {
            try p.text(if (n == 0) first else " AND ");
            n += 1;
            try p.notDeleted(a, sd);
        };
        if (p.filters.tenant) if (t.tenant) |f| {
            try p.text(if (n == 0) first else " AND ");
            n += 1;
            try p.tenantIs(a, f);
        };
        if (p.scopeCond(t)) |e| {
            try p.text(if (n == 0) first else " AND ");
            n += 1;
            try p.selfCond(t, a, e);
        }
        return n > 0;
    }

    /// 实体的数据权限条件（按语句种类），关掉了、默认关着没打开或没有是 null
    fn scopeCond(p: *Planner, t: *const Table) ?Expr {
        if (!p.filters.data_scope) return null;
        const ds = t.data_scope orelse return null;
        if (ds.opt_in and !p.filters.forced.data_scope) return null;
        return switch (p.kind) {
            .select => ds.select,
            .update => ds.update,
            .delete => ds.delete,
        };
    }

    /// 写一个列的作用域是 self_scope 的条件：列写成 a 这个别名
    fn selfCond(p: *Planner, t: *const Table, a: u16, e: Expr) Error!void {
        const saved = .{ p.self_alias, p.self_table };
        p.self_alias = a;
        p.self_table = t;
        defer p.self_alias, p.self_table = saved;
        try p.andItem(e);
    }

    /// 根表的过滤条件：顶层 AND 的项，标成 filter（不算作 update / delete 的条件）。
    /// mask 是这张表上另外关掉的（第二条查询里关系上的开关、cross join 的表上的开关）
    fn rootFilters(p: *Planner, t: *const Table, a: u16, out: *List(Template.Part)) Error!void {
        return p.rootFiltersWith(t, a, out, .{});
    }

    fn rootFiltersWith(p: *Planner, t: *const Table, a: u16, out: *List(Template.Part), mask: orm.Filters) Error!void {
        const saved = p.filters;
        p.filters = p.filters.both(mask);
        defer p.filters = saved;
        if (p.filters.soft_delete) if (t.soft_delete) |sd| {
            const s = p.mark();
            try p.notDeleted(a, sd);
            try out.append(p.gpa, .{ .start = s, .end = p.mark(), .where = true, .filter = true });
        };
        if (p.filters.tenant) if (t.tenant) |f| {
            const s = p.mark();
            try p.tenantIs(a, f);
            try out.append(p.gpa, .{ .start = s, .end = p.mark(), .where = true, .filter = true });
        };
        if (p.scopeCond(t)) |e| {
            const s = p.mark();
            try p.selfCond(t, a, e);
            try out.append(p.gpa, .{ .start = s, .end = p.mark(), .where = true, .filter = true });
        }
    }

    /// 「没删」：标记列 IS NULL，布尔列是 = FALSE
    inline fn notDeleted(p: *Planner, a: u16, sd: orm.SoftDelete) Error!void {
        try p.qualified(a, sd.column);
        try p.text(if (sd.mark == .flag) " = FALSE" else " IS NULL");
    }

    inline fn tenantIs(p: *Planner, a: u16, f: orm.Field) Error!void {
        try p.qualified(a, f.column);
        try p.text(" = ");
        try p.param(try p.ctxParam(f.name));
    }

    /// 上下文参数的序号（同一个名字只占一个）
    fn ctxParam(p: *Planner, name: []const u8) Error!u16 {
        for (p.ctx.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) return p.ctx_base + @as(u16, @intCast(i));
        try p.ctx.append(p.gpa, name);
        return p.ctx_base + @as(u16, @intCast(p.ctx.items.len - 1));
    }

    /// 自动填的值
    fn fill(p: *Planner, v: orm.Fill) Error!void {
        switch (v) {
            .now => try p.text(nowMillis(p.d)),
            .ext => |name| try p.param(try p.ctxParam(name)),
            .sql => |s| try p.text(s),
        }
    }

    /// `表 别名`。导航的元素（第二条查询、分组 join 的表）再 JOIN 取父键的表：
    /// 多对多是 `INNER JOIN 中间表 ON 中间表.through_to = 元素.to`，任意条件 / 直达关系是 `INNER JOIN 本表 ON 关系的条件`
    inline fn tableRef(p: *Planner, si: u16) Error!void {
        const s = p.scopes.items[si];
        try p.texts(.{ s.table.name, " " });
        try p.alias(s.alias);
        if (s.via) |rel| switch (rel.via()) {
            .through => {
                try p.texts(.{ " INNER JOIN ", rel.through.?.name, " " });
                try p.alias(s.via_alias);
                try p.text(" ON ");
                try p.pairs(s.via_alias, rel.through_to, s.alias, rel.to);
                try p.filterConds(rel.through.?, s.via_alias, " AND ");
            },
            .owner => {
                try p.texts(.{ " INNER JOIN ", rel.owner.name, " " });
                try p.alias(s.via_alias);
                try p.text(" ON ");
                try p.relCond(rel, s.alias, s.via_alias);
            },
            .none => {},
        };
    }

    // ── 表达式 ──

    inline fn colRef(p: *Planner, r: orm.ColRef) Error!void {
        if (std.mem.eql(u8, r.scope, orm.self_scope)) {
            const t = p.self_table orelse return p.fail(.{"a column of the entity's own scope is only allowed in data_scope"});
            return p.readColumn(p.self_alias, t, r.field);
        }
        // jsonSome 的元素：jsonb_to_recordset 展开的列（列名就是 JSON 里的字段名）
        if (std.mem.eql(u8, r.scope, orm.elem_scope)) return p.texts(.{ "eq_j.", r.field });
        if (std.mem.eql(u8, r.scope, orm.excluded_scope)) {
            const t = p.scopes.items[0].table;
            return p.texts(.{ "EXCLUDED.", findColumn(t, r.field) orelse return p.fail(.{ t.entity, " has no column '", r.field, "'" }) });
        }
        if (std.mem.eql(u8, r.scope, orm.owner_scope)) {
            const t = p.owner_table orelse return p.fail(.{"a column of the relation's owner is only allowed in relation conditions"});
            return p.readColumn(p.owner_alias, t, r.field);
        }
        const si = try p.findScope(r.scope);
        const s = p.scopes.items[si];
        if (std.mem.eql(u8, r.path, orm.through_path)) {
            const rel = s.via orelse return p.fail(.{ "scope '", r.scope, "' is not the element of a many-to-many or condition relation" });
            const t = if (rel.via() == .through) rel.through.? else rel.owner;
            return p.readColumn(s.via_alias, t, r.field);
        }
        const t = try p.tableAt(si, r.path);
        try p.readColumn(try p.pathAlias(si, r.path), t, r.field);
    }

    /// 读一列：有 sql_convert 的 read 时写成 `read[0] 别名.列 read[1]`
    fn readColumn(p: *Planner, a: u16, t: *const Table, field: []const u8) Error!void {
        const f = findField(t, field) orelse return p.fail(.{ t.entity, " has no column '", field, "'" });
        if (f.read) |r| try p.text(r[0]);
        try p.qualified(a, f.column);
        if (f.read) |r| try p.text(r[1]);
    }

    /// 写入的值：有 sql_convert 的 write 时写成 `write[0] 值 write[1]`
    fn writeValue(p: *Planner, t: *const Table, field: []const u8, e: ?Expr) Error!void {
        const f = findField(t, field) orelse return p.fail(.{ t.entity, " has no column '", field, "'" });
        if (f.write) |w| try p.text(w[0]);
        if (e) |x| try p.expr(x) else try p.texts(.{ "CAST(u.", f.column, " AS ", f.pg_type, ")" });
        if (f.write) |w| try p.text(w[1]);
    }

    fn expr(p: *Planner, e: Expr) Error!void {
        switch (e) {
            .col => |r| try p.colRef(r),
            .param => |i| try p.param(i),
            .lit => |s| try p.text(s),
            .cmp => |x| try p.comparison(x.op, x.l.*, x.r.*),
            .all => |items| try p.list(items, " AND ", .any),
            .any => |items| try p.list(items, " OR ", .all),
            .not => |x| {
                try p.text("NOT (");
                try p.expr(x.*);
                try p.text(")");
            },
            .is_null => |x| {
                try p.expr(x.e.*);
                try p.text(if (x.negated) " IS NOT NULL" else " IS NULL");
            },
            .in_list => |x| {
                try p.expr(x.e.*);
                try p.text(if (x.negated) " NOT IN (" else " IN (");
                try p.commaList(x.items);
                try p.text(")");
            },
            .between => |x| {
                try p.expr(x.e.*);
                try p.text(" BETWEEN ");
                try p.expr(x.lo.*);
                try p.text(" AND ");
                try p.expr(x.hi.*);
            },
            .func => |x| {
                try p.texts(.{ funcName(p.d, x.name), "(" });
                try p.commaList(x.args);
                try p.text(")");
            },
            .window => |x| {
                try p.expr(x.e.*);
                try p.text(" OVER (");
                for (x.partition, 0..) |item, i| {
                    try p.text(if (i == 0) "PARTITION BY " else ", ");
                    try p.expr(item);
                }
                for (x.order, 0..) |o, i| {
                    try p.text(if (i > 0) ", " else if (x.partition.len > 0) " ORDER BY " else "ORDER BY ");
                    try p.order(o);
                }
                if (x.frame.len > 0) try p.texts(.{ if (x.partition.len + x.order.len > 0) " " else "", x.frame });
                try p.text(")");
            },
            .exists => |x| {
                try p.text(if (x.negated) "NOT EXISTS (" else "EXISTS (");
                try p.sub(x.sub.*, .one);
                try p.text(")");
            },
            .count => |s| {
                try p.text("(");
                try p.sub(s.*, .count);
                try p.text(")");
            },
            .sub_agg => |x| {
                try p.text("(");
                try p.sub(x.sub.*, .{ .agg = .{ .op = x.op, .arg = x.arg } });
                try p.text(")");
            },
            .sub_pick => |x| {
                try p.text("(");
                try p.sub(x.sub.*, .{ .pick = .{ .arg = x.arg, .order = x.order, .index = x.index } });
                try p.text(")");
            },
            .group_agg => |x| try p.groupAgg(x.op, x.sub.*, x.arg, x.filter),
            .in_sub => |x| {
                try p.expr(x.e.*);
                try p.text(if (x.negated) " NOT IN (" else " IN (");
                try p.nestedSelect(x.q, true);
                try p.text(")");
            },
            .scalar_sub => |q| {
                try p.text("(");
                try p.nestedSelect(q, true);
                try p.text(")");
            },
            .arith => |x| {
                try p.text("(");
                try p.expr(x.l.*);
                try p.text(switch (x.op) {
                    .add => " + ",
                    .sub => " - ",
                    .mul => " * ",
                    .div => " / ",
                });
                try p.expr(x.r.*);
                try p.text(")");
            },
            .agg => |x| {
                try p.aggCall(x.op, x.arg);
                if (x.filter.len > 0) {
                    if (p.d != .postgres) return p.fail(.{"aggregate filter(...) is only supported on PostgreSQL"});
                    try p.text(" FILTER (WHERE ");
                    try p.list(x.filter, " AND ", .any);
                    try p.text(")");
                }
            },
            .optional => return p.fail(.{"optional predicates (skipped when the parameter is null) are only allowed as top-level AND items"}),
            .ctx => |name| try p.param(try p.ctxParam(name)),
            .sql => |x| {
                for (x.parts, 0..) |piece, i| {
                    if (piece.len > 0) try p.text(piece);
                    if (i < x.args.len) try p.expr(x.args[i]);
                }
            },
        }
    }

    /// 列的序号（1–99）：一位一位写（文字要指向不会变的内存；规划器在编译期也跑）
    fn ordinal(p: *Planner, n: usize) Error!void {
        const numerals = "0123456789";
        if (n >= 100) return p.fail(.{"GROUP BY / ORDER BY by column number: at most 99 columns"});
        if (n >= 10) try p.text(numerals[n / 10 ..][0..1]);
        try p.text(numerals[n % 10 ..][0..1]);
    }

    /// 聚合函数的调用：`SUM(x)`、`COUNT(*)`、`COUNT(DISTINCT x)`
    fn aggCall(p: *Planner, op: orm.AggOp, arg: ?*const Expr) Error!void {
        if (op == .expr) return p.expr(arg.?.*);
        try p.texts(.{ aggName(op), if (op == .count_distinct) "(DISTINCT " else "(" });
        if (arg) |a| try p.expr(a.*) else try p.text("*");
        try p.text(")");
    }

    inline fn comparison(p: *Planner, op: orm.CmpOp, l: Expr, r: Expr) Error!void {
        if (p.d != .postgres) switch (op) {
            .ilike, .regex, .iregex => return p.fail(.{"ILIKE and regular expressions are only supported on PostgreSQL"}),
            else => {},
        };
        // 正则和 IS NOT DISTINCT FROM 加括号：和 AND / OR 混写时优先级清楚
        if (op == .regex or op == .iregex or op == .not_distinct) {
            try p.text("(");
            try p.expr(l);
            try p.around(r, switch (op) {
                .regex => " ~ ",
                .iregex => " ~* ",
                else => if (p.d == .mysql) " <=> " else " IS NOT DISTINCT FROM ",
            }, ")");
            return;
        }
        try p.expr(l);
        // LIKE 的拼接：PG 用 ||，MySQL 的 || 默认是 OR，要用 CONCAT
        const pg = p.d == .postgres;
        switch (op) {
            .starts_with => try p.around(r, if (pg) " LIKE " else " LIKE CONCAT(", if (pg) " || '%'" else ", '%')"),
            .ends_with => try p.around(r, if (pg) " LIKE '%' || " else " LIKE CONCAT('%', ", if (pg) "" else ")"),
            .contains => try p.around(r, if (pg) " LIKE '%' || " else " LIKE CONCAT('%', ", if (pg) " || '%'" else ", '%')"),
            // 一组值：PG 传一个数组参数；MySQL 渲染时展开成 ?, ?, …
            .eq_any => {
                p.expands = p.expands or !pg;
                try p.around(r, if (pg) " = ANY(" else " IN (", ")");
            },
            else => try p.around(r, switch (op) {
                .eq => " = ",
                .ne => " <> ",
                .lt => " < ",
                .le => " <= ",
                .gt => " > ",
                .ge => " >= ",
                .not_like => " NOT LIKE ",
                .ilike => " ILIKE ",
                else => " LIKE ",
            }, ""),
        }
    }

    inline fn around(p: *Planner, e: Expr, before: []const u8, after: []const u8) Error!void {
        try p.text(before);
        try p.expr(e);
        if (after.len > 0) try p.text(after);
    }

    inline fn commaList(p: *Planner, items: []const Expr) Error!void {
        for (items, 0..) |item, i| {
            if (i > 0) try p.text(", ");
            try p.expr(item);
        }
    }

    inline fn order(p: *Planner, o: orm.Order) Error!void {
        try p.expr(o.e);
        if (o.desc) try p.text(" DESC");
    }

    /// 连接一组条件；`wrap` 种类的子项加括号（AND 里的 OR 必须加；OR 里的 AND 也加，读起来清楚）
    inline fn list(p: *Planner, items: []const Expr, sep: []const u8, wrap: std.meta.Tag(Expr)) Error!void {
        for (items, 0..) |item, i| {
            if (i > 0) try p.text(sep);
            if (item == wrap) try p.around(item, "(", ")") else try p.expr(item);
        }
    }

    /// 顶层 AND 的一项：OR 要加括号
    inline fn andItem(p: *Planner, e: Expr) Error!void {
        if (e == .any) try p.around(e, "(", ")") else try p.expr(e);
    }

    const SubSelect = union(enum) {
        one,
        count,
        agg: struct { op: orm.AggOp, arg: *const Expr },
        pick: struct { arg: *const Expr, order: []const orm.Order, index: *const Expr },
    };

    /// 相关子查询：一对多是 元素.to = 外层.from；多对多 JOIN 中间表，中间表.through_from = 外层.from；
    /// 任意条件 / 直达关系写关系的条件
    fn sub(p: *Planner, s: orm.Sub, select: SubSelect) Error!void {
        const oi = try p.findScope(s.outer_scope);
        const outer_alias = try p.pathAlias(oi, s.outer_path);
        const rel = try p.relation(try p.tableAt(oi, s.outer_path), s.relation);
        if (rel.kind != .many) return p.fail(.{ "'", s.relation, "' is a to-one relation; compare its columns directly" });
        const si, const fresh = try p.openSub(s.scope, rel.target, if (rel.via() == .through) rel else null);
        const sc = p.scopes.items[si];
        // 子查询的 JOIN 要写在它的 WHERE 前面：第一次写它时先把它里面走一遍只登记（别名、JOIN、更里层的子查询），再写。
        // 只有子查询里的东西走两遍；登记的顺序和写的顺序一致，写的时候按顺序取回更里层的作用域。
        if (fresh and p.emit) {
            p.emit = false;
            switch (select) {
                .agg => |a| try p.expr(a.arg.*),
                .pick => |a| {
                    try p.expr(a.arg.*);
                    for (a.order) |o| try p.expr(o.e);
                },
                else => {},
            }
            for (s.cond) |x| try p.andItem(x);
            p.emit = true;
            p.next_sub = si + 1;
        }
        switch (select) {
            .one => try p.text("SELECT 1"),
            .count => try p.text("SELECT COUNT(*)"),
            .agg => |a| {
                try p.text("SELECT ");
                try p.aggCall(a.op, a.arg);
            },
            .pick => |a| {
                try p.text("SELECT ");
                try p.expr(a.arg.*);
            },
        }
        // 条件里用到的多对一 JOIN 上面登记过了，这里能先写出来
        try p.text(" FROM ");
        try p.tableRef(si);
        try p.implicitJoins(si);
        try p.text(" WHERE ");
        if (sc.via != null) {
            try p.pairs(sc.via_alias, rel.through_from, outer_alias, rel.from);
            if (rel.where) |w| {
                try p.text(" AND ");
                try p.selfCond(rel.target, sc.alias, w);
            }
        } else try p.relCond(rel, sc.alias, outer_alias);
        try p.filterCondsWith(rel.target, sc.alias, " AND ", rel.filters.both(s.filters));
        for (s.cond) |x| {
            try p.text(" AND ");
            try p.andItem(x);
        }
        if (select == .pick) {
            for (select.pick.order, 0..) |o, i| {
                try p.text(if (i == 0) " ORDER BY " else ", ");
                try p.order(o);
            }
            try p.text(" LIMIT 1 OFFSET ");
            try p.expr(select.pick.index.*);
        }
        p.depth -= 1;
    }

    /// 不关联外层的子查询（in(子查询)、标量子查询）：另一个规划器从 t0 起编别名规划它，片段接在这里。
    /// 参数序号是整条语句共用的（前端降 IR 时就排好了），上下文参数共用一个列表。
    /// 过滤条件的开关是子查询自己的和外层的合起来（外层关掉的子查询里也关）
    fn nestedSelect(p: *Planner, q: *const orm.SelectSpec, single: bool) Error!void {
        if (!p.emit) return;
        if (single and (q.columns == null or q.columns.?.len != 1)) return p.fail(.{"a subquery must select exactly one column"});
        var n: Planner = .{ .gpa = p.gpa, .d = p.d, .filters = q.filters.both(p.filters), .ctx_base = p.ctx_base, .diag = p.diag, .ctx = p.ctx, .kind = .select };
        defer {
            n.ctx = .{};
            n.deinit();
        }
        const t = try selectTemplate(&n, q);
        p.ctx = n.ctx;
        p.expands = p.expands or n.expands;
        var first = true;
        for (t.parts) |pt| {
            if (pt.when != null or pt.unless != null or pt.choice or pt.sort != null or pt.repeat) return p.fail(.{"a subquery cannot have optional conditions or dynamic sorting"});
            if (pt.where) {
                try p.text(if (first) " WHERE " else " AND ");
                first = false;
            }
            for (t.segs[pt.start..pt.end]) |s| switch (s) {
                .text => |x| try p.text(x),
                .param => |i| try p.param(i),
            };
        }
    }

    // ── 语句 ──

    /// `WITH RECURSIVE t_tree (node, depth) AS (起点 UNION ALL 递归的一步) `：起点是 start 的子节点（下级）或父节点（上级），
    /// 不含 start 自己；最多 max_depth 层（有环也会停）。实体声明的过滤条件（租户、软删除）在 CTE 里也加，走不到别的租户、删掉的节点
    fn treeCte(p: *Planner, t: *const Table, tree: orm.SelectSpec.Tree) Error!void {
        const key = try column(p, t, tree.key);
        const parent = try column(p, t, tree.parent);
        const a = try p.newAlias();
        const c = try p.newAlias();
        const down = tree.dir == .descendants;
        try p.text("WITH RECURSIVE t_tree (node, depth) AS (SELECT ");
        try p.qualified(a, if (down) key else parent);
        try p.texts(.{ ", 1 FROM ", t.name, " " });
        try p.alias(a);
        try p.text(" WHERE ");
        try p.qualified(a, if (down) parent else key);
        try p.text(" = ");
        try p.expr(tree.start);
        if (!down) {
            try p.text(" AND ");
            try p.qualified(a, parent);
            try p.text(" IS NOT NULL");
        }
        try p.filterConds(t, a, " AND ");
        try p.text(" UNION ALL SELECT ");
        try p.qualified(c, if (down) key else parent);
        try p.texts(.{ ", t_tree.depth + 1 FROM ", t.name, " " });
        try p.alias(c);
        try p.text(" INNER JOIN t_tree ON ");
        try p.qualified(c, if (down) parent else key);
        try p.text(" = t_tree.node WHERE t_tree.depth < ");
        try p.expr(tree.max_depth);
        if (!down) {
            try p.text(" AND ");
            try p.qualified(c, parent);
            try p.text(" IS NOT NULL");
        }
        try p.filterConds(t, c, " AND ");
        try p.text(") ");
    }

    fn finishSelect(p: *Planner, spec: *const orm.SelectSpec, out: *SelectOut) Error!Template {
        const gpa = p.gpa;
        var parts: List(Template.Part) = .{};
        // 前面的部分：递归 CTE、数行数的外层、每组前 n 条的外层（从外到里）
        var s = p.mark();
        if (spec.tree) |t| try p.treeCte(spec.table, t);
        if (spec.count_rows) try p.text("SELECT COUNT(*) AS v FROM (");
        if (spec.per_group != null) try p.text("SELECT * FROM (");
        try parts.append(gpa, p.part(s));
        try parts.append(gpa, .{ .start = out.cols.start, .end = out.cols.end });
        s = p.mark();
        var start = s;
        try p.text(" FROM ");
        try p.tableRef(0);
        try p.implicitJoins(0);
        try parts.append(gpa, p.part(start));
        for (spec.joins, out.ons.items, 1..) |j, on, si| {
            start = p.mark();
            try p.texts(.{ switch (j.kind) {
                .inner => " INNER JOIN ",
                .left => " LEFT JOIN ",
                .right => " RIGHT JOIN ",
                .cross => " CROSS JOIN ",
            }, j.table.name, " " });
            try p.alias(p.scopes.items[si].alias);
            if (j.kind != .cross) try p.text(" ON ");
            try parts.append(gpa, p.part(start));
            try parts.append(gpa, .{ .start = on.start, .end = on.end });
            start = p.mark();
            try p.implicitJoins(@intCast(si));
            try parts.append(gpa, p.part(start));
        }
        for (out.where.items) |w| try parts.append(gpa, w);
        // 动态排序记的是候选在 tail 里的下标，换成在整个 parts 里的
        const base: u16 = @intCast(parts.items.len);
        for (out.tail.items) |t| {
            var x = t;
            if (x.sort) |f| x.sort = f + base;
            try parts.append(gpa, x);
        }
        return .{
            .dialect = p.d,
            .segs = try p.segs.finish(gpa),
            .parts = try parts.finish(gpa),
            .columns = try out.names.finish(gpa),
            .expands = p.expands,
        };
    }
};

fn selectPass(p: *Planner, spec: *const orm.SelectSpec, out: *SelectOut) Error!void {
    const gpa = p.gpa;
    // 显式 join 的 ON：自己和后面的表的隐式 join 排在这个 ON 后面，ON 里用不了。
    // right join：根表的过滤条件移进第一个 right join 的 ON（留在 WHERE 会把只有右表的行滤掉）；
    // cross join 没有 ON，它的过滤条件在 WHERE
    var root_moved = false;
    for (spec.joins, 1..) |j, si| {
        const before = p.joins.items.len;
        const start = p.mark();
        for (j.on, 0..) |x, i| {
            if (i > 0) try p.text(" AND ");
            try p.andItem(x);
        }
        for (p.joins.items[before..]) |nj| if (nj.scope >= si) return p.fail(.{
            "the ON condition of join '", j.scope, "' navigates from '", p.scopes.items[nj.scope].key, "', which is not joined yet; compare foreign keys instead",
        });
        if (j.kind != .cross) try p.filterCondsWith(j.table, p.scopes.items[si].alias, " AND ", j.filters);
        if (j.kind == .right and !root_moved) {
            root_moved = true;
            try p.filterConds(spec.table, p.scopes.items[0].alias, " AND ");
        }
        try out.ons.append(gpa, p.range(start));
    }

    const start = p.mark();
    try p.text("SELECT ");
    if (spec.hint.len > 0) try p.texts(.{ "/*+ ", spec.hint, " */ " });
    if (spec.distinct_on.len > 0) {
        if (p.d != .postgres) return p.fail(.{"DISTINCT ON is only supported on PostgreSQL"});
        try p.text("DISTINCT ON (");
        try p.commaList(spec.distinct_on);
        try p.text(") ");
    } else if (spec.distinct) try p.text("DISTINCT ");
    if (spec.columns) |columns| {
        for (columns, 0..) |c, i| {
            if (i > 0) try p.text(", ");
            try p.expr(c.e);
            try p.texts(.{ " AS ", c.as });
            try out.names.append(gpa, c.as);
        }
    } else {
        for (spec.table.fields, 0..) |f, i| {
            if (i > 0) try p.text(", ");
            if (f.read) |r| try p.text(r[0]);
            try p.qualified(p.scopes.items[0].alias, f.column);
            if (f.read) |r| try p.text(r[1]);
            try out.names.append(gpa, f.name);
        }
    }
    // 每组前 n 条：编号列，和外层排序要用的隐藏列
    if (spec.per_group) |g| {
        if (spec.group_by.len > 0) return p.fail(.{"perGroup cannot be combined with groupBy"});
        if (spec.order_by.len > order_names.len) return p.fail(.{"perGroup: at most 8 orderBy items"});
        try p.text(", ROW_NUMBER() OVER (");
        for (g.partition, 0..) |e, i| {
            try p.text(if (i == 0) "PARTITION BY " else ", ");
            try p.expr(e);
        }
        for (g.order, 0..) |o, i| {
            try p.text(if (i > 0) ", " else if (g.partition.len > 0) " ORDER BY " else "ORDER BY ");
            try p.order(o);
        }
        try p.text(") AS __rn");
        try out.names.append(gpa, "__rn");
        for (spec.order_by, 0..) |o, i| {
            try p.text(", ");
            try p.expr(o.e);
            try p.texts(.{ " AS ", order_names[i] });
            try out.names.append(gpa, order_names[i]);
        }
    }
    out.cols = p.range(start);

    for (spec.where) |w| {
        const s = p.mark();
        try p.andItem(if (w == .optional) w.optional.e.* else w);
        try out.where.append(gpa, .{ .start = s, .end = p.mark(), .where = true, .when = if (w == .optional) w.optional.when else null });
    }
    if (!root_moved) {
        // 第二条查询的根表是导航的元素：关系上关掉的过滤条件不加，关系的固定条件加上（任意条件的关系在 JOIN 本表的 ON 里）
        const root = p.scopes.items[0];
        const mask: orm.Filters = if (root.via) |rel| rel.filters else .{};
        try p.rootFiltersWith(spec.table, root.alias, &out.where, mask);
        if (root.via) |rel| if (rel.where) |w| if (rel.via() != .owner) {
            const s = p.mark();
            try p.selfCond(rel.target, root.alias, w);
            try out.where.append(gpa, .{ .start = s, .end = p.mark(), .where = true, .filter = true });
        };
    }
    for (spec.joins, 1..) |j, si| if (j.kind == .cross) try p.rootFiltersWith(j.table, p.scopes.items[si].alias, &out.where, j.filters);
    if (spec.tree) |t| {
        const s = p.mark();
        const key = try column(p, spec.table, t.key);
        if (t.self) try p.text("(");
        try p.qualified(p.scopes.items[0].alias, key);
        try p.text(" IN (SELECT node FROM t_tree)");
        if (t.self) {
            // 含起点自己
            try p.text(" OR ");
            try p.qualified(p.scopes.items[0].alias, key);
            try p.text(" = ");
            try p.expr(t.start);
            try p.text(")");
        }
        try out.where.append(gpa, .{ .start = s, .end = p.mark(), .where = true });
    }

    var tail_start = p.mark();
    for (spec.group_by, 0..) |g, i| {
        try p.text(if (i == 0) switch (spec.group_mode) {
            .plain => " GROUP BY ",
            .rollup => " GROUP BY ROLLUP (",
            .cube => " GROUP BY CUBE (",
        } else ", ");
        // 带参数的分组键：SELECT 里同一个表达式的参数是另一个 $n，PG 认不出它们相同；键选出来了就按序号分组
        if (columnOrdinal(spec, g)) |n| try p.ordinal(n) else try p.expr(g);
    }
    if (spec.group_by.len > 0 and spec.group_mode != .plain) try p.text(")");
    for (spec.having, 0..) |h, i| {
        try p.text(if (i == 0) " HAVING " else " AND ");
        try p.andItem(h);
    }
    // 每组前 n 条：里面不写 ORDER BY（顺序在 __rn 的窗口里），外面按编号过滤，再按隐藏列排（没有 orderBy 时按编号）
    if (spec.per_group) |g| {
        if (spec.sorts.len > 0) return p.fail(.{"perGroup cannot be combined with sortBy"});
        try p.text(") t_rn WHERE t_rn.__rn <= ");
        try p.expr(g.limit);
        if (spec.order_by.len == 0) try p.text(" ORDER BY t_rn.__rn");
        for (spec.order_by, 0..) |o, i| {
            try p.texts(.{ if (i == 0) " ORDER BY t_rn." else ", t_rn.", order_names[i] });
            if (o.desc) try p.text(" DESC");
        }
    }
    // 动态排序：候选各写成一个 choice 部分，渲染时按选中的键写；静态的 orderBy 排在它后面
    if (spec.sorts.len > 0) {
        if (spec.sorts.len > max_sort_choices) return p.fail(.{"sortBy takes at most 126 candidates"});
        try out.tail.append(gpa, p.part(tail_start));
        const first: u16 = @intCast(out.tail.items.len);
        for (spec.sorts) |e| {
            const s = p.mark();
            try p.expr(e);
            try out.tail.append(gpa, .{ .start = s, .end = p.mark(), .choice = true });
        }
        const m = p.mark();
        try out.tail.append(gpa, .{ .start = m, .end = m, .sort = first, .when = spec.sort_param });
        tail_start = m;
    }
    if (spec.per_group == null) for (spec.order_by, 0..) |o, i| {
        if (i == 0 and spec.sorts.len > 0) {
            try out.tail.append(gpa, p.part(tail_start));
            var s = p.mark();
            try p.text(" ORDER BY ");
            try out.tail.append(gpa, .{ .start = s, .end = p.mark(), .unless = spec.sort_param });
            s = p.mark();
            try p.text(", ");
            try out.tail.append(gpa, .{ .start = s, .end = p.mark(), .when = spec.sort_param });
            tail_start = p.mark();
        } else try p.text(if (i == 0) " ORDER BY " else ", ");
        // 同 GROUP BY：带参数的表达式选出来了就按序号排（分组查询里 PG 认不出另一份参数的同一个表达式）
        if (columnOrdinal(spec, o.e)) |n| {
            try p.ordinal(n);
            if (o.desc) try p.text(" DESC");
        } else try p.order(o);
    };
    // LIMIT / OFFSET：可以是可选的（值为 null 不写）。MySQL 没有单独的 OFFSET，没有 LIMIT 时补一个最大值
    var limit_when: ?u16 = null;
    if (spec.limit) |x| switch (x) {
        .optional => |o| {
            try out.tail.append(gpa, p.part(tail_start));
            const s = p.mark();
            try p.text(" LIMIT ");
            try p.expr(o.e.*);
            try out.tail.append(gpa, .{ .start = s, .end = p.mark(), .when = o.when });
            limit_when = o.when;
            tail_start = p.mark();
        },
        else => {
            try p.text(" LIMIT ");
            try p.expr(x);
        },
    };
    if (spec.offset) |x| {
        const offset_when: ?u16 = if (x == .optional) x.optional.when else null;
        if (p.d == .mysql and (spec.limit == null or limit_when != null)) {
            try out.tail.append(gpa, p.part(tail_start));
            const s = p.mark();
            try p.text(" LIMIT 18446744073709551615");
            try out.tail.append(gpa, .{ .start = s, .end = p.mark(), .when = offset_when, .unless = limit_when });
            tail_start = p.mark();
        }
        if (offset_when) |w| {
            try out.tail.append(gpa, p.part(tail_start));
            const s = p.mark();
            try p.text(" OFFSET ");
            try p.expr(x.optional.e.*);
            try out.tail.append(gpa, .{ .start = s, .end = p.mark(), .when = w });
            tail_start = p.mark();
        } else {
            try p.text(" OFFSET ");
            try p.expr(x);
        }
    }
    // 只锁根表的行：PG 不允许锁 LEFT JOIN 可空的那一侧
    if (spec.lock != .none) {
        if (p.d == .mysql and spec.lock == .no_key_update) return p.fail(.{"FOR NO KEY UPDATE is only supported on PostgreSQL"});
        try p.texts(.{ switch (spec.lock) {
            .share => " FOR SHARE OF ",
            .no_key_update => " FOR NO KEY UPDATE OF ",
            else => " FOR UPDATE OF ",
        }, alias_names[p.scopes.items[0].alias] });
        switch (spec.lock) {
            .update_nowait => try p.text(" NOWAIT"),
            .update_skip_locked => try p.text(" SKIP LOCKED"),
            else => {},
        }
    }
    if (spec.count_rows) try p.text(") t_g");
    try out.tail.append(gpa, p.part(tail_start));
}

/// 写入的样子：plain 是普通的一句；joined 是 set / 条件里有多对一导航（按主键自连接：update 是
/// `UPDATE t AS t0_w … FROM t t0 LEFT JOIN … WHERE t0_w.主键 = t0.主键`，delete 是 `DELETE FROM t AS t0_w WHERE EXISTS (SELECT 1 FROM t t0 …)`）；
/// limited 是 orderBy + limit（`WHERE t0.主键 IN (SELECT t0.主键 FROM t t0 … ORDER BY … LIMIT n)`）；unnest 是按主键的批量更新
const WriteShape = enum { plain, joined, limited, unnest };

/// 自连接时被写的那张表的别名
const write_alias = "t0_w";

fn writePass(p: *Planner, spec: *const orm.WriteSpec, out: *WriteOut) Error!void {
    const gpa = p.gpa;
    const t = spec.table;
    const a = p.scopes.items[0].alias;
    // 租户列由上下文决定：开着租户过滤时不许自己写
    if (p.filters.tenant) if (t.tenant) |f| if (assigned(spec.set, f.name)) return p.fail(.{
        t.entity, ".", f.name, " is the tenant column, filled from the executor context; use .without(.tenant) to write it yourself",
    });
    if (spec.kind == .update) for (t.insert_only) |f| if (assigned(spec.set, f)) return p.fail(.{ t.entity, ".", f, " is insert-only; it cannot be updated" });
    if (spec.kind == .insert) return insertPass(p, spec, out);

    // 先只登记一遍：set、条件里用到的多对一 JOIN 和子查询（写的时候按同样的顺序取回），由此定下语句的样子
    p.emit = false;
    for (spec.set) |s| try p.expr(s.e);
    const set_joins = p.joins.items.len;
    for (spec.where) |w| try p.andItem(if (w == .optional) w.optional.e.* else w);
    for (spec.order_by) |o| try p.expr(o.e);
    p.emit = true;
    p.next_sub = 1;
    const joined = p.joins.items.len > 0;
    const shape: WriteShape = if (spec.unnest) .unnest else if (spec.limit != null) .limited else if (joined) .joined else .plain;
    if (shape == .limited) {
        if (set_joins > 0) return p.fail(.{"orderBy / limit on a write cannot be combined with navigations in set(...)"});
        if (t.key.len != 1) return p.fail(.{ "orderBy / limit on a write needs a single-column primary key (", t.entity, ")" });
    }
    if (shape == .joined) {
        if (spec.returning.len > 0) return p.fail(.{"returning() cannot be used with navigations in a write"});
        if (t.key.len == 0) return p.fail(.{ "a write through navigations needs a primary key (", t.entity, ")" });
    }
    // 被写的表在哪个名字下：自连接时是 t0_w，条件和 set 里的列是 t0
    const target = if (shape == .joined) write_alias else alias_names[a];
    const soft = spec.kind == .delete and p.filters.soft_delete and t.soft_delete != null;

    var start = p.mark();
    if (spec.kind == .update or soft) {
        try p.texts(.{ "UPDATE ", t.name, " AS ", target, " SET " });
        var n: usize = 0;
        if (soft) {
            const sd = t.soft_delete.?;
            try p.texts(.{ sd.column, " = ", switch (sd.mark) {
                .millis => nowMillis(p.d),
                .timestamp => "CURRENT_TIMESTAMP",
                .flag => "TRUE",
            } });
            n = 1;
            for (t.on_delete) |f| try setItem(p, &n, f.column, f.value);
        } else {
            for (spec.set) |s| {
                try p.texts(.{ if (n > 0) ", " else "", try column(p, t, s.field), " = " });
                n += 1;
                try p.writeValue(t, s.field, if (shape == .unnest) null else s.e);
            }
            for (t.on_update) |f| if (!assigned(spec.set, f.field)) try setItem(p, &n, f.column, f.value);
        }
        if (spec.bump_version) try bumpVersion(p, t, if (soft) &.{} else spec.set, &n, if (shape == .plain or shape == .limited) null else alias_names[a]);
        if (n == 0) return p.fail(.{ "update(", t.entity, "): nothing to set" });
        switch (shape) {
            .joined => {
                try p.texts(.{ " FROM ", t.name, " " });
                try p.alias(a);
                try p.implicitJoins(0);
            },
            .unnest => {
                try p.text(" FROM UNNEST(");
                try unnestArrays(p, spec);
                try p.text(") AS u(");
                try unnestNames(p, t, spec);
                try p.text(")");
            },
            else => {},
        }
    } else {
        try p.texts(.{ "DELETE FROM ", t.name, " AS ", target });
        if (shape == .joined) {
            try p.texts(.{ " WHERE EXISTS (SELECT 1 FROM ", t.name, " " });
            try p.alias(a);
            try p.implicitJoins(0);
        }
    }
    if (shape == .limited) {
        // 分批：条件、排序、条数在子查询里（子查询的表也叫 t0，和外层一样）
        try p.text(" WHERE ");
        try p.qualified(a, t.key[0]);
        try p.texts(.{ " IN (SELECT ", alias_dots[a], t.key[0], " FROM ", t.name, " " });
        try p.alias(a);
        try p.implicitJoins(0);
    }
    out.head = p.part(start);
    // 自连接的主键相等、批量更新按主键对上：都写在 WHERE 里。自连接的不算作条件（仍要自己的条件或 all()）
    if (shape == .joined) for (t.key) |k| {
        const s = p.mark();
        try p.texts(.{ write_alias, ".", k, " = " });
        try p.qualified(a, k);
        try out.where.append(gpa, .{ .start = s, .end = p.mark(), .where = true, .filter = true });
    };
    if (shape == .unnest) for (spec.unnest_keys) |k| {
        const s = p.mark();
        try p.qualified(a, try column(p, t, k.field));
        try p.text(" = ");
        try unnestValue(p, t, k.field);
        try out.where.append(gpa, .{ .start = s, .end = p.mark(), .where = true });
    };
    for (spec.where) |w| {
        const s = p.mark();
        try p.andItem(if (w == .optional) w.optional.e.* else w);
        try out.where.append(gpa, .{ .start = s, .end = p.mark(), .where = true, .when = if (w == .optional) w.optional.when else null });
    }
    try p.rootFilters(t, a, &out.where);
    start = p.mark();
    switch (shape) {
        .joined => if (spec.kind == .delete and !soft) try p.text(")"),
        .limited => {
            for (spec.order_by, 0..) |o, i| {
                try p.text(if (i == 0) " ORDER BY " else ", ");
                try p.order(o);
            }
            try p.text(" LIMIT ");
            try p.expr(spec.limit.?);
            try p.text(")");
        },
        else => {},
    }
    // MySQL 没有 RETURNING：自增主键由驱动从 OK 包里取
    try returning(p, t, spec);
    out.tail = p.part(start);
}

/// RETURNING 的列（PG）：有 sql_convert 的 read 时返回转换后的值
fn returning(p: *Planner, t: *const Table, spec: *const orm.WriteSpec) Error!void {
    if (p.d != .postgres) return;
    for (spec.returning, 0..) |field, i| {
        const f = findField(t, field) orelse return p.fail(.{ t.entity, " has no column '", field, "'" });
        try p.text(if (i == 0) " RETURNING " else ", ");
        if (f.read) |r| try p.texts(.{ r[0], f.column, r[1], " AS ", f.column }) else try p.text(f.column);
    }
}

/// insert：VALUES 的一组（多行时渲染重复）、UNNEST 的批量、或 INSERT … SELECT；冲突子句和 RETURNING 在尾部
fn insertPass(p: *Planner, spec: *const orm.WriteSpec, out: *WriteOut) Error!void {
    const t = spec.table;
    var start = p.mark();
    // onlyIf 的条件要用根表的列（现有的行）：给表起个别名
    const aliased = if (spec.conflict) |cf| cf.where.len > 0 else false;
    try p.texts(.{ "INSERT INTO ", t.name, if (aliased) " AS t0 (" else " (" });
    for (spec.set, 0..) |s, i| try p.texts(.{ if (i > 0) ", " else "", try column(p, t, s.field) });
    if (spec.from_query) |q| {
        // INSERT … SELECT：只写查询选出的列，不加规则填的列
        try p.text(") ");
        try p.nestedSelect(q, false);
        out.head = p.part(start);
    } else if (spec.unnest) {
        try insertFills(p, spec, .columns);
        try p.text(") SELECT ");
        for (spec.set, 0..) |s, i| {
            if (i > 0) try p.text(", ");
            try p.writeValue(t, s.field, null);
        }
        try insertFills(p, spec, .values);
        try p.text(" FROM UNNEST(");
        try unnestArrays(p, spec);
        try p.text(") AS u(");
        try unnestNames(p, t, spec);
        try p.text(")");
        out.head = p.part(start);
    } else {
        try insertFills(p, spec, .columns);
        try p.text(") VALUES ");
        out.head = p.part(start);
        start = p.mark();
        try p.text("(");
        for (spec.set, 0..) |s, i| {
            if (i > 0) try p.text(", ");
            try p.writeValue(t, s.field, s.e);
        }
        try insertFills(p, spec, .values);
        try p.text(")");
        out.row = .{ .start = start, .end = p.mark(), .repeat = spec.batch };
    }
    start = p.mark();
    if (spec.conflict) |cf| try conflict(p, t, cf);
    try returning(p, t, spec);
    out.tail = p.part(start);
}

/// 批量写入里一列的值：文字数组展开出来的那一项转成列的类型
fn unnestValue(p: *Planner, t: *const Table, field: []const u8) Error!void {
    const f = fieldOf(t, field) orelse return p.fail(.{ t.entity, " has no column '", field, "'" });
    try p.texts(.{ "CAST(u.", f.column, " AS ", f.pg_type, ")" });
}

/// UNNEST 的参数：主键、版本（批量更新）和 set 的每一列，都是文字数组
fn unnestArrays(p: *Planner, spec: *const orm.WriteSpec) Error!void {
    var n: usize = 0;
    for (spec.unnest_keys) |k| try unnestArray(p, &n, k.e);
    for (spec.set) |s| try unnestArray(p, &n, s.e);
}

fn unnestArray(p: *Planner, n: *usize, e: Expr) Error!void {
    if (n.* > 0) try p.text(", ");
    n.* += 1;
    try p.text("CAST(");
    try p.expr(e);
    try p.text(" AS text[])");
}

fn unnestNames(p: *Planner, t: *const Table, spec: *const orm.WriteSpec) Error!void {
    var n: usize = 0;
    for (spec.unnest_keys) |k| {
        try p.texts(.{ if (n > 0) ", " else "", try column(p, t, k.field) });
        n += 1;
    }
    for (spec.set) |s| {
        try p.texts(.{ if (n > 0) ", " else "", try column(p, t, s.field) });
        n += 1;
    }
}

fn fieldOf(t: *const Table, field: []const u8) ?orm.Field {
    for (t.fields) |f| if (std.mem.eql(u8, f.name, field)) return f;
    return null;
}

fn assigned(set: []const orm.WriteSpec.Assign, field: []const u8) bool {
    for (set) |s| if (std.mem.eql(u8, s.field, field)) return true;
    return false;
}

/// insert 时由规则填的列（values 里没给的）：租户（上下文）、版本（0）、布尔的软删除标记（FALSE）、on_insert。
/// 写列名和写值各走一遍，顺序一致
fn insertFills(p: *Planner, spec: *const orm.WriteSpec, comptime what: enum { columns, values }) Error!void {
    const t = spec.table;
    var n = spec.set.len;
    if (p.filters.tenant) if (t.tenant) |f| if (!assigned(spec.set, f.name)) try fillItem(p, what, &n, f.column, .{ .ext = f.name });
    if (t.version) |f| if (!assigned(spec.set, f.name)) try fillItem(p, what, &n, f.column, if (t.version_rule) |r| r.initial else .{ .sql = "0" });
    if (t.soft_delete) |sd| if (sd.mark == .flag and !assigned(spec.set, sd.field)) try fillItem(p, what, &n, sd.column, .{ .sql = "FALSE" });
    for (t.on_insert) |f| if (!assigned(spec.set, f.field)) try fillItem(p, what, &n, f.column, f.value);
}

fn fillItem(p: *Planner, comptime what: anytype, n: *usize, col_name: []const u8, v: orm.Fill) Error!void {
    if (n.* > 0) try p.text(", ");
    n.* += 1;
    if (what == .columns) try p.text(col_name) else try p.fill(v);
}

/// update 的 SET 里加一项
fn setItem(p: *Planner, n: *usize, col_name: []const u8, v: orm.Fill) Error!void {
    try p.texts(.{ if (n.* > 0) ", " else "", col_name, " = " });
    n.* += 1;
    try p.fill(v);
}

/// 乐观锁：更新时版本换成下一个（加一，或自定义规则的 next；set 里显式给了就用给的）。
/// qualify：自连接、批量更新时列名前要写表的别名（否则和 FROM 里同名的列分不清）
fn bumpVersion(p: *Planner, t: *const Table, set: []const orm.WriteSpec.Assign, n: *usize, qualify: ?[]const u8) Error!void {
    const f = t.version orelse return;
    if (assigned(set, f.name)) return;
    if (t.version_rule) |r| return setItem(p, n, f.column, r.next);
    try p.texts(.{ if (n.* > 0) ", " else "", f.column, " = " });
    if (qualify) |q| try p.texts(.{ q, "." });
    try p.texts(.{ f.column, " + 1" });
    n.* += 1;
}

/// 库里的当前时间，Unix 毫秒（整数列）
fn nowMillis(d: Dialect) []const u8 {
    return switch (d) {
        .postgres => "CAST(EXTRACT(EPOCH FROM now()) * 1000 AS bigint)",
        .mysql => "CAST(UNIX_TIMESTAMP(NOW(3)) * 1000 AS SIGNED)",
    };
}

fn column(p: *Planner, t: *const Table, field: []const u8) Error![]const u8 {
    return findColumn(t, field) orelse p.fail(.{ t.entity, " has no column '", field, "'" });
}

/// upsert：PG 是 ON CONFLICT (冲突列) DO NOTHING / DO UPDATE SET 列 = EXCLUDED.列；
/// MySQL 按表上的主键 / 唯一键判断冲突，用行别名取新值；ignore 写成冲突列的空更新（INSERT IGNORE 会吞掉其它错误，同 easy-query-ts）。
fn conflict(p: *Planner, t: *const Table, cf: orm.WriteSpec.Conflict) Error!void {
    switch (p.d) {
        .postgres => {
            try p.text(" ON CONFLICT (");
            for (cf.keys, 0..) |k, i| try p.texts(.{ if (i > 0) ", " else "", try column(p, t, k) });
            try p.text(")");
            const fields = cf.update orelse return p.text(" DO NOTHING");
            for (fields, 0..) |f, i| {
                const c = try column(p, t, f);
                try p.texts(.{ if (i > 0) ", " else " DO UPDATE SET ", c, " = EXCLUDED.", c });
            }
            // onlyIf：条件成立才覆盖（t0 是现有的行，EXCLUDED 是要插入的）
            for (cf.where, 0..) |w, i| {
                try p.text(if (i == 0) " WHERE " else " AND ");
                try p.andItem(w);
            }
        },
        .mysql => if (cf.where.len > 0) {
            return p.fail(.{"upsert onlyIf(...) is only supported on PostgreSQL"});
        } else if (cf.update) |fields| {
            try p.text(" AS excluded ON DUPLICATE KEY UPDATE ");
            for (fields, 0..) |f, i| {
                const c = try column(p, t, f);
                try p.texts(.{ if (i > 0) ", " else "", c, " = excluded.", c });
            }
        } else {
            const c = try column(p, t, cf.keys[0]);
            try p.texts(.{ " ON DUPLICATE KEY UPDATE ", c, " = ", c });
        },
    }
}

fn aggName(op: orm.AggOp) []const u8 {
    return switch (op) {
        .count => "COUNT",
        .sum => "SUM",
        .avg => "AVG",
        .max => "MAX",
        .min => "MIN",
        .count_distinct => "COUNT",
        .expr => "",
    };
}

/// 带参数的表达式在 SELECT 里是第几列（从 1 起）：GROUP BY / ORDER BY 按序号写；没有参数、没选出来是 null
fn columnOrdinal(spec: *const orm.SelectSpec, e: Expr) ?usize {
    if (!hasParam(e) or spec.per_group != null) return null;
    const cols = spec.columns orelse return null;
    for (cols, 1..) |c, n| if (sameShape(c.e, e)) return n;
    return null;
}

/// 表达式里有没有参数（分组键要不要按序号写）
fn hasParam(e: Expr) bool {
    return switch (e) {
        .param, .ctx => true,
        .cmp => |x| hasParam(x.l.*) or hasParam(x.r.*),
        .arith => |x| hasParam(x.l.*) or hasParam(x.r.*),
        .all, .any => |items| for (items) |i| {
            if (hasParam(i)) break true;
        } else false,
        .func => |x| for (x.args) |i| {
            if (hasParam(i)) break true;
        } else false,
        .sql => |x| for (x.args) |i| {
            if (hasParam(i)) break true;
        } else false,
        .not => |x| hasParam(x.*),
        .is_null => |x| hasParam(x.e.*),
        .between => |x| hasParam(x.e.*) or hasParam(x.lo.*) or hasParam(x.hi.*),
        .in_list => |x| hasParam(x.e.*) or x.items.len > 0,
        else => false,
    };
}

/// 两个表达式结构相同（参数只看位置、不看序号）：同一个分组键在 groupBy 和 select 里各降一次，参数序号不同
fn sameShape(a: Expr, b: Expr) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .param => true,
        .col => |x| std.mem.eql(u8, x.scope, b.col.scope) and std.mem.eql(u8, x.path, b.col.path) and std.mem.eql(u8, x.field, b.col.field),
        .lit => |s| std.mem.eql(u8, s, b.lit),
        .ctx => |s| std.mem.eql(u8, s, b.ctx),
        .cmp => |x| x.op == b.cmp.op and sameShape(x.l.*, b.cmp.l.*) and sameShape(x.r.*, b.cmp.r.*),
        .arith => |x| x.op == b.arith.op and sameShape(x.l.*, b.arith.l.*) and sameShape(x.r.*, b.arith.r.*),
        .not => |x| sameShape(x.*, b.not.*),
        .is_null => |x| x.negated == b.is_null.negated and sameShape(x.e.*, b.is_null.e.*),
        .all, .any => |xs| blk: {
            const ys = if (a == .all) b.all else b.any;
            if (xs.len != ys.len) break :blk false;
            for (xs, ys) |x, y| if (!sameShape(x, y)) break :blk false;
            break :blk true;
        },
        .func => |x| std.mem.eql(u8, x.name, b.func.name) and sameList(x.args, b.func.args),
        .sql => |x| x.parts.len == b.sql.parts.len and sameList(x.args, b.sql.args) and for (x.parts, b.sql.parts) |s, t| {
            if (!std.mem.eql(u8, s, t)) break false;
        } else true,
        else => false,
    };
}

fn sameList(a: []const Expr, b: []const Expr) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!sameShape(x, y)) return false;
    return true;
}

/// 标准函数名 → 方言的写法（只列不一样的）
fn funcName(d: Dialect, name: []const u8) []const u8 {
    if (d == .mysql and std.mem.eql(u8, name, "LENGTH")) return "CHAR_LENGTH"; // MySQL 的 LENGTH 是字节数
    return name;
}

/// 表达式里有没有窗口函数（WHERE / HAVING / GROUP BY 里不许有）
fn hasWindow(e: Expr) bool {
    return switch (e) {
        .window => true,
        .cmp => |x| hasWindow(x.l.*) or hasWindow(x.r.*),
        .arith => |x| hasWindow(x.l.*) or hasWindow(x.r.*),
        .all, .any => |items| for (items) |i| {
            if (hasWindow(i)) break true;
        } else false,
        .func => |x| for (x.args) |i| {
            if (hasWindow(i)) break true;
        } else false,
        .sql => |x| x.kind == .window or for (x.args) |i| {
            if (hasWindow(i)) break true;
        } else false,
        .not => |x| hasWindow(x.*),
        .is_null => |x| hasWindow(x.e.*),
        .in_list => |x| hasWindow(x.e.*),
        .between => |x| hasWindow(x.e.*),
        .optional => |x| hasWindow(x.e.*),
        else => false,
    };
}

/// IR 的结构相等（groupJoin 合并同一个导航、同样的聚合）：切片逐项、指针比指向的值；元数据（表、关系）比地址
fn deepEql(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |n, F| if (!deepEql(F, @field(a, n), @field(b, n))) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |x, tag| return deepEql(@TypeOf(x), x, @field(b, @tagName(tag))),
            }
        },
        .optional => |o| {
            if (a == null or b == null) return a == null and b == null;
            return deepEql(o.child, a.?, b.?);
        },
        .pointer => |p| switch (p.size) {
            .slice => {
                if (a.len != b.len) return false;
                for (a, b) |x, y| if (!deepEql(p.child, x, y)) return false;
                return true;
            },
            else => return if (p.child == Table or p.child == Rel) a == b else deepEql(p.child, a.*, b.*),
        },
        else => return a == b,
    }
}

fn noWindow(p: *Planner, items: []const Expr, where: []const u8) Error!void {
    for (items) |e| if (hasWindow(e)) return p.fail(.{ "window functions are only allowed in select and orderBy, not in ", where });
}

// ───────── 建表 ─────────

/// 建表语句：实库测试用。非可空字段 NOT NULL；主键、自增列按实体声明（orm.primaryKey / generatedFields）；
/// `pub const unique = .{ .{ .name }, … };` 是唯一约束（upsert 的冲突列要有它）；
/// `pub const db_defaults = .{ .status = "'draft'" };` 是库里的默认值（受信任的 SQL，insert 没给这列时用）。
/// 正式的建表 / 迁移等索引声明做了再说（docs/parity.md 第 13 节）。
pub fn createTable(comptime E: type, comptime d: Dialect) []const u8 {
    return comptime blk: {
        const info = @typeInfo(E).@"struct";
        const pk = orm.primaryKey(E);
        var s: []const u8 = "CREATE TABLE " ++ E.table ++ " (";
        for (info.field_names, info.field_types, 0..) |f, T, i| {
            s = s ++ (if (i > 0) ", " else "") ++ orm.columnName(E, f) ++ " " ++ orm.types.columnType(orm.Unwrap(T), @tagName(d));
            if (@hasDecl(E, "db_defaults") and @hasField(@TypeOf(E.db_defaults), f)) s = s ++ " DEFAULT " ++ @field(E.db_defaults, f);
            if (orm.isGenerated(E, f)) s = s ++ switch (d) {
                .postgres => " GENERATED BY DEFAULT AS IDENTITY",
                .mysql => " AUTO_INCREMENT",
            } else if (@typeInfo(T) != .optional) s = s ++ " NOT NULL";
            if (pk.len == 1 and std.mem.eql(u8, pk[0], f)) s = s ++ " PRIMARY KEY";
        }
        if (pk.len > 1) {
            s = s ++ ", PRIMARY KEY (";
            for (pk, 0..) |f, i| s = s ++ (if (i > 0) ", " else "") ++ orm.columnName(E, f);
            s = s ++ ")";
        }
        if (@hasDecl(E, "unique")) for (E.unique) |cols| {
            s = s ++ ", UNIQUE (";
            for (cols, 0..) |c, i| s = s ++ (if (i > 0) ", " else "") ++ orm.columnName(E, @tagName(c));
            s = s ++ ")";
        };
        break :blk s ++ ")";
    };
}

// ───────── 测试 ─────────

const schema = @import("schema.zig");
const logSql = @import("testing.zig").logSql;

fn colExpr(scope: []const u8, path: []const u8, field: []const u8) Expr {
    return .{ .col = .{ .scope = scope, .path = path, .field = field } };
}

const test_city = colExpr("", "company", "city");
const test_posts: orm.Sub = .{ .scope = "/posts", .outer_scope = "", .outer_path = "", .relation = "posts", .cond = &.{orm.cmp(.gt, colExpr("/posts", "", "score"), .{ .param = 1 })} };
const test_where = [_]Expr{ orm.cmp(.eq, test_city, .{ .param = 0 }), .{ .exists = .{ .sub = &test_posts, .negated = false } } };
/// 子查询里有自己的多对一 JOIN，又套一层子查询
const test_nested_comments: orm.Sub = .{ .scope = "/c", .outer_scope = "/posts", .outer_path = "", .relation = "comments", .cond = &.{orm.cmp(.like, colExpr("/c", "", "body"), .{ .param = 1 })} };
const test_nested_posts: orm.Sub = .{ .scope = "/posts", .outer_scope = "", .outer_path = "", .relation = "posts", .cond = &.{
    orm.cmp(.eq, colExpr("/posts", "user.company", "city"), .{ .param = 0 }),
    .{ .exists = .{ .sub = &test_nested_comments, .negated = false } },
} };
const test_nested_where = [_]Expr{
    .{ .exists = .{ .sub = &test_nested_posts, .negated = false } },
    orm.cmp(.eq, colExpr("", "company", "name"), .{ .param = 2 }),
};
const test_values: []const orm.WriteSpec.Assign = &.{ .{ .field = "name", .e = .{ .param = 0 } }, .{ .field = "city", .e = .{ .param = 1 } } };

test "运行期规划：和编译期同一份规划器，字段名可以来自运行期的字符串" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 排序字段和方向来自请求（这里用一个运行期的数组代替）
    var sort_field = "name".*;
    const spec: orm.SelectSpec = .{
        .table = orm.tableOf(schema.User),
        .where = &test_where,
        .order_by = &.{.{ .e = colExpr("", "", &sort_field), .desc = true }},
    };
    var diag: Diag = .{};
    const t = try planSelect(arena, spec, .postgres, &diag);
    const st = try render(arena, t, &.{ .{ .text = "Hangzhou" }, .{ .int = 10 } });
    const expected = "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0 LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE t1.city = $1 AND EXISTS (SELECT 1 FROM t_post t2 WHERE t2.user_id = t0.id AND t2.score > $2) ORDER BY t0.name DESC";
    try std.testing.expectEqualStrings(expected, st.sql);
    try std.testing.expectEqualDeep(&[_]Value{ .{ .text = "Hangzhou" }, .{ .int = 10 } }, st.params);
    logSql("postgres", st.sql);

    // 同样的 IR 在编译期规划：整条是常量
    const ct = comptime compile(.{
        .table = orm.tableOf(schema.User),
        .where = &test_where,
        .order_by = &.{.{ .e = colExpr("", "", "name"), .desc = true }},
    }, .postgres);
    try std.testing.expectEqualStrings(expected, ct.constant.?);

    // 子查询里的多对一 JOIN 写在它的 WHERE 前面，里层子查询的别名接着分；运行期和编译期一致
    const nested_spec: orm.SelectSpec = .{ .table = orm.tableOf(schema.User), .columns = &.{.{ .e = colExpr("", "", "id"), .as = "id" }}, .where = &test_nested_where };
    const nested_rt = try planSelect(arena, nested_spec, .postgres, &diag);
    const nested_ct = comptime compile(.{ .table = orm.tableOf(schema.User), .columns = &.{.{ .e = colExpr("", "", "id"), .as = "id" }}, .where = &test_nested_where }, .postgres);
    const nested = "SELECT t0.id AS id FROM t_user t0 LEFT JOIN t_company t5 ON t5.id = t0.company_id" ++
        " WHERE EXISTS (SELECT 1 FROM t_post t1 LEFT JOIN t_user t2 ON t2.id = t1.user_id LEFT JOIN t_company t3 ON t3.id = t2.company_id" ++
        " WHERE t1.user_id = t0.id AND t3.city = $1 AND EXISTS (SELECT 1 FROM t_comment t4 WHERE t4.post_id = t1.id AND t4.content LIKE $2))" ++
        " AND t5.name = $3";
    try std.testing.expectEqualStrings(nested, nested_ct.constant.?);
    try std.testing.expectEqualStrings(nested, (try render(arena, nested_rt, &.{ .null, .null, .null })).sql);
    logSql("postgres", nested);

    // 字段名写错：运行期是错误加原因（编译期是同一句话的编译错误）
    sort_field = "nope".*;
    try std.testing.expectError(error.InvalidQuery, planSelect(arena, spec, .postgres, &diag));
    var buf: [128]u8 = undefined;
    try std.testing.expectStringEndsWith(try std.mem.print(&buf, "{f}", .{diag}), "schema.User has no column 'nope'");
}

test "MySQL：? 参数、CONCAT、一组值展开、没有 LIMIT 时的 OFFSET、upsert" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = comptime colExpr("", "", "name");
    const id = comptime colExpr("", "", "id");
    const t = compile(.{
        .table = orm.tableOf(schema.User),
        .columns = &.{ .{ .e = id, .as = "id" }, .{ .e = .{ .func = .{ .name = "LENGTH", .args = &.{name} } }, .as = "n" } },
        .where = &.{ orm.cmp(.starts_with, name, .{ .param = 0 }), orm.cmp(.eq_any, id, .{ .param = 1 }) },
        .offset = .{ .param = 2 },
    }, .mysql);
    try std.testing.expect(t.constant == null);
    const st = try render(arena, t, &.{ .{ .text = "li" }, .{ .list = &.{ .{ .int = 1 }, .{ .int = 2 } } }, .{ .int = 20 } });
    try std.testing.expectEqualStrings("SELECT t0.id AS id, CHAR_LENGTH(t0.name) AS n FROM t_user t0" ++
        " WHERE t0.name LIKE CONCAT(?, '%') AND t0.id IN (?, ?) LIMIT 18446744073709551615 OFFSET ?", st.sql);
    try std.testing.expectEqualDeep(&[_]Value{ .{ .text = "li" }, .{ .int = 1 }, .{ .int = 2 }, .{ .int = 20 } }, st.params);
    logSql("mysql", st.sql);
    const empty = try render(arena, t, &.{ .{ .text = "li" }, .{ .list = &.{} }, .{ .int = 0 } });
    try std.testing.expect(std.mem.find(u8, empty.sql, "t0.id IN (NULL)") != null);
    logSql("mysql", empty.sql);

    const company = comptime orm.tableOf(schema.Company);
    const merge = compileWrite(.{ .kind = .insert, .table = company, .set = test_values, .conflict = .{ .keys = &.{"name"}, .update = &.{"city"} }, .returning = &.{"id"} }, .mysql);
    try std.testing.expectEqualStrings("INSERT INTO t_company (name, city) VALUES (?, ?) AS excluded ON DUPLICATE KEY UPDATE city = excluded.city", merge.constant.?);
    try std.testing.expectEqual(@as(usize, 0), merge.columns.len);
    logSql("mysql", merge.constant.?);
    const ignore = compileWrite(.{ .kind = .insert, .table = company, .set = test_values, .conflict = .{ .keys = &.{"name"}, .update = null } }, .mysql);
    try std.testing.expectEqualStrings("INSERT INTO t_company (name, city) VALUES (?, ?) ON DUPLICATE KEY UPDATE name = name", ignore.constant.?);
    logSql("mysql", ignore.constant.?);
}

test "MySQL：可空的 limit / offset 组合" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t = compile(.{
        .table = orm.tableOf(schema.Role),
        .limit = .{ .optional = .{ .when = 0, .e = &.{ .param = 0 } } },
        .offset = .{ .optional = .{ .when = 1, .e = &.{ .param = 1 } } },
    }, .mysql);
    const head = "SELECT t0.id, t0.name FROM t_role t0";
    const cases = [_]struct { [2]Value, []const u8 }{
        .{ .{ .null, .null }, head },
        .{ .{ .{ .int = 5 }, .null }, head ++ " LIMIT ?" },
        .{ .{ .null, .{ .int = 5 } }, head ++ " LIMIT 18446744073709551615 OFFSET ?" },
        .{ .{ .{ .int = 5 }, .{ .int = 10 } }, head ++ " LIMIT ? OFFSET ?" },
    };
    for (cases) |c| {
        try std.testing.expectEqualStrings(c[1], (try render(arena, t, &c[0])).sql);
        logSql("mysql", c[1]);
    }
}
