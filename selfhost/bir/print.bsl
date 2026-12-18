// 仅供逐函数诊断。固定按构造顺序输出，不打印地址、文件路径或临时目录。
// 源位置是原文的字节偏移，保留给对照工具。
import std.core.io;
import basalt.front.types;
import .ir;

fn edge(w: io.Writer, e: ir.Edge) void {
    w.print($"bb{e.target}(").!;
    arguments(w, e.args);
}

fn arguments(w: io.Writer, args: []const ir.Id) void {
    for id, i in args, [0..) {
        if (i != 0) w.write(", ").!;
        w.print($"%{id}").!;
    }
    w.write(")").!;
}

fn call(w: io.Writer, c: ir.Call) void {
    switch (c.target) {
        .direct => |fn_| w.print($"call {fn_.symbol}(").!,
        .indirect => |id0| w.print($"call %{id0}(").!,
        .method => |m| w.print($"method %{m.receiver}.{m.slot}(").!,
        .closure => |id0| w.print($"invoke %{id0}(").!,
    }
    arguments(w, c.args);
}

pub fn dump(w: io.Writer, f: *const ir.Function) void {
    w.print($"bir fn {f.name} -> {types.type_name(f.a, f.ret)}\n").!;
    for scope, i in f.scopes.items, [0..) {
        if (scope.callee) |callee| w.print($"  inline {i + 1} parent {scope.parent} {callee.display} @{scope.span.begin}\n").!;
    }
    for *b, bb in f.blocks.items, [0..) {
        w.print($"bb{bb}(").!;
        for id, i in b.params.items, [0..) {
            if (i != 0) w.write(", ").!;
            w.print($"%{id}: {types.type_name(f.a, f.values.items[id].ty)}").!;
        }
        w.write(")\n").!;
        for id in b.body.items {
            const v = &f.values.items[id];
            w.print($"  %{id}: {types.type_name(f.a, v.ty)} = ").!;
            if (v.fast and (v.op == .cmp and f.values.items[v.op.cmp.lhs].ty.data == .float or
                (v.op == .binary or v.op == .unary) and v.ty.data == .float)) w.write("fast ").!;
            switch (v.op) {
                .param => unreachable,
                .static_slice => |arr| w.print($"static_slice {types.type_name(f.a, arr.ty)}").!,
                .bytes => |s| {
                    // 原始字节可能含换行、零字节或非 UTF-8，限制大文件的诊断体积。
                    const prefix = s[0..#min(64, s.len)];
                    w.print($"bytes {s.len} 0x{prefix:x}").!;
                    if (prefix.len < s.len) w.write("...").!;
                },
                .ref => |src| w.print($"ref %{src}").!,
                .slot => |s| {
                    w.print($"slot {s.local.name}").!;
                    if (s.local.is_param) w.write(" param").!;
                    if (!s.local.is_mut) w.write(" const").!;
                    if (s.local.align != 0) w.print($" align {s.local.align}").!;
                    if (s.init) |src| w.print($", %{src}").! else w.write(", undefined").!;
                },
                .address => |loc| {
                    switch (loc.base) {
                        .slot => |base| w.print($"address slot %{base}").!,
                        .variant => |p| w.print($"address variant %{p.parent}.{p.index} checked={loc.checked}").!,
                        .optional => |base| w.print($"address optional %{base} checked={loc.checked}").!,
                        .array => |base| {
                            w.print($"address array %{base}[%{loc.index.!}]").!;
                            if (loc.checked) w.write(" checked").!;
                        },
                        .global => |g| {
                            w.print($"{if (g.is_threadlocal) "tls" else "global"} @{g.symbol}").!;
                            if (!g.is_mut) w.write(" const").!;
                        },
                        .value => |base| {
                            const t = f.values.items[base].ty;
                            w.print($"address %{base}").!;
                            if (loc.index) |n| {
                                w.print($"[%{n}]").!;
                                if (loc.checked and t.data == .slice) w.write(" checked").!;
                            }
                            if (ir.read_only(t)) w.write(" const").!;
                            if (ir.volatile_access(t)) w.write(" volatile").!;
                        },
                    }
                    for i in loc.fields { w.print($".{i}").!; }
                },
                .numeric => |n| {
                    w.print($"numeric.{#tag_name(n.op)}(").!;
                    arguments(w, n.args);
                },
                .count => |c| w.print($"count {c.from.begin}..{c.to.end}").!,
                .asm => |a| {
                    w.print($"asm \"{a.template}\" \"{a.constraints}\"(").!;
                    arguments(w, a.args);
                },
                .intrinsic => |it| {
                    w.print($"intrinsic.{#tag_name(it.op)}").!;
                    if (it.text.len != 0) w.print($" \"{it.text}\"").!;
                    if (it.mask.len != 0) {
                        w.write(" mask").!;
                        for m in it.mask { w.print($" {m}").!; }
                    }
                    w.write("(").!;
                    arguments(w, it.args);
                },
                .atomic => |a| {
                    w.print($"atomic.{#tag_name(a.op)}").!;
                    switch (a.op) {
                        .load, .store, .fence => |order| w.print($".{#tag_name(order)}").!,
                        .rmw => |m| w.print($".{#tag_name(m.op)}.{#tag_name(m.order)}").!,
                        .cmpxchg => |c| {
                            if (c.weak) w.write(".weak").!;
                            w.print($".{#tag_name(c.success)}.{#tag_name(c.failure)}").!;
                        },
                        .spin_hint => {},
                    }
                    w.write("(").!;
                    arguments(w, a.args);
                },
                .store => |s| w.print($"store %{s.value}, %{s.address}").!,
                .slice => |s| {
                    w.print($"slice %{s.base}, %{s.lo}..").!;
                    if (s.hi) |h| w.print($"%{h}").!;
                },
                .enum_cast => |c| w.print($"enum_cast %{c.value} checked={c.checked}").!,
                .error_number => |id0| w.print($"error_number %{id0}").!,
                .enum_name => |id0| w.print($"enum_name %{id0}").!,
                .resize => |c| w.print($"resize %{c.value} checked={c.checked}").!,
                .int_to_float, .float_to_int_sat, .float_resize, .bit_cast, .array_vector, .bool_to_int => |src| w.print($"{#tag_name(v.op)} %{src}").!,
                .unwrap => |u| w.print($"unwrap %{u.value} checked={u.checked}").!,
                .none => w.write("none").!,
                .unit, .uninitialized, .poison => w.write(#tag_name(v.op)).!,
                .error_text => |src| w.print($"error_text %{src}").!,
                .error_name => |name| w.print($"error.{name}").!,
                .success => |x| {
                    w.write("success").!;
                    if (x) |n| w.print($" %{n}").!;
                },
                .assertion => |ex| w.print($"assertion.{#tag_name(ex.kind)} %{ex.ok}").!,
                .same_len => |l| w.print($"same_len %{l.first}, %{l.other}").!,
                .trace => |begin| w.print($"trace begin={begin}").!,
                .expect => |h| w.print($"expect %{h.cond}, {h.likely}").!,
                .hash => |h| {
                    w.print($"hash.{#tag_name(h.kind)} %{h.input}").!;
                    if (h.other) |rhs| w.print($", %{rhs}").!;
                },
                .load => |src| w.print($"load %{src}").!,
                .len => |src| w.print($"len %{src}").!,
                .array_len => |src| w.print($"array_len %{src}").!,
                .ptr => |src| w.print($"ptr %{src}").!,
                .ptr_cast => |src| w.print($"ptr_cast %{src}").!,
                .const_cast => |src| w.print($"const_cast %{src}").!,
                .int_from_ptr => |src| w.print($"int_from_ptr %{src}").!,
                .ptr_from_int => |src| w.print($"ptr_from_int %{src}").!,
                .closure_ctx => |src| w.print($"closure_ctx %{src}").!,
                .offset => |o| w.print($"offset %{o.base} {if (o.subtract) "-" else "+"} %{o.count}").!,
                .freeze => |src| w.print($"freeze %{src}").!,
                .assume_zero_end => |src| w.print($"assume_zero_end %{src}").!,
                .some => |src| w.print($"some %{src}").!,
                .has => |src| w.print($"has %{src}").!,
                .has_at => |src| w.print($"has_at %{src}").!,
                .tag_at => |src| w.print($"tag_at %{src}").!,
                .widen_error => |src| w.print($"widen_error %{src}").!,
                .failure => |src| w.print($"failure %{src}").!,
                .is_error => |src| w.print($"is_error %{src}").!,
                .error_code => |src| w.print($"error_code %{src}").!,
                .payload => |src| w.print($"payload %{src}").!,
                .layout => |s| w.print($"{if (s.align) "align_of" else "size_of"} {types.type_name(f.a, s.of)}").!,
                .int => |x| w.print($"const {x}").!,
                .float_bits => |bits| w.print($"float 0x{bits:x}").!,
                .bool_ => |x| w.print($"const {x}").!,
                .binary => |bin| w.print($"{bin.name()} %{bin.lhs}, %{bin.rhs}").!,
                .cmp => |c| w.print($"cmp.{#tag_name(c.op)} %{c.lhs}, %{c.rhs}").!,
                .unary => |u| w.print($"{#tag_name(u.op)} %{u.operand}").!,
                .array => |args| {
                    w.write("array(").!;
                    arguments(w, args);
                },
                .array_item => |item| w.print($"array_item %{item.base}[%{item.index}] checked={item.checked}").!,
                .array_view => |src| w.print($"array_view %{src}").!,
                .record => |args| {
                    w.write("record(").!;
                    arguments(w, args);
                },
                .field => |field| w.print($"field %{field.base}.{field.index}").!,
                .variant => |u| {
                    w.print($"variant {u.index}").!;
                    if (u.value) |src| w.print($", %{src}").!;
                },
                .tag => |src| w.print($"tag %{src}").!,
                .project => |p| {
                    w.print($"project %{p.base}.{p.index}").!;
                    if (p.checked) w.write(" checked").!;
                },
                .fn_ref => |fn_| w.print($"fn_ref {fn_.symbol}").!,
                .iface => |it| {
                    w.print($"iface %{it.context} {it.table}(").!;
                    for slot, i in it.slots, [0..) {
                        if (i != 0) w.write(", ").!;
                        w.write(if (slot) |fn_| fn_.symbol else "_").!;
                    }
                    w.write(")").!;
                },
                .closure => |c| {
                    w.print($"closure {c.func.symbol}").!;
                    if (c.context) |id0| w.print($" %{id0}").!;
                },
                .call => |c| call(w, c),
                .bind => |d| w.print($"bind {d.local.name}, %{d.value}").!,
            }
            w.print($" @{v.span.begin}\n").!;
        }
        switch (b.end) {
            .open => unreachable,
            .unreachable_ => w.write("  unreachable").!,
            .missing_case => w.write("  missing_case").!,
            .switch_ => |sw| {
                w.print($"  switch %{sw.subject}").!;
                for cs in sw.cases {
                    w.write("\n    case").!;
                    for n in cs.values { w.print($" {n}").!; }
                    for range in cs.ranges { w.print($" {range.lo}...{range.hi}").!; }
                    for name in cs.errors { w.print($" error.{name}").!; }
                    w.print($" -> bb{cs.target}").!;
                    if (cs.hint != .none) w.print($" {#tag_name(cs.hint)}").!;
                }
                w.print($"\n    default -> bb{sw.otherwise}").!;
                if (sw.otherwise_hint != .none) w.print($" {#tag_name(sw.otherwise_hint)}").!;
            },
            .call_exit => |c| {
                w.write("  noreturn ").!;
                call(w, c);
            },
            .tail => |c| {
                w.write("  tail ").!;
                call(w, c);
            },
            .trap => w.write("  trap").!,
            .panic => |id| w.print($"  panic %{id}").!,
            .panic_error => |id| w.print($"  panic_error %{id}").!,
            .ret_void => w.write("  ret").!,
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
