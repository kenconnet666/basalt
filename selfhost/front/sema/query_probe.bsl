//*
查询里的补全：翻成 SQL 的 lambda 不走普通的“取成员”，范围变量的列、关系、分组的聚合在这里列；数据源、查询后面还能接哪些子句也在这里。

    db.from(User).|                      → where、order_by、select、join……（每个带着 lambda 的骨架）
    .where(|u| => u.|)                   → User 的列，和它的关系
    .where(|u| => u.posts.|)             → any、count、sum……（对多关系上能写的）
    .group_by(|p| => p.city).select(|g| => g.|)   → key、count、sum……
    .where(|u| => u.name.|)              → 各方言都有的字符串函数；日期是 year、month……
*//

import std.core.mem;
import std.core.fmt;
import basalt.syntax.ast;
import .query_chain;
import .code_index.{SymbolKind, probe_type, probe_method};

// 能接着写的一个调用：填进去的片段、一句说明
const Call = struct { name: []const u8, insert: []const u8, docs: []const u8 = "" };

const clauses = [_]Call{
    .{ .name = "where", .insert = "where(|${1:x}| => $0)" },
    .{ .name = "order_by", .insert = "order_by(|${1:x}| => $0)" },
    .{ .name = "order_by_desc", .insert = "order_by_desc(|${1:x}| => $0)" },
    .{ .name = "then_by", .insert = "then_by(|${1:x}| => $0)" },
    .{ .name = "then_by_desc", .insert = "then_by_desc(|${1:x}| => $0)" },
    .{ .name = "select", .insert = "select(|${1:x}| => $0)" },
    .{ .name = "join", .insert = "join(${1:source}, |${2:a}, ${3:b}| => $0)" },
    .{ .name = "left_join", .insert = "left_join(${1:source}, |${2:a}, ${3:b}| => $0)" },
    .{ .name = "right_join", .insert = "right_join(${1:source}, |${2:a}, ${3:b}| => $0)" },
    .{ .name = "cross_join", .insert = "cross_join(${1:source})" },
    .{ .name = "group_by", .insert = "group_by(|${1:x}| => $0)" },
};

const aggregates = [_]Call{
    .{
        .name = "count",
        .insert = "count()",
        .docs = "count(): how many rows; count(|x| => condition): how many match"
    },
    .{ .name = "sum", .insert = "sum(|${1:x}| => $0)", .docs = "the sum of a column" },
    .{ .name = "min", .insert = "min(|${1:x}| => $0)", .docs = "the smallest value of a column" },
    .{ .name = "max", .insert = "max(|${1:x}| => $0)", .docs = "the largest value of a column" },
    .{ .name = "avg", .insert = "avg(|${1:x}| => $0)", .docs = "the average of a column" },
    .{ .name = "count_distinct", .insert = "count_distinct(|${1:x}| => $0)", .docs = "how many different values" },
    .{
        .name = "join_text",
        .insert = "join_text(|${1:x}| => $2, \"${3:, }\")",
        .docs = "the values joined into one text"
    },
};

// 对多关系上，除了聚合
const on_many = [_]Call{
    .{ .name = "any", .insert = "any(|${1:x}| => $0)", .docs = "there is a related row that matches (EXISTS)" },
    .{ .name = "all", .insert = "all(|${1:x}| => $0)", .docs = "every related row matches (true with none)" },
    .{ .name = "where", .insert = "where(|${1:x}| => $0)", .docs = "only the related rows that match" },
    .{ .name = "order_by", .insert = "order_by(|${1:x}| => $0)", .docs = "the related rows, sorted" },
    .{
        .name = "order_by_desc",
        .insert = "order_by_desc(|${1:x}| => $0)",
        .docs = "the related rows, sorted from the largest"
    },
    .{ .name = "take", .insert = "take(${1:1})", .docs = "only the first rows (a number written here)" },
    .{ .name = "skip", .insert = "skip(${1:1})", .docs = "all but the first rows (a number written here)" },
    .{
        .name = "group_join",
        .insert = "group_join()",
        .docs = "one LEFT JOIN of a grouped subquery for all the aggregates that write it, instead of a subquery each"
    },
    .{ .name = "select", .insert = "select(|${1:x}| => $0)", .docs = "the related rows as a list in the result" },
};

