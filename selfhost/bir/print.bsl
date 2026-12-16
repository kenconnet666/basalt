// 仅供逐函数诊断。固定按构造顺序输出，不打印地址、文件路径或临时目录。
// 源位置是原文的字节偏移，保留给对照工具。
import std.core.io;
import ..sema.types;
import .ir;

fn edge(w: io.Writer, e: ir.Edge) void {
    w.print($"bb{e.target}(").!;
    for (e.args, 0..) |id, i| {
        if (i != 0) w.write(", ").!;
        w.print($"%{id}").!;
    }
    w.write(")").!;
}

pub fn dump(w: io.Writer, f: *const ir.Function) void {
    w.print($"bir fn {f.name} -> {types.type_name(f.a, f.ret)}\n").!;
    for (f.blocks.items, 0..) |*b, bb| {
        w.print($"bb{bb}(").!;
        for (b.params.items, 0..) |id, i| {
            if (i != 0) w.write(", ").!;
            w.print($"%{id}: {types.type_name(f.a, f.values.items[id].ty)}").!;
        }
        w.write(")\n").!;
        for (b.body.items) |id| {
            const v = &f.values.items[id];
            w.print($"  %{id}: {types.type_name(f.a, v.ty)} = ").!;
            switch (v.op) {
                .param => unreachable,
                .layout => |s| w.print($"{if (s.align) "align_of" else "size_of"} {types.type_name(f.a, s.of)}").!,
                .int => |x| w.print($"const {x}").!,
                .bool_ => |x| w.print($"const {x}").!,
                .add => |s| w.print($"add.{#tag_name(s.op)} %{s.lhs}, %{s.rhs}").!,
                .cmp => |c| w.print($"cmp.{#tag_name(c.op)} %{c.lhs}, %{c.rhs}").!,
                .invert => |id0| w.print($"not %{id0}").!,
                .fn_ref => |fn_| w.print($"fn_ref {fn_.symbol}").!,
                .call => |c| {
                    switch (c.target) {
                        .direct => |fn_| w.print($"call {fn_.symbol}(").!,
                        .indirect => |id0| w.print($"call %{id0}(").!,
                    }
                    for (c.args, 0..) |arg, i| {
                        if (i != 0) w.write(", ").!;
                        w.print($"%{arg}").!;
                    }
                    w.write(")").!;
                },
                .bind => |d| w.print($"bind {d.local.name}, %{d.value}").!,
            }
            w.print($" @{v.span.begin}\n").!;
        }
        switch (b.end) {
            .open => unreachable,
            .ret => |id| w.print($"  ret %{id}").!,
            .jump => |e| {
                w.write("  jump ").!;
                edge(w, e);
            },
            .branch => |c| {
                w.print($"  branch %{c.cond}, ").!;
                edge(w, c.yes);
                w.write(", ").!;
                edge(w, c.no);
            },
        }
        w.print($" @{b.span.begin}\n").!;
    }
}
