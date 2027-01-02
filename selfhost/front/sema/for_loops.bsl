//*
for 的检查和降级（syntax.md 第 11 节）：区间、切片 / 数组、多个序列一起走、迭代器（next 返回可选值）、编译期展开的 inline for，
循环的属性（@unroll 这些）。从 body.bsl 拆出来：收 b: *Body 的自由函数，同一个文件夹里 pub 的直接看得见。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .stale;
import .types;

const ForSource = struct {
    seq: ?*hir.Expr = null, // 切片 / 数组（存进隐藏变量的）
    lo: ?*hir.Expr = null, // 区间的起点
    hi: ?*hir.Expr = null, // 区间的终点（不封顶的没有）
    inclusive: bool = false,
    open_left: bool = false,
};

pub fn addr_of(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (e.data == .local) e.data.local.used = true;
    return mk(
        b,
        b.tt()
            .pointer_of(.{
                .elem = e.ty,
                .is_const = !is_mutable(e),
                .many = false,
                .zero_end = false,
                .is_volatile = hir.is_volatile(e)
            }),
        span,
        .{ .addr_of = e }
    );
}

// 变量、它的字段（m、self.map、p.a.b）是什么类型，指针看指着的；别的写法是 null。只看名字，不报错、不算用过
pub fn path_type(b: *Body, n: *const ast.Node) ?*Type {
    var t: *Type = undefined;
    if (n.data is .ident name) {
        t = (b.find_local(name) ?? return null).ty;
    } else if (n.data is .field f) {
        const of = path_type(b, f.base) ?? return null;
        if (of.data != .struct_) return null;
        var found: ?*Type = null;
        for x in of.data.struct_.fields.items { if (x.name == f.name) found = x.ty; }
        t = found ?? return null;
    } else if (n.data is .deref x) { // m.*：同 m
        t = path_type(b, x) ?? return null;
    } else return null;
    return if (t.data == .pointer and !t.data.pointer.many) t.data.pointer.elem else t;
}

fn is_map(t: *Type) bool {
    return types.made_by(t, &.{
        "HashMap(", "ArrayHashMap(", "SortedMap(", "SortedIter(", "SortedBack(", "EnumArray(", "ArenaMap("
    });
}

// for v in m.values()、for k in m.keys()、for k, v in m.items()（别的语言的写法）：说这里怎么写、带改法，给照这样改好的一个 for，
// 里面的接着查；不是是 null
//
// for k, v in m 见 pair_of_map
fn over_map(b: *Body, f: *ast.For) ?*ast.For {
    if (f.operands.len != 1 or f.captures.len == 0) return null;
    const op = f.operands[0];
    const call = if (op.data is .call x) x else return null;
    const view = if (call.callee.data is .field x) x else return null;
    const both = view.name in .{ "items", "entries", "iterator", "entry_set", "entrySet" };
    const part = switch (view.name) { "values" => "value", "keys", "key_set", "keySet" => "key", else => "" };
    if ((!both and part.len == 0) or call.args.len != 0) return null;
    const t = path_type(b, view.base) ?? return null;
    if (!is_map(t)) return null;
    if (method_of_any(b, t, view.name)) { // 自己有的（ArrayHashMap.items）照平常的来；要分配器才抄得出来的（HashMap.keys(a)），这样写的还是要遍历
        const own = method_of(b.x.c.w, t, view.name);
        if (own == null or own.decl.params.len < 2) return null;
    }
    if (f.captures.len > (if (both) 2 else 1)) return null;
    for c in f.captures { if (c.by_ref or c.destructure) return null; }
    const m = b.x.c.span_text(b.at(view.base.span));
    rep(
        b, "S012", view.name_span,
        $"a map is looped over as it is: 'for k, v in {m} {{ … }}', or 'for e in {m} {{ … e.key … e.value … }}'"
    );
    const names: []const []const u8 = if (part.len != 0) &.{part} else &.{ "key", "value" };
    const first = f.captures[0].span;
    const last = f.captures[^1].span;
    const rest = Edit{ .span = b.at(.{ .begin = view.base.span.end, .end = op.span.end }), .text = "" };
    const out = mem.create(b.al(), ast.For);
    out.* = f.*;
    out.operands = mem.dupe(b.al(), *ast.Node, &.{view.base});
    if (both) {
        b.x.c.w.fix(fmt.alloc_print(b.al(), $"loop over '{m}'"), &.{rest});
        return out;
    }
    const fields = mem.alloc(b.al(), ast.PatField, f.captures.len);
    var text: []const u8 = "";
    for *x, c, i in fields, f.captures, [0..) {
        const sub = mem.create(b.al(), ast.Capture);
        sub.* = c;
        x.* = .{ .name = names[i], .span = c.span, .sub };
        const one = if (c.name == names[i]) fmt.alloc_print(b.al(), $".{c.name}")
            else fmt.alloc_print(b.al(), $".{names[i]} = {c.name}");
        text = if (i == 0) one else fmt.alloc_print(b.al(), $"{text}, {one}");
    }
    out.captures = mem.dupe(b.al(), ast.Capture, &.{.{ .span = first.to(last), .destructure = true, .fields }});
    b.x.c.w.fix(fmt.alloc_print(b.al(), $"take the item apart: '.{{ {text} }}'"), &.{
        .{ .span = b.at(first.to(last)), .text = fmt.alloc_print(b.al(), $".{{ {text} }}") }, rest
    });
    return out;
}

/// for k, v in m：一张表的一项里键和值都有，两个捕获就是它们俩（同 for .{ .key = k, .value = v } in m；自己定的 2026-12-28：
/// 人人都这么写，原来报错、再说怎么拐弯写）。*v 是指着表里那个值的指针，_ 是不要那一半。
/// 和别的序列一起走时一样，表占两个、别的占一个（2026-12-31）：for k, v, i in m, [0..)、for i, k, v in [0..), m
fn pair_of_map(b: *Body, f: *ast.For) *ast.For {
    const more = f.captures.len -| f.operands.len; // 正好多出这么多张表的个数，才分得清谁是谁
    if (more == 0 or more > f.operands.len) return f;
    for c in f.captures { if (c.destructure) return f; }
    const maps = mem.alloc(b.al(), bool, f.operands.len);
    var n: usize = 0;
    for *m, op in maps, f.operands { m.* = map_operand(b, op); if (m.*) n += 1; }
    if (n != more) return f;
    var caps = List(ast.Capture).init(b.al());
    var at: usize = 0;
    for two in maps {
        defer at += if (two) 2 else 1;
        const half = f.captures[at..];
        if (!two or half[0].name == "_" and half[1].name == "_") {
            caps.push(half[0]);
            continue;
        }
        var fields = List(ast.PatField).init(b.al());
        for *c, i in half[0..2], [0..) {
            if (c.name != "_") fields.push(.{ .name = if (i == 0) "key" else "value", .span = c.span, .sub = c });
        }
        caps.push(.{ .span = half[0].span.to(half[1].span), .destructure = true, .fields = fields.items });
    }
    const out = mem.create(b.al(), ast.For);
    out.* = f.*;
    out.captures = caps.items;
    return out;
}

