//! 编译耗时的压力样板生成器：50 个实体（每个有多对一 next 和一对多 prevs），每种写法每个实体 4 条查询。
//! 用法（在本目录）：zig run stress_gen.zig，生成 gen_stress_*.zig（不进仓库），再分别 zig test 计时。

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
