//! 编译耗时的压力样板生成器：50 个实体（每个有多对一 next 和一对多 prevs），每种写法每个实体 4 条查询。
//! 用法（在本目录）：zig run stress_gen.zig，生成 gen_stress_*.zig（不进仓库），再分别 zig test 计时。
//! 代码生成的那份还要先生成引用：
//! zig run --dep schema -Mroot=refgen.zig -Mschema=gen_stress_schema6.zig -- gen_stress_refs6.zig gen_stress_schema6.zig

const std = @import("std");

const entities = 50;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const files = [_]struct { name: []const u8, body: *const fn (*std.Io.Writer, usize) std.Io.Writer.Error!void, header: []const u8 }{
        .{ .name = "gen_stress_schema.zig", .body = schemaEntity, .header = "const orm = @import(\"orm.zig\");\n" },
        .{ .name = "gen_stress_baseline.zig", .body = baseline, .header = header },
        .{ .name = "gen_stress_literal.zig", .body = literal, .header = header },
        .{ .name = "gen_stress_proxy.zig", .body = proxy, .header = header },
        .{ .name = "gen_stress_text.zig", .body = text, .header = header },
        .{ .name = "gen_stress_chain.zig", .body = chainQueries, .header = header },
        // 关系多的样板：每个实体 4 个多对一 + 2 个一对多，属性式导航展开的类型多
        .{ .name = "gen_stress_schema6.zig", .body = schema6Entity, .header = "const orm = @import(\"orm.zig\");\n" },
        .{ .name = "gen_stress_chain6.zig", .body = chain6Queries, .header = header6 },
        .{ .name = "gen_stress_literal6.zig", .body = literal6Queries, .header = header6 },
        // 代码生成的引用：先跑 refgen.zig 生成 gen_stress_refs6.zig（见文件头）
        .{ .name = "gen_stress_chainc6.zig", .body = chainc6Queries, .header = header6 ++ "const refs = @import(\"gen_stress_refs6.zig\");\n" },
    };
    for (files) |f| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.writeAll("// 生成的，不要手改：zig run stress_gen.zig\n");
        try out.writer.writeAll(f.header);
        for (0..entities) |i| try f.body(&out.writer, i);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f.name, .data = out.written() });
    }
}

const header =
    \\const std = @import("std");
    \\const orm = @import("orm.zig");
    \\const literal = @import("literal.zig");
    \\const proxy = @import("proxy.zig");
    \\const text = @import("text.zig");
    \\const chain = @import("chain.zig");
    \\const s = @import("gen_stress_schema.zig");
    \\fn sink(q: anytype) !void {
    \\    var buf: [4096]u8 = undefined;
    \\    var w: std.Io.Writer = .fixed(&buf);
    \\    var params: [16]orm.Value = undefined;
    \\    const n = try q.render(&w, &params);
    \\    std.mem.doNotOptimizeAway(n + w.end);
    \\}
    \\
;

const header6 = header[0..std.mem.find(u8, header, "gen_stress_schema.zig").?] ++ "gen_stress_schema6.zig" ++
    header[std.mem.find(u8, header, "gen_stress_schema.zig").? + "gen_stress_schema.zig".len ..];

fn schema6Entity(w: *std.Io.Writer, i: usize) !void {
    const e = entities;
    try w.print(
        \\pub const E{d} = struct {{
        \\    id: i64,
        \\    name: []const u8,
        \\    score: i32,
        \\    a_id: ?i64,
        \\    b_id: i64,
        \\    c_id: ?i64,
        \\    d_id: i64,
        \\    pub const table = "t_e{d}";
        \\    pub const relations = .{{
        \\        .a = orm.one(E{d}, .a_id, .id), .b = orm.one(E{d}, .b_id, .id), .c = orm.one(E{d}, .c_id, .id), .d = orm.one(E{d}, .d_id, .id),
        \\        .xs = orm.many(E{d}, .id, .a_id), .ys = orm.many(E{d}, .id, .b_id),
        \\    }};
        \\}};
        \\
    , .{ i, i, (i + 1) % e, (i + 2) % e, (i + 3) % e, (i + 4) % e, (i + e - 1) % e, (i + e - 2) % e });
}

fn chainQueries(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "chain e{d}" {{
        \\    const arg: ?i32 = 3;
        \\    const r = chain.ref(s.E{d});
        \\    const p = r.prevs.it;
        \\    try sink(chain.from(s.E{d}).where(.{{ r.name.like("a%"), r.next.next.score.gt(1) }}).orderBy(.{{r.id.desc()}}));
        \\    try sink(chain.from(s.E{d}).where(.{{ if (arg) |a| r.score.ge(a) else null, r.prevs.any(.{{ p.name.eq("x"), p.next.name.eq("y") }}) }}));
        \\    try sink(chain.from(s.E{d}).where(.{{chain.or_(.{{ r.score.eq(1), r.next.name.startsWith("p") }})}}).limit(10));
        \\    try sink(chain.from(s.E{d}).where(.{{r.next.prevs.count().gt(2)}}));
        \\}}
        \\
    , .{ i, i, i, i, i, i });
}

fn chain6Queries(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "chain6 e{d}" {{
        \\    const arg: ?i32 = 3;
        \\    const r = chain.ref(s.E{d});
        \\    const x = r.xs.it;
        \\    try sink(chain.from(s.E{d}).where(.{{ r.name.like("a%"), r.a.b.score.gt(1) }}).orderBy(.{{r.id.desc()}}));
        \\    try sink(chain.from(s.E{d}).where(.{{ if (arg) |v| r.score.ge(v) else null, r.xs.any(.{{ x.name.eq("x"), x.c.name.eq("y") }}) }}));
        \\    try sink(chain.from(s.E{d}).where(.{{chain.or_(.{{ r.score.eq(1), r.d.name.startsWith("p") }})}}).limit(10));
        \\    try sink(chain.from(s.E{d}).where(.{{r.b.ys.count().gt(2)}}));
        \\}}
        \\
    , .{ i, i, i, i, i, i });
}