// 这个序列是一张表（或者指着一张表）
fn map_operand(b: *Body, op: *ast.Node) bool {
    if (op.data is .range) return false;
    const called = op.data in .{ .call, .unwrap_error, .index, .field }; // m.get_ptr(k).!、读一张表的函数
    const t = path_type(b, op) ?? glimpse_type(b, op) ?? if (called) trial_type(b, op) else return false;
    return !is_err(t) and is_map(if (t.data == .pointer and !t.data.pointer.many) t.data.pointer.elem else t);
}

// for i, x in xs：一个序列、两个捕获时接在后面的半句：下标从第二个序列来
fn two_for_one(b: *Body, f: *ast.For) []const u8 {
    if (f.captures.len != 2 or f.operands.len != 1) return "";
    if (pairs(b, f.operands[0]))
        return fmt.alloc_print(
            b.al(),
            $": an item is taken apart with '.{{ … }}': 'for .{{ {f.captures[0].name}, {f.captures[1].name} }} in …'"
        );
    if (two_fields(b, f)) |how| return how;
    return ": an index comes from a second sequence, 'for x, i in xs, [0..)'";
}

// 一项是正好两个字段的结构体（for k, x in v.object，json 的 Member）：两个名字多半是要这两个字段；叫 i、index 的还是下标
fn two_fields(b: *Body, f: *ast.For) ?[]const u8 {
    const x = f.captures[0].name;
    const y = f.captures[1].name;
    for n in [_][]const u8{ x, y } { if (n in .{ "i", "j", "n", "idx", "ix", "index", "no", "line_no" }) return null; }
    const t = path_type(b, f.operands[0]) ?? glimpse_type(b, f.operands[0]) ?? return null;
    const item = switch (t.data) { .array => |a| a.elem, .slice => |s| s.elem, else => return null };
    if (item.data != .struct_ or item.data.struct_.shape == .tuple or item.data.struct_.fields.items.len != 2)
        return null;
    const fs = item.data.struct_.fields.items;
    const one: Fn([]const u8, []const u8) []const u8 = |own, name| =>
        if (own == name) fmt.alloc_print(b.al(), $".{own}") else fmt.alloc_print(b.al(), $".{own} = {name}");
    return fmt.alloc_print(
        b.al(),
        $": an item is taken apart with '.{{ … }}': 'for .{{ {one(fs[0].name, x)}, {one(fs[1].name, y)} }} in …'"
    );
}

// 一项自己就是两个值：[_][2]i32{ .{ 1, 2 }, … }，元素是两个元素的元组、数组的变量
fn pairs(b: *Body, n: *const ast.Node) bool {
    if (n.data is .anon_init rows) { // .{ .{ "title", "Home" }, .{ "date", "" } }
        for r in rows {
            if (r.name.len != 0 or r.value.data != .anon_init or r.value.data.anon_init.len != 2) return false;
        }
        return rows.len != 0;
    }
    if (n.data is .typed_init t) {
        const rows = if (t.ty.data is .array_type a) a.elem else return false;
        const inner = if (rows.data is .array_type a) a.len else return false;
        return b.x.c.span_text(b.at(inner.span)) == "2";
    }
    const t = path_type(b, n) ?? return false;
    const item = switch (t.data) {
        .array => |a| a.elem, .slice => |s| s.elem, else => return false
    };
    return switch (item.data) {
        .array => |a| a.len == 2, .struct_ => |s| s.shape == .tuple and s.fields.items.len == 2, else => false,
    };
}

// 捕获和序列的个数对不上：报出来。一个序列、两个捕获（不是哈希表）的带一条猜的改法：补上数下标的那个序列——
// 第一个捕获叫 i、idx、index 这类名字的（别的语言里下标在前）补在前面、是确定的，别的补在后面
fn captures_mismatch(b: *Body, n: *ast.Node, f: *ast.For) void {
    if (f.operands.len == 1) { // 序列的类型在别处报过错：是不是表都不知道，不跟着说
        if (path_type(b, f.operands[0])) |t| {
            if (is_err(t)) return;
        } else if (f.operands[0].data in .{ .call, .unwrap_error, .field, .index }
                and !checks_clean(b, f.operands[0])) {
            // by.sorted() 没有这个方法：先说它
            _ = expr(b, f.operands[0], null);
            return;
        }
    }
    const hint = two_for_one(b, f);
    // 知道是一串（一项也不是两个值）的：另一个只会是下标。模块里的常量要试查才知道类型，得在报之前（试查完“刚报的那条”就没了）
    const seen: ?*Type = if (hint.starts_with(": an index")) path_type(
        b, f.operands[0]
    ) ?? glimpse_type(b, f.operands[0])
        else null;
    const list = if (seen) |t| t.data in .{ .array, .slice } else false;
    rep(
        b, "S010", n.span,
        $"for has {f.operands.len} sequence{if (f.operands.len == 1) "" else "s"} but {f.captures.len} captures{hint}"
    );
    if (hint.starts_with(": an item")) {
        const both = f.captures[0].span.to(f.captures[1].span);
        b.x.c.fix(
            "take each item apart", b.at(both),
            hint[hint.index_of("'for ").! + "'for ".len .. hint.index_of(" in …'").!]
        );
    }
    if (!hint.starts_with(": an index")) return;
    const op = f.operands[0];
    const first = f.captures[0].name;
    const index_first = first == "i" or first == "j" or first == "k" or first == "idx" or first == "ix"
        or first == "index";
    if (index_first) {
        const title = "count the index with a sequence before it: '[0..), …'";
        const at = b.at(.{ .begin = op.span.begin, .end = op.span.begin });
        // k 也可能是一张表的键（类型认不出来的）：是猜的；知道是一串的、叫 i、idx 的只会是下标
        if (first == "k" and !list) b.x.c.guess(title, at, "[0..), ") else b.x.c.fix(title, at, "[0..), ");
    } else {
        const title = "count the index with a second sequence: '…, [0..)'";
        const at = b.at(.{ .begin = op.span.end, .end = op.span.end });
        if (list or f.captures[1].name in .{ "i", "j", "n", "no", "num", "idx", "ix", "index", "line_no" })
            b.x.c.fix(title, at, ", [0..)")
        else b.x.c.guess(title, at, ", [0..)");
    }
}