// 日期的列上能写的（query_expr 的 date_call、is_date_part 认的）；only：只有 Date、只有 DateTime 的列上有
const DateKind = enum { both, date, time };
const DatePart = struct { name: []const u8, only: DateKind = .both };
const DateCall = struct { call: Call, only: DateKind = .both };
const date_parts = [_]DatePart{
    .{ .name = "year" }, .{ .name = "month" }, .{ .name = "day" }, .{ .name = "hour", .only = .time },
    .{ .name = "minute", .only = .time }, .{ .name = "second", .only = .time }
};
const date_calls = [_]DateCall{
    .{ .call = .{ .name = "add_days", .insert = "add_days(${1:1})", .docs = "that many days later" } },
    .{ .call = .{ .name = "add_months", .insert = "add_months(${1:1})", .docs = "that many months later" } },
    .{ .call = .{ .name = "add_years", .insert = "add_years(${1:1})", .docs = "that many years later" } },
    .{
        .call = .{ .name = "add_hours", .insert = "add_hours(${1:1})", .docs = "that many hours later" }, .only = .time
    },
    .{
        .call = .{ .name = "add_minutes", .insert = "add_minutes(${1:1})", .docs = "that many minutes later" },
        .only = .time
    },
    .{
        .call = .{ .name = "add_seconds", .insert = "add_seconds(${1:1})", .docs = "that many seconds later" },
        .only = .time
    },
    .{ .call = .{ .name = "date", .insert = "date()", .docs = "the day it falls on (group by it)" }, .only = .time },
    .{ .call = .{ .name = "day_of_year", .insert = "day_of_year()", .docs = "1 to 366" } },
    .{ .call = .{ .name = "weekday", .insert = "weekday()", .docs = "the day of the week" } },
    .{
        .call = .{ .name = "to_days", .insert = "to_days()", .docs = "days since a fixed day: subtract two of them" },
        .only = .date
    },
    .{
        .call = .{
            .name = "days_until",
            .insert = "days_until(${1:other})",
            .docs = "how many days to the other date"
        },
        .only = .date
    },
    .{
        .call = .{
            .name = "seconds_until", .insert = "seconds_until(${1:other})",
            .docs = "how many seconds to the other time"
        },
        .only = .time
    },
};

// 文字、数的列上编译器自己翻的（query_expr 的 method_call），别的在数据源的 Methods 里
const text_calls = [_][]const u8{
    "contains", "starts_with", "ends_with", "trim", "trim_start", "trim_end", "to_lower_ascii", "to_upper_ascii"
};
const number_calls = [_][]const u8{ "abs", "min", "max" };

fn add_call(c: *Checker, x: *const Call, docs: []const u8, also: []const []const u8 = &.{}) void {
    const p = c.w.opts.probe.!;
    for it in p.items.items { if (it.label == x.name) return; }
    p.items.push(p.a, .{ .label = x.name, .kind = .method, .insert = x.insert, .docs, .also });
}

/// base 的类型是 t，后面取成员：是数据源、查询的话，还能接子句；数据源（db.from(User)）还能直接接整行的查询上的（to_list、count）
pub fn after_source(b: *Body, base: *ast.Node, t: *Type) void {
    if (is_err(t) or !(is_sql_source(b, t) or is_query_type(b, t))) return;
    for *x in clauses { add_call(b.x.c, x, clause_doc(x.name), query_chain.other_names(x.name)); }
    if (query_chain.whole_rows(b, base)) |q| probe_type(b.x.c, trial_type(b, q), false);
    const p = b.x.c.w.opts.probe.!;
    p.items.retain(|x| => !(x.kind == .method and x.label in protocol));
}

// 编译器自己调的那几个（拼查询、连表、分组、关系），不是给人写的
const protocol = [_][]const u8{ "run_query", "run_join", "param", "rel", "nest", "grouped_by", "left", "shape" };

