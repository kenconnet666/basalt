//! 前端 C：编译期解析的查询文字（同 JPQL / HQL，但在编译期对照实体检查）。名字是实体的字段和关系，
//! 点出来的多对一路径是隐式 join，一对多关系后面跟 any / none / count：
//!
//!     text.select(User,
//!         \\select id, name, company.name as company_name, posts.count() as posts
//!         \\where name like :name and age >= :min_age?
//!         \\  and posts.any(score > :score and comments.any(body like :kw))
//!         \\order by created_at desc limit :limit
//!     , .{ .name = "ts%", .min_age = form.min_age, .score = 10, .kw = "%orm%", .limit = 20 })
//!
//! `:name` 是参数（从第三个参数的同名字段取，类型按和它比较的列检查），`:name?` 是可选条件（值为 null 就不加）。
//! any(...) 里面的名字先在子表里找，`^.age` 是外层的列。结果行的类型由 select 列表推出。

const std = @import("std");
const orm = @import("orm.zig");

pub fn select(comptime E: type, comptime query: []const u8, args: anytype) Query(E, query, @TypeOf(args)) {
    return .{ .args = args };
}

pub fn Query(comptime E: type, comptime query: []const u8, comptime Args: type) type {
    const parsed = parse(E, query, Args);
    return struct {
        args: Args,

        pub const template = orm.compile(parsed.spec);
        pub const sql_const = orm.constant(template);
        /// select 列表推出的结果行；没写 select 时就是实体本身
        pub const Row = parsed.Row;

        pub fn render(self: @This(), w: *std.Io.Writer, params: []orm.Value) !usize {
            return orm.render(template, self.args, w, params);
        }
    };
}

const Parsed = struct { spec: orm.SelectSpec, Row: type };

pub const Typed = struct { e: orm.Expr, T: type };

/// 只解析一个路径或聚合（"company.name"、"posts.count()"），给 DTO 投影用。
pub fn expr(comptime E: type, comptime s: []const u8) Typed {
    var p: Parser = .{ .q = s, .Args = struct {} };
    p.push("", E);
    const o = p.operand();
    p.skipSpace();
    if (p.pos < p.q.len) p.fail(p.pos, "unexpected text");
    return .{ .e = o.e, .T = o.T orelse p.fail(0, "expected a column or an aggregate") };
}

fn parse(comptime E: type, comptime query: []const u8, comptime Args: type) Parsed {
    @setEvalBranchQuota(1_000_000);
    var p: Parser = .{ .q = query, .Args = Args };
    p.push("", E);
    var spec: orm.SelectSpec = .{ .Entity = E };
    var Row: type = E;

    if (p.keyword("select")) {
        var cols: []const orm.Column = &.{};
        var types: []const type = &.{};
        while (true) {
            const start = p.pos;
            const o = p.operand();
            if (o.T == null) p.fail(start, "select list items must be columns or aggregates");
            const name = if (p.keyword("as")) p.ident() else o.name orelse p.fail(start, "name this item with `as`");
            cols = cols ++ &[_]orm.Column{.{ .e = o.e, .as = name }};
            types = types ++ &[_]type{o.T.?};
            if (!p.symbol(",")) break;
        }
        spec.columns = cols;
        Row = makeRow(cols, types);
    }
    if (p.keyword("where")) {
        const e = p.orExpr();
        spec.where = if (e == .all) e.all else &.{e};
    }
    if (p.keyword("order")) {
        p.expectKeyword("by");
        while (true) {
            const start = p.pos;
            const o = p.alias(spec.columns) orelse p.operand();
            if (o.T == null) p.fail(start, "order by needs a column or an aggregate");
            const desc = if (p.keyword("desc")) true else blk: {
                _ = p.keyword("asc");
                break :blk false;
            };
            spec.order_by = spec.order_by ++ &[_]orm.Order{.{ .e = o.e, .desc = desc }};
            if (!p.symbol(",")) break;
        }
    }
    if (p.keyword("limit")) spec.limit = p.operand().e;
    p.skipSpace();
    if (p.pos < p.q.len) p.fail(p.pos, "unexpected text");
    spec.srcs = p.l.srcs;
    return .{ .spec = spec, .Row = Row };
}