// 反射循环（syntax.md 第 16 节）：序列编译期就知道（数组、元组、字符串、#fields(T)、lo..hi）：每个元素把体查一遍、按顺序排开；
// 常量的元素捕获成编译期的常量，不是常量的（长度知道的数组、元组的变量）捕获成取那个元素。break 跳出整个、continue 到下一个
// （用到时才包只转一圈的循环）
fn specialized_for(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    const tt = b.tt();
    const outer = new_block(b, n.span);
    if (f.captures.len != f.operands.len and f.captures.len != 0) {
        captures_mismatch(b, n, f);
        b.push_scope();
        shadow_loop(b, f.body, f.captures); // 同普通的循环：体照占位的类型查，不连带报
        b.pop_scope();
        return null;
    }
    const seqs = mem.alloc(b.al(), RawList(*hir.Expr), f.operands.len);
    const open = mem.alloc(b.al(), ?i512, f.operands.len);
    for *x in seqs { x.* = .{}; }
    for *x in open { x.* = null; }
    var count: ?usize = null;
    var ok = true;
    const elem_types = mem.alloc(b.al(), ?*types.Type, f.operands.len); // 各个序列的元素类型（一遍都不转时给捕获用）
    for *x in elem_types { x.* = null; }
    for op, k in f.operands, [0..) {
        if (op.data is .range r) {
            const start = r.lo;
            if (start == null) {
                rep(b, "S002", op.span, $"a loop needs a lower endpoint");
                ok = false;
                continue;
            }
            if (f.operands.len > 1 and (r.open_left or r.inclusive)) {
                rep(b, "S002", op.span, $"a range alongside another sequence must be [lo..hi) or [lo..)");
                ok = false;
                continue;
            }
            const lo = at_comptime(b, check(b, start, null));
            const hi: ?*hir.Expr = if (r.hi) |h| at_comptime(b, check(b, h, null)) else null;
            const a = const_int(lo);
            const z: ?i512 = if (hi != null) const_int(hi) else null;
            if (a == null or (hi != null and z == null)) {
                if (!is_err(lo.ty) and (hi == null or !is_err(hi.ty)))
                    rep(b, "S019", op.span, $"the range must be known at compile time");
                ok = false;
                continue;
            }
            const t = if (f.operands.len != 1) tt.usize_t()
                else if (lo.ty.is_untyped()) untyped_range(b, lo, hi)
                else lo.ty;
            elem_types[k] = t;
            if (!t.is_int()) {
                rep(b, "S002", op.span, $"a range needs integers, found {tname(b, t)}");
                ok = false;
                continue;
            }
            if (hi == null) {
                open[k] = a;
                continue;
            }
            var v = a;
            while (v < z.! or (r.inclusive and v == z.!)) {
                if (!r.open_left or v != a) seqs[k].push(b.al(), mk(b, t, op.span, .{ .int = v }));
                if (v == z.!) break;
                v += 1;
            }
        } else {
            const e = check(b, op, null);
            elem_types[k] = switch (e.ty.data) {
                .array => |at| at.elem,
                .slice => |sl| sl.elem,
                else => null,
            };
            if (is_err(e.ty) or !elements_of(b, e, op.span, outer, &seqs[k])) {
                ok = false;
                continue;
            }
        }
        const len = seqs[k].items.len;
        if (count) |c| {
            if (c != len) {
                rep(b, "S010", op.span, $"the sequences of this loop have different lengths ({c} and {len})");
                ok = false;
            }
        } else {
            count = len;
        }
    }
    if (ok and count == null) {
        rep(b, "S002", n.span, $"an unbounded range (lo..) needs a sequence beside it for the length");
        ok = false;
    }
    if (!ok) {
        shadow_loop(b, f.body, f.captures);
        return st(b, n.span, .{ .block = outer });
    }
    const total = count.!;
    for o, k in open, [0..) {
        const from = o ?? continue;
        for i in [0..total) {
            seqs[k].push(b.al(), mk(b, tt.usize_t(), f.operands[k].span, .{ .int = from + (i as i512) }));
        }
    }
    if (total == 0) { // 一遍都不转（空的 #fields、占位的类型）：体不查，里面的名字算用过；LSP 照样试查一遍要里面的名字（捕获的类型不知道）
        mark_used_in(b, f.body);
        shadow_loop_typed(b, f.body, f.captures, elem_types);
    }
    const all = new_while(b); // break 的去处
    all.once = true;
    const group = new_block(b, n.span);
    var used_break = false;
    const caps = mem.alloc(b.al(), RawList(*hir.Local), f.captures.len);
    for *x in caps { x.* = .{}; }
    const first_diag = b.x.c.w.diags.items.len;
    for i in [0..total) {
        const iter = new_while(b); // continue 的去处
        iter.once = true;
        const body = new_block(b, f.body.span);
        open_capture(b);
        for *cap, k in f.captures, [0..) {
            if (k >= seqs.len) break;
            if (bind_inline_capture(b, cap, seqs[k].items[i], body)) |l| caps[k].push(b.al(), l);
        }
        b.loops.push(b.al(), .{ .label = f.label, .w = all, .iter, .outside = b.depth - 1, .from = n.span.begin });
        const inner = branch(b, f.body);
        body.stmts.push(b.al(), inner);
        close_capture(b, body);
        const e = stale.close_loop(b);
        used_break = used_break or e.used_break;
        if (e.used_cont) {
            iter.body = st(b, f.body.span, .{ .block = body });
            group.stmts.push(b.al(), st(b, f.body.span, .{ .while_ = iter }));
        } else {
            group.stmts.push(b.al(), st(b, f.body.span, .{ .block = body }));
        }
    }
    b.x.c.w.dedupe(first_diag); // 同一个错每遍都报的只留一条
    for ls in caps { // 捕获在哪一遍用到就算用到了（编译期的 if 可能只在有的一遍里用）
        var used = false;
        for l in ls.items { used = used or l.used; }
        for l in ls.items { l.used = used; }
    }
    if (used_break) {
        all.body = st(b, n.span, .{ .block = group });
        outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = all }));
    } else {
        outer.stmts.push(b.al(), st(b, n.span, .{ .block = group }));
    }
    return st(b, n.span, .{ .block = outer });
}

