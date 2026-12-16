// 仅供逐函数诊断。固定按构造顺序输出，不打印地址、文件路径或临时目录。
// 源位置是原文的字节偏移，保留给对照工具。
import std.io;
import ..sema.types;
import .ir;

fn edge(e: ir.Edge) void {
    io.print($"bb{e.target}(");
    for (e.args, 0..) |id, i| {
        if (i != 0) io.print(", ");
        io.print($"%{id}");
    }
    io.print(")");
}

pub fn dump(f: *const ir.Function) void {
    io.println($"bir fn {f.name} -> {types.type_name(f.a, f.ret)}");
    for (f.blocks.items, 0..) |*b, bb| {
        io.print($"bb{bb}(");
        for (b.params.items, 0..) |id, i| {
            if (i != 0) io.print(", ");
            io.print($"%{id}: {types.type_name(f.a, f.values.items[id].ty)}");
        }
        io.println(")");
        for (b.body.items) |id| {
            const v = &f.values.items[id];
            io.print($"  %{id}: {types.type_name(f.a, v.ty)} = ");
            switch (v.op) {
                .param => unreachable,
                .int => |x| io.print($"const {x}"),
                .bool_ => |x| io.print($"const {x}"),
                .add => |s| io.print($"add.{#tag_name(s.op)} %{s.lhs}, %{s.rhs}"),
                .cmp => |c| io.print($"cmp.{#tag_name(c.op)} %{c.lhs}, %{c.rhs}"),
                .bind => |d| io.print($"bind {d.local.name}, %{d.value}"),
            }
            io.println($" @{v.span.begin}");
        }
        switch (b.end) {
            .open => unreachable,
            .ret => |id| io.print($"  ret %{id}"),
            .jump => |e| {
                io.print("  jump ");
                edge(e);
            },
            .branch => |c| {
                io.print($"  branch %{c.cond}, ");
                edge(c.yes);
                io.print(", ");
                edge(c.no);
            },
        }
        io.println($" @{b.span.begin}");
    }
}