fn chainc6Queries(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "chainc6 e{d}" {{
        \\    const arg: ?i32 = 3;
        \\    const r = refs.e{d};
        \\    const x = r.xs().it;
        \\    try sink(chain.from(s.E{d}).where(.{{ r.name.like("a%"), r.a().b().score.gt(1) }}).orderBy(.{{r.id.desc()}}));
        \\    try sink(chain.from(s.E{d}).where(.{{ if (arg) |v| r.score.ge(v) else null, r.xs().any(.{{ x.name.eq("x"), x.c().name.eq("y") }}) }}));
        \\    try sink(chain.from(s.E{d}).where(.{{chain.or_(.{{ r.score.eq(1), r.d().name.startsWith("p") }})}}).limit(10));
        \\    try sink(chain.from(s.E{d}).where(.{{r.b().ys().count().gt(2)}}));
        \\}}
        \\
    , .{ i, i, i, i, i, i });
}

fn literal6Queries(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "literal6 e{d}" {{
        \\    const arg: ?i32 = 3;
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .name = .{{ .like = "a%" }}, .a = .{{ .b = .{{ .score = .{{ .gt = 1 }} }} }} }}, .order_by = .{{ .id = .desc }} }}));
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .score = .{{ .ge = literal.opt(arg) }}, .xs = .{{ .any = .{{ .name = "x", .c = .{{ .name = "y" }} }} }} }} }}));
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .@"or" = .{{ .{{ .score = 1 }}, .{{ .d = .{{ .name = .{{ .starts_with = "p" }} }} }} }} }}, .limit = @as(u32, 10) }}));
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .b = .{{ .ys = .{{ .count = .{{ .gt = 2 }} }} }} }} }}));
        \\}}
        \\
    , .{ i, i, i, i, i });
}

fn schemaEntity(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\pub const E{d} = struct {{
        \\    id: i64,
        \\    name: []const u8,
        \\    score: i32,
        \\    next_id: ?i64,
        \\    pub const table = "t_e{d}";
        \\    pub const relations = .{{ .next = orm.one(E{d}, .next_id, .id), .prevs = orm.many(E{d}, .id, .next_id) }};
        \\}};
        \\
    , .{ i, i, (i + 1) % entities, (i + entities - 1) % entities });
}

fn baseline(w: *std.Io.Writer, i: usize) !void {
    if (i == 0) try w.writeAll("test \"baseline\" { std.mem.doNotOptimizeAway(@sizeOf(s.E0)); }\n");
}

fn literal(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "literal e{d}" {{
        \\    const arg: ?i32 = 3;
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .name = .{{ .like = "a%" }}, .next = .{{ .next = .{{ .score = .{{ .gt = 1 }} }} }} }}, .order_by = .{{ .id = .desc }} }}));
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .score = .{{ .ge = literal.opt(arg) }}, .prevs = .{{ .any = .{{ .name = "x", .next = .{{ .name = "y" }} }} }} }} }}));
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .@"or" = .{{ .{{ .score = 1 }}, .{{ .next = .{{ .name = .{{ .starts_with = "p" }} }} }} }} }}, .limit = @as(u32, 10) }}));
        \\    try sink(literal.select(s.E{d}, .{{ .where = .{{ .next = .{{ .prevs = .{{ .count = .{{ .gt = 2 }} }} }} }} }}));
        \\}}
        \\
    , .{ i, i, i, i, i });
}

fn proxy(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "proxy e{d}" {{
        \\    const arg: ?i32 = 3;
        \\    const r = proxy.ref(s.E{d});
        \\    const p = r.many(.prevs).ref();
        \\    try sink(proxy.select(s.E{d}, .{{ .where = .{{ r.c.name.like("a%"), r.one(.next).one(.next).c.score.gt(1) }}, .order_by = .{{r.c.id.desc()}} }}));
        \\    try sink(proxy.select(s.E{d}, .{{ .where = .{{ r.c.score.ge(proxy.opt(arg)), r.many(.prevs).any(.{{ p.c.name.eq("x"), p.one(.next).c.name.eq("y") }}) }} }}));
        \\    try sink(proxy.select(s.E{d}, .{{ .where = .{{proxy.or_(.{{ r.c.score.eq(1), r.one(.next).c.name.startsWith("p") }})}}, .limit = @as(u32, 10) }}));
        \\    try sink(proxy.select(s.E{d}, .{{ .where = .{{r.one(.next).many(.prevs).count().gt(2)}} }}));
        \\}}
        \\
    , .{ i, i, i, i, i, i });
}

fn text(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "text e{d}" {{
        \\    const arg: ?i32 = 3;
        \\    try sink(text.select(s.E{d}, "where name like :a and next.next.score > :b order by id desc", .{{ .a = "a%", .b = 1 }}));
        \\    try sink(text.select(s.E{d}, "where score >= :s? and prevs.any(name = :x and next.name = :y)", .{{ .s = arg, .x = "x", .y = "y" }}));
        \\    try sink(text.select(s.E{d}, "where (score = :s or next.name like :p) limit :n", .{{ .s = 1, .p = "p%", .n = @as(u32, 10) }}));
        \\    try sink(text.select(s.E{d}, "where next.prevs.count() > :c", .{{ .c = 2 }}));
        \\}}
        \\
    , .{ i, i, i, i, i });
}