// 反射循环 的一个序列拆成元素：常量的数组 / 元组 / 字符串取出各个常量；变量的数组 / 元组（长度知道）存进隐藏变量、按下标取
fn elements_of(b: *Body, e0: *hir.Expr, at: ast.Span, pre: *hir.Block, out: *RawList(*hir.Expr)) bool {
    const tt = b.tt();
    var e = e0;
    if (e.ty.data == .pointer and !e.ty.data.pointer.many and is_row(e.ty.data.pointer.elem)) { // 指着元组：元素有地址（|*x| 能改它）
        const row = e.ty.data.pointer.elem;
        const p = hoist(b, e, pre, "__seq");
        for fd, i in row.data.struct_.fields.items, [0..) {
            out.push(
                b.al(),
                mk(b, fd.ty, at, .{ .field = .{ .base = mk_at(b, row, e.span, .{ .deref = p }), .index = i as u32 } })
            );
        }
        return true;
    }
    if (e.ty.data == .pointer and !e.ty.data.pointer.many and e.ty.data.pointer.elem.data == .array)
        e = mk_at(b, e.ty.data.pointer.elem, e.span, .{ .deref = e });
    e = ct_value(b, e);
    const t = e.ty;
    switch (e.data) {
        .str => |s| {
            for ch in s { out.push(b.al(), mk(b, tt.u8_t(), at, .{ .int = ch })); }
            return true;
        },
        .array_init => |xs| {
            if (is_constant(e)) {
                out.append_slice(b.al(), xs);
                return true;
            }
        },
        .const_slice => |arr| { // 编译期算出来的切片（plan.params）
            out.append_slice(b.al(), arr.data.array_init);
            return true;
        },
        .struct_init => |xs| {
            if (is_row(t) and is_constant(e)) {
                out.append_slice(b.al(), xs);
                return true;
            }
        },
        else => {},
    }
    if (t.data == .array) {
        const base = hoist(b, e, pre, "__seq");
        for i in [0..t.data.array.len) {
            out.push(
                b.al(),
                mk(b, t.data.array.elem, at, .{ .index = .{
                    .base,
                    .index = mk(b, tt.usize_t(), at, .{ .int = i as i512 }),
                    .checked = false
                } })
            );
        }
        return true;
    }
    if (is_row(t)) {
        const base = hoist(b, e, pre, "__seq");
        for fd, i in t.data.struct_.fields.items, [0..) {
            out.push(b.al(), mk(b, fd.ty, at, .{ .field = .{ .base, .index = i as u32 } }));
        }
        return true;
    }
    rep(
        b, "S019", at,
        $"'comptime' needs a sequence of known length (an array, a tuple, a string constant, #fields(T) or [lo..hi)), found {tname(b, t)}"
    );
    return false;
}

// 一遍的捕获：常量登记成编译期的值（用到的地方直接是它，不生成变量），别的照普通的捕获；返回登记的变量（S103 要合并看）
fn bind_inline_capture(b: *Body, c: *ast.Capture, v0: *hir.Expr, into: *hir.Block) ?*hir.Local {
    var v = v0;
    if (c.by_ref) {
        if (!is_place(v)) {
            rep(b, "S016", c.span, $"this element has no address (it's a compile-time constant)");
            return null;
        }
        v = addr_of(b, v, c.span);
    }
    if (c.destructure or c.name == "_" or !is_constant(v) or c.by_ref) {
        bind_capture(b, c, v, into);
        return if (c.destructure or c.name == "_") null else b.find_local(c.name);
    }
    const l = declare_local(b, c.name, c.span, v.ty, false);
    l.used = c.quiet;
    b.ct_values.put(b.al(), l, v);
    return l;
}

// 写了 comptime 的区间的一头：真在编译期算，能调函数、用内建（comptime [0..steps_of(n))）；算不出来照原样给，外面说它
fn at_comptime(b: *Body, e: *hir.Expr) *hir.Expr {
    const v = ct_value(b, e);
    return if (const_int(v) != null or is_err(e.ty)) v else ct_eval(b, e, e.span, true) ?? v;
}

fn usize_const(b: *Body, v: i512, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().usize_t(), span, .{ .int = v });
}

// for x, i in xs, [0..) body 拆成：
//   { const __n = xs.len; var __i: usize = 0; while (__i < __n) : (__i +%= 1) { const x = xs[__i]; const i = 0 + __i; body } }
// 只有一个区间时下标就是区间的类型：for k in [lo..hi) → { var __k = lo; const __hi = hi; while (__k < __hi) : (__k +%= 1) { const k = __k; body } }
pub fn for_loop(b: *Body, n: *ast.Node, written: *ast.For) ?*hir.Stmt {
    b.forget_assigned(n);
    const f = pair_of_map(b, over_map(b, written) ?? written);
    if (f.comptime_source) return specialized_for(b, n, f);
    for src in f.operands {
        if (known_when_compiling(b, src)) return specialized_for(b, n, f);
    }
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const outer = new_block(b, n.span);
    b.push_scope();
    defer b.pop_scope();
    if (f.captures.len != f.operands.len and f.captures.len != 0) {
        captures_mismatch(b, n, f);
        shadow_loop(b, f.body, f.captures); // 捕获对不上序列：体照占位的类型查（里面用到捕获的不再连带报没有这个名字）
        return null;
    }
    var open_ranges: u32 = 0;
    for op in f.operands {
        if (op.data == .range and op.data.range.hi == null) {
            open_ranges += 1;
            if (open_ranges == 2)
                rep(
                    b, "S005", op.span,
                    $"a 'for' over several sequences counts with one '[0..)': the only range is one '[0..)'"
                );
        }
    }
    const srcs = mem.alloc(b.al(), ForSource, f.operands.len);
    var broken = false; // 有个序列不对（报过了）
    for op, i in f.operands, [0..) {
        var s: ?ForSource = null;
        switch (op.data) {
            .range => |r| s = range_source(b, op, r, f.operands.len > 1),
            .unsupported => |what| {
                b.x.c.unsupported(b.at(op.span), what);
                return null;
            },
            else => {
                const e = check(b, op, null);
                if (is_iterator(b, e.ty)) {
                    if (f.operands.len == 1) return iter_for(b, n, f, e, 0, null, outer);
                    const beside = f.operands[if (i == 0) 1 else 0];
                    if (f.operands.len == 2 and beside.data == .range and beside.data.range.hi == null) {
                        const count = if (i == 1) srcs[0].lo
                            else (range_source(b, beside, beside.data.range, true) ?? ForSource{}).lo;
                        if (count == null) {
                            shadow_loop(b, f.body, f.captures);
                            return null;
                        }
                        return iter_for(b, n, f, e, i, count, outer);
                    }
                }
                s = seq_source(b, op, e, outer);
            },
        }
        srcs[i] = s ?? ForSource{};
        broken = broken or s == null;
    }
    const loop = new_while(b);
    loop_attrs(b, loop, f.attrs, n.span);
    const counted = srcs.len == 1 and srcs[0].seq == null and srcs[0].hi != null;
    const made: ?*hir.Local = if (counted) range_loop(b, n.span, srcs[0], loop, outer)
        else seq_loop(b, n.span, srcs, loop, outer, broken);
    const counter = made ?? {
        shadow_loop(b, f.body, f.captures); // LSP：序列不对（占位的类型）也试查体，里面的名字要着色、能跳
        return null;
    };
    // 体：先绑上捕获
    const body = new_block(b, f.body.span);
    open_capture(b);
    for *c, k in f.captures, [0..) {
        if (k >= srcs.len) break;
        bind_capture(b, c, element(b, c, srcs[k], local_ref(b, counter, c.span), counted), body);
    }
    b.loops.push(b.al(), .{ .label = f.label, .w = loop, .outside = b.depth - 1, .from = n.span.begin });
    const inner = branch(b, f.body);
    body.stmts.push(b.al(), inner);
    close_capture(b, body);
    _ = stale.close_loop(b);
    loop.body = st(b, f.body.span, .{ .block = body });
    return st(b, n.span, .{ .block = outer });
}