fn makeRow(comptime cols: []const orm.Column, comptime types: []const type) type {
    var names: [cols.len][]const u8 = undefined;
    var attrs: [cols.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (cols, 0..) |c, i| {
        names[i] = c.as;
        attrs[i] = .{};
    }
    const ts: [cols.len]type = types[0..cols.len].*;
    return @Struct(.auto, null, &names, &ts, &attrs);
}

/// 一个操作数：列 / 聚合（T 是它的类型）、参数（Param 是 args 里的字段类型）、字面量、布尔条件。
const Operand = struct {
    e: orm.Expr,
    T: ?type = null,
    /// 不写 as 时的列名（路径的最后一段）
    name: ?[]const u8 = null,
    Param: ?type = null,
    optional: bool = false,
    literal: ?enum { number, string } = null,
    boolean: bool = false,
};

const ScopeInfo = struct { key: []const u8, E: type };

const Parser = struct {
    q: []const u8,
    pos: usize = 0,
    Args: type,
    l: orm.Lower = .{},
    scopes: [8]ScopeInfo = undefined,
    depth: usize = 0,

    fn push(p: *Parser, comptime key: []const u8, comptime E: type) void {
        p.scopes[p.depth] = .{ .key = key, .E = E };
        p.depth += 1;
    }

    fn fail(p: *Parser, comptime at: usize, comptime msg: []const u8) noreturn {
        var caret: []const u8 = "";
        for (0..at) |i| caret = caret ++ (if (p.q[i] == '\n') "\n" else " ");
        @compileError("query error: " ++ msg ++ "\n" ++ p.q ++ "\n" ++ caret ++ "^");
    }

    // ── 词法 ──

    fn skipSpace(p: *Parser) void {
        while (p.pos < p.q.len and std.ascii.isWhitespace(p.q[p.pos])) p.pos += 1;
    }

    fn isIdent(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    /// 下一个词是关键字 `word`（不分大小写）就吃掉。
    fn keyword(p: *Parser, comptime word: []const u8) bool {
        p.skipSpace();
        const end = p.pos + word.len;
        if (end > p.q.len or !std.ascii.eqlIgnoreCase(p.q[p.pos..end], word)) return false;
        if (end < p.q.len and isIdent(p.q[end])) return false;
        p.pos = end;
        return true;
    }

    fn expectKeyword(p: *Parser, comptime word: []const u8) void {
        if (!p.keyword(word)) p.fail(p.pos, "expected `" ++ word ++ "`");
    }

    fn symbol(p: *Parser, comptime s: []const u8) bool {
        p.skipSpace();
        if (!std.mem.startsWith(u8, p.q[p.pos..], s)) return false;
        p.pos += s.len;
        return true;
    }

    fn expect(p: *Parser, comptime s: []const u8) void {
        if (!p.symbol(s)) p.fail(p.pos, "expected `" ++ s ++ "`");
    }

    fn ident(p: *Parser) []const u8 {
        p.skipSpace();
        const start = p.pos;
        while (p.pos < p.q.len and isIdent(p.q[p.pos])) p.pos += 1;
        if (start == p.pos or std.ascii.isDigit(p.q[start])) p.fail(start, "expected a name");
        return p.q[start..p.pos];
    }

    // ── 语法 ──

    /// order by 里引用 select 的别名：是别名就吃掉并返回那一列，否则不动。
    fn alias(p: *Parser, comptime columns: ?[]const orm.Column) ?Operand {
        const cols = columns orelse return null;
        const save = p.pos;
        p.skipSpace();
        const start = p.pos;
        while (p.pos < p.q.len and isIdent(p.q[p.pos])) p.pos += 1;
        const name = p.q[start..p.pos];
        const next_is_path = p.pos < p.q.len and (p.q[p.pos] == '.' or p.q[p.pos] == '(');
        if (!next_is_path) for (cols) |c| if (std.mem.eql(u8, c.as, name)) return .{ .e = c.e, .T = void, .name = name };
        p.pos = save;
        return null;
    }

    fn orExpr(p: *Parser) orm.Expr {
        var items: []const orm.Expr = &.{p.andExpr()};
        while (p.keyword("or")) items = items ++ &[_]orm.Expr{p.andExpr()};
        return if (items.len == 1) items[0] else .{ .any = items };
    }

    fn andExpr(p: *Parser) orm.Expr {
        var items: []const orm.Expr = &.{p.notExpr()};
        while (p.keyword("and")) items = items ++ &[_]orm.Expr{p.notExpr()};
        return orm.allOf(items);
    }

    fn notExpr(p: *Parser) orm.Expr {
        if (p.keyword("not")) return .{ .not = orm.box(orm.Expr, p.notExpr()) };
        return p.predicate();
    }

    fn predicate(p: *Parser) orm.Expr {
        const start = p.pos;
        const lhs = p.operand();
        if (lhs.boolean) return lhs.e;
        if (p.keyword("is")) {
            const negated = p.keyword("not");
            p.expectKeyword("null");
            return .{ .is_null = .{ .e = orm.box(orm.Expr, lhs.e), .negated = negated } };
        }
        if (p.keyword("in")) {
            p.expect("(");
            var items: []const orm.Expr = &.{};
            while (true) {
                const at = p.pos;
                const item = p.operand();
                p.check(lhs, item, at, "in");
                items = items ++ &[_]orm.Expr{item.e};
                if (!p.symbol(",")) break;
            }
            p.expect(")");
            return .{ .in_list = .{ .e = orm.box(orm.Expr, lhs.e), .items = items } };
        }
        const op: orm.CmpOp = if (p.keyword("like")) .like else if (p.symbol("<=")) .le else if (p.symbol(">=")) .ge else if (p.symbol("<>") or p.symbol("!=")) .ne else if (p.symbol("=")) .eq else if (p.symbol("<")) .lt else if (p.symbol(">")) .gt else p.fail(p.pos, "expected a comparison (= <> < <= > >= like in is)");
        const at = p.pos;
        const rhs = p.operand();
        p.check(lhs, rhs, at, @tagName(op));
        if (lhs.optional) p.fail(start, "put the optional parameter on the right-hand side");
        const e = orm.cmp(op, lhs.e, rhs.e);
        return if (rhs.optional) .{ .optional = .{ .when = .{ .param = rhs.e.param }, .e = orm.box(orm.Expr, e) } } else e;
    }

    /// 两边能不能比较：列和参数按参数的字段类型查，列和字面量按种类查。
    fn check(p: *Parser, comptime lhs: Operand, comptime rhs: Operand, comptime at: usize, comptime op: []const u8) void {
        const T = lhs.T orelse p.fail(at, "the left-hand side of `" ++ op ++ "` must be a column");
        const what = "query `" ++ op ++ "`";
        if (std.mem.eql(u8, op, "like")) return orm.checkText(T, what);
        if (rhs.T) |R| return orm.checkOperand(T, R, what);
        if (rhs.Param) |P| return orm.checkOperand(T, if (rhs.optional) P else P, what);
        if (rhs.literal) |k| switch (k) {
            .number => orm.checkOperand(T, comptime_int, what),
            .string => orm.checkOperand(T, []const u8, what),
        };
    }

    fn operand(p: *Parser) Operand {
        p.skipSpace();
        const start = p.pos;
        if (p.pos >= p.q.len) p.fail(start, "unexpected end of query");
        const c = p.q[p.pos];
        if (c == ':') {
            p.pos += 1;
            const name = p.ident();
            const optional = p.pos < p.q.len and p.q[p.pos] == '?';
            if (optional) p.pos += 1;
            if (!@hasField(p.Args, name)) p.fail(start, "no parameter `" ++ name ++ "` in the arguments");
            const P = @FieldType(p.Args, name);
            return .{ .e = p.l.param(&.{name}), .Param = if (optional) P else P, .optional = optional };
        }
        if (std.ascii.isDigit(c)) {
            while (p.pos < p.q.len and (std.ascii.isDigit(p.q[p.pos]) or p.q[p.pos] == '.')) p.pos += 1;
            return .{ .e = .{ .lit = p.q[start..p.pos] }, .literal = .number };
        }
        if (c == '\'') {
            const end = std.mem.findScalarPos(u8, p.q, p.pos + 1, '\'') orelse p.fail(start, "unterminated string");
            p.pos = end + 1;
            return .{ .e = .{ .lit = p.q[start .. end + 1] }, .literal = .string };
        }
        if (c == '(') {
            p.pos += 1;
            const e = p.orExpr();
            p.expect(")");
            return .{ .e = e, .boolean = true };
        }
        var up: usize = 0;
        while (p.symbol("^")) {
            p.expect(".");
            up += 1;
        }
        if (up >= p.depth) p.fail(start, "`^.` goes past the outermost table");
        return p.path(p.depth - 1 - up, start);
    }

    /// 名字路径：多对一关系一路点下去，最后是列；遇到一对多关系就是 any / none / count。
    fn path(p: *Parser, comptime si: usize, comptime start: usize) Operand {
        const scope = p.scopes[si];
        var E: type = scope.E;
        var at: []const u8 = "";
        // 路径上有可空的外键时，取出来的值可能是 NULL（外键不可空就一定有对应的行）
        var nullable = false;
        while (true) {
            const name = p.ident();
            if (orm.relationOf(E, name)) |rel| {
                p.expect(".");
                if (rel.kind == .one) {
                    if (@typeInfo(@FieldType(E, rel.from)) == .optional) nullable = true;
                    at = orm.joinPath(at, name);
                    E = rel.Target;
                    continue;
                }
                const inner = scope.key ++ "/" ++ orm.joinPath(at, name);
                var sub: orm.Sub = .{ .scope = inner, .outer_scope = scope.key, .outer_path = at, .relation = name };
                const method_at = p.pos;
                const method = p.ident();
                p.expect("(");
                if (std.mem.eql(u8, method, "count")) {
                    p.expect(")");
                    return .{ .e = .{ .count = orm.box(orm.Sub, sub) }, .T = i64, .name = name };
                }
                if (!std.mem.eql(u8, method, "any") and !std.mem.eql(u8, method, "none"))
                    p.fail(method_at, "to-many relation `" ++ name ++ "` supports any(...) / none(...) / count()");
                p.push(inner, rel.Target);
                const cond = p.orExpr();
                p.depth -= 1;
                p.expect(")");
                sub.cond = if (cond == .all) cond.all else &.{cond};
                return .{ .e = .{ .exists = .{ .sub = orm.box(orm.Sub, sub), .negated = method[0] == 'n' } }, .boolean = true };
            }
            if (!@hasField(E, name)) p.fail(start, @typeName(E) ++ " has no column or relation `" ++ name ++ "`");
            const T = @FieldType(E, name);
            return .{ .e = orm.col(scope.key, at, name), .T = if (nullable) orm.Nullable(T) else T, .name = name };
        }
    }
};

const schema = @import("schema.zig");
const User = schema.User;
const expectSql = orm.expectSql;

test "文字：和前两种前端同一条查询，得到同一句 SQL" {
    const q = select(User,
        \\where company.city = :city and company.name like :prefix
        \\  and posts.any(score > :score and comments.any(body like :kw))
        \\  and (age is null or (age < 18 and company_id is not null))
    , .{ .city = "Hangzhou", .prefix = "Acme%", .score = 10, .kw = "%orm%" });
    try expectSql(q, "SELECT t0.id, t0.name, t0.age, t0.company_id, t0.created_at FROM t_user t0" ++
        " LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE t1.city = $1 AND t1.name LIKE $2" ++
        " AND EXISTS (SELECT 1 FROM t_post t2 WHERE t2.user_id = t0.id AND t2.score > $3" ++
        " AND EXISTS (SELECT 1 FROM t_comment t3 WHERE t3.post_id = t2.id AND t3.content LIKE $4))" ++
        " AND (t0.age IS NULL OR (t0.age < 18 AND t0.company_id IS NOT NULL))", &.{
        .{ .text = "Hangzhou" }, .{ .text = "Acme%" }, .{ .int = 10 }, .{ .text = "%orm%" },
    });
}

test "文字：select 列表推出结果行类型，可选条件、外层列、排序和分页" {
    const min_age: ?i32 = null;
    const q = select(User,
        \\select id, name, company.name as company_name, posts.count() as post_count
        \\where age >= :min_age? and posts.none(score < ^.age) and name in ('a', 'b')
        \\order by post_count desc, id
        \\limit :limit
    , .{ .min_age = min_age, .limit = @as(u32, 10) });
    const Row = @TypeOf(q).Row;
    try std.testing.expectEqual(?[]const u8, @FieldType(Row, "company_name"));
    try std.testing.expectEqual(i64, @FieldType(Row, "post_count"));
    try std.testing.expectEqual(i64, @FieldType(Row, "id"));
    try expectSql(q, "SELECT t0.id AS id, t0.name AS name, t1.name AS company_name," ++
        " (SELECT COUNT(*) FROM t_post t2 WHERE t2.user_id = t0.id) AS post_count FROM t_user t0" ++
        " LEFT JOIN t_company t1 ON t1.id = t0.company_id" ++
        " WHERE NOT EXISTS (SELECT 1 FROM t_post t3 WHERE t3.user_id = t0.id AND t3.score < t0.age)" ++
        " AND t0.name IN ('a', 'b')" ++
        " ORDER BY (SELECT COUNT(*) FROM t_post t4 WHERE t4.user_id = t0.id) DESC, t0.id LIMIT $1", &.{.{ .int = 10 }});
}