/// 翻成 SQL 的表达式里的 base.探针
pub fn in_row(cx: *Cx, base: *ast.Node) void {
    const c = cx.b.x.c;
    const p = c.w.opts.probe.!;
    if (cx.group_name) |g| {
        if (base.data is .ident name) if (name == g) {
            p.hit = true;
            p.member = true;
            add(c, "key", .field, "the group's key");
            for *x in aggregates { add_call(c, x, x.docs); }
            return;
        };
        if (base.data is .field f) if (f.name == "key" and f.base.data == .ident and f.base.data.ident == g) {
            p.hit = true;
            p.member = true;
            for n in cx.group_fields.items { add(c, n, .field, "a column of the group's key"); }
            return;
        };
    }
    const t = cx.chain_type(base) ?? { // posts.where(|p| => …).|：直接读的别的源
        if (cx.sub_owner(rows_of(base).src) != null) many_rows(c);
        return;
    };
    if (base.data is .field f) if (cx.chain_type(f.base)) |bt| if (cx.relation_of(bt, f.name)) |r| if (r.many)
        return many_rows(c);
    const text = is_string(t);
    if (text or t.data == .int or t.data == .float or t.data == .decimal) { // 各方言里怎么写都定好了的那几个
        p.hit = true;
        p.member = true;
        if (text) add(c, "len", .field, "usize");
        const own: []const []const u8 = if (text) &text_calls else &number_calls;
        for name in own { column_method(cx.b, t, name); }
        if (cx.methods) |m| if (m.named()) |nd| {
            var it = nd.methods.iter();
            while (it.next()) |e| column_method(cx.b, t, e.key);
            var gi = nd.generic_fns.iter();
            while (gi.next()) |e| column_method(cx.b, t, e.key);
        };
        return;
    }
    if (is_date_type(t)) {
        p.hit = true;
        p.member = true;
        const time = t.named().!.name == "std.core.time.DateTime";
        for x in date_parts { if (time or x.only == .both) add(c, x.name, .field, "this part of the date"); }
        for *x in date_calls {
            if (x.only == .both or (x.only == .time) == time) add_call(c, &x.call, x.call.docs);
        }
        return;
    }
    // JSON 列里的一串结构体（o.body.items）：同对多关系
    if (t.data == .slice and t.data.slice.elem.data == .struct_) return many_rows(c);
    probe_type(c, t, false);
    relations(cx, t);
}

// 列上的方法就是标准库里同名的那个（签名、说明都是它的）；t 上没有的（文字没有 sign）不列
fn column_method(b: *Body, t: *Type, name: []const u8) void {
    if (builtin_method(b, t, name)) |s| probe_method(b.x.c, name, s);
}

// 对着几行的（对多关系、子查询）：能写的聚合、能接着写的子句
fn many_rows(c: *Checker) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    for *x in on_many { add_call(c, x, x.docs); }
    for *x in aggregates { add_call(c, x, x.docs); }
}

fn add(c: *Checker, label: []const u8, kind: SymbolKind, detail: []const u8) void {
    const p = c.w.opts.probe.!;
    for it in p.items.items { if (it.label == label) return; }
    p.items.push(p.a, .{ .label = mem.dupe(p.a, u8, label), .kind, .detail });
}

// 实体 t 的关系：数据源带着 Schema 的在关系图里，不然是实体上的 relations
fn relations(cx: *Cx, t: *Type) void {
    const c = cx.b.x.c;
    const a = c.w.opts.probe.!.a;
    if (cx.schema) |g| {
        const graph = type_member_value(cx.b, g, "graph", cx.span, .{}, null);
        const owner = const_field(graph, (t.named() ?? return).display);
        if (owner != null and owner.ty.data == .struct_) {
            for f in owner.ty.data.struct_.fields.items {
                const r = const_field(owner, f.name) ?? continue;
                const to = const_field(r, "target") ?? continue;
                const shown = if (to.data == .type_value) tname(cx.b, to.data.type_value) else "";
                add(c, f.name, .field, fmt.alloc_print(a, $"→ {shown}"));
            }
        }
    }
    const s = type_member(c.w, t, "relations") ?? return;
    const d = s.decl ?? return;
    if (d.data != .var_decl) return;
    var v = d.data.var_decl.value ?? return;
    if (v.data == .comptime_expr) v = v.data.comptime_expr;
    if (v.data != .anon_init) return;
    for it in v.data.anon_init { if (it.name.len != 0) add(c, it.name, .field, "relation"); }
}