// 元组；没有类型的 .{} 是一个都没有的元组（args: $A 给了 .{}）
fn is_row(t: *const Type) bool {
    if (t.data != .struct_) return false;
    const x = t.data.struct_;
    return x.positional() or x.shape == .anon and x.fields.items.len == 0;
}

// 编译期就知道有哪些项的（反射的列表、.{ … }、元组）：每一项各展开一份体
fn known_when_compiling(b: *Body, src: *ast.Node) bool {
    switch (src.data) {
        .anon_init => return true,
        .builtin_call => |c| return c.name == "fields" or c.name == "decls" or c.name == "parts" or c.name == "params",
        .ident => |name| {
            if (b.find_local(name)) |l| return types.comptime_only(l.ty) or is_row(l.ty);
            const t = glimpse_type(b, src) ?? return false; // 编译期参数、常量：一串类型（comptime list: []const type）
            return (t.data == .slice or t.data == .array or t.data == .pointer) and types.comptime_only(t);
        },
        .unary => |u| { // for *c in &self.columns：一个个指着元组的元素
            if (u.op != .amp) return false;
            return is_row(path_type(b, u.operand) ?? return false);
        },
        .field => { // plan.types：记录里的一串类型
            const t = path_type(b, src) ?? return false;
            return (t.data == .slice or t.data == .array) and types.comptime_only(t);
        },
        else => return false,
    }
}

// 迭代器、有 iter() 的容器、生成器（或者指着它们的指针）
fn is_iterator(b: *Body, t: *Type) bool {
    const base = if (t.data == .pointer and !t.data.pointer.many) t.data.pointer.elem else t;
    const nd = base.named() ?? return false;
    named_ready(b.x.c.w, base);
    return nd.methods.contains("next") or nd.methods.contains("iter");
}

// 两端都是没写类型的常量的区间走什么类型：usize（多半当下标用）；有负的是 i32（for dy in [-1..1]，2026-12-26 自己定的）
fn untyped_range(b: *Body, lo: *hir.Expr, hi: ?*hir.Expr) *Type {
    const below = (hir.const_int(lo) ?? 0) < 0 or hi != null and (hir.const_int(hi) ?? 0) < 0;
    return if (below) b.tt().int_t(32, true, false) else b.tt().usize_t();
}

// if (c) 6 else 22：一层层走到头都是写着的整数
fn only_numbers(n: *const ast.Node) bool {
    const i = if (n.data is .if_expr x) x else return false;
    const o = i.otherwise ?? return false;
    return (i.then.data == .int_lit or only_numbers(i.then)) and (o.data == .int_lit or only_numbers(o));
}

// 端点是相减得整数、加整数得它自己的类型（Date）：说怎么一步步走
fn by_distance(b: *Body, t: *Type, lo: *ast.Node, hi: *ast.Node) ?[]const u8 {
    const nd = t.named() ?? return null;
    const apart = nd.ops.get_ptr("operator-") ?? return null;
    for f in apart.items {
        const sig = if ((f.ty ?? continue).data is .function x) x else continue;
        if (sig.params.len != 2 or sig.params[1] != t or !sig.ret.is_int() or !nd.ops.contains("operator+")) continue;
        const from = b.x.c.span_text(b.at(lo.span));
        return fmt.alloc_print(
            b.al(),
            $": count the steps and add, 'for n in [0..{b.x.c.span_text(b.at(hi.span))} - {from}) {{ const x = {from} + n; … }}'"
        );
    }
    return null;
}

// 区间：两端落到同一个整数类型上（字面量是 usize，有负的是 i32）；写错的报了、给 null
fn range_source(b: *Body, op: *ast.Node, r: ast.Range, beside: bool) ?ForSource {
    const tt = b.tt();
    const start = r.lo ?? {
        rep(b, "S002", op.span, $"a loop needs a lower endpoint");
        return null;
    };
    if (beside and (r.open_left or r.inclusive)) {
        rep(b, "S002", op.span, $"a range alongside another sequence must be [lo..hi) or [lo..)");
        return null;
    }
    var s = ForSource{ .open_left = r.open_left, .inclusive = r.inclusive };
    var lo = check(b, start, null);
    if (r.hi) |end| {
        // 只是提示：两边都是字面量的 if 照左端点的类型落地；左端点也是字面量的（[0 .. if (big) 6 else 22)）是 usize
        const hint = if (lo.ty.is_int()) lo.ty
            else if (lo.ty.data == .untyped_int and only_numbers(end)) untyped_range(b, lo, null)
            else null;
        var hi = check(b, end, hint);
        if (!unify(b, &lo, &hi, op.span)) {
            lo = mk(b, tt.error_t, op.span, .undef);
            hi = lo;
        }
        s.hi = hi;
    }
    // for i in [10..0)：写着两个数、反的，一圈也不走。算出来的不管（泛型的 [1..n) 有 n 是 0 的实例）
    if (r.hi != null and start.data is .int_lit and r.hi.data is .int_lit) {
        const x = const_int(lo) ?? 0;
        const y = const_int(s.hi.!) ?? x;
        if (x > y) {
            const from = if (r.inclusive) y else y + 1; // [10..0) 倒着走是 10…1
            rep(
                b, "S007", op.span,
                $"a range counts up, so from {x} to {y} it's empty: to go down, count up and subtract, 'for k in [0..{x - from}] {{ const i = {x} - k; … }}'"
            );
            return null;
        }
    }
    if (is_err(lo.ty)) return null; // 端点报过错了：循环变量也不知道是什么，别当成 usize 接着报
    if (lo.ty.data == .untyped_int) {
        const t = untyped_range(b, lo, s.hi);
        lo = coerce(b, lo, t);
        if (s.hi) |hi| s.hi = coerce(b, hi, t);
    } else if (!lo.ty.is_int()) {
        const steps = if (r.hi) |hi| by_distance(b, lo.ty, start, hi) else null;
        rep(b, "S002", op.span, $"a range needs integers, found {tname(b, lo.ty)}{steps ?? ""}");
    }
    s.lo = lo;
    return s;
}

