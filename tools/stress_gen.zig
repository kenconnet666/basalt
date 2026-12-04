//! 编译耗时的压力样板生成器：50 个实体，每个 4 个多对一 + 2 个一对多，每个实体 4 条查询。
//! 用法（在 src/orm 里，生成的文件要和 orm.zig、chain.zig 放在一起）：
//!   zig run ../../tools/stress_gen.zig           生成 gen_stress_*.zig（不进仓库）
//!   zig run --dep schema -Mroot=../../tools/refgen.zig -Mschema=gen_stress_schema.zig -- gen_stress_refs.zig gen_stress_schema.zig
//!   zig test -fno-llvm -fno-lld gen_stress_baseline.zig / gen_stress_chain.zig   分别计时，差是查询的编译耗时

const std = @import("std");

const entities = 50;

pub fn main(init: std.process.Init) !void {
    const files = [_]struct { name: []const u8, body: *const fn (*std.Io.Writer, usize) std.Io.Writer.Error!void, header: []const u8 }{
        .{ .name = "gen_stress_schema.zig", .body = schemaEntity, .header = "const orm = @import(\"orm.zig\");\n" },
        .{ .name = "gen_stress_baseline.zig", .body = baseline, .header = header },
        .{ .name = "gen_stress_chain.zig", .body = chainQueries, .header = header ++ "const refs = @import(\"gen_stress_refs.zig\");\n" },
    };
    for (files) |f| {
        var out: std.Io.Writer.Allocating = .init(init.gpa);
        defer out.deinit();
        try out.writer.writeAll("// 生成的，不要手改：zig run stress_gen.zig\n");
        try out.writer.writeAll(f.header);
        for (0..entities) |i| try f.body(&out.writer, i);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = f.name, .data = out.written() });
    }
}

const header =
    \\const std = @import("std");
    \\const orm = @import("orm.zig");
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

fn schemaEntity(w: *std.Io.Writer, i: usize) !void {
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

fn baseline(w: *std.Io.Writer, i: usize) !void {
    if (i == 0) try w.writeAll("test \"baseline\" { std.mem.doNotOptimizeAway(@sizeOf(s.E0)); }\n");
}

fn chainQueries(w: *std.Io.Writer, i: usize) !void {
    try w.print(
        \\test "chain e{d}" {{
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