// 只有头尾两个整数的结构体（tasks 的 Range）：头、尾两个字段的名字
fn two_ends(t: *const Type) ?.{ []const u8, []const u8 } {
    if (t.data != .struct_ or t.data.struct_.shape == .tuple) return null;
    const fs = t.data.struct_.fields.items;
    if (fs.len != 2 or !fs[0].ty.is_int() or !fs[1].ty.is_int()) return null;
    const known = fs[0].name in .{ "start", "begin", "from", "lo", "first" }
        and fs[1].name in .{ "end", "to", "hi", "stop", "last" };
    return if (known) .{ fs[0].name, fs[1].name } else null;
}

// 切片、数组（或者指着数组的指针）：是值（函数的结果）时先存进隐藏变量，只算一次
fn seq_source(b: *Body, op: *ast.Node, e0: *hir.Expr, outer: *hir.Block) ?ForSource {
    var e = e0;
    const t0 = e.ty;
    if (t0.data == .pointer and !t0.data.pointer.many and t0.data.pointer.elem.data == .array)
        e = mk_at(b, t0.data.pointer.elem, e.span, .{ .deref = e });
    if (e.ty.data != .slice and e.ty.data != .array) {
        if (is_err(e.ty)) return null;
        const whole = if (e.ty.data == .pointer and !e.ty.data.pointer.many) e.ty.data.pointer.elem else e.ty;
        if (items_field(whole)) { // for x in list：它的元素在 items 里
            rep(
                b, "S002", op.span,
                $"for needs a slice, an array or a range, found {tname(b, e.ty)}: loop over its '.items'"
            );
            const at = b.at(op.span);
            b.x.c.fix("write '.items'", .{ .unit = at.unit, .begin = at.end, .end = at.end }, ".items");
        } else {
            const alone = is_iterator(b, e.ty); // 迭代器不知道有几个，和别的序列对不齐
            if (alone)
                rep(
                    b, "S002", op.span,
                    $"an iterator ({tname(b, e.ty)}) goes alone or with one count: 'for x, i in it, [0..)'"
                )
            else if (e.ty.data == .meta) { // for d in Dir：枚举的成员
                const what = b.x.c.span_text(b.at(op.span));
                const k = ct_known(e);
                const members = k.data == .type_value and k.data.type_value.data == .enum_;
                const new = fmt.alloc_print(b.al(), $"enum_values({what})");
                if (members) {
                    rep(
                        b, "S002", op.span,
                        $"'{what}' is a type, not a list of values: its members, in order, are '{new}'"
                    );
                    fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), op.span, new);
                } else rep(b, "S002", op.span, $"'{what}' is a type, not a list of values");
            } else if (e.ty.data == .struct_ and e.ty.data.struct_.shape == .tuple) { // const commands = .{ .{ "add", f }, … }
                rep(
                    b, "S002", op.span,
                    $"a tuple's elements can each be of their own type, so the loop is written out when compiling: 'for x in comptime {n_text(b, op.span)}' (a constant one); of one type, make it an array, '[_]T{{ … }}'"
                );
                const at = b.at(op.span);
                b.x.c.guess(
                    "write 'comptime' in front",
                    .{ .unit = at.unit, .begin = at.begin, .end = at.begin },
                    "comptime "
                );
            } else {
                const ends = two_ends(e.ty);
                const what = b.x.c.span_text(b.at(op.span));
                const how = if (ends) |x| fmt.alloc_print(
                    b.al(), $": from one to the other is '[{what}.{x.0}..{what}.{x.1})'"
                )
                    else if (e.ty.data == .error_union) fmt.alloc_print(
                        b.al(), $": it may be an error, 'for x in try {what}'"
                    )
                    else if (e.ty.data == .optional) fmt.alloc_print(
                        b.al(), $": it may be null, 'for x in {what} ?? &.{{}}'"
                    )
                    else "";
                rep(b, "S002", op.span, $"for needs a slice, an array or a range, found {tname(b, e.ty)}{how}");
                const at = b.at(op.span);
                if (e.ty.data == .error_union)
                    b.x.c.guess(
                        "write 'try' in front",
                        .{ .unit = at.unit, .begin = at.begin, .end = at.begin },
                        "try "
                    );
            }
        }
        return null;
    }
    return .{ .seq = steady(b, e, outer, "__seq") }; // 每一格都要用它：f().items 只调一次 f
}

// 只有一个封顶的区间：计数的就是区间的值
fn range_loop(b: *Body, at: ast.Span, s: ForSource, loop: *hir.While, outer: *hir.Block) *hir.Local {
    const tt = b.tt();
    const al = b.al();
    const ct = if (s.lo.!.ty.is_int()) s.lo.!.ty else tt.usize_t();
    const counter = hidden_local(b, "__i", ct, at);
    counter.is_mut = true;
    outer.stmts.push(al, var_stmt(b, at, counter, s.lo));
    const hi = hidden_local(b, "__hi", ct, at);
    outer.stmts.push(al, var_stmt(b, at, hi, s.hi));
    const step = st(b, at, .{ .compound_assign = .{
        .op = .add_wrap,
        .lhs = local_ref(b, counter, at),
        .rhs = mk(b, ct, at, .{ .int = 1 })
    } });
    if (s.inclusive) { // [lo..hi]：先看 lo <= hi，体走完再看是不是到了 hi（hi 是最大值时也不回绕）
        const cont = new_block(b, at);
        cont.stmts.push(
            al,
            st(b, at, .{ .if_ = .{
                .cond = compare_locals(b, .eq, counter, hi, at),
                .then = st(b, at, .{ .break_ = .{ .target = loop } }),
                .otherwise = null
            } })
        );
        cont.stmts.push(al, step);
        loop.cont = st(b, at, .{ .block = cont });
    } else {
        loop.cond = compare_locals(b, .lt, counter, hi, at);
        loop.cont = step;
    }
    const run = st(b, at, .{ .while_ = loop });
    if (!s.inclusive and !s.open_left) {
        outer.stmts.push(al, run);
        return counter;
    }
    // 开左端只在 lo < hi 时前进一步。这样即使 lo 已是最大值也不会回绕。
    const guard = new_block(b, at);
    if (s.open_left) guard.stmts.push(al, step);
    guard.stmts.push(al, run);
    outer.stmts.push(
        al,
        st(b, at, .{ .if_ = .{
            .cond = compare_locals(b, if (s.open_left) .lt else .le, counter, hi, at),
            .then = st(b, at, .{ .block = guard }),
            .otherwise = null
        } })
    );
    return counter;
}

fn compare_locals(b: *Body, op: hir.CmpOp, x: *hir.Local, y: *hir.Local, at: ast.Span) *hir.Expr {
    return mk(b, b.tt().bool_t, at, .{ .compare = .{ .op, .lhs = local_ref(b, x, at), .rhs = local_ref(b, y, at) } });
}

// 数组、两头都是常数的区间：几个，编译期就知道
fn known_length(b: *Body, s: *const ForSource) ?i512 {
    if (s.seq) |e| {
        const t = if (e.ty.data is .pointer p and !p.many) p.elem else e.ty;
        return if (t.data is .array a) a.len as i512 else null;
    }
    const lo = const_int(ct_value(b, s.lo ?? return null)) ?? return null;
    const hi = const_int(ct_value(b, s.hi ?? return null)) ?? return null;
    return #max(hi - lo, 0);
}

// 几个序列并排走：下标从 0 数到长度。每个有长度的（切片、数组、封顶的区间），第一个当循环的长度，别的在循环前查和它一样长
fn seq_loop(b: *Body, at: ast.Span, srcs: []ForSource, loop: *hir.While, outer: *hir.Block, broken: bool) ?*hir.Local {
    const tt = b.tt();
    const al = b.al();
    var len: ?*hir.Local = null;
    var known: ?i512 = null; // 头一个知道多长的：编译期就知道两个不一样长的，不等跑起来才停
    for *s in srcs {
        if (known_length(b, s)) |n| {
            if (known == null) known = n;
            if (known != n) {
                b.x.c.err("S010", (s.seq ?? s.lo.!).span, fmt.alloc_print(
                    b.al(),
                    $"the sequences of this loop have different lengths ({known} and {n}): cut the longer one, 'xs[0..{#min(known, n)}]'"
                ));
                return null;
            }
        }
        var one: ?*hir.Expr = null;
        if (s.seq) |seq| {
            one = mk_at(b, tt.usize_t(), seq.span, .{ .len = seq });
        } else if (s.lo) |lo| {
            if (s.hi) |hi| {
                if (lo.ty.is_int()) { // 长度：在区间自己的类型里减，再放宽成 usize
                    const n = mk_at(b, lo.ty, hi.span, .{ .binary = .{ .op = .sub, .lhs = hi, .rhs = lo } });
                    one = resized(b, n, tt.usize_t());
                }
            }
        }
        const x = one ?? continue;
        if (len) |l| {
            outer.stmts.push(al, st(b, at, .{ .same_len = .{ .a = local_ref(b, l, at), .b = x } }));
        } else {
            const l = hidden_local(b, "__n", tt.usize_t(), at);
            outer.stmts.push(al, var_stmt(b, at, l, x));
            len = l;
        }
    }
    const end = len ?? {
        if (!broken)
            rep(
                b, "S002", at,
                $"an unbounded range (lo..) needs a slice or array beside it for the length; to count until a 'break', 'var i: usize = 0; while (true) : (i += 1) {{ … }}'"
            );
        return null;
    };
    const counter = hidden_local(b, "__i", tt.usize_t(), at);
    counter.is_mut = true;
    outer.stmts.push(al, var_stmt(b, at, counter, usize_const(b, 0, at)));
    loop.cond = compare_locals(b, .lt, counter, end, at);
    loop.cont = st(b, at, .{ .compound_assign = .{
        .op = .add_wrap,
        .lhs = local_ref(b, counter, at),
        .rhs = usize_const(b, 1, at)
    } });
    outer.stmts.push(al, st(b, at, .{ .while_ = loop }));
    return counter;
}

// 这个切片在循环的时候还会不会变：const 的、经 *const 看的不会
fn may_shrink(seq: *const hir.Expr) bool {
    if (seq.ty.data != .slice) return false;
    var at = seq;
    while (true) at = switch (at.data) {
        .local => |l| return l.is_mut,
        .global => |g| return g.is_mut,
        .field => |f| f.base,
        .payload => |p| p.base,
        .opt_value => |o| o.opt,
        .err_value => |x| x,
        .deref => |p| return p.ty.data is .pointer x and !x.is_const,
        else => return false
    };
}

// 这一轮捕获到的：序列的元素（|*x| 是它的地址）、区间的值；序列不对的是 null
fn element(b: *Body, c: *ast.Capture, s: ForSource, idx: *hir.Expr, counted: bool) ?*hir.Expr {
    if (s.seq) |seq| {
        const elem = if (seq.ty.data == .slice) seq.ty.data.slice.elem else seq.ty.data.array.elem;
        // 长度是开始时记的，元素每一圈现取：循环里能把它改短的（xs.remove(i)、xs = …）debug 档按界查，不然悄悄读过头
        const x = mk(b, elem, c.span, .{ .index = .{ .base = seq, .index = idx, .checked = may_shrink(seq) } });
        return if (c.by_ref and !c.destructure) addr_of(b, x, c.span) else x;
    }
    const lo = s.lo ?? return null;
    if (c.by_ref) rep(b, "S016", c.span, $"a range element has no address");
    if (counted or !lo.ty.is_int()) return idx;
    // 和别的序列并排的区间：数的是它自己写的类型（[0 as u32..) 是 u32），数过了头照整数转换的规矩报
    return mk(b, lo.ty, c.span, .{ .binary = .{ .op = .add_wrap, .lhs = lo, .rhs = resized(b, idx, lo.ty) } });
}

fn resized(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    return if (e.ty == to) e
        else mk_at(b, to, e.span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = true } });
}

// for x in it body：迭代器（有 next(self: *Self) ?T 的）、有 iter() 给出迭代器的容器、生成器 co.Gen(T)，拆成
//   { var __it = it; while (true) { const __next = __it.next(); if (__next == null) break; const x = __next.!; body } }
// 临时的迭代器（count(10)、xs.iter()）归这个循环：有 deinit 的在循环结束时调（生成器的帧放掉）；
// 变量里的经它的地址走，不动它的主人。捕获按值（迭代器给的是值）。
// 旁边可以有一个数数的 [lo..)（for x, i in it, [0..)）：count 是它的 lo，每转一圈加一；item 是迭代器在第几个操作数上
fn iter_for(
    b: *Body, n: *ast.Node, f: *ast.For, src0: *hir.Expr, item: usize, count: ?*hir.Expr, outer: *hir.Block
) ?*hir.Stmt {
    const s = n.span;
    const tt = b.tt();
    var src = src0;
    var base = src.ty;
    if (base.data == .pointer and !base.data.pointer.many) base = base.data.pointer.elem;
    const done = st(b, s, .{ .block = outer });
    if (!base.named().!.methods.contains("next")) {
        if (!is_place(src) and src.ty.data != .pointer) src = hoist(b, src, outer, "__src");
        const found_src = method_call(b, src, "iter", &.{}, s);
        if (found_src == null) {
            shadow_loop(b, f.body, f.captures);
            return done;
        }
        src = found_src;
    }
    var owns_iterator = false;
    var recv = src; // 调 next 的接收者
    if (src.ty.data != .pointer) {
        if (is_place(src) and is_mutable(src)) {
            recv = addr_of(b, steady(b, src, outer, "__it"), s); // 变量里的：经地址
        } else {
            const it = hidden_local(b, "__it", src.ty, s);
            it.is_mut = true;
            outer.stmts.push(b.al(), var_stmt(b, s, it, src));
            recv = local_ref(b, it, s);
            const itn = src.ty.named();
            if (itn != null and itn.methods.contains("deinit")) { // 归这个循环：结束时放掉
                if (method_call(b, local_ref(b, it, s), "deinit", &.{}, s)) |d| {
                    owns_iterator = true;
                    if (src.data == .local) src.data.local.released = true;
                    outer.stmts.push(b.al(), st(b, s, .{ .scope_exit = .{ .action = st(b, s, .{ .expr = d }) } }));
                }
            }
        }
    } else recv = hoist(b, src, outer, "__it"); // f() 给的指针：f 只调一次
    // for *x in xs.reversed()：迭代器有 next_ptr 的给指针（自己定的 2026-12-30），没有的照旧报
    var of = recv.ty;
    if (of.data == .pointer) of = of.data.pointer.elem;
    const pointed = f.captures.len != 0
        and f.captures[item].by_ref
        and (if (of.named()) |x| x.methods.contains("next_ptr") else false);
    const nx = method_call(b, recv, if (pointed) "next_ptr" else "next", &.{}, s);
    if (nx == null) {
        shadow_loop(b, f.body, f.captures);
        return done;
    }
    if (nx.ty.data != .optional) {
        if (!is_err(nx.ty))
            rep(b, "S002", s, $"'next' gives {tname(b, nx.ty)}; a for loop needs an iterator whose next() gives ?T");
        shadow_loop(b, f.body, f.captures);
        return done;
    }
    const loop = new_while(b);
    loop_attrs(b, loop, f.attrs, n.span);
    const body = new_block(b, f.body.span);
    const next = hidden_local(b, "__next", nx.ty, s);
    next.once = true;
    body.stmts.push(b.al(), var_stmt(b, s, next, nx));
    const has = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, next, s) });
    const stop = st(b, s, .{ .break_ = .{ .target = loop } });
    body.stmts.push(
        b.al(),
        st(b, s, .{ .if_ = .{
            .cond = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = has } }),
            .then = stop,
            .otherwise = null
        } })
    );
    open_capture(b);
    if (count) |lo| {
        const i = hidden_local(b, "__i", lo.ty, s);
        i.is_mut = true;
        outer.stmts.push(b.al(), var_stmt(b, s, i, lo));
        loop.cont = st(b, s, .{ .compound_assign = .{
            .op = .add_wrap, .lhs = local_ref(b, i, s), .rhs = mk(b, lo.ty, s, .{ .int = 1 })
        } });
        if (f.captures.len != 0) {
            const c = &f.captures[1 - item];
            if (c.by_ref) rep(b, "S016", c.span, $"a range element has no address");
            bind_capture(b, c, local_ref(b, i, c.span), body);
        }
    }
    if (f.captures.len != 0) {
        var c = f.captures[item];
        if (pointed) c.by_ref = false // 给的就是指针
        else if (c.by_ref)
            rep(
                b, "S016", c.span,
                $"an iterator gives the values themselves: a pointer to each ('for *x in') needs a slice or an array"
            );
        bind_capture(
            b,
            &c,
            mk(b, nx.ty.data.optional, c.span, .{ .opt_value = .{ .opt = local_ref(b, next, s), .checked = false } }),
            body
        );
    }
    b.loops.push(b.al(), .{
        .label = f.label,
        .w = loop,
        .owns_iterator,
        .outside = b.depth - 1,
        .from = n.span.begin
    });
    const inner = branch(b, f.body);
    body.stmts.push(b.al(), inner);
    close_capture(b, body);
    _ = stale.close_loop(b);
    loop.body = st(b, f.body.span, .{ .block = body });
    outer.stmts.push(b.al(), st(b, s, .{ .while_ = loop }));
    return done;
}

// 循环的属性（llvm.md 第 5 节）：@unroll / @unroll(n)、@vectorize(…)、@float_mode(.fast / .strict)
pub fn loop_attrs(b: *Body, w: *hir.While, attrs: []ast.Attr, at: ast.Span) void {
    for a in attrs {
        if (a.name == "float_mode") {
            const el: []const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else "";
            if (el == "fast" or el == "strict") {
                w.float_mode = if (el == "fast") 1 else 2;
            } else {
                rep(b, "S025", a.span, $"'@float_mode' takes .fast or .strict");
            }
            continue;
        }
        if (a.name != "unroll" and a.name != "vectorize") {
            other_attr(b.x.c, a, "a loop");
            continue;
        }
        const unroll = a.name == "unroll";
        const usage = if (unroll) "'@unroll' takes nothing (unroll fully) or a count (1 means don't unroll)"
            else "'@vectorize' takes nothing, true / false, a vector width, .independent or .require";
        if (a.args.len == 0) {
            if (unroll) w.unroll = -1 else w.vectorize = 1;
            continue;
        }
        const arg = a.args[0];
        if (!unroll and a.args.len == 1 and arg.data == .enum_lit) {
            if (arg.data.enum_lit == "independent") {
                w.vectorize = 1;
                w.independent = true;
            } else if (arg.data.enum_lit == "require") { // 一定要向量化：release 档没做成是错误 S032（生成那一步查）
                w.vectorize = 1;
                const req = b.at(at);
                var have = false;
                for x in b.x.c.w.vectorize_required.items {
                    if (x.unit == req.unit and x.begin == req.begin) have = true; // 泛型实例、贴进来的同一处只记一次
                }
                if (!have) b.x.c.w.vectorize_required.push(b.x.c.w.a, req);
            } else {
                rep(b, "S025", a.span, $"{usage}");
            }
            continue;
        }
        if (!unroll and arg.data == .bool_lit) {
            w.vectorize = if (arg.data.bool_lit) 1 else 0;
            continue;
        }
        const v = const_int(ct_known(check(b, arg, b.tt().int_t(32, false, false))));
        if (a.args.len != 1 or v == null or v == 0 or v > 1024) {
            rep(b, "S025", a.span, $"{usage}");
            continue;
        }
        if (unroll) {
            w.unroll = v as i32;
        } else {
            w.vectorize = 1;
            w.vector_width = v as u32;
        }
    }
}
